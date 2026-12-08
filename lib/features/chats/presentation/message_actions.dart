import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../domain/models.dart';

/// What can be done with one message (context menu, hover bar).
enum MessageAction { reply, react, copy, edit, delete }

/// The reactions offered first, in the menu and the hover bar's picker.
const quickReactions = ['👍', '❤️', '😂', '😮', '😢', '🙏'];

/// The rest of the picker. A fixed set keeps the app free of an emoji
/// package; the protocol takes any emoji.
const moreReactions = [
  '😀', '😁', '😊', '😍', '🥰', '😘', '😎', '🤩', //
  '🤔', '🙄', '😅', '🤣', '😭', '😡', '🤯', '😱',
  '🥳', '😴', '🤗', '🤝', '👏', '🙌', '👌', '✌️',
  '💪', '👀', '🔥', '✨', '🎉', '💯', '✅', '❌',
  '👎', '💔', '⭐', '🌹', '☕', '🍕', '🚀', '🤲',
];

/// The actions that apply to [m]: nothing but "delete" for a deleted or
/// undecryptable message; edit only our own text that went out.
List<MessageAction> actionsFor(Message m) {
  if (m.deleted || m.undecryptable) return const [MessageAction.delete];
  final sent = m.status != MessageStatus.failed;
  return [
    if (sent) MessageAction.reply,
    if (sent) MessageAction.react,
    if (m.attachment == null) MessageAction.copy,
    if (m.outgoing && m.isText && sent) MessageAction.edit,
    MessageAction.delete,
  ];
}

extension MessageActionLabel on MessageAction {
  String label(AppLocalizations l10n) => switch (this) {
    MessageAction.reply => l10n.messageActionReply,
    MessageAction.react => l10n.messageActionReact,
    MessageAction.copy => l10n.messageActionCopy,
    MessageAction.edit => l10n.messageActionEdit,
    MessageAction.delete => l10n.messageActionDelete,
  };

  IconData get icon => switch (this) {
    MessageAction.reply => Icons.reply_rounded,
    MessageAction.react => Icons.add_reaction_outlined,
    MessageAction.copy => Icons.copy_rounded,
    MessageAction.edit => Icons.edit_outlined,
    MessageAction.delete => Icons.delete_outline_rounded,
  };
}

/// The context menu for [m] at [position] (global): quick reactions on top,
/// then the actions. Returns a [MessageAction], an emoji [String] or null.
Future<Object?> showMessageMenu(
  BuildContext context,
  Offset position,
  Message m,
) {
  final l10n = AppLocalizations.of(context);
  final actions = actionsFor(m);
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  final local = overlay.globalToLocal(position);
  return showMenu<Object>(
    context: context,
    position: RelativeRect.fromRect(
      Rect.fromLTWH(local.dx, local.dy, 0, 0),
      Offset.zero & overlay.size,
    ),
    items: [
      if (actions.contains(MessageAction.react))
        _QuickReactionsEntry(mine: m.myReactions),
      for (final a in actions)
        PopupMenuItem<Object>(
          key: ValueKey('message-action-${a.name}'),
          value: a,
          child: Row(
            children: [
              Icon(
                a.icon,
                size: 18,
                color: a == MessageAction.delete
                    ? Theme.of(context).colorScheme.error
                    : null,
              ),
              const SizedBox(width: 12),
              Text(a.label(l10n)),
            ],
          ),
        ),
    ],
  );
}

/// A row of [quickReactions] as the menu's first entry.
class _QuickReactionsEntry extends PopupMenuEntry<Object> {
  const _QuickReactionsEntry({required this.mine});

  final List<String> mine;

  @override
  double get height => 48;

  @override
  bool represents(Object? value) => false;

  @override
  State<_QuickReactionsEntry> createState() => _QuickReactionsEntryState();
}

