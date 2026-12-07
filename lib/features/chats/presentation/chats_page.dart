import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import 'chat_list_pane.dart';
import 'conversation_pane.dart';
import 'widgets.dart';

/// Two panes side by side on wide windows; one pane at a time when narrow.
class ChatsPage extends StatelessWidget {
  const ChatsPage({super.key, this.chatId});

  final String? chatId;

  static const double twoPaneBreakpoint = 720;
  static const double listWidth = 348;

  @override
  Widget build(BuildContext context) {
    final id = chatId;

    return LayoutBuilder(
      builder: (context, constraints) {
        final conversation = id == null
            ? const _Welcome()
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
            VerticalDivider(width: 1, color: context.surfaces.border),
            Expanded(child: conversation),
          ],
        );
      },
    );
  }
}

class _Welcome extends StatelessWidget {
  const _Welcome();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final surfaces = context.surfaces;
    return ColoredBox(
      color: surfaces.canvas,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SkylarLogo(size: 72),
              const SizedBox(height: 24),
              Text(
                l10n.homeWelcomeTitle,
                style: theme.textTheme.headlineSmall,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              Text(
                l10n.homeWelcomeBody,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: surfaces.muted,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 28),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.lock_outline_rounded,
                    size: 14,
                    color: surfaces.muted,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      l10n.chatsEncryptedNote,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: surfaces.muted,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
