import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/theme/app_theme.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../application/account_controller.dart';
import '../data/phone_number.dart';
import 'account_error_text.dart';

/// Phone-number sign-in: the number (with country code, +880 by default),
/// then the 6-digit SMS code, then a short "setting up" step while this
/// device's keys are made and published.
///
/// Temporary until the phone app can link a computer by QR code.
class PhoneSignInCard extends ConsumerStatefulWidget {
  const PhoneSignInCard({super.key});

  static const numberFieldKey = Key('phone-number-field');
  static const countryCodeFieldKey = Key('phone-country-code-field');
  static const codeFieldKey = Key('phone-code-field');

  @override
  ConsumerState<PhoneSignInCard> createState() => _PhoneSignInCardState();
}

class _PhoneSignInCardState extends ConsumerState<PhoneSignInCard> {
  final _countryCode = TextEditingController(text: '+880');
  final _number = TextEditingController();
  final _code = TextEditingController();
  Timer? _ticker;
  bool _busy = false;
  String? _error;
  String? _info;

  @override
  void initState() {
    super.initState();
    // Drives the resend countdown.
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      final s = ref.read(accountControllerProvider);
      if (mounted && s is AccountCodeSent) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _countryCode.dispose();
    _number.dispose();
    _code.dispose();
    super.dispose();
  }

  AccountController get _controller =>
      ref.read(accountControllerProvider.notifier);

