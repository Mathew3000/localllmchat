import 'dart:convert';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_math_fork/flutter_math.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:url_launcher/url_launcher.dart';
import '../models/message.dart';
import 'friendly.dart';
import 'color_picker.dart' show onColor;

// ── Segment model ────────────────────────────────────────────────────────────

enum _SegmentKind { thinking, content }

class _Segment {
  final _SegmentKind kind;
  final String text;
  /// True when this thinking block has no closing </think> yet (still streaming).
  final bool open;
  const _Segment(this.kind, this.text, {this.open = false});
}

/// Splits [raw] into alternating content / thinking segments.
/// A `<think>` without a matching `</think>` is treated as an open (in-progress) block.
List<_Segment> _parseSegments(String raw) {
  final segments = <_Segment>[];
  int cursor = 0;

  while (cursor < raw.length) {
    final openIdx = raw.indexOf('<think>', cursor);
    if (openIdx == -1) {
      // Remaining text is plain content
      final tail = raw.substring(cursor);
      if (tail.isNotEmpty) segments.add(_Segment(_SegmentKind.content, tail));
      break;
    }

    // Content before <think>
    if (openIdx > cursor) {
      final before = raw.substring(cursor, openIdx);
      if (before.isNotEmpty) segments.add(_Segment(_SegmentKind.content, before));
    }

    final afterOpen = openIdx + '<think>'.length;
    final closeIdx = raw.indexOf('</think>', afterOpen);

    if (closeIdx == -1) {
      // Unclosed — still streaming inside think block
      final thinkText = raw.substring(afterOpen);
      segments.add(_Segment(_SegmentKind.thinking, thinkText, open: true));
      cursor = raw.length;
    } else {
      final thinkText = raw.substring(afterOpen, closeIdx);
      segments.add(_Segment(_SegmentKind.thinking, thinkText));
      cursor = closeIdx + '</think>'.length;
    }
  }

  return segments;
}

/// Returns the displayable text (think blocks stripped) for clipboard copy.
String _strippedContent(String raw) {
  return raw
      .replaceAll(RegExp(r'<think>[\s\S]*?</think>'), '')
      .replaceAll(RegExp(r'<think>[\s\S]*'), '')
      .trim();
}

// ── Markdown part model (text vs fenced code block) ──────────────────────────

sealed class _MdPart {
  const _MdPart();
}

class _MdText extends _MdPart {
  final String text;
  const _MdText(this.text);
}

class _MdCode extends _MdPart {
  final String language;
  final String code;
  const _MdCode(this.language, this.code);
}

/// Display math: `\[ … \]` or `$$ … $$`.
class _MdMath extends _MdPart {
  final String tex;
  const _MdMath(this.tex);
}

final _displayMathRe = RegExp(r'\\\[([\s\S]+?)\\\]|\$\$([\s\S]+?)\$\$');

/// Splits a markdown text part further at display-math blocks.
void _addTextWithMath(List<_MdPart> parts, String text) {
  int last = 0;
  for (final m in _displayMathRe.allMatches(text)) {
    if (m.start > last) {
      final before = text.substring(last, m.start);
      if (before.trim().isNotEmpty) parts.add(_MdText(before));
    }
    final tex = (m.group(1) ?? m.group(2) ?? '').trim();
    if (tex.isNotEmpty) parts.add(_MdMath(tex));
    last = m.end;
  }
  if (last < text.length) {
    final tail = text.substring(last);
    if (tail.trim().isNotEmpty) parts.add(_MdText(tail));
  }
}

/// Splits [src] into alternating plain-markdown and fenced code-block parts.
/// Incomplete fences (during streaming) fall through as plain text.
List<_MdPart> _splitMarkdownParts(String src) {
  final parts = <_MdPart>[];
  // Match ```lang\n...``` — non-greedy so multiple blocks are captured individually.
  final re = RegExp(r'```(\w*)\n([\s\S]*?)```');
  int last = 0;
  for (final m in re.allMatches(src)) {
    if (m.start > last) {
      _addTextWithMath(parts, src.substring(last, m.start));
    }
    parts.add(_MdCode(m.group(1) ?? '', m.group(2) ?? ''));
    last = m.end;
  }
  if (last < src.length) {
    _addTextWithMath(parts, src.substring(last));
  }
  return parts;
}

// ── Language → file extension map ────────────────────────────────────────────

