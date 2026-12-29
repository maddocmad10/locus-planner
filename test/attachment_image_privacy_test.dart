import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:locus_planner/core/services/attachments/attachment_images.dart';

void main() {
  test(
    'image budget checks cumulative frames and dimensions before decoding',
    () {
      expect(fitsImageBudget(5000, 5000, 2), isTrue);
      expect(fitsImageBudget(5000, 5000, 3), isFalse);
      expect(fitsImageBudget(0, 5000, 1), isFalse);
      expect(fitsImageBudget(0x7fffffff, 0x7fffffff, 4), isFalse);
    },
  );
  test('derived transparent PNGs discard text but keep alpha', () async {
    final sample = img.Image(width: 32, height: 32, numChannels: 4)
      ..textData = {'Location': 'synthetic'};
    final input = img.encodePng(sample);
    expect(img.decodePng(input)!.textData?['Location'], 'synthetic');
    final processed = await processImageBytes(input, keepOriginal: false);
    for (final bytes in [processed.bytes!, processed.thumbnail!]) {
      final image = img.decodePng(bytes)!;
      expect(image.hasAlpha, isTrue);
      expect(image.textData?['Location'], isNull);
    }
  });
  for (final size in [64, 2100]) {
    for (final keep in [false, true]) {
      test('synthetic GPS JPEG width $size, keepOriginal $keep', () async {
        final sample = img.Image(width: size, height: 32);
        sample.exif.imageIfd.make = 'Synthetic test';
        sample.exif.gpsIfd.setGpsLocation(latitude: 1.25, longitude: 2.50);
        final input = img.encodeJpg(sample);
        expect(img.decodeJpg(input)!.exif.gpsIfd.hasGPSLatitude, isTrue);
        final processed = await processImageBytes(input, keepOriginal: keep);
        expect(processed.isSuccess, isTrue);
        final output = img.decodeJpg(processed.bytes!)!;
        final preview = img.decodeJpg(processed.thumbnail!)!;
        expect(
          [
            output.exif.gpsIfd.hasGPSLatitude,
            preview.exif.gpsIfd.hasGPSLatitude,
          ],
          [keep, false],
        );
      });
    }
  }
}
