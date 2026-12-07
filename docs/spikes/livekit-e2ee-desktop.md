# Spike: LiveKit E2EE with per-sender call keys on Flutter desktop

Date: 2026-12-03. Status: source-code research only. Nothing here has been run on a real Windows, Linux or macOS machine.

> **Update 2026-12-07: parts of this spike are superseded.** Android already runs encrypted LiveKit calls (skylar-crypto 0.6.0-lk1, LiveKit Android 2.31.0), and desktop must match its settings exactly. The decided configuration, and what it means for Flutter:
>
> - **Key derivation and size:** raw 32-byte key bytes through `setRawKey`, **HKDF** (not PBKDF2), **256-bit** keys (not 128), ratchet salt `"SkylarCallFrameKey/v1"`. This replaces the Q3 recommendation (ASCII keys with PBKDF2) and verdict item 2 below.
> - **Rotation:** fresh seeds from the Rust core every 30–60 s and on every join/leave; the frame key is derived from the seed with HKDF-SHA256. LiveKit's own ratchet is off (`ratchetWindowSize: 0`). The Android team adopts the same scheme.
> - **Media settings:** per-participant keys (`sharedKey: false`), `failureTolerance: -1`, `discardFrameWhenCryptorNotReady: true`, VP8 video and Opus without RED, LiveKit identity `"<bare JID>#<hex>"`.
>
> **What Flutter supports, re-checked on `livekit_client` 2.15.0, which pins `flutter_webrtc` 1.7.0 and libwebrtc m150.7871.09:**
>
> | Layer | HKDF | 256-bit keys |
> |---|---|---|
> | `livekit_client` 2.15.0 `BaseKeyProvider.create` | Not exposed. Workaround without a fork: create the provider with `frameCryptorFactory.createDefaultKeyProvider` and wrap it in the public `BaseKeyProvider(keyProvider, options)` constructor | No option |
> | `webrtc_interface` `KeyProviderOptions` | Has `keyDerivationAlgorithm` | No field. Workaround without a fork: a subclass whose `toJson()` adds `keySize` |
> | `flutter_webrtc` 1.7.0 native code (Objective-C and C++) | Reads it | **Never reads or passes a key size**, so this needs a patch (a fork through `dependency_overrides`, sent upstream) |
> | macOS WebRTC framework (WebRTC-SDK pod) | Yes | **Yes**: `initWithRatchetSalt:…keyDerivationAlgorithm:keySize:` (128 or 256) |
> | Prebuilt libwebrtc for Windows and Linux (`webrtc-sdk/webrtc-build` m150.7871.09, x64; checksums verified) | Yes (`key_derivation_algorithm`) | **No**: `KeyProviderOptions` in `include/rtc_frame_cryptor.h` has no key-size field (identical header on Windows and Linux) |
>
> So macOS needs only the small `flutter_webrtc` patch. Windows and Linux also need the libwebrtc wrapper changed to carry a key size down to WebRTC's frame cryptor and the binaries rebuilt, or LiveKit to ship that upstream. Until then, desktop calls on Windows and Linux cannot decrypt Android's AES-256 media.

## Scope and versions checked

The question: can our Flutter desktop app (Windows, macOS, Linux) use LiveKit's built-in AES-GCM frame encryption with keys from our Rust core? Each sender has its own key. The core rotates it on every join or leave and every 10-30 s, and delivers it inside our E2EE chat messages. The desktop app must interoperate with native Android and iOS apps and a React web client.

