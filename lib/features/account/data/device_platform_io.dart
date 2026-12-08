import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../../core/app_info.dart';
import '../../../core/server/server_models.dart';
import 'device_platform.dart';

DeviceInfo describeThisDevice(String deviceId) {
  final platform = switch (defaultTargetPlatform) {
    TargetPlatform.macOS => 'macos',
    TargetPlatform.windows => 'windows',
    _ => 'linux',
  };
  var host = '';
  try {
    host = Platform.localHostname;
  } catch (_) {
    // Not fatal: fall back to a generic name.
  }
  final name = printable(
    host.replaceFirst(RegExp(r'\.(local|lan|home)$'), ''),
    100,
  );
  return DeviceInfo(
    deviceId: deviceId,
    name: name.isEmpty ? 'Skylar Desktop' : name,
    platform: platform,
    os: printable(Platform.operatingSystem, 64),
    osVersion: printable(Platform.operatingSystemVersion, 64),
    appVersion: appVersion,
  );
}
