// Fakes for attachment tests: an in-memory HTTP upload service, upload
// slots, and a stand-in cipher that needs no native library.
import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:skylar_desktop/features/attachments/application/attachment_service.dart';
import 'package:skylar_desktop/features/attachments/data/attachment_cipher.dart';
import 'package:skylar_desktop/features/attachments/domain/attachment.dart';
import 'package:skylar_desktop/features/xmpp/xmpp_client.dart';

/// The HTTP upload service: PUT stores, GET serves.
class FakeUploadServer {
  final objects = <String, Uint8List>{};
  final putHeaders = <String, Map<String, String>>{};

  /// Status for the next PUTs (then 201).
  final putFailures = <int>[];

  int puts = 0;
  int gets = 0;

  late final http.Client client = MockClient.streaming((request, body) async {
    final url = request.url.toString();
    switch (request.method) {
      case 'PUT':
        puts++;
        final bytes = await body.fold<List<int>>([], (a, b) => a..addAll(b));
        if (putFailures.isNotEmpty) {
          return http.StreamedResponse(
            const Stream.empty(),
            putFailures.removeAt(0),
          );
        }
        objects[url] = Uint8List.fromList(bytes);
        putHeaders[url] = request.headers;
        return http.StreamedResponse(const Stream.empty(), 201);
      case 'GET':
        gets++;
        final data = objects[url];
        if (data == null) {
          return http.StreamedResponse(const Stream.empty(), 404);
        }
        // In pieces, as a network delivers it.
        return http.StreamedResponse(
          Stream.fromIterable([
            for (var i = 0; i < data.length; i += 4096)
              data.sublist(i, min(i + 4096, data.length)),
          ]),
          200,
          contentLength: data.length,
        );
    }
    return http.StreamedResponse(const Stream.empty(), 405);
  });
}

/// Upload slots from a fake XMPP server.
class FakeUploadSlots implements UploadSlots {
  FakeUploadSlots({
    this.maxFileSize = 100 * 1024 * 1024,
    this.available = true,
  });

  int? maxFileSize;
  bool available;
  final requests = <({String filename, int size, String? contentType})>[];
  int _n = 0;

  @override
  Future<UploadService?> uploadService() async => available
      ? UploadService(
          jid: 'upload.localhost',
          maxFileSize: maxFileSize == null ? null : BigInt.from(maxFileSize!),
        )
      : null;

  @override
  Future<UploadSlot> requestUploadSlot({
    required String filename,
    required int size,
    String? contentType,
  }) async {
    requests.add((filename: filename, size: size, contentType: contentType));
    final url = 'http://upload.test/slot${++_n}/$filename';
    return UploadSlot(
      putUrl: url,
      headers: const [UploadHeader(name: 'x-slot', value: 'token')],
      getUrl: url,
    );
  }
}

/// A stand-in for the Rust cipher with the same sizes and checks: XOR
/// "encryption" padded to the real encrypted size, SHA-256 digest.
class FakeAttachmentCipher implements AttachmentCipher {
  static const _pad = 0x5a;

  @override
  Future<EncryptedFile> encrypt(String input, String output) async {
    final plain = await File(input).readAsBytes();
    final out = Uint8List(encryptedAttachmentSize(plain.length));
    ByteData.sublistView(out).setUint64(0, plain.length);
    for (var i = 0; i < plain.length; i++) {
      out[24 + i] = plain[i] ^ _pad;
    }
    await File(output).writeAsBytes(out);
    return EncryptedFile(
      key: Uint8List(32)..fillRange(0, 32, 7),
      digest: Uint8List.fromList(sha256.convert(out).bytes),
      size: plain.length,
      encryptedSize: out.length,
    );
  }

  @override
  Future<void> decrypt(
    String input,
    String output,
    Uint8List key,
    Uint8List digest,
  ) async {
    final data = await File(input).readAsBytes();
    final actual = sha256.convert(data).bytes;
    for (var i = 0; i < 32; i++) {
      if (actual[i] != digest[i]) {
        throw const AttachmentException(AttachmentFailure.digestMismatch);
      }
    }
    final size = ByteData.sublistView(data).getUint64(0);
    await File(output)
        .writeAsBytes([for (var i = 0; i < size; i++) data[24 + i] ^ _pad]);
  }
}

/// A fresh temporary directory, deleted by [deleteTemp].
Directory makeTemp() => Directory.systemTemp.createTempSync('skylar-att-test');

void deleteTemp(Directory d) {
  if (d.existsSync()) d.deleteSync(recursive: true);
}

Uint8List randomBytes(int n) {
  final r = Random(n);
  return Uint8List.fromList(List.generate(n, (_) => r.nextInt(256)));
}
