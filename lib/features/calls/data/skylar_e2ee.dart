import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart';

import '../../../src/rust/api/call_crypto.dart' as core;

/// LiveKit end-to-end encryption configured exactly like the Android app
/// (skylar-crypto docs/ENCRYPTION_FLOW.md section 5). Every Skylar client
/// must use these settings, or calls between them will not decrypt.
abstract final class SkylarE2ee {
  /// AES-256 frame keys. Needs the patched flutter_webrtc
  /// (packages/flutter_webrtc/SKYLAR_PATCH.md); Windows and Linux refuse it
  /// until LiveKit's libwebrtc supports the key size.
  static const keySizeBits = 256;

  /// LiveKit's own ratchet stays off: we rotate with fresh seeds (30–60 s
  /// and on every join and leave).
  static const ratchetWindowSize = 0;
  static const keyRingSize = 16;

  /// Creates the key provider. Built by hand because
  /// `BaseKeyProvider.create` exposes neither the key derivation nor the
  /// key size; the public constructor takes our options instead.
  static Future<BaseKeyProvider> createKeyProvider() async {
    final options = SkylarKeyProviderOptions(
      sharedKey: false,
      ratchetSalt: Uint8List.fromList(utf8.encode(core.livekitRatchetSalt())),
      ratchetWindowSize: ratchetWindowSize,
      failureTolerance: -1,
      keyRingSize: keyRingSize,
      discardFrameWhenCryptorNotReady: true,
      keyDerivationAlgorithm: rtc.KeyDerivationAlgorithm.kHKDF,
      keySize: keySizeBits,
    );
    final provider = await rtc.frameCryptorFactory.createDefaultKeyProvider(
      options,
    );
    return BaseKeyProvider(provider, options);
  }

  /// Room options for an encrypted call: VP8 video, Opus without RED. The
  /// frame cryptor keeps codec headers readable only for codecs it knows,
  /// and RED headers would be encrypted although the server parses them.
  static RoomOptions roomOptions(BaseKeyProvider keyProvider) => RoomOptions(
    adaptiveStream: true,
    dynacast: true,
    defaultVideoPublishOptions: const VideoPublishOptions(videoCodec: 'VP8'),
    defaultAudioPublishOptions: const AudioPublishOptions(red: false),
    // Media encryption only, like Android's room.e2eeOptions. The newer
    // `encryption` option also encrypts data channels through a different
    // path, which Android does not use yet.
    // ignore: deprecated_member_use
    e2eeOptions: E2EEOptions(keyProvider: keyProvider),
  );

  /// Installs the key for [identity] at [keyIndex], derived by the Rust core
  /// from that sender's [seed] for call [callId].
  static Future<void> installKey(
    BaseKeyProvider provider, {
    required String identity,
    required Uint8List seed,
    required String callId,
    int keyIndex = 0,
  }) async {
    final key = core.deriveLivekitKey(
      seed: seed,
      callId: callId,
      keyIndex: keyIndex,
    );
    try {
      await provider.setRawKey(
        key,
        participantId: identity,
        keyIndex: keyIndex,
      );
    } finally {
      // LiveKit keeps its own copy inside the key provider, which is
      // disposed when the call ends; this wipes ours.
      key.fillRange(0, key.length, 0);
    }
  }
}

/// [rtc.KeyProviderOptions] plus the frame key size, which webrtc_interface
/// does not model. The patched flutter_webrtc reads `keySize` on the native
/// side.
class SkylarKeyProviderOptions extends rtc.KeyProviderOptions {
  SkylarKeyProviderOptions({
    required super.sharedKey,
    required super.ratchetSalt,
    required super.ratchetWindowSize,
    super.failureTolerance,
    super.keyRingSize,
    super.discardFrameWhenCryptorNotReady,
    super.keyDerivationAlgorithm,
    required this.keySize,
  });

  final int keySize;

  @override
  Map<String, dynamic> toJson() => {...super.toJson(), 'keySize': keySize};
}
