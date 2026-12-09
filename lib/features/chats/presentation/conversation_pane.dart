import 'dart:async';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../attachments/presentation/attachment_view.dart';
import '../../calls/application/call_controller.dart';
import '../../contacts/application/contacts_controller.dart';
import '../../contacts/presentation/contact_actions.dart';
import '../application/chat_providers.dart';
import '../../attachments/domain/attachment.dart';
import '../domain/models.dart';
import 'group_widgets.dart';
import 'message_actions.dart';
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
    if (old.chatId != widget.chatId) {
      _replyTo = null;
      _editing = null;
      _markRead();
    }
  }

  /// The message being replied to or edited in the composer.
  Message? _replyTo;
  Message? _editing;

  Future<void> _onAction(Message m, Object action) async {
    final repo = ref.read(chatRepositoryProvider);
    final chatId = widget.chatId;
    switch (action) {
      case String emoji:
        await repo.toggleReaction(chatId, m.id, emoji);
      case MessageAction.reply:
        setState(() {
          _replyTo = m;
          _editing = null;
        });
      case MessageAction.react:
        final emoji = await showReactionPicker(context, mine: m.myReactions);
        if (emoji != null) await repo.toggleReaction(chatId, m.id, emoji);
      case MessageAction.copy:
        await Clipboard.setData(ClipboardData(text: m.text));
        if (!mounted) return;
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(AppLocalizations.of(context).messageCopied),
            duration: const Duration(seconds: 2),
          ),
        );
      case MessageAction.edit:
        setState(() {
          _editing = m;
          _replyTo = null;
        });
      case MessageAction.delete:
        final choice = await showDeleteDialog(context, m);
        switch (choice) {
          case DeleteChoice.forEveryone:
            await repo.deleteForEveryone(chatId, m.id);
          case DeleteChoice.forMe:
            repo.deleteForMe(chatId, m.id);
          case null:
            return;
        }
        if (_replyTo?.id == m.id || _editing?.id == m.id) {
          if (mounted) setState(() => _replyTo = _editing = null);
        }
    }
  }

  void _send(String text) {
    final repo = ref.read(chatRepositoryProvider);
    final editing = _editing;
    if (editing != null) {
      repo.editMessage(widget.chatId, editing.id, text);
    } else {
      repo.sendText(widget.chatId, text, replyTo: _replyTo?.id);
    }
    if (_replyTo != null || _editing != null) {
      setState(() => _replyTo = _editing = null);
    }
  }

  void _markRead() => Future.microtask(() {
    ref.read(chatRepositoryProvider).markRead(widget.chatId);
    if (ref.read(chatProvider(widget.chatId))?.kind == ChatKind.group) return;
    // The peer's profile and "last seen", when not known yet.
    final contacts = ref.read(contactsControllerProvider.notifier);
    contacts.requestProfile(widget.chatId);
    contacts.requestLastSeen(widget.chatId);
  });

  bool _dragging = false;

  void _sendFiles(Iterable<String> paths) {
    final repo = ref.read(chatRepositoryProvider);
    for (final path in paths) {
      unawaited(repo.sendFile(widget.chatId, path));
    }
  }

  Future<void> _pickFiles() async {
    final files = await openFiles();
    _sendFiles(files.map((f) => f.path));
  }

  @override
  Widget build(BuildContext context) {
    final chat = ref.watch(chatProvider(widget.chatId));
    final messages = ref.watch(messagesProvider(widget.chatId));
    final repo = ref.watch(chatRepositoryProvider);

    // Keep the open chat read while new messages arrive.
    ref.listen(chatProvider(widget.chatId), (_, next) {
      if ((next?.unreadCount ?? 0) > 0) _markRead();
    });

    if (chat == null) {
      return const Center(child: CircularProgressIndicator());
    }

    final pane = ColoredBox(
      color: context.surfaces.canvas,
      child: Column(
        children: [
          _Header(chat: chat),
          Expanded(
            child: messages.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (e, _) => Center(child: Text('$e')),
              data: (list) => _MessageList(
                messages: list,
                chat: chat,
                onAction: _onAction,
                senderName: (m) =>
                    groupSenderName(m, ref.read(contactsControllerProvider)),
              ),
            ),
          ),
          if (chat.safetyNumberChanged) _SafetyNumberBanner(chat: chat),
          _Composer(
            key: ValueKey(widget.chatId),
            onAttach: _pickFiles,
            replyTo: _replyTo,
            replyName: _replyTo == null
                ? ''
                : _replyTo!.outgoing
                ? AppLocalizations.of(context).chatsYou
                : chat.kind == ChatKind.group
                ? groupSenderName(
                    _replyTo!,
                    ref.read(contactsControllerProvider),
                  )
                : chat.title,
            editing: _editing,
            onCancelMode: () => setState(() => _replyTo = _editing = null),
            onSend: _send,
            // The repository is taken now: the composer's last "stopped
            // typing" comes from its dispose, when this pane may already
            // be gone (for example after leaving a group).
            onTyping: (typing) => repo.setTyping(widget.chatId, typing),
          ),
        ],
      ),
    );

    // Files dropped anywhere on the conversation are sent.
    return DropTarget(
      onDragEntered: (_) => setState(() => _dragging = true),
      onDragExited: (_) => setState(() => _dragging = false),
      onDragDone: (details) {
        setState(() => _dragging = false);
        _sendFiles([
          for (final f in details.files)
            if (f is! DropItemDirectory && f.path.isNotEmpty) f.path,
        ]);
      },
      child: Stack(
        children: [
          pane,
          if (_dragging) const Positioned.fill(child: _DropOverlay()),
        ],
      ),
    );
  }
}

