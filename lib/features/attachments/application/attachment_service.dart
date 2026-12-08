import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

import '../../e2ee/domain/e2ee_content.dart';
import '../../xmpp/xmpp_client.dart';
import '../data/attachment_cipher.dart';
import '../data/attachment_http.dart';
import '../domain/attachment.dart';

/// The XMPP side of uploads (XEP-0363): the service and its slots.
abstract interface class UploadSlots {
  Future<UploadService?> uploadService();

  Future<UploadSlot> requestUploadSlot({
    required String filename,
    required int size,
    String? contentType,
  });
}

/// Progress callback: bytes done of [total].
typedef TransferProgress = void Function(int done, int total);

/// Encrypted attachments end to end (docs/E2EE_ATTACHMENTS.md):
///
/// - **Send:** encrypt the file into the cache with a fresh key (Rust,
///   streaming), request a slot under a random name, PUT the ciphertext,
///   and return the [FileContent] to send inside the envelope.
/// - **Receive:** GET the ciphertext (never more than the announced size),
///   check its digest and decrypt it into the cache, then delete the
///   ciphertext.
///
/// The server only ever sees ciphertext, a random file name and the size.
class AttachmentService {
  AttachmentService({
    required this.slots,
    AttachmentHttp? http,
    this.cipher = const RustAttachmentCipher(),
    Future<Directory> Function()? cacheDir,
  }) : http = http ?? AttachmentHttp(),
       _cacheDir = cacheDir ?? _defaultCacheDir;

  final UploadSlots slots;
  final AttachmentHttp http;
  final AttachmentCipher cipher;
  final Future<Directory> Function() _cacheDir;
  final _random = Random.secure();

  static Future<Directory> _defaultCacheDir() async =>
      Directory('${(await getApplicationCacheDirectory()).path}/attachments');

  String _randomName() => List.generate(
    16,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  Future<Directory> _dir(String sub) async {
    final dir = Directory('${(await _cacheDir()).path}/$sub');
    await dir.create(recursive: true);
    return dir;
  }

  /// The server's limit for the encrypted file, or null when it names none.
  /// Throws [AttachmentFailure.noUploadService].
  Future<int?> maxUploadSize() async {
    final UploadService? service;
    try {
      service = await slots.uploadService();
    } on Exception catch (e) {
      throw AttachmentException(
        AttachmentFailure.uploadFailed,
        detail: 'disco: ${e.runtimeType}',
      );
    }
    if (service == null) {
      throw const AttachmentException(AttachmentFailure.noUploadService);
    }
    return service.maxFileSize?.toInt();
  }

  /// Encrypts and uploads [path]. Returns the content to send; [id] and
  /// [sentAt] become its message id and time.
  Future<FileContent> upload({
    required String id,
    required DateTime sentAt,
    required String path,
    required String name,
    String? mime,
    int? width,
    int? height,
    List<int>? thumbnail,
    TransferProgress? onProgress,
    TransferAbort? abort,
  }) async {
    final source = File(path);
    final int size;
    try {
      size = await source.length();
    } on FileSystemException {
      throw const AttachmentException(AttachmentFailure.fileError);
    }
    final max = await maxUploadSize();
    final encryptedSize = encryptedAttachmentSize(size);
    if (max != null && encryptedSize > max) {
      throw AttachmentException(AttachmentFailure.tooLarge, maxSize: max);
    }

    final encrypted = File(
      '${(await _dir('.outgoing')).path}/${_randomName()}',
    );
    try {
      final result = await cipher.encrypt(path, encrypted.path);
      if (result.size != size) {
        throw const AttachmentException(
          AttachmentFailure.fileError,
          detail: 'the file changed while it was read',
        );
      }
      _checkAbort(abort);
      final UploadSlot slot;
      try {
        // A random name: the server learns nothing from it.
        slot = await slots.requestUploadSlot(
          filename: '${_randomName()}.bin',
          size: result.encryptedSize,
          contentType: 'application/octet-stream',
        );
      } on Exception catch (e) {
        throw AttachmentException(
          AttachmentFailure.uploadFailed,
          detail: 'slot: ${e.runtimeType}',
        );
      }
      _checkAbort(abort);
      await http.put(
        Uri.parse(slot.putUrl),
        {for (final h in slot.headers) h.name: h.value},
        encrypted,
        result.encryptedSize,
        onProgress: (sent) => onProgress?.call(sent, result.encryptedSize),
        abort: abort?.future,
      );
      return FileContent(
        id: id,
        sentAt: sentAt,
        url: slot.getUrl,
        key: result.key,
        digest: result.digest,
        size: size,
        name: name,
        mime: mime,
        width: width,
        height: height,
        thumbnail: thumbnail == null || thumbnail.isEmpty
            ? null
            : Uint8List.fromList(thumbnail),
      );
    } finally {
      await _delete(encrypted);
    }
  }

  /// Downloads and decrypts [file] for message [messageId]; returns the
  /// path of the plaintext in the cache.
  Future<String> download(
    FileContent file,
    String messageId, {
    TransferProgress? onProgress,
    TransferAbort? abort,
  }) async {
    final expected = encryptedAttachmentSize(file.size);
    final encrypted = File(
      '${(await _dir('.incoming')).path}/${_randomName()}',
    );
    try {
      final received = await http.get(
        Uri.parse(file.url),
        encrypted,
        maxBytes: expected,
        onProgress: (n) => onProgress?.call(n, expected),
        abort: abort?.future,
      );
      if (received != expected) {
        throw const AttachmentException(
          AttachmentFailure.downloadFailed,
          detail: 'shorter than announced',
        );
      }
      _checkAbort(abort);
      final dir = await _dir(safeName(messageId));
      final out = '${dir.path}/${safeName(file.name)}';
      await cipher.decrypt(encrypted.path, out, file.key, file.digest);
      return out;
    } finally {
      await _delete(encrypted);
    }
  }

  static void _checkAbort(TransferAbort? abort) {
    if (abort?.aborted ?? false) {
      throw const AttachmentException(AttachmentFailure.cancelled);
    }
  }

  static Future<void> _delete(File f) async {
    try {
      if (await f.exists()) await f.delete();
    } on FileSystemException {
      // Best effort: it is ciphertext in the cache.
    }
  }

  /// A file name safe on every desktop file system: the last path
  /// component only, no
  /// control or reserved characters, no leading dots, at most 120 chars.
  static String safeName(String name) {
    // Only the last path component counts.
    final base = name.split(RegExp(r'[/\\]')).last;
    var s = base.replaceAll(RegExp(r'[\x00-\x1f\x7f/\\:*?"<>|]'), '_').trim();
    s = s.replaceFirst(RegExp(r'^\.+'), '');
    if (s.length > 120) {
      final dot = s.lastIndexOf('.');
      final ext = dot > 0 && s.length - dot <= 10 ? s.substring(dot) : '';
      s = s.substring(0, 120 - ext.length) + ext;
    }
    return s.isEmpty ? 'file' : s;
  }
}

/// A cancellation handle for one transfer.
class TransferAbort {
  final _completer = Completer<void>();

  Future<void> get future => _completer.future;
  bool get aborted => _completer.isCompleted;

  void abort() {
    if (!_completer.isCompleted) _completer.complete();
  }
}
