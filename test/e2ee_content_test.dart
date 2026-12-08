import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/e2ee/data/envelope_xml.dart';
import 'package:skylar_desktop/features/e2ee/data/peer_key_source.dart';
import 'package:skylar_desktop/features/e2ee/domain/e2ee_content.dart';

void main() {
  final at = DateTime.utc(2027, 3, 4, 5, 6, 7, 8);

  test('every content type round-trips', () {
    final contents = <E2eeContent>[
      TextContent(id: 'a', sentAt: at, body: 'hi ✓', replyTo: 'z'),
      TextContent(id: 'b', sentAt: at, body: ''),
      CorrectionContent(id: 'c', sentAt: at, replaces: 'a', body: 'fixed'),
      RetractionContent(id: 'r', sentAt: at, retracts: 'a'),
      ReactionContent(id: 'd', sentAt: at, to: 'a', reactions: ['👍', '😂']),
      ReceiptContent(id: 'e', sentAt: at, of: ['a', 'b']),
      DisplayedContent(id: 'f', sentAt: at, upTo: 'b'),
      TypingContent(id: 'g', sentAt: at, state: TypingState.paused),
      CallSignalContent(id: 'h', sentAt: at, signal: '{"t":"call_acc"}'),
    ];
    for (final c in contents) {
      final back = E2eeContent.decode(c.encode());
      expect(back.runtimeType, c.runtimeType);
      expect(back.encode(), c.encode(), reason: c.type);
      expect(back.sentAt, at);
    }
    final text = E2eeContent.decode(contents.first.encode()) as TextContent;
    expect((text.body, text.replyTo), ('hi ✓', 'z'));
    final json = jsonDecode(utf8.decode(contents[1].encode())) as Map;
    expect(json.keys, containsAll(['v', 'type', 'id', 'ts', 'body']));
    expect(json.containsKey('replyTo'), isFalse, reason: 'nulls are left out');
  });

  test('a retraction names the message it deletes', () {
    final json = jsonDecode(
      utf8.decode(
        RetractionContent(id: 'r', sentAt: at, retracts: 'a').encode(),
      ),
    ) as Map;
    expect(json['type'], 'retraction');
    expect(json['retracts'], 'a');
    final missing = utf8.encode(
      jsonEncode({'v': 1, 'type': 'retraction', 'id': 'r', 'ts': 1}),
    );
    expect(() => E2eeContent.decode(missing), throwsFormatException);
  });

  test('unknown types and newer versions still decode', () {
    final bytes = utf8.encode(
      jsonEncode({'v': 7, 'type': 'poll', 'id': 'p', 'ts': 1, 'q': 'Lunch?'}),
    );
    final c = E2eeContent.decode(bytes) as UnknownContent;
    expect(c.type, 'poll');
    expect(c.json['q'], 'Lunch?');
    expect(jsonDecode(utf8.decode(c.encode()))['q'], 'Lunch?');
    // A newer text message with an extra field.
    final t = E2eeContent.decode(
      utf8.encode(
        jsonEncode({
          'v': 2,
          'type': 'text',
          'id': 't',
          'ts': 1,
          'body': 'x',
          'fmt': 'md',
        }),
      ),
    );
    expect((t as TextContent).body, 'x');
  });

  test('bad content is a FormatException', () {
    for (final bad in [
      '[]',
      '{"type":"text","ts":1,"body":"x"}',
      '{"id":"a","type":"text","ts":"1","body":"x"}',
      '{"id":"a","type":"text","ts":1}',
      'not json',
    ]) {
      expect(
        () => E2eeContent.decode(utf8.encode(bad)),
        throwsFormatException,
        reason: bad,
      );
    }
  });

  test('envelope XML', () {
    final env = Uint8List.fromList([2, 0x20, 1, 2, 3, 250]);
    final xml = EnvelopeXml.toXml(env);
    expect(xml, '<skylar-enc xmlns="urn:skylar:e2ee:0">AiABAgP6</skylar-enc>');
    expect(EnvelopeXml.fromText(' AiABAgP6\n'), env);
    expect(EnvelopeXml.fromText('*'), isNull);
  });

  test('state survives the memory store and is per account', () async {
    final store = MemoryE2eeStore();
    final state = E2eeState(
      user: 'a@x',
      device: 'd',
      deviceKeys: Uint8List.fromList([1, 2]),
      records: {
        const DeviceAddress('b@x', 'e'): Uint8List.fromList([3]),
      },
      pins: {
        const DeviceAddress('b@x', 'e'): Uint8List.fromList([4]),
      },
    );
    await store.save(state);
    final back = (await store.load('a@x', 'd'))!;
    expect(back.deviceKeys, [1, 2]);
    expect(back.records[const DeviceAddress('b@x', 'e')], [3]);
    expect(back.pins[const DeviceAddress('b@x', 'e')], [4]);
    expect(await store.load('a@x', 'other'), isNull);

    state.wipeSecrets();
    expect(state.deviceKeys, isNull);
    expect(state.records, isEmpty);
    expect(state.pins, isNotEmpty, reason: 'pins are public');
    await store.clear();
    expect(await store.load('a@x', 'd'), isNull);
  });
}
