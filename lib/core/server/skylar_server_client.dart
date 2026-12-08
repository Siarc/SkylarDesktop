import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../features/e2ee/data/device_keys.dart'
    show OneTimeKeyBatch, OneTimeKeyKindName;
import 'key_directory.dart';
import 'server_errors.dart';
import 'server_models.dart';

export 'key_directory.dart';
export 'server_errors.dart';
export 'server_models.dart';

/// What the account layer needs from the Skylar server: phone sign-in
/// (A5), devices (A6), XMPP tokens (A5/A7) and call tokens (A2).
///
/// Every call needs the deployment read token (`Authorization: Bearer`);
/// calls taking [sessionToken] also send `X-Account-Authorization: Token`.
/// Errors are [ServerException]s.
abstract interface class AccountApi {
  /// `POST /v2/auth/otp/request`: sends a sign-in code to [phone] (E.164).
  Future<OtpRequested> requestCode(String phone);

  /// `POST /v2/auth/otp/verify`: checks [code] and signs this device in.
  Future<PhoneSignIn> verifyCode({
    required String phone,
    required String code,
    required DeviceInfo device,
  });

  /// `POST /v2/auth/xmpp-token`: a new XMPP token for this device; the old
  /// one is revoked.
  Future<XmppLogin> refreshXmppToken(String sessionToken);

  /// `GET /v2/account/devices`, most recently active first.
  Future<List<AccountDevice>> devices(String sessionToken);

  /// `DELETE /v2/account/devices/{deviceId}`: signs that device out and
  /// deletes its keys. Removing this device signs it out.
  Future<void> removeDevice(String sessionToken, String deviceId);

  /// `POST /v2/calls/token`: a LiveKit token for [room].
  Future<CallJoinToken> callToken(String sessionToken, String room);

  /// `POST /v2/contacts/lookup` (A8): which of [phones] (1 to
  /// [maxLookupPhones] E.164 numbers) have a Skylar account, in the order
  /// sent. Numbers without one, and our own, are left out. Over the hourly
  /// limit it throws a [RateLimitedException] with `retryAfter`.
  Future<List<ContactMatch>> lookupContacts(
    String sessionToken,
    List<String> phones,
  );

  /// The key directory, authenticated as the device holding
  /// [sessionToken]. An empty token makes anonymous reads (section 3.3
  /// allows fetching without account credentials).
  KeyDirectory keyDirectory(String sessionToken);
}

/// Most numbers one `POST /v2/contacts/lookup` takes.
const maxLookupPhones = 100;

/// [AccountApi] over HTTP with package:http.
class SkylarServerClient implements AccountApi {
  SkylarServerClient({
    required Uri baseUrl,
    required this._readToken,
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 20),
  }) : _base = baseUrl.toString().replaceFirst(RegExp(r'/+$'), ''),
       _http = httpClient ?? http.Client();

  final String _base;
  final String _readToken;
  final http.Client _http;
  final Duration timeout;

  void close() => _http.close();

  Uri _uri(String path, [Map<String, String>? query]) {
    final uri = Uri.parse('$_base/v2$path');
    return query == null ? uri : uri.replace(queryParameters: query);
  }

  static String _segment(String value) => Uri.encodeComponent(value);

  Future<Object?> _send(
    String method,
    String path, {
    String? sessionToken,
    Object? body,
    Map<String, String>? query,
  }) async {
    final request = http.Request(method, _uri(path, query));
    request.headers['Authorization'] = 'Bearer $_readToken';
    request.headers['Accept'] = 'application/json';
    if (sessionToken != null && sessionToken.isNotEmpty) {
      request.headers['X-Account-Authorization'] = 'Token $sessionToken';
    }
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(body);
    }

    final http.Response response;
    try {
      response = await http.Response.fromStream(
        await _http.send(request).timeout(timeout),
      ).timeout(timeout);
    } on TimeoutException {
      throw ServerUnreachableException(message: '$method $path timed out');
    } on http.ClientException catch (e) {
      throw ServerUnreachableException(message: e.message);
    } on Exception catch (e) {
      // dart:io SocketException and friends; not imported so this file
      // also compiles for web.
      throw ServerUnreachableException(message: '$e');
    }

    Object? json;
    if (response.bodyBytes.isNotEmpty) {
      try {
        json = jsonDecode(utf8.decode(response.bodyBytes));
      } on FormatException {
        json = null;
      }
    }
    if (response.statusCode >= 200 && response.statusCode < 300) return json;

    final map = json is Map<String, dynamic> ? json : const {};
    throw serverExceptionFor(
      status: response.statusCode,
      code: map['error'] as String?,
      message: map['message'] as String?,
      retryAfter: response.headers['retry-after'],
    );
  }

  Map<String, dynamic> _object(Object? json) {
    if (json is Map<String, dynamic>) return json;
    throw const ServerRequestException(
      status: 200,
      code: 'bad_response',
      message: 'expected a JSON object',
    );
  }

  @override
  Future<OtpRequested> requestCode(String phone) async => OtpRequested.fromJson(
    _object(await _send('POST', '/auth/otp/request', body: {'phone': phone})),
  );

  @override
  Future<PhoneSignIn> verifyCode({
    required String phone,
    required String code,
    required DeviceInfo device,
  }) async => PhoneSignIn.fromJson(
    _object(
      await _send(
        'POST',
        '/auth/otp/verify',
        body: {'phone': phone, 'code': code, 'device': device.toJson()},
      ),
    ),
  );

  @override
  Future<XmppLogin> refreshXmppToken(String sessionToken) async {
    final json = _object(
      await _send('POST', '/auth/xmpp-token', sessionToken: sessionToken),
    );
    return XmppLogin.fromJson(json['xmpp'] as Map<String, dynamic>);
  }

  @override
  Future<List<AccountDevice>> devices(String sessionToken) async {
    final json = _object(
      await _send('GET', '/account/devices', sessionToken: sessionToken),
    );
    return [
      for (final d in json['devices'] as List? ?? const [])
        AccountDevice.fromJson(d as Map<String, dynamic>),
    ];
  }

  @override
  Future<void> removeDevice(String sessionToken, String deviceId) async {
    // 204, or 202 {"xmppCleanup": "pending"}: both mean removed.
    await _send(
      'DELETE',
      '/account/devices/${_segment(deviceId)}',
      sessionToken: sessionToken,
    );
  }

  @override
  Future<CallJoinToken> callToken(String sessionToken, String room) async =>
      CallJoinToken.fromJson(
        _object(
          await _send(
            'POST',
            '/calls/token',
            sessionToken: sessionToken,
            body: {'room': room},
          ),
        ),
      );

  @override
  Future<List<ContactMatch>> lookupContacts(
    String sessionToken,
    List<String> phones,
  ) async {
    if (phones.isEmpty) return const [];
    if (phones.length > maxLookupPhones) {
      throw ArgumentError('at most $maxLookupPhones numbers per lookup');
    }
    final json = _object(
      await _send(
        'POST',
        '/contacts/lookup',
        sessionToken: sessionToken,
        body: {'phones': phones},
      ),
    );
    return [
      for (final m in json['matches'] as List? ?? const [])
        ContactMatch.fromJson(m as Map<String, dynamic>),
    ];
  }

  @override
  KeyDirectory keyDirectory(String sessionToken) =>
      _ServerKeyDirectory(this, sessionToken);
}

