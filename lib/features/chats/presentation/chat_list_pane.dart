import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../application/chat_providers.dart';
import '../../contacts/application/contacts_controller.dart';
import '../domain/models.dart';
import 'group_widgets.dart';
import 'widgets.dart';

class ChatListPane extends ConsumerWidget {
  const ChatListPane({super.key, this.selectedChatId});

  final String? selectedChatId;

  Future<void> _newChat(BuildContext context, WidgetRef ref) async {
    final l10n = AppLocalizations.of(context);
    final controller = TextEditingController();
    final jid = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.chatsNewChat),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(hintText: l10n.chatsNewChatHint),
          onSubmitted: (v) => Navigator.pop(context, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: Text(l10n.chatsNewChatOpen),
          ),
        ],
      ),
    );
    controller.dispose();
    final value = jid?.trim() ?? '';
    if (value.isEmpty || !value.contains('@') || !context.mounted) return;
    final id = ref.read(chatRepositoryProvider).openDirectChat(value);
    context.go('/chats/${Uri.encodeComponent(id)}');
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final chats = ref.watch(filteredChatsProvider);
    final filter = ref.watch(chatFilterProvider);
    final searching = ref.watch(chatSearchQueryProvider).isNotEmpty;

    return ColoredBox(
      color: context.surfaces.panel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.fromLTRB(20, macTitlebarInset + 14, 12, 12),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    l10n.navChats,
                    style: theme.textTheme.headlineSmall,
                  ),
                ),
                IconButton(
                  key: const ValueKey('new-group'),
                  tooltip: l10n.groupNew,
                  icon: const Icon(Icons.group_add_outlined),
                  onPressed: () => showCreateGroupDialog(context, ref),
                ),
                IconButton(
                  tooltip: l10n.chatsNewChat,
                  icon: const Icon(Icons.edit_square),
                  onPressed: () => _newChat(context, ref),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: TextField(
              decoration: InputDecoration(
                hintText: l10n.chatsSearchHint,
                prefixIcon: const Icon(Icons.search_rounded, size: 20),
              ),
              onChanged: ref.read(chatSearchQueryProvider.notifier).set,
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Wrap(
              spacing: 8,
              children: [
                for (final (value, label) in [
                  (ChatFilter.all, l10n.chatsFilterAll),
                  (ChatFilter.unread, l10n.chatsFilterUnread),
                  (ChatFilter.groups, l10n.chatsFilterGroups),
                ])
                  ChoiceChip(
                    label: Text(label),
                    selected: filter == value,
                    onSelected: (_) =>
                        ref.read(chatFilterProvider.notifier).set(value),
                  ),
              ],
            ),
          ),
          const GroupInvitesBanner(),
          Expanded(
            child: chats.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (e, _) => Center(child: Text('$e')),
              data: (list) => list.isEmpty
                  ? Center(
                      child: Text(
                        searching ? l10n.chatsNoMatches : l10n.chatsEmpty,
                        style: TextStyle(color: context.surfaces.muted),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
                      itemCount: list.length,
                      itemBuilder: (context, i) => _ChatTile(
                        chat: list[i],
                        selected: list[i].id == selectedChatId,
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ChatTile extends ConsumerWidget {
  const _ChatTile({required this.chat, required this.selected});

  final Chat chat;
  final bool selected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final surfaces = context.surfaces;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final last = chat.lastMessage;
    final unread = chat.unreadCount > 0;

    final Widget preview;
    if (chat.typing) {
      preview = Row(
        children: [
          TypingDots(color: scheme.primary, size: 5),
          const SizedBox(width: 6),
          Text(l10n.chatsTyping, style: TextStyle(color: scheme.primary)),
        ],
      );
    } else if (last != null) {
      preview = Row(
        children: [
          if (last.outgoing) ...[
            StatusTicks(status: last.status, size: 16),
            const SizedBox(width: 4),
          ],
          Expanded(
            child: Text(
              last.deleted
                  ? l10n.messageDeleted
                  : last.groupEvent != null
                  ? groupEventText(
                      last,
                      groupSenderName(
                        last,
                        ref.watch(contactsControllerProvider),
                      ),
                      l10n,
                    )
                  : chat.kind == ChatKind.group && !last.outgoing
                  ? '${groupSenderName(last, ref.watch(contactsControllerProvider))}: ${last.text}'
                  : last.text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: unread
                    ? theme.textTheme.bodyMedium?.color
                    : surfaces.muted,
                fontWeight: unread ? FontWeight.w500 : FontWeight.w400,
                fontStyle: last.deleted ? FontStyle.italic : null,
              ),
            ),
          ),
        ],
      );
    } else {
      preview = Text(
        chat.peer?.jid ?? '',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: surfaces.muted),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 1),
      child: Material(
        color: selected
            ? scheme.primary.withValues(alpha: 0.10)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(SkylarRadius.md),
        child: InkWell(
          borderRadius: BorderRadius.circular(SkylarRadius.md),
          onTap: () => context.go('/chats/${Uri.encodeComponent(chat.id)}'),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            child: Row(
              children: [
                ChatAvatar(
                  title: chat.title,
                  group: chat.kind == ChatKind.group,
                  online: chat.peer?.online ?? false,
                  image: chat.peer?.avatar,
                  radius: 24,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              chat.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w600,
                                fontSize: 15,
                              ),
                            ),
                          ),
                          if (chat.lastActivity case final t?)
                            Text(
                              formatChatTime(t, locale),
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: unread ? scheme.primary : surfaces.muted,
                                fontWeight: unread ? FontWeight.w600 : null,
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Expanded(child: preview),
                          if (unread) ...[
                            const SizedBox(width: 8),
                            Container(
                              constraints: const BoxConstraints(minWidth: 20),
                              height: 20,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                              ),
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                gradient: SkylarColors.brandGradient,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Text(
                                '${chat.unreadCount}',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
