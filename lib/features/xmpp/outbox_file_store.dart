import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'outbox_store.dart';
import 'xmpp_client.dart';

/// Debug builds only (see [OutboxStore]): one JSON file per account in the
/// app support directory.
OutboxStore? createFileOutboxStore() =>
    FileOutboxStore(getApplicationSupportDirectory);

class FileOutboxStore implements OutboxStore {
  FileOutboxStore(this._directory);

  final Future<Directory> Function() _directory;

  /// Saves run one after another, so an older snapshot never overwrites a
  /// newer one.
  Future<void> _writes = Future.value();

  Future<File> _file(String account) async {
    final safe = account.replaceAll(RegExp(r'[^A-Za-z0-9@._-]'), '_');
    final dir = await _directory();
    return File('${dir.path}${Platform.pathSeparator}xmpp_outbox_$safe.json');
  }

  @override
  Future<List<OutboxEntry>> load(String account) async {
    try {
      final file = await _file(account);
      if (!await file.exists()) return const [];
      return OutboxCodec.decode(await file.readAsString());
    } catch (_) {
      // Unreadable file or no support directory (plugin missing): start
      // with an empty outbox rather than failing sign-in.
      return const [];
    }
  }

  @override
  Future<void> save(String account, List<OutboxEntry> entries) {
    final snapshot = List.of(entries);
    return _writes = _writes.then((_) async {
      try {
        final file = await _file(account);
        if (snapshot.isEmpty) {
          if (await file.exists()) await file.delete();
          return;
        }
        await file.parent.create(recursive: true);
        // Write then rename, so a crash never leaves half a file.
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsString(OutboxCodec.encode(snapshot), flush: true);
        await tmp.rename(file.path);
      } catch (_) {
        // Best effort: the session still holds the outbox in memory.
      }
    });
  }
}
