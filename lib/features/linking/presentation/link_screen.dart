import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../../l10n/generated/app_localizations.dart';
import '../application/linking_controller.dart';
import '../data/linking_service.dart';

class LinkScreen extends ConsumerWidget {
  const LinkScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final state = ref.watch(linkingControllerProvider);

    final steps = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(l10n.linkTitle, style: theme.textTheme.headlineSmall),
        const SizedBox(height: 24),
        for (final (i, step) in [
          l10n.linkStep1,
          l10n.linkStep2,
          l10n.linkStep3,
        ].indexed)
          Padding(
            padding: const EdgeInsets.only(bottom: 16),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CircleAvatar(radius: 12, child: Text('${i + 1}')),
                const SizedBox(width: 12),
                Expanded(child: Text(step, style: theme.textTheme.bodyLarge)),
              ],
            ),
          ),
        const SizedBox(height: 8),
        Row(
          children: [
            Icon(Icons.lock_outline, size: 16, color: theme.hintColor),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                l10n.chatsEncryptedNote,
                style: theme.textTheme.bodySmall,
              ),
            ),
          ],
        ),
      ],
    );

    return Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 880),
          child: Card(
            margin: const EdgeInsets.all(24),
            child: Padding(
              padding: const EdgeInsets.all(40),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final code = _CodePanel(state: state);
                  if (constraints.maxWidth < 600) {
                    return SingleChildScrollView(
                      child: Column(
                        children: [steps, const SizedBox(height: 32), code],
                      ),
                    );
                  }
                  return Row(
                    children: [
                      Expanded(child: steps),
                      const SizedBox(width: 40),
                      code,
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CodePanel extends ConsumerWidget {
  const _CodePanel({required this.state});

  final LinkState state;

  static const double _size = 264;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);

    final Widget body = switch (state) {
      LinkStarting() || Linked() => const SizedBox.square(
        dimension: _size,
        child: Center(child: CircularProgressIndicator()),
      ),
      LinkFailed() => SizedBox.square(
        dimension: _size,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text(l10n.linkFailed, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: () =>
                  ref.read(linkingControllerProvider.notifier).retry(),
              child: Text(l10n.linkRetry),
            ),
          ],
        ),
      ),
      LinkShowingCode(:final offer, :final secondsLeft) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // QR codes stay dark-on-white in both themes so phones can read them.
          Container(
            color: Colors.white,
            padding: const EdgeInsets.all(12),
            child: QrImageView(
              data: offer.qrPayload,
              size: _size - 24,
              backgroundColor: Colors.white,
              semanticsLabel: l10n.linkTitle,
            ),
          ),
          const SizedBox(height: 12),
          Text(
            l10n.linkQrRefreshes(secondsLeft),
            style: theme.textTheme.bodySmall,
          ),
          if (kDebugMode) ...[const SizedBox(height: 8), _DevScanButton()],
        ],
      ),
    };

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 200),
      child: KeyedSubtree(key: ValueKey(state.runtimeType), child: body),
    );
  }
}

class _DevScanButton extends ConsumerWidget {
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final service = ref.watch(linkingServiceProvider);
    if (service is! FakeLinkingService) return const SizedBox.shrink();
    return TextButton.icon(
      icon: const Icon(Icons.qr_code_scanner, size: 18),
      label: Text(AppLocalizations.of(context).linkDevSimulate),
      onPressed: service.simulateScan,
    );
  }
}