| Component | Version checked | Source |
|---|---|---|
| `livekit_client` (Dart) | **2.14.0**, latest on pub.dev, published 2026-11-19 | https://pub.dev/packages/livekit_client , tag https://github.com/livekit/client-sdk-flutter/tree/v2.14.0 |
| `flutter_webrtc` | **1.6.3**. `livekit_client` 2.14.0 pins this exact version, although 1.7.0 is the latest on pub.dev | https://github.com/livekit/client-sdk-flutter/blob/v2.14.0/pubspec.yaml#L56-L57 , https://github.com/flutter-webrtc/flutter-webrtc/tree/v1.6.3 |
| `webrtc_interface` (Dart API types) | 1.6.0 | https://pub.dev/packages/webrtc_interface |
| Prebuilt libwebrtc for Windows/Linux | `libwebrtc.m150.7871.07` (released 2026-10-24) | https://github.com/flutter-webrtc/flutter-webrtc/blob/v1.6.3/third_party/libwebrtc_version.ini |
| WebRTC-SDK pod for macOS | `150.7871.04` | https://github.com/flutter-webrtc/flutter-webrtc/blob/v1.6.3/macos/flutter_webrtc.podspec#L20 |
| FrameCryptor C++ implementation | `livekit/libwebrtc` branch `m150_release` (this repo used to be `webrtc-sdk/webrtc`), read at commit `03bf8f35` | https://github.com/livekit/libwebrtc/blob/03bf8f35ddda264aba212aa196cfbb80adc519ae/api/crypto/frame_crypto_transformer.cc |
| JS SDK (React client) | `livekit-client` 2.26.2 | https://github.com/livekit/client-sdk-js/tree/v2.26.2/src/e2ee |
| Android SDK | 2.31.0 | https://github.com/livekit/client-sdk-android/tree/v2.31.0 |
| Swift SDK | 2.20.1 | https://github.com/livekit/client-sdk-swift/tree/2.20.1 |