class _DropOverlay extends StatelessWidget {
  const _DropOverlay();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return IgnorePointer(
      child: Container(
        key: const ValueKey('drop-overlay'),
        margin: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: theme.colorScheme.primary.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(SkylarRadius.xl),
          border: Border.all(color: theme.colorScheme.primary, width: 2),
        ),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.upload_file_rounded,
                size: 48,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(height: 8),
              Text(
                AppLocalizations.of(context).attachmentDropHere,
                style: theme.textTheme.titleMedium?.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Header extends ConsumerWidget {
  const _Header({required this.chat});

  final Chat chat;

  void _call(WidgetRef ref, {required bool video}) => ref
      .read(callControllerProvider.notifier)
      .startCall(chat.peer?.jid ?? chat.id, video: video);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final surfaces = context.surfaces;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final peer = chat.peer;

    final Widget? status = switch (chat) {
      Chat(typing: true) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            l10n.chatsTyping,
            style: TextStyle(color: theme.colorScheme.primary, fontSize: 12),
          ),
        ],
      ),
      Chat(kind: ChatKind.group) => switch (ref
          .watch(groupDetailsProvider(chat.id))
          .value) {
        GroupDetails(removed: true) => Text(
          l10n.groupRemovedNote,
          key: const ValueKey('group-removed'),
        ),
        GroupDetails(joined: false) => Text(l10n.groupConnecting),
        _ => Text(l10n.chatsMembers(chat.memberCount)),
      },
      _ when peer?.blocked ?? false => Text(
        l10n.chatsBlockedNote,
        key: const ValueKey('chat-blocked'),
      ),
      _ when peer?.online ?? false => Text(
        l10n.chatsOnline,
        style: const TextStyle(color: SkylarColors.online),
      ),
      _ when peer?.lastSeen != null => Text(
        l10n.chatsLastSeen(formatChatTime(peer!.lastSeen!, locale)),
      ),
      _ => null,
    };

