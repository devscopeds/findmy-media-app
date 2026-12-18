import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/storage/disk_monitor.dart';
import '../core/database/repositories/settings_repository.dart';
import '../models/processing_config.dart';
import 'desktop_image_runs.dart';
import 'desktop_sync_pool.dart';
import 'production_media_reader.dart';

/// Admission control and durable retry processing live beyond any page widget.
class DesktopPipelineService extends ChangeNotifier {
  DesktopPipelineService(
    this.runs,
    this.pool, {
    required this.config,
    this.enabled = true,
    this.sampleFreeBytes,
    this.minimumFreeBytes = 2 * 1024 * 1024 * 1024,
    this.maximumBacklogBytes = 1024 * 1024 * 1024,
    this.pollInterval = const Duration(seconds: 10),
  }) {
    if (enabled) runs.waitForCapacity = waitForCapacity;
  }

  final DesktopImageRuns runs;
  final DesktopSyncPool pool;
  ProcessingConfig config;
  final bool enabled;
  final Future<int> Function()? sampleFreeBytes;
  final int minimumFreeBytes;
  final int maximumBacklogBytes;
  final Duration pollInterval;
  ProductionMediaReader? _reader;
  ProductionMediaReader? get reader => _reader;
  set reader(ProductionMediaReader? value) {
    if (identical(_reader, value)) return;
    _reader = value;
    _timer?.cancel();
    if (enabled && value != null && !_disposed) {
      _timer = Timer.periodic(pollInterval, (_) => unawaited(tick()));
      unawaited(tick());
    }
  }

  Timer? _timer;
  bool _disposed = false;
  bool _ticking = false;
  Future<void>? _sampling;
  DateTime? _sampledAt;
  int? freeBytes;
  int backlogBytes = 0;
  int cachedBytes = 0;
  int attention = 0;
  int scheduledRetries = 0;
  DateTime? oldestWaiting;
  DateTime? lastConfirmedAt;
  double? averageUploadSeconds;
  double? processingImagesPerMinute;
  double? compressionPercent;
  bool retryWorking = false;
  bool retriesPaused = false;
  bool foregroundRunning = false;
  bool draining = false;
  String? blockedReason;
  String? lastIssue;
  bool _controlLoaded = false;
  int _controlRevision = 0;
  Future<void> _controlWrite = Future<void>.value();
  String get _pauseKey =>
      'desktop-recovery-paused:${ProductionMediaReader.origin}';

