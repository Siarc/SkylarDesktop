import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../features/account/application/account_controller.dart';
import '../../features/account/presentation/devices_page.dart';
import '../../features/calls/presentation/calls_page.dart';
import '../../features/chats/presentation/chats_page.dart';
import '../../features/contacts/presentation/blocked_contacts_page.dart';
import '../../features/contacts/presentation/contacts_page.dart';
import '../../features/contacts/presentation/profile_page.dart';
import '../../features/linking/application/linking_controller.dart';
import '../../features/linking/presentation/link_screen.dart';
import '../../features/settings/presentation/settings_page.dart';
import 'home_shell.dart';

abstract final class Routes {
  static const link = '/link';
  static const chats = '/chats';
  static const settings = '/settings';
  static const devices = '/settings/devices';
  static const contacts = '/contacts';
  static const profile = '/settings/profile';
  static const blocked = '/settings/blocked';
}

/// Whether the app proper (chats, calls, settings) may open: this computer
/// is signed in by phone and past the devices review, or linked (the QR
/// stand-in or the dev password sign-in).
bool isSignedIn(LinkState link, AccountState account) =>
    link is Linked || (account is AccountSignedIn && !account.reviewingDevices);

final routerProvider = Provider<GoRouter>((ref) {
  // Bridge Riverpod state into the Listenable go_router expects, so the
  // redirect re-runs whenever linking or account state changes. A restored
  // phone session goes straight to the chats.
  bool signedIn() => isSignedIn(
    ref.read(linkingControllerProvider),
    ref.read(accountControllerProvider),
  );
  final linkState = ValueNotifier<bool>(signedIn());
  ref.listen(linkingControllerProvider, (_, _) => linkState.value = signedIn());
  ref.listen(accountControllerProvider, (_, _) => linkState.value = signedIn());

  final router = GoRouter(
    initialLocation: Routes.chats,
    refreshListenable: linkState,
    redirect: (context, state) {
      final linked = linkState.value;
      final onLink = state.matchedLocation == Routes.link;
      if (!linked) return onLink ? null : Routes.link;
      if (onLink) return Routes.chats;
      return null;
    },
    routes: [
      GoRoute(path: Routes.link, builder: (_, _) => const LinkScreen()),
      ShellRoute(
        builder: (context, state, child) =>
            HomeShell(location: state.matchedLocation, child: child),
        routes: [
          GoRoute(
            path: Routes.chats,
            pageBuilder: (_, _) => const NoTransitionPage(child: ChatsPage()),
            routes: [
              GoRoute(
                path: ':chatId',
                pageBuilder: (_, state) => NoTransitionPage(
                  child: ChatsPage(chatId: state.pathParameters['chatId']),
                ),
              ),
            ],
          ),
          GoRoute(
            path: Routes.contacts,
            pageBuilder: (_, _) =>
                const NoTransitionPage(child: ContactsPage()),
          ),
          GoRoute(
            path: '/calls',
            pageBuilder: (_, _) => const NoTransitionPage(child: CallsPage()),
          ),
          GoRoute(
            path: Routes.settings,
            pageBuilder: (_, _) =>
                const NoTransitionPage(child: SettingsPage()),
            routes: [
              GoRoute(
                path: 'devices',
                pageBuilder: (_, _) =>
                    const NoTransitionPage(child: DevicesPage()),
              ),
              GoRoute(
                path: 'profile',
                pageBuilder: (_, _) =>
                    const NoTransitionPage(child: ProfilePage()),
              ),
              GoRoute(
                path: 'blocked',
                pageBuilder: (_, _) =>
                    const NoTransitionPage(child: BlockedContactsPage()),
              ),
            ],
          ),
        ],
      ),
    ],
  );

  ref.onDispose(() {
    router.dispose();
    linkState.dispose();
  });
  return router;
});