    return Container(
      padding: EdgeInsets.fromLTRB(20, macTitlebarInset + 8, 12, 10),
      decoration: BoxDecoration(
        color: surfaces.panel,
        border: Border(bottom: BorderSide(color: surfaces.border)),
      ),
      child: Row(
        children: [
          ChatAvatar(
            title: chat.title,
            group: chat.kind == ChatKind.group,
            online: peer?.online ?? false,
            image: peer?.avatar,
            radius: 20,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(chat.title, style: theme.textTheme.titleMedium),
                if (status != null)
                  DefaultTextStyle.merge(
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: surfaces.muted,
                    ),
                    child: status,
                  ),
                if (chat.encrypted == false)
                  Row(
                    key: const ValueKey('chat-not-encrypted'),
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.lock_open_rounded,
                        size: 12,
                        color: theme.colorScheme.error,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        l10n.chatsNotEncrypted,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.error,
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ),
          if (chat.kind == ChatKind.direct) ...[
            IconButton(
              tooltip: l10n.callVideo,
              icon: const Icon(Icons.videocam_outlined),
              onPressed: () => _call(ref, video: true),
            ),
            IconButton(
              tooltip: l10n.callVoice,
              icon: const Icon(Icons.call_outlined),
              onPressed: () => _call(ref, video: false),
            ),
            if (peer != null &&
                ref.watch(contactsControllerProvider.select((s) => s.enabled)))
              ContactMenuButton(jid: peer.jid, name: chat.title),
          ] else if (chat.kind == ChatKind.group) ...[
            IconButton(
              key: const ValueKey('group-members-button'),
              tooltip: l10n.groupMembersTitle,
              icon: const Icon(Icons.group_outlined),
              onPressed: () => showGroupMembers(context, chat.id),
            ),
            GroupMenuButton(chatId: chat.id),
          ],
        ],
      ),
    );
  }
}

/// Newest at the bottom, with day separators, and bubbles grouped when the
/// same sender writes several messages within a few minutes.
class _MessageList extends StatefulWidget {
  const _MessageList({
    required this.messages,
    required this.chat,
    required this.onAction,
    required this.senderName,
  });

  final List<Message> messages;
  final Chat chat;

  /// The sender's name of an incoming group message.
  final String Function(Message message) senderName;

  /// A [MessageAction] or a reaction emoji chosen for a message.
  final void Function(Message message, Object action) onAction;

  @override
  State<_MessageList> createState() => _MessageListState();
}

class _MessageListState extends State<_MessageList> {
  static const _groupGap = Duration(minutes: 5);

  final _scroll = ScrollController();

  /// Keys of the bubbles built so far, to scroll to a replied message.
  final Map<String, GlobalKey> _keys = {};
  String? _highlighted;
  Timer? _unhighlight;