  void setRecoveryPaused(bool paused) {
    _controlRevision++;
    retriesPaused = paused;
    _controlWrite = _controlWrite
        .then(
          (_) =>
              SettingsRepository(runs.database)
                  .setSetting(_pauseKey, paused.toString()),
        )
        .catchError((Object _) {
          lastIssue = 'Could not save the recovery preference';
          _changed();
        });
    if (!paused) {
      draining = false;
      unawaited(tick());
    }
    _changed();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  Future<void> refresh({bool force = false}) async {
    if (_disposed || !enabled) return;
    if (_sampling case final sampling?) return sampling;
    if (!force &&
        _sampledAt != null &&
        DateTime.now().difference(_sampledAt!) < const Duration(seconds: 3)) {
      return;
    }
    final work = _sample();
    _sampling = work;
    try {
      await work;
    } finally {
      _sampling = null;
    }
  }

  Future<void> _sample() async {
    try {
      final disk = DiskMonitor(runs.database.workspace);
      freeBytes = await (sampleFreeBytes?.call() ?? disk.availableBytes());
      final stats = await runs.pipelineStats();
      backlogBytes = stats.bytes;
      cachedBytes = await disk.directorySizeBytes(
        runs.database.workspace.originalsRootDir,
      );
      oldestWaiting = stats.oldest;
      attention = stats.attention;
      scheduledRetries = stats.retrying;
      final db = await runs.database.database;
      final receipt = (await db.rawQuery(
        '''SELECT MAX(updated_at) AS latest,
        AVG(duration_ms) AS duration FROM desktop_upload_batches
        WHERE origin=? AND state='confirmed'
      ''',
        [ProductionMediaReader.origin],
      )).single;
      lastConfirmedAt = DateTime.tryParse(receipt['latest'] as String? ?? '');
      averageUploadSeconds = (receipt['duration'] as num?)?.toDouble();
      if (averageUploadSeconds != null) {
        averageUploadSeconds = averageUploadSeconds! / 1000;
      }
      final metrics = (await db.rawQuery(
        '''SELECT COUNT(*) AS images,
        SUM(json_extract(o.value, '\$[0].processingMs')) AS duration,
        SUM(json_extract(o.value, '\$[0].originalBytes')) AS original,
        SUM(json_extract(o.value, '\$[0].bytes')+json_extract(o.value, '\$[1].bytes')) AS output
        FROM desktop_image_runs r, json_each(r.outputs) o
        WHERE r.origin=? AND json_extract(o.value, '\$[0].processingMs') > 0
      ''',
        [ProductionMediaReader.origin],
      )).single;
      final duration = (metrics['duration'] as num?)?.toDouble() ?? 0;
      processingImagesPerMinute = duration > 0
          ? (metrics['images'] as int) * 60000 / duration
          : null;
      final original = (metrics['original'] as num?)?.toDouble() ?? 0;
      compressionPercent = original > 0
          ? (1 - (metrics['output'] as num).toDouble() / original) * 100
          : null;
      // Leave room for the next maximum-size original and archive preparation.
      final resumeBelow = (maximumBacklogBytes * 0.75).round();
      final limit =
          blockedReason == 'Waiting for uploads to release local storage'
          ? resumeBelow
          : maximumBacklogBytes;
      blockedReason = freeBytes! < minimumFreeBytes + 25 * 1024 * 1024
          ? 'Low free space on the workspace drive'
          : backlogBytes + cachedBytes >= limit
          ? 'Waiting for uploads to release local storage'
          : null;
      _sampledAt = DateTime.now();
      lastIssue = null;
    } catch (_) {
      blockedReason = 'Cannot verify local storage; processing is paused';
      lastIssue = blockedReason;
    }
    _changed();
  }

  Future<bool> waitForCapacity(bool Function() cancelled) async {
    if (!enabled) return !cancelled();
    while (!_disposed && _reader != null && !cancelled()) {
      await refresh();
      if (blockedReason == null) return true;
      if (draining || retriesPaused) return false;
      // Publication can continue while downloads and transformations are paused.
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    return false;
  }

  Future<void> tick() async {
    if (_disposed || _ticking || !enabled || _reader == null) return;
    _ticking = true;
    RandomAccessFile? lock;
    try {
      if (!_controlLoaded) {
        final revision = _controlRevision;
        final saved = await SettingsRepository(runs.database)
            .getSetting(_pauseKey);
        if (revision == _controlRevision) retriesPaused = saved == 'true';
        _controlLoaded = true;
      }
      await refresh(force: true);
      if (retriesPaused || foregroundRunning || blockedReason != null) return;
      final due = await runs.dueProcessingRetries();
      if (due.isEmpty) return;
      lock = await runs.tryLockProcessing();
      if (lock == null || foregroundRunning) return;
      final reader = _reader!;
      retryWorking = true;
      _changed();
      final item = due.first;
      await runs.process(
        reader: reader,
        feed: item.feed,
        record: item.record,
        config: config,
        automaticRetry: true,
        paused: () => _disposed || retriesPaused || _reader != reader,
        onChanged: (_) {},
      );
      await pool.listingCompleted();
      await refresh(force: true);
    } on ProductionMediaException catch (error) {
      lastIssue = error.message;
      if (error.needsSignIn) retriesPaused = true;
    } catch (_) {
      lastIssue =
          'Recovery is waiting for the local workspace to become available';
    } finally {
      await lock?.close();
      retryWorking = false;
      _ticking = false;
      _changed();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _reader = null;
    runs.waitForCapacity = null;
    super.dispose();
  }
}