String _langToExtension(String lang) {
  const map = <String, String>{
    'python': '.py',    'py': '.py',
    'javascript': '.js','js': '.js',
    'typescript': '.ts','ts': '.ts',
    'dart': '.dart',
    'java': '.java',
    'kotlin': '.kt',   'kt': '.kt',
    'swift': '.swift',
    'c': '.c',
    'cpp': '.cpp',     'c++': '.cpp',
    'csharp': '.cs',   'cs': '.cs',
    'go': '.go',
    'rust': '.rs',
    'ruby': '.rb',
    'php': '.php',
    'html': '.html',
    'css': '.css',
    'scss': '.scss',
    'json': '.json',
    'yaml': '.yaml',   'yml': '.yaml',
    'toml': '.toml',
    'xml': '.xml',
    'sql': '.sql',
    'sh': '.sh',       'bash': '.sh',  'shell': '.sh',
    'powershell': '.ps1', 'ps1': '.ps1',
    'r': '.r',
    'markdown': '.md', 'md': '.md',
    'dockerfile': '',
  };
  return map[lang.toLowerCase()] ?? '.txt';
}

// ── Public bubble widget ─────────────────────────────────────────────────────

class MessageBubble extends StatelessWidget {
  final Message message;
  /// Custom background colour for user bubbles. Null = theme default.
  final Color? userBubbleColor;
  /// Custom background colour for assistant bubbles. Null = theme default.
  final Color? assistantBubbleColor;
  /// Background colour for ==highlighted== / <mark> spans. Null = amber.
  final Color? highlightColor;
  /// Called when the user confirms deletion.
  /// [withResponse] is true when a user message is deleted together with
  /// the following AI response.
  final void Function(bool withResponse)? onDelete;
  /// Called to regenerate the response from this message onwards.
  final VoidCallback? onRegenerate;
  /// Shown when the reply was cut off at the length limit: lets the AI
  /// continue writing where it stopped.
  final VoidCallback? onContinue;

  const MessageBubble({
    super.key,
    required this.message,
    this.userBubbleColor,
    this.assistantBubbleColor,
    this.highlightColor,
    this.onDelete,
    this.onRegenerate,
    this.onContinue,
  });