class _QuickReactionsEntryState extends State<_QuickReactionsEntry> {
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
    child: QuickReactionRow(
      mine: widget.mine,
      onPick: (emoji) => Navigator.of(context).pop(emoji),
    ),
  );
}

/// [quickReactions] as buttons; ours are highlighted.
class QuickReactionRow extends StatelessWidget {
  const QuickReactionRow({
    super.key,
    required this.onPick,
    this.mine = const [],
    this.onMore,
  });

  final ValueChanged<String> onPick;
  final List<String> mine;
  final VoidCallback? onMore;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final e in quickReactions)
          _EmojiButton(
            key: ValueKey('quick-reaction-$e'),
            emoji: e,
            selected: mine.contains(e),
            onTap: () => onPick(e),
          ),
        if (onMore != null)
          IconButton(
            key: const ValueKey('reaction-more'),
            tooltip: AppLocalizations.of(context).reactionMore,
            visualDensity: VisualDensity.compact,
            icon: Icon(Icons.add_rounded, color: scheme.onSurfaceVariant),
            onPressed: onMore,
          ),
      ],
    );
  }
}

class _EmojiButton extends StatelessWidget {
  const _EmojiButton({
    super.key,
    required this.emoji,
    required this.onTap,
    this.selected = false,
    this.size = 22,
  });

  final String emoji;
  final VoidCallback onTap;
  final bool selected;
  final double size;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      customBorder: const CircleBorder(),
      child: Container(
        padding: const EdgeInsets.all(5),
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: selected ? scheme.primary.withValues(alpha: 0.15) : null,
        ),
        child: Text(emoji, style: TextStyle(fontSize: size)),
      ),
    );
  }
}

