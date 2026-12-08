import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../application/account_controller.dart';
import 'device_tile.dart';

/// Shown once after phone sign-in: the account's other devices, each with
/// Keep or Remove, then Continue opens the app.
class DevicesReviewCard extends ConsumerStatefulWidget {
  const DevicesReviewCard({super.key});

  @override
  ConsumerState<DevicesReviewCard> createState() => _DevicesReviewCardState();
}

class _DevicesReviewCardState extends ConsumerState<DevicesReviewCard> {
  final _kept = <String>{};

  Future<void> _remove(AccountDevice device) =>
      confirmAndRemoveDevice(context, ref, device, isThisDevice: false);

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final state = ref.watch(accountControllerProvider);
    final others = state is AccountSignedIn
        ? state.otherDevices
        : const <AccountDevice>[];

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(36),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                gradient: SkylarColors.brandGradient,
                borderRadius: BorderRadius.circular(SkylarRadius.md + 2),
              ),
              child: const Icon(Icons.devices_rounded, color: Colors.white),
            ),
            const SizedBox(height: 20),
            Text(l10n.devicesReviewTitle, style: theme.textTheme.headlineSmall),
            const SizedBox(height: 8),
            Text(
              l10n.devicesReviewBody,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: context.surfaces.muted,
              ),
            ),
            const SizedBox(height: 16),
            if (others.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(l10n.devicesNoOthers),
              ),
            for (final (i, device) in others.indexed) ...[
              if (i > 0) const Divider(height: 1),
              DeviceTile(
                key: ValueKey('review-${device.deviceId}'),
                device: device,
                isThisDevice: false,
                trailing: Wrap(
                  spacing: 8,
                  children: [
                    _kept.contains(device.deviceId)
                        ? OutlinedButton.icon(
                            icon: const Icon(Icons.check_rounded, size: 18),
                            label: Text(l10n.devicesKept),
                            onPressed: () =>
                                setState(() => _kept.remove(device.deviceId)),
                          )
                        : OutlinedButton(
                            onPressed: () =>
                                setState(() => _kept.add(device.deviceId)),
                            child: Text(l10n.devicesKeep),
                          ),
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: SkylarColors.danger,
                      ),
                      onPressed: () => _remove(device),
                      child: Text(l10n.devicesRemove),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 24),
            SizedBox(
              width: double.infinity,
              height: 46,
              child: FilledButton(
                onPressed: () => ref
                    .read(accountControllerProvider.notifier)
                    .finishDeviceReview(),
                child: Text(l10n.devicesContinue),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
