import 'mcp_server.dart';
import 'personality.dart';

class AppSettings {
  final String baseUrlHome;
  final String baseUrlAway;
  /// True → use [baseUrlAway]; false → use [baseUrlHome].
  final bool useAwayUrl;
  final String apiKey;
  final String selectedModel;

  /// Which AI endpoint the LoomChat server uses: 'custom' (the address
  /// above, e.g. llama.cpp) or 'openrouter'. The OpenRouter fields below are
  /// kept separately so switching back and forth loses nothing.
  final String llmProvider;
  final String openRouterApiKey;
  /// OpenRouter model id, e.g. "qwen/qwen3-235b-a22b".
  final String openRouterModel;
  /// Comma-separated OpenRouter provider slugs, e.g. "deepinfra, together".
  /// Empty = OpenRouter picks.
  final String openRouterProvider;
  final String systemPrompt;
  final double temperature;
  final int maxTokens;
  /// SHA-256 hash of the secret-chat password. Empty = feature disabled.
  final String secretPasswordHash;
  /// ARGB colour value for the chat background. Null = theme default.
  final int? backgroundColor;
  /// Default ARGB colour for user message bubbles. Null = theme default.
  final int? defaultUserBubbleColor;
  /// Default ARGB colour for assistant message bubbles. Null = theme default.
  final int? defaultAssistantBubbleColor;
  /// ARGB colour used as the background for inline highlights (==text== / <mark>).
  /// Null = default amber (#FFD000).
  final int? highlightColor;
  /// LLM request timeout in seconds. Default 300 s (5 min).
  final int requestTimeoutSeconds;
  /// All configured MCP servers.
  final List<McpServer> mcpServers;

  /// The LoomChat server talks to OpenRouter (only offered in server mode).
  bool get usesOpenRouter => llmProvider == 'openrouter' && useBackend;

  // ── Personalities ──────────────────────────────────────────────────────────
  /// All defined personalities. Always contains at least one entry after
  /// the first launch (auto-migration creates a "Default" personality).
  final List<Personality> personalities;
  /// ID of the personality pre-selected when a new conversation is created.
  final String defaultPersonalityId;

  // ── Sync settings ──────────────────────────────────────────────────────────
  /// Base URL of the self-hosted sync server, e.g. http://192.168.1.10:8080
  final String syncUrl;
  /// Username on the sync server.
  final String syncUsername;
  /// JWT access token (stored locally; excluded from sync payload).
  final String syncAccessToken;
  /// Refresh token (stored locally; excluded from sync payload).
  final String syncRefreshToken;
  /// ISO-8601 timestamp of last successful sync. Null = never synced.
  final String syncLastAt;

  // ── Auto-sync settings ────────────────────────────────────────────────────
  /// When true a periodic timer triggers sync automatically.
  /// Device-local — excluded from sync payload.
  final bool autoSyncEnabled;

  /// How often auto-sync fires, in minutes.
  final int autoSyncIntervalMinutes;

  // ── Context injection ──────────────────────────────────────────────────────
  /// When true, the current date & time is appended to the system prompt
  /// before every request so the model always knows what time it is.
  final bool injectDateTime;

  /// When true, assistant `<think>…</think>` blocks from previous turns are
  /// preserved in the conversation history sent to the LLM.
  ///
  /// Sent as a `reasoning_content` field on the assistant message (OpenAI
  /// format supported by vLLM / SGLang) rather than in `content`, so servers
  /// that don't understand it simply ignore the extra field.
  /// Useful for Qwen3, DeepSeek-R1, and other reasoning models where
  /// continuity of thought improves multi-turn quality.
  final bool preserveThinking;

  /// Default thinking level for chats that haven't picked one:
  /// 'default' (leave it to the server), 'off', 'low', 'medium', 'high' or
  /// 'max'.
  final String thinkingEffort;

  /// The model's context window size in tokens, used to render the
  /// context-usage progress indicator in the chat header.
  final int contextWindowTokens;

