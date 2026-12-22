import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, HttpClient, WebSocket;

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:web_socket_channel/io.dart';

import '../models/conversation.dart';
import '../models/message.dart';
import '../models/tool_call.dart';
import 'debug_logger.dart';

// ── WebSocket event hierarchy ─────────────────────────────────────────────────

sealed class BackendEvent {
  const BackendEvent();
}

class BEGenerationStart extends BackendEvent {
  final String conversationId;
  final String messageId;
  const BEGenerationStart(
      {required this.conversationId, required this.messageId});
}

class BEToken extends BackendEvent {
  final String conversationId;
  final String messageId;
  final String content;
  const BEToken(
      {required this.conversationId,
      required this.messageId,
      required this.content});
}

/// Prompt-ingestion progress relayed from llama.cpp before the first token.
class BEPromptProgress extends BackendEvent {
  final String conversationId;
  final PromptProgress progress;
  const BEPromptProgress(
      {required this.conversationId, required this.progress});
}

class BEMessageComplete extends BackendEvent {
  final String conversationId;
  final Map<String, dynamic> message;
  final int? promptTokens;
  final int? completionTokens;
  const BEMessageComplete({
    required this.conversationId,
    required this.message,
    this.promptTokens,
    this.completionTokens,
  });
}

/// Context compaction on the server: started, finished ([summary] set) or
/// failed (both null, [done] false).
class BECompaction extends BackendEvent {
  final String conversationId;
  final bool running;
  final bool done;
  final String? summary;
  final String? summaryUptoId;
  final int? promptTokens;
  final String? detail;
  const BECompaction({
    required this.conversationId,
    this.running = false,
    this.done = false,
    this.summary,
    this.summaryUptoId,
    this.promptTokens,
    this.detail,
  });
}

class BEError extends BackendEvent {
  final String? conversationId;
  final String detail;
  const BEError({this.conversationId, required this.detail});
}

class BECancelled extends BackendEvent {
  final String conversationId;
  const BECancelled({required this.conversationId});
}

class BEToolCall extends BackendEvent {
  final String conversationId;
  final String messageId;
  final String callId;
  final String name;
  /// Raw JSON string of the tool arguments.
  final String arguments;
  /// True when the backend executes the tool itself (no client relay needed).
  final bool serverSide;
  const BEToolCall({
    required this.conversationId,
    required this.messageId,
    required this.callId,
    required this.name,
    required this.arguments,
    this.serverSide = false,
  });
}

/// Sent by the backend after it completes a server-side tool execution.
/// The Flutter client uses this to fill in the tool-result bubble that was
/// created when the corresponding [BEToolCall] arrived.
class BEToolResult extends BackendEvent {
  final String conversationId;
  final String callId;
  final String content;
  const BEToolResult({
    required this.conversationId,
    required this.callId,
    required this.content,
  });
}

// ── Auth result types ─────────────────────────────────────────────────────────

/// Thrown by [BackendService._check] when the server returns 401 or 403.
/// Used to distinguish auth failures from other HTTP errors so the caller
/// can attempt a token refresh before showing an error to the user.
class BackendAuthException implements Exception {
  final int statusCode;
  final String detail;
  const BackendAuthException(this.statusCode, this.detail);
  @override
  String toString() => 'BackendAuthException($statusCode): $detail';
}

class LoginResult {
  /// Full access token — set when login is complete (no 2FA or 2FA already done).
  final String? token;

  /// Refresh token — stored on-device to silently renew the access token.
  final String? refreshToken;

  /// True when the server requires a TOTP code before issuing a full token.
  final bool requires2fa;

  /// Partial token to send alongside the TOTP code to complete login.
  final String? partialToken;

  const LoginResult({
    this.token,
    this.refreshToken,
    this.requires2fa = false,
    this.partialToken,
  });
}

class TotpSetup {
  final String secret;
  final String uri;
  const TotpSetup({required this.secret, required this.uri});
}

// ── Service ───────────────────────────────────────────────────────────────────