  static bool _sameDay(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  @override
  void dispose() {
    _unhighlight?.cancel();
    _scroll.dispose();
    super.dispose();
  }

  /// Scrolls to message [id] (older ones are further up and may not be
  /// built yet) and tints it briefly.
  Future<void> _scrollTo(String id) async {
    if (!widget.messages.any((m) => m.id == id)) return;
    for (var tries = 0; tries < 50; tries++) {
      if (!mounted) return;
      final target = _keys[id]?.currentContext;
      if (target != null && target.mounted) {
        await Scrollable.ensureVisible(
          target,
          alignment: 0.5,
          duration: const Duration(milliseconds: 250),
        );
        if (!mounted) return;
        setState(() => _highlighted = id);
        _unhighlight?.cancel();
        _unhighlight = Timer(const Duration(milliseconds: 1500), () {
          if (mounted) setState(() => _highlighted = null);
        });
        return;
      }
      final pos = _scroll.position;
      if (pos.pixels >= pos.maxScrollExtent) return;
      _scroll.jumpTo(
        (pos.pixels + pos.viewportDimension * 0.8).clamp(
          0,
          pos.maxScrollExtent,
        ),
      );
      await WidgetsBinding.instance.endOfFrame;
    }
  }

  String _nameOf(Message m, AppLocalizations l10n) {
    if (m.outgoing) return l10n.chatsYou;
    if (widget.chat.kind == ChatKind.direct) return widget.chat.title;
    return widget.senderName(m);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final locale = Localizations.localeOf(context).toLanguageTag();
    final messages = widget.messages;
    final chat = widget.chat;
    final byId = {for (final m in messages) m.id: m};
    _keys.removeWhere((id, _) => !byId.containsKey(id));

    // Built oldest-first, then reversed for a bottom-anchored list.
    final items = <Widget>[
      Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 8),
        child: Center(
          child: chat.encrypted == false
              ? _Pill(
                  icon: Icons.lock_open_rounded,
                  text: l10n.chatsNotEncryptedNote,
                )
              : _Pill(
                  icon: Icons.lock_outline_rounded,
                  text: l10n.chatsEncryptedNote,
                ),
        ),
      ),
    ];
    for (var i = 0; i < messages.length; i++) {
      final m = messages[i];
      final prev = i > 0 ? messages[i - 1] : null;
      final next = i + 1 < messages.length ? messages[i + 1] : null;
      if (prev == null || !_sameDay(prev.sentAt, m.sentAt)) {
        items.add(
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Center(
              child: _Pill(
                text: formatDayLabel(
                  m.sentAt,
                  locale,
                  today: l10n.chatsToday,
                  yesterday: l10n.chatsYesterday,
                ),
              ),
            ),
          ),
        );
      }
      if (m.groupEvent != null) {
        items.add(
          Padding(
            key: ValueKey('group-event-${m.id}'),
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Center(
              child: _Pill(text: groupEventText(m, widget.senderName(m), l10n)),
            ),
          ),
        );
        continue;
      }
      bool joins(Message? other) =>
          other != null &&
          other.groupEvent == null &&
          other.senderJid == m.senderJid &&
          _sameDay(other.sentAt, m.sentAt) &&
          other.sentAt.difference(m.sentAt).abs() < _groupGap;
      final replied = m.replyTo == null ? null : byId[m.replyTo];
      final groupIncoming = chat.kind == ChatKind.group && !m.outgoing;
      items.add(
        _MessageRow(
          key: _keys.putIfAbsent(m.id, GlobalKey.new),
          message: m,
          onAction: (action) => widget.onAction(m, action),
          builder: (sideActions) => MessageBubble(
            message: m,
            showSender: groupIncoming && !joins(prev),
            senderLabel: groupIncoming ? widget.senderName(m) : null,
            // The sender's avatar beside the last bubble of their run.
            senderAvatar: !groupIncoming
                ? null
                : joins(next)
                ? const SizedBox(width: 28)
                : ChatAvatar(
                    key: ValueKey('sender-avatar-${m.id}'),
                    title: widget.senderName(m),
                    radius: 14,
                  ),
            first: !joins(prev),
            last: !joins(next),
            replied: replied,
            replyName: replied == null ? '' : _nameOf(replied, l10n),
            onReplyTap: m.replyTo == null ? null : () => _scrollTo(m.replyTo!),
            onReactionTap: (emoji) => widget.onAction(m, emoji),
            sideActions: sideActions,
            highlighted: _highlighted == m.id,
          ),
        ),
      );
    }
    if (chat.typing) items.add(const _TypingBubble());

    final reversed = items.reversed.toList();
    return SelectionArea(
      child: ListView.builder(
        controller: _scroll,
        reverse: true,
        padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
        itemCount: reversed.length,
        itemBuilder: (context, i) => reversed[i],
      ),
    );
  }
}

/// One message with its context menu (right-click, long-press) and, while
/// the pointer is over it, the hover bar.
class _MessageRow extends StatefulWidget {
  const _MessageRow({
    super.key,
    required this.message,
    required this.onAction,
    required this.builder,
  });

  final Message message;
  final ValueChanged<Object> onAction;
  final Widget Function(Widget? sideActions) builder;