  Future<void> _run(Future<void> Function() action, {String? info}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _info = null;
    });
    try {
      await action();
      if (mounted) setState(() => _info = info);
    } catch (e) {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      setState(() => _error = accountErrorText(l10n, e));
      if (e is WrongCodeException || e is CodeExpiredException) _code.clear();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _sendCode() {
    final phone = toE164(countryCode: _countryCode.text, number: _number.text);
    if (phone == null) {
      setState(() => _error = AppLocalizations.of(context).phoneInvalid);
      return;
    }
    _run(() async {
      await _controller.requestCode(phone);
      _code.clear();
    });
  }

  void _verify() {
    final code = _code.text.trim();
    if (code.length != 6) return;
    _run(() => _controller.verifyCode(code));
  }

  void _resend(String phone) => _run(
    () => _controller.requestCode(phone),
    info: AppLocalizations.of(context).codeResent,
  );

  void _changeNumber() {
    setState(() {
      _error = null;
      _info = null;
    });
    _controller.changeNumber();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final state = ref.watch(accountControllerProvider);
    final Widget body = switch (state) {
      AccountCodeSent() => _codeStep(context, state),
      AccountSettingUp() || AccountSignedIn() => _settingUp(context),
      AccountSignedOut(:final error) => _phoneStep(
        context,
        _error ?? (error == null ? null : accountErrorText(l10n, error)),
      ),
      _ => _phoneStep(context, _error),
    };
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(36),
        child: AnimatedSize(
          duration: const Duration(milliseconds: 200),
          alignment: AlignmentDirectional.topStart,
          child: body,
        ),
      ),
    );
  }

  Widget _header(
    BuildContext context,
    IconData icon,
    String title,
    String body,
  ) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            gradient: SkylarColors.brandGradient,
            borderRadius: BorderRadius.circular(SkylarRadius.md + 2),
          ),
          child: Icon(icon, color: Colors.white),
        ),
        const SizedBox(height: 20),
        Text(title, style: theme.textTheme.headlineSmall),
        const SizedBox(height: 8),
        Text(
          body,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: context.surfaces.muted,
          ),
        ),
        const SizedBox(height: 24),
      ],
    );
  }

  Widget _messages(BuildContext context, String? error) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (error != null)
          Padding(
            padding: const EdgeInsets.only(top: 14),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  Icons.error_outline_rounded,
                  size: 18,
                  color: theme.colorScheme.error,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    error,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ),
              ],
            ),
          ),
        if (_info case final info?)
          Padding(
            padding: const EdgeInsets.only(top: 14),
            child: Text(
              info,
              style: theme.textTheme.bodySmall?.copyWith(
                color: context.surfaces.muted,
              ),
            ),
          ),
      ],
    );
  }

  Widget _spinnerOr(String label) => _busy
      ? const SizedBox.square(
          dimension: 18,
          child: CircularProgressIndicator(strokeWidth: 2),
        )
      : Text(label);

  Widget _phoneStep(BuildContext context, String? error) {
    final l10n = AppLocalizations.of(context);
    return Column(
      key: const ValueKey('phone-step'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _header(
          context,
          Icons.smartphone_rounded,
          l10n.phoneTitle,
          l10n.phoneSubtitle,
        ),
        // Phone numbers read left to right in every language.
        Directionality(
          textDirection: TextDirection.ltr,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 96,
                child: TextField(
                  key: PhoneSignInCard.countryCodeFieldKey,
                  controller: _countryCode,
                  enabled: !_busy,
                  keyboardType: TextInputType.phone,
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(r'[+\d]')),
                    LengthLimitingTextInputFormatter(5),
                  ],
                  decoration: InputDecoration(labelText: l10n.phoneCountryCode),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  key: PhoneSignInCard.numberFieldKey,
                  controller: _number,
                  enabled: !_busy,
                  autofocus: true,
                  keyboardType: TextInputType.phone,
                  autofillHints: const [AutofillHints.telephoneNumberNational],
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(RegExp(r'[\d\s\-().+]')),
                    LengthLimitingTextInputFormatter(20),
                  ],
                  decoration: InputDecoration(
                    labelText: l10n.phoneNumberLabel,
                    hintText: '1712 345678',
                  ),
                  onSubmitted: (_) => _sendCode(),
                ),
              ),
            ],
          ),
        ),
        _messages(context, error),
        const SizedBox(height: 20),
        SizedBox(
          width: double.infinity,
          height: 46,
          child: FilledButton(
            onPressed: _busy ? null : _sendCode,
            child: _spinnerOr(l10n.phoneSendCode),
          ),
        ),
      ],
    );
  }

  Widget _codeStep(BuildContext context, AccountCodeSent sent) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    final wait = sent.resendAt.difference(DateTime.now().toUtc());
    final secondsLeft = wait.isNegative
        ? 0
        : (wait.inMilliseconds / 1000).ceil();
    return Column(
      key: const ValueKey('code-step'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _header(
          context,
          Icons.sms_outlined,
          l10n.codeTitle,
          // Keep the number left to right inside RTL text.
          l10n.codeSentTo('\u2066${sent.phone}\u2069'),
        ),
        TextField(
          key: PhoneSignInCard.codeFieldKey,
          controller: _code,
          enabled: !_busy,
          autofocus: true,
          textAlign: TextAlign.center,
          textDirection: TextDirection.ltr,
          keyboardType: TextInputType.number,
          autofillHints: const [AutofillHints.oneTimeCode],
          style: theme.textTheme.headlineSmall?.copyWith(
            letterSpacing: 12,
            fontWeight: FontWeight.w600,
          ),
          inputFormatters: [
            FilteringTextInputFormatter.digitsOnly,
            LengthLimitingTextInputFormatter(6),
          ],
          decoration: InputDecoration(
            labelText: l10n.codeLabel,
            counterText: '',
          ),
          onChanged: (value) {
            if (value.length == 6) _verify();
          },
          onSubmitted: (_) => _verify(),
        ),
        _messages(context, _error),
        const SizedBox(height: 20),
        SizedBox(
          width: double.infinity,
          height: 46,
          child: FilledButton(
            onPressed: _busy ? null : _verify,
            child: _spinnerOr(l10n.codeSignIn),
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          children: [
            TextButton.icon(
              icon: const Icon(Icons.arrow_back_rounded, size: 18),
              label: Text(l10n.codeChangeNumber),
              onPressed: _busy ? null : _changeNumber,
            ),
            TextButton(
              onPressed: _busy || secondsLeft > 0
                  ? null
                  : () => _resend(sent.phone),
              child: Text(
                secondsLeft > 0
                    ? l10n.codeResendIn(secondsLeft)
                    : l10n.codeResend,
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _settingUp(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final theme = Theme.of(context);
    return SizedBox(
      key: const ValueKey('setting-up'),
      width: double.infinity,
      child: Column(
        children: [
          const SizedBox(height: 24),
          const CircularProgressIndicator(),
          const SizedBox(height: 24),
          Text(l10n.signInSettingUp, style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(
            l10n.signInSettingUpHint,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(
              color: context.surfaces.muted,
            ),
          ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}
