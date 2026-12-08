import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'archive_cursor_file_store_stub.dart'
    if (dart.library.io) 'archive_cursor_file_store.dart';

/// Keeps, per account, the archive id (XEP-0359 `stanza-id` from our own
/// server) of the newest message seen, so that after a fresh session the
/// app can fetch from the server's archive (XEP-0313) whatever it missed
/// while it had no stream: messages delivered to our other devices,
/// carbons it was offline for, stanzas lost with a dead stream.
///
/// Debug builds write it to a small file in the app support directory.
/// Release builds keep it in memory only, like the outbox and the account
/// session, until the encrypted local database exists (phase 4): a release
/// build then catches up after reconnects within one run, not after a
/// restart.
abstract interface class ArchiveCursorStore {
  Future<String?> load(String account);

  Future<void> save(String account, String archiveId);
}

class MemoryArchiveCursorStore implements ArchiveCursorStore {
  final _ids = <String, String>{};

  @override
  Future<String?> load(String account) async => _ids[account];

  @override
  Future<void> save(String account, String archiveId) async =>
      _ids[account] = archiveId;
}

final archiveCursorStoreProvider = Provider<ArchiveCursorStore>((ref) {
  if (kReleaseMode || kIsWeb) return MemoryArchiveCursorStore();
  return createFileArchiveCursorStore() ?? MemoryArchiveCursorStore();
});
