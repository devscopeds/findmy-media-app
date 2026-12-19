import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:image_transform/image_transform.dart';
import 'package:path/path.dart' as p;

import '../../models/processing_config.dart';
import 'image_validation.dart';
import 'seo_naming.dart';

class EncodedVariantOutput {
  const EncodedVariantOutput({
    required this.name,
    required this.publicName,
    required this.variant,
    required this.width,
    required this.height,
    required this.bytes,
    required this.sha256,
  });

  final String name;
  final String publicName;
  final String variant;
  final int width;
  final int height;
  final int bytes;
  final String sha256;
}

class ProcessedImageBundle {
  const ProcessedImageBundle({
    required this.sourceName,
    required this.sourcePath,
    required this.outputFolder,
    required this.inputBytes,
    required this.encodeMs,
    required this.variants,
  });

  final String sourceName;
  final String sourcePath;
  final String outputFolder;
  final int inputBytes;
  final double encodeMs;
  final List<EncodedVariantOutput> variants;
}

/// Native Dart FFI + libvips image processor using `image_transform`.
/// Reuses initialized [ImageTransformer] instances with [BackendPreference.ffi].
class NativeImageProcessor {
  static const int bannerMaxBytes = 70 * 1024;
  static const int thumbnailMaxBytes = 20 * 1024;
  static const int webpEffort = 4;

  static const TransformOptions _transformOptions = TransformOptions(
    animation: AnimationMode.firstFrame,
    autoOrient: true,
    color: ColorPolicy.srgb,
    metadata: MetadataPolicy.none,
    failOn: FailOn.error,
  );

  static const SourceLimits _limits = SourceLimits(
    maxInputBytes: ImageValidator.maxInputBytes,
    maxPixels: ImageValidator.maxInputPixels,
  );

  ImageTransformer? _standardTransformer;
  ImageTransformer? _extendedTransformer;
  Future<ImageTransformer>? _extendedCreating;
  int _configuredWorkers = 0;
  int _configuredVipsThreads = 0;

  Future<void> configure(ProcessingConfig config) async {
    final workers = math.max(1, config.workerThreads);
    final vipsThreads = switch (config.performanceMode) {
      PerformanceMode.low => 1,
      PerformanceMode.balanced => 2,
      PerformanceMode.high => workers,
    };

    if (_standardTransformer != null &&
        _configuredWorkers == workers &&
        _configuredVipsThreads == vipsThreads) {
      return;
    }

    await dispose();
    _configuredWorkers = workers;
    _configuredVipsThreads = vipsThreads;

    _standardTransformer = await ImageTransformer.create(
      TransformerConfig(
        backend: BackendPreference.ffi,
        workers: workers,
        vipsThreads: vipsThreads,
        limits: _limits,
        allowedFormats: const {
          ImageFormat.jpeg,
          ImageFormat.png,
          ImageFormat.webp,
          ImageFormat.gif,
        },
      ),
    );
  }

  Future<ImageTransformer> _getTransformer({
    required bool extended,
    required ProcessingConfig config,
  }) async {
    await configure(config);
    if (!extended) return _standardTransformer!;

    if (_extendedTransformer case final transformer?) return transformer;
    return _extendedCreating ??= ImageTransformer.create(
      TransformerConfig(
        backend: BackendPreference.ffi,
        workers: _configuredWorkers,
        vipsThreads: _configuredVipsThreads,
        limits: _limits,
        allowedFormats: const {
          ImageFormat.jpeg,
          ImageFormat.png,
          ImageFormat.webp,
          ImageFormat.gif,
          ImageFormat.other,
        },
      ),
    ).then((transformer) => _extendedTransformer = transformer);
  }