/// The emoji picker: quick reactions and the rest. Returns the emoji or
/// null.
Future<String?> showReactionPicker(
  BuildContext context, {
  List<String> mine = const [],
}) => showDialog<String>(
  context: context,
  builder: (context) {
    final l10n = AppLocalizations.of(context);
    return Dialog(
      key: const ValueKey('reaction-picker'),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              QuickReactionRow(
                mine: mine,
                onPick: (e) => Navigator.of(context).pop(e),
              ),
              const Divider(height: 20),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: Text(
                  l10n.reactionMore,
                  style: Theme.of(context).textTheme.labelMedium,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                children: [
                  for (final e in moreReactions)
                    _EmojiButton(
                      key: ValueKey('reaction-$e'),
                      emoji: e,
                      size: 20,
                      selected: mine.contains(e),
                      onTap: () => Navigator.of(context).pop(e),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  },
);

enum DeleteChoice { forEveryone, forMe }

/// Asks how to delete [m]: for everyone (our own, not yet deleted) or only
/// on this device.
Future<DeleteChoice?> showDeleteDialog(BuildContext context, Message m) {
  final everyone = m.outgoing && !m.deleted && !m.undecryptable;
  return showDialog<DeleteChoice>(
    context: context,
    builder: (context) {
      final l10n = AppLocalizations.of(context);
      final error = Theme.of(context).colorScheme.error;
      return AlertDialog(
        key: const ValueKey('delete-dialog'),
        title: Text(l10n.messageDeleteTitle),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(l10n.cancel),
          ),
          TextButton(
            key: const ValueKey('delete-for-me'),
            onPressed: () => Navigator.of(context).pop(DeleteChoice.forMe),
            child: Text(l10n.messageDeleteForMe),
          ),
          if (everyone)
            TextButton(
              key: const ValueKey('delete-for-everyone'),
              style: TextButton.styleFrom(foregroundColor: error),
              onPressed: () =>
                  Navigator.of(context).pop(DeleteChoice.forEveryone),
              child: Text(l10n.messageDeleteForEveryone),
            ),
        ],
      );
    },
  );
}

/// The small bar shown beside a bubble while the pointer is over it.
class MessageHoverBar extends StatelessWidget {
  const MessageHoverBar({
    super.key,
    required this.actions,
    required this.onAction,
    required this.onMore,
  });

  final List<MessageAction> actions;
  final ValueChanged<MessageAction> onAction;

  /// Opens the full menu at the given global position.
  final ValueChanged<Offset> onMore;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final surfaces = context.surfaces;
    Widget button(MessageAction a) => IconButton(
      key: ValueKey('hover-${a.name}'),
      tooltip: a.label(l10n),
      visualDensity: VisualDensity.compact,
      iconSize: 18,
      color: surfaces.muted,
      icon: Icon(a.icon),
      onPressed: () => onAction(a),
    );
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        color: surfaces.panel,
        borderRadius: BorderRadius.circular(SkylarRadius.pill),
        border: Border.all(color: surfaces.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (actions.contains(MessageAction.react))
            button(MessageAction.react),
          if (actions.contains(MessageAction.reply))
            button(MessageAction.reply),
          Builder(
            builder: (context) => IconButton(
              key: const ValueKey('hover-more'),
              tooltip: l10n.messageActionMore,
              visualDensity: VisualDensity.compact,
              iconSize: 18,
              color: surfaces.muted,
              icon: const Icon(Icons.more_horiz_rounded),
              onPressed: () {
                final box = context.findRenderObject()! as RenderBox;
                onMore(box.localToGlobal(box.size.bottomCenter(Offset.zero)));
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Reaction chips under a bubble: each emoji with its count; ours are
/// highlighted and tapping toggles our own.
class ReactionChips extends StatelessWidget {
  const ReactionChips({super.key, required this.counts, this.onTap});

  final List<ReactionCount> counts;
  final ValueChanged<String>? onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final surfaces = context.surfaces;
    return Wrap(
      spacing: 4,
      runSpacing: 4,
      children: [
        for (final r in counts)
          Tooltip(
            message: l10n.reactionTooltip(r.emoji, r.count),
            child: Material(
              key: ValueKey('reaction-chip-${r.emoji}'),
              color: r.mine
                  ? theme.colorScheme.primary.withValues(alpha: 0.14)
                  : surfaces.panel,
              shape: StadiumBorder(
                side: BorderSide(
                  color: r.mine ? theme.colorScheme.primary : surfaces.border,
                ),
              ),
              child: InkWell(
                customBorder: const StadiumBorder(),
                onTap: onTap == null ? null : () => onTap!(r.emoji),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(r.emoji, style: const TextStyle(fontSize: 14)),
                      if (r.count > 1) ...[
                        const SizedBox(width: 4),
                        Text(
                          '${r.count}',
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: r.mine
                                ? theme.colorScheme.primary
                                : surfaces.muted,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// A quote of the message replied to: in a bubble above the text, and above
/// the composer while writing a reply. [message] null: not available here.
class ReplyQuote extends StatelessWidget {
  const ReplyQuote({
    super.key,
    required this.message,
    required this.name,
    this.foreground,
    this.accent,
    this.onTap,
  });

  final Message? message;
  final String name;
  final Color? foreground;
  final Color? accent;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final fg = foreground ?? theme.textTheme.bodyMedium?.color;
    final bar = accent ?? theme.colorScheme.primary;
    final m = message;
    final text = switch (m) {
      null => l10n.messageReplyUnavailable,
      Message(deleted: true) => l10n.messageDeleted,
      Message(undecryptable: true) => l10n.messageUndecryptable,
      _ => m.text,
    };
    final italic = m == null || m.deleted || m.undecryptable;
    return Material(
      color: bar.withValues(alpha: 0.12),
      borderRadius: BorderRadius.circular(SkylarRadius.sm),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            border: BorderDirectional(start: BorderSide(color: bar, width: 3)),
          ),
          padding: const EdgeInsetsDirectional.fromSTEB(8, 4, 8, 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (m != null)
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: bar,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              Text(
                text,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: fg?.withValues(alpha: 0.85),
                  fontStyle: italic ? FontStyle.italic : null,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
