import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

/// Where a sender's call seed comes from.
///
/// The real source is the encrypted call invite and accept (`call_inv` /
/// `call_acc`) and the seed updates every 30–60 s, carried over XMPP inside
/// the Skylar envelope. Until that signalling exists, [DevCallSeeds] lets
/// two desktop clients compute each other's seeds so the encrypted media
/// path (256-bit keys, HKDF) can be exercised.
abstract interface class CallSeedSource {
  Uint8List seedFor({required String callId, required String bareJid});
}

/// **Not secure.** Anyone who knows the room name and the account can
/// compute the seed. Debug builds only; refused in release builds.
class DevCallSeeds implements CallSeedSource {
  const DevCallSeeds();

  @override
  Uint8List seedFor({required String callId, required String bareJid}) {
    if (kReleaseMode) {
      throw StateError('Dev call seeds are not available in release builds');
    }
    final digest = sha256.convert(
      utf8.encode('skylar-dev-call-seed|$callId|$bareJid'),
    );
    return Uint8List.fromList(digest.bytes);
  }
}
