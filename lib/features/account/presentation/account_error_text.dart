import '../../../l10n/generated/app_localizations.dart';
import '../application/account_controller.dart';

/// What to tell the user about [error] from sign-in or device management.
String accountErrorText(AppLocalizations l10n, Object error) => switch (error) {
  WrongCodeException(:final attemptsLeft?) => l10n.codeWrong(attemptsLeft),
  WrongCodeException() => l10n.codeWrongNoCount,
  CodeExpiredException() => l10n.codeExpired,
  BadPhoneException() => l10n.errorBadPhone,
  RateLimitedException(:final retryAfter?) => l10n.errorRateLimited(
    retryAfter.inSeconds,
  ),
  RateLimitedException() => l10n.errorRateLimitedLater,
  AccountExistsException() => l10n.errorAccountExists,
  XmppUnavailableException() => l10n.errorXmppUnavailable,
  SmsUnavailableException() => l10n.errorSmsUnavailable,
  ServerUnreachableException() => l10n.errorUnreachable,
  UnauthorizedException() || SessionEndedException() => l10n.errorSessionEnded,
  _ => l10n.errorGeneric,
};
