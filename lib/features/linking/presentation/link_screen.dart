import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../../core/config/dev_config.dart';
import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../account/application/account_controller.dart';
import '../../account/presentation/devices_review.dart';
import '../../account/presentation/phone_sign_in_card.dart';
import '../../chats/presentation/widgets.dart';
import '../application/linking_controller.dart';
import '../data/linking_service.dart';
import 'dev_sign_in_card.dart';

/// First run: a brand panel on the left, linking steps and the QR code on
/// the right. Narrow windows drop the brand panel.
class LinkScreen extends ConsumerWidget {
  const LinkScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(linkingControllerProvider);
    return Scaffold(
      body: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 980;
          final content = _LinkContent(state: state);
          if (!wide) {
            return ColoredBox(color: context.surfaces.canvas, child: content);
          }
          return Row(
            children: [
              const SizedBox(width: 380, child: _BrandPanel()),
              Expanded(
                child: ColoredBox(
                  color: context.surfaces.canvas,
                  child: content,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _BrandPanel extends StatelessWidget {
  const _BrandPanel();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF3C4FD8), Color(0xFF6A47E6), Color(0xFF8B5CF6)],
        ),
      ),
      padding: EdgeInsets.fromLTRB(40, macTitlebarInset + 40, 40, 40),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Icon(
                  Icons.chat_bubble_rounded,
                  color: Colors.white,
                  size: 20,
                ),
              ),
              const SizedBox(width: 12),
              Text(
                l10n.appTitle,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 20,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const Spacer(),
          Text(
            l10n.linkHeroTitle,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 32,
              height: 1.15,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.6,
            ),
          ),
          const SizedBox(height: 16),
          Text(
            l10n.linkHeroBody,
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.82),
              fontSize: 15,
              height: 1.5,
            ),
          ),
          const SizedBox(height: 40),
          const _MockBubbles(),
          const Spacer(),
        ],
      ),
    );
  }
}

/// Decorative chat bubbles on the brand panel.
class _MockBubbles extends StatelessWidget {
  const _MockBubbles();

  @override
  Widget build(BuildContext context) {
    Widget bubble(String text, {required bool out}) => Align(
      alignment: out
          ? AlignmentDirectional.centerEnd
          : AlignmentDirectional.centerStart,
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: out ? Colors.white : Colors.white.withValues(alpha: 0.16),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Text(
          text,
          style: TextStyle(
            color: out ? const Color(0xFF3C4FD8) : Colors.white,
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
    );
    return Column(
      children: [
        bubble('Are you on your laptop?', out: false),
        bubble('Yes, just linked it 👋', out: true),
        bubble('Nice, calling you there', out: false),
      ],
    );
  }
}

/// Phone sign-in first (then the devices review), the QR link card below
/// it in debug builds (or alone when no sign-in server is configured), and
/// the DEV password card last.
class _LinkContent extends ConsumerWidget {
  const _LinkContent({required this.state});

  final LinkState state;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context);
    final account = ref.watch(accountControllerProvider);
    final theme = Theme.of(context);
    final surfaces = context.surfaces;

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
            padding: const EdgeInsets.only(bottom: 18),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 28,
                  height: 28,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primary.withValues(alpha: 0.12),
                    shape: BoxShape.circle,
                  ),
                  child: Text(
                    '${i + 1}',
                    style: TextStyle(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(step, style: theme.textTheme.bodyLarge),
                  ),
                ),
              ],
            ),
          ),
        const SizedBox(height: 4),
        Row(
          children: [
            Icon(Icons.lock_outline_rounded, size: 15, color: surfaces.muted),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                l10n.chatsEncryptedNote,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: surfaces.muted,
                ),
              ),
            ),
          ],
        ),
      ],
    );

    return Center(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(32, macTitlebarInset + 24, 32, 32),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (account is AccountRestoring)
                const Padding(
                  padding: EdgeInsets.all(48),
                  child: Center(child: CircularProgressIndicator()),
                )
              else if (account case AccountSignedIn(reviewingDevices: true))
                const DevicesReviewCard()
              else ...[
                if (account is! AccountUnavailable) ...[
                  const PhoneSignInCard(),
                  const SizedBox(height: 16),
                ],
                if (account is AccountUnavailable || kDebugMode)
                  ..._qrCard(
                    context,
                    steps,
                    showLabel: account is! AccountUnavailable,
                  ),
                if (DevConfig.xmppHost != null) ...[
                  const SizedBox(height: 16),
                  const DevSignInCard(),
                ],
              ],
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _qrCard(
    BuildContext context,
    Widget steps, {
    required bool showLabel,
  }) {
    final theme = Theme.of(context);
    return [
      if (showLabel)
        Padding(
          padding: const EdgeInsetsDirectional.only(start: 4, bottom: 8),
          child: Text(
            AppLocalizations.of(context).linkOtherWays.toUpperCase(),
            style: theme.textTheme.labelSmall?.copyWith(
              color: context.surfaces.muted,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.8,
            ),
          ),
        ),
      Card(
        child: Padding(
          padding: const EdgeInsets.all(36),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final code = _CodePanel(state: state);
              if (constraints.maxWidth < 560) {
                return Column(
                  children: [steps, const SizedBox(height: 32), code],
                );
              }
              return Row(
                children: [
                  Expanded(child: steps),
                  const SizedBox(width: 36),
                  code,
                ],
              );
            },
          ),
        ),
      ),
    ];
  }
}

class _CodePanel extends ConsumerWidget {
  const _CodePanel({required this.state});

  final LinkState state;

  static const double _size = 248;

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
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(SkylarRadius.lg),
              border: Border.all(color: context.surfaces.border),
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                QrImageView(
                  data: offer.qrPayload,
                  size: _size - 28,
                  backgroundColor: Colors.white,
                  eyeStyle: const QrEyeStyle(
                    eyeShape: QrEyeShape.square,
                    color: Color(0xFF111827),
                  ),
                  dataModuleStyle: const QrDataModuleStyle(
                    dataModuleShape: QrDataModuleShape.circle,
                    color: Color(0xFF111827),
                  ),
                  semanticsLabel: l10n.linkTitle,
                ),
                Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const SkylarLogo(size: 36),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Text(
            l10n.linkQrRefreshes(secondsLeft),
            style: theme.textTheme.bodySmall?.copyWith(
              color: context.surfaces.muted,
            ),
          ),
          if (kDebugMode) ...[const SizedBox(height: 4), _DevScanButton()],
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