class BackendService {
  final String baseUrl;
  String _token;
  final bool allowSelfSigned;

  IOWebSocketChannel? _channel;
  StreamSubscription<dynamic>? _wsSub;
  Timer? _pingTimer;
  bool _disposed = false;

  /// Persistent HTTP client shared across all REST calls.
  /// Keeping a single client lets the underlying TLS session be reused, which
  /// avoids a full certificate-chain + OCSP validation on every call — a
  /// significant saving on mobile networks where the first TLS handshake to a
  /// Let's Encrypt host can take 10–20 seconds.
  late final http.Client _restClient;

  final _events = StreamController<BackendEvent>.broadcast();

  Stream<BackendEvent> get events => _events.stream;
  bool get isConnected => _channel != null;

  /// Current access token. Mutable so [updateToken] can swap in a refreshed
  /// token without tearing down the existing WebSocket connection.
  String get token => _token;

  /// Replace the access token used for all REST calls and future WebSocket
  /// connections.  The current WebSocket session stays open — it was
  /// authenticated with the previous token and the server keeps it alive.
  void updateToken(String newToken) => _token = newToken;

  BackendService({
    required this.baseUrl,
    required String token,
    this.allowSelfSigned = false,
  })  : _token = token,
        _restClient = _makeClient(allowSelfSigned);

  // ── URL helpers ───────────────────────────────────────────────────────────

  String get _base =>
      baseUrl.trimRight().replaceAll(RegExp(r'/$'), '');

  String get _wsUrl {
    final base = _base
        .replaceFirst(RegExp(r'^https://'), 'wss://')
        .replaceFirst(RegExp(r'^http://'), 'ws://');
    return '$base/ws?token=${Uri.encodeComponent(token)}';
  }

  Map<String, String> get _headers => {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $token',
      };

  // ── HTTP client (supports self-signed certs) ──────────────────────────────

  /// Returns the persistent REST client for this service instance.
  http.Client _httpClient() => _restClient;

  // ── Timeouts ──────────────────────────────────────────────────────────────

  /// Timeout for auth operations (login, register, 2FA, refresh).
  /// Auth calls are typically the first HTTPS request to the server and bear
  /// the full TLS handshake + certificate validation cost. On Android this can
  /// take 10–20 s on first connection, so we give them more room than regular
  /// REST calls.
  static const _authTimeout = Duration(seconds: 45);

  // ── Auth (static — no token required) ────────────────────────────────────