  @override
  State<_MessageRow> createState() => _MessageRowState();
}

class _MessageRowState extends State<_MessageRow> {
  bool _hover = false;

  Future<void> _menu(Offset position) async {
    final choice = await showMessageMenu(context, position, widget.message);
    if (choice != null && mounted) widget.onAction(choice);
  }

  @override
  Widget build(BuildContext context) {
    final actions = actionsFor(widget.message);
    final bar = MessageHoverBar(
      actions: actions,
      onAction: widget.onAction,
      onMore: _menu,
    );
    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTapUp: (d) => _menu(d.globalPosition),
        onLongPressStart: (d) => _menu(d.globalPosition),
        child: widget.builder(
          Visibility(
            visible: _hover,
            maintainSize: true,
            maintainAnimation: true,
            maintainState: true,
            child: bar,
          ),
        ),
      ),
    );
  }
}

/// The peer's safety number changed: sending is paused until the user
/// accepts the new one.
class _SafetyNumberBanner extends ConsumerWidget {
  const _SafetyNumberBanner({required this.chat});

  final Chat chat;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return Container(
      key: const ValueKey('safety-number-banner'),
      margin: const EdgeInsets.fromLTRB(20, 8, 20, 0),
      padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
      decoration: BoxDecoration(
        color: theme.colorScheme.errorContainer,
        borderRadius: BorderRadius.circular(SkylarRadius.xl),
      ),
      child: Row(
        children: [
          Icon(
            Icons.gpp_maybe_outlined,
            color: theme.colorScheme.onErrorContainer,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              l10n.chatsSafetyNumberChanged(chat.title),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onErrorContainer,
              ),
            ),
          ),
          TextButton(
            onPressed: () => ref
                .read(chatRepositoryProvider)
                .acceptSafetyNumberChange(chat.id),
            child: Text(l10n.chatsSafetyNumberAccept),
          ),
        ],
      ),
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({required this.text, this.icon});

  final String text;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final surfaces = context.surfaces;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      decoration: BoxDecoration(
        color: surfaces.panel,
        borderRadius: BorderRadius.circular(SkylarRadius.pill),
        border: Border.all(color: surfaces.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: surfaces.muted),
            const SizedBox(width: 6),
          ],
          Text(
            text,
            style: Theme.of(context).textTheme.labelSmall
                ?.copyWith(color: surfaces.muted),
          ),
        ],
      ),
    );
  }
}

class _TypingBubble extends StatelessWidget {
  const _TypingBubble();

  @override
  Widget build(BuildContext context) {
    final surfaces = context.surfaces;
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Container(
        margin: const EdgeInsets.only(top: 6, bottom: 2),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: surfaces.incomingBubble,
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: surfaces.border),
        ),
        child: const TypingDots(),
      ),
    );
  }
}

class MessageBubble extends StatelessWidget {
  const MessageBubble({
    super.key,
    required this.message,
    this.showSender = false,
    this.senderLabel,
    this.senderAvatar,
    this.first = true,
    this.last = true,
    this.replied,
    this.replyName = '',
    this.onReplyTap,
    this.onReactionTap,
    this.sideActions,
    this.highlighted = false,
  });

  final Message message;
  final bool showSender;

  /// The sender's name above the first bubble of a run in a group (else
  /// their account's user part).
  final String? senderLabel;

  /// Shown at the start of an incoming group bubble: the sender's avatar,
  /// or a spacer of its width.
  final Widget? senderAvatar;

  /// First / last in a run from the same sender; shapes the corners.
  final bool first;
  final bool last;

  /// The message this one replies to, when loaded, and its sender's name.
  final Message? replied;
  final String replyName;

  /// Tapping the reply quote (scrolls to the original).
  final VoidCallback? onReplyTap;

  /// Tapping a reaction chip toggles our own reaction.
  final ValueChanged<String>? onReactionTap;

