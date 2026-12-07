import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:skylar_desktop/features/calls/application/call_controller.dart';
import 'package:skylar_desktop/features/calls/data/dev_call_seeds.dart';
import 'package:skylar_desktop/features/calls/data/skylar_e2ee.dart';
import 'package:flutter/foundation.dart';

void main() {
  test('key provider options carry HKDF and the 256-bit key size', () {
    final options = SkylarKeyProviderOptions(
      sharedKey: false,
      ratchetSalt: Uint8List.fromList('SkylarCallFrameKey/v1'.codeUnits),
      ratchetWindowSize: SkylarE2ee.ratchetWindowSize,
      keyDerivationAlgorithm: rtc.KeyDerivationAlgorithm.kHKDF,
      keySize: SkylarE2ee.keySizeBits,
      discardFrameWhenCryptorNotReady: true,
    );
    final json = options.toJson();
    expect(json['keySize'], 256);
    expect(
      json['keyDerivationAlgorithm'],
      rtc.KeyDerivationAlgorithm.kHKDF.index,
    );
    expect(json['sharedKey'], isFalse);
    expect(json['ratchetWindowSize'], 0);
    expect(json['discardFrameWhenCryptorNotReady'], isTrue);
  });

  test('LiveKit identities follow "<bare JID>#<hex>"', () {
    final a = livekitIdentity('alice@localhost');
    final b = livekitIdentity('alice@localhost');
    expect(a, matches(RegExp(r'^alice@localhost#[0-9a-f]{8}$')));
    expect(a, isNot(b), reason: 'two devices of one account differ');
    expect(bareJidOfIdentity(a), 'alice@localhost');
  });

  test('dev seeds are stable per call and account, and differ otherwise', () {
    const seeds = DevCallSeeds();
    final a = seeds.seedFor(callId: 'dm-alice-bob', bareJid: 'alice@localhost');
    expect(a, hasLength(32));
    expect(
      a,
      seeds.seedFor(callId: 'dm-alice-bob', bareJid: 'alice@localhost'),
    );
    expect(
      a,
      isNot(seeds.seedFor(callId: 'dm-alice-bob', bareJid: 'bob@localhost')),
    );
    expect(
      a,
      isNot(seeds.seedFor(callId: 'other', bareJid: 'alice@localhost')),
    );
  });
}
