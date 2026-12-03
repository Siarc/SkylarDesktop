import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/native/native_core.dart';
import '../../../core/settings/settings_controller.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../linking/application/linking_controller.dart';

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
    final settings = ref.watch(settingsProvider);
    final controller = ref.read(settingsProvider.notifier);
    final link = ref.watch(linkingControllerProvider);

    return Align(
      alignment: AlignmentDirectional.topStart,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            Text(l10n.navSettings, style: theme.textTheme.headlineSmall),
            if (link case Linked(:final device)) ...[
              const SizedBox(height: 8),
              Text(l10n.settingsLinkedAs(device.deviceName)),
            ],
            const SizedBox(height: 24),
            Text(l10n.settingsTheme, style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            SegmentedButton<ThemeMode>(
              segments: [
                ButtonSegment(
                  value: ThemeMode.system,
                  label: Text(l10n.settingsThemeSystem),
                ),
                ButtonSegment(
                  value: ThemeMode.light,
                  label: Text(l10n.settingsThemeLight),
                ),
                ButtonSegment(
                  value: ThemeMode.dark,
                  label: Text(l10n.settingsThemeDark),
                ),
              ],
              selected: {settings.themeMode},
              onSelectionChanged: (s) => controller.setThemeMode(s.first),
            ),
            const SizedBox(height: 24),
            Text(l10n.settingsLanguage, style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            DropdownButton<String?>(
              value: settings.locale?.languageCode,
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
              onChanged: (code) =>
                  controller.setLocale(code == null ? null : Locale(code)),
            ),
            const SizedBox(height: 32),
            OutlinedButton.icon(
              icon: const Icon(Icons.logout),
              label: Text(l10n.settingsUnlink),
              style: OutlinedButton.styleFrom(
                foregroundColor: theme.colorScheme.error,
              ),
              onPressed: () =>
                  ref.read(linkingControllerProvider.notifier).unlink(),
            ),
            const SizedBox(height: 32),
            if (ref.watch(nativeCoreInfoProvider) case final info?)
              Text(
                'bridge ${info.bridgeVersion} · core ${info.coreVersion} · '
                '${info.target}',
                style: theme.textTheme.bodySmall,
              ),
          ],
        ),
      ),
    );
  }
}
