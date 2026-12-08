import 'dart:typed_data';

import '../../e2ee/domain/e2ee_content.dart';

/// Where a file attached to a message stands on this device.
enum AttachmentState {
  /// Outgoing: being encrypted and uploaded ([Attachment.progress]).
  uploading,

  /// Incoming: on the server, not downloaded yet.
  remote,

  /// Incoming: being downloaded and decrypted ([Attachment.progress]).
  downloading,

  /// The plaintext file is on this device ([Attachment.localPath]).
  ready,

  /// Upload or download failed ([Attachment.failure]); can be retried.
  failed,
}

/// Why an attachment transfer failed.
enum AttachmentFailure {
  /// Larger than the upload service accepts.
  tooLarge,

  /// The server offers no HTTP upload.
  noUploadService,

  /// Requesting a slot or the upload itself failed.
  uploadFailed,

  /// The download failed (network, HTTP error, wrong size).
  downloadFailed,

  /// The downloaded file is not the one the sender announced.
  digestMismatch,

  /// The file did not decrypt (tampered or damaged).
  corrupt,

  /// The source file can't be read, or the result can't be written.
  fileError,

  /// The user cancelled.
  cancelled,

  /// The encrypted message carrying the file could not be sent.
  notSent,
}

/// A file attached to a chat message, with its transfer state.
class Attachment {
  const Attachment({
    required this.name,
    required this.size,
    this.mime,
    this.width,
    this.height,
    this.thumbnail,
    this.content,
    this.localPath,
    this.state = AttachmentState.remote,
    this.progress = 0,
    this.failure,
    this.maxSize,
  });

  /// An incoming file announced in [content].
  factory Attachment.incoming(FileContent content) => Attachment(
    name: content.name,
    size: content.size,
    mime: content.mime,
    width: content.width,
    height: content.height,
    thumbnail: content.thumbnail,
    content: content,
  );

  final String name;

  /// Plaintext size in bytes.
  final int size;
  final String? mime;
  final int? width;
  final int? height;

  /// Small PNG preview (images).
  final Uint8List? thumbnail;

  /// Where the encrypted file is and how to open it: set for incoming
  /// files, and for outgoing ones once uploaded.
  final FileContent? content;

  /// The plaintext on this device: the source file for outgoing ones, the
  /// decrypted copy in the app's cache for incoming ones.
  final String? localPath;
  final AttachmentState state;

  /// 0..1 while uploading or downloading.
  final double progress;
  final AttachmentFailure? failure;

  /// With [AttachmentFailure.tooLarge]: the server's limit in bytes.
  final int? maxSize;

  bool get isImage => mime?.startsWith('image/') ?? false;

  bool get busy =>
      state == AttachmentState.uploading ||
      state == AttachmentState.downloading;

  Attachment copyWith({
    FileContent? content,
    String? localPath,
    AttachmentState? state,
    double? progress,
    AttachmentFailure? failure,
    bool clearFailure = false,
    int? maxSize,
  }) => Attachment(
    name: name,
    size: size,
    mime: mime,
    width: width,
    height: height,
    thumbnail: thumbnail,
    content: content ?? this.content,
    localPath: localPath ?? this.localPath,
    state: state ?? this.state,
    progress: progress ?? this.progress,
    failure: clearFailure ? null : failure ?? this.failure,
    maxSize: maxSize ?? this.maxSize,
  );
}

/// A transfer failed with [failure].
class AttachmentException implements Exception {
  const AttachmentException(this.failure, {this.maxSize, this.detail});

  final AttachmentFailure failure;
  final int? maxSize;

  /// Extra information for the log (never keys or content).
  final String? detail;

  @override
  String toString() =>
      'AttachmentException(${failure.name}${detail == null ? '' : ': $detail'})';
}

/// MIME type from a file name's extension (the common ones), or null.
String? mimeFromName(String name) {
  final dot = name.lastIndexOf('.');
  if (dot < 0) return null;
  return const {
    'png': 'image/png',
    'jpg': 'image/jpeg',
    'jpeg': 'image/jpeg',
    'gif': 'image/gif',
    'webp': 'image/webp',
    'bmp': 'image/bmp',
    'heic': 'image/heic',
    'pdf': 'application/pdf',
    'txt': 'text/plain',
    'zip': 'application/zip',
    'mp4': 'video/mp4',
    'mov': 'video/quicktime',
    'mp3': 'audio/mpeg',
    'm4a': 'audio/mp4',
    'doc': 'application/msword',
    'docx': 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
    'xlsx': 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
  }[name.substring(dot + 1).toLowerCase()];
}

/// Human-readable size: "512 B", "3.4 KB", "12.0 MB".
String formatFileSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var value = bytes / 1024;
  var unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value.toStringAsFixed(1)} ${units[unit]}';
}
