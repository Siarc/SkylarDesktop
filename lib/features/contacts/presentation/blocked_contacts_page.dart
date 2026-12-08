import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../chats/presentation/widgets.dart';
import '../application/contacts_controller.dart';
import 'contact_actions.dart';

/// Settings → Blocked contacts: everyone on our blocklist, each with
/// Unblock.
class BlockedContactsPage extends ConsumerWidget {
  const BlockedContactsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final surfaces = context.surfaces;
    final state = ref.watch(contactsControllerProvider);
    final blocked = [for (final jid in state.blocked) state.viewOf(jid)]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

    return ColoredBox(
      color: surfaces.canvas,
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: ListView(
            padding: EdgeInsets.fromLTRB(32, macTitlebarInset + 20, 32, 40),
            children: [
              Row(
                children: [
                  IconButton(
                    tooltip: MaterialLocalizations.of(context)
                        .backButtonTooltip,
                    icon: const BackButtonIcon(),
                    onPressed: () => context.go('/settings'),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    l10n.settingsBlocked,
                    style: theme.textTheme.headlineSmall,
                  ),
                ],
              ),
              const SizedBox(height: 24),
              if (!state.enabled)
                Text(
                  l10n.contactsUnavailable,
                  style: TextStyle(color: surfaces.muted),
                )
              else if (blocked.isEmpty)
                Text(l10n.blockedEmpty, style: TextStyle(color: surfaces.muted))
              else
                Card(
                  child: Column(
                    children: [
                      for (final c in blocked)
                        ListTile(
                          key: ValueKey('blocked-${c.jid}'),
                          leading: ChatAvatar(
                            title: c.name,
                            image: c.avatar,
                            radius: 20,
                          ),
                          title: Text(c.name),
                          subtitle: Text(
                            ContactsState.phoneOf(c.jid) ?? c.jid,
                            style: TextStyle(color: surfaces.muted),
                          ),
                          trailing: OutlinedButton(
                            onPressed: () =>
                                unblockContact(context, ref, c.jid),
                            child: Text(l10n.contactsUnblock),
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
