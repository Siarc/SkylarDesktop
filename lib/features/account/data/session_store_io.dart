import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'account_session.dart';
import 'device_platform.dart';
import 'session_store.dart';

SessionStore createFileSessionStore() => FileSessionStore();

/// Debug builds only (see [SessionStore]): the device id and session as
/// plain JSON in `dev_account.json` in the app support directory (on macOS
/// inside the app's sandbox container).
class FileSessionStore implements SessionStore {
  FileSessionStore({Future<Directory> Function()? directory})
    : _directory = directory ?? getApplicationSupportDirectory;

  static const fileName = 'dev_account.json';

  final Future<Directory> Function() _directory;
  Map<String, dynamic>? _cache;

  Future<File> _file() async {
    final dir = await _directory();
    await dir.create(recursive: true);
    return File('${dir.path}${Platform.pathSeparator}$fileName');
  }

  Future<Map<String, dynamic>> _read() async {
    final cached = _cache;
    if (cached != null) return cached;
    final file = await _file();
    var data = <String, dynamic>{};
    if (await file.exists()) {
      try {
        final json = jsonDecode(await file.readAsString());
        if (json is Map<String, dynamic>) data = json;
      } on FormatException catch (e) {
        debugPrint('Ignoring unreadable $fileName: $e');
      }
    }
    return _cache = data;
  }

  Future<void> _write(Map<String, dynamic> data) async {
    _cache = data;
    final file = await _file();
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(jsonEncode(data), flush: true);
    await tmp.rename(file.path);
  }

  @override
  Future<String> deviceId() async {
    final data = await _read();
    final existing = data['deviceId'];
    if (existing is String && existing.isNotEmpty) return existing;
    final id = newDeviceId();
    await _write({...data, 'deviceId': id});
    return id;
  }

  @override
  Future<AccountSession?> load() async {
    final json = (await _read())['session'];
    if (json is! Map<String, dynamic>) return null;
    try {
      return AccountSession.fromJson(json);
    } catch (e) {
      debugPrint('Ignoring unreadable saved session: $e');
      return null;
    }
  }

  @override
  Future<void> save(AccountSession session) async {
    final data = await _read();
    await _write({...data, 'session': session.toJson()});
  }

  @override
  Future<void> clear() async {
    final data = await _read();
    await _write({...data}..remove('session'));
  }
}
