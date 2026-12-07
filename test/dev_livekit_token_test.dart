import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/calls/data/dev_livekit_token.dart';

Map<String, dynamic> _decode(String part) =>
    jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(part))))
        as Map<String, dynamic>;

void main() {
  test('builds an HS256 LiveKit join token', () {
    final now = DateTime.utc(2026, 12, 3, 12);
    final token = mintDevLivekitToken(
      apiKey: 'skylar-dev',
      apiSecret: 'test-secret-that-is-long-enough-000000',
      room: 'skylar-test',
      identity: 'alice@localhost',
      name: 'alice',
      now: now,
    );
    final parts = token.split('.');
    expect(parts, hasLength(3));
    expect(token.contains('='), isFalse, reason: 'JWT uses unpadded base64url');

    expect(_decode(parts[0]), {'alg': 'HS256', 'typ': 'JWT'});
    final claims = _decode(parts[1]);
    final seconds = now.millisecondsSinceEpoch ~/ 1000;
    expect(claims['iss'], 'skylar-dev');
    expect(claims['sub'], 'alice@localhost');
    expect(claims['name'], 'alice');
    expect(claims['nbf'], seconds - 10);
    expect(claims['exp'], seconds + 6 * 3600);
    expect(claims['video'], {
      'room': 'skylar-test',
      'roomJoin': true,
      'canPublish': true,
      'canSubscribe': true,
      'canPublishData': true,
    });

    final expected = base64Url
        .encode(
          Hmac(
            sha256,
            utf8.encode('test-secret-that-is-long-enough-000000'),
          ).convert(utf8.encode('${parts[0]}.${parts[1]}')).bytes,
        )
        .replaceAll('=', '');
    expect(parts[2], expected);
  });
}
