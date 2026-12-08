import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../application/account_controller.dart';
import 'account_error_text.dart';
import 'device_tile.dart';

/// Settings → Devices: every device of the account, remove any of them,
/// and sign out of this one.
class DevicesPage extends ConsumerStatefulWidget {
  const DevicesPage({super.key});

  @override
  ConsumerState<DevicesPage> createState() => _DevicesPageState();
}

class _DevicesPageState extends ConsumerState<DevicesPage> {
  bool _loading = false;
  Object? _error;

  @override
  void initState() {
    super.initState();
    Future.microtask(_refresh);
  }

  Future<void> _refresh() async {
    if (ref.read(accountControllerProvider) is! AccountSignedIn) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await ref.read(accountControllerProvider.notifier).refreshDevices();
    } catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final surfaces = context.surfaces;
    final state = ref.watch(accountControllerProvider);
    final signedIn = state is AccountSignedIn ? state : null;
    final devices = signedIn?.devices ?? const <AccountDevice>[];
    final self = signedIn?.deviceId;
    // This device first, then the rest as the server sorts them.
    final ordered = [
      ...devices.where((d) => d.deviceId == self),
      ...devices.where((d) => d.deviceId != self),
    ];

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
                  Expanded(
                    child: Text(
                      l10n.devicesTitle,
                      style: theme.textTheme.headlineSmall,
                    ),
                  ),
                  if (_loading)
                    const SizedBox.square(
                      dimension: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  else
                    IconButton(
                      tooltip: l10n.linkRetry,
                      icon: const Icon(Icons.refresh_rounded),
                      onPressed: _refresh,
                    ),
                ],
              ),
              Padding(
                padding: const EdgeInsetsDirectional.only(
                  start: 52,
                  bottom: 20,
                ),
                child: Text(
                  l10n.devicesSubtitle,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: surfaces.muted,
                  ),
                ),
              ),
              if (_error case final error?)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Text(
                    '${l10n.devicesLoadFailed} ${accountErrorText(l10n, error)}',
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ),
              Card(
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 8,
                  ),
                  child: Column(
                    children: [
                      if (ordered.isEmpty && !_loading)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          child: Text(l10n.devicesNoOthers),
                        ),
                      for (final (i, device) in ordered.indexed) ...[
                        if (i > 0) const Divider(height: 1),
                        DeviceTile(
                          key: ValueKey('device-${device.deviceId}'),
                          device: device,
                          isThisDevice: device.deviceId == self,
                          trailing: device.deviceId == self
                              ? null
                              : OutlinedButton(
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: SkylarColors.danger,
                                  ),
                                  onPressed: () => confirmAndRemoveDevice(
                                    context,
                                    ref,
                                    device,
                                    isThisDevice: false,
                                  ),
                                  child: Text(l10n.devicesRemove),
                                ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 20),
              if (signedIn != null)
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.logout_rounded, size: 18),
                    label: Text(l10n.devicesSignOut),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: SkylarColors.danger,
                    ),
                    onPressed: () => confirmSignOut(context, ref),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Asks, then signs this computer out (removes this device).
Future<void> confirmSignOut(BuildContext context, WidgetRef ref) async {
  final l10n = AppLocalizations.of(context);
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(l10n.devicesSignOutTitle),
      content: Text(l10n.devicesRemoveSelfBody),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: SkylarColors.danger),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(l10n.devicesSignOut),
        ),
      ],
    ),
  );
  if (ok == true) await ref.read(accountControllerProvider.notifier).signOut();
}
