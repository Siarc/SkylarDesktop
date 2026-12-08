import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'outbox_file_store_stub.dart'
    if (dart.library.io) 'outbox_file_store.dart';
import 'xmpp_client.dart';

/// Keeps the XMPP outbox (messages the server has not acknowledged yet)
/// across app restarts, per account.
///
/// Debug builds write it to a JSON file in the app support directory.
/// Release builds keep it in memory only, for now: the outbox holds whole
/// message stanzas, and until the Skylar envelope encrypts them and the
/// encrypted local database exists (phase 4), writing them to disk would
/// leave message text unencrypted at rest. So a release build loses unsent
/// messages when it quits; within one run they are still re-sent after
/// reconnects.
abstract interface class OutboxStore {
  Future<List<OutboxEntry>> load(String account);

  Future<void> save(String account, List<OutboxEntry> entries);
}

class MemoryOutboxStore implements OutboxStore {
  final _entries = <String, List<OutboxEntry>>{};

  @override
  Future<List<OutboxEntry>> load(String account) async =>
      List.of(_entries[account] ?? const []);

  @override
  Future<void> save(String account, List<OutboxEntry> entries) async {
    if (entries.isEmpty) {
      _entries.remove(account);
    } else {
      _entries[account] = List.of(entries);
    }
  }
}

/// JSON form of the outbox, shared by the file store and its tests.
abstract final class OutboxCodec {
  static String encode(List<OutboxEntry> entries) => jsonEncode([
    for (final e in entries)
      {
        'id': e.id,
        'to': e.to,
        'stanza': e.stanza,
        'createdMs': e.createdMs.toInt(),
        'attempts': e.attempts,
      },
  ]);

  /// Skips malformed entries instead of failing the whole file.
  static List<OutboxEntry> decode(String json) {
    final Object? list;
    try {
      list = jsonDecode(json);
    } on FormatException {
      return const [];
    }
    if (list is! List) return const [];
    return [
      for (final item in list)
        if (item is Map &&
            item['id'] is String &&
            item['to'] is String &&
            item['stanza'] is String &&
            item['createdMs'] is int &&
            item['attempts'] is int)
          OutboxEntry(
            id: item['id'] as String,
            to: item['to'] as String,
            stanza: item['stanza'] as String,
            createdMs: BigInt.from(item['createdMs'] as int),
            attempts: item['attempts'] as int,
          ),
    ];
  }
}

final outboxStoreProvider = Provider<OutboxStore>((ref) {
  if (kReleaseMode || kIsWeb) return MemoryOutboxStore();
  return createFileOutboxStore() ?? MemoryOutboxStore();
});
