import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

/// Signs a LiveKit join token in the app, with the dev server's API secret.
///
/// Stand-in for the Skylar API's room pass (blueprint, "Make a call", step 3)
/// until that API exists. Debug builds only: in a release build this throws,
/// because the secret must never ship in the app.
String mintDevLivekitToken({
  required String apiKey,
  required String apiSecret,
  required String room,
  required String identity,
  String? name,
  Duration ttl = const Duration(hours: 6),
  DateTime? now,
}) {
  if (kReleaseMode) {
    throw StateError('Dev LiveKit tokens are not available in release builds');
  }
  final issued = (now ?? DateTime.now()).toUtc();
  final seconds = issued.millisecondsSinceEpoch ~/ 1000;

  String encode(Object json) =>
      base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');

  final header = encode({'alg': 'HS256', 'typ': 'JWT'});
  final payload = encode({
    'iss': apiKey,
    'sub': identity,
    'name': ?name,
    'nbf': seconds - 10,
    'exp': seconds + ttl.inSeconds,
    'video': {
      'room': room,
      'roomJoin': true,
      'canPublish': true,
      'canSubscribe': true,
      'canPublishData': true,
    },
  });
  final signature = base64Url
      .encode(
        Hmac(
          sha256,
          utf8.encode(apiSecret),
        ).convert(utf8.encode('$header.$payload')).bytes,
      )
      .replaceAll('=', '');
  return '$header.$payload.$signature';
}