  @override
  Widget build(BuildContext context) {
    final isUser = message.role == Role.user;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    final bubbleBg = isUser
        ? (userBubbleColor ?? colorScheme.primary)
        : (assistantBubbleColor ?? colorScheme.surfaceContainerHigh);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Column(
        crossAxisAlignment:
            isUser ? CrossAxisAlignment.end : CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment:
                isUser ? MainAxisAlignment.end : MainAxisAlignment.start,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (!isUser) ...[
                _Avatar(isUser: false, colorScheme: colorScheme),
                const SizedBox(width: 8),
              ],
              Flexible(
                child: GestureDetector(
                  onLongPressStart: (d) =>
                      _showContextMenu(context, d.globalPosition),
                  onSecondaryTapUp: (d) =>
                      _showContextMenu(context, d.globalPosition),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      color: bubbleBg,
                      borderRadius: BorderRadius.only(
                        topLeft: const Radius.circular(18),
                        topRight: const Radius.circular(18),
                        bottomLeft: Radius.circular(isUser ? 18 : 4),
                        bottomRight: Radius.circular(isUser ? 4 : 18),
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.08),
                          blurRadius: 4,
                          offset: const Offset(0, 2),
                        ),
                      ],
                    ),
                    child: isUser
                        ? _buildUserContent(context, colorScheme)
                        : _buildAssistantContent(context, theme, highlightColor),
                  ),
                ),
              ),
              if (isUser) ...[
                const SizedBox(width: 8),
                _Avatar(isUser: true, colorScheme: colorScheme),
              ],
            ],
          ),
          // Footer: copy + delete buttons, indented past the avatar.
          Padding(
            padding: EdgeInsets.only(
              top: 2,
              left: isUser ? 0 : 36, // 28 avatar + 8 gap
              right: isUser ? 36 : 0,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _CopyButton(onTap: () => _copyToClipboard(context)),
                if (!isUser && !message.isStreaming && _thinkingText.isNotEmpty)
                  _CopyButton(
                    onTap: () => _copyThinking(context),
                    icon: Icons.psychology_outlined,
                    tooltip: 'Copy thinking',
                  ),
                if (!isUser && onContinue != null && !message.isStreaming)
                  _FooterButton(
                    icon: Icons.fast_forward_rounded,
                    tooltip: 'Continue writing (the reply was cut off)',
                    onTap: onContinue!,
                  ),
                if (!isUser && onRegenerate != null && !message.isStreaming)
                  _FooterButton(
                    icon: Icons.refresh_rounded,
                    tooltip: 'Try again',
                    onTap: onRegenerate!,
                  ),
                if (onDelete != null && !message.isStreaming)
                  _DeleteButton(
                    onTap: () => _confirmDelete(context, isUser),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Wraps [_AssistantContent] in an adapted [Theme] when a custom bubble
  /// colour is set, so all descendant widgets (markdown, thinking block, etc.)
  /// automatically use legible foreground colours.
  Widget _buildAssistantContent(
      BuildContext context, ThemeData theme, Color? highlightColor) {
    if (assistantBubbleColor == null) {
      return _AssistantContent(
          message: message, highlightColor: highlightColor);
    }

    final bg = assistantBubbleColor!;
    final fg = onColor(bg);
    final fgVariant = fg.withValues(alpha: 0.7);
    final lum = bg.computeLuminance();
    final innerBg = Color.alphaBlend(
      lum > 0.45
          ? Colors.black.withValues(alpha: 0.07)
          : Colors.white.withValues(alpha: 0.10),
      bg,
    );

    return Theme(
      data: theme.copyWith(
        colorScheme: theme.colorScheme.copyWith(
          onSurface: fg,
          onSurfaceVariant: fgVariant,
          outlineVariant: fgVariant.withValues(alpha: 0.35),
          surfaceContainerHigh: innerBg,
          surfaceContainerHighest: innerBg,
        ),
      ),
      child: _AssistantContent(
          message: message, highlightColor: highlightColor),
    );
  }

  Widget _buildUserContent(BuildContext context, ColorScheme cs) {
    // Adapt the theme so markdown text, code blocks, etc. use legible colours
    // against the user bubble background (primary or custom colour).
    final theme = Theme.of(context);
    final bg = userBubbleColor ?? cs.primary;
    final fg = onColor(bg);
    final fgVariant = fg.withValues(alpha: 0.7);
    final lum = bg.computeLuminance();
    final innerBg = Color.alphaBlend(
      lum > 0.45
          ? Colors.black.withValues(alpha: 0.07)
          : Colors.white.withValues(alpha: 0.10),
      bg,
    );
    final adaptedTheme = theme.copyWith(
      colorScheme: theme.colorScheme.copyWith(
        onSurface: fg,
        onSurfaceVariant: fgVariant,
        outlineVariant: fgVariant.withValues(alpha: 0.35),
        surfaceContainerHigh: innerBg,
        surfaceContainerHighest: innerBg,
      ),
    );

    final hasImages = message.images.isNotEmpty;
    final hasText = message.content.isNotEmpty;

    Widget mdContent = Theme(
      data: adaptedTheme,
      child: _MarkdownContent(
        text: message.content,
        theme: adaptedTheme,
        highlightColor: highlightColor,
        softLineBreak: true,
      ),
    );

    if (!hasImages) return mdContent;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisSize: MainAxisSize.min,
      children: [
        // Images grid (max 2 per row)
        Wrap(
          spacing: 4,
          runSpacing: 4,
          alignment: WrapAlignment.end,
          children: message.images.map((dataUrl) {
            try {
              final base64Data = dataUrl.contains(',')
                  ? dataUrl.split(',').last
                  : dataUrl;
              final bytes = base64Decode(base64Data);
              return ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.memory(
                  bytes,
                  width: 160,
                  height: 160,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => const Icon(Icons.broken_image),
                ),
              );
            } catch (_) {
              return const Icon(Icons.broken_image);
            }
          }).toList(),
        ),
        if (hasText) ...[
          const SizedBox(height: 6),
          mdContent,
        ],
      ],
    );
  }

  Future<void> _confirmDelete(BuildContext context, bool isUser) async {
    final cs = Theme.of(context).colorScheme;
    if (isUser) {
      // Offer two options: delete just this message, or this + AI response.
      final result = await showDialog<bool?>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('Delete message?'),
          content: const Text(
              'Remove just your message, or also the AI\'s response?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            OutlinedButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Message only'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              style: FilledButton.styleFrom(backgroundColor: cs.error),
              child: const Text('Both'),
            ),
          ],
        ),
      );
      if (result != null) onDelete?.call(result);
    } else {
      final ok = await showDialog<bool>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Text('Delete response?'),
          content: const Text('This will remove the AI\'s response.'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              style: FilledButton.styleFrom(backgroundColor: cs.error),
              child: const Text('Delete'),
            ),
          ],
        ),
      );
      if (ok == true) onDelete?.call(false);
    }
  }

  /// The model's reasoning (all `<think>` blocks), empty when there is none.
  String get _thinkingText => _parseSegments(message.content)
      .where((s) => s.kind == _SegmentKind.thinking)
      .map((s) => s.text.trim())
      .where((t) => t.isNotEmpty)
      .join('\n\n');

  void _copyThinking(BuildContext context) {
    Clipboard.setData(ClipboardData(text: _thinkingText));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Thinking copied to clipboard'),
        duration: Duration(seconds: 1),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  void _copyToClipboard(BuildContext context) {
    Clipboard.setData(ClipboardData(text: _strippedContent(message.content)));
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Copied to clipboard'),
        duration: Duration(seconds: 1),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<void> _showContextMenu(
      BuildContext context, Offset globalPosition) async {
    final isUser = message.role == Role.user;
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox;
    final position = RelativeRect.fromRect(
      Rect.fromLTWH(
          globalPosition.dx, globalPosition.dy, 1, 1),
      Offset.zero & overlay.size,
    );

    final items = <PopupMenuEntry<_MenuAction>>[
      const PopupMenuItem(
        value: _MenuAction.copy,
        child: ListTile(
          leading: Icon(Icons.copy_outlined),
          title: Text('Copy'),
          contentPadding: EdgeInsets.zero,
          dense: true,
        ),
      ),
      if (!isUser && !message.isStreaming && _thinkingText.isNotEmpty)
        const PopupMenuItem(
          value: _MenuAction.copyThinking,
          child: ListTile(
            leading: Icon(Icons.psychology_outlined),
            title: Text('Copy thinking'),
            contentPadding: EdgeInsets.zero,
            dense: true,
          ),
        ),
      if (!isUser && onContinue != null && !message.isStreaming) ...[
        const PopupMenuDivider(),
        const PopupMenuItem(
          value: _MenuAction.continueReply,
          child: ListTile(
            leading: Icon(Icons.fast_forward_rounded),
            title: Text('Continue writing'),
            contentPadding: EdgeInsets.zero,
            dense: true,
          ),
        ),
      ],
      if (onRegenerate != null) ...[
        const PopupMenuDivider(),
        PopupMenuItem(
          value: _MenuAction.regenerate,
          child: ListTile(
            leading: const Icon(Icons.refresh_rounded),
            title: Text(isUser ? 'Send again' : 'Try again'),
            contentPadding: EdgeInsets.zero,
            dense: true,
          ),
        ),
      ],
      if (onDelete != null && !message.isStreaming) ...[
        const PopupMenuDivider(),
        const PopupMenuItem(
          value: _MenuAction.delete,
          child: ListTile(
            leading: Icon(Icons.delete_outline),
            title: Text('Delete'),
            contentPadding: EdgeInsets.zero,
            dense: true,
          ),
        ),
      ],
    ];

    final result = await showMenu<_MenuAction>(
      context: context,
      position: position,
      items: items,
      elevation: 4,
    );

    if (!context.mounted) return;
    switch (result) {
      case _MenuAction.copy:
        _copyToClipboard(context);
      case _MenuAction.copyThinking:
        _copyThinking(context);
      case _MenuAction.regenerate:
        onRegenerate?.call();
      case _MenuAction.continueReply:
        onContinue?.call();
      case _MenuAction.delete:
        _confirmDelete(context, isUser);
      case null:
        break;
    }
  }
}

enum _MenuAction { copy, copyThinking, regenerate, continueReply, delete }

// ── Assistant content (segments) ─────────────────────────────────────────────

class _AssistantContent extends StatelessWidget {
  final Message message;
  final Color? highlightColor;
  const _AssistantContent(
      {required this.message, this.highlightColor});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    // Empty bubble before any token arrives: show prompt-ingestion progress
    // for long uncached prompts, otherwise the typing dots.
    if (message.content.isEmpty && message.isStreaming) {
      final progress = message.promptProgress;
      if (progress != null &&
          progress.toProcess >= _PromptProgressView.minTokens &&
          progress.fraction < 1.0) {
        return _PromptProgressView(progress: progress);
      }
      return _TypingIndicator(color: theme.colorScheme.onSurfaceVariant);
    }

    // "[Error: …]" messages get a friendly explanation instead of raw text.
    final inlineError = message.isStreaming
        ? null
        : extractInlineError(message.content);
    if (inlineError != null) {
      return _InlineErrorView(raw: inlineError);
    }

    final segments = _parseSegments(message.content);

    // Determine whether the model is currently inside a think block
    final activelyThinking = message.isStreaming &&
        segments.isNotEmpty &&
        segments.last.kind == _SegmentKind.thinking &&
        segments.last.open;

    // Build visible (non-thinking) content segments
    final contentSegments = segments
        .where((s) => s.kind == _SegmentKind.content && s.text.isNotEmpty)
        .toList();

    final thinkingSegments = segments
        .where((s) => s.kind == _SegmentKind.thinking)
        .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Thinking blocks first (they appear above the response)
        for (final seg in thinkingSegments)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: _ThinkingBlock(
              thinkText: seg.text,
              isStreaming: seg.open && message.isStreaming,
              key: ValueKey('think_${thinkingSegments.indexOf(seg)}'),
            ),
          ),

        // Actual response content
        if (contentSegments.isNotEmpty) ...[
          _MarkdownContent(
            text: contentSegments.map((s) => s.text).join(),
            theme: theme,
            highlightColor: highlightColor,
          ),
        ],

        // Typing dots — only when streaming *outside* a think block. While a
        // continued reply waits for its prompt, show the progress instead.
        if (message.isStreaming && !activelyThinking) ...[
          const SizedBox(height: 4),
          if (message.promptProgress case final progress?
              when progress.toProcess >= _PromptProgressView.minTokens &&
                  progress.fraction < 1.0)
            _PromptProgressView(progress: progress)
          else
            _TypingIndicator(color: theme.colorScheme.onSurfaceVariant),
        ],
      ],
    );
  }
}

