import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';

import '../core/storage/storage_service.dart';
import '../core/storage/workspace_manager.dart';
import 'image_processing/native_image_processor.dart';

typedef ZipVariant = ({String name, String path, int bytes, String sha256});

class ZipPackageResult {
  const ZipPackageResult({
    required this.zipPath,
    required this.sha256Digest,
    required this.sizeBytes,
  });

  final String zipPath;
  final String sha256Digest;
  final int sizeBytes;
}

/// Packages processed job variants and manifest.json into upload.zip.
class ZipService {
  const ZipService({required this.workspace, required this.storage});

  final WorkspaceManager workspace;
  final StorageService storage;

  static const maxImages = 1000;
  static const maxArchiveBytes = 94 * 1024 * 1024;

  Future<ZipPackageResult> packageJob({
    required String jobId,
    required Map<String, ProcessedImageBundle> allocatedImages,
  }) => packageFiles(
    jobId: jobId,
    allocatedImages: {
      for (final entry in allocatedImages.entries)
        entry.key: [
          for (final variant in entry.value.variants)
            (
              name: variant.name,
              path:
                  '${entry.value.outputFolder}${Platform.pathSeparator}${variant.name}',
              bytes: variant.bytes,
              sha256: variant.sha256,
            ),
        ],
    },
  );

  Future<ZipPackageResult> packageFiles({
    required String jobId,
    required Map<String, List<ZipVariant>> allocatedImages,
  }) async {
    final jobName = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');
    final mediaId = RegExp(
      r'^media_(?:[a-f0-9]{32}|[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})$',
    );
    if (!jobName.hasMatch(jobId) ||
        allocatedImages.isEmpty ||
        allocatedImages.length > maxImages ||
        !allocatedImages.keys.every(mediaId.hasMatch)) {
      throw const FormatException('Invalid media batch allocation.');
    }

    final entries = <String, Map<String, Object>>{};
    final archive = Archive();
    final ids = allocatedImages.keys.toList()..sort();
    const limits = {
      'banner.webp': NativeImageProcessor.bannerMaxBytes,
      'thumbnail.webp': NativeImageProcessor.thumbnailMaxBytes,
    };
    for (final id in ids) {
      final variants = allocatedImages[id]!;
      if (variants.length != limits.length ||
          !variants
              .map((variant) => variant.name)
              .toSet()
              .containsAll(limits.keys)) {
        throw const FormatException('The image needs both required variants.');
      }
      for (final variant in variants) {
        final limit = limits[variant.name]!;
        if (variant.bytes < 20 || variant.bytes > limit) {
          throw const FormatException('A variant exceeds the receiver limits.');
        }
        final file = File(variant.path);
        final handle = await file.open();
        final List<int> bytes;
        try {
          bytes = await handle.read(limit + 1);
        } finally {
          await handle.close();
        }
        final digest = storage.sha256Bytes(bytes);
        if (bytes.length != variant.bytes || digest != variant.sha256) {
          throw const FormatException(
            'A local variant no longer matches SQLite metadata.',
          );
        }
        final name = '$id/${variant.name}';
        entries[name] = {'bytes': bytes.length, 'sha256': digest};
        archive.addFile(
          ArchiveFile(name, bytes.length, bytes)..lastModTime = 315532800,
        );
      }
    }

    final manifest = utf8.encode(jsonEncode({'version': 1, 'files': entries}));
    archive.addFile(
      ArchiveFile('manifest.json', manifest.length, manifest)
        ..lastModTime = 315532800,
    );
    final zip = ZipEncoder().encode(archive, level: 0);
    if (zip.length > maxArchiveBytes) {
      throw const FormatException(
        'The upload archive exceeds the receiver limit.',
      );
    }
    final digest = storage.sha256Bytes(zip);
    final zipPath = workspace.uploadZipPath(jobId);
    await storage.writeBytesAtomic(zipPath, zip);
    return ZipPackageResult(
      zipPath: zipPath,
      sha256Digest: digest,
      sizeBytes: zip.length,
    );
  }
}
