// Request and response types of the Skylar server API (KEYDIR_API_V2.md,
// additions A2, A5 to A7). Timestamps are Unix seconds on the wire and UTC
// DateTimes here.

DateTime timeFromSeconds(num seconds) =>
    DateTime.fromMillisecondsSinceEpoch(seconds.toInt() * 1000, isUtc: true);

int secondsOf(DateTime time) => time.toUtc().millisecondsSinceEpoch ~/ 1000;

/// This computer, as sent with phone sign-in and shown in device lists.
class DeviceInfo {
  const DeviceInfo({
    required this.deviceId,
    required this.name,
    required this.platform,
    this.os = '',
    this.osVersion = '',
    this.appVersion = '',
  });

  /// `[A-Za-z0-9._-]{1,64}`, the same id the device uses in the key
  /// directory and as its XMPP resource.
  final String deviceId;

  /// 1 to 100 printable characters.
  final String name;

  /// `macos`, `windows`, `linux` or `web`.
  final String platform;
  final String os;
  final String osVersion;
  final String appVersion;

  Map<String, Object?> toJson() => {
    'deviceId': deviceId,
    'name': name,
    'platform': platform,
    'os': os,
    'osVersion': osVersion,
    'appVersion': appVersion,
  };
}

/// `{"expiresIn": 300, "resendIn": 60}` from `POST /v2/auth/otp/request`.
class OtpRequested {
  const OtpRequested({required this.expiresIn, required this.resendIn});

  final Duration expiresIn;
  final Duration resendIn;

  factory OtpRequested.fromJson(Map<String, dynamic> json) => OtpRequested(
    expiresIn: Duration(seconds: (json['expiresIn'] as num?)?.toInt() ?? 300),
    resendIn: Duration(seconds: (json['resendIn'] as num?)?.toInt() ?? 60),
  );
}

enum DeviceLocationKind { geo, local, unknown }

/// Rough location of a device's last request.
class DeviceLocation {
  const DeviceLocation({
    required this.kind,
    this.city,
    this.country,
    this.countryCode,
  });

  static const unknown = DeviceLocation(kind: DeviceLocationKind.unknown);

  final DeviceLocationKind kind;
  final String? city;
  final String? country;
  final String? countryCode;

  factory DeviceLocation.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) return unknown;
    final kind = switch (json['kind']) {
      'geo' => DeviceLocationKind.geo,
      'local' => DeviceLocationKind.local,
      _ => DeviceLocationKind.unknown,
    };
    return DeviceLocation(
      kind: kind,
      city: json['city'] as String?,
      country: json['country'] as String?,
      countryCode: json['countryCode'] as String?,
    );
  }
}

/// One device of the account (`GET /v2/account/devices`).
class AccountDevice {
  const AccountDevice({
    required this.deviceId,
    required this.name,
    required this.platform,
    required this.os,
    required this.osVersion,
    required this.appVersion,
    required this.createdAt,
    required this.lastActiveAt,
    required this.location,
    required this.current,
  });

  final String deviceId;
  final String name;
  final String platform;
  final String os;
  final String osVersion;
  final String appVersion;
  final DateTime createdAt;
  final DateTime lastActiveAt;
  final DeviceLocation location;

  /// True for the device whose session token made the request.
  final bool current;

  factory AccountDevice.fromJson(Map<String, dynamic> json) => AccountDevice(
    deviceId: json['deviceId'] as String,
    name: json['name'] as String? ?? '',
    platform: json['platform'] as String? ?? '',
    os: json['os'] as String? ?? '',
    osVersion: json['osVersion'] as String? ?? '',
    appVersion: json['appVersion'] as String? ?? '',
    createdAt: timeFromSeconds(json['createdAt'] as num? ?? 0),
    lastActiveAt: timeFromSeconds(
      json['lastActiveAt'] as num? ?? json['createdAt'] as num? ?? 0,
    ),
    location: DeviceLocation.fromJson(json['location']),
    current: json['current'] as bool? ?? false,
  );
}

/// This device's own XMPP login (A7): log in as [jid] with SASL X-OAUTH2
/// and [token], bind [resource] (the device id).
class XmppLogin {
  const XmppLogin({
    required this.jid,
    required this.token,
    required this.expiresAt,
    required this.resource,
  });

  final String jid;

  /// Secret.
  final String token;
  final DateTime expiresAt;
  final String resource;

  factory XmppLogin.fromJson(Map<String, dynamic> json) => XmppLogin(
    jid: json['jid'] as String,
    token: json['token'] as String,
    expiresAt: timeFromSeconds(json['expiresAt'] as num),
    resource: json['resource'] as String,
  );

  Map<String, Object?> toJson() => {
    'jid': jid,
    'token': token,
    'expiresAt': secondsOf(expiresAt),
    'resource': resource,
  };
}

/// Result of `POST /v2/auth/otp/verify`.
class PhoneSignIn {
  const PhoneSignIn({
    required this.sessionToken,
    required this.expiresAt,
    required this.jid,
    required this.phone,
    required this.newAccount,
    required this.device,
    required this.xmpp,
    required this.devices,
  });

  /// The device session token (`X-Account-Authorization: Token …`). Secret.
  final String sessionToken;
  final DateTime expiresAt;

  /// The account's bare JID (`<digits>@<domain>`).
  final String jid;
  final String phone;
  final bool newAccount;
  final AccountDevice device;
  final XmppLogin xmpp;

  /// Every device of the account, this one with `current` true.
  final List<AccountDevice> devices;

  factory PhoneSignIn.fromJson(Map<String, dynamic> json) => PhoneSignIn(
    sessionToken: json['token'] as String,
    expiresAt: timeFromSeconds(json['expiresAt'] as num),
    jid: json['jid'] as String,
    phone: json['phone'] as String,
    newAccount: json['newAccount'] as bool? ?? false,
    device: AccountDevice.fromJson(json['device'] as Map<String, dynamic>),
    xmpp: XmppLogin.fromJson(json['xmpp'] as Map<String, dynamic>),
    devices: [
      for (final d in json['devices'] as List? ?? const [])
        AccountDevice.fromJson(d as Map<String, dynamic>),
    ],
  );
}

/// A LiveKit join token from `POST /v2/calls/token`.
class CallJoinToken {
  const CallJoinToken({
    required this.token,
    required this.url,
    required this.identity,
    required this.room,
    required this.expiresAt,
  });

  final String token;

  /// The LiveKit server to connect to.
  final String url;

  /// `<bare JID>#<8 hex digits>`.
  final String identity;
  final String room;
  final DateTime expiresAt;

  factory CallJoinToken.fromJson(Map<String, dynamic> json) => CallJoinToken(
    token: json['token'] as String,
    url: json['url'] as String,
    identity: json['identity'] as String,
    room: json['room'] as String,
    expiresAt: timeFromSeconds(json['expiresAt'] as num),
  );
}

/// One match from `POST /v2/contacts/lookup` (A8): a phone number that has
/// a Skylar account, and that account's bare JID.
class ContactMatch {
  const ContactMatch({required this.phone, required this.jid});

  /// E.164, as the server normalized it.
  final String phone;
  final String jid;

  factory ContactMatch.fromJson(Map<String, dynamic> json) =>
      ContactMatch(phone: json['phone'] as String, jid: json['jid'] as String);

  @override
  bool operator ==(Object other) =>
      other is ContactMatch && other.phone == phone && other.jid == jid;

  @override
  int get hashCode => Object.hash(phone, jid);

  @override
  String toString() => 'ContactMatch($phone, $jid)';
}