  /// Shown beside the bubble (the hover bar), on the side facing the
  /// middle of the conversation.
  final Widget? sideActions;

  /// Briefly tinted after scrolling to it from a reply.
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final surfaces = context.surfaces;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final out = message.outgoing;
    final fg = out ? Colors.white : surfaces.onIncomingBubble;
    final metaColor = out
        ? Colors.white.withValues(alpha: 0.75)
        : surfaces.muted;

    const big = Radius.circular(18);
    const small = Radius.circular(6);
    final radius = BorderRadiusDirectional.only(
      topStart: out || first ? big : small,
      bottomStart: out || last ? big : small,
      topEnd: !out || first ? big : small,
      bottomEnd: !out || last ? big : small,
    ).resolve(Directionality.of(context));

    final meta = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (message.edited) ...[
          Text(
            l10n.messageEdited,
            style: theme.textTheme.labelSmall?.copyWith(
              color: metaColor,
              fontSize: 10.5,
            ),
          ),
          const SizedBox(width: 4),
        ],
        Text(
          formatMessageTime(message.sentAt, locale),
          style: theme.textTheme.labelSmall?.copyWith(
            color: metaColor,
            fontSize: 10.5,
          ),
        ),
        if (out) ...[
          const SizedBox(width: 3),
          StatusTicks(status: message.status, size: 14, color: metaColor),
        ],
      ],
    );

    final reactions = message.deleted
        ? const <ReactionCount>[]
        : message.reactionCounts;
    final bubble = ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: (MediaQuery.sizeOf(context).width * 0.48).clamp(260, 560),
      ),
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: out ? SkylarColors.brandGradient : null,
          color: out ? null : surfaces.incomingBubble,
          borderRadius: radius,
          border: out ? null : Border.all(color: surfaces.border),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.04),
              blurRadius: 4,
              offset: const Offset(0, 1),
            ),
          ],
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 8, 12, 7),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showSender)
                Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Text(
                    senderLabel ?? message.senderJid.split('@').first,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: SkylarColors.avatar(message.senderJid)
                          .colors
                          .first,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              if (message.replyTo != null && !message.deleted)
                Padding(
                  padding: const EdgeInsets.only(top: 2, bottom: 6),
                  child: ReplyQuote(
                    key: ValueKey('reply-quote-${message.id}'),
                    message: replied,
                    name: replyName,
                    foreground: fg,
                    accent: out ? Colors.white : theme.colorScheme.primary,
                    onTap: onReplyTap,
                  ),
                ),
              if (message.attachment != null && !message.deleted) ...[
                AttachmentView(
                  message: message,
                  foreground: fg,
                  muted: metaColor,
                ),
                Align(alignment: AlignmentDirectional.centerEnd, child: meta),
              ] else
                // Time sits on the last line when it fits, like most
                // messengers: reserve its width with an invisible copy.
                Wrap(
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.end,
                  spacing: 10,
                  children: [
                    Text.rich(
                      TextSpan(
                        children: [
                          if (message.deleted)
                            WidgetSpan(
                              alignment: PlaceholderAlignment.middle,
                              child: Padding(
                                padding: const EdgeInsetsDirectional.only(
                                  end: 4,
                                ),
                                child: Icon(
                                  Icons.block_rounded,
                                  size: 14,
                                  color: metaColor,
                                ),
                              ),
                            ),
                          TextSpan(
                            text: message.deleted
                                ? l10n.messageDeleted
                                : message.undecryptable
                                ? l10n.messageUndecryptable
                                : message.text,
                          ),
                        ],
                      ),
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: message.deleted ? metaColor : fg,
                        fontSize: 14.5,
                        height: 1.35,
                        fontStyle: message.undecryptable || message.deleted
                            ? FontStyle.italic
                            : null,
                      ),
                    ),
                    meta,
                  ],
                ),
              // A failed upload or download says why on the file row.
              if (message.status == MessageStatus.failed &&
                  message.error != null &&
                  (message.attachment == null ||
                      message.attachment!.failure == AttachmentFailure.notSent))
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    message.error!,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: metaColor,
                      fontStyle: FontStyle.italic,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );

    return AnimatedContainer(
      duration: const Duration(milliseconds: 300),
      color: highlighted
          ? theme.colorScheme.primary.withValues(alpha: 0.10)
          : Colors.transparent,
      padding: EdgeInsets.only(top: first ? 6 : 1.5, bottom: last ? 2 : 0),
      child: Align(
        alignment: out
            ? AlignmentDirectional.centerEnd
            : AlignmentDirectional.centerStart,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: out
              ? CrossAxisAlignment.end
              : CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: senderAvatar == null
                  ? CrossAxisAlignment.center
                  : CrossAxisAlignment.end,
              children: [
                if (!out && senderAvatar != null) ...[
                  senderAvatar!,
                  const SizedBox(width: 8),
                ],
                if (out && sideActions != null) sideActions!,
                Flexible(child: bubble),
                if (!out && sideActions != null) sideActions!,
              ],
            ),
            if (reactions.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 3, bottom: 2),
                child: ReactionChips(counts: reactions, onTap: onReactionTap),
              ),
          ],
        ),
      ),
    );
  }
}

