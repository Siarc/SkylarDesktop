import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../features/account/application/account_controller.dart';
import '../../features/calls/presentation/call_overlay.dart';
import '../../features/chats/application/chat_providers.dart';
import '../../features/chats/presentation/widgets.dart';
import '../../features/contacts/application/contacts_controller.dart';
import '../../features/contacts/presentation/presence_lifecycle.dart';
import '../../features/linking/application/linking_controller.dart';
import '../../features/xmpp/xmpp_controller.dart';
import '../../l10n/generated/app_localizations.dart';
import '../theme/app_theme.dart';

/// App frame: a slim sidebar with the main sections, and the page. Calls
/// (ringing, in a call) show over all of it.
class HomeShell extends StatelessWidget {
  const HomeShell({super.key, required this.location, required this.child});

  final String location;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: PresenceLifecycle(
        child: CallOverlay(
          child: Row(
            children: [
              _Sidebar(location: location),
              VerticalDivider(width: 1, color: context.surfaces.border),
              Expanded(child: child),
            ],
          ),
        ),
      ),
    );
  }
}

class _Sidebar extends ConsumerWidget {
  const _Sidebar({required this.location});

  final String location;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final unread =
        ref
            .watch(chatsProvider)
            .value
            ?.fold<int>(0, (sum, c) => sum + c.unreadCount) ??
        0;
    final requests = ref.watch(
      contactsControllerProvider.select((s) => s.requests.length),
    );

    return Container(
      width: 76,
      color: context.surfaces.sidebar,
      padding: EdgeInsets.only(top: macTitlebarInset + 8, bottom: 16),
      child: Column(
        children: [
          const SkylarLogo(size: 40),
          const SizedBox(height: 24),
          _NavButton(
            icon: Icons.chat_bubble_outline_rounded,
            selectedIcon: Icons.chat_bubble_rounded,
            label: l10n.navChats,
            selected: location.startsWith('/chats'),
            badge: unread,
            onTap: () => context.go('/chats'),
          ),
          _NavButton(
            icon: Icons.people_outline_rounded,
            selectedIcon: Icons.people_rounded,
            label: l10n.navContacts,
            selected: location.startsWith('/contacts'),
            badge: requests,
            onTap: () => context.go('/contacts'),
          ),
          _NavButton(
            icon: Icons.call_outlined,
            selectedIcon: Icons.call_rounded,
            label: l10n.navCalls,
            selected: location.startsWith('/calls'),
            onTap: () => context.go('/calls'),
          ),
          const Spacer(),
          _NavButton(
            icon: Icons.settings_outlined,
            selectedIcon: Icons.settings_rounded,
            label: l10n.navSettings,
            selected: location.startsWith('/settings'),
            onTap: () => context.go('/settings'),
          ),
          const SizedBox(height: 12),
          const _SelfAvatar(),
        ],
      ),
    );
  }
}

class _NavButton extends StatelessWidget {
  const _NavButton({
    required this.icon,
    required this.selectedIcon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.badge = 0,
  });

  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final int badge;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final surfaces = context.surfaces;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Tooltip(
        message: label,
        preferBelow: false,
        child: Semantics(
          button: true,
          selected: selected,
          label: label,
          child: Material(
            color: selected
                ? scheme.primary.withValues(alpha: 0.14)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(SkylarRadius.md + 2),
            child: InkWell(
              borderRadius: BorderRadius.circular(SkylarRadius.md + 2),
              onTap: onTap,
              child: SizedBox(
                width: 48,
                height: 48,
                child: Badge(
                  isLabelVisible: badge > 0,
                  label: Text(badge > 99 ? '99+' : '$badge'),
                  backgroundColor: scheme.primary,
                  textColor: scheme.onPrimary,
                  offset: const Offset(-6, 6),
                  child: Center(
                    child: Icon(
                      selected ? selectedIcon : icon,
                      size: 24,
                      color: selected ? scheme.primary : surfaces.muted,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The signed-in account, with connection state as the presence dot.
class _SelfAvatar extends ConsumerWidget {
  const _SelfAvatar();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final link = ref.watch(linkingControllerProvider);
    final xmpp = ref.watch(xmppControllerProvider);
    final account = ref.watch(accountControllerProvider);
    final own = ref.watch(
      contactsControllerProvider.select((s) => s.ownProfile),
    );
    final name = switch (xmpp) {
      _ when account is AccountSignedIn => account.phone,
      XmppOnline(:final account) ||
      XmppConnecting(:final account) => account.split('@').first,
      _ => link is Linked ? link.device.deviceName : '?',
    };
    final (Color dot, String status) = switch (xmpp) {
      XmppOnline(:final unstable?) => (
        Colors.orange,
        'Connection unstable: $unstable',
      ),
      XmppOnline(:final boundJid) => (SkylarColors.online, boundJid),
      XmppConnecting(:final lastError?) => (
        Colors.orange,
        'Reconnecting… ($lastError)',
      ),
      XmppConnecting() => (Colors.orange, 'Connecting…'),
      XmppAuthFailed() => (SkylarColors.danger, 'Signed out: sign in again'),
      XmppFailed(:final message) => (SkylarColors.danger, message),
      XmppOffline() => (context.surfaces.muted, name),
    };
    return Tooltip(
      message: status,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          ChatAvatar(title: own?.name ?? name, image: own?.avatar, radius: 18),
          PositionedDirectional(
            end: -2,
            bottom: -2,
            child: PresenceDot(size: 12, color: dot),
          ),
        ],
      ),
    );
  }
}
