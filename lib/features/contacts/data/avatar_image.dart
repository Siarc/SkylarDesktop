import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;

/// The largest avatar the vCard takes (ejabberd's default vCard limit;
/// skylar-xmpp-core refuses larger photos).
const maxAvatarBytes = 48 * 1024;

/// The picked image could not be read or made small enough.
class AvatarImageException implements Exception {
  const AvatarImageException(this.reason);
  final String reason;
  @override
  String toString() => 'AvatarImageException($reason)';
}

/// Lets the user pick an image file; null when cancelled. file_selector
/// supports macOS, Windows, Linux (and web).
Future<Uint8List?> pickAvatarFile() async {
  const images = XTypeGroup(
    label: 'images',
    extensions: ['jpg', 'jpeg', 'png', 'gif', 'webp', 'bmp'],
    uniformTypeIdentifiers: ['public.image'],
    mimeTypes: ['image/*'],
  );
  final file = await openFile(acceptedTypeGroups: const [images]);
  return file?.readAsBytes();
}

/// Crops [bytes] (any common image format) to a centred square and encodes
/// it as JPEG no larger than [maxBytes], shrinking size and quality as
/// needed. Runs in a background isolate.
Future<Uint8List> prepareAvatar(
  Uint8List bytes, {
  int maxBytes = maxAvatarBytes,
}) => compute(_prepare, (bytes, maxBytes));

Uint8List _prepare((Uint8List, int) args) {
  final (bytes, maxBytes) = args;
  final decoded = img.decodeImage(bytes);
  if (decoded == null) throw const AvatarImageException('not an image');
  final side = decoded.width < decoded.height ? decoded.width : decoded.height;
  final square = img.copyCrop(
    decoded,
    x: (decoded.width - side) ~/ 2,
    y: (decoded.height - side) ~/ 2,
    width: side,
    height: side,
  );
  for (final size in const [256, 192, 128, 96]) {
    final scaled = side > size
        ? img.copyResize(
            square,
            width: size,
            height: size,
            interpolation: img.Interpolation.average,
          )
        : square;
    for (final quality in const [85, 75, 65, 50]) {
      final jpeg = img.encodeJpg(scaled, quality: quality);
      if (jpeg.length <= maxBytes) return jpeg;
    }
  }
  throw const AvatarImageException('too large');
}