/// Enter sends, Shift+Enter inserts a new line (desktop convention). Sends
/// typing notifications while the user types.
class _Composer extends StatefulWidget {
  const _Composer({
    super.key,
    required this.onSend,
    required this.onTyping,
    this.onAttach,
    this.replyTo,
    this.replyName = '',
    this.editing,
    this.onCancelMode,
  });

  final ValueChanged<String> onSend;
  final VoidCallback? onAttach;
  final ValueChanged<bool> onTyping;

  /// Writing a reply to this message (a quote shows above the field).
  final Message? replyTo;
  final String replyName;

  /// Editing this message: the field holds its text and sending saves it.
  final Message? editing;

  /// Leaves reply or edit mode (the close button, Escape).
  final VoidCallback? onCancelMode;

  @override
  State<_Composer> createState() => _ComposerState();
}

class _ComposerState extends State<_Composer> {
  final _controller = TextEditingController();
  late final _focus = FocusNode(onKeyEvent: _onKey);
  Timer? _pause;
  bool _typing = false;

  @override
  void initState() {
    super.initState();
    _focus.requestFocus();
    _controller.addListener(_onChanged);
  }

  @override
  void didUpdateWidget(_Composer old) {
    super.didUpdateWidget(old);
    final editing = widget.editing;
    if (editing != null && editing.id != old.editing?.id) {
      _stopTyping();
      _controller.value = TextEditingValue(
        text: editing.text,
        selection: TextSelection.collapsed(offset: editing.text.length),
      );
      _focus.requestFocus();
    } else if (editing == null && old.editing != null) {
      // Edit cancelled or saved: don't leave the old text behind.
      _controller.clear();
    }
    if (widget.replyTo != null && widget.replyTo?.id != old.replyTo?.id) {
      _focus.requestFocus();
    }
  }

