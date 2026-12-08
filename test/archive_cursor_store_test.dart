import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/xmpp/archive_cursor_file_store.dart';
import 'package:skylar_desktop/features/xmpp/archive_cursor_store.dart';

void main() {
  test('the memory store keeps one id per account', () async {
    final store = MemoryArchiveCursorStore();
    expect(await store.load('alice@localhost'), isNull);
    await store.save('alice@localhost', 'a1');
    await store.save('alice@localhost', 'a2');
    expect(await store.load('alice@localhost'), 'a2');
    expect(await store.load('bob@localhost'), isNull);
  });

  group('file store', () {
    late Directory dir;
    late FileArchiveCursorStore store;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('skylar_cursor_test');
      store = FileArchiveCursorStore(() async => dir);
    });
    tearDown(() => dir.deleteSync(recursive: true));

    test('saves the newest id per account across instances', () async {
      expect(await store.load('alice@localhost'), isNull);
      store.save('alice@localhost', '1700000000000001');
      await store.save('alice@localhost', '1700000000000002');
      await store.save('bob@localhost', 'b1');

      final again = FileArchiveCursorStore(() async => dir);
      expect(await again.load('alice@localhost'), '1700000000000002');
      expect(await again.load('bob@localhost'), 'b1');
      expect(dir.listSync().whereType<File>(), hasLength(2));
    });

    test('a bad file means no catch-up point', () async {
      await store.save('alice@localhost', 'a1');
      final file = dir.listSync().whereType<File>().single;
      file.writeAsStringSync('two words');
      expect(await store.load('alice@localhost'), isNull);
    });
  });
}
