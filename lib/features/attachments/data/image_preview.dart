import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../../e2ee/domain/e2ee_content.dart';

/// An image's dimensions and a small PNG preview for the envelope.
class ImagePreview {
  const ImagePreview({required this.width, required this.height, this.png});

  final int width;
  final int height;

  /// At most [FileContent.maxThumbnailBytes]; null when it would be larger.
  final Uint8List? png;
}

/// Reads an image's size and draws a preview at most [side] pixels on its
/// longer edge, with the platform's decoders. Null when [path] is not an
/// image Flutter can decode, or larger than [maxBytes].
Future<ImagePreview?> readImagePreview(
  String path, {
  int side = 40,
  int maxBytes = 40 * 1024 * 1024,
}) async {
  try {
    final file = File(path);
    if (await file.length() > maxBytes) return null;
    final buffer = await ui.ImmutableBuffer.fromUint8List(
      await file.readAsBytes(),
    );
    final descriptor = await ui.ImageDescriptor.encoded(buffer);
    final width = descriptor.width, height = descriptor.height;
    final scale = side / (width > height ? width : height);
    final codec = await descriptor.instantiateCodec(
      targetWidth: scale < 1 ? (width * scale).round().clamp(1, side) : width,
      targetHeight: scale < 1
          ? (height * scale).round().clamp(1, side)
          : height,
    );
    final frame = await codec.getNextFrame();
    final data = await frame.image.toByteData(format: ui.ImageByteFormat.png);
    frame.image.dispose();
    codec.dispose();
    descriptor.dispose();
    buffer.dispose();
    final png = data?.buffer.asUint8List();
    return ImagePreview(
      width: width,
      height: height,
      png: png != null && png.length <= FileContent.maxThumbnailBytes
          ? png
          : null,
    );
  } catch (_) {
    return null;
  }
}
