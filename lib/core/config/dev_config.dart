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
  static const _xmppHost = String.fromEnvironment('SKYLAR_XMPP_HOST');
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
  static const xmppAllowPlaintext = bool.fromEnvironment(
    'SKYLAR_XMPP_PLAINTEXT',
    defaultValue: true,
  );

  static const _livekitUrl = String.fromEnvironment('SKYLAR_LIVEKIT_URL');
  static const _livekitApiKey = String.fromEnvironment(
    'SKYLAR_LIVEKIT_API_KEY',
  );
  static const _livekitApiSecret = String.fromEnvironment(
    'SKYLAR_LIVEKIT_API_SECRET',
  );

  /// Dev accounts shown as chats after a developer sign-in.
  static const _devContacts = String.fromEnvironment(
    'SKYLAR_DEV_CONTACTS',
    defaultValue: 'alice,bob,tonmoy,topu',
  );

  static bool get enabled => !kReleaseMode;

  static List<String> get devContacts => [
    for (final name in _devContacts.split(','))
      if (name.trim().isNotEmpty)
        name.contains('@') ? name.trim() : '${name.trim()}@$xmppDomain',
  ];

  static String? get xmppHost =>
      enabled && _xmppHost.isNotEmpty ? _xmppHost : null;

  static String? get livekitUrl =>
      enabled && _livekitUrl.isNotEmpty ? _livekitUrl : null;
  static String? get livekitApiKey =>
      enabled && _livekitApiKey.isNotEmpty ? _livekitApiKey : null;
  static String? get livekitApiSecret =>
      enabled && _livekitApiSecret.isNotEmpty ? _livekitApiSecret : null;

  static bool get livekitConfigured =>
      livekitUrl != null && livekitApiKey != null && livekitApiSecret != null;
}