class _InlineErrorView extends StatefulWidget {
  final String raw;
  const _InlineErrorView({required this.raw});

  @override
  State<_InlineErrorView> createState() => _InlineErrorViewState();
}

class _InlineErrorViewState extends State<_InlineErrorView> {
  bool _details = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final fe = friendlyError(widget.raw);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.error_outline_rounded, size: 18, color: cs.error),
            const SizedBox(width: 8),
            Flexible(
              child: Text(fe.message,
                  style: theme.textTheme.bodyMedium
                      ?.copyWith(color: cs.onSurface)),
            ),
          ],
        ),
        TextButton(
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 26),
          ),
          onPressed: () => setState(() => _details = !_details),
          child: Text(_details ? 'Hide details' : 'Show details'),
        ),
        if (_details)
          Padding(
            padding: const EdgeInsets.only(left: 26),
            child: SelectableText(
              widget.raw,
              style: theme.textTheme.bodySmall?.copyWith(
                fontFamily: 'monospace',
                color: cs.onSurfaceVariant,
              ),
            ),
          ),
      ],
    );
  }
}

// ── Markdown highlight syntax: ==text== → <mark> element ─────────────────────

class _MarkSyntax extends md.InlineSyntax {
  _MarkSyntax() : super(r'==([^=\n]+)==');

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    parser.addNode(md.Element.text('mark', match[1]!));
    return true;
  }
}

