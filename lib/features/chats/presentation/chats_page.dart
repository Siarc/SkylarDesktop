import 'package:material_ui/material_ui.dart';

import '../../../l10n/generated/app_localizations.dart';
import 'chat_list_pane.dart';
import 'conversation_pane.dart';

/// Two panes side by side on wide windows; one pane at a time when narrow.
class ChatsPage extends StatelessWidget {
  const ChatsPage({super.key, this.chatId});

  final String? chatId;

  static const double twoPaneBreakpoint = 720;
  static const double listWidth = 340;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final id = chatId;

    return LayoutBuilder(
      builder: (context, constraints) {
        final conversation = id == null
            ? _EmptyConversation(text: l10n.chatsSelectPrompt)
            : ConversationPane(key: ValueKey(id), chatId: id);

        if (constraints.maxWidth < twoPaneBreakpoint) {
          return id == null ? ChatListPane(selectedChatId: id) : conversation;
        }
        return Row(
          children: [
            SizedBox(
              width: listWidth,
              child: ChatListPane(selectedChatId: id),
            ),
            const VerticalDivider(width: 1),
            Expanded(child: conversation),
          ],
        );
      },
    );
  }
}

class _EmptyConversation extends StatelessWidget {
  const _EmptyConversation({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.forum_outlined,
            size: 64,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(height: 12),
          Text(text, style: theme.textTheme.bodyLarge),
        ],
      ),
    );
  }
}
