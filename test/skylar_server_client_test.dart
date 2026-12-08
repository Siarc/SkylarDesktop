import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:skylar_desktop/core/server/skylar_server_client.dart';
import 'package:skylar_desktop/features/e2ee/data/device_keys.dart';

const _device = DeviceInfo(
  deviceId: 'desktop-0123456789ab',
  name: 'Mac',
  platform: 'macos',
  os: 'macos',
  osVersion: '15.1',
  appVersion: '1.0.0',
);

Map<String, Object?> _deviceJson({bool current = false, Object? location}) => {
  'deviceId': 'desktop-0123456789ab',
  'name': 'Mac',
  'platform': 'macos',
  'os': 'macos',
  'osVersion': '15.1',
  'appVersion': '1.0.0',
  'createdAt': 1767225600,
  'lastActiveAt': 1767312000,
  'location': location ?? {'kind': 'local'},
  'current': current,
};

void main() {
  late List<http.Request> requests;

  SkylarServerClient client(
    http.Response Function(http.Request request) handler,
  ) {
    requests = [];
    return SkylarServerClient(
      baseUrl: Uri.parse('http://server:8000/'),
      readToken: 'read-token',
      httpClient: MockClient((request) async {
        requests.add(request);
        return handler(request);
      }),
    );
  }

  http.Response json(
    Object body, {
    int status = 200,
    Map<String, String>? headers,
  }) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json', ...?headers},
  );

  http.Response error(
    int status,
    String code,
    String message, {
    Map<String, String>? headers,
  }) => json(
    {'error': code, 'message': message},
    status: status,
    headers: headers,
  );

  test('requests a code with the read token', () async {
    final c = client((_) => json({'expiresIn': 300, 'resendIn': 60}));
    final sent = await c.requestCode('+8801712345678');
    expect(sent.resendIn, const Duration(seconds: 60));
    expect(sent.expiresIn, const Duration(minutes: 5));
    final r = requests.single;
    expect(r.method, 'POST');
    expect(r.url.toString(), 'http://server:8000/v2/auth/otp/request');
    expect(r.headers['Authorization'], 'Bearer read-token');
    expect(r.headers.containsKey('X-Account-Authorization'), isFalse);
    expect(jsonDecode(r.body), {'phone': '+8801712345678'});
  });

  test('verifies a code and parses the sign-in', () async {
    final c = client(
      (_) => json({
        'token': 'session-token',
        'expiresAt': 1775001600,
        'jid': '8801712345678@localhost',
        'phone': '+8801712345678',
        'newAccount': true,
        'device': _deviceJson(current: true),
        'xmpp': {
          'jid': '8801712345678@localhost',
          'token': 'xmpp-token',
          'expiresAt': 1769817600,
          'resource': 'desktop-0123456789ab',
        },
        'devices': [
          _deviceJson(current: true),
          {
            ..._deviceJson(
              location: {
                'kind': 'geo',
                'city': 'Dhaka',
                'country': 'Bangladesh',
                'countryCode': 'BD',
              },
            ),
            'deviceId': 'android-1',
            'platform': 'android',
          },
        ],
      }),
    );
    final signIn = await c.verifyCode(
      phone: '+8801712345678',
      code: '123456',
      device: _device,
    );
    expect(signIn.sessionToken, 'session-token');
    expect(signIn.expiresAt, DateTime.utc(2026, 4, 1));
    expect(signIn.jid, '8801712345678@localhost');
    expect(signIn.newAccount, isTrue);
    expect(signIn.xmpp.token, 'xmpp-token');
    expect(signIn.xmpp.resource, 'desktop-0123456789ab');
    expect(signIn.devices, hasLength(2));
    expect(signIn.devices.first.current, isTrue);
    expect(signIn.devices.first.location.kind, DeviceLocationKind.local);
    expect(signIn.devices.last.location.city, 'Dhaka');

    final body = jsonDecode(requests.single.body) as Map<String, dynamic>;
    expect(body['code'], '123456');
    expect(body['device'], {
      'deviceId': 'desktop-0123456789ab',
      'name': 'Mac',
      'platform': 'macos',
      'os': 'macos',
      'osVersion': '15.1',
      'appVersion': '1.0.0',
    });
  });

  group('maps errors', () {
    Future<Object> errorOf(http.Response response) async {
      final c = client((_) => response);
      try {
        await c.verifyCode(
          phone: '+8801712345678',
          code: '000000',
          device: _device,
        );
      } catch (e) {
        return e;
      }
      fail('no error');
    }

    test('wrong code with attempts left', () async {
      final e = await errorOf(
        error(400, 'wrong_code', 'wrong code; 3 attempts left'),
      );
      expect(
        e,
        isA<WrongCodeException>().having((e) => e.attemptsLeft, 'left', 3),
      );
      final one = await errorOf(
        error(400, 'wrong_code', 'wrong code; 1 attempt left'),
      );
      expect((one as WrongCodeException).attemptsLeft, 1);
      final none = await errorOf(
        error(
          400,
          'wrong_code',
          'wrong code; no attempts left, request a new code',
        ),
      );
      expect((none as WrongCodeException).attemptsLeft, 0);
    });

    test('code expired', () async {
      expect(
        await errorOf(error(400, 'code_expired', 'no valid code')),
        isA<CodeExpiredException>(),
      );
    });

    test('rate limited with Retry-After', () async {
      final e = await errorOf(
        error(429, 'rate_limited', 'slow down', headers: {'retry-after': '42'}),
      );
      expect(
        e,
        isA<RateLimitedException>().having(
          (e) => e.retryAfter,
          'retryAfter',
          const Duration(seconds: 42),
        ),
      );
    });

    test('xmpp unavailable', () async {
      expect(
        await errorOf(error(503, 'xmpp_unavailable', 'ejabberd down')),
        isA<XmppUnavailableException>(),
      );
    });

    test('account exists', () async {
      expect(
        await errorOf(error(409, 'account_exists', 'taken')),
        isA<AccountExistsException>(),
      );
    });

    test('unauthorized', () async {
      expect(
        await errorOf(error(401, 'unauthorized', 'sign in again')),
        isA<UnauthorizedException>(),
      );
    });

    test('a non-JSON error page', () async {
      final e = await errorOf(http.Response('<html>Not found</html>', 404));
      expect(
        e,
        isA<ServerRequestException>()
            .having((e) => e.status, 'status', 404)
            .having((e) => e.code, 'code', 'http_404'),
      );
    });

    test('network failure', () async {
      final c = SkylarServerClient(
        baseUrl: Uri.parse('http://server:8000'),
        readToken: 't',
        httpClient: MockClient(
          (_) async => throw http.ClientException('refused'),
        ),
      );
      await expectLater(
        c.requestCode('+8801712345678'),
        throwsA(isA<ServerUnreachableException>()),
      );
    });
  });

  test('account calls send the session token', () async {
    final c = client((r) {
      if (r.method == 'DELETE') return http.Response('', 204);
      if (r.url.path == '/v2/auth/xmpp-token') {
        return json({
          'xmpp': {
            'jid': 'a@localhost',
            'token': 'new',
            'expiresAt': 1769817600,
            'resource': 'd1',
          },
        });
      }
      if (r.url.path == '/v2/calls/token') {
        return json({
          'token': 'jwt',
          'url': 'ws://lk:7880',
          'identity': 'a@localhost#1a2b3c4d',
          'room': 'room-1',
          'expiresAt': 1769817600,
        });
      }
      return json({
        'devices': [_deviceJson(current: true)],
      });
    });
    expect((await c.devices('s1')).single.current, isTrue);
    expect((await c.refreshXmppToken('s1')).token, 'new');
    final call = await c.callToken('s1', 'room-1');
    expect(call.url, 'ws://lk:7880');
    expect(call.identity, 'a@localhost#1a2b3c4d');
    await c.removeDevice('s1', 'android-1');

    expect(
      [for (final r in requests) '${r.method} ${r.url.path}'],
      [
        'GET /v2/account/devices',
        'POST /v2/auth/xmpp-token',
        'POST /v2/calls/token',
        'DELETE /v2/account/devices/android-1',
      ],
    );
    for (final r in requests) {
      expect(r.headers['X-Account-Authorization'], 'Token s1');
      expect(r.headers['Authorization'], 'Bearer read-token');
    }
    expect(jsonDecode(requests[2].body), {'room': 'room-1'});
  });

  test('a 202 device removal counts as removed', () async {
    final c = client((_) => json({'xmppCleanup': 'pending'}, status: 202));
    await c.removeDevice('s1', 'android-1');
  });

  group('key directory', () {
    test(
      'publishes the bundle and uploads a batch as section 3 says',
      () async {
        final c = client(
          (_) => json({
            'remaining': {'x25519': 100, 'mlKem768': 0},
          }),
        );
        final dir = c.keyDirectory('s1');
        await dir.publishBundle(
          user: '8801712345678@localhost',
          deviceId: 'desktop-1',
          bundle: Uint8List.fromList([1, 2, 3]),
          expiresAt: DateTime.utc(2027, 1, 1),
        );
        final remaining = await dir.uploadBatch(
          user: '8801712345678@localhost',
          deviceId: 'desktop-1',
          batch: OneTimeKeyBatch(
            batchId: 7,
            kind: OneTimeKeyKind.mlKem768,
            count: 1,
            root: Uint8List.fromList(List.filled(32, 1)),
            signature: Uint8List.fromList([9, 9]),
            keys: [
              OneTimeKeyUpload(
                index: 0,
                keyId: 1000,
                key: Uint8List.fromList([4, 5]),
                path: Uint8List.fromList([6]),
              ),
            ],
          ),
        );
        expect(remaining.x25519, 100);

        expect(
          requests[0].url.toString(),
          'http://server:8000/v2/devices/8801712345678%40localhost/desktop-1/bundle',
        );
        expect(requests[0].method, 'PUT');
        expect(jsonDecode(requests[0].body), {
          'bundle': 'AQID',
          'expiresAt': 1798761600,
        });
        expect(
          requests[1].url.path,
          '/v2/devices/8801712345678%40localhost/desktop-1/prekey-batches',
        );
        expect(jsonDecode(requests[1].body), {
          'batchId': 7,
          'kind': 'ml-kem-768',
          'count': 1,
          'root': base64.encode(List.filled(32, 1)),
          'signature': 'CQk=',
          'keys': [
            {'index': 0, 'keyId': 1000, 'key': 'BAU=', 'path': 'Bg=='},
          ],
        });
        expect(requests[1].headers['X-Account-Authorization'], 'Token s1');
      },
    );

    test('fetches a bundle with or without claiming', () async {
      final c = client((r) {
        if (r.url.path.endsWith('/devices')) {
          return json({
            'devices': ['a-1', 'b-7'],
          });
        }
        return json({
          'bundle': 'AQID',
          'oneTimeX25519': {
            'batchId': 1,
            'kind': 'x25519',
            'count': 100,
            'root': 'AA==',
            'signature': 'AA==',
            'index': 7,
            'keyId': 1007,
            'key': 'BAU=',
            'path': 'Bg==',
          },
          'oneTimeMlKem768': null,
          'remaining': {'x25519': 41, 'mlKem768': 0},
        });
      });
      final dir = c.keyDirectory('s1');
      expect(await dir.deviceIds('bob@localhost'), ['a-1', 'b-7']);
      final fetched = await dir.fetchBundle(
        user: 'bob@localhost',
        deviceId: 'a-1',
        claim: false,
      );
      expect(fetched.bundle, [1, 2, 3]);
      expect(fetched.oneTimeX25519!.keyId, 1007);
      expect(fetched.oneTimeX25519!.kind, OneTimeKeyKind.x25519);
      expect(fetched.oneTimeMlKem768, isNull);
      expect(fetched.remaining.x25519, 41);
      expect(requests[0].url.path, '/v2/users/bob%40localhost/devices');
      expect(requests[1].url.queryParameters['claim'], '0');
      await dir.fetchBundle(user: 'bob@localhost', deviceId: 'a-1');
      expect(requests[2].url.queryParameters['claim'], '1');
    });

    test('reads this device\'s own pool counts', () async {
      final c = client(
        (_) => json({
          'remaining': {'x25519': 18, 'mlKem768': 42},
          'bundleExpiresAt': 1767225600,
          'batches': [],
        }),
      );
      final remaining = await c
          .keyDirectory('s1')
          .ownStatus(user: 'bob@localhost', deviceId: 'desktop-1');
      expect(remaining.x25519, 18);
      expect(remaining.mlKem768, 42);
      final r = requests.single;
      expect(r.method, 'GET');
      expect(r.url.path, '/v2/devices/bob%40localhost/desktop-1/self');
      expect(r.headers['X-Account-Authorization'], 'Token s1');
    });
  });

  group('contact lookup (A8)', () {
    test('sends the numbers with the session token, parses matches', () async {
      final api = client(
        (_) => json({
          'matches': [
            {'phone': '+8801898765432', 'jid': '8801898765432@localhost'},
          ],
        }),
      );
      final matches = await api.lookupContacts('session-1', [
        '+8801898765432',
        '+14155550000',
      ]);
      expect(matches, [
        const ContactMatch(
          phone: '+8801898765432',
          jid: '8801898765432@localhost',
        ),
      ]);
      final r = requests.single;
      expect(r.method, 'POST');
      expect(r.url.path, '/v2/contacts/lookup');
      expect(r.headers['X-Account-Authorization'], 'Token session-1');
      expect(jsonDecode(r.body), {
        'phones': ['+8801898765432', '+14155550000'],
      });
    });

    test('429 carries Retry-After', () async {
      final api = client(
        (_) => error(
          429,
          'rate_limited',
          'too many lookups',
          headers: {'retry-after': '120'},
        ),
      );
      await expectLater(
        api.lookupContacts('session-1', ['+8801898765432']),
        throwsA(
          isA<RateLimitedException>().having(
            (e) => e.retryAfter,
            'retryAfter',
            const Duration(seconds: 120),
          ),
        ),
      );
    });

    test('no numbers, no request; more than 100 refused', () async {
      final api = client((_) => json({'matches': []}));
      expect(await api.lookupContacts('s', const []), isEmpty);
      expect(requests, isEmpty);
      expect(
        () => api.lookupContacts('s', List.filled(101, '+8801898765432')),
        throwsArgumentError,
      );
    });
  });
}