// ── Inline math: \( … \) and $ … $ ─────────────────────────────────────────────
//
// Runs before markdown's own escapes (custom syntaxes go first), so `\(` is
// not eaten as an escaped bracket. Single dollars only count as math when
// they hug the formula (`$x^2$`, not `$5 and $10`).

class _InlineMathSyntax extends md.InlineSyntax {
  _InlineMathSyntax()
      : super(
            r'\\\(([\s\S]+?)\\\)|\$(?![\s$])([^$\n]+?)(?<![\s\\])\$(?!\d)');

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final tex = (match[1] ?? match[2] ?? '').trim();
    if (tex.isEmpty) return false;
    parser.addNode(md.Element.text('math', tex));
    return true;
  }
}

class _InlineMathBuilder extends MarkdownElementBuilder {
  final Color color;
  _InlineMathBuilder({required this.color});

  @override
  Widget? visitElementAfter(md.Element element, TextStyle? preferredStyle) {
    final tex = element.textContent;
    return Math.tex(
      tex,
      mathStyle: MathStyle.text,
      textStyle: TextStyle(fontSize: 15, color: color),
      onErrorFallback: (_) => Text(
        '\\($tex\\)',
        style: (preferredStyle ?? const TextStyle()).copyWith(color: color),
      ),
    );
  }
}

/// A display formula on its own line; scrolls sideways when too wide.
class _MathBlock extends StatelessWidget {
  final String tex;
  final Color color;
  const _MathBlock({required this.tex, required this.color});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Math.tex(
          tex,
          mathStyle: MathStyle.display,
          textStyle: TextStyle(fontSize: 16, color: color),
          onErrorFallback: (_) => SelectableText(
            '\\[$tex\\]',
            style: TextStyle(fontFamily: 'monospace', color: color),
          ),
        ),
      ),
    );
  }
}

// ── Builder that renders <mark> elements with highlight bg + contrast text ────

class _MarkBuilder extends MarkdownElementBuilder {
  final Color bg;
  final Color fg;
  _MarkBuilder({required this.bg, required this.fg});

  @override
  Widget? visitElementAfter(md.Element element, TextStyle? preferredStyle) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 1),
      padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 1),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(3),
      ),
      child: Text(
        element.textContent,
        style: (preferredStyle ?? const TextStyle()).copyWith(
          color: fg,
          backgroundColor: Colors.transparent,
          fontSize: 15,
          height: 1.4,
        ),
      ),
    );
  }
}

// ── Markdown renderer ─────────────────────────────────────────────────────────

class _MarkdownContent extends StatelessWidget {
  final String text;
  final ThemeData theme;
  /// Highlight background colour. Null = amber (#FFD000).
  final Color? highlightColor;
  /// When true, single newlines are rendered as hard line breaks instead of
  /// being collapsed into spaces (CommonMark default).  Use for user messages
  /// so typed line breaks are preserved visually.
  final bool softLineBreak;

  const _MarkdownContent({
    required this.text,
    required this.theme,
    this.highlightColor,
    this.softLineBreak = false,
  });

  /// Convert <mark>…</mark> HTML tags to ==…== so _MarkSyntax can handle them.
  static String _preprocess(String src) => src.replaceAllMapped(
        RegExp(r'<mark>(.*?)</mark>', caseSensitive: false, dotAll: true),
        (m) => '==${m[1]}==',
      );

  Color get _textColor => theme.colorScheme.onSurface;

