/// Errors from the Skylar server, mapped from its error body
/// `{"error": "<machine code>", "message": "<text>"}` (KEYDIR_API_V2.md,
/// section 4 and additions A1 to A7).
///
/// [message] is the server's English text, for logs; the UI shows its own
/// localized text per exception type.
sealed class ServerException implements Exception {
  const ServerException({
    required this.status,
    required this.code,
    required this.message,
  });

  /// HTTP status, or 0 when the server could not be reached.
  final int status;

  /// The server's machine error code (`wrong_code`, `rate_limited`, …).
  final String code;
  final String message;

  @override
  String toString() => '$runtimeType($status $code: $message)';
}

/// `400 wrong_code`: the sign-in code is wrong. After the 5th wrong try the
/// code is dead ([attemptsLeft] 0) and a new one must be requested.
class WrongCodeException extends ServerException {
  const WrongCodeException({required super.message, required this.attemptsLeft})
    : super(status: 400, code: 'wrong_code');

  /// From the server's message; null if it could not be read.
  final int? attemptsLeft;
}

/// `400 code_expired`: no valid code for this number (expired, used, killed
/// by wrong tries, or never requested).
class CodeExpiredException extends ServerException {
  const CodeExpiredException({required super.message})
    : super(status: 400, code: 'code_expired');
}

/// `400 bad_phone`: not an E.164 number.
class BadPhoneException extends ServerException {
  const BadPhoneException({required super.message})
    : super(status: 400, code: 'bad_phone');
}

/// `429 rate_limited`, with the `Retry-After` header when sent.
class RateLimitedException extends ServerException {
  const RateLimitedException({required super.message, this.retryAfter})
    : super(status: 429, code: 'rate_limited');

  final Duration? retryAfter;
}

/// `503 xmpp_unavailable`: the server cannot reach ejabberd. Retry later
/// (with the same sign-in code: it is not used up).
class XmppUnavailableException extends ServerException {
  const XmppUnavailableException({required super.message})
    : super(status: 503, code: 'xmpp_unavailable');
}

/// `503 sms_unavailable`: the code could not be sent.
class SmsUnavailableException extends ServerException {
  const SmsUnavailableException({required super.message})
    : super(status: 503, code: 'sms_unavailable');
}

/// `409 account_exists`: an XMPP account with this phone number's digits
/// already exists but does not belong to this number's Skylar account. The
/// server refuses rather than taking it over; support has to sort it out.
class AccountExistsException extends ServerException {
  const AccountExistsException({required super.message})
    : super(status: 409, code: 'account_exists');
}

/// `401 unauthorized`: the session token is unknown, revoked or expired (or
/// the deployment token is wrong). The app signs out.
class UnauthorizedException extends ServerException {
  const UnauthorizedException({required super.message})
    : super(status: 401, code: 'unauthorized');
}

/// The server could not be reached (no network, refused, timed out).
class ServerUnreachableException extends ServerException {
  const ServerUnreachableException({required super.message})
    : super(status: 0, code: 'unreachable');
}

/// Any other error (bad input, 404, 409 duplicate batch, 5xx, …).
class ServerRequestException extends ServerException {
  const ServerRequestException({
    required super.status,
    required super.code,
    required super.message,
  });
}

final _attemptsLeft = RegExp(r'(\d+) attempts? left');

/// Builds the exception for an error response.
ServerException serverExceptionFor({
  required int status,
  required String? code,
  required String? message,
  String? retryAfter,
}) {
  final text = message ?? 'HTTP $status';
  switch (code) {
    case 'wrong_code':
      final left = text.contains('no attempts left')
          ? 0
          : int.tryParse(_attemptsLeft.firstMatch(text)?.group(1) ?? '');
      return WrongCodeException(message: text, attemptsLeft: left);
    case 'code_expired':
      return CodeExpiredException(message: text);
    case 'bad_phone':
      return BadPhoneException(message: text);
    case 'rate_limited':
      final seconds = int.tryParse(retryAfter ?? '');
      return RateLimitedException(
        message: text,
        retryAfter: seconds == null ? null : Duration(seconds: seconds),
      );
    case 'xmpp_unavailable':
      return XmppUnavailableException(message: text);
    case 'sms_unavailable':
      return SmsUnavailableException(message: text);
    case 'account_exists':
      return AccountExistsException(message: text);
  }
  if (status == 401) return UnauthorizedException(message: text);
  if (status == 429) {
    final seconds = int.tryParse(retryAfter ?? '');
    return RateLimitedException(
      message: text,
      retryAfter: seconds == null ? null : Duration(seconds: seconds),
    );
  }
  return ServerRequestException(
    status: status,
    code: code ?? 'http_$status',
    message: text,
  );
}
