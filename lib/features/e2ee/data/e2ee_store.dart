import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'device_keys.dart' show wipe;
import 'peer_key_source.dart';

/// Everything the end-to-end layer keeps for one account on this device:
/// the DeviceKeys blob, one SessionRecord blob per peer device, and the
/// signing key pinned for each peer device. All of it is secret except the
/// pins.
class E2eeState {
  E2eeState({
    required this.user,
    required this.device,
    this.deviceKeys,
    Map<DeviceAddress, Uint8List>? records,
    Map<DeviceAddress, Uint8List>? pins,
  }) : records = records ?? {},
       pins = pins ?? {};

  final String user;
  final String device;
  Uint8List? deviceKeys;
  final Map<DeviceAddress, Uint8List> records;
  final Map<DeviceAddress, Uint8List> pins;

  /// Zeroes every secret buffer (on sign-out).
  void wipeSecrets() {
    if (deviceKeys case final keys?) wipe(keys);
    records.values.forEach(wipe);
    deviceKeys = null;
    records.clear();
  }

  String toJson() => jsonEncode({
    'v': 1,
    'user': user,
    'device': device,
    if (deviceKeys != null) 'deviceKeys': base64Encode(deviceKeys!),
    'records': [
      for (final e in records.entries)
        {
          'user': e.key.user,
          'device': e.key.device,
          'record': base64Encode(e.value),
        },
    ],
    'pins': [
      for (final e in pins.entries)
        {
          'user': e.key.user,
          'device': e.key.device,
          'key': base64Encode(e.value),
        },
    ],
  });

  static E2eeState fromJson(String text) {
    final json = jsonDecode(text) as Map<String, Object?>;
    if (json['v'] != 1) throw const FormatException('unknown e2ee state');
    Map<DeviceAddress, Uint8List> entries(String list, String field) => {
      for (final e in (json[list] as List? ?? const []).cast<Map>())
        DeviceAddress(e['user'] as String, e['device'] as String):
            base64Decode(e[field] as String),
    };
    final keys = json['deviceKeys'];
    return E2eeState(
      user: json['user'] as String,
      device: json['device'] as String,
      deviceKeys: keys is String ? base64Decode(keys) : null,
      records: entries('records', 'record'),
      pins: entries('pins', 'key'),
    );
  }
}

/// Keeps [E2eeState] between runs.
///
/// Debug builds use [FileE2eeStore] (a file in the app support directory);
/// release builds keep it in memory only until phase 4 brings the OS key
/// store ([E2eeStore.forBuild]).
abstract interface class E2eeStore {
  /// The stored state for this account and device, or `null`.
  Future<E2eeState?> load(String user, String device);

  /// Replaces the stored state. Called after every change, before an
  /// envelope is sent or a message shown.
  Future<void> save(E2eeState state);

  Future<void> clear();

  static E2eeStore forBuild() =>
      kReleaseMode ? MemoryE2eeStore() : FileE2eeStore();
}

/// Keeps the state in memory (release builds until phase 4, and tests). It
/// stores an encoded copy, so a new service on the same store sees what a
/// restarted app would.
class MemoryE2eeStore implements E2eeStore {
  String? _saved;

  @override
  Future<E2eeState?> load(String user, String device) async {
    final saved = _saved;
    if (saved == null) return null;
    final state = E2eeState.fromJson(saved);
    return state.user == user && state.device == device ? state : null;
  }

  @override
  Future<void> save(E2eeState state) async => _saved = state.toJson();

  @override
  Future<void> clear() async => _saved = null;
}

/// Debug builds only: the state as JSON in the app support directory.
/// Never used in release builds: the file is not encrypted.
class FileE2eeStore implements E2eeStore {
  FileE2eeStore({Future<Directory> Function()? directory})
    : _directory = directory ?? getApplicationSupportDirectory;

  static const fileName = 'e2ee_state.json';

  final Future<Directory> Function() _directory;

  Future<File> _file() async => File('${(await _directory()).path}/$fileName');

  @override
  Future<E2eeState?> load(String user, String device) async {
    final file = await _file();
    if (!await file.exists()) return null;
    try {
      final state = E2eeState.fromJson(await file.readAsString());
      return state.user == user && state.device == device ? state : null;
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  @override
  Future<void> save(E2eeState state) async {
    assert(!kReleaseMode, 'FileE2eeStore is for debug builds only');
    final file = await _file();
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(state.toJson(), flush: true);
    await temp.rename(file.path);
  }

  @override
  Future<void> clear() async {
    final file = await _file();
    if (await file.exists()) await file.delete();
  }
}
