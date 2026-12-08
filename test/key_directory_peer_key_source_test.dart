import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:skylar_desktop/core/server/skylar_server_client.dart'
    hide OneTimeKeyRecord;
import 'package:skylar_desktop/features/e2ee/data/key_directory_peer_key_source.dart';
import 'package:skylar_desktop/features/e2ee/data/peer_key_source.dart';

void main() {
  late List<http.Request> requests;

  KeyDirectoryPeerKeySource source(
    http.Response Function(http.Request request) handler,
  ) {
    requests = [];
    final client = SkylarServerClient(
      baseUrl: Uri.parse('http://server:8000'),
      readToken: 'read-token',
      httpClient: MockClient((request) async {
        requests.add(request);
        return handler(request);
      }),
    );
    return KeyDirectoryPeerKeySource(client.keyDirectory('s1'));
  }

  http.Response json(Object body, {int status = 200}) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json'},
  );

  Map<String, Object?> record(String kind, int keyId) => {
    'batchId': 12,
    'kind': kind,
    'count': 100,
    'root': base64.encode(List.filled(32, 1)),
    'signature': base64.encode([9, 9]),
    'index': 7,
    'keyId': keyId,
    'key': base64.encode([4, 5]),
    'path': base64.encode([6]),
  };

  test('lists a user\'s devices', () async {
    final s = source(
      (_) => json({
        'devices': ['a-1', 'desktop-2'],
      }),
    );
    expect(await s.listDevices('bob@localhost'), ['a-1', 'desktop-2']);
    expect(requests.single.url.path, '/v2/users/bob%40localhost/devices');
    expect(requests.single.headers['X-Account-Authorization'], 'Token s1');
  });

  test('claims one-time keys and maps every record field', () async {
    final s = source(
      (_) => json({
        'bundle': base64.encode([1, 2, 3]),
        'oneTimeX25519': record('x25519', 1007),
        'oneTimeMlKem768': record('ml-kem-768', 2007),
        'remaining': {'x25519': 41, 'mlKem768': 40},
      }),
    );
    final peer = (await s.fetchBundle('bob@localhost', 'a-1', claim: true))!;
    expect(requests.single.url.path, '/v2/devices/bob%40localhost/a-1/bundle');
    expect(requests.single.url.queryParameters['claim'], '1');
    expect(peer.bundle, [1, 2, 3]);

    final x = peer.oneTimeX25519!;
    expect(x, isA<OneTimeKeyRecord>());
    expect(x.batchId, 12);
    expect(x.kind, OneTimeKeyKind.x25519);
    expect(x.count, 100);
    expect(x.root, List.filled(32, 1));
    expect(x.signature, [9, 9]);
    expect(x.index, 7);
    expect(x.keyId, 1007);
    expect(x.key, [4, 5]);
    expect(x.path, [6]);
    expect(peer.oneTimeMlKem768!.kind, OneTimeKeyKind.mlKem768);
    expect(peer.oneTimeMlKem768!.keyId, 2007);
  });

  test('without claim nothing is consumed; empty pools give null', () async {
    final s = source(
      (_) => json({
        'bundle': base64.encode([1]),
        'oneTimeX25519': null,
        'oneTimeMlKem768': null,
        'remaining': {'x25519': 0, 'mlKem768': 0},
      }),
    );
    final peer = (await s.fetchBundle('bob@localhost', 'a-1', claim: false))!;
    expect(requests.single.url.queryParameters['claim'], '0');
    expect(peer.oneTimeX25519, isNull);
    expect(peer.oneTimeMlKem768, isNull);
  });

  test('a device without a bundle is null', () async {
    final s = source(
      (_) => json({'error': 'no_bundle', 'message': 'no bundle'}, status: 404),
    );
    expect(await s.fetchBundle('bob@localhost', 'gone', claim: true), isNull);
  });

  test('other errors are thrown', () async {
    final s = source(
      (_) => json({'error': 'oops', 'message': 'broken'}, status: 500),
    );
    await expectLater(
      s.fetchBundle('bob@localhost', 'a-1', claim: true),
      throwsA(isA<ServerRequestException>()),
    );
  });
}
