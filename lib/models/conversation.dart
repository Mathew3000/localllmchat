import 'package:uuid/uuid.dart';
import 'message.dart';

class Conversation {
  final String id;
  String title;
  final List<Message> messages;
  final DateTime createdAt;
  DateTime updatedAt;
  bool isSecret;
  /// Bubble colour for user messages (ARGB int). Null = theme default.
  int? userBubbleColor;
  /// Bubble colour for assistant messages (ARGB int). Null = theme default.
  int? assistantBubbleColor;
  /// Last known prompt-token count for this conversation.  Persisted so the
  /// context-usage ring survives restarts and syncs across devices.
  int? lastPromptTokens;
  /// The [Personality] assigned to this conversation. Set at creation and
  /// locked once the first message is sent. Null only for legacy chats
  /// (migrated to the default personality on first load).
  String? personalityId;
  /// Backend context compaction: the AI sees [summary] instead of every
  /// message up to and including [summaryUptoId]. The chat itself still
  /// shows all messages. Null when nothing was compacted.
  String? summary;
  String? summaryUptoId;
  /// Thinking level for this chat ('default', 'off', 'low', 'medium', 'high',
  /// 'max'). Null = the default from the settings.
  String? thinkingEffort;
  /// Transient: true when the backend reports that a generation is actively
  /// in progress for this conversation.  Never stored locally.
  bool isGenerating;

  Conversation({
    String? id,
    String? title,
    List<Message>? messages,
    DateTime? createdAt,
    DateTime? updatedAt,
    this.isSecret = false,
    this.userBubbleColor,
    this.assistantBubbleColor,
    this.lastPromptTokens,
    this.personalityId,
    this.summary,
    this.summaryUptoId,
    this.thinkingEffort,
    this.isGenerating = false,
  })  : id = id ?? const Uuid().v4(),
        title = title ?? 'New Chat',
        messages = messages ?? [],
        createdAt = createdAt ?? DateTime.now(),
        updatedAt = updatedAt ?? DateTime.now();

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'messages': messages.map((m) => m.toStorageJson()).toList(),
        'createdAt': createdAt.toIso8601String(),
        'updatedAt': updatedAt.toIso8601String(),
        'isSecret': isSecret,
        'userBubbleColor': userBubbleColor,
        'assistantBubbleColor': assistantBubbleColor,
        'lastPromptTokens': lastPromptTokens,
        'personalityId': personalityId,
        'thinkingEffort': thinkingEffort,
      };

  factory Conversation.fromJson(Map<String, dynamic> json) => Conversation(
        id: json['id'] as String,
        title: json['title'] as String,
        messages: (json['messages'] as List<dynamic>)
            .map((m) => Message.fromStorageJson(m as Map<String, dynamic>))
            .toList(),
        createdAt: DateTime.parse(json['createdAt'] as String),
        updatedAt: DateTime.parse(json['updatedAt'] as String),
        isSecret: json['isSecret'] as bool? ?? false,
        userBubbleColor: json['userBubbleColor'] as int?,
        assistantBubbleColor: json['assistantBubbleColor'] as int?,
        lastPromptTokens: json['lastPromptTokens'] as int?,
        personalityId: json['personalityId'] as String?,
        thinkingEffort: json['thinkingEffort'] as String?,
      );

  String get preview {
    final userMessages = messages.where((m) => m.role == Role.user);
    if (userMessages.isEmpty) return 'Empty chat';
    final first = userMessages.first.content;
    return first.length > 60 ? '${first.substring(0, 60)}…' : first;
  }
}