  // ── Debug settings ─────────────────────────────────────────────────────────
  /// When true, all raw HTTP traffic is written to [debugLogPath].
  /// Excluded from sync — this is a per-device developer setting.
  final bool debugLogging;

  /// Folder path where debug log files are written. Empty = not configured.
  final String debugLogPath;

  // ── Backend generation server ──────────────────────────────────────────────
  /// When true, all generation goes through the backend server instead of
  /// calling the LLM API directly.  Device-local — excluded from sync.
  final bool useBackend;
  /// Base URL of the backend server, e.g. https://192.168.1.50
  /// Device-local — excluded from sync.
  final String backendUrl;
  /// JWT access token for the backend server.  Device-local — excluded from sync.
  final String backendToken;
  /// JWT refresh token for the backend server (30-day lifetime).
  /// Used to silently obtain a new access token when the current one expires.
  /// Device-local — excluded from sync.
  final String backendRefreshToken;
  /// When true, TLS certificate errors are ignored (for self-signed LAN certs).
  /// Device-local — excluded from sync.
  final bool backendAllowSelfSigned;
  /// Away URL for the backend server (VPN / Tailscale).  Used automatically
  /// when [backendUrl] (home) is unreachable.  Device-local — excluded from sync.
  final String backendAwayUrl;

  // ── Direct API TLS ────────────────────────────────────────────────────────
  /// When true, TLS certificate errors are ignored for all direct LLM API
  /// connections (fetchModels, fetchTitle, streamChat, etc.).
  /// Device-local — excluded from sync.
  final bool allowSelfSigned;

  // ── Built-in file MCP ──────────────────────────────────────────────────────
  /// When true, a folder-picker button is shown in the chat input.
  /// Once the user selects a folder, a built-in filesystem MCP service is
  /// activated and the LLM can browse/read files inside that folder.
  /// The selected folder itself is session-only (not persisted).
  final bool fileMcpEnabled;

  const AppSettings({
    this.baseUrlHome = 'http://192.168.1.1:5000/v1',
    this.baseUrlAway = '',
    this.useAwayUrl = false,
    this.apiKey = '',
    this.selectedModel = '',
    this.llmProvider = 'custom',
    this.openRouterApiKey = '',
    this.openRouterModel = '',
    this.openRouterProvider = '',
    this.systemPrompt =
        'You are a helpful, harmless, and honest AI assistant.',
    this.temperature = 0.7,
    this.maxTokens = 2048,
    this.secretPasswordHash = '',
    this.backgroundColor,
    this.defaultUserBubbleColor,
    this.defaultAssistantBubbleColor,
    this.highlightColor,
    this.requestTimeoutSeconds = 300,
    this.mcpServers = const [],
    this.personalities = const [],
    this.defaultPersonalityId = '',
    this.syncUrl = '',
    this.syncUsername = '',
    this.syncAccessToken = '',
    this.syncRefreshToken = '',
    this.syncLastAt = '',
    this.autoSyncEnabled = false,
    this.autoSyncIntervalMinutes = 30,
    this.injectDateTime = false,
    this.preserveThinking = false,
    this.thinkingEffort = 'default',
    this.contextWindowTokens = 32768,
    this.debugLogging = false,
    this.debugLogPath = '',
    this.useBackend = false,
    this.backendUrl = '',
    this.backendToken = '',
    this.backendRefreshToken = '',
    this.backendAllowSelfSigned = false,
    this.backendAwayUrl = '',
    this.allowSelfSigned = false,
    this.fileMcpEnabled = false,
  });

  /// The URL that is currently active based on [useAwayUrl].
  String get activeBaseUrl =>
      (useAwayUrl && baseUrlAway.isNotEmpty) ? baseUrlAway : baseUrlHome;

  /// True when at least one server is enabled.
  bool get mcpEnabled => mcpServers.any((s) => s.enabled);

  // Sentinel used so copyWith can distinguish "set to null" from "not provided".
  static const Object _unset = Object();

