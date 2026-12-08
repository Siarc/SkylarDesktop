import 'package:flutter/foundation.dart';

/// Settings for the local dev servers (docker ejabberd + LiveKit), passed at
/// build time:
///
///   flutter run -d macos --dart-define-from-file=config/dev.json
///
/// `config/dev.json` is git-ignored; copy `config/dev.example.json`.
///
/// Debug builds only. The LiveKit API secret lets the app sign its own join
/// tokens until the Skylar API issues room passes. Anything compiled into the
/// app can be extracted, so a real server secret must never be passed here,
/// and release builds ignore all of it.
abstract final class DevConfig {
  /// Dev settings exist only outside release builds. Every value below is a
  /// compile-time constant that is empty in release, so a release build
  /// made with `--dart-define-from-file=config/dev.json` still contains no
  /// dev host or LiveKit secret.
  static const enabled = !kReleaseMode;

  static const _xmppHost = enabled
      ? String.fromEnvironment('SKYLAR_XMPP_HOST')
      : '';
  static const xmppPort = int.fromEnvironment(
    'SKYLAR_XMPP_PORT',
    defaultValue: 5222,
  );
  static const xmppDomain = String.fromEnvironment(
    'SKYLAR_XMPP_DOMAIN',
    defaultValue: 'localhost',
  );

  /// The dev server's certificate is self-signed, so it is reached over plain
  /// TCP. Never true against a real server.
  static const xmppAllowPlaintext =
      enabled &&
      bool.fromEnvironment('SKYLAR_XMPP_PLAINTEXT', defaultValue: true);

  /// Direct TLS (XEP-0368, usually port 5223) instead of STARTTLS. Ignored
  /// when [xmppAllowPlaintext] is set.
  static const xmppDirectTls =
      enabled && bool.fromEnvironment('SKYLAR_XMPP_DIRECT_TLS');

  /// Pinned server keys, comma-separated: SHA-256 of the certificate's
  /// SubjectPublicKeyInfo in base64 (see rust/xmpp-rs/skylar-xmpp-core
  /// tls.rs for the openssl command). Lets the app trust the dev server's
  /// self-signed certificate without plaintext. A pin is public, not a
  /// secret.
  static const _xmppTlsPins = enabled
      ? String.fromEnvironment('SKYLAR_XMPP_TLS_PINS')
      : '';

  static List<String> get xmppTlsPins => [
    for (final pin in _xmppTlsPins.split(','))
      if (pin.trim().isNotEmpty) pin.trim(),
  ];

  static const _livekitUrl = enabled
      ? String.fromEnvironment('SKYLAR_LIVEKIT_URL')
      : '';
  static const _livekitApiKey = enabled
      ? String.fromEnvironment('SKYLAR_LIVEKIT_API_KEY')
      : '';
  static const _livekitApiSecret = enabled
      ? String.fromEnvironment('SKYLAR_LIVEKIT_API_SECRET')
      : '';

  /// The Skylar server (skylarsdk-server): phone sign-in, devices, key
  /// directory, XMPP and call tokens. The read token is the deployment's
  /// `Authorization: Bearer` token: a shared value, not an account secret,
  /// but still kept out of the repository (config/dev.json).
  ///
  /// TODO(release): release builds need the production server URL (and
  /// however production identifies the app); until then they have no
  /// sign-in server at all.
  static const _serverUrl = enabled
      ? String.fromEnvironment('SKYLAR_SERVER_URL')
      : '';
  static const _serverReadToken = enabled
      ? String.fromEnvironment('SKYLAR_SERVER_READ_TOKEN')
      : '';

  /// Fixed sign-in code of the dev server (`SKYLAR_OTP_DEV_CODE`). Only the
  /// integration tests use it; the app never fills it in.
  static const _devOtpCode = enabled
      ? String.fromEnvironment('SKYLAR_DEV_OTP_CODE')
      : '';

  /// Dev accounts shown as chats after a developer sign-in.
  static const _devContacts = String.fromEnvironment(
    'SKYLAR_DEV_CONTACTS',
    defaultValue: 'alice,bob,tonmoy,topu',
  );

  /// Calls use end-to-end encryption unless built with
  /// `SKYLAR_CALL_E2EE=false`.
  static const callEncryption = bool.fromEnvironment(
    'SKYLAR_CALL_E2EE',
    defaultValue: true,
  );

  static List<String> get devContacts => [
    for (final name in _devContacts.split(','))
      if (name.trim().isNotEmpty)
        name.contains('@') ? name.trim() : '${name.trim()}@$xmppDomain',
  ];

  static String? get xmppHost =>
      enabled && _xmppHost.isNotEmpty ? _xmppHost : null;

  static String? get serverUrl =>
      enabled && _serverUrl.isNotEmpty ? _serverUrl : null;
  static String? get serverReadToken =>
      enabled && _serverReadToken.isNotEmpty ? _serverReadToken : null;
  static String? get devOtpCode =>
      enabled && _devOtpCode.isNotEmpty ? _devOtpCode : null;

  static bool get serverConfigured =>
      serverUrl != null && serverReadToken != null;

  static String? get livekitUrl =>
      enabled && _livekitUrl.isNotEmpty ? _livekitUrl : null;
  static String? get livekitApiKey =>
      enabled && _livekitApiKey.isNotEmpty ? _livekitApiKey : null;
  static String? get livekitApiSecret =>
      enabled && _livekitApiSecret.isNotEmpty ? _livekitApiSecret : null;

  static bool get livekitConfigured =>
      livekitUrl != null && livekitApiKey != null && livekitApiSecret != null;
}
