import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../l10n/generated/app_localizations.dart';
import '../application/chat_providers.dart';
import '../data/mock_chat_repository.dart';
import '../domain/models.dart';
import 'widgets.dart';

class ChatListPane extends ConsumerWidget {
  const ChatListPane({super.key, this.selectedChatId});

  final String? selectedChatId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final chats = ref.watch(filteredChatsProvider);

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
          child: TextField(
            decoration: InputDecoration(
              hintText: l10n.chatsSearchHint,
              prefixIcon: const Icon(Icons.search, size: 20),
            ),
            onChanged: ref.read(chatSearchQueryProvider.notifier).set,
          ),
        ),
        Expanded(
          child: chats.when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, _) => Center(child: Text('$e')),
            data: (list) => list.isEmpty
                ? Center(child: Text(l10n.chatsEmpty))
                : ListView.builder(
                    itemCount: list.length,
                    itemBuilder: (context, i) => _ChatTile(
                      chat: list[i],
                      selected: list[i].id == selectedChatId,
                    ),
                  ),
          ),
        ),
      ],
    );
  }
}

class _ChatTile extends StatelessWidget {
  const _ChatTile({required this.chat, required this.selected});

  final Chat chat;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final last = chat.lastMessage;

    final Widget subtitle;
    if (chat.typing) {
      subtitle = Text(
        l10n.chatsTyping,
        style: TextStyle(color: scheme.primary, fontStyle: FontStyle.italic),
      );
    } else if (last != null) {
      subtitle = Row(
        children: [
          if (last.outgoing) ...[
            StatusTicks(status: last.status),
            const SizedBox(width: 4),
          ],
          Expanded(
            child: Text(
              chat.kind == ChatKind.group && !last.outgoing
                  ? '${_senderName(last.senderJid)}: ${last.text}'
                  : last.text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      );
    } else {
      subtitle = const SizedBox.shrink();
    }

    return ListTile(
      selected: selected,
      selectedTileColor: scheme.secondaryContainer.withValues(alpha: 0.5),
      leading: ChatAvatar(
        title: chat.title,
        group: chat.kind == ChatKind.group,
        online: chat.peer?.online ?? false,
      ),
      title: Text(chat.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: subtitle,
      trailing: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          if (chat.lastActivity case final t?)
            Text(
              formatChatTime(t, locale),
              style: theme.textTheme.labelSmall?.copyWith(
                color: chat.unreadCount > 0 ? scheme.primary : null,
              ),
            ),
          const SizedBox(height: 4),
          if (chat.unreadCount > 0)
            Badge(
              label: Text('${chat.unreadCount}'),
              backgroundColor: scheme.primary,
              textColor: scheme.onPrimary,
            )
          else
            const SizedBox(height: 16),
        ],
      ),
      onTap: () => context.go('/chats/${chat.id}'),
    );
  }

  /// The mock repository has no contact directory; show the local part.
  static String _senderName(String jid) => jid == MockChatRepository.selfJid
      ? jid
      : jid
            .split('@')
            .first
            .replaceFirstMapped(RegExp(r'^.'), (m) => m[0]!.toUpperCase());
}