  Future<ProcessedImageBundle> processFile({
    required String inputPath,
    required String outputDir,
    required ProcessingConfig config,
  }) async {
    final validated = await ImageValidator.validateFile(inputPath);
    final transformer = await _getTransformer(
      extended: validated.requiresExtendedFormat,
      config: config,
    );

    final input = ImageInput.bytes(validated.bytes);
    final info = await transformer.probe(input, options: _transformOptions);
    if (info.width <= 0 || info.height <= 0) {
      throw const FormatException('Image dimensions are unavailable.');
    }

    final sw = Stopwatch()..start();
    final pixels = info.width * info.height;

    OutputSuccess? bannerOut;
    OutputSuccess? thumbOut;

    // Fast path for smaller images: generate both variants in one transform call.
    if (pixels <= 3000000) {
      final fast = await transformer.transform(input, const [
        ImageOutput(
          name: 'banner',
          encode: Encode.webp(
            quality: 82,
            alphaQuality: 82,
            effort: webpEffort,
          ),
        ),
        ImageOutput(
          name: 'thumbnail',
          encode: Encode.webp(
            quality: 60,
            alphaQuality: 60,
            effort: webpEffort,
          ),
        ),
      ], options: _transformOptions);

      OutputSuccess? findSuccess(TransformResult result, String name) {
        for (final outcome in result.successes) {
          if (outcome.name == name) return outcome;
        }
        return null;
      }

      bannerOut = findSuccess(fast, 'banner');
      thumbOut = findSuccess(fast, 'thumbnail');
    }

    if (bannerOut == null ||
        bannerOut.bytes == null ||
        bannerOut.byteLength > bannerMaxBytes) {
      bannerOut = await _optimizeVariant(
        transformer: transformer,
        input: input,
        info: info,
        targetBytes: bannerMaxBytes,
        allowResize: true,
      );
    }

    final thumbLimit = math.min(
      thumbnailMaxBytes,
      (bannerOut.byteLength * 0.8).floor(),
    );

    if (thumbOut == null ||
        thumbOut.bytes == null ||
        thumbOut.byteLength > thumbLimit) {
      thumbOut = await _optimizeVariant(
        transformer: transformer,
        input: input,
        info: info,
        targetBytes: thumbLimit,
        allowResize: true,
      );
    }

    if (thumbOut.byteLength >= bannerOut.byteLength) {
      throw const FormatException('Thumbnail is not smaller than its banner.');
    }

    sw.stop();

    await Directory(outputDir).create(recursive: true);
    final slug = seoSlug(p.basenameWithoutExtension(validated.name));

    final variants = <EncodedVariantOutput>[];
    for (final entry in [('banner', bannerOut), ('thumbnail', thumbOut)]) {
      final variantName = entry.$1;
      final out = entry.$2;
      final outBytes = out.bytes!;
      final fileName = '$variantName.webp';
      final outFile = File(p.join(outputDir, fileName));
      await outFile.writeAsBytes(
        outBytes,
        mode: FileMode.writeOnly,
        flush: true,
      );
      variants.add(
        EncodedVariantOutput(
          name: fileName,
          publicName: seoVariantFilename(slug, variantName),
          variant: variantName,
          width: out.width,
          height: out.height,
          bytes: outBytes.length,
          sha256: sha256.convert(outBytes).toString(),
        ),
      );
    }

    return ProcessedImageBundle(
      sourceName: validated.name,
      sourcePath: validated.path,
      outputFolder: outputDir,
      inputBytes: validated.bytes.length,
      encodeMs: sw.elapsedMicroseconds / 1000.0,
      variants: variants,
    );
  }

  Future<OutputSuccess> _optimizeVariant({
    required ImageTransformer transformer,
    required ImageInput input,
    required ImageInfo info,
    required int targetBytes,
    required bool allowResize,
  }) async {
    var best = await _binarySearchQuality(
      transformer: transformer,
      input: input,
      targetBytes: targetBytes,
    );

    if (best == null) {
      final lossless = await transformer.transform(input, const [
        ImageOutput(
          name: 'out',
          encode: Encode.webp(lossless: true, effort: webpEffort),
        ),
      ], options: _transformOptions);
      final candidate = lossless.successes.firstOrNull;
      if (candidate != null &&
          candidate.bytes != null &&
          candidate.byteLength <= targetBytes) {
        best = candidate;
      }
    }

    if (best == null && allowResize) {
      final pixels = info.width * info.height;
      final scales = pixels > 12000000
          ? const [0.45, 0.3, 0.2, 0.1]
          : const [0.75, 0.5, 0.35, 0.25, 0.15, 0.1];
      for (final scale in scales) {
        final w = math.max(1, (info.width * scale).floor());
        final h = math.max(1, (info.height * scale).floor());
        best = await _binarySearchQuality(
          transformer: transformer,
          input: input,
          targetBytes: targetBytes,
          resize: Resize.fit(width: w, height: h),
        );
        if (best != null) break;
      }
    }

    if (best == null) {
      throw FormatException(
        'Cannot fit ${info.width}x${info.height} image in $targetBytes bytes.',
      );
    }
    return best;
  }

  Future<OutputSuccess?> _binarySearchQuality({
    required ImageTransformer transformer,
    required ImageInput input,
    required int targetBytes,
    Resize? resize,
  }) async {
    Future<OutputSuccess?> encodeAt(int quality) async {
      final res = await transformer.transform(input, [
        ImageOutput(
          name: 'out',
          resize: resize,
          encode: Encode.webp(
            quality: quality,
            alphaQuality: quality,
            effort: webpEffort,
          ),
        ),
      ], options: _transformOptions);
      final candidate = res.successes.firstOrNull;
      if (candidate != null &&
          candidate.bytes != null &&
          candidate.byteLength <= targetBytes) {
        return candidate;
      }
      return null;
    }

    // Fast bailout: if even quality 1 doesn't fit, skip binary search.
    var best = await encodeAt(1);
    if (best == null) return null;

    var low = 2;
    var high = 100;
    while (low <= high) {
      final quality = (low + high) ~/ 2;
      final candidate = await encodeAt(quality);
      if (candidate != null) {
        best = candidate;
        low = quality + 1;
      } else {
        high = quality - 1;
      }
    }
    return best;
  }

  Future<void> dispose() async {
    await _standardTransformer?.close();
    await _extendedTransformer?.close();
    _standardTransformer = null;
    _extendedTransformer = null;
    _extendedCreating = null;
  }
}