  @override
  void dispose() {
    _pause?.cancel();
    if (_typing) widget.onTyping(false);
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _onChanged() {
    // Editing an old message is not typing a new one.
    final hasText =
        _controller.text.trim().isNotEmpty && widget.editing == null;
    _pause?.cancel();
    if (hasText) {
      if (!_typing) {
        _typing = true;
        widget.onTyping(true);
      }
      _pause = Timer(const Duration(seconds: 5), _stopTyping);
    } else {
      _stopTyping();
    }
  }

  void _stopTyping() {
    _pause?.cancel();
    if (_typing) {
      _typing = false;
      widget.onTyping(false);
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.enter &&
        !HardwareKeyboard.instance.isShiftPressed) {
      _send();
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape &&
        (widget.replyTo != null || widget.editing != null)) {
      widget.onCancelMode?.call();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _send() {
    final text = _controller.text;
    if (text.trim().isEmpty) return;
    _pause?.cancel();
    _typing = false; // the message itself ends the typing state
    widget.onSend(text);
    _controller.clear();
    _focus.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final surfaces = context.surfaces;
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
      child: Container(
        padding: const EdgeInsets.fromLTRB(6, 6, 6, 6),
        decoration: BoxDecoration(
          color: surfaces.panel,
          borderRadius: BorderRadius.circular(SkylarRadius.xl + 4),
          border: Border.all(color: surfaces.border),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.05),
              blurRadius: 16,
              offset: const Offset(0, 4),
            ),
          ],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.replyTo != null || widget.editing != null)
              _ComposerBanner(
                replyTo: widget.replyTo,
                replyName: widget.replyName,
                editing: widget.editing,
                onClose: widget.onCancelMode,
              ),
            _row(context, l10n),
          ],
        ),
      ),
    );
  }

  Widget _row(BuildContext context, AppLocalizations l10n) {
    final editing = widget.editing != null;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        if (!editing)
          IconButton(
            tooltip: l10n.composerAttach,
            key: const ValueKey('composer-attach'),
            icon: const Icon(Icons.add_circle_outline_rounded),
            onPressed: widget.onAttach,
          )
        else
          const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: _controller,
            focusNode: _focus,
            minLines: 1,
            maxLines: 6,
            keyboardType: TextInputType.multiline,
            style: const TextStyle(fontSize: 14.5),
            decoration: InputDecoration(
              hintText: l10n.composerHint,
              filled: false,
              border: InputBorder.none,
              focusedBorder: InputBorder.none,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 4,
                vertical: 12,
              ),
            ),
          ),
        ),
        ListenableBuilder(
          listenable: _controller,
          builder: (context, _) {
            final enabled = _controller.text.trim().isNotEmpty;
            return AnimatedOpacity(
              duration: const Duration(milliseconds: 150),
              opacity: enabled ? 1 : 0.45,
              child: Tooltip(
                message: editing ? l10n.composerSave : l10n.composerSend,
                child: Material(
                  shape: const CircleBorder(),
                  clipBehavior: Clip.antiAlias,
                  child: Ink(
                    decoration: const BoxDecoration(
                      gradient: SkylarColors.brandGradient,
                    ),
                    child: InkWell(
                      onTap: enabled ? _send : null,
                      child: SizedBox.square(
                        dimension: 40,
                        child: Icon(
                          editing
                              ? Icons.check_rounded
                              : Icons.arrow_upward_rounded,
                          color: Colors.white,
                          size: 22,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }
}

/// Above the composer: the quote being replied to, or "Edit message" with
/// the original text, and a button to leave that mode.
class _ComposerBanner extends StatelessWidget {
  const _ComposerBanner({
    required this.replyTo,
    required this.replyName,
    required this.editing,
    required this.onClose,
  });

  final Message? replyTo;
  final String replyName;
  final Message? editing;
  final VoidCallback? onClose;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final editing = this.editing;
    return Padding(
      key: const ValueKey('composer-banner'),
      padding: const EdgeInsetsDirectional.fromSTEB(8, 2, 0, 4),
      child: Row(
        children: [
          Icon(
            editing != null ? Icons.edit_outlined : Icons.reply_rounded,
            size: 18,
            color: theme.colorScheme.primary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: editing != null
                ? ReplyQuote(message: editing, name: l10n.composerEditing)
                : ReplyQuote(
                    message: replyTo,
                    name: l10n.composerReplyingTo(replyName),
                  ),
          ),
          IconButton(
            key: const ValueKey('composer-cancel-mode'),
            tooltip: l10n.composerCancel,
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.close_rounded, size: 18),
            onPressed: onClose,
          ),
        ],
      ),
    );
  }
}
