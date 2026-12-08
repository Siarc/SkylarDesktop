import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../chats/application/chat_providers.dart';
import '../application/contacts_controller.dart';

/// Opens (creating if needed) the direct chat with [jid].
void openChatWith(BuildContext context, WidgetRef ref, String jid) {
  final id = ref.read(chatRepositoryProvider).openDirectChat(jid);
  context.go('/chats/${Uri.encodeComponent(id)}');
}

Future<bool> _confirm(
  BuildContext context, {
  required String title,
  required String body,
  required String action,
}) async {
  final l10n = AppLocalizations.of(context);
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: Text(body),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: SkylarColors.danger),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(action),
        ),
      ],
    ),
  );
  return ok ?? false;
}

void _showError(BuildContext context, Object error) {
  if (!context.mounted) return;
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
    SnackBar(content: Text(AppLocalizations.of(context).errorGeneric)),
  );
}

/// Asks, then blocks [jid].
Future<void> confirmBlock(
  BuildContext context,
  WidgetRef ref,
  String jid,
  String name,
) async {
  final l10n = AppLocalizations.of(context);
  final ok = await _confirm(
    context,
    title: l10n.contactsBlockTitle(name),
    body: l10n.contactsBlockBody,
    action: l10n.contactsBlock,
  );
  if (!ok) return;
  try {
    await ref.read(contactsControllerProvider.notifier).block(jid);
  } catch (e) {
    if (context.mounted) _showError(context, e);
  }
}

Future<void> unblockContact(
  BuildContext context,
  WidgetRef ref,
  String jid,
) async {
  try {
    await ref.read(contactsControllerProvider.notifier).unblock(jid);
  } catch (e) {
    if (context.mounted) _showError(context, e);
  }
}

/// Asks, then removes [jid] from the contacts.
Future<void> confirmRemove(
  BuildContext context,
  WidgetRef ref,
  String jid,
  String name,
) async {
  final l10n = AppLocalizations.of(context);
  final ok = await _confirm(
    context,
    title: l10n.contactsRemoveTitle(name),
    body: l10n.contactsRemoveBody,
    action: l10n.contactsRemove,
  );
  if (!ok) return;
  try {
    await ref.read(contactsControllerProvider.notifier).remove(jid);
  } catch (e) {
    if (context.mounted) _showError(context, e);
  }
}

enum _ContactAction { message, block, unblock, remove }

/// "More" menu for one contact: message (optional), block or unblock, and
/// remove when in the contacts.
class ContactMenuButton extends ConsumerWidget {
  const ContactMenuButton({
    super.key,
    required this.jid,
    required this.name,
    this.withMessage = false,
  });

  final String jid;
  final String name;
  final bool withMessage;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final view = ref.watch(contactViewProvider(jid));
    return PopupMenuButton<_ContactAction>(
      key: ValueKey('contact-menu-$jid'),
      tooltip: l10n.contactsMore,
      icon: const Icon(Icons.more_vert_rounded),
      onSelected: (action) => switch (action) {
        _ContactAction.message => openChatWith(context, ref, jid),
        _ContactAction.block => confirmBlock(context, ref, jid, name),
        _ContactAction.unblock => unblockContact(context, ref, jid),
        _ContactAction.remove => confirmRemove(context, ref, jid, name),
      },
      itemBuilder: (_) => [
        if (withMessage)
          PopupMenuItem(
            value: _ContactAction.message,
            child: Text(l10n.contactsMessage),
          ),
        if (view.blocked)
          PopupMenuItem(
            value: _ContactAction.unblock,
            child: Text(l10n.contactsUnblock),
          )
        else
          PopupMenuItem(
            value: _ContactAction.block,
            child: Text(l10n.contactsBlock),
          ),
        if (view.roster != null)
          PopupMenuItem(
            value: _ContactAction.remove,
            child: Text(l10n.contactsRemove),
          ),
      ],
    );
  }
}
