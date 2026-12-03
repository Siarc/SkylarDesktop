import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../application/chat_providers.dart';
import '../domain/models.dart';
import 'widgets.dart';

class ConversationPane extends ConsumerStatefulWidget {
  const ConversationPane({super.key, required this.chatId});

  final String chatId;

  @override
  ConsumerState<ConversationPane> createState() => _ConversationPaneState();
}

class _ConversationPaneState extends ConsumerState<ConversationPane> {
  @override
  void initState() {
    super.initState();
    _markRead();
  }

  @override
  void didUpdateWidget(ConversationPane old) {
    super.didUpdateWidget(old);
    if (old.chatId != widget.chatId) _markRead();
  }

  void _markRead() => Future.microtask(
    () => ref.read(chatRepositoryProvider).markRead(widget.chatId),
  );

  @override
  Widget build(BuildContext context) {
    final chat = ref.watch(chatProvider(widget.chatId));
    final messages = ref.watch(messagesProvider(widget.chatId));

    // Keep the open chat marked read while new messages arrive.
    ref.listen(chatProvider(widget.chatId), (_, next) {
      if ((next?.unreadCount ?? 0) > 0) _markRead();
    });

    if (chat == null) {
      return const Center(child: CircularProgressIndicator());
    }

    return Column(
      children: [
        _Header(chat: chat),
        const Divider(),
        Expanded(
          child: messages.when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => Center(child: Text('$e')),
            data: (list) => _MessageList(messages: list, chat: chat),
          ),
        ),
        _Composer(
          key: ValueKey(widget.chatId),
          onSend: (text) =>
              ref.read(chatRepositoryProvider).sendText(widget.chatId, text),
        ),
      ],
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.chat});

  final Chat chat;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final locale = Localizations.localeOf(context).toLanguageTag();
    final peer = chat.peer;

    final String? status = switch (chat) {
      Chat(typing: true) => l10n.chatsTyping,
      Chat(kind: ChatKind.group) => l10n.chatsMembers(chat.memberCount),
      _ when peer?.online ?? false => l10n.chatsOnline,
      _ when peer?.lastSeen != null => l10n.chatsLastSeen(
        formatChatTime(peer!.lastSeen!, locale),
      ),
      _ => null,
    };

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      child: Row(
        children: [
          ChatAvatar(
            title: chat.title,
            group: chat.kind == ChatKind.group,
            radius: 20,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(chat.title, style: theme.textTheme.titleMedium),
                if (status != null)
                  Text(status, style: theme.textTheme.bodySmall),
              ],
            ),
          ),
          // Calls are wired up after the LiveKit spike.
          IconButton(
            tooltip: l10n.callVideo,
            icon: const Icon(Icons.videocam_outlined),
            onPressed: null,
          ),
          IconButton(
            tooltip: l10n.callVoice,
            icon: const Icon(Icons.call_outlined),
            onPressed: null,
          ),
        ],
      ),
    );
  }
}

class _MessageList extends StatelessWidget {
  const _MessageList({required this.messages, required this.chat});

  final List<Message> messages;
  final Chat chat;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    // Reversed so the list starts at the newest message and stays pinned to
    // the bottom as messages arrive.
    final reversed = messages.reversed.toList();
    return ListView.builder(
      reverse: true,
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
      itemCount: reversed.length + 1,
      itemBuilder: (context, i) {
        if (i == reversed.length) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Center(
              child: Chip(
                avatar: const Icon(Icons.lock_outline, size: 14),
                label: Text(
                  l10n.chatsEncryptedNote,
                  style: theme.textTheme.labelSmall,
                ),
              ),
            ),
          );
        }
        final m = reversed[i];
        return MessageBubble(
          message: m,
          showSender: chat.kind == ChatKind.group && !m.outgoing,
        );
      },
    );
  }
}

class MessageBubble extends StatelessWidget {
  const MessageBubble({
    super.key,
    required this.message,
    this.showSender = false,
  });

  final Message message;
  final bool showSender;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final out = message.outgoing;
    final fg = out ? scheme.onOutgoingBubble : scheme.onIncomingBubble;

    return Align(
      alignment: out
          ? AlignmentDirectional.centerEnd
          : AlignmentDirectional.centerStart,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: (MediaQuery.sizeOf(context).width * 0.5).clamp(280, 560),
        ),
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 3),
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 6),
          decoration: BoxDecoration(
            color: out ? scheme.outgoingBubble : scheme.incomingBubble,
            borderRadius: BorderRadiusDirectional.only(
              topStart: const Radius.circular(16),
              topEnd: const Radius.circular(16),
              bottomStart: Radius.circular(out ? 16 : 4),
              bottomEnd: Radius.circular(out ? 4 : 16),
            ).resolve(Directionality.of(context)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showSender)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: Text(
                    message.senderJid.split('@').first,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.primary,
                    ),
                  ),
                ),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: SelectableText(
                  message.text,
                  style: theme.textTheme.bodyMedium?.copyWith(color: fg),
                ),
              ),
              const SizedBox(height: 2),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    formatMessageTime(message.sentAt, locale),
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: fg.withValues(alpha: 0.7),
                    ),
                  ),
                  if (out) ...[
                    const SizedBox(width: 4),
                    StatusTicks(status: message.status, size: 14),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Enter sends, Shift+Enter inserts a new line (desktop convention).
class _Composer extends StatefulWidget {
  const _Composer({super.key, required this.onSend});

  final ValueChanged<String> onSend;

  @override
  State<_Composer> createState() => _ComposerState();
}

class _ComposerState extends State<_Composer> {
  final _controller = TextEditingController();
  late final _focus = FocusNode(onKeyEvent: _onKey);

  @override
  void initState() {
    super.initState();
    _focus.requestFocus();
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.enter &&
        !HardwareKeyboard.instance.isShiftPressed) {
      _send();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _send() {
    final text = _controller.text;
    if (text.trim().isEmpty) return;
    widget.onSend(text);
    _controller.clear();
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          IconButton(
            tooltip: l10n.composerAttach,
            icon: const Icon(Icons.attach_file),
            onPressed: null,
          ),
          Expanded(
            child: TextField(
              controller: _controller,
              focusNode: _focus,
              minLines: 1,
              maxLines: 6,
              keyboardType: TextInputType.multiline,
              decoration: InputDecoration(hintText: l10n.composerHint),
            ),
          ),
          const SizedBox(width: 4),
          ListenableBuilder(
            listenable: _controller,
            builder: (context, _) => IconButton.filled(
              tooltip: l10n.composerSend,
              icon: const Icon(Icons.send),
              onPressed: _controller.text.trim().isEmpty ? null : _send,
            ),
          ),
        ],
      ),
    );
  }
}
