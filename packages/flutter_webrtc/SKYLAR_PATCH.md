# Skylar patch of flutter_webrtc 1.7.0

Vendored copy of [flutter_webrtc](https://pub.dev/packages/flutter_webrtc) 1.7.0, used through `dependency_overrides` in the app's `pubspec.yaml`. It must keep version 1.7.0, because `livekit_client` 2.15.0 requires exactly that version. The Android, iOS, elinux and example folders are removed; this app is desktop only.

## Why

Skylar calls must use LiveKit end-to-end encryption with **256-bit keys and HKDF**, like the Android app. flutter_webrtc never passes a key size to WebRTC, so it always uses 128-bit keys.

## What changed

| File | Change |
|---|---|
| `common/darwin/Classes/FlutterRTCFrameCryptor.m`, `macos/flutter_webrtc/Sources/flutter_webrtc/FlutterRTCFrameCryptor.m` | Read `keySize` (128 or 256, default 128) from the key provider options and pass it to WebRTC's `initWithRatchetSalt:…keySize:` initializer |
| `common/cpp/src/flutter_frame_cryptor.cc` (Windows, Linux) | The prebuilt libwebrtc (m150.7871.09) has no key size option, so a requested size other than 128 is refused with an error (fail closed) |
| `pubspec.yaml` | Android, iOS and elinux plugin entries removed |

The app sends `keySize` through a `KeyProviderOptions` subclass (`lib/features/calls/data/skylar_e2ee.dart`).

## Removing this patch

When flutter_webrtc and LiveKit's libwebrtc support a key size upstream, delete this folder and the `dependency_overrides` entry. Windows and Linux need the libwebrtc change before 256-bit calls work there.