  MarkdownBody _markdownBody(String data, Color highlightBg, Color highlightFg) {
    return MarkdownBody(
      data: data,
      selectable: true,
      softLineBreak: softLineBreak,
      inlineSyntaxes: [_InlineMathSyntax(), _MarkSyntax()],
      builders: {
        'mark': _MarkBuilder(bg: highlightBg, fg: highlightFg),
        'math': _InlineMathBuilder(color: _textColor),
      },
      onTapLink: (text, href, title) async {
        if (href == null) return;
        final uri = Uri.tryParse(href);
        if (uri == null) return;
        // Only allow safe, well-known URI schemes.  LLM output is untrusted
        // (it can be steered by prompt injection from fetched web content or
        // MCP tool results), so we must not blindly launch arbitrary schemes
        // such as intent://, app://, tel:, etc.
        const allowedSchemes = {'http', 'https', 'mailto'};
        if (!allowedSchemes.contains(uri.scheme.toLowerCase())) return;
        if (await canLaunchUrl(uri)) {
          await launchUrl(uri, mode: LaunchMode.externalApplication);
        }
      },
      styleSheet: MarkdownStyleSheet.fromTheme(theme).copyWith(
        p: theme.textTheme.bodyMedium?.copyWith(
          fontSize: 15,
          height: 1.4,
          color: theme.colorScheme.onSurface,
        ),
        code: theme.textTheme.bodySmall?.copyWith(
          fontFamily: 'monospace',
          backgroundColor: theme.colorScheme.surfaceContainerHighest,
          color: theme.colorScheme.onSurface,
        ),
        codeblockDecoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(8),
        ),
        // Override the default Colors.blue.shade100 which is unreadable in
        // dark mode (white text on pale blue). Use a theme-aware background
        // with a primary-coloured left accent bar instead.
        blockquoteDecoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerHighest,
          borderRadius: BorderRadius.circular(4),
          border: Border(
            left: BorderSide(
              color: theme.colorScheme.primary.withValues(alpha: 0.7),
              width: 3,
            ),
          ),
        ),
        blockquotePadding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final highlightBg = highlightColor ?? const Color(0xFFFFD000);
    final highlightFg = onColor(highlightBg);

    final parts = _splitMarkdownParts(text);

    // Fast path: no fenced code blocks — render as a single MarkdownBody.
    if (parts.every((p) => p is _MdText)) {
      return _markdownBody(_preprocess(text), highlightBg, highlightFg);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: parts.map((part) {
        if (part is _MdText && part.text.isNotEmpty) {
          return _markdownBody(_preprocess(part.text), highlightBg, highlightFg);
        }
        if (part is _MdMath) {
          return _MathBlock(tex: part.tex, color: _textColor);
        }
        if (part is _MdCode) {
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: _CodeBlockWidget(
              language: part.language,
              code: part.code,
            ),
          );
        }
        return const SizedBox.shrink();
      }).toList(),
    );
  }
}

// ── Fenced code block widget (copy + download) ───────────────────────────────

class _CodeBlockWidget extends StatefulWidget {
  final String language;
  final String code;
  const _CodeBlockWidget({required this.language, required this.code});

  @override
  State<_CodeBlockWidget> createState() => _CodeBlockWidgetState();
}

class _CodeBlockWidgetState extends State<_CodeBlockWidget> {
  bool _copied = false;

  String get _displayLang =>
      widget.language.isNotEmpty ? widget.language : 'code';

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.code));
    setState(() => _copied = true);
    await Future.delayed(const Duration(seconds: 2));
    if (mounted) setState(() => _copied = false);
  }

  Future<void> _download(BuildContext context) async {
    try {
      final ext = _langToExtension(widget.language);
      final filename = 'snippet$ext';
      final bytes = Uint8List.fromList(utf8.encode(widget.code));

      // Opens the platform's native save dialog (SAF on Android, shell on Windows).
      final path = await FilePicker.platform.saveFile(
        dialogTitle: 'Save code snippet',
        fileName: filename,
        bytes: bytes,
      );

      if (path != null && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Saved to $path'),
            duration: const Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Save failed: $e'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final theme = Theme.of(context);

    return Container(
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // ── Header: language label + copy + download ──────────────────────
          Container(
            padding: const EdgeInsets.fromLTRB(12, 5, 4, 5),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest,
              borderRadius:
                  const BorderRadius.vertical(top: Radius.circular(8)),
              border: Border(
                bottom: BorderSide(
                    color: cs.outlineVariant.withValues(alpha: 0.4)),
              ),
            ),
            child: Row(
              children: [
                Text(
                  _displayLang,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    fontFamily: 'monospace',
                  ),
                ),
                const Spacer(),
                _IconBtn(
                  icon: _copied ? Icons.check_rounded : Icons.copy_rounded,
                  color: _copied ? cs.primary : cs.onSurfaceVariant,
                  tooltip: 'Copy',
                  onTap: _copy,
                ),
                _IconBtn(
                  icon: Icons.download_rounded,
                  color: cs.onSurfaceVariant,
                  tooltip: 'Download',
                  onTap: () => _download(context),
                ),
              ],
            ),
          ),

          // ── Code body ────────────────────────────────────────────────────
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.all(12),
            child: SelectableText(
              widget.code.trimRight(),
              style: theme.textTheme.bodySmall?.copyWith(
                fontFamily: 'monospace',
                color: cs.onSurface,
                height: 1.5,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ── Small icon button used in the code block header ──────────────────────────

class _IconBtn extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String tooltip;
  final VoidCallback onTap;
  const _IconBtn({
    required this.icon,
    required this.color,
    required this.tooltip,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(4),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 200),
            child: Icon(icon, key: ValueKey(icon), size: 14, color: color),
          ),
        ),
      ),
    );
  }
}

