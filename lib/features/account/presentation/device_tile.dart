import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../application/account_controller.dart';
import 'account_error_text.dart';

/// One device of the account: name, platform, OS and app version, rough
/// location and when it was last active.
class DeviceTile extends StatelessWidget {
  const DeviceTile({
    super.key,
    required this.device,
    required this.isThisDevice,
    this.trailing,
  });

  final AccountDevice device;
  final bool isThisDevice;
  final Widget? trailing;

  static IconData iconFor(String platform) => switch (platform) {
    'macos' => Icons.laptop_mac_rounded,
    'windows' => Icons.desktop_windows_rounded,
    'linux' => Icons.computer_rounded,
    'android' => Icons.phone_android_rounded,
    'ios' => Icons.phone_iphone_rounded,
    'web' => Icons.language_rounded,
    _ => Icons.devices_other_rounded,
  };

  static String osName(String os) => switch (os.toLowerCase()) {
    'macos' => 'macOS',
    'windows' => 'Windows',
    'linux' => 'Linux',
    'android' => 'Android',
    'ios' => 'iOS',
    'web' => 'Web',
    _ => os,
  };

  /// "macOS 15.1 (Build 24B83)": the OS and its version as reported.
  static String systemOf(AccountDevice d) {
    final os = osName(d.os.isNotEmpty ? d.os : d.platform);
    final version = d.osVersion.replaceFirst(RegExp(r'^Version\s+'), '');
    return [os, version].where((s) => s.isNotEmpty).join(' ');
  }

  static String locationOf(AppLocalizations l10n, DeviceLocation location) =>
      switch (location.kind) {
        DeviceLocationKind.local => l10n.devicesLocalNetwork,
        DeviceLocationKind.unknown => l10n.devicesUnknownLocation,
        DeviceLocationKind.geo => () {
          final parts = [
            location.city,
            location.country,
          ].whereType<String>().where((s) => s.isNotEmpty).join(', ');
          return parts.isEmpty ? l10n.devicesUnknownLocation : parts;
        }(),
      };

  static String lastActiveOf(
    BuildContext context,
    DateTime lastActive, {
    DateTime? now,
  }) {
    final l10n = AppLocalizations.of(context);
    final ago = (now ?? DateTime.now()).toUtc().difference(lastActive);
    if (ago < const Duration(minutes: 5)) return l10n.devicesActiveNow;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final time = DateFormat.yMMMd(locale).add_jm().format(lastActive.toLocal());
    return l10n.devicesLastActive(time);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final surfaces = context.surfaces;
    final muted = theme.textTheme.bodySmall?.copyWith(color: surfaces.muted);

    final details = [
      systemOf(device),
      if (device.appVersion.isNotEmpty)
        l10n.devicesAppVersion(device.appVersion),
    ].where((s) => s.isNotEmpty).join(' · ');
    final where = [
      locationOf(l10n, device.location),
      isThisDevice
          ? l10n.devicesActiveNow
          : lastActiveOf(context, device.lastActiveAt),
    ].join(' · ');

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: theme.colorScheme.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(SkylarRadius.md),
            ),
            child: Icon(
              iconFor(device.platform),
              color: theme.colorScheme.primary,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(device.name, style: theme.textTheme.titleSmall),
                    if (isThisDevice)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: SkylarColors.online.withValues(alpha: 0.15),
                          borderRadius: BorderRadius.circular(
                            SkylarRadius.pill,
                          ),
                        ),
                        child: Text(
                          l10n.devicesThisDevice,
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: SkylarColors.online,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 2),
                if (details.isNotEmpty) Text(details, style: muted),
                Text(where, style: muted),
              ],
            ),
          ),
          if (trailing case final trailing?) ...[
            const SizedBox(width: 12),
            trailing,
          ],
        ],
      ),
    );
  }
}

/// Asks before removing [device]; then removes it (this device: signs
/// out). Shows a snack bar when that fails. Returns whether it was removed.
Future<bool> confirmAndRemoveDevice(
  BuildContext context,
  WidgetRef ref,
  AccountDevice device, {
  required bool isThisDevice,
}) async {
  final l10n = AppLocalizations.of(context);
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(
        isThisDevice ? l10n.devicesSignOutTitle : l10n.devicesRemoveTitle,
      ),
      content: Text(
        isThisDevice
            ? l10n.devicesRemoveSelfBody
            : l10n.devicesRemoveBody(device.name),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: SkylarColors.danger),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(isThisDevice ? l10n.devicesSignOut : l10n.devicesRemove),
        ),
      ],
    ),
  );
  if (ok != true) return false;
  try {
    await ref
        .read(accountControllerProvider.notifier)
        .removeDevice(device.deviceId);
    return true;
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.maybeOf(context)
          ?.showSnackBar(SnackBar(content: Text(accountErrorText(l10n, e))));
    }
    return false;
  }
}
