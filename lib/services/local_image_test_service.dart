import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:image_transform/image_transform.dart';
import 'package:path/path.dart' as p;

import '../core/storage/workspace_manager.dart';
import '../models/processing_config.dart';
import 'image_processing/native_image_processor.dart';

typedef TestVariant = ({
  String name,
  String publicName,
  String variant,
  int width,
  int height,
  int bytes,
  String sha256,
});

class ImageTestResult {
  ImageTestResult(
    this.name,
    this.outputFolder,
    this.inputBytes,
    this.encodeMs,
    this.variants,
    this.error, {
    this.sourcePath,
  });

  final String name;
  final String? outputFolder;
  final int inputBytes;
  final double encodeMs;
  final List<TestVariant> variants;
  final String? error;
  final String? sourcePath;

  Map<String, Object?> toJson() => {
        'sourceName': name,
        'inputBytes': inputBytes,
        'encodeMs': encodeMs,
        'error': error,
        'outputs': [
          for (final variant in variants)
            {
              'path': '${p.basename(outputFolder!)}/${variant.name}',
              'publicName': variant.publicName,
              'variant': variant.variant,
              'width': variant.width,
              'height': variant.height,
              'bytes': variant.bytes,
              'sha256': variant.sha256,
            },
        ],
      };
}

class LocalImageTestService {
  LocalImageTestService()
      : root = Directory(
          p.join(
            p.dirname(WorkspaceManager.defaultRootPath()),
            'MediaServiceTests',
          ),
        );

  final Directory root;
  final NativeImageProcessor _processor = NativeImageProcessor();
  static const maxFiles = 1000;
  static final _runName = RegExp(r'^run_[0-9]+_[A-Za-z0-9]+$');

  Future<Directory> startRun() async {
    await root.create(recursive: true);
    await _checkRoot();
    return root.createTemp('run_${DateTime.now().millisecondsSinceEpoch}_');
  }

  Future<ImageTestResult> encode(
    String input,
    Directory run,
    int index, {
    ProcessingConfig? config,
  }) async {
    final outputDir = p.join(run.path, 'image-${index + 1}');
    final name = p.basename(input);
    final effectiveConfig =
        config ?? ProcessingConfig.defaults(Platform.numberOfProcessors);

    try {
      final bundle = await _processor.processFile(
        inputPath: input,
        outputDir: outputDir,
        config: effectiveConfig,
      );
      final variants = <TestVariant>[
        for (final v in bundle.variants)
          (
            name: v.name,
            publicName: v.publicName,
            variant: v.variant,
            width: v.width,
            height: v.height,
            bytes: v.bytes,
            sha256: v.sha256,
          ),
      ];
      return ImageTestResult(
        bundle.sourceName,
        bundle.outputFolder,
        bundle.inputBytes,
        bundle.encodeMs,
        variants,
        null,
        sourcePath: bundle.sourcePath,
      );
    } on FormatException catch (error) {
      return ImageTestResult(name, null, 0, 0, const [], error.message);
    } on ImageTransformException catch (error) {
      return ImageTestResult(name, null, 0, 0, const [], error.message);
    } catch (error) {
      return ImageTestResult(
        name,
        null,
        0,
        0,
        const [],
        'Native image encoding failed: $error',
      );
    }
  }

  Future<File?> packageRun(
    Directory run,
    List<ImageTestResult> results,
    Duration wallTime,
  ) {
    return Isolate.run(() => _packageRun(run, results, wallTime));
  }

  static Future<File?> _packageRun(
    Directory run,
    List<ImageTestResult> results,
    Duration wallTime,
  ) async {
    final manifest = File(p.join(run.path, 'manifest.json'));
    await manifest.writeAsString(
      jsonEncode({
        'mode': 'local-test',
        'elapsedMs': wallTime.inMilliseconds,
        'images': results.map((item) => item.toJson()).toList(),
      }),
    );
    if (results.every((item) => item.variants.isEmpty)) return null;

    final staging = File(p.join(run.path, 'test-output.zip.partial'));
    final zipper = ZipFileEncoder()..create(staging.path);
    try {
      try {
        await zipper.addFile(manifest, 'manifest.json');
        for (final item in results) {
          for (final variant in item.variants) {
            await zipper.addFile(
              File(p.join(item.outputFolder!, variant.name)),
              '${p.basename(item.outputFolder!)}/${variant.name}',
              0,
            );
          }
        }
      } finally {
        await zipper.close();
      }
      return await staging.rename(p.join(run.path, 'test-output.zip'));
    } finally {
      if (await staging.exists()) await staging.delete();
    }
  }

  Future<void> _checkRoot() async {
    final parent = await root.parent.resolveSymbolicLinks();
    final expected = p.join(parent, p.basename(root.path));
    if (!p.equals(expected, await root.resolveSymbolicLinks())) {
      throw const FileSystemException(
        'The test folder points outside its expected location.',
      );
    }
  }

  Future<void> clearAll() async {
    if (!await root.exists()) return;
    await _checkRoot();
    await for (final item in root.list(followLinks: false)) {
      if (item is! Directory || !_runName.hasMatch(p.basename(item.path))) {
        continue;
      }
      final expected = p.join(
        await root.resolveSymbolicLinks(),
        p.basename(item.path),
      );
      if (p.equals(expected, await item.resolveSymbolicLinks())) {
        await item.delete(recursive: true);
      }
    }
  }

  Future<void> openFolder(Directory folder) async {
    if (!await folder.exists()) {
      throw const FileSystemException('No test output folder yet.');
    }
    if (Platform.isWindows) {
      await Process.start('explorer.exe', [folder.path]);
    } else if (Platform.isMacOS) {
      await Process.start('open', [folder.path]);
    } else {
      await Process.start('xdg-open', [folder.path]);
    }
  }

  Future<void> dispose() => _processor.dispose();
}
