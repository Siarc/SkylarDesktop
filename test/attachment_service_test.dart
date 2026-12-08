// AttachmentService with fakes: slots, the PUT, the content it returns,
// downloads, size limits and a digest mismatch. No native library needed.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:skylar_desktop/features/attachments/application/attachment_service.dart';
import 'package:skylar_desktop/features/attachments/data/attachment_cipher.dart';
import 'package:skylar_desktop/features/attachments/data/attachment_http.dart';
import 'package:skylar_desktop/features/attachments/domain/attachment.dart';
import 'package:skylar_desktop/features/e2ee/domain/e2ee_content.dart';

import 'support/attachment_fakes.dart';

void main() {
  late Directory temp;
  late FakeUploadServer server;
  late FakeUploadSlots slots;
  late AttachmentService service;

  setUp(() {
    temp = makeTemp();
    server = FakeUploadServer();
    slots = FakeUploadSlots();
    service = AttachmentService(
      slots: slots,
      http: AttachmentHttp(server.client),
      cipher: FakeAttachmentCipher(),
      cacheDir: () async => Directory('${temp.path}/cache'),
    );
  });
  tearDown(() => deleteTemp(temp));

  File source(String name, int size) =>
      File('${temp.path}/$name')..writeAsBytesSync(randomBytes(size));

  Future<FileContent> upload(File f, {List<int>? progress}) => service.upload(
    id: 'm1',
    sentAt: DateTime.utc(2026, 12, 8),
    path: f.path,
    name: 'photo.png',
    mime: 'image/png',
    width: 640,
    height: 480,
    thumbnail: [1, 2, 3],
    onProgress: (done, total) => progress?.add(done),
  );

  test('upload: a random slot name, ciphertext PUT, content to send', () async {
    final f = source('photo.png', 150000);
    final progress = <int>[];
    final content = await upload(f, progress: progress);

    final request = slots.requests.single;
    expect(request.filename, matches(RegExp(r'^[0-9a-f]{32}\.bin$')));
    expect(request.size, encryptedAttachmentSize(150000));
    expect(request.contentType, 'application/octet-stream');

    final stored = server.objects[content.url]!;
    expect(stored.length, encryptedAttachmentSize(150000));
    expect(
      stored.sublist(24, 1024),
      isNot(f.readAsBytesSync().sublist(0, 1000)),
    );
    expect(server.putHeaders[content.url]!['x-slot'], 'token');
    expect(progress.last, stored.length);

    expect(content.id, 'm1');
    expect(content.size, 150000);
    expect(content.name, 'photo.png');
    expect(content.mime, 'image/png');
    expect([content.width, content.height], [640, 480]);
    expect(content.thumbnail, [1, 2, 3]);
    expect(content.key, hasLength(32));
    expect(content.digest, hasLength(32));

    // The encrypted copy in the cache is gone.
    final leftovers = Directory('${temp.path}/cache/.outgoing').listSync();
    expect(leftovers, isEmpty);
  });

  test('over the server limit: tooLarge with the limit, no slot', () async {
    slots.maxFileSize = 1000;
    final f = source('big.bin', 1000);
    await expectLater(
      upload(f),
      throwsA(
        isA<AttachmentException>()
            .having((e) => e.failure, 'failure', AttachmentFailure.tooLarge)
            .having((e) => e.maxSize, 'maxSize', 1000),
      ),
    );
    expect(slots.requests, isEmpty);
    expect(server.puts, 0);
  });

  test('no upload service', () async {
    slots.available = false;
    await expectLater(
      upload(source('a.bin', 10)),
      throwsA(
        isA<AttachmentException>().having(
          (e) => e.failure,
          'failure',
          AttachmentFailure.noUploadService,
        ),
      ),
    );
  });

  test('a failed PUT is uploadFailed', () async {
    server.putFailures.add(500);
    await expectLater(
      upload(source('a.bin', 10)),
      throwsA(
        isA<AttachmentException>().having(
          (e) => e.failure,
          'failure',
          AttachmentFailure.uploadFailed,
        ),
      ),
    );
  });

  test('a missing source file is a file error', () async {
    await expectLater(
      upload(File('${temp.path}/nope')),
      throwsA(
        isA<AttachmentException>().having(
          (e) => e.failure,
          'failure',
          AttachmentFailure.fileError,
        ),
      ),
    );
  });

  test('cancelled before the upload', () async {
    final abort = TransferAbort()..abort();
    await expectLater(
      service.upload(
        id: 'm1',
        sentAt: DateTime.utc(2026),
        path: source('a.bin', 10).path,
        name: 'a.bin',
        abort: abort,
      ),
      throwsA(
        isA<AttachmentException>().having(
          (e) => e.failure,
          'failure',
          AttachmentFailure.cancelled,
        ),
      ),
    );
    expect(server.puts, 0);
  });

  test('download: checks and decrypts into the cache', () async {
    final f = source('photo.png', 70000);
    final content = await upload(f);
    final progress = <int>[];
    final path = await service.download(
      content,
      'm1',
      onProgress: (done, _) => progress.add(done),
    );
    expect(path, '${temp.path}/cache/m1/photo.png');
    expect(File(path).readAsBytesSync(), f.readAsBytesSync());
    expect(progress.last, encryptedAttachmentSize(70000));
    expect(Directory('${temp.path}/cache/.incoming').listSync(), isEmpty);
  });

  test('download: a swapped file is a digest mismatch, nothing kept', () async {
    final content = await upload(source('photo.png', 5000));
    final stored = server.objects[content.url]!;
    stored[100] ^= 1;
    await expectLater(
      service.download(content, 'm1'),
      throwsA(
        isA<AttachmentException>().having(
          (e) => e.failure,
          'failure',
          AttachmentFailure.digestMismatch,
        ),
      ),
    );
    expect(File('${temp.path}/cache/m1/photo.png').existsSync(), isFalse);
    expect(Directory('${temp.path}/cache/.incoming').listSync(), isEmpty);
  });

  test('download: more or fewer bytes than announced fail', () async {
    final content = await upload(source('photo.png', 5000));
    final url = content.url;
    final good = server.objects[url]!;
    server.objects[url] = Uint8List.fromList([...good, 0]);
    await expectLater(
      service.download(content, 'm1'),
      throwsA(
        isA<AttachmentException>().having(
          (e) => e.failure,
          'failure',
          AttachmentFailure.downloadFailed,
        ),
      ),
    );
    server.objects[url] = good.sublist(0, good.length - 1);
    await expectLater(
      service.download(content, 'm1'),
      throwsA(
        isA<AttachmentException>().having(
          (e) => e.failure,
          'failure',
          AttachmentFailure.downloadFailed,
        ),
      ),
    );
  });

  test('download: HTTP 404 fails', () async {
    final content = await upload(source('photo.png', 10));
    server.objects.clear();
    await expectLater(
      service.download(content, 'm1'),
      throwsA(isA<AttachmentException>()),
    );
  });

  test('safe file names', () {
    expect(AttachmentService.safeName('../../etc/passwd'), 'passwd');
    expect(AttachmentService.safeName('a\\b:c*?.txt'), 'b_c__.txt');
    expect(AttachmentService.safeName('..'), 'file');
    expect(AttachmentService.safeName('...'), 'file');
    expect(AttachmentService.safeName('x' * 300 + '.pdf').length, 120);
    expect(AttachmentService.safeName('x' * 300 + '.pdf'), endsWith('.pdf'));
  });

  test('encrypted size matches the format', () {
    expect(encryptedAttachmentSize(0), 40);
    expect(encryptedAttachmentSize(65536), 24 + 65536 + 16);
    expect(encryptedAttachmentSize(65537), 24 + 65537 + 32);
  });
}
