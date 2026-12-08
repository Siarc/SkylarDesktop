import 'dart:typed_data';

import '../../../src/rust/api/attachment.dart' as rust;
import '../domain/attachment.dart';

/// A file encrypted for upload.
class EncryptedFile {
  const EncryptedFile({
    required this.key,
    required this.digest,
    required this.size,
    required this.encryptedSize,
  });

  /// File key (32 bytes, secret).
  final Uint8List key;

  /// SHA-256 of the encrypted file (32 bytes).
  final Uint8List digest;

  /// Plaintext size.
  final int size;
  final int encryptedSize;
}

/// Encrypts and decrypts attachment files path to path (the Rust core,
/// streaming; docs/E2EE_ATTACHMENTS.md). Tests substitute a fake.
abstract interface class AttachmentCipher {
  /// Encrypts [input] into [output] under a new random key.
  Future<EncryptedFile> encrypt(String input, String output);

  /// Decrypts [input] into [output] after checking [digest] and every
  /// chunk. Throws [AttachmentException] ([AttachmentFailure.digestMismatch],
  /// [AttachmentFailure.corrupt], [AttachmentFailure.fileError]); [output]
  /// exists only on success.
  Future<void> decrypt(
    String input,
    String output,
    Uint8List key,
    Uint8List digest,
  );
}

/// Size of the encrypted file for [size] plaintext bytes: the 24-byte
/// header plus a 16-byte tag per 64 KiB chunk (at least one chunk).
int encryptedAttachmentSize(int size) {
  const chunk = 65536;
  final chunks = size == 0 ? 1 : (size + chunk - 1) ~/ chunk;
  return 24 + size + 16 * chunks;
}

class RustAttachmentCipher implements AttachmentCipher {
  const RustAttachmentCipher();

  static AttachmentException _map(rust.AttachmentError e) =>
      AttachmentException(switch (e.kind) {
        rust.AttachmentErrorKind.digestMismatch =>
          AttachmentFailure.digestMismatch,
        rust.AttachmentErrorKind.corrupt => AttachmentFailure.corrupt,
        rust.AttachmentErrorKind.invalidInput => AttachmentFailure.corrupt,
        rust.AttachmentErrorKind.io => AttachmentFailure.fileError,
        rust.AttachmentErrorKind.internal => AttachmentFailure.fileError,
      }, detail: e.reason);

  @override
  Future<EncryptedFile> encrypt(String input, String output) async {
    try {
      final r = await rust.encryptAttachmentFile(input: input, output: output);
      return EncryptedFile(
        key: Uint8List.fromList(r.key),
        digest: Uint8List.fromList(r.digest),
        size: r.size.toInt(),
        encryptedSize: r.encryptedSize.toInt(),
      );
    } on rust.AttachmentError catch (e) {
      throw _map(e);
    }
  }

  @override
  Future<void> decrypt(
    String input,
    String output,
    Uint8List key,
    Uint8List digest,
  ) async {
    try {
      await rust.decryptAttachmentFile(
        input: input,
        output: output,
        key: key,
        digest: digest,
      );
    } on rust.AttachmentError catch (e) {
      throw _map(e);
    }
  }
}