  AppSettings copyWith({
    String? baseUrlHome,
    String? baseUrlAway,
    bool? useAwayUrl,
    String? apiKey,
    String? llmProvider,
    String? openRouterApiKey,
    String? openRouterModel,
    String? openRouterProvider,
    String? selectedModel,
    String? systemPrompt,
    double? temperature,
    int? maxTokens,
    String? secretPasswordHash,
    Object? backgroundColor = _unset,
    Object? defaultUserBubbleColor = _unset,
    Object? defaultAssistantBubbleColor = _unset,
    Object? highlightColor = _unset,
    int? requestTimeoutSeconds,
    List<McpServer>? mcpServers,
    List<Personality>? personalities,
    String? defaultPersonalityId,
    String? syncUrl,
    String? syncUsername,
    String? syncAccessToken,
    String? syncRefreshToken,
    String? syncLastAt,
    bool? autoSyncEnabled,
    int? autoSyncIntervalMinutes,
    bool? injectDateTime,
    bool? preserveThinking,
    String? thinkingEffort,
    int? contextWindowTokens,
    bool? debugLogging,
    String? debugLogPath,
    bool? useBackend,
    String? backendUrl,
    String? backendToken,
    String? backendRefreshToken,
    bool? backendAllowSelfSigned,
    String? backendAwayUrl,
    bool? allowSelfSigned,
    bool? fileMcpEnabled,
  }) =>
      AppSettings(
        baseUrlHome: baseUrlHome ?? this.baseUrlHome,
        baseUrlAway: baseUrlAway ?? this.baseUrlAway,
        useAwayUrl: useAwayUrl ?? this.useAwayUrl,
        apiKey: apiKey ?? this.apiKey,
        llmProvider: llmProvider ?? this.llmProvider,
        openRouterApiKey: openRouterApiKey ?? this.openRouterApiKey,
        openRouterModel: openRouterModel ?? this.openRouterModel,
        openRouterProvider: openRouterProvider ?? this.openRouterProvider,
        selectedModel: selectedModel ?? this.selectedModel,
        systemPrompt: systemPrompt ?? this.systemPrompt,
        temperature: temperature ?? this.temperature,
        maxTokens: maxTokens ?? this.maxTokens,
        secretPasswordHash: secretPasswordHash ?? this.secretPasswordHash,
        backgroundColor: identical(backgroundColor, _unset)
            ? this.backgroundColor
            : backgroundColor as int?,
        defaultUserBubbleColor: identical(defaultUserBubbleColor, _unset)
            ? this.defaultUserBubbleColor
            : defaultUserBubbleColor as int?,
        defaultAssistantBubbleColor:
            identical(defaultAssistantBubbleColor, _unset)
                ? this.defaultAssistantBubbleColor
                : defaultAssistantBubbleColor as int?,
        highlightColor: identical(highlightColor, _unset)
            ? this.highlightColor
            : highlightColor as int?,
        requestTimeoutSeconds:
            requestTimeoutSeconds ?? this.requestTimeoutSeconds,
        mcpServers: mcpServers ?? this.mcpServers,
        personalities: personalities ?? this.personalities,
        defaultPersonalityId: defaultPersonalityId ?? this.defaultPersonalityId,
        syncUrl: syncUrl ?? this.syncUrl,
        syncUsername: syncUsername ?? this.syncUsername,
        syncAccessToken: syncAccessToken ?? this.syncAccessToken,
        syncRefreshToken: syncRefreshToken ?? this.syncRefreshToken,
        syncLastAt: syncLastAt ?? this.syncLastAt,
        autoSyncEnabled: autoSyncEnabled ?? this.autoSyncEnabled,
        autoSyncIntervalMinutes: autoSyncIntervalMinutes ?? this.autoSyncIntervalMinutes,
        injectDateTime: injectDateTime ?? this.injectDateTime,
        preserveThinking: preserveThinking ?? this.preserveThinking,
        thinkingEffort: thinkingEffort ?? this.thinkingEffort,
        contextWindowTokens: contextWindowTokens ?? this.contextWindowTokens,
        debugLogging: debugLogging ?? this.debugLogging,
        debugLogPath: debugLogPath ?? this.debugLogPath,
        useBackend: useBackend ?? this.useBackend,
        backendUrl: backendUrl ?? this.backendUrl,
        backendToken: backendToken ?? this.backendToken,
        backendRefreshToken: backendRefreshToken ?? this.backendRefreshToken,
        backendAllowSelfSigned:
            backendAllowSelfSigned ?? this.backendAllowSelfSigned,
        backendAwayUrl: backendAwayUrl ?? this.backendAwayUrl,
        allowSelfSigned: allowSelfSigned ?? this.allowSelfSigned,
        fileMcpEnabled: fileMcpEnabled ?? this.fileMcpEnabled,
      );

