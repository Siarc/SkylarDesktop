import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:go_router/go_router.dart';

import '../../../core/config/dev_config.dart';
import '../../../core/native/native_core.dart';
import '../../../core/settings/settings_controller.dart';
import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../account/application/account_controller.dart';
import '../../account/presentation/devices_page.dart';
import '../../chats/presentation/widgets.dart';
import '../../linking/application/linking_controller.dart';
import 'dev_server_panel.dart';

class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  /// Native names, shown the same in every UI language.
  static const Map<String, String> _languageNames = {
    'en': 'English',
    'ar': 'العربية',
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final surfaces = context.surfaces;
    final settings = ref.watch(settingsProvider);
    final controller = ref.read(settingsProvider.notifier);
    final link = ref.watch(linkingControllerProvider);
    final account = ref.watch(accountControllerProvider);
    final info = ref.watch(nativeCoreInfoProvider);

    return ColoredBox(
      color: surfaces.canvas,
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: ListView(
            padding: EdgeInsets.fromLTRB(32, macTitlebarInset + 20, 32, 40),
            children: [
              Text(l10n.navSettings, style: theme.textTheme.headlineSmall),
              const SizedBox(height: 24),
              _Section(
                title: l10n.settingsAccount,
                children: [
                  if (account case AccountSignedIn(
                    :final phone,
                    :final jid,
                  )) ...[
                    Row(
                      children: [
                        ChatAvatar(title: phone, radius: 24),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                l10n.settingsSignedInAs(phone),
                                style: theme.textTheme.titleMedium,
                              ),
                              Text(
                                jid,
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: surfaces.muted,
                                ),
                              ),
                            ],
                          ),
                        ),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.logout_rounded, size: 18),
                          label: Text(l10n.devicesSignOut),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: SkylarColors.danger,
                          ),
                          onPressed: () => confirmSignOut(context, ref),
                        ),
                      ],
                    ),
                    const Divider(height: 28),
                    ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.devices_rounded),
                      title: Text(l10n.devicesTitle),
                      subtitle: Text(l10n.devicesSubtitle),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => context.go('/settings/devices'),
                    ),
                    ListTile(
                      key: const ValueKey('settings-profile'),
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.account_circle_outlined),
                      title: Text(l10n.settingsProfile),
                      subtitle: Text(l10n.settingsProfileSubtitle),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => context.go('/settings/profile'),
                    ),
                    ListTile(
                      key: const ValueKey('settings-blocked'),
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.block_rounded),
                      title: Text(l10n.settingsBlocked),
                      subtitle: Text(l10n.settingsBlockedSubtitle),
                      trailing: const Icon(Icons.chevron_right_rounded),
                      onTap: () => context.go('/settings/blocked'),
                    ),
                  ] else if (link case Linked(:final device))
                    Row(
                      children: [
                        ChatAvatar(title: device.deviceName, radius: 24),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                device.deviceName,
                                style: theme.textTheme.titleMedium,
                              ),
                              Text(
                                l10n.settingsLinkedAs(device.deviceId),
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: surfaces.muted,
                                ),
                              ),
                            ],
                          ),
                        ),
                        OutlinedButton.icon(
                          icon: const Icon(Icons.logout_rounded, size: 18),
                          label: Text(l10n.settingsUnlink),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: SkylarColors.danger,
                          ),
                          onPressed: () => ref
                              .read(linkingControllerProvider.notifier)
                              .unlink(),
                        ),
                      ],
                    ),
                ],
              ),
              _Section(
                title: l10n.settingsAppearance,
                children: [
                  _Row(
                    label: l10n.settingsTheme,
                    child: SegmentedButton<ThemeMode>(
                      segments: [
                        ButtonSegment(
                          value: ThemeMode.system,
                          icon: const Icon(
                            Icons.brightness_auto_rounded,
                            size: 18,
                          ),
                          label: Text(l10n.settingsThemeSystem),
                        ),
                        ButtonSegment(
                          value: ThemeMode.light,
                          icon: const Icon(Icons.light_mode_rounded, size: 18),
                          label: Text(l10n.settingsThemeLight),
                        ),
                        ButtonSegment(
                          value: ThemeMode.dark,
                          icon: const Icon(Icons.dark_mode_rounded, size: 18),
                          label: Text(l10n.settingsThemeDark),
                        ),
                      ],
                      selected: {settings.themeMode},
                      onSelectionChanged: (s) =>
                          controller.setThemeMode(s.first),
                    ),
                  ),
                  const Divider(height: 28),
                  _Row(
                    label: l10n.settingsLanguage,
                    child: DropdownButton<String?>(
                      value: settings.locale?.languageCode,
                      underline: const SizedBox.shrink(),
                      borderRadius: BorderRadius.circular(SkylarRadius.md),
                      items: [
                        DropdownMenuItem(
                          value: null,
                          child: Text(l10n.settingsLanguageSystem),
                        ),
                        for (final locale in AppLocalizations.supportedLocales)
                          DropdownMenuItem(
                            value: locale.languageCode,
                            child: Text(
                              _languageNames[locale.languageCode] ??
                                  locale.languageCode,
                            ),
                          ),
                      ],
                      onChanged: (code) => controller.setLocale(
                        code == null ? null : Locale(code),
                      ),
                    ),
                  ),
                ],
              ),
              if (DevConfig.xmppHost != null)
                _Section(
                  title: l10n.settingsDeveloper,
                  children: const [DevServerPanel()],
                ),
              _Section(
                title: l10n.settingsAbout,
                children: [
                  Row(
                    children: [
                      const SkylarLogo(size: 36),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              l10n.homeWelcomeTitle,
                              style: theme.textTheme.titleSmall,
                            ),
                            if (info != null)
                              Text(
                                'bridge ${info.bridgeVersion} · core '
                                '${info.coreVersion} · ${info.target}',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: surfaces.muted,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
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

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    if (children.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 4, bottom: 8),
            child: Text(
              title.toUpperCase(),
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: context.surfaces.muted,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.8,
              ),
            ),
          ),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: children,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Row extends StatelessWidget {
  const _Row({required this.label, required this.child});

  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Text(label, style: Theme.of(context).textTheme.titleSmall),
        ),
        child,
      ],
    );
  }
}