class _ServerKeyDirectory implements KeyDirectory {
  _ServerKeyDirectory(this._client, this._sessionToken);

  final SkylarServerClient _client;
  final String _sessionToken;

  String _device(String user, String deviceId) =>
      '/devices/${SkylarServerClient._segment(user)}/'
      '${SkylarServerClient._segment(deviceId)}';

  @override
  Future<KeyPoolRemaining> publishBundle({
    required String user,
    required String deviceId,
    required Uint8List bundle,
    required DateTime expiresAt,
  }) async {
    final json = _client._object(
      await _client._send(
        'PUT',
        '${_device(user, deviceId)}/bundle',
        sessionToken: _sessionToken,
        body: {
          'bundle': base64.encode(bundle),
          'expiresAt': secondsOf(expiresAt),
        },
      ),
    );
    return KeyPoolRemaining.fromJson(json['remaining']);
  }

  @override
  Future<KeyPoolRemaining> uploadBatch({
    required String user,
    required String deviceId,
    required OneTimeKeyBatch batch,
  }) async {
    final json = _client._object(
      await _client._send(
        'POST',
        '${_device(user, deviceId)}/prekey-batches',
        sessionToken: _sessionToken,
        body: batchToJson(batch),
      ),
    );
    return KeyPoolRemaining.fromJson(json['remaining']);
  }

  @override
  Future<List<String>> deviceIds(String user) async {
    final json = _client._object(
      await _client._send(
        'GET',
        '/users/${SkylarServerClient._segment(user)}/devices',
        sessionToken: _sessionToken,
      ),
    );
    return [for (final d in json['devices'] as List? ?? const []) d as String];
  }

  @override
  Future<FetchedBundle> fetchBundle({
    required String user,
    required String deviceId,
    bool claim = true,
  }) async {
    final json = _client._object(
      await _client._send(
        'GET',
        '${_device(user, deviceId)}/bundle',
        sessionToken: _sessionToken,
        query: {'claim': claim ? '1' : '0'},
      ),
    );
    return FetchedBundle(
      bundle: base64.decode(json['bundle'] as String),
      oneTimeX25519: _record(json['oneTimeX25519']),
      oneTimeMlKem768: _record(json['oneTimeMlKem768']),
      remaining: KeyPoolRemaining.fromJson(json['remaining']),
    );
  }

  @override
  Future<KeyPoolRemaining> ownStatus({
    required String user,
    required String deviceId,
  }) async {
    final json = _client._object(
      await _client._send(
        'GET',
        '${_device(user, deviceId)}/self',
        sessionToken: _sessionToken,
      ),
    );
    return KeyPoolRemaining.fromJson(json['remaining']);
  }

  @override
  Future<void> deleteDevice({
    required String user,
    required String deviceId,
  }) async {
    await _client._send(
      'DELETE',
      _device(user, deviceId),
      sessionToken: _sessionToken,
    );
  }

  static OneTimeKeyRecord? _record(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    final kind = oneTimeKeyKindOf(json['kind'] as String? ?? '');
    if (kind == null) return null;
    return OneTimeKeyRecord(
      batchId: (json['batchId'] as num).toInt(),
      kind: kind,
      count: (json['count'] as num).toInt(),
      root: base64.decode(json['root'] as String),
      signature: base64.decode(json['signature'] as String),
      index: (json['index'] as num).toInt(),
      keyId: (json['keyId'] as num).toInt(),
      key: base64.decode(json['key'] as String),
      path: base64.decode(json['path'] as String),
    );
  }
}

/// A one-time key batch as `POST …/prekey-batches` takes it (section 3.2).
/// Binary values are standard base64 with padding.
Map<String, Object?> batchToJson(OneTimeKeyBatch batch) => {
  'batchId': batch.batchId,
  'kind': batch.kind.wireName,
  'count': batch.count,
  'root': base64.encode(batch.root),
  'signature': base64.encode(batch.signature),
  'keys': [
    for (final k in batch.keys)
      {
        'index': k.index,
        'keyId': k.keyId,
        'key': base64.encode(k.key),
        'path': base64.encode(k.path),
      },
  ],
};
