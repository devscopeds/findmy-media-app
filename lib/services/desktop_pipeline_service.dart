import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/storage/disk_monitor.dart';
import '../core/database/repositories/settings_repository.dart';
import '../models/processing_config.dart';
import '../models/media_limits.dart';
import '../models/recovery_entry.dart';
import '../models/service_state.dart';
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
  Completer<void>? _tickIdle;
  Future<void> get settled async {
    await _tickIdle?.future;
    await _sampling;
    await _controlWrite;
  }

  Future<void>? _sampling;
  DateTime? _sampledAt;
  int? freeBytes;
  int backlogBytes = 0;
  int cachedBytes = 0;
  int attention = 0;
  int scheduledRetries = 0;
  List<RecoveryEntry> recovery = const [];
  DesktopImageRun? activeRecovery;
  DesktopBatchItem? activeRecoveryItem;
  int get unknownImageSources => recovery
      .where(
        (e) => e.run.expected <= 0 && (e.candidate?.record.expected ?? 0) <= 0,
      )
      .length;
  int get scheduledImages => recovery
      .where((e) => e.nextAttemptAt != null)
      .fold(
        0,
        (n, e) =>
            n +
            ((e.run.expected > 0
                        ? e.run.expected
                        : e.candidate?.record.bucketImageCount ?? 0) -
                    e.run.completed)
                .clamp(0, 5),
      );
  int get attentionImages => recovery
      .where((e) => e.nextAttemptAt == null)
      .fold(
        0,
        (n, e) =>
            n +
            ((e.run.expected > 0
                        ? e.run.expected
                        : e.candidate?.record.bucketImageCount ?? 0) -
                    e.run.completed)
                .clamp(0, 5),
      );
  int get dueJobs => recovery
      .where(
        (e) =>
            e.nextAttemptAt != null &&
            !e.nextAttemptAt!.isAfter(DateTime.now()),
      )
      .length;
  String recoveryStage = '';
  String? lastRecoveryResult;
  DateTime? lastRecoveryProgressAt;
  bool queueingRecovery = false;
  bool waitingForLock = false;
  bool _wakeRequested = false;
  MediaTotals? productionTotals;
  DateTime? productionUpdatedAt;
  DateTime? _totalsAttemptAt;
  String? productionError;
  Future<void>? _totalsRequest;
  bool confirmationFromHistory = false;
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
  String? diagnosticsWarning;
  String? _storageIssue;
  bool _controlLoaded = false;
  int _controlRevision = 0;
  Future<void> _controlWrite = Future<void>.value();
  String get _pauseKey =>
      'desktop-recovery-paused:${ProductionMediaReader.origin}';

  String get recoveryStatus {
    if (_reader == null) return 'Sign in to recover local work';
    if (queueingRecovery) return 'Preparing recovery jobs';
    if (retryWorking) return recoveryStage;
    if (retriesPaused) return 'Recovery paused on this device';
    if (foregroundRunning) {
      return 'Recovery waits for the current processing bucket';
    }
    if (blockedReason != null) return blockedReason!;
    if (waitingForLock) {
      return 'Waiting for another app instance to finish processing';
    }
    if (scheduledRetries == 0) {
      return attention > 0
          ? 'Nothing scheduled. Use Retry failed to retry items needing attention.'
          : 'No local work to recover';
    }
    return dueJobs > 0
        ? '$scheduledImages images queued. One processing job runs at a time in Bucket.'
        : '$scheduledImages images waiting for their retry time. See Bucket for times and reasons.';
  }

  void acceptProductionTotals(MediaTotals? totals) {
    productionTotals = totals;
    productionUpdatedAt = totals == null ? null : DateTime.now();
    productionError = null;
    _changed();
  }

  Future<void> refreshProductionTotals({bool force = false}) async {
    if (_totalsRequest case final active?) return active;
    final reader = _reader;
    if (_disposed || reader == null) return;
    if (!force &&
        _totalsAttemptAt != null &&
        DateTime.now().difference(_totalsAttemptAt!) <
            const Duration(seconds: 30)) {
      return;
    }
    _totalsAttemptAt = DateTime.now();
    final task = () async {
      try {
        final totals = await reader.totals();
        if (!_disposed && _reader == reader) acceptProductionTotals(totals);
      } on ProductionMediaException catch (error) {
        if (_reader == reader) productionError = error.message;
      } catch (_) {
        if (_reader == reader) {
          productionError =
              'Production totals could not refresh. Showing the last snapshot.';
        }
      }
      _changed();
    }();
    _totalsRequest = task;
    try {
      await task;
    } finally {
      _totalsRequest = null;
    }
  }

  Future<int> retryFailed({String? key}) async {
    if (queueingRecovery ||
        retryWorking ||
        pool.syncing ||
        foregroundRunning ||
        _reader == null) {
      return 0;
    }
    queueingRecovery = true;
    _changed();
    RandomAccessFile? lock;
    var queued = 0;
    try {
      lock = await runs.tryLockProcessing();
      if (lock == null) {
        lastIssue =
            'Another app instance is processing. Retry when it has finished.';
        return 0;
      }
      final entries = await runs.recoveryEntries();
      for (final entry in entries.where(
        (e) =>
            (key == null ? e.nextAttemptAt == null : e.run.key == key) &&
            e.canRetry,
      )) {
        await runs.enqueueRecovery(entry);
        queued++;
      }
      lastRecoveryResult = queued > 0
          ? 'Queued $queued listing(s) for recovery on this device.'
          : 'No identifiable failed listings could be queued. Open Recovery to see the reasons.';
      lastIssue = null;
      await pool.record(LogLevel.info, lastRecoveryResult!);
      await refresh(force: true);
    } catch (_) {
      lastIssue = 'Could not save recovery jobs. Check the local workspace and try again.';
    } finally {
      await lock?.close();
      queueingRecovery = false;
      _changed();
    }
    if (queued > 0) setRecoveryPaused(false);
    return queued;
  }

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
      if (_ticking) _wakeRequested = true;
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
    var stage = 'free space';
    try {
      final disk = DiskMonitor(runs.database.workspace);
      freeBytes = await (sampleFreeBytes?.call() ?? disk.availableBytes());
      stage = 'local queue';
      final stats = await runs.pipelineStats();
      backlogBytes = stats.bytes;
      oldestWaiting = stats.oldest;
      stage = 'cached files';
      cachedBytes = await disk.directorySizeBytes(
        runs.database.workspace.originalsRootDir,
      );
      // Leave room for the next maximum-size original and archive preparation.
      final resumeBelow = (maximumBacklogBytes * 0.75).round();
      final limit =
          blockedReason == 'Waiting for uploads to release local storage'
          ? resumeBelow
          : maximumBacklogBytes;
      blockedReason = freeBytes! < minimumFreeBytes + maximumOriginalImageBytes
          ? 'Low free space on the workspace drive'
          : backlogBytes + cachedBytes >= limit
          ? 'Waiting for uploads to release local storage'
          : null;
      _sampledAt = DateTime.now();
      if (lastIssue == _storageIssue) lastIssue = null;
      _storageIssue = null;
    } catch (error) {
      if (stage == 'free space') freeBytes = null;
      final detail = error is FileSystemException
          ? 'Workspace files could not be inspected${error.osError == null ? '' : ' (OS error ${error.osError!.errorCode})'}'
          : error.runtimeType.toString().contains('Database')
          ? 'Local queue database could not be read'
          : 'Local storage check failed (${error.runtimeType})';
      blockedReason =
          '$detail during $stage check. Processing will recheck automatically.';
      lastIssue = blockedReason;
      _storageIssue = blockedReason;
      _changed();
      return;
    }
    try {
      recovery = await runs.recoveryEntries();
      attention = recovery
          .where(
            (entry) =>
                entry.nextAttemptAt == null &&
                (entry.run.status != 'Processing' ||
                    (!foregroundRunning && !retryWorking)),
          )
          .length;
      scheduledRetries = recovery.where((e) => e.nextAttemptAt != null).length;
      final db = await runs.database.database;
      final receipt = (await db.rawQuery(
        '''SELECT MAX(updated_at) AS latest,
        AVG(duration_ms) AS duration FROM desktop_upload_batches
        WHERE origin=? AND state='confirmed'
      ''',
        [ProductionMediaReader.origin],
      )).single;
      lastConfirmedAt = DateTime.tryParse(receipt['latest'] as String? ?? '');
      confirmationFromHistory = false;
      if (lastConfirmedAt == null) {
        final legacy = await db.query(
          'desktop_sync_events',
          columns: ['created_at'],
          where: "origin=? AND event LIKE 'VPS publication verified%production attachments committed%'",
          whereArgs: [ProductionMediaReader.origin],
          orderBy: 'created_at DESC',
          limit: 1,
        );
        lastConfirmedAt = DateTime.tryParse(
          legacy.firstOrNull?['created_at'] as String? ?? '',
        );
        confirmationFromHistory = lastConfirmedAt != null;
      }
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
      final output = (metrics['output'] as num?)?.toDouble();
      compressionPercent = original > 0 && output != null
          ? (1 - output / original) * 100
          : null;
      diagnosticsWarning = null;
    } catch (error) {
      // Historical metrics and recovery cards are not capacity checks.
      diagnosticsWarning =
          'Some pipeline details could not refresh (${error.runtimeType}). Processing can continue.';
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
    final idle = Completer<void>();
    _tickIdle = idle;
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
      unawaited(refreshProductionTotals());
      if (retriesPaused || foregroundRunning || blockedReason != null) return;
      final due = await runs.dueProcessingRetries();
      if (due.isEmpty) return;
      lock = await runs.tryLockProcessing();
      waitingForLock = lock == null;
      if (lock == null || foregroundRunning || _reader == null) return;
      final reader = _reader!;
      retryWorking = true;
      _changed();
      final item = due.first;
      activeRecoveryItem = item;
      activeRecovery = null;
      lastIssue = null;
      recoveryStage = 'Starting listing ${item.record.listingId}';
      lastRecoveryProgressAt = DateTime.now();
      await pool.record(
        LogLevel.info,
        'Recovery started for listing ${item.record.listingId}',
        item.record.listingId,
      );
      await runs.process(
        reader: reader,
        feed: item.feed,
        record: item.record,
        config: config,
        automaticRetry: true,
        paused: () => _disposed || retriesPaused || _reader != reader,
        onChanged: (run) {
          activeRecovery = run;
          lastRecoveryProgressAt = DateTime.now();
          _changed();
        },
        onStage: (stage) {
          recoveryStage = stage;
          lastRecoveryProgressAt = DateTime.now();
          _changed();
        },
      );
      lastRecoveryResult =
          'Listing ${item.record.listingId}: ${activeRecovery?.status ?? 'attempt finished'}';
      await pool.record(
        LogLevel.info,
        lastRecoveryResult!,
        item.record.listingId,
      );
      await pool.listingCompleted();
      await refresh(force: true);
      // Continue with other due work immediately, rather than adding a poll interval per listing.
      _wakeRequested = true;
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
      idle.complete();
      _changed();
      if (_wakeRequested && !_disposed && !retriesPaused) {
        _wakeRequested = false;
        unawaited(tick());
      }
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
