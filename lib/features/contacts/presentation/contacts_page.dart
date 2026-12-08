import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../chats/presentation/widgets.dart';
import '../application/contacts_controller.dart';
import 'add_contact_dialog.dart';
import 'contact_actions.dart';

/// The Contacts tab: incoming requests, then every contact with photo,
/// name and online / last seen; search; add by phone number. Tapping a
/// contact opens the chat with them.
class ContactsPage extends ConsumerStatefulWidget {
  const ContactsPage({super.key});

  @override
  ConsumerState<ContactsPage> createState() => _ContactsPageState();
}

class _ContactsPageState extends ConsumerState<ContactsPage> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final surfaces = context.surfaces;
    final state = ref.watch(contactsControllerProvider);
    final q = _query.trim().toLowerCase();
    final contacts = [
      for (final c in state.contacts)
        if (q.isEmpty ||
            c.name.toLowerCase().contains(q) ||
            c.jid.toLowerCase().contains(q))
          c,
    ];

    return Material(
      color: surfaces.canvas,
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: EdgeInsets.fromLTRB(32, macTitlebarInset + 20, 32, 12),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        l10n.navContacts,
                        style: theme.textTheme.headlineSmall,
                      ),
                    ),
                    if (state.enabled)
                      FilledButton.icon(
                        key: const ValueKey('contacts-add'),
                        icon: const Icon(Icons.person_add_alt_1_rounded),
                        label: Text(l10n.contactsAdd),
                        onPressed: () => showAddContactDialog(context),
                      ),
                  ],
                ),
              ),
              if (!state.enabled)
                Expanded(
                  child: Center(
                    child: Text(
                      l10n.contactsUnavailable,
                      style: TextStyle(color: surfaces.muted),
                    ),
                  ),
                )
              else ...[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 32),
                  child: TextField(
                    key: const ValueKey('contacts-search'),
                    decoration: InputDecoration(
                      hintText: l10n.contactsSearchHint,
                      prefixIcon: const Icon(Icons.search_rounded, size: 20),
                    ),
                    onChanged: (v) => setState(() => _query = v),
                  ),
                ),
                const SizedBox(height: 12),
                Expanded(
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(24, 0, 24, 32),
                    children: [
                      if (state.requests.isNotEmpty) ...[
                        _Heading(l10n.contactsRequests),
                        for (final r in state.requests) RequestTile(request: r),
                        const SizedBox(height: 12),
                      ],
                      if (contacts.isEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 48),
                          child: Center(
                            child: Text(
                              q.isEmpty
                                  ? l10n.contactsEmpty
                                  : l10n.contactsNoMatches,
                              textAlign: TextAlign.center,
                              style: TextStyle(color: surfaces.muted),
                            ),
                          ),
                        )
                      else
                        for (final c in contacts) ContactTile(contact: c),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsetsDirectional.only(start: 8, top: 8, bottom: 8),
    child: Text(
      text.toUpperCase(),
      style: Theme.of(context).textTheme.labelSmall?.copyWith(
        color: context.surfaces.muted,
        fontWeight: FontWeight.w700,
        letterSpacing: 0.8,
      ),
    ),
  );
}

/// One incoming contact request with Accept and Decline.
class RequestTile extends ConsumerWidget {
  const RequestTile({super.key, required this.request});

  final ContactRequest request;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final view = ref.watch(contactViewProvider(request.jid));
    final controller = ref.read(contactsControllerProvider.notifier);
    return ListTile(
      key: ValueKey('request-${request.jid}'),
      leading: ChatAvatar(title: view.name, image: view.avatar, radius: 20),
      title: Text(view.name),
      subtitle: Text(request.message ?? l10n.contactsRequestBody),
      trailing: Wrap(
        spacing: 8,
        children: [
          TextButton(
            onPressed: () => controller.decline(request.jid),
            child: Text(l10n.contactsDecline),
          ),
          FilledButton(
            onPressed: () => controller.accept(request.jid),
            child: Text(l10n.contactsAccept),
          ),
        ],
      ),
    );
  }
}

/// One contact: photo with presence dot, name, status line and a menu.
class ContactTile extends ConsumerStatefulWidget {
  const ContactTile({super.key, required this.contact});

  final ContactView contact;

  @override
  ConsumerState<ContactTile> createState() => _ContactTileState();
}

class _ContactTileState extends ConsumerState<ContactTile> {
  @override
  void initState() {
    super.initState();
    if (!widget.contact.online) {
      Future.microtask(() {
        if (mounted) {
          ref
              .read(contactsControllerProvider.notifier)
              .requestLastSeen(widget.contact.jid);
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final c = widget.contact;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final muted = context.surfaces.muted;
    final (String status, Color color) = switch (c) {
      ContactView(blocked: true) => (l10n.contactsBlocked, SkylarColors.danger),
      ContactView(waiting: true) => (l10n.contactsWaiting, muted),
      ContactView(online: true, away: true) => (
        l10n.contactsAway,
        Colors.orange,
      ),
      ContactView(online: true) => (l10n.chatsOnline, SkylarColors.online),
      ContactView(:final lastSeen?) => (
        l10n.chatsLastSeen(formatChatTime(lastSeen, locale)),
        muted,
      ),
      _ => (l10n.contactsOffline, muted),
    };
    return ListTile(
      key: ValueKey('contact-${c.jid}'),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(SkylarRadius.md),
      ),
      leading: ChatAvatar(
        title: c.name,
        image: c.avatar,
        online: c.online && !c.blocked,
        radius: 20,
      ),
      title: Text(c.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(status, style: TextStyle(color: color)),
      trailing: ContactMenuButton(jid: c.jid, name: c.name, withMessage: true),
      onTap: () => openChatWith(context, ref, c.jid),
    );
  }
}
