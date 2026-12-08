import 'dart:convert';
import 'dart:typed_data';

import '../../../core/server/server_models.dart';

/// A signed-in device: what it needs to talk to the server, XMPP and the
/// key directory without asking for a code again.
///
/// Holds secrets ([sessionToken], the XMPP token, [deviceKeys]). See
/// `SessionStore` for where it is kept.
class AccountSession {
  const AccountSession({
    required this.deviceId,
    required this.sessionToken,
    required this.sessionExpiresAt,
    required this.jid,
    required this.phone,
    required this.xmpp,
    required this.deviceKeys,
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

  /// The DeviceKeys blob: every private key of this device. Secret.
  final Uint8List deviceKeys;

  bool isExpired([DateTime? now]) =>
      !(now ?? DateTime.now()).toUtc().isBefore(sessionExpiresAt);

  AccountSession copyWith({XmppLogin? xmpp, Uint8List? deviceKeys}) =>
      AccountSession(
        deviceId: deviceId,
        sessionToken: sessionToken,
        sessionExpiresAt: sessionExpiresAt,
        jid: jid,
        phone: phone,
        xmpp: xmpp ?? this.xmpp,
        deviceKeys: deviceKeys ?? this.deviceKeys,
      );

  Map<String, Object?> toJson() => {
    'deviceId': deviceId,
    'sessionToken': sessionToken,
    'sessionExpiresAt': secondsOf(sessionExpiresAt),
    'jid': jid,
    'phone': phone,
    'xmpp': xmpp.toJson(),
    'deviceKeys': base64.encode(deviceKeys),
  };

  factory AccountSession.fromJson(Map<String, dynamic> json) => AccountSession(
    deviceId: json['deviceId'] as String,
    sessionToken: json['sessionToken'] as String,
    sessionExpiresAt: timeFromSeconds(json['sessionExpiresAt'] as num),
    jid: json['jid'] as String,
    phone: json['phone'] as String,
    xmpp: XmppLogin.fromJson(json['xmpp'] as Map<String, dynamic>),
    deviceKeys: base64.decode(json['deviceKeys'] as String),
  );
}
