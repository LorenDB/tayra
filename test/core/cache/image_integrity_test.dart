import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:tayra/core/cache/image_integrity.dart';

/// Build a minimal syntactically valid baseline JPEG with optional extra segments
/// and scan bytes.
Uint8List _buildJpeg({
  List<int> extraSegments = const [],
  List<int> scanBytes = const [0x12, 0x34, 0xFF, 0x00, 0x56, 0xFF, 0xD0, 0x78],
  bool includeEoi = true,
  bool progressive = false,
}) {
  final out = BytesBuilder();
  // SOI
  out.add([0xFF, 0xD8]);
  // Extra segments (e.g. APP1 EXIF)
  out.add(extraSegments);
  // SOF0 (baseline) or SOF2 (progressive): length=11 (0x000B), precision=8,
  // height=100, width=100, components=1, compSpec=(1, 0x11, 0)
  out.add([
    0xFF,
    progressive ? 0xC2 : 0xC0,
    0x00,
    0x0B,
    0x08,
    0x00,
    0x64,
    0x00,
    0x64,
    0x01,
    0x01,
    0x11,
    0x00,
  ]);
  // SOS: length=8, components=1, compSpec=(1, 0), Ss=0, Se=63, AhAl=0
  out.add([0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3F, 0x00]);
  out.add(scanBytes);
  if (progressive) {
    // Second progressive scan after DHT
    out.add([0xFF, 0xC4, 0x00, 0x04, 0x00, 0x00]);
    out.add([0xFF, 0xDA, 0x00, 0x08, 0x01, 0x01, 0x00, 0x01, 0x3F, 0x00]);
    out.add([0xAB, 0xCD, 0xEF]);
  }
  if (includeEoi) {
    out.add([0xFF, 0xD9]);
  }
  return out.toBytes();
}

Uint8List _buildWebp({int? overrideRiffSize}) {
  // Minimal RIFF....WEBPVP8 .... (20 bytes total -> riffSize = 12)
  final body = <int>[
    0x57, 0x45, 0x42, 0x50, // WEBP
    0x56, 0x50, 0x38, 0x20, // VP8
    0x04, 0x00, 0x00, 0x00, // chunk size 4
    0x01, 0x02, 0x03, 0x04, // payload
  ];
  final riffSize = overrideRiffSize ?? body.length;
  final out = BytesBuilder();
  out.add([0x52, 0x49, 0x46, 0x46]); // RIFF
  out.add([
    riffSize & 0xFF,
    (riffSize >> 8) & 0xFF,
    (riffSize >> 16) & 0xFF,
    (riffSize >> 24) & 0xFF,
  ]);
  out.add(body);
  return out.toBytes();
}

void main() {
  group('isValidImageBytes — JPEG', () {
    test('accepts baseline and progressive synthetic JPEGs', () {
      expect(isValidImageBytes(_buildJpeg()), isTrue);
      expect(isValidImageBytes(_buildJpeg(progressive: true)), isTrue);
    });

    test('ignores embedded SOI/EOI inside APP1 EXIF thumbnail', () {
      // APP1 segment containing an embedded thumbnail FF D8 ... FF D9
      final exifPayload = [
        0x45,
        0x78,
        0x69,
        0x66,
        0xFF,
        0xD8,
        0x01,
        0xFF,
        0xD9,
      ];
      final segLen = exifPayload.length + 2;
      final app1 = [
        0xFF,
        0xE1,
        (segLen >> 8) & 0xFF,
        segLen & 0xFF,
        ...exifPayload,
      ];
      // Valid full image with EXIF thumbnail passes
      expect(isValidImageBytes(_buildJpeg(extraSegments: app1)), isTrue);
      // Truncated main image STILL fails even though APP1 contained FF D9!
      expect(
        isValidImageBytes(_buildJpeg(extraSegments: app1, includeEoi: false)),
        isFalse,
      );
    });

    test('rejects truncated JPEG missing EOI', () {
      final realBytes = _buildJpeg();
      // Truncate to top 25% — the classic gray-bottom corrupted JPEG case.
      final truncated = Uint8List.sublistView(
        realBytes,
        0,
        realBytes.length ~/ 4,
      );
      expect(isValidImageBytes(truncated), isFalse);

      // Truncate just the last 2 bytes (EOI).
      final missingEoi = Uint8List.sublistView(
        realBytes,
        0,
        realBytes.length - 2,
      );
      expect(isValidImageBytes(missingEoi), isFalse);
    });

    test('rejects interleaved / merged JPEG with stray SOI in scan', () {
      final merged = _buildJpeg(
        scanBytes: [0x11, 0x22, 0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10],
        includeEoi: true,
      );
      expect(isValidImageBytes(merged), isFalse);
    });

    test('rejects JPEG truncated right after 0xFF inside scan', () {
      final cutAtFf = _buildJpeg(
        scanBytes: [0x11, 0x22, 0xFF],
        includeEoi: false,
      );
      expect(isValidImageBytes(cutAtFf), isFalse);
    });
  });

  group('isValidImageBytes — PNG, WebP, GIF, garbage', () {
    test('accepts real bundled PNG asset and rejects truncated PNG', () async {
      final file = File('assets/tayra.png');
      expect(await isValidImageFile(file), isTrue);

      final bytes = await file.readAsBytes();
      final truncated = Uint8List.sublistView(bytes, 0, bytes.length - 12);
      expect(isValidImageBytes(truncated), isFalse);
    });

    test('accepts valid WebP and rejects truncated WebP', () {
      expect(isValidImageBytes(_buildWebp()), isTrue);
      // Declared RIFF size larger than actual bytes -> truncated
      expect(isValidImageBytes(_buildWebp(overrideRiffSize: 500)), isFalse);
    });

    test('accepts valid GIF and rejects truncated GIF', () {
      final validGif = Uint8List.fromList([
        0x47, 0x49, 0x46, 0x38, 0x39, 0x61, // GIF89a
        0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00,
        0x3B, // trailer
      ]);
      expect(isValidImageBytes(validGif), isTrue);

      final truncatedGif = Uint8List.sublistView(
        validGif,
        0,
        validGif.length - 1,
      );
      expect(isValidImageBytes(truncatedGif), isFalse);
    });

    test('rejects empty files and HTML error pages', () {
      expect(isValidImageBytes(Uint8List(0)), isFalse);
      expect(
        isValidImageBytes(
          Uint8List.fromList(
            '<html><body>502 Bad Gateway</body></html>'.codeUnits,
          ),
        ),
        isFalse,
      );
    });
  });
}