  Map<String, dynamic> toJson() => {
        'baseUrlHome': baseUrlHome,
        'baseUrlAway': baseUrlAway,
        'useAwayUrl': useAwayUrl,
        'apiKey': apiKey,
        'llmProvider': llmProvider,
        'openRouterApiKey': openRouterApiKey,
        'openRouterModel': openRouterModel,
        'openRouterProvider': openRouterProvider,
        'selectedModel': selectedModel,
        'systemPrompt': systemPrompt,
        'temperature': temperature,
        'maxTokens': maxTokens,
        'secretPasswordHash': secretPasswordHash,
        'backgroundColor': backgroundColor,
        'defaultUserBubbleColor': defaultUserBubbleColor,
        'defaultAssistantBubbleColor': defaultAssistantBubbleColor,
        'highlightColor': highlightColor,
        'requestTimeoutSeconds': requestTimeoutSeconds,
        'mcpServers': mcpServers.map((s) => s.toJson()).toList(),
        'personalities': personalities.map((p) => p.toJson()).toList(),
        'defaultPersonalityId': defaultPersonalityId,
        'syncUrl': syncUrl,
        'syncUsername': syncUsername,
        'syncAccessToken': syncAccessToken,
        'syncRefreshToken': syncRefreshToken,
        'syncLastAt': syncLastAt,
        'autoSyncEnabled': autoSyncEnabled,
        'autoSyncIntervalMinutes': autoSyncIntervalMinutes,
        'injectDateTime': injectDateTime,
        'preserveThinking': preserveThinking,
        'thinkingEffort': thinkingEffort,
        'contextWindowTokens': contextWindowTokens,
        'debugLogging': debugLogging,
        'debugLogPath': debugLogPath,
        'useBackend': useBackend,
        'backendUrl': backendUrl,
        'backendToken': backendToken,
        'backendRefreshToken': backendRefreshToken,
        'backendAllowSelfSigned': backendAllowSelfSigned,
        'backendAwayUrl': backendAwayUrl,
        'allowSelfSigned': allowSelfSigned,
        'fileMcpEnabled': fileMcpEnabled,
      };

  /// Settings JSON for the sync payload — excludes device-specific credentials
  /// so tokens and last-sync timestamps are not overwritten on other devices.
  Map<String, dynamic> toSyncJson() {
    final j = toJson();
    // Exclude device-specific fields that should not overwrite other devices.
    j.remove('syncAccessToken');
    j.remove('syncRefreshToken');
    j.remove('syncLastAt');
    j.remove('autoSyncEnabled');
    j.remove('autoSyncIntervalMinutes');
    j.remove('debugLogging');
    j.remove('debugLogPath');
    // Backend credentials are device-local — never sync them.
    j.remove('useBackend');
    j.remove('backendUrl');
    j.remove('backendToken');
    j.remove('backendRefreshToken');
    j.remove('backendAllowSelfSigned');
    j.remove('backendAwayUrl');
    // Direct API TLS bypass is device-local.
    j.remove('allowSelfSigned');
    // File MCP enabled flag is device-local (folder paths differ per device).
    j.remove('fileMcpEnabled');
    return j;
  }

