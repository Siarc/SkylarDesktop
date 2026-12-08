import 'dart:convert';
import 'dart:typed_data';

import '../../../core/server/server_models.dart';

/// A signed-in device: what it needs to talk to the server, XMPP and the
/// key directory without asking for a code again.
///
/// Holds secrets ([sessionToken], the XMPP token). See `SessionStore` for
/// where it is kept. The device's encryption keys are not part of it: the
/// `E2eeService` store owns them.
class AccountSession {
  const AccountSession({
    required this.deviceId,
    required this.sessionToken,
    required this.sessionExpiresAt,
    required this.jid,
    required this.phone,
    required this.xmpp,
    this.legacyDeviceKeys,
  });

  final String deviceId;

  /// Device session token (`X-Account-Authorization: Token …`). Secret.
  final String sessionToken;
  final DateTime sessionExpiresAt;

  /// The account's bare JID.
  final String jid;

  /// E.164, as the server normalised it.
  final String phone;

  /// This device's XMPP login (token secret).
  final XmppLogin xmpp;

  /// A DeviceKeys blob read from a session saved before the E2ee store
  /// owned it (debug session files only). The account controller moves it
  /// into the E2ee store once and saves the session without it; it is never
  /// written. Secret.
  final Uint8List? legacyDeviceKeys;

  bool isExpired([DateTime? now]) =>
      !(now ?? DateTime.now()).toUtc().isBefore(sessionExpiresAt);

  /// A copy; it never carries [legacyDeviceKeys] over.
  AccountSession copyWith({XmppLogin? xmpp}) => AccountSession(
    deviceId: deviceId,
    sessionToken: sessionToken,
    sessionExpiresAt: sessionExpiresAt,
    jid: jid,
    phone: phone,
    xmpp: xmpp ?? this.xmpp,
  );

  Map<String, Object?> toJson() => {
    'deviceId': deviceId,
    'sessionToken': sessionToken,
    'sessionExpiresAt': secondsOf(sessionExpiresAt),
    'jid': jid,
    'phone': phone,
    'xmpp': xmpp.toJson(),
  };

  factory AccountSession.fromJson(Map<String, dynamic> json) => AccountSession(
    deviceId: json['deviceId'] as String,
    sessionToken: json['sessionToken'] as String,
    sessionExpiresAt: timeFromSeconds(json['sessionExpiresAt'] as num),
    jid: json['jid'] as String,
    phone: json['phone'] as String,
    xmpp: XmppLogin.fromJson(json['xmpp'] as Map<String, dynamic>),
    legacyDeviceKeys: switch (json['deviceKeys']) {
      final String keys => base64.decode(keys),
      _ => null,
    },
  );
}
