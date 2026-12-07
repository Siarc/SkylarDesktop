import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../features/calls/presentation/calls_page.dart';
import '../../features/chats/presentation/chats_page.dart';
import '../../features/linking/application/linking_controller.dart';
import '../../features/linking/presentation/link_screen.dart';
import '../../features/settings/presentation/settings_page.dart';
import 'home_shell.dart';

abstract final class Routes {
  static const link = '/link';
  static const chats = '/chats';
}

final routerProvider = Provider<GoRouter>((ref) {
  // Bridge Riverpod state into the Listenable go_router expects, so the
  // redirect re-runs whenever linking state changes.
  final linkState = ValueNotifier<LinkState>(
    ref.read(linkingControllerProvider),
  );
  ref.listen(linkingControllerProvider, (_, next) => linkState.value = next);

  final router = GoRouter(
    initialLocation: Routes.chats,
    refreshListenable: linkState,
    redirect: (context, state) {
      final linked = linkState.value is Linked;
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
            path: '/calls',
            pageBuilder: (_, state) => NoTransitionPage(
              child: CallsPage(room: state.uri.queryParameters['room']),
            ),
          ),
          GoRoute(
            path: '/settings',
            pageBuilder: (_, _) =>
                const NoTransitionPage(child: SettingsPage()),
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