  /// Login; returns a [LoginResult]. If [LoginResult.requires2fa] is true,
  /// call [complete2faStatic] with the [LoginResult.partialToken] and the TOTP code.
  static Future<LoginResult> loginStatic(
    String baseUrl,
    String username,
    String password, {
    bool allowSelfSigned = false,
  }) async {
    final base = baseUrl.trimRight().replaceAll(RegExp(r'/$'), '');
    final client = _makeClient(allowSelfSigned);
    try {
      final resp = await client
          .post(
            Uri.parse('$base/api/auth/login'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'username': username, 'password': password}),
          )
          .timeout(_authTimeout);
      if (resp.statusCode == 200 || resp.statusCode == 201) {
        final body = jsonDecode(resp.body) as Map<String, dynamic>;
        if (body['requires_2fa'] == true) {
          return LoginResult(
            requires2fa: true,
            partialToken: body['partial_token'] as String?,
          );
        }
        return LoginResult(
          token: body['access_token'] as String,
          refreshToken: body['refresh_token'] as String?,
        );
      }
      String? detail;
      try {
        detail = (jsonDecode(resp.body) as Map<String, dynamic>)['detail'] as String?;
      } catch (_) {}
      throw Exception(detail ?? 'Authentication failed (${resp.statusCode})');
    } finally {
      client.close();
    }
  }

  /// Register a new account; returns a [LoginResult] with access + refresh tokens.
  static Future<LoginResult> registerStatic(
    String baseUrl,
    String username,
    String password, {
    bool allowSelfSigned = false,
  }) async {
    final base = baseUrl.trimRight().replaceAll(RegExp(r'/$'), '');
    final client = _makeClient(allowSelfSigned);
    try {
      final resp = await client
          .post(
            Uri.parse('$base/api/auth/register'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'username': username, 'password': password}),
          )
          .timeout(_authTimeout);
      if (resp.statusCode == 200 || resp.statusCode == 201) {
        final body = jsonDecode(resp.body) as Map<String, dynamic>;
        return LoginResult(
          token: body['access_token'] as String,
          refreshToken: body['refresh_token'] as String?,
        );
      }
      String? detail;
      try {
        detail = (jsonDecode(resp.body) as Map<String, dynamic>)['detail'] as String?;
      } catch (_) {}
      throw Exception(detail ?? 'Registration failed (${resp.statusCode})');
    } finally {
      client.close();
    }
  }

  /// Complete a 2FA login by exchanging [partialToken] + [code] for a full token.
  /// Returns a [LoginResult] with both the access token and refresh token.
  static Future<LoginResult> complete2faStatic(
    String baseUrl,
    String partialToken,
    String code, {
    bool allowSelfSigned = false,
  }) async {
    final base = baseUrl.trimRight().replaceAll(RegExp(r'/$'), '');
    final client = _makeClient(allowSelfSigned);
    try {
      final resp = await client
          .post(
            Uri.parse('$base/api/auth/2fa/complete'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'partial_token': partialToken, 'code': code}),
          )
          .timeout(_authTimeout);
      if (resp.statusCode == 200) {
        final body = jsonDecode(resp.body) as Map<String, dynamic>;
        return LoginResult(
          token: body['access_token'] as String,
          refreshToken: body['refresh_token'] as String?,
        );
      }
      String? detail;
      try {
        detail = (jsonDecode(resp.body) as Map<String, dynamic>)['detail'] as String?;
      } catch (_) {}
      throw Exception(detail ?? '2FA failed (${resp.statusCode})');
    } finally {
      client.close();
    }
  }

  /// Exchange a refresh token for a fresh access token + refresh token.
  /// Returns the updated [LoginResult] on success.
  /// Throws an [Exception] if the refresh token is invalid or expired.
  static Future<LoginResult> refreshTokenStatic(
    String baseUrl,
    String refreshToken, {
    bool allowSelfSigned = false,
  }) async {
    final base = baseUrl.trimRight().replaceAll(RegExp(r'/$'), '');
    final client = _makeClient(allowSelfSigned);
    try {
      final resp = await client
          .post(
            Uri.parse('$base/api/auth/refresh'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'refresh_token': refreshToken}),
          )
          .timeout(_authTimeout);
      if (resp.statusCode == 200) {
        final body = jsonDecode(resp.body) as Map<String, dynamic>;
        return LoginResult(
          token: body['access_token'] as String,
          refreshToken: body['refresh_token'] as String?,
        );
      }
      String? detail;
      try {
        detail = (jsonDecode(resp.body) as Map<String, dynamic>)['detail'] as String?;
      } catch (_) {}
      throw Exception(detail ?? 'Token refresh failed (${resp.statusCode})');
    } finally {
      client.close();
    }
  }

  static http.Client _makeClient(bool allowSelfSigned) {
    if (allowSelfSigned) {
      final inner = HttpClient()
        ..badCertificateCallback = (cert, host, port) => true;
      return IOClient(inner);
    }
    return http.Client();
  }

  // ── WebSocket lifecycle ───────────────────────────────────────────────────

  Future<void>? _connecting;

  Future<void> connect() {
    if (_channel != null) return Future.value();
    // Share an in-flight attempt: overlapping callers (e.g. app start and app
    // resume) would otherwise open a second socket and every event arrives twice.
    return _connecting ??= _connect().whenComplete(() => _connecting = null);
  }

  Future<void> _connect() async {
    try {
      final IOWebSocketChannel ch;
      if (allowSelfSigned) {
        final inner = HttpClient()
          ..badCertificateCallback = (cert, host, port) => true;
        final raw = await WebSocket.connect(_wsUrl, customClient: inner);
        ch = IOWebSocketChannel(raw);
      } else {
        ch = IOWebSocketChannel.connect(Uri.parse(_wsUrl));
      }
      _channel = ch;

      _wsSub = ch.stream.listen(
        _onMessage,
        onDone: _onDone,
        onError: (Object e) {
          if (!_disposed) _events.add(BEError(detail: e.toString()));
        },
        cancelOnError: false,
      );

      // Keep-alive ping every 30 s
      _pingTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        _send({'type': 'ping'});
      });
    } catch (e) {
      _channel = null;
      rethrow;
    }
  }

  void disconnect() {
    _pingTimer?.cancel();
    _pingTimer = null;
    _wsSub?.cancel();
    _wsSub = null;
    _channel?.sink.close();
    _channel = null;
  }

  void dispose() {
    _disposed = true;
    disconnect();
    _restClient.close();
    if (!_events.isClosed) _events.close();
  }

  void _send(Map<String, dynamic> data) {
    try {
      final payload = jsonEncode(data);
      DebugLogger.instance.logRequest('WS', 'SEND', _wsUrl, payload);
      _channel?.sink.add(payload);
    } catch (_) {}
  }

  void _onMessage(dynamic raw) {
    if (_disposed) return;
    try {
      DebugLogger.instance.logResponse('WS', _wsUrl, null, raw as String);
      final msg = jsonDecode(raw) as Map<String, dynamic>;
      switch (msg['type'] as String?) {
        case 'generation_start':
          _events.add(BEGenerationStart(
            conversationId: msg['conversation_id'] as String,
            messageId: msg['message_id'] as String,
          ));
        case 'token':
          _events.add(BEToken(
            conversationId: msg['conversation_id'] as String,
            messageId: msg['message_id'] as String,
            content: msg['content'] as String,
          ));
        case 'prompt_progress':
          final progress = PromptProgress.tryParse(msg);
          if (progress != null) {
            _events.add(BEPromptProgress(
              conversationId: msg['conversation_id'] as String,
              progress: progress,
            ));
          }
        case 'message_complete':
          final usage = msg['usage'] as Map<String, dynamic>?;
          _events.add(BEMessageComplete(
            conversationId: msg['conversation_id'] as String,
            message: msg['message'] as Map<String, dynamic>,
            promptTokens: usage?['prompt_tokens'] as int?,
            completionTokens: usage?['completion_tokens'] as int?,
          ));
        case 'error':
          _events.add(BEError(
            conversationId: msg['conversation_id'] as String?,
            detail: msg['detail'] as String? ?? 'Unknown error',
          ));
        case 'cancelled':
          _events.add(BECancelled(
            conversationId: msg['conversation_id'] as String,
          ));
        case 'tool_call':
          _events.add(BEToolCall(
            conversationId: msg['conversation_id'] as String,
            messageId: msg['message_id'] as String,
            callId: msg['call_id'] as String,
            name: msg['name'] as String,
            arguments: msg['arguments'] as String? ?? '{}',
            serverSide: msg['server_side'] as bool? ?? false,
          ));
        case 'tool_result':
          _events.add(BEToolResult(
            conversationId: msg['conversation_id'] as String,
            callId: msg['call_id'] as String,
            content: msg['content'] as String? ?? '',
          ));
        case 'compaction_start':
          _events.add(BECompaction(
            conversationId: msg['conversation_id'] as String,
            running: true,
          ));
        case 'conversation_compacted':
          _events.add(BECompaction(
            conversationId: msg['conversation_id'] as String,
            done: true,
            summary: msg['summary'] as String?,
            summaryUptoId: msg['summary_upto_id'] as String?,
            promptTokens: msg['prompt_tokens'] as int?,
          ));
        case 'compaction_failed':
          _events.add(BECompaction(
            conversationId: msg['conversation_id'] as String,
            detail: msg['detail'] as String?,
          ));
        case 'pong':
          break; // ignore keepalive replies
      }
    } catch (_) {}
  }

  void _onDone() {
    _channel = null;
    _pingTimer?.cancel();
    _pingTimer = null;
  }

  // ── Messaging ─────────────────────────────────────────────────────────────

  Future<void> ensureConnected() async {
    if (_channel == null) await connect();
  }

  Future<void> sendMessage(
    String conversationId,
    String content,
    List<String> images, {
    String? messageId,
    List<Map<String, dynamic>> tools = const [],
    String? memoryContext,
    String? clientDatetime,
    String? systemPrompt,
    List<String>? activeMcpServerIds,
    String? thinkingEffort,
  }) async {
    await ensureConnected();
    _send({
      'type': 'send_message',
      'conversation_id': conversationId,
      'content': content,
      'images': images,
      if (messageId != null) 'message_id': messageId,
      if (tools.isNotEmpty) 'tools': tools,
      if (memoryContext != null && memoryContext.isNotEmpty)
        'memory_context': memoryContext,
      if (clientDatetime != null) 'client_datetime': clientDatetime,
      if (systemPrompt != null) 'system_prompt': systemPrompt,
      if (activeMcpServerIds != null)
        'active_mcp_server_ids': activeMcpServerIds,
      if (thinkingEffort != null) 'thinking_effort': thinkingEffort,
    });
  }

  /// Send a tool-execution result back to the backend (MCP relay).
  Future<void> sendToolResult(
    String conversationId,
    String callId,
    String content, {
    bool isError = false,
  }) async {
    await ensureConnected();
    _send({
      'type': 'tool_result',
      'conversation_id': conversationId,
      'call_id': callId,
      'content': content,
      'is_error': isError,
    });
  }

  /// Asks the server to summarise the older part of the conversation now.
  /// [systemPrompt] and [tools] should match what a normal message sends so
  /// the server can reuse its prompt cache.
  Future<void> compactConversation(
    String conversationId, {
    String? systemPrompt,
    List<Map<String, dynamic>> tools = const [],
  }) async {
    await ensureConnected();
    _send({
      'type': 'compact',
      'conversation_id': conversationId,
      if (systemPrompt != null) 'system_prompt': systemPrompt,
      if (tools.isNotEmpty) 'tools': tools,
    });
  }

  /// Continues the reply [messageId] that stopped at the max-tokens limit.
  /// The server streams the new text into the same message.
  Future<void> continueMessage(
    String conversationId,
    String messageId, {
    List<Map<String, dynamic>> tools = const [],
    String? systemPrompt,
    List<String>? activeMcpServerIds,
    String? thinkingEffort,
  }) async {
    await ensureConnected();
    _send({
      'type': 'continue_message',
      'conversation_id': conversationId,
      'message_id': messageId,
      if (tools.isNotEmpty) 'tools': tools,
      if (systemPrompt != null) 'system_prompt': systemPrompt,
      if (activeMcpServerIds != null)
        'active_mcp_server_ids': activeMcpServerIds,
      if (thinkingEffort != null) 'thinking_effort': thinkingEffort,
    });
  }

  void cancelGeneration(String conversationId) {
    _send({'type': 'cancel', 'conversation_id': conversationId});
  }

  // ── REST: App updates ─────────────────────────────────────────────────────

  /// Newest Android build the server can hand out, or null if updates are
  /// not set up on the server.
  Future<Map<String, dynamic>?> fetchAndroidUpdateInfo() async {
    final resp = await _httpClient()
        .get(Uri.parse('$_base/api/app/update/android'), headers: _headers)
        .timeout(const Duration(seconds: 20));
    if (resp.statusCode == 404) return null; // older server without updates
    _check(resp);
    final body = jsonDecode(resp.body) as Map<String, dynamic>;
    return body['available'] == true ? body : null;
  }

  /// Downloads the newest APK into [target]. [onProgress] gets 0..1, or null
  /// while the size is unknown (the server may still be fetching it).
  Future<void> downloadAndroidUpdate(
    File target, {
    void Function(double? progress)? onProgress,
  }) async {
    final req =
        http.Request('GET', Uri.parse('$_base/api/app/update/android/apk'))
          ..headers.addAll(_headers);
    final resp =
        await _httpClient().send(req).timeout(const Duration(minutes: 5));
    if (resp.statusCode >= 400) {
      _check(await http.Response.fromStream(resp));
    }
    final total = resp.contentLength;
    var received = 0;
    final sink = target.openWrite();
    try {
      await for (final chunk
          in resp.stream.timeout(const Duration(minutes: 2))) {
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(total != null && total > 0 ? received / total : null);
      }
    } finally {
      await sink.close();
    }
    if (total != null && received != total) {
      throw Exception('Download incomplete ($received of $total bytes)');
    }
  }

  // ── REST: Conversations ───────────────────────────────────────────────────

  Future<List<Conversation>> fetchConversations() async {
    final resp = await _httpClient()
        .get(Uri.parse('$_base/api/conversations'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    _check(resp);
    final list = jsonDecode(resp.body) as List<dynamic>;
    return list.map((j) => _convFromJson(j as Map<String, dynamic>)).toList();
  }

  Future<Conversation> fetchConversation(String id) async {
    final resp = await _httpClient()
        .get(Uri.parse('$_base/api/conversations/$id'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    _check(resp);
    return _convFromJson(jsonDecode(resp.body) as Map<String, dynamic>,
        withMessages: true);
  }

  Future<Conversation> createConversation({
    String? id,
    String title = 'New Chat',
    bool isSecret = false,
    int? userBubbleColor,
    int? assistantBubbleColor,
  }) async {
    final resp = await _httpClient()
        .post(
          Uri.parse('$_base/api/conversations'),
          headers: _headers,
          body: jsonEncode({
            'title': title,
            if (id != null) 'id': id,
            'is_secret': isSecret,
            if (userBubbleColor != null) 'user_bubble_color': userBubbleColor,
            if (assistantBubbleColor != null)
              'assistant_bubble_color': assistantBubbleColor,
          }),
        )
        .timeout(const Duration(seconds: 15));
    _check(resp);
    return _convFromJson(jsonDecode(resp.body) as Map<String, dynamic>);
  }

  Future<void> patchConversation(String id, Map<String, dynamic> fields) async {
    final resp = await _httpClient()
        .patch(
          Uri.parse('$_base/api/conversations/$id'),
          headers: _headers,
          body: jsonEncode(fields),
        )
        .timeout(const Duration(seconds: 15));
    _check(resp);
  }

  Future<void> renameConversation(String id, String title) =>
      patchConversation(id, {'title': title});

  Future<void> deleteConversation(String id) async {
    final resp = await _httpClient()
        .delete(Uri.parse('$_base/api/conversations/$id'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 204 && resp.statusCode != 404) {
      throw Exception('Delete failed: ${resp.statusCode}');
    }
  }

  Future<void> addMessage(String convId, Message msg) async {
    final body = <String, dynamic>{
      'id': msg.id,
      'role': msg.role.name,
      'content': msg.content,
      'images': msg.images,
      if (msg.toolCallId != null) 'tool_call_id': msg.toolCallId,
      if (msg.toolCalls != null)
        'tool_calls': msg.toolCalls!.map((t) => t.toApiJson()).toList(),
    };
    final resp = await _httpClient()
        .post(
          Uri.parse('$_base/api/conversations/$convId/messages'),
          headers: _headers,
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 15));
    _check(resp);
  }

  Future<void> deleteMessage(String convId, String msgId) async {
    final resp = await _httpClient()
        .delete(
          Uri.parse('$_base/api/conversations/$convId/messages/$msgId'),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 15));
    if (resp.statusCode != 204 && resp.statusCode != 404) {
      throw Exception('Delete failed: ${resp.statusCode}');
    }
  }

  // ── REST: Logout ──────────────────────────────────────────────────────────

  /// Revoke [refreshToken] on the server (best-effort — never throws).
  /// Call this before clearing the stored tokens client-side so the server
  /// can invalidate the token and detect re-use attacks.
  Future<void> logout({required String refreshToken}) async {
    if (refreshToken.isEmpty) return;
    try {
      await _httpClient()
          .post(
            Uri.parse('$_base/api/auth/logout'),
            headers: _headers,
            body: jsonEncode({'refresh_token': refreshToken}),
          )
          .timeout(const Duration(seconds: 10));
    } catch (_) {
      // Best-effort — never block a logout on a server error.
    }
  }

  // ── REST: Settings ────────────────────────────────────────────────────────

  Future<Map<String, dynamic>> fetchSettings() async {
    final resp = await _httpClient()
        .get(Uri.parse('$_base/api/settings'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    _check(resp);
    return (jsonDecode(resp.body) as Map<String, dynamic>)['data']
        as Map<String, dynamic>;
  }

  Future<void> pushSettings(Map<String, dynamic> data) async {
    final resp = await _httpClient()
        .put(
          Uri.parse('$_base/api/settings'),
          headers: _headers,
          body: jsonEncode({'data': data}),
        )
        .timeout(const Duration(seconds: 15));
    _check(resp);
  }

  /// Asks the backend to generate a title for [convId] based on [firstMessage].
  /// The backend calls the LLM, persists the result, and returns the title.
  Future<String> generateTitle(String convId, String firstMessage) async {
    final resp = await _httpClient()
        .post(
          Uri.parse('$_base/api/conversations/$convId/generate-title'),
          headers: _headers,
          body: jsonEncode({'first_message': firstMessage}),
        )
        .timeout(const Duration(seconds: 15));
    _check(resp);
    return (jsonDecode(resp.body) as Map<String, dynamic>)['title'] as String;
  }

  // ── REST: 2FA management (requires auth) ─────────────────────────────────

  /// Generate a new TOTP secret for this account. 2FA is NOT yet active until
  /// [confirm2fa] is called with a valid code.
  Future<TotpSetup> setup2fa() async {
    final resp = await _httpClient()
        .post(Uri.parse('$_base/api/auth/2fa/setup'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    _check(resp);
    final body = jsonDecode(resp.body) as Map<String, dynamic>;
    return TotpSetup(
      secret: body['secret'] as String,
      uri: body['uri'] as String,
    );
  }

  /// Confirm the first TOTP code to enable 2FA on the account.
  Future<void> confirm2fa(String code) async {
    final resp = await _httpClient()
        .post(
          Uri.parse('$_base/api/auth/2fa/confirm'),
          headers: _headers,
          body: jsonEncode({'code': code}),
        )
        .timeout(const Duration(seconds: 15));
    _check(resp);
  }

  /// Disable 2FA — requires a valid current TOTP code.
  Future<void> disable2fa(String code) async {
    final resp = await _httpClient()
        .post(
          Uri.parse('$_base/api/auth/2fa/disable'),
          headers: _headers,
          body: jsonEncode({'code': code}),
        )
        .timeout(const Duration(seconds: 15));
    _check(resp);
  }

  /// Returns true if 2FA is currently enabled for the authenticated user.
  Future<bool> get2faStatus() async {
    final resp = await _httpClient()
        .get(Uri.parse('$_base/api/auth/2fa/status'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    _check(resp);
    return (jsonDecode(resp.body) as Map<String, dynamic>)['totp_enabled']
            as bool? ??
        false;
  }

  // ── REST: Models ──────────────────────────────────────────────────────────

  Future<List<String>> fetchModels() async {
    final resp = await _httpClient()
        .get(Uri.parse('$_base/api/models'), headers: _headers)
        .timeout(const Duration(seconds: 15));
    _check(resp);
    final data = jsonDecode(resp.body) as Map<String, dynamic>;
    final list = data['data'] as List<dynamic>;
    return list.map((m) => m['id'] as String).toList();
  }

  // ── Helpers ───────────────────────────────────────────────────────────────

  void _check(http.Response resp) {
    if (resp.statusCode >= 400) {
      String? detail;
      try {
        detail = (jsonDecode(resp.body) as Map<String, dynamic>)['detail']
            as String?;
      } catch (_) {}
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        throw BackendAuthException(
            resp.statusCode, detail ?? 'HTTP ${resp.statusCode}');
      }
      throw Exception(detail ?? 'HTTP ${resp.statusCode}');
    }
  }

  /// Parse a backend (snake_case) conversation JSON into a [Conversation].
  static Conversation _convFromJson(
    Map<String, dynamic> j, {
    bool withMessages = false,
  }) {
    final messagesRaw = j['messages'] as List<dynamic>? ?? [];
    final messages = withMessages
        ? messagesRaw
            .map((m) => _msgFromJson(m as Map<String, dynamic>))
            .toList()
        : <Message>[];

    // Second pass: derive toolName for tool-result messages by looking up the
    // call id in preceding assistant tool-call messages.  toolName is not
    // persisted on the backend — it's a display-only field computed here.
    if (withMessages && messages.isNotEmpty) {
      final callNames = <String, String>{};
      for (final msg in messages) {
        if (msg.hasToolCalls) {
          for (final tc in msg.toolCalls!) {
            if (tc.id.isNotEmpty && tc.name.isNotEmpty) {
              callNames[tc.id] = tc.name;
            }
          }
        }
      }
      for (int i = 0; i < messages.length; i++) {
        final msg = messages[i];
        if (msg.isToolResult &&
            msg.toolCallId != null &&
            msg.toolName == null) {
          final name = callNames[msg.toolCallId!];
          if (name != null) {
            messages[i] = Message(
              id: msg.id,
              role: msg.role,
              content: msg.content,
              toolCallId: msg.toolCallId,
              toolName: name,
              images: msg.images,
            );
          }
        }
      }
    }

    return Conversation(
      id: j['id'] as String,
      title: j['title'] as String,
      messages: messages,
      createdAt: DateTime.parse(j['created_at'] as String),
      updatedAt: DateTime.parse(j['updated_at'] as String),
      isSecret: j['is_secret'] as bool? ?? false,
      userBubbleColor: j['user_bubble_color'] as int?,
      assistantBubbleColor: j['assistant_bubble_color'] as int?,
      lastPromptTokens: j['last_prompt_tokens'] as int?,
      summary: j['summary'] as String?,
      summaryUptoId: j['summary_upto_id'] as String?,
      thinkingEffort: j['thinking_effort'] as String?,
      isGenerating: j['is_generating'] as bool? ?? false,
    );
  }

  /// Parse a backend (snake_case) message JSON into a [Message].
  static Message _msgFromJson(Map<String, dynamic> j) {
    final roleStr = j['role'] as String? ?? 'user';
    final role = Role.values.firstWhere(
      (r) => r.name == roleStr,
      orElse: () => Role.user,
    );
    // tool_calls are stored in OpenAI wire format on the backend.
    final rawCalls = j['tool_calls'] as List<dynamic>?;
    final toolCalls = rawCalls
        ?.map((t) => ToolCall.fromApiJson(t as Map<String, dynamic>))
        .where((tc) => tc.id.isNotEmpty)
        .toList();
    return Message(
      id: j['id'] as String,
      role: role,
      content: j['content'] as String? ?? '',
      toolCallId: j['tool_call_id'] as String?,
      toolCalls: (toolCalls != null && toolCalls.isNotEmpty) ? toolCalls : null,
      truncated: j['truncated'] as bool? ?? false,
      images:
          (j['images'] as List<dynamic>?)?.map((e) => e as String).toList() ??
              const [],
    );
  }
}
