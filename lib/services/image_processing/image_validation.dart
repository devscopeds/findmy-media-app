import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../../models/media_limits.dart';

class ValidatedImageInput {
  const ValidatedImageInput({
    required this.path,
    required this.name,
    required this.bytes,
    required this.requiresExtendedFormat,
  });

  final String path;
  final String name;
  final Uint8List bytes;

  /// True for TIFF / AVIF which are explicitly validated here and passed
  /// through libvips alongside the default JPEG/PNG/WebP/GIF allowlist.
  final bool requiresExtendedFormat;
}

/// Validates input image extensions, byte limits (30 MiB), and magic headers.
class ImageValidator {
  static const int maxInputBytes = maximumOriginalImageBytes;
  static const int maxInputPixels = 40000000;

  static const Set<String> _standardExtensions = {
    '.jpg',
    '.jpeg',
    '.png',
    '.webp',
    '.gif',
  };

  static const Set<String> _extendedExtensions = {'.tif', '.tiff', '.avif'};

  static Future<ValidatedImageInput> validateFile(String filePath) async {
    final ext = p.extension(filePath).toLowerCase();
    final name = p.basename(filePath);
    final isStandard = _standardExtensions.contains(ext);
    final isExtended = _extendedExtensions.contains(ext);

    if (!isStandard && !isExtended) {
      throw const FormatException('Unsupported image extension.');
    }

    final file = File(filePath);
    if (!file.existsSync()) {
      throw const FormatException('Source image file does not exist.');
    }

    final length = await file.length();
    if (length <= 0) {
      throw const FormatException('Source image file is empty.');
    }
    if (length > maxInputBytes) {
      throw const FormatException('Image exceeds the 30 MiB upload limit.');
    }

    final bytes = await file.readAsBytes();
    if (isExtended && !_matchesExtendedMagic(bytes, ext)) {
      throw const FormatException(
        'Invalid or corrupted TIFF/AVIF image header.',
      );
    }

    return ValidatedImageInput(
      path: filePath,
      name: name,
      bytes: bytes,
      requiresExtendedFormat: isExtended,
    );
  }

  static bool _matchesExtendedMagic(Uint8List bytes, String ext) {
    if (bytes.length < 12) return false;
    if (ext == '.tif' || ext == '.tiff') {
      final le =
          bytes[0] == 0x49 &&
          bytes[1] == 0x49 &&
          bytes[2] == 0x2A &&
          bytes[3] == 0x00;
      final be =
          bytes[0] == 0x4D &&
          bytes[1] == 0x4D &&
          bytes[2] == 0x00 &&
          bytes[3] == 0x2A;
      return le || be;
    }
    if (ext == '.avif') {
      // ISO BMFF 'ftyp' box at bytes 4..7 with 'avif' or 'avis' brand.
      final isFtyp =
          bytes[4] == 0x66 &&
          bytes[5] == 0x74 &&
          bytes[6] == 0x79 &&
          bytes[7] == 0x70;
      if (!isFtyp) return false;
      final brand = String.fromCharCodes(bytes.sublist(8, 12));
      return brand == 'avif' || brand == 'avis' || brand == 'mif1';
    }
    return false;
  }
}
