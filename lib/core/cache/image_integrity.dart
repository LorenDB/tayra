import 'dart:io';
import 'dart:typed_data';

/// Structural integrity validation for cached image files (JPEG, PNG, WebP, GIF).
///
/// Native image decoders (Skia / Android libjpeg) silently decode truncated or
/// partially-overwritten JPEGs by filling missing scanlines with flat gray and
/// rendering corrupted MCU blocks without throwing an error. Validating file
/// structure before caching and before serving from disk prevents corrupted
/// cover art from entering or remaining in the local cache.
bool isValidImageBytes(Uint8List bytes) {
  if (bytes.length < 12) return false;

  if (bytes[0] == 0xFF && bytes[1] == 0xD8) {
    return _isValidJpeg(bytes);
  }
  if (_matchesPngSignature(bytes)) {
    return _isValidPng(bytes);
  }
  if (_matchesWebpHeader(bytes)) {
    return _isValidWebp(bytes);
  }
  if (_matchesGifHeader(bytes)) {
    return _isValidGif(bytes);
  }
  return false;
}

/// Read [file] and verify it contains a complete, structurally valid image.
Future<bool> isValidImageFile(File file) async {
  try {
    if (!await file.exists()) return false;
    final length = await file.length();
    if (length < 12) return false;
    final bytes = await file.readAsBytes();
    return isValidImageBytes(bytes);
  } catch (_) {
    return false;
  }
}

// ── JPEG ────────────────────────────────────────────────────────────────

bool _isValidJpeg(Uint8List bytes) {
  final len = bytes.length;
  if (len < 16) return false;
  if (bytes[0] != 0xFF || bytes[1] != 0xD8) return false;

  var offset = 2;
  var sawSof = false;
  var sawSos = false;

  while (offset < len) {
    if (bytes[offset] != 0xFF) return false;
    // Skip any 0xFF fill bytes preceding a marker (ITU-T T.81 B.1.1.2).
    while (offset < len && bytes[offset] == 0xFF) {
      offset++;
    }
    if (offset >= len) return false;

    final marker = bytes[offset++];

    // EOI — End of Image.
    if (marker == 0xD9) {
      return sawSof && sawSos;
    }

    // Nested SOI outside APP segments indicates a corrupted/merged file.
    if (marker == 0xD8) return false;

    // Standalone markers without a length field: TEM (0x01), RST0..RST7.
    if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
      continue;
    }

    // Marker segment with 2-byte big-endian length (includes the 2 length bytes).
    if (offset + 2 > len) return false;
    final segLen = (bytes[offset] << 8) | bytes[offset + 1];
    if (segLen < 2 || offset + segLen > len) return false;

    // SOF0..SOF15 (excluding DHT 0xC4, JPG 0xC8, DAC 0xCC).
    if (marker >= 0xC0 &&
        marker <= 0xCF &&
        marker != 0xC4 &&
        marker != 0xC8 &&
        marker != 0xCC) {
      if (segLen < 8) return false;
      final width = (bytes[offset + 5] << 8) | bytes[offset + 6];
      if (width == 0) return false;
      sawSof = true;
    }

    offset += segLen;

    // SOS — Start of Scan: skip entropy-coded data until the next real marker.
    if (marker == 0xDA) {
      sawSos = true;
      while (offset < len) {
        if (bytes[offset] != 0xFF) {
          offset++;
          continue;
        }
        final ffStart = offset;
        while (offset < len && bytes[offset] == 0xFF) {
          offset++;
        }
        if (offset >= len) {
          // Truncated immediately after 0xFF inside scan data.
          return false;
        }
        final next = bytes[offset];
        if (next == 0x00) {
          // Byte-stuffed literal 0xFF inside entropy stream.
          offset++;
          continue;
        }
        if (next >= 0xD0 && next <= 0xD7) {
          // Restart marker RST0..RST7 inside entropy stream.
          offset++;
          continue;
        }
        // Encountered next marker (e.g. EOI or subsequent progressive scan).
        offset = ffStart;
        break;
      }
    }
  }

  // Reached EOF without EOI (0xFF 0xD9) — truncated JPEG.
  return false;
}

// ── PNG ─────────────────────────────────────────────────────────────────

const _pngSignature = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

bool _matchesPngSignature(Uint8List bytes) {
  if (bytes.length < 8) return false;
  for (var i = 0; i < 8; i++) {
    if (bytes[i] != _pngSignature[i]) return false;
  }
  return true;
}

bool _isValidPng(Uint8List bytes) {
  final len = bytes.length;
  var offset = 8;
  var isFirstChunk = true;

  while (offset + 12 <= len) {
    final chunkLen =
        (bytes[offset] << 24) |
        (bytes[offset + 1] << 16) |
        (bytes[offset + 2] << 8) |
        bytes[offset + 3];
    // PNG chunk lengths are unsigned 31-bit values (MSB must be 0).
    if (chunkLen < 0 || chunkLen > 0x7FFFFFFF) return false;
    final nextOffset = offset + 12 + chunkLen;
    if (nextOffset > len) return false;

    final t0 = bytes[offset + 4];
    final t1 = bytes[offset + 5];
    final t2 = bytes[offset + 6];
    final t3 = bytes[offset + 7];

    if (isFirstChunk) {
      // First chunk must be IHDR (length 13).
      if (t0 != 0x49 ||
          t1 != 0x48 ||
          t2 != 0x44 ||
          t3 != 0x52 ||
          chunkLen != 13) {
        return false;
      }
      isFirstChunk = false;
    }

    // IEND terminates the PNG stream.
    if (t0 == 0x49 && t1 == 0x45 && t2 == 0x4E && t3 == 0x44) {
      return chunkLen == 0;
    }

    offset = nextOffset;
  }

  return false;
}

// ── WebP ────────────────────────────────────────────────────────────────

bool _matchesWebpHeader(Uint8List bytes) {
  if (bytes.length < 16) return false;
  return bytes[0] == 0x52 && // R
      bytes[1] == 0x49 && // I
      bytes[2] == 0x46 && // F
      bytes[3] == 0x46 && // F
      bytes[8] == 0x57 && // W
      bytes[9] == 0x45 && // E
      bytes[10] == 0x42 && // B
      bytes[11] == 0x50; // P
}

bool _isValidWebp(Uint8List bytes) {
  if (bytes.length < 20) return false;
  final riffSize =
      bytes[4] | (bytes[5] << 8) | (bytes[6] << 16) | (bytes[7] << 24);
  if (riffSize < 12) return false;
  // Total declared RIFF payload must be present in the file.
  if (bytes.length < 8 + riffSize) return false;

  // First sub-chunk must be VP8, VP8L, or VP8X.
  final isVp8Prefix =
      bytes[12] == 0x56 && bytes[13] == 0x50 && bytes[14] == 0x38;
  final fourth = bytes[15];
  return isVp8Prefix && (fourth == 0x20 || fourth == 0x4C || fourth == 0x58);
}

// ── GIF ─────────────────────────────────────────────────────────────────

bool _matchesGifHeader(Uint8List bytes) {
  if (bytes.length < 14) return false;
  return bytes[0] == 0x47 && // G
      bytes[1] == 0x49 && // I
      bytes[2] == 0x46 && // F
      bytes[3] == 0x38 && // 8
      (bytes[4] == 0x37 || bytes[4] == 0x39) && // 7 or 9
      bytes[5] == 0x61; // a
}

bool _isValidGif(Uint8List bytes) {
  var end = bytes.length - 1;
  while (end > 6 && bytes[end] == 0x00) {
    end--;
  }
  return bytes[end] == 0x3B;
}