// ── Thinking block widget ─────────────────────────────────────────────────────

class _ThinkingBlock extends StatefulWidget {
  final String thinkText;
  /// True while the </think> tag hasn't arrived yet.
  final bool isStreaming;

  const _ThinkingBlock({
    super.key,
    required this.thinkText,
    required this.isStreaming,
  });

  @override
  State<_ThinkingBlock> createState() => _ThinkingBlockState();
}

class _ThinkingBlockState extends State<_ThinkingBlock>
    with SingleTickerProviderStateMixin {
  bool _expanded = false;
  late final AnimationController _pulseController;
  late final Animation<double> _pulseAnim;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
    _pulseAnim = Tween<double>(begin: 0.4, end: 1.0).animate(
      CurvedAnimation(parent: _pulseController, curve: Curves.easeInOut),
    );
    if (widget.isStreaming) _pulseController.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(_ThinkingBlock old) {
    super.didUpdateWidget(old);
    if (widget.isStreaming && !_pulseController.isAnimating) {
      _pulseController.repeat(reverse: true);
    } else if (!widget.isStreaming && _pulseController.isAnimating) {
      _pulseController.stop();
      _pulseController.value = 1.0;
    }
  }

  @override
  void dispose() {
    _pulseController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final headerColor = cs.onSurfaceVariant;
    final borderColor = cs.outlineVariant;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // ── Header row (always visible) ───────────────────────────────────
        GestureDetector(
          onTap: widget.thinkText.isNotEmpty
              ? () => setState(() => _expanded = !_expanded)
              : null,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: borderColor.withValues(alpha: 0.5)),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedBuilder(
                  animation: _pulseAnim,
                  builder: (_, child) => Opacity(
                    opacity: widget.isStreaming ? _pulseAnim.value : 1.0,
                    child: child,
                  ),
                  child: Icon(
                    Icons.psychology_outlined,
                    size: 15,
                    color: headerColor,
                  ),
                ),
                const SizedBox(width: 5),
                AnimatedBuilder(
                  animation: _pulseAnim,
                  builder: (_, child) => Opacity(
                    opacity: widget.isStreaming ? _pulseAnim.value : 1.0,
                    child: child,
                  ),
                  child: Text(
                    widget.isStreaming ? 'Thinking…' : 'Thinking',
                    style: TextStyle(
                      fontSize: 12,
                      color: headerColor,
                      fontStyle: FontStyle.italic,
                    ),
                  ),
                ),
                if (widget.thinkText.isNotEmpty) ...[
                  const SizedBox(width: 4),
                  Icon(
                    _expanded
                        ? Icons.keyboard_arrow_up_rounded
                        : Icons.keyboard_arrow_down_rounded,
                    size: 14,
                    color: headerColor,
                  ),
                ],
              ],
            ),
          ),
        ),

        // ── Expandable content ────────────────────────────────────────────
        AnimatedCrossFade(
          duration: const Duration(milliseconds: 220),
          crossFadeState: _expanded
              ? CrossFadeState.showSecond
              : CrossFadeState.showFirst,
          firstChild: const SizedBox.shrink(),
          secondChild: widget.thinkText.isNotEmpty
              ? Container(
                  margin: const EdgeInsets.only(top: 6),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color:
                        cs.surfaceContainerHighest.withValues(alpha: 0.4),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                        color: borderColor.withValues(alpha: 0.4)),
                  ),
                  child: SelectableText(
                    widget.thinkText.trim(),
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.5,
                      color: cs.onSurfaceVariant,
                      fontStyle: FontStyle.italic,
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}

// ── Prompt-ingestion progress ─────────────────────────────────────────────────

class _PromptProgressView extends StatelessWidget {
  /// Below this many uncached tokens ingestion is too quick to be worth a bar.
  static const minTokens = 512;

  final PromptProgress progress;
  const _PromptProgressView({required this.progress});

  static String _tokens(int n) =>
      n >= 1000 ? '${(n / 1000).toStringAsFixed(n >= 10000 ? 0 : 1)}k' : '$n';

