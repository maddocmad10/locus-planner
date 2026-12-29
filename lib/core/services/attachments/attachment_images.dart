import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'attachment_types.dart';

/// Result of decoding and normalising an image in a worker isolate.
class ProcessedImage {
  const ProcessedImage({
    this.bytes,
    this.thumbnail,
    this.width,
    this.height,
    this.error,
  });

  final Uint8List? bytes;
  final Uint8List? thumbnail;
  final int? width;
  final int? height;
  final String? error;

  bool get isSuccess => error == null && bytes != null;
}

/// Decodes, orients, downscales and re-encodes an image off the UI isolate.
///
/// Derived images have embedded metadata explicitly removed. With
/// [keepOriginal] the original bytes are stored instead, but the thumbnail is
/// still regenerated and the pixel limit still applies.
Future<ProcessedImage> processImageBytes(
  Uint8List original, {
  required bool keepOriginal,
}) {
  return Isolate.run(() => _process(original, keepOriginal));
}

/// Check the frame budget without multiplying untrusted dimensions.
bool fitsImageBudget(int width, int height, int frames) =>
    width > 0 &&
    height > 0 &&
    frames >= 0 &&
    width <= AttachmentRules.maxImagePixels ~/ height ~/ max(1, frames);

ProcessedImage _process(Uint8List original, bool keepOriginal) {
  final decoder = img.findDecoderForData(original);
  final info = decoder?.startDecode(original);
  if (info == null || decoder == null) {
    return const ProcessedImage(error: 'This file is not a readable image.');
  }
  if (!fitsImageBudget(info.width, info.height, info.numFrames)) {
    return const ProcessedImage(
      error: 'This image is too large to process safely.',
    );
  }
  final decoded = decoder.decodeFrame(0);
  if (decoded == null) {
    return const ProcessedImage(error: 'This file is not a readable image.');
  }
  if (decoded.width * decoded.height > AttachmentRules.maxImagePixels) {
    return const ProcessedImage(
      error: 'This image is too large to process safely.',
    );
  }

  final oriented = img.bakeOrientation(decoded)
    ..exif = img.ExifData()
    ..textData = null
    ..iccProfile = null;
  final thumb = _resizeLongEdge(oriented, AttachmentRules.thumbnailEdge);
  final thumbBytes = _encode(thumb, AttachmentRules.thumbnailQuality);

  if (keepOriginal) {
    return ProcessedImage(
      bytes: original,
      thumbnail: thumbBytes,
      width: oriented.width,
      height: oriented.height,
    );
  }

  final resized = _resizeLongEdge(oriented, AttachmentRules.maxLongEdge);
  return ProcessedImage(
    bytes: _encode(resized, AttachmentRules.jpegQuality),
    thumbnail: thumbBytes,
    width: resized.width,
    height: resized.height,
  );
}

img.Image _resizeLongEdge(img.Image source, int maxEdge) {
  final longest = max(source.width, source.height);
  if (longest <= maxEdge) return source;
  if (source.width >= source.height) {
    return img.copyResize(
      source,
      width: maxEdge,
      interpolation: img.Interpolation.average,
    );
  }
  return img.copyResize(
    source,
    height: maxEdge,
    interpolation: img.Interpolation.average,
  );
}

Uint8List _encode(img.Image image, int quality) {
  // Preserve transparency as PNG; everything else becomes a compact JPEG with
  // no metadata.
  if (image.hasAlpha) return Uint8List.fromList(img.encodePng(image));
  return Uint8List.fromList(img.encodeJpg(image, quality: quality));
}
