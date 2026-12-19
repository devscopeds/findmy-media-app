import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart'
    show MissingPluginException, PlatformException;
import 'package:material_ui/material_ui.dart'
    show CircularProgressIndicator, SelectableText;
import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_ui/shadcn_ui.dart';

import '../models/processing_config.dart';
import '../services/local_image_test_service.dart';

class TestPage extends StatefulWidget {
  const TestPage({super.key, required this.active, this.config});

  final bool active;
  final ProcessingConfig? config;

  @override
  State<TestPage> createState() => TestPageState();
}

class TestPageState extends State<TestPage> {
  final _service = LocalImageTestService();
  List<XFile> _activeInputs = const [];
  List<ImageTestResult?> _slotResults = [];
  List<XFile> _inputs = [];
  bool _busy = false;
  bool _packing = false;
  String? _message;
  Directory? _run;
  File? _zip;
  Duration? _elapsed;

  static const _extensions = [
    'jpg',
    'jpeg',
    'png',
    'webp',
    'gif',
    'tif',
    'tiff',
    'avif',
  ];
  final _formKey = GlobalKey<ShadFormState>();
  final _imagesKey = GlobalKey<FormFieldState<List<XFile>>>();
  bool _choosing = false;
  bool _dragging = false;

  void refreshFiles() {
    if (_busy || _packing || _choosing) return;
    final remaining = _inputs
        .where((file) => File(file.path).existsSync())
        .toList();
    final runMissing = _run != null && !_run!.existsSync();
    final zipMissing = _zip != null && !_zip!.existsSync();
    if (remaining.length == _inputs.length && !runMissing && !zipMissing) {
      return;
    }

    setState(() {
      _inputs = remaining;
      if (zipMissing || runMissing) _zip = null;
      if (runMissing) {
        _run = null;
        _slotResults = [];
        _activeInputs = const [];
        _elapsed = null;
      }
      _message = 'Local test files changed on disk.';
    });
    _imagesKey.currentState?.didChange(remaining);
  }

  void _addImages(Iterable<XFile> files) {
    if (!mounted || _busy) return;
    final unique = {
      for (final file in _inputs) p.normalize(file.path).toLowerCase(): file,
    };
    var unsupported = 0;
    for (final file in files) {
      final ext = p.extension(file.path).toLowerCase().replaceFirst('.', '');
      if (!_extensions.contains(ext) || !File(file.path).existsSync()) {
        unsupported++;
        continue;
      }
      unique[p.normalize(file.path).toLowerCase()] = file;
    }
    final limit = LocalImageTestService.maxFiles;
    final next = unique.values.take(limit).toList();
    _imagesKey.currentState?.didChange(next);
    setState(() {
      _inputs = next;
      _message = unique.length > limit
          ? 'Only the first 1,000 images were added.'
          : unsupported > 0
          ? 'Skipped $unsupported unsupported or unavailable file(s).'
          : null;
    });
  }

  Future<void> _choose() async {
    setState(() => _choosing = true);
    try {
      final inputs = await openFiles(
        acceptedTypeGroups: const [
          XTypeGroup(label: 'Images', extensions: _extensions),
        ],
      );
      if (inputs.isNotEmpty) _addImages(inputs);
    } on MissingPluginException {
      if (mounted) {
        setState(
          () => _message = 'The Windows picker is missing. Close this app and open the newly built Windows version.',
        );
      }
    } on PlatformException catch (error) {
      if (mounted) {
        setState(
          () => _message =
              'Windows could not open the file chooser (${error.code}). Try dragging images from Explorer.',
        );
      }
    } finally {
      if (mounted) setState(() => _choosing = false);
    }
  }