  static String _eta(Duration d) {
    final s = d.inSeconds;
    if (s < 60) return '~${s < 1 ? 1 : s} s left';
    return '~${(s / 60).ceil()} min left';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final muted = theme.colorScheme.onSurfaceVariant;
    final pct = (progress.fraction * 100).floor();
    final eta = progress.eta;
    final details = [
      '${_tokens(progress.done)} / ${_tokens(progress.toProcess)} tokens',
      if (progress.cache > 0) '${_tokens(progress.cache)} cached',
      if (eta != null) _eta(eta),
    ].join(' · ');

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 320),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Reading the conversation… $pct%',
              style: theme.textTheme.bodyMedium?.copyWith(color: muted)),
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: progress.fraction,
              minHeight: 6,
              backgroundColor: muted.withValues(alpha: 0.15),
            ),
          ),
          const SizedBox(height: 4),
          Text(details,
              style: theme.textTheme.bodySmall?.copyWith(color: muted)),
        ],
      ),
    );
  }
}

// ── Typing indicator ──────────────────────────────────────────────────────────

class _TypingIndicator extends StatefulWidget {
  final Color color;
  const _TypingIndicator({required this.color});

  @override
  State<_TypingIndicator> createState() => _TypingIndicatorState();
}

class _TypingIndicatorState extends State<_TypingIndicator>
    with TickerProviderStateMixin {
  late final List<AnimationController> _controllers;
  late final List<Animation<double>> _animations;

  @override
  void initState() {
    super.initState();
    _controllers = List.generate(
      3,
      (i) => AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 600),
      )..repeat(reverse: true),
    );
    _animations = List.generate(3, (i) {
      Future.delayed(Duration(milliseconds: i * 150), () {
        if (mounted) _controllers[i].repeat(reverse: true);
      });
      return Tween<double>(begin: 0, end: 6).animate(
        CurvedAnimation(parent: _controllers[i], curve: Curves.easeInOut),
      );
    });
  }

  @override
  void dispose() {
    for (final c in _controllers) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: List.generate(3, (i) {
        return AnimatedBuilder(
          animation: _animations[i],
          builder: (_, __) => Container(
            margin: const EdgeInsets.symmetric(horizontal: 2),
            width: 7,
            height: 7 + _animations[i].value,
            decoration: BoxDecoration(
              color: widget.color.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(4),
            ),
          ),
        );
      }),
    );
  }
}

// ── Copy button ───────────────────────────────────────────────────────────────

class _CopyButton extends StatefulWidget {
  final VoidCallback onTap;
  final IconData icon;
  final String tooltip;
  const _CopyButton({
    required this.onTap,
    this.icon = Icons.copy_rounded,
    this.tooltip = 'Copy',
  });

  @override
  State<_CopyButton> createState() => _CopyButtonState();
}

class _CopyButtonState extends State<_CopyButton> {
  bool _copied = false;

  Future<void> _handleTap() async {
    widget.onTap();
    setState(() => _copied = true);
    await Future.delayed(const Duration(seconds: 2));
    if (mounted) setState(() => _copied = false);
  }

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.onSurfaceVariant;
    return IconButton(
      tooltip: _copied ? 'Copied' : widget.tooltip,
      onPressed: _handleTap,
      visualDensity: VisualDensity.compact,
      iconSize: 16,
      constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
      padding: EdgeInsets.zero,
      icon: AnimatedSwitcher(
        duration: const Duration(milliseconds: 200),
        child: _copied
            ? Icon(Icons.check_rounded,
                key: const ValueKey('check'), size: 16, color: color)
            : Icon(widget.icon,
                key: const ValueKey('copy'), size: 16, color: color),
      ),
    );
  }
}

// ── Delete button ─────────────────────────────────────────────────────────────

class _DeleteButton extends StatelessWidget {
  final VoidCallback onTap;
  const _DeleteButton({required this.onTap});

  @override
  Widget build(BuildContext context) => _FooterButton(
        icon: Icons.delete_outline_rounded,
        tooltip: 'Delete',
        onTap: onTap,
      );
}

/// Small icon button under a message, with a tooltip and a finger-sized
/// tap area.
class _FooterButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  const _FooterButton(
      {required this.icon, required this.tooltip, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.onSurfaceVariant;
    return IconButton(
      tooltip: tooltip,
      onPressed: onTap,
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
      padding: EdgeInsets.zero,
      icon: Icon(icon, size: 16, color: color),
    );
  }
}

// ── Avatar ────────────────────────────────────────────────────────────────────

class _Avatar extends StatelessWidget {
  final bool isUser;
  final ColorScheme colorScheme;

  const _Avatar({required this.isUser, required this.colorScheme});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        color: isUser
            ? colorScheme.primaryContainer
            : colorScheme.secondaryContainer,
        shape: BoxShape.circle,
      ),
      child: Icon(
        isUser ? Icons.person_rounded : Icons.auto_awesome_rounded,
        size: 16,
        color: isUser
            ? colorScheme.onPrimaryContainer
            : colorScheme.onSecondaryContainer,
      ),
    );
  }
}