Caveat on the C++ source: I read `m150_release` at its head (2026-11-03). The Windows/Linux binary `m150.7871.07` was built on 2026-10-24, so three later commits are probably **not** in the binary we would ship. I could not confirm which exact libwebrtc commit the binary was built from. The three commits are: drop too-short frames (#324), keep the H.264 PPS id readable "without a wire change" (#327), and copy `discard_frame_when_cryptor_not_ready` (#328). Commit list: https://github.com/livekit/libwebrtc/commits/m150_release/api/crypto

`livekit_client` changelog entries relevant to E2EE on desktop (https://pub.dev/packages/livekit_client/changelog , same text in https://github.com/livekit/client-sdk-flutter/blob/v2.14.0/CHANGELOG.md):
- 2.14.0: "In shared-key E2EE mode, newly published tracks and encrypted data packets now use the key index passed to `setSharedKey` instead of always starting at index 0". This covers shared-key mode only, which we do not use.
- 2.14.0: data streams on native platforms now go through the bundled Rust core (`livekit_ffi`). Data-channel encryption still reads the Dart E2EE manager (`lib/src/data_stream/data_streams_native.dart:589`). Worth one test because the path is new.
- Earlier entries: "Bump flutter-webrtc to 1.6.2+hotfix.1, fixed crash on Linux/Windows" (CHANGELOG.md L58), "BaseKeyProvider.create now honors the discardFrameWhenCryptorNotReady option" (L71), "Enable E2EE for VP9" (L207), "Add E2EE support for H265" (L232), "Data Packet Cryptor" (L231), "interop for encode and decode function in e2ee cryptor (#785)" (L295), "Fix deadlock when creating a frame cryptor on iOS/macOS" (L303).
- `flutter_webrtc` changelog: "[Win/Linux]: DataPacketCryptor for win/linux." (https://github.com/flutter-webrtc/flutter-webrtc/blob/v1.6.3/CHANGELOG.md, L115). Before this, E2EE on Linux crashed at room setup (see Q1).

---

## Q1. Does E2EE work on Windows, macOS and Linux?

### `lkPlatformSupportsE2EE()` returns `true` on all three

- `lkPlatformSupportsE2EE() => lkE2EESupportedImplementation();` https://github.com/livekit/client-sdk-flutter/blob/v2.14.0/lib/src/support/platform.dart#L37
- The native (`dart:io`) implementation returns true for `windows, linux, macOS, iOS, android`: https://github.com/livekit/client-sdk-flutter/blob/v2.14.0/lib/src/support/platform/io.dart#L37-L45
- `Room.connect` throws `LiveKitE2EEException('E2EE is not supported on this platform')` only when that returns false. It then creates the `E2EEManager` and turns off the backup video codec: https://github.com/livekit/client-sdk-flutter/blob/v2.14.0/lib/src/core/room.dart#L315-L339

### Native FrameCryptor exists for each desktop OS

- **Windows and Linux** share one C++ plugin layer. `common/cpp/src/flutter_frame_cryptor.cc` implements `frameCryptorFactoryCreateKeyProvider`, `keyProviderSetKey`, `frameCryptorSetKeyIndex`, `keyProviderSetSifTrailer` and the other calls (https://github.com/flutter-webrtc/flutter-webrtc/blob/v1.6.3/common/cpp/src/flutter_frame_cryptor.cc#L75-L115). It is routed from `flutter_webrtc.cc` (https://github.com/flutter-webrtc/flutter-webrtc/blob/v1.6.3/common/cpp/src/flutter_webrtc.cc#L1303). Both `linux/CMakeLists.txt` and `windows/CMakeLists.txt` include `third_party/CMakeLists.txt` (L10), which downloads the prebuilt libwebrtc for `win` or `linux` (x64/arm64; 32-bit Windows is rejected): https://github.com/flutter-webrtc/flutter-webrtc/blob/v1.6.3/third_party/CMakeLists.txt
- The C++ wrapper (`webrtc-sdk/libwebrtc`, tag `libwebrtc.m150.7871.07`) maps every key-provider option (shared key, salt, magic bytes, ratchet window, failure tolerance, ring size, discard flag, key derivation algorithm) into the real `webrtc::DefaultKeyProviderImpl`: https://github.com/webrtc-sdk/libwebrtc/blob/libwebrtc.m150.7871.07/src/rtc_frame_cryptor_impl.h#L18-L31 , `SetKeyIndex` at https://github.com/webrtc-sdk/libwebrtc/blob/libwebrtc.m150.7871.07/src/rtc_frame_cryptor_impl.cc#L152-L157
- **macOS** uses the Darwin (Obj-C) plugin on the WebRTC-SDK CocoaPod, the same code path as iOS: https://github.com/flutter-webrtc/flutter-webrtc/blob/v1.6.3/common/darwin/Classes/FlutterRTCFrameCryptor.m#L384-L410
- The `flutter_webrtc` README marks "End to End Encryption" as supported on macOS, Windows and Linux: https://github.com/flutter-webrtc/flutter-webrtc/blob/v1.6.3/README.md (feature table, L36)
- All five native targets end up in the same C++ `FrameCryptorTransformer` from `livekit/libwebrtc`: Android, iOS, macOS, Windows and Linux. The JS SDK has its own TypeScript implementation (see Q4).

### Issues

- No **open** issue in `livekit/client-sdk-flutter` or `flutter-webrtc/flutter-webrtc` reports media E2EE broken on Windows, Linux or macOS. I searched issues for "e2ee", "FrameCryptor", "encryption windows" and "encryption linux" on 2026-12-03.
- Closed, relevant: **Linux E2EE crashed at room setup** with `MissingPluginException ... createDataPacketCryptor` because the Windows/Linux plugin lacked the data-packet cryptor. It was fixed in `flutter_webrtc` 1.4.0: https://github.com/livekit/client-sdk-flutter/issues/1024 , https://github.com/flutter-webrtc/flutter-webrtc/issues/2010 . 1.6.3 contains the handler (`flutter_webrtc.cc` L20, L1305).
- Closed: the key-derivation option was not passed to libwebrtc on Windows/Linux, so HKDF silently fell back to PBKDF2. It was fixed by https://github.com/flutter-webrtc/flutter-webrtc/pull/2049 (merged 2026-05-19). 1.6.3 reads it at `flutter_frame_cryptor.cc` L369-L370.
- Open: https://github.com/livekit/client-sdk-flutter/issues/974 , "Option to choose key derivation function". `BaseKeyProvider.create()` still has no KDF parameter, and **Flutter web** is hard-coded to PBKDF2. This does not block desktop (see Q3).
- Open, iOS only: https://github.com/flutter-webrtc/flutter-webrtc/issues/1872 , "Framecryptor silently freezing ios".

---

## Q2. Key provider API: per-participant keys, ring size, ratcheting, key index

All references below are to `lib/src/e2ee/key_provider.dart` and `lib/src/e2ee/e2ee_manager.dart` at https://github.com/livekit/client-sdk-flutter/tree/v2.14.0/lib/src/e2ee.

**Per-participant keys with shared key off: yes.**
- `BaseKeyProvider.create({bool sharedKey = true, String? ratchetSalt, String? uncryptedMagicBytes, int? ratchetWindowSize, int? failureTolerance, int? keyRingSize, bool? discardFrameWhenCryptorNotReady})`: key_provider.dart#L75-L95. Pass `sharedKey: false`.
- `setKey(String key, {String? participantId, int? keyIndex})` and `setRawKey(Uint8List key, {String? participantId, int? keyIndex})`: key_provider.dart#L145-L161. When `sharedKey` is false, the key goes to the native `keyProvider.setKey(participantId, index, key)` (L163-L178). That reaches `DefaultKeyProviderImpl::SetKey(participant_id, index, key)`, which keeps one `ParticipantKeyHandler` per identity: https://github.com/livekit/libwebrtc/blob/03bf8f35ddda264aba212aa196cfbb80adc519ae/api/crypto/frame_crypto_transformer.h#L326-L339
- `participantId` must be the **LiveKit participant identity**. The cryptors are created with `participantId: identity` (e2ee_manager.dart#L154-L188).
- `setRawKey` converts bytes to a String with `String.fromCharCodes` and back with `codeUnits` (L159-L161, L153). This round trip is byte-exact for values 0-255, so raw bytes arrive at native code unchanged.

**Key slots (`keyRingSize`).** The default is 16 (`defaultKeyRingSize`, key_provider.dart#L26). Native code clamps the size to 1..256 (frame_crypto_transformer.h#L36-L37, L126-L137), and the frame trailer carries the index in one byte. A receiver rejects any frame whose `key_index >= key_ring_size` (frame_crypto_transformer.cc#L776), so **every client must use the same `keyRingSize`**. With rotation every 10-30 s, 16 slots means a slot is reused after roughly 160-480 s, which is plenty.

**Turning off ratcheting: yes, but the Flutter default is ON.**
- `defaultRatchetWindowSize = 16` and `defaultFailureTolerance = -1` (key_provider.dart#L24-L25). **Pass `ratchetWindowSize: 0` explicitly.**
- Native code only rejects `-1` (flutter_frame_cryptor.cc L354-L361). With `0`, the decrypt path skips the ratchet loop entirely (`if (ratchet_window_size > 0)`, frame_crypto_transformer.cc#L852). Leaving 16 would make every failed frame (for example one arriving before its key) run up to 16 PBKDF2 derivations of 100,000 iterations each. That is a real CPU problem on desktop.
- With `failureTolerance: -1`, `DecryptionFailure()` returns false immediately and a key is never marked invalid (frame_crypto_transformer.h#L224-L237). Keep -1.

**How the sender picks its index.**
- Each `FrameCryptor` has its own `key_index_`, set by `frameCryptor.setKeyIndex(i)` (frame_crypto_transformer.h#L448-L450). `encryptFrame` encrypts with `GetKeySet(key_index_)` and writes `frame_trailer[1] = key_index_` (frame_crypto_transformer.cc#L552-L575). If there is no key at that index, **the frame is dropped, not sent in clear** (`kMissingKey`, L552-L561).
- Public API: `room.e2eeManager!.setKeyIndex(int keyIndex, {String? participantIdentity})`. It defaults to the local participant and updates every existing cryptor for that identity (e2ee_manager.dart#L205-L212). `getKeyIndex(...)` is at L218-L226.
- **Pitfall 1, new tracks.** A cryptor created after `setKey` starts at `_keyProvider.getLatestIndex(identity)` (e2ee_manager.dart#L166-L168). That is the index of the most recent `setKey` for that identity (key_provider.dart#L58-L63, L169-L172), not the index you last switched to with `setKeyIndex`.
- **Pitfall 2, encrypted data packets.** With `RoomOptions.encryption` set, data-channel encryption is on (room.dart#L322-L325). Every outgoing packet then uses `getLatestIndex(localIdentity)` (e2ee_manager.dart#L270-L280), so it switches as soon as `setKey` runs for our own identity.
- **The fix for both: do not install our own new key locally until the switch moment.** A sender never needs its own next key before it starts using it. Distribute the new key through chat, wait until every participant has it, then call `setRawKey(own, identity, N)` and immediately `setKeyIndex(N)`. Frames encrypted in between still use N-1, which receivers still hold. Remote keys can be installed as soon as they arrive.

**How the receiver finds the index.** It reads it from the 2-byte trailer `[ivLength, keyIndex]` at the end of each frame (frame_crypto_transformer.cc#L755-L759) and looks up that participant's key at that index (L771-L790). The receiver cryptor's own `setKeyIndex` value is not used for decryption. A missing key gives `kMissingKey` and the frame is dropped until the key arrives.

**State callbacks.** `TrackE2EEStateEvent` carries `E2EEState.kOk / kMissingKey / kDecryptionFailed / ...` (e2ee_manager.dart#L64-L76, L101-L113, L228-L245). Use it for telemetry and a "waiting for key" UI.

---

## Q3. Key size and derivation

**The SDK always derives the AES key. A raw 16-byte key is never used directly as the AES key.**
- `ParticipantKeyHandler::SetKey(password, index)` calls `SetKeyFromMaterial`, which calls `DeriveKeys(password, ratchet_salt, frame_key_bits())` (frame_crypto_transformer.h#L214-L222). The material we pass is treated as a password.
- With the default `kPBKDF2`: `PKCS5_PBKDF2_HMAC(material, salt, 100000 iterations, SHA-256)` produces a 16-byte key, used with `EVP_aead_aes_128_gcm` (frame_crypto_transformer.cc#L259-L279, L76-L85).
- With `kHKDF`: HKDF-SHA256 with the salt and `info` set to 128 zero bytes (frame_crypto_transformer.cc#L236-L257).
- The salt is `ratchetSalt`, default `'LKFrameEncryptionKey'` (key_provider.dart#L22). The key size defaults to 128 bits. `key_size` 256 exists in C++ (frame_crypto_transformer.h#L56-L82), but neither `flutter_webrtc` 1.6.3 nor the wrapper exposes it, so desktop is always AES-128-GCM.
- Unless we choose otherwise, the KDF is PBKDF2. `webrtc_interface` `KeyProviderOptions.keyDerivationAlgorithm` defaults to `kPBKDF2` (https://pub.dev/packages/webrtc_interface , `lib/src/frame_cryptor.dart` L17-L53). `livekit_client`'s `BaseKeyProvider.create` does not set it, and native code falls back to PBKDF2 for a missing value (`findInt` returns -1, https://github.com/flutter-webrtc/flutter-webrtc/blob/v1.6.3/common/cpp/include/flutter_common.h#L76-L81 , flutter_frame_cryptor.cc#L7-L16).

**Do the other SDKs derive the same way?**

| SDK | KDF default | Salt default | Iterations / info | How key bytes enter | Source |
|---|---|---|---|---|---|
| Flutter desktop (Win/Linux/macOS) | PBKDF2 | `LKFrameEncryptionKey` | 100,000, SHA-256 | `setRawKey`: byte-exact | links above |
| Android 2.31.0 | PBKDF2 (`defaultKeyDerivationAlgorithm`) | `LKFrameEncryptionKey` | same C++ | `setKey(key: String, ...)` calls `key.toByteArray()`, which is **UTF-8** | https://github.com/livekit/client-sdk-android/blob/v2.31.0/livekit-android-sdk/src/main/java/io/livekit/android/e2ee/E2EEOptions.kt#L22-L29 , https://github.com/livekit/client-sdk-android/blob/v2.31.0/livekit-android-sdk/src/main/java/io/livekit/android/e2ee/KeyProvider.kt#L101-L115 |
| Swift 2.20.1 | `.pbkdf2` | `LKFrameEncryptionKey` | same C++ | `setKey(keyData: Data, ...)`: byte-exact; `setKey(key: String)` is UTF-8 | https://github.com/livekit/client-sdk-swift/blob/2.20.1/Sources/LiveKit/E2EE/KeyProvider.swift#L20-L29 , L197-L226 |
| JS 2.26.2 | Chosen by how the key is imported: a string gives PBKDF2 (UTF-8 `TextEncoder`), an `ArrayBuffer` gives **HKDF** | `LKFrameEncryptionKey` | PBKDF2 100,000 SHA-256; HKDF SHA-256 with 128-byte zero `info` | `createKeyMaterialFromString` / `createKeyMaterialFromBuffer` | https://github.com/livekit/client-sdk-js/blob/v2.26.2/src/e2ee/utils.ts#L45-L115 , https://github.com/livekit/client-sdk-js/blob/v2.26.2/src/e2ee/constants.ts#L38-L47 , https://github.com/livekit/client-sdk-js/blob/v2.26.2/src/e2ee/KeyProvider.ts#L101-L116 |

The derivation parameters match across SDKs. What can diverge is **which bytes reach the KDF and which KDF is used**:
1. **JS trap:** passing raw key bytes as an `ArrayBuffer` selects HKDF on the web while desktop and phones default to PBKDF2. The result is silent decryption failure. The JS docstring itself says a string with PBKDF2 is "recommended for maximum compatibility across SDKs" (KeyProvider.ts#L102-L108).
2. **Android trap:** the public `BaseKeyProvider.setKey(String)` UTF-8-encodes. A Latin-1 string built from raw bytes would be re-encoded for bytes 0x80 and above, so Android would derive a different key than desktop.

**Superseded on 2026-12-07 (see the update at the top): we use raw key bytes with HKDF and 256-bit keys, as Android does.** Original recommendation, kept for the record: have the Rust core hand every client the per-sender key as **ASCII text** (for example base64url or hex of the 16 random bytes) and pass that text as the key material on every platform, with PBKDF2 everywhere. ASCII bytes are identical in Dart `codeUnits`, Kotlin `toByteArray()`, Swift `.utf8` and JS `TextEncoder`, so all five derive the same AES key. Alternatives:
- **HKDF everywhere, with raw bytes.** HKDF is cheaper and more appropriate for random keys than 100k-iteration PBKDF2. Flutter desktop needs `rtc.KeyProviderOptions(keyDerivationAlgorithm: rtc.KeyDerivationAlgorithm.kHKDF, ...)` passed to `BaseKeyProvider(rtcProvider, options)`, because the constructor is public (key_provider.dart#L73). Swift supports it (`keyDerivationAlgorithm: .hkdf`), Android takes it as a constructor parameter, and JS needs `ArrayBuffer` / HKDF material. This works, but it is off the documented default path and needs its own interop test.
- PBKDF2 at 100k iterations costs roughly tens of milliseconds per `setKey` (not measured). At our rotation rate that is fine. Set `ratchetWindowSize: 0` so that decrypt failures never multiply it (Q2).

---

## Q4. Interop with Android, Swift and JS

**What matches at code level:**
- **Same implementation on all native targets.** Android, iOS, macOS, Windows and Linux all run `FrameCryptorTransformer` from `livekit/libwebrtc`. For identical settings and key bytes, the frame format is identical by construction. Desktop Windows/Linux (m150.7871.07) and macOS/iOS (pod 150.7871.04) are on slightly different m150 builds.
- **JS uses the same wire format.**
  - 12-byte IV (constants.ts#L27).
  - Trailer `[IV_LENGTH, keyIndex]` (https://github.com/livekit/client-sdk-js/blob/v2.26.2/src/e2ee/worker/FrameCryptor.ts#L536-L540); the receiver reads `keyIndex` from the last byte (L717).
  - Same unencrypted header bytes: VP8 key frame 10, VP8 delta 3, audio (Opus TOC) 1 (constants.ts#L18-L23 vs frame_crypto_transformer.cc#L158-L233).
  - Same AES-GCM.
- **H.264:** both sides leave the NAL header plus 1 byte unencrypted on the first slice (C++ L175-L196; JS has its own NALU parser and RBSP escaping in utils.ts). `flutter_webrtc` CHANGELOG has "fix: interop for encode and decode function in e2ee cryptor (#785)". Later libwebrtc fix #327 (H.264 PPS id) says "without a wire change" and is probably not in the desktop binary. **H.264 cross-SDK interop is not verified.** Prefer VP8, which is the Flutter default (`defaultVideoCodec = 'vp8'`, https://github.com/livekit/client-sdk-flutter/blob/v2.14.0/lib/src/utils.dart#L741).
- **SIF trailer** (the server-injected filler frame): Flutter installs the trailer from the join response (room.dart#L631-L632). C++ passes a frame ending in the trailer through unencrypted only if its payload is a known SIF payload, otherwise it drops it (frame_crypto_transformer.cc#L700-L715). This is the SDK's own handling; nothing for us to configure.
- **AV1 is not encrypted by Flutter:** `E2EEManager` does not create a frame cryptor when the codec is AV1 (e2ee_manager.dart#L51-L55, L89-L91). **Do not publish or allow AV1 with E2EE.** The backup codec is turned off automatically when E2EE is on (room.dart#L332-L339).
- VP9 and H.265 have E2EE support (CHANGELOG L207, L232), but I did not check them for interop.

**Key index semantics differ by SDK.** This matters for the "switch only when everyone has the key" rule on our other clients:
- **JS:** `BaseKeyProvider.onSetEncryptionKey(key, identity, keyIndex)` with an explicit `keyIndex` emits `updateCurrentKeyIndex = true` (KeyProvider.ts#L32-L43), so the sender **switches immediately** (ParticipantKeyHandler.ts#L157-L160). The React client should apply the same rule as desktop: install its own new key only at switch time. The docs' recipe for per-participant keys in JS is to extend `BaseKeyProvider` and call `onSetEncryptionKey` (https://docs.livekit.io/transport/encryption/start.md , "Using a custom key provider").
- **Swift:** in per-participant mode, `setKey(keyData:)` does **not** switch; `setCurrentKeyIndex(_:)` does (KeyProvider.swift#L201-L226, L262-L280).
- **Android:** `setKey` records `latestSetIndex` and `getLatestKeyIndex` exists (KeyProvider.kt#L101-L130). I did not trace how Android's `E2EEManager` uses it. **Unconfirmed**; assume it behaves like Flutter.

**Interop evidence: none found.** I found no LiveKit document or CI test showing that Flutter-desktop-encrypted frames decrypt on the Android, Swift or JS SDKs. Past cross-SDK regressions existed and were fixed (Flutter iOS vs Java SDK: https://github.com/livekit/client-sdk-flutter/issues/591). The interop claim above is code-level agreement only and needs a hands-on matrix test.

---

## Q5. Minimal Dart sketch (livekit_client 2.14.0)

```dart
import 'package:livekit_client/livekit_client.dart';

/// All clients must agree on these values.
const kKeyRingSize = 16;

late final BaseKeyProvider keyProvider;
late final Room room;

Future<void> joinCall(String url, String token) async {
  // Per-participant keys; no LiveKit-side ratcheting; never invalidate keys.
  keyProvider = await BaseKeyProvider.create(
    sharedKey: false,
    ratchetWindowSize: 0,   // Flutter default is 16: must override.
    failureTolerance: -1,
    keyRingSize: kKeyRingSize,
    // ratchetSalt left at default 'LKFrameEncryptionKey' (same on all SDKs).
  );

  room = Room(
    roomOptions: RoomOptions(
      // `encryption` also turns on data-channel encryption; `e2eeOptions` is deprecated.
      encryption: E2EEOptions(keyProvider: keyProvider),
      defaultVideoPublishOptions: const VideoPublishOptions(videoCodec: 'vp8'),
    ),
  );

  // Install our first key and any remote keys we already have
  // BEFORE publishing, so new senders start at the right index.
  // await setOwnKeyAndSwitch(initialKeyAscii, 0);

  await room.connect(url, token);
}

/// Remote participant's key arrived through our E2EE chat.
/// Safe to install as soon as it arrives.
Future<void> onRemoteKey(String identity, String keyAscii, int keyIndex) =>
    keyProvider.setKey(
      keyAscii,                        // ASCII material, e.g. base64url from the Rust core
      participantId: identity,         // LiveKit participant identity
      keyIndex: keyIndex % kKeyRingSize,
    );

/// Call only once every current participant has acknowledged the new key.
Future<void> setOwnKeyAndSwitch(String keyAscii, int keyIndex) async {
  final me = room.localParticipant!.identity;
  final idx = keyIndex % kKeyRingSize;
  await keyProvider.setKey(keyAscii, participantId: me, keyIndex: idx);
  await room.e2eeManager!.setKeyIndex(idx); // defaults to the local participant
}

void watchE2EEState() {
  room.events.on<TrackE2EEStateEvent>((e) {
    // e.state: E2EEState.kOk / kMissingKey / kDecryptionFailed ...
  });
}
```

Notes on the sketch:
- `Room(roomOptions: ...)` is the actual constructor parameter (room.dart#L188-L191). The docs' Flutter sample shows `Room(options: ...)`, which does not match 2.14.0 (https://docs.livekit.io/transport/encryption/start.md).
- To use HKDF instead, build the provider yourself:
  `final opts = rtc.KeyProviderOptions(sharedKey: false, ratchetSalt: Uint8List.fromList('LKFrameEncryptionKey'.codeUnits), ratchetWindowSize: 0, failureTolerance: -1, keyRingSize: 16, keyDerivationAlgorithm: rtc.KeyDerivationAlgorithm.kHKDF);`
  `BaseKeyProvider(await rtc.frameCryptorFactory.createDefaultKeyProvider(opts), opts);`
  Here `rtc` is `package:flutter_webrtc/flutter_webrtc.dart`. I have not compiled or tested this.

---

## Verdict per OS

| OS | Verdict | Basis |
|---|---|---|
| **macOS** | **Works with caveats** | `lkPlatformSupportsE2EE` is true. Uses the same Darwin FrameCryptor and WebRTC-SDK pod as iOS, the most exercised path. No open desktop issue. Not run by us. |
| **Windows** | **Works with caveats** (code-verified only) | `lkPlatformSupportsE2EE` is true. Full FrameCryptor and DataPacketCryptor in the C++ plugin and libwebrtc m150.7871.07. No open issue, but also no public report of a working Windows interop setup. |
| **Linux** | **Works with caveats** (code-verified only) | Same as Windows. Linux E2EE used to crash at setup (fixed in flutter_webrtc 1.4.0, issues #1024 / #2010). 1.6.3 has the fix. Not run by us. |

Caveats that apply to all three, and to our design:
1. Pass `sharedKey: false, ratchetWindowSize: 0, failureTolerance: -1` and the same `keyRingSize` everywhere.
2. Use the same key-material bytes and KDF on every client. *Superseded: raw bytes with HKDF and 256-bit keys, matching Android (see the update at the top).* Original recommendation: ASCII-encoded keys with PBKDF2. Watch the JS `ArrayBuffer`-means-HKDF trap and the Android UTF-8 trap.
3. Install our own new key only at the moment of switching. New tracks and encrypted data packets follow the *latest set* index (Flutter, and JS too).
4. Do not use AV1 with E2EE. Prefer VP8; H.264 interop is unverified.
5. Cross-SDK interop is code-level agreement only; untested.

## Hands-on tests still needed (real Windows and Linux machines)

1. Build the app on Windows x64 and Linux x64 (and arm64 if we ship it) with `livekit_client` 2.14.0 and E2EE on. Confirm `room.connect` succeeds with no `MissingPluginException` and the libwebrtc download and linking work in CI.
2. Desktop-to-desktop call (Win↔Linux↔macOS) with per-participant keys. Confirm audio and video decrypt (`E2EEState.kOk`) and that a wrong or missing key gives `kMissingKey` / `kDecryptionFailed` with **no plaintext** (check with a client that has E2EE off).
3. Interop matrix with the same keys: desktop ↔ Android native, desktop ↔ iOS native, desktop ↔ React (JS 2.26.x). Cover VP8, H.264 and Opus, in both directions.
4. Prove KDF agreement: the same ASCII key on all clients decrypts. Optionally also test the HKDF variant on all clients.
5. Rotation under load: 4-8 participants, rotation every 10 s plus join/leave churn, index wrap past `keyRingSize`. Check for no black or garbled frames during the switch, and measure CPU cost of the `setKey` derivation.
6. Late joiner: frames arriving before the key show `kMissingKey` and recover once the key is set. Confirm `ratchetWindowSize: 0` avoids the CPU spike.
7. Track published *after* a rotation (camera or screen share toggled mid-call) starts at the current index.
8. Data-channel encryption with `RoomOptions.encryption` on the new Rust-backed data streams path (2.14.0): confirm it decrypts on the other SDKs, or consciously keep LiveKit data messages unused.
9. Simulcast layers and the server-injected SIF frames (subscriber pause/resume) with E2EE on Windows and Linux.
10. Long call (1 h or more) on Windows and Linux to check for leaks or crashes in the frame cryptor and in renderer disposal.
