// Attachments in the encrypted chat repository, through the real Rust core
// (envelopes and attachment encryption) with a fake upload server: A sends
// files to B; the server only stores ciphertext; B downloads and decrypts;
// failures show on the message and can be retried. Needs a library cargo
// built in rust/skylar_bridge; skips itself otherwise.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/attachments/application/attachment_service.dart';
import 'package:skylar_desktop/features/attachments/data/attachment_http.dart';
import 'package:skylar_desktop/features/attachments/data/image_preview.dart';
import 'package:skylar_desktop/features/attachments/domain/attachment.dart';
import 'package:skylar_desktop/features/chats/data/xmpp_chat_repository.dart';
import 'package:skylar_desktop/features/chats/domain/models.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_messenger.dart';
import 'package:skylar_desktop/features/e2ee/application/e2ee_service.dart';
import 'package:skylar_desktop/features/e2ee/data/e2ee_store.dart';
import 'package:skylar_desktop/features/e2ee/data/envelope_xml.dart';

import 'support/attachment_fakes.dart';
import 'support/rust_e2ee.dart';
import 'xmpp_chat_e2ee_test.dart' show DeviceTransport, FakeServer, until;

class _Device {
  _Device(this.transport, this.messenger, this.repo);

  final DeviceTransport transport;
  final E2eeMessenger messenger;
  final XmppChatRepository repo;

  Future<List<Message>> messages(String chatId) =>
      repo.watchMessages(chatId).first;

  Future<Message> last(String chatId) async => (await messages(chatId)).last;

  void dispose() {
    repo.dispose();
    messenger.dispose();
  }
}

const alice = 'alice@localhost';
const bob = 'bob@localhost';

