import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'archive_cursor_store.dart';

/// Debug builds only (see [ArchiveCursorStore]): one small file per account
/// in the app support directory, holding the archive id.
ArchiveCursorStore? createFileArchiveCursorStore() =>
    FileArchiveCursorStore(getApplicationSupportDirectory);

class FileArchiveCursorStore implements ArchiveCursorStore {
  FileArchiveCursorStore(this._directory);

  final Future<Directory> Function() _directory;

  /// Saves run one after another, so an older id never overwrites a newer
  /// one.
  Future<void> _writes = Future.value();

  Future<File> _file(String account) async {
    final safe = account.replaceAll(RegExp(r'[^A-Za-z0-9@._-]'), '_');
    final dir = await _directory();
    return File(
      '${dir.path}${Platform.pathSeparator}xmpp_archive_cursor_$safe.txt',
    );
  }

  @override
  Future<String?> load(String account) async {
    try {
      await _writes;
      final file = await _file(account);
      if (!await file.exists()) return null;
      final id = (await file.readAsString()).trim();
      return id.isEmpty || id.contains(RegExp(r'\s')) ? null : id;
    } catch (_) {
      // Unreadable file or no support directory: no catch-up point.
      return null;
    }
  }

  @override
  Future<void> save(String account, String archiveId) {
    return _writes = _writes.then((_) async {
      try {
        final file = await _file(account);
        await file.parent.create(recursive: true);
        // Write then rename, so a crash never leaves half a file.
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsString(archiveId, flush: true);
        await tmp.rename(file.path);
      } catch (_) {
        // Best effort: the controller still holds the id in memory.
      }
    });
  }
}