  Widget _buildPicker(ShadThemeData theme) {
    final canPick = !_busy && !_choosing && widget.active;
    return ShadForm(
      key: _formKey,
      child: ShadFormBuilderField<List<XFile>>(
        key: _imagesKey,
        id: 'testImages',
        initialValue: const [],
        label: const Text('Source images'),
        description: const Text(
          'JPEG, PNG, WebP, GIF, TIFF or AVIF · Up to 1,000 files · 30 MiB each',
        ),
        validator: (files) => files == null || files.isEmpty
            ? 'Choose at least one image to run the test.'
            : null,
        builder: (field) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DropTarget(
              enable: canPick,
              onDragEntered: (_) => setState(() => _dragging = true),
              onDragExited: (_) => setState(() => _dragging = false),
              onDragDone: (details) {
                setState(() => _dragging = false);
                _addImages(details.files.whereType<DropItemFile>());
              },
              child: ShadCard(
                backgroundColor: _dragging ? theme.colorScheme.accent : null,
                border: ShadBorder.all(
                  color: _dragging
                      ? theme.colorScheme.primary
                      : theme.colorScheme.border,
                  width: _dragging ? 1.5 : 1.0,
                ),
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 28,
                ),
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.primary.withValues(
                            alpha: 0.12,
                          ),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Icon(
                          LucideIcons.upload,
                          size: 24,
                          color: theme.colorScheme.primary,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        _dragging
                            ? 'Release to add images'
                            : 'Drop images here',
                        style: theme.textTheme.large.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'or click below to select files from your computer',
                        style: theme.textTheme.muted,
                      ),
                      const SizedBox(height: 14),
                      ShadButton.outline(
                        onPressed: canPick ? _choose : null,
                        leading: const Icon(LucideIcons.folderOpen, size: 16),
                        child: Text(_choosing ? 'Opening…' : 'Browse images'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (_inputs.isNotEmpty) ...[
              const SizedBox(height: 12),
              ShadCard(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        ShadBadge.secondary(
                          backgroundColor: theme.colorScheme.accent,
                          foregroundColor: theme.colorScheme.accentForeground,
                          child: Text('${_inputs.length} selected'),
                        ),
                        const Spacer(),
                        ShadButton.ghost(
                          size: ShadButtonSize.sm,
                          onPressed: canPick
                              ? () {
                                  field.didChange(const []);
                                  setState(() {
                                    _inputs = const [];
                                    _message = null;
                                  });
                                }
                              : null,
                          child: const Text('Clear'),
                        ),
                      ],
                    ),
                    const ShadSeparator.horizontal(
                      margin: EdgeInsets.symmetric(vertical: 8),
                    ),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 150),
                      child: ListView.separated(
                        primary: false,
                        shrinkWrap: true,
                        itemCount: _inputs.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 4),
                        itemBuilder: (context, i) {
                          final file = _inputs[i];
                          return Row(
                            children: [
                              Icon(
                                LucideIcons.image,
                                size: 16,
                                color: theme.colorScheme.primary,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  file.name,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.small,
                                ),
                              ),
                              ShadIconButton.ghost(
                                icon: const Icon(LucideIcons.x, size: 15),
                                onPressed: canPick
                                    ? () {
                                        final next = List<XFile>.of(_inputs)
                                          ..removeAt(i);
                                        field.didChange(next);
                                        setState(() {
                                          _inputs = next;
                                          _message = null;
                                        });
                                      }
                                    : null,
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _start() async {
    if (_formKey.currentState?.validate() != true) return;
    final inputs = List<XFile>.of(_inputs);
    setState(() {
      _busy = true;
      _activeInputs = inputs;
      _slotResults = List<ImageTestResult?>.filled(inputs.length, null);
      _message = null;
      _zip = null;
      _elapsed = null;
      _run = null;
    });
    try {
      final run = await _service.startRun();
      if (!mounted) return;
      setState(() => _run = run);
      final clock = Stopwatch()..start();
      final concurrency = (widget.config?.workerThreads ?? 4).clamp(1, 16);
      var nextIndex = 0;

      Future<void> runWorker() async {
        while (true) {
          final i = nextIndex++;
          if (i >= inputs.length || !mounted) break;
          final result = await _service.encode(
            inputs[i].path,
            run,
            i,
            config: widget.config,
          );
          if (!mounted) return;
          setState(() => _slotResults[i] = result);
        }
      }

      await Future.wait([
        for (var w = 0; w < concurrency && w < inputs.length; w++) runWorker(),
      ]);
      if (!mounted) return;
      clock.stop();
      final completed = _slotResults.whereType<ImageTestResult>().toList();
      setState(() {
        _elapsed = clock.elapsed;
        _packing = true;
      });
      final zip = await _service.packageRun(run, completed, clock.elapsed);
      if (mounted) setState(() => _zip = zip);
    } on FormatException catch (error) {
      if (mounted) setState(() => _message = error.message);
    } catch (_) {
      if (mounted) {
        setState(
          () => _message = 'Could not finish the test. Check the output folder and free disk space.',
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _packing = false;
        });
      }
    }
  }

  Future<void> _clear() async {
    setState(() => _busy = true);
    try {
      final confirmed = await showShadDialog<bool>(
        context: context,
        builder: (context) => ShadDialog.alert(
          title: const Text('Clear all test data?'),
          description: const Text(
            'This deletes every local test report, generated image and ZIP. Selected originals stay where they are.',
          ),
          actions: [
            ShadButton.outline(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            ShadButton.destructive(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Clear test data'),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
      await _service.clearAll();
      if (!mounted) return;
      _imagesKey.currentState?.reset();
      setState(() {
        _activeInputs = const [];
        _slotResults = [];
        _inputs = [];
        _run = null;
        _zip = null;
        _elapsed = null;
        _message = 'Local test data cleared.';
      });
    } catch (_) {
      if (mounted) {
        setState(
          () => _message =
              'Could not clear all test files. Close any open files and retry.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _open(Directory folder) async {
    try {
      await _service.openFolder(folder);
    } catch (_) {
      if (mounted) {
        setState(() => _message = 'The test output folder is unavailable.');
      }
    }
  }

  @override
  void dispose() {
    _service.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final completedResults = _slotResults.whereType<ImageTestResult>().toList();
    final passed = completedResults.where((item) => item.error == null).length;
    final elapsed = _elapsed;
    final seconds = elapsed == null ? 0.0 : elapsed.inMicroseconds / 1000000;
    final rate = seconds > 0 ? passed * 60 / seconds : 0.0;
    final processed = completedResults.length;
    final total = _activeInputs.length;
    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Image processing test', style: theme.textTheme.h3),
                const SizedBox(height: 8),
                Text(
                  'Select up to 1,000 images to benchmark the VPS encoder on this PC. The files and test ZIP stay on this device.',
                  style: theme.textTheme.muted,
                ),
                const SizedBox(height: 16),
                _buildPicker(theme),
                const SizedBox(height: 16),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    ShadButton(
                      onPressed: _busy || _choosing ? null : _start,
                      leading: (_busy && _run != null)
                          ? const SizedBox(
                              width: 15,
                              height: 15,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Color(0xFFFFFFFF),
                              ),
                            )
                          : const Icon(LucideIcons.play, size: 15),
                      child: Text(
                        (_busy && _run != null) ? 'Processing…' : 'Run test',
                      ),
                    ),
                    ShadButton.outline(
                      onPressed: _busy ? null : () => _open(_service.root),
                      child: const Text('Open test folder'),
                    ),
                    ShadButton.destructive(
                      onPressed: _busy || _choosing ? null : _clear,
                      child: const Text('Clear all test data'),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (_busy && _run != null) ...[
                  const SizedBox(height: 8),
                  ShadProgress(
                    value: _packing
                        ? null
                        : (total == 0 ? 0 : processed / total),
                    minHeight: 8,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _packing
                        ? 'Creating the local test ZIP…'
                        : 'Processed $processed of $total',
                    style: theme.textTheme.small,
                  ),
                ],
                if (elapsed != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    '$passed succeeded · ${processed - passed} failed · '
                    '${seconds.toStringAsFixed(2)} s · ${rate.toStringAsFixed(1)} images/min',
                  ),
                ],
                if (_zip != null)
                  SelectableText('Test ZIP saved to ${_zip!.path}'),
                if (_message != null) Text(_message!),
              ],
            ),
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          sliver: SliverList.builder(
            itemCount: _slotResults.length,
            itemBuilder: (context, i) {
              final result = _slotResults[i];
              return Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: result != null
                    ? _ResultCard(item: result)
                    : _ProcessingSkeletonCard(file: _activeInputs[i]),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _ResultCard extends StatelessWidget {
  const _ResultCard({required this.item});

  final ImageTestResult item;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return ShadCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(item.name, style: theme.textTheme.large),
          if (item.error != null)
            Text(
              item.error!,
              style: TextStyle(color: theme.colorScheme.destructive),
            )
          else ...[
            Text(
              '${(item.inputBytes / 1024).toStringAsFixed(1)} KiB input · '
              '${item.encodeMs.toStringAsFixed(0)} ms encode',
              style: theme.textTheme.muted,
            ),
            const SizedBox(height: 12),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  _PreviewTile(
                    badge: 'Original',
                    badgeColor: theme.colorScheme.secondaryForeground,
                    badgeBg: theme.colorScheme.secondary,
                    imageFile: item.sourcePath != null
                        ? File(item.sourcePath!)
                        : null,
                    title: item.name,
                    sizeText:
                        '${(item.inputBytes / 1024).toStringAsFixed(1)} KiB',
                    subtitle: 'Source file',
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 28,
                          height: 2,
                          color: theme.colorScheme.primary,
                        ),
                        Icon(
                          LucideIcons.arrowRight,
                          size: 20,
                          color: theme.colorScheme.primary,
                        ),
                      ],
                    ),
                  ),
                  for (var i = 0; i < item.variants.length; i++) ...[
                    if (i > 0) const SizedBox(width: 14),
                    _PreviewTile(
                      badge: item.variants[i].variant,
                      badgeColor: theme.colorScheme.accentForeground,
                      badgeBg: theme.colorScheme.accent,
                      imageFile: File(
                        p.join(item.outputFolder!, item.variants[i].name),
                      ),
                      title:
                          '${item.variants[i].name} · ${item.variants[i].width} × ${item.variants[i].height}',
                      sizeText:
                          '${(item.variants[i].bytes / 1024).toStringAsFixed(1)} KiB',
                      subtitle: item.variants[i].publicName,
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _PreviewTile extends StatelessWidget {
  const _PreviewTile({
    required this.badge,
    required this.badgeColor,
    required this.badgeBg,
    required this.imageFile,
    required this.title,
    required this.sizeText,
    required this.subtitle,
  });

  final String badge;
  final Color badgeColor;
  final Color badgeBg;
  final File? imageFile;
  final String title;
  final String sizeText;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return Container(
      width: 220,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: theme.colorScheme.background,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: theme.colorScheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ShadBadge.secondary(
            backgroundColor: badgeBg,
            foregroundColor: badgeColor,
            child: Text(badge),
          ),
          const SizedBox(height: 8),
          if (imageFile != null)
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: Image.file(
                imageFile!,
                width: 200,
                height: 112,
                fit: BoxFit.contain,
                cacheWidth: 400,
                errorBuilder: (_, _, _) => const SizedBox(
                  width: 200,
                  height: 112,
                  child: Center(child: Text('Preview unavailable')),
                ),
              ),
            )
          else
            const SizedBox(
              width: 200,
              height: 112,
              child: Center(child: Text('Preview unavailable')),
            ),
          const SizedBox(height: 8),
          Text(
            title,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.small.copyWith(fontWeight: FontWeight.w600),
          ),
          Text(sizeText, style: theme.textTheme.small),
          Text(
            subtitle,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.muted,
          ),
        ],
      ),
    );
  }
}

class _ProcessingSkeletonCard extends StatelessWidget {
  const _ProcessingSkeletonCard({required this.file});

  final XFile file;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return ShadCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  file.name,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.large,
                ),
              ),
              const SizedBox(width: 8),
              ShadBadge.secondary(
                backgroundColor: theme.colorScheme.accent,
                foregroundColor: theme.colorScheme.accentForeground,
                child: const Text('Encoding…'),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'Decoding and encoding WebP variants…',
            style: theme.textTheme.muted,
          ),
          const SizedBox(height: 12),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                _OriginalSpinnerTile(file: file),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 28,
                        height: 2,
                        color: theme.colorScheme.primary,
                      ),
                      Icon(
                        LucideIcons.arrowRight,
                        size: 20,
                        color: theme.colorScheme.primary,
                      ),
                    ],
                  ),
                ),
                const _VariantSkeletonTile(label: 'banner'),
                const SizedBox(width: 14),
                const _VariantSkeletonTile(label: 'thumbnail'),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _OriginalSpinnerTile extends StatelessWidget {
  const _OriginalSpinnerTile({required this.file});

  final XFile file;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return Container(
      width: 220,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: theme.colorScheme.background,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: theme.colorScheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ShadBadge.secondary(
            backgroundColor: theme.colorScheme.secondary,
            foregroundColor: theme.colorScheme.secondaryForeground,
            child: const Text('Original'),
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: SizedBox(
              width: 200,
              height: 112,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Image.file(
                    File(file.path),
                    fit: BoxFit.contain,
                    cacheWidth: 400,
                    errorBuilder: (_, _, _) => const SizedBox.shrink(),
                  ),
                  ColoredBox(
                    color: const Color(0x88000000),
                    child: Center(
                      child: CircularProgressIndicator(
                        strokeWidth: 2.8,
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            file.name,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.small.copyWith(fontWeight: FontWeight.w600),
          ),
          Text('Processing…', style: theme.textTheme.muted),
          Text('Source file', style: theme.textTheme.muted),
        ],
      ),
    );
  }
}

class _VariantSkeletonTile extends StatelessWidget {
  const _VariantSkeletonTile({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final skeletonColor = theme.colorScheme.muted;

    Widget bar(double width, double height) {
      return Container(
        width: width,
        height: height,
        decoration: BoxDecoration(
          color: skeletonColor,
          borderRadius: BorderRadius.circular(6),
        ),
      );
    }

    return Container(
      width: 220,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: theme.colorScheme.background,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: theme.colorScheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ShadBadge.secondary(
            backgroundColor: theme.colorScheme.accent,
            foregroundColor: theme.colorScheme.accentForeground,
            child: Text(label),
          ),
          const SizedBox(height: 8),
          bar(200, 112),
          const SizedBox(height: 8),
          bar(150, 14),
          const SizedBox(height: 6),
          bar(80, 12),
          const SizedBox(height: 6),
          bar(170, 12),
        ],
      ),
    );
  }
}