  factory AppSettings.fromJson(Map<String, dynamic> json) {
    // ── Migrate old single-server config ────────────────────────────────────
    List<McpServer> mcpServers;
    if (json['mcpServers'] != null) {
      mcpServers = (json['mcpServers'] as List<dynamic>)
          .map((e) => McpServer.fromJson(e as Map<String, dynamic>))
          .toList();
    } else {
      final oldUrl = json['mcpBaseUrl'] as String? ?? '';
      final oldEnabled = json['mcpEnabled'] as bool? ?? false;
      mcpServers = (oldUrl.isNotEmpty && oldEnabled)
          ? [McpServer(name: 'MCP Server', baseUrlHome: oldUrl)]
          : [];
    }

    return AppSettings(
      // Migrate old 'baseUrl' key → baseUrlHome
      baseUrlHome: json['baseUrlHome'] as String? ??
          json['baseUrl'] as String? ??
          'http://192.168.1.1:5000/v1',
      baseUrlAway: json['baseUrlAway'] as String? ?? '',
      useAwayUrl: json['useAwayUrl'] as bool? ?? false,
      apiKey: json['apiKey'] as String? ?? '',
      llmProvider: json['llmProvider'] as String? ?? 'custom',
      openRouterApiKey: json['openRouterApiKey'] as String? ?? '',
      openRouterModel: json['openRouterModel'] as String? ?? '',
      openRouterProvider: json['openRouterProvider'] as String? ?? '',
      selectedModel: json['selectedModel'] as String? ?? '',
      systemPrompt: json['systemPrompt'] as String? ??
          'You are a helpful, harmless, and honest AI assistant.',
      temperature: (json['temperature'] as num?)?.toDouble() ?? 0.7,
      maxTokens: json['maxTokens'] as int? ?? 2048,
      secretPasswordHash: json['secretPasswordHash'] as String? ?? '',
      backgroundColor: json['backgroundColor'] as int?,
      defaultUserBubbleColor: json['defaultUserBubbleColor'] as int?,
      defaultAssistantBubbleColor:
          json['defaultAssistantBubbleColor'] as int?,
      highlightColor: json['highlightColor'] as int?,
      requestTimeoutSeconds:
          json['requestTimeoutSeconds'] as int? ?? 300,
      mcpServers: mcpServers,
      personalities: (json['personalities'] as List<dynamic>? ?? [])
          .map((e) => Personality.fromJson(e as Map<String, dynamic>))
          .toList(),
      defaultPersonalityId: json['defaultPersonalityId'] as String? ?? '',
      syncUrl: json['syncUrl'] as String? ?? '',
      syncUsername: json['syncUsername'] as String? ?? '',
      syncAccessToken: json['syncAccessToken'] as String? ?? '',
      syncRefreshToken: json['syncRefreshToken'] as String? ?? '',
      syncLastAt: json['syncLastAt'] as String? ?? '',
      autoSyncEnabled: json['autoSyncEnabled'] as bool? ?? false,
      autoSyncIntervalMinutes: json['autoSyncIntervalMinutes'] as int? ?? 30,
      injectDateTime: json['injectDateTime'] as bool? ?? false,
      preserveThinking: json['preserveThinking'] as bool? ?? false,
      thinkingEffort: json['thinkingEffort'] as String? ?? 'default',
      contextWindowTokens: json['contextWindowTokens'] as int? ?? 32768,
      debugLogging: json['debugLogging'] as bool? ?? false,
      debugLogPath: json['debugLogPath'] as String? ?? '',
      useBackend: json['useBackend'] as bool? ?? false,
      backendUrl: json['backendUrl'] as String? ?? '',
      backendToken: json['backendToken'] as String? ?? '',
      backendRefreshToken: json['backendRefreshToken'] as String? ?? '',
      backendAllowSelfSigned:
          json['backendAllowSelfSigned'] as bool? ?? false,
      backendAwayUrl: json['backendAwayUrl'] as String? ?? '',
      allowSelfSigned: json['allowSelfSigned'] as bool? ?? false,
      fileMcpEnabled: json['fileMcpEnabled'] as bool? ?? false,
    );
  }
}
