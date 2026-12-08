import 'dart:math';

import '../../../core/server/server_models.dart';
import 'device_platform_io.dart'
    if (dart.library.js_interop) 'device_platform_web.dart'
    as impl;

/// A new device id: `desktop-` and 12 random hex digits. Made once per
/// installation and kept (see `SessionStore.deviceId`).
String newDeviceId([Random? random]) {
  final r = random ?? Random.secure();
  final hex = List.generate(
    6,
    (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  return 'desktop-$hex';
}

/// This computer, as sent with phone sign-in.
DeviceInfo describeThisDevice(String deviceId) =>
    impl.describeThisDevice(deviceId);

/// Keeps only printable characters and at most [max] of them, as the
/// server requires for device names and versions.
String printable(String value, int max) {
  final clean = value
      .replaceAll(RegExp(r'[\x00-\x1F\x7F]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  return clean.length <= max ? clean : clean.substring(0, max).trimRight();
}