Future<void> main() async {
  final skip = await loadRustOrSkipReason();

  group('attachments', skip: skip, () {
    late Directory temp;
    late FakeServer xmpp;
    late FakeKeyDirectory dir;
    late FakeUploadServer upload;
    late FakeUploadSlots slots;
    late _Device a;
    late _Device b;

    Future<_Device> device(String user) async {
      final service = E2eeService(
        ownUser: user,
        ownDevice: 'desk',
        keys: dir,
        store: MemoryE2eeStore(),
        deviceListTtl: Duration.zero,
      );
      await dir.publish(service);
      final transport = DeviceTransport(xmpp, user, 'desk');
      final messenger = E2eeMessenger(transport: transport, service: service);
      final repo = XmppChatRepository(
        transport: transport,
        selfJid: user,
        e2ee: messenger,
        attachments: AttachmentService(
          slots: slots,
          http: AttachmentHttp(upload.client),
          cacheDir: () async => Directory('${temp.path}/$user'),
        ),
        imagePreview: (_) async => ImagePreview(
          width: 4,
          height: 3,
          png: Uint8List.fromList([137, 80, 78, 71]),
        ),
      );
      return _Device(transport, messenger, repo);
    }

    setUp(() async {
      temp = makeTemp();
      xmpp = FakeServer();
      dir = FakeKeyDirectory();
      upload = FakeUploadServer();
      slots = FakeUploadSlots();
      a = await device(alice);
      b = await device(bob);
    });
    tearDown(() {
      a.dispose();
      b.dispose();
      deleteTemp(temp);
    });

    File file(String name, int size) =>
        File('${temp.path}/$name')..writeAsBytesSync(randomBytes(size));

    test('a small image arrives, downloads on its own and decrypts', () async {
      final image = file('cat.png', 40000);
      await a.repo.sendFile(bob, image.path);

      final sent = await a.last(bob);
      expect(sent.attachment!.state, AttachmentState.ready);
      expect(sent.attachment!.content, isNotNull);
      expect(sent.text, 'cat.png');

      // The server holds ciphertext under a random name; the envelope
      // carries the rest.
      final url = upload.objects.keys.single;
      expect(url, isNot(contains('cat')));
      final stored = upload.objects[url]!;
      expect(stored.length, greaterThan(40000));
      expect(
        _contains(stored, image.readAsBytesSync().sublist(0, 32)),
        isFalse,
      );
      final stanza = xmpp.stanzas.first;
      expect(
        stanza.xml,
        startsWith('<skylar-enc xmlns="${EnvelopeXml.namespace}">'),
      );
      expect(stanza.xml, isNot(contains('cat.png')));
      expect(stanza.fallbackBody, EnvelopeXml.fallbackBody);

      await until(
        () async =>
            (await b.messages(alice)).isNotEmpty &&
            (await b.last(alice)).attachment!.state == AttachmentState.ready,
        reason: 'auto download',
      );
      final got = (await b.last(alice)).attachment!;
      expect(got.name, 'cat.png');
      expect(got.mime, 'image/png');
      expect([got.width, got.height], [4, 3]);
      expect(got.thumbnail, [137, 80, 78, 71]);
      expect(File(got.localPath!).readAsBytesSync(), image.readAsBytesSync());
      expect(got.localPath, startsWith('${temp.path}/$bob/'));

      // B's receipt reaches A.
      await until(
        () async => (await a.last(bob)).status == MessageStatus.delivered,
        reason: 'receipt',
      );
      expect(a.transport.plain, isEmpty);
    });

    test('other files download on request, with progress', () async {
      final doc = file('report.pdf', 300000);
      await a.repo.sendFile(bob, doc.path);
      await until(() async => (await b.messages(alice)).isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      var got = (await b.last(alice)).attachment!;
      expect(got.state, AttachmentState.remote);
      expect(upload.gets, 0);

      final states = <AttachmentState>{};
      final sub = b.repo.watchMessages(alice).listen((l) {
        states.add(l.last.attachment!.state);
      });
      await b.repo.downloadAttachment(alice, (await b.last(alice)).id);
      await sub.cancel();
      got = (await b.last(alice)).attachment!;
      expect(got.state, AttachmentState.ready);
      expect(states, contains(AttachmentState.downloading));
      expect(File(got.localPath!).readAsBytesSync(), doc.readAsBytesSync());
    });

    test('a tampered upload shows a digest error and is not saved', () async {
      await a.repo.sendFile(bob, file('notes.txt', 5000).path);
      final url = upload.objects.keys.single;
      upload.objects[url]![200] ^= 1;
      await until(() async => (await b.messages(alice)).isNotEmpty);
      final id = (await b.last(alice)).id;
      await b.repo.downloadAttachment(alice, id);
      final got = (await b.last(alice)).attachment!;
      expect(got.state, AttachmentState.failed);
      expect(got.failure, AttachmentFailure.digestMismatch);
      expect(got.localPath, isNull);
      expect(
        Directory('${temp.path}/$bob/$id').listSync(),
        isEmpty,
        reason: 'no partial plaintext left behind',
      );
    });

    test('too large for the server: failed with the limit', () async {
      slots.maxFileSize = 1000;
      await a.repo.sendFile(bob, file('big.bin', 5000).path);
      final m = await a.last(bob);
      expect(m.status, MessageStatus.failed);
      expect(m.attachment!.failure, AttachmentFailure.tooLarge);
      expect(m.attachment!.maxSize, 1000);
      expect(xmpp.stanzas, isEmpty, reason: 'nothing sent');
    });

    test('a failed upload can be retried', () async {
      upload.putFailures.add(503);
      await a.repo.sendFile(bob, file('retry.bin', 2000).path);
      var m = await a.last(bob);
      expect(m.status, MessageStatus.failed);
      expect(m.attachment!.failure, AttachmentFailure.uploadFailed);
      expect(xmpp.stanzas, isEmpty);

      await a.repo.retryAttachment(bob, m.id);
      m = await a.last(bob);
      expect(m.status, MessageStatus.sending);
      expect(m.attachment!.state, AttachmentState.ready);
      expect(m.error, isNull);
      await until(() async => (await b.messages(alice)).isNotEmpty);
      expect((await b.last(alice)).id, m.id);
    });

    test('the plain-text sign-in refuses files', () async {
      final transport = DeviceTransport(xmpp, 'carol@localhost', 'desk');
      final repo = XmppChatRepository(
        transport: transport,
        selfJid: 'carol@localhost',
      );
      addTearDown(repo.dispose);
      await repo.sendFile(bob, file('x.txt', 10).path);
      final m = (await repo.watchMessages(bob).first).single;
      expect(m.status, MessageStatus.failed);
      expect(m.attachment!.failure, AttachmentFailure.notSent);
      expect(transport.plain, isEmpty);
    });
  });
}

bool _contains(List<int> haystack, List<int> needle) {
  outer:
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) continue outer;
    }
    return true;
  }
  return false;
}
