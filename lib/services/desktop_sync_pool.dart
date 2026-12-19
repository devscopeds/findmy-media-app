import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../core/storage/storage_service.dart';
import '../core/storage/workspace_manager.dart';
import '../core/database/repositories/settings_repository.dart';
import '../models/service_state.dart';
import 'desktop_image_runs.dart';
import 'production_media_reader.dart';
import 'zip_service.dart';

typedef SyncPoolItem = ({
  String mediaId,
  String title,
  String listingId,
  String runKey,
  int slot,
  Map<String, String> source,
  List<ZipVariant> variants,
});

class DesktopSyncPool extends ChangeNotifier {
  DesktopSyncPool(
    this.runs, {
    this.retryBaseDelay = const Duration(seconds: 30),
    this.uploadInterval = const Duration(seconds: 13),
  });

  final Duration retryBaseDelay;
  final Duration uploadInterval;
  final _retryRandom = math.Random();
  Timer? _automaticTimer;
  int _retryAttempt = 0;
  String? lastSyncError;
  DateTime? nextRetryAt;

  static const capacity = 500;
  int batchSize = capacity;
  bool _settingsLoaded = false;
  String? settingsError;
  String get settingsKey =>
      'desktop-production-sync:${ProductionMediaReader.origin}';

  Future<void> loadSettings() async {
    final raw = await SettingsRepository(runs.database).getSetting(settingsKey);
    if (raw != null) {
      final saved = jsonDecode(raw) as Map;
      final size = saved['imagesPerBatch'];
      if (size is int && size >= 1 && size <= capacity) batchSize = size;
    }
    _settingsLoaded = true;
    _scheduleAutomatic();
    _changed();
  }

  Future<void> setBatchSize(int images) async {
    if (images < 1 || images > capacity) {
      throw RangeError.range(images, 1, capacity);
    }
    await SettingsRepository(runs.database)
        .setSetting(settingsKey, jsonEncode({'imagesPerBatch': images}));
    batchSize = images;
    _settingsLoaded = true;
    settingsError = null;
    if (nextRetryAt == null) {
      _automaticTimer?.cancel();
      _automaticTimer = null;
    }
    _scheduleAutomatic();
    _changed();
  }

  final _uploadClock = Stopwatch()..start();
  Duration? _lastUploadStarted;
  final DesktopImageRuns runs;
  final _origin = ProductionMediaReader.origin;
  List<LogEntry> logs = const [];
  int pending = 0;
  Set<String> _activeBatchIds = const {};
  int get waitingForNextBatch =>
      (pending - _activeBatchIds.length).clamp(0, pending);
  bool _autoRequested = false;
  int unverified = 0;
  bool syncing = false;
  bool reverting = false;
  ProductionMediaReader? _publisher;
  ProductionMediaReader? get publisher => _publisher;
  set publisher(ProductionMediaReader? value) {
    if (identical(value, _publisher)) return;
    _automaticTimer?.cancel();
    _automaticTimer = null;
    nextRetryAt = null;
    _retryAttempt = 0;
    _publisher = value;
    syncFailed = false;
    lastSyncError = null;
    _scheduleAutomatic();
  }

  void _scheduleAutomatic() {
    if (_disposed ||
        syncing ||
        reverting ||
        syncFailed ||
        publisher == null ||
        !_settingsLoaded ||
        pending < batchSize ||
        _automaticTimer != null) {
      return;
    }
    _automaticTimer = Timer(Duration.zero, () {
      _automaticTimer = null;
      unawaited(syncNow(automatic: true));
    });
  }

  void _scheduleRetry(ProductionMediaReader reader, Duration? serverDelay) {
    if (_disposed || publisher != reader) return;
    final multiplier = 1 << _retryAttempt.clamp(0, 4);
    _retryAttempt++;
    var delay = retryBaseDelay * multiplier;
    delay += Duration(
      milliseconds: (_retryRandom.nextDouble() * delay.inMilliseconds * 0.2)
          .round(),
    );
    if (delay > const Duration(minutes: 5)) delay = const Duration(minutes: 5);
    if (serverDelay != null && serverDelay > delay) delay = serverDelay;
    nextRetryAt = DateTime.now().add(delay);
    _showSyncStatus(
      'Retrying the previous upload in ${delay.inSeconds}s. ${lastSyncError ?? 'The previous upload was interrupted.'} Images are saved locally.',
    );
    _automaticTimer?.cancel();
    _automaticTimer = Timer(delay, () {
      _automaticTimer = null;
      nextRetryAt = null;
      unawaited(syncNow());
    });
  }

  bool get canPublish => publisher?.canPublishArchive == true;
  int syncedImages = 0;
  bool _disposed = false;
  int syncTotal = 0;
  String? syncStatus;
  bool syncFailed = false;

  @override
  void dispose() {
    _disposed = true;
    _automaticTimer?.cancel();
    super.dispose();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  Future<void> _refreshCounts() async {
    final total = await runs.countUploadImages();
    pending = await runs.countUploadImages(verifiedOnly: true);
    unverified = (total - pending).clamp(0, total);
  }

  Future<void> refresh() async {
    await loadSettings();
    if (!syncing) await runs.requeueUnavailableOutputs();
    await _refreshCounts();
    final db = await runs.database.database;
    final rows = await db.query(
      'desktop_sync_events',
      where: 'origin = ?',
      whereArgs: [_origin],
      orderBy: 'id DESC',
      limit: 500,
    );
    logs = [
      for (final row in rows)
        LogEntry(
          time: (row['created_at'] as String)
              .replaceFirst('T', ' ')
              .split('.')
              .first,
          level: LogLevel.values.byName(row['severity'] as String),
          event: row['event'] as String,
          jobId: row['reference'] as String,
        ),
    ];
    _scheduleAutomatic();
    _changed();
  }

  Future<void> record(
    LogLevel level,
    String event, [
    String reference = '',
  ]) async {
    await runs.database.transaction((txn) async {
      final id = await txn.insert('desktop_sync_events', {
        'origin': _origin,
        'created_at': DateTime.now().toIso8601String(),
        'severity': level.name,
        'event': event,
        'reference': reference,
      });
      if (id > 5000) {
        await txn.delete(
          'desktop_sync_events',
          where: 'id <= ?',
          whereArgs: [id - 5000],
        );
      }
    });
    if (_disposed) return;
    logs = [
      LogEntry(
        time: DateTime.now()
            .toIso8601String()
            .replaceFirst('T', ' ')
            .split('.')
            .first,
        level: level,
        event: event,
        jobId: reference,
      ),
      ...logs.take(499),
    ];
    _changed();
  }

  Future<List<SyncPoolItem>> items() async {
    final pool = <SyncPoolItem>[];
    final candidates = await runs.uploadCandidates(verifiedOnly: true);
    final committed = await runs.committedIds([
      for (final run in candidates) ...run.mediaIds.values,
    ]);
    for (final run in candidates) {
      for (final slot in run.outputs.keys) {
        final mediaId = run.mediaId(slot);
        if (committed.contains(mediaId) || _activeBatchIds.contains(mediaId)) {
          continue;
        }
        final source = run.outputs[slot]!.first['source'];
        if (source is! Map ||
            source['proof'] is! String ||
            (source['proof'] as String).isEmpty) {
          continue;
        }
        final variants = [
          for (final row in run.outputs[slot]!)
            (
              name: row['name'] as String,
              path: row['path'] as String,
              bytes: row['bytes'] as int,
              sha256: row['sha256'] as String,
            ),
        ];
        pool.add((
          mediaId: mediaId,
          title: run.title,
          listingId: run.listingId,
          runKey: run.key,
          slot: int.parse(slot),
          source: source.cast<String, String>(),
          variants: variants,
        ));
        if (pool.length == batchSize) return pool;
      }
    }
    return pool;
  }

  Future<void> listingCompleted() async {
    if (_disposed) return;
    if (!_settingsLoaded) await loadSettings();
    await _refreshCounts();
    _changed();
    if (pending >= batchSize &&
        canPublish &&
        !syncFailed &&
        nextRetryAt == null) {
      _automaticTimer?.cancel();
      _automaticTimer = null;
      if (syncing) {
        _autoRequested = true;
      } else {
        unawaited(syncNow(automatic: true));
      }
    }
    _scheduleAutomatic();
  }

  Future<void> revertProcessing() async {
    if (syncing || reverting || _disposed) return;
    reverting = true;
    _automaticTimer?.cancel();
    _automaticTimer = null;
    nextRetryAt = null;
    _changed();
    try {
      await runs.returnUnverifiedRuns(includeVerified: true);
      await refresh();
      syncStatus = null;
      syncTotal = 0;
      syncedImages = 0;
      syncFailed = false;
    } finally {
      reverting = false;
      _changed();
    }
  }

  void _showSyncStatus(String message) {
    syncStatus = message;
    _changed();
  }

  Future<void> syncNow({bool automatic = false}) async {
    final reader = publisher;
    if (syncing || reverting || _disposed || reader == null) {
      return;
    }
    _automaticTimer?.cancel();
    _automaticTimer = null;
    nextRetryAt = null;
    syncing = true;
    Duration? retryDelay;
    var shouldRetry = false;
    RandomAccessFile? uploadLock;
    _autoRequested = false;
    syncFailed = false;
    syncedImages = 0;
    final limit = batchSize;
    syncTotal = pending.clamp(0, limit);
    _showSyncStatus('Checking images ready to sync…');
    var reference = '';
    try {
      await loadSettings();
      if (!runs.database.inMemory) {
        final file = File(
          '${runs.database.workspace.dataDir}${Platform.pathSeparator}desktop-upload.lock',
        );
        await file.parent.create(recursive: true);
        uploadLock = await file.open(mode: FileMode.append);
        try {
          await uploadLock.lock();
        } on FileSystemException {
          shouldRetry = true;
          _showSyncStatus(
            'Another app instance is uploading. Waiting to retry.',
          );
          return;
        }
      }
      if (!reader.canPublishArchive) {
        _showSyncStatus('Checking production sync availability…');
        await reader.refreshCapabilities();
        if (!reader.canPublishArchive) {
          throw const ProductionMediaException(
            'Production does not yet accept single-ZIP sync. Your images are still ready to upload.',
          );
        }
      }
      await runs.requeueUnavailableOutputs();
      var requireFullBatch = automatic;
      while (!_disposed && publisher == reader) {
        final images = await items();
        if (requireFullBatch && images.length < batchSize) {
          await _refreshCounts();
          if (syncedImages == 0) {
            syncTotal = 0;
            _showSyncStatus('Waiting for $batchSize ready images.');
          }
          return;
        }
        if (images.isEmpty) {
          await _refreshCounts();
          _showSyncStatus('No verified images are ready to sync.');
          return;
        }

        _activeBatchIds = images.map((image) => image.mediaId).toSet();
        syncTotal = images.length;
        syncedImages = 0;
        final batches = <String, List<SyncPoolItem>>{};
        for (final image in images) {
          batches.putIfAbsent(image.runKey, () => []).add(image);
        }
        final listings = <Map<String, Object>>[];
        for (final batch in batches.values) {
          final source = Map<String, String>.of(batch.first.source)
            ..remove('proof');
          if (batch.any(
            (image) => !mapEquals(
              Map<String, String>.of(image.source)..remove('proof'),
              source,
            ),
          )) {
            throw const ProductionMediaException(
              'A listing has inconsistent production source IDs. Reprocess the listing.',
            );
          }
          listings.add({
            'source': source,
            'images': [
              for (final image in batch)
                {
                  'mediaId': image.mediaId,
                  'slot': image.slot,
                  'proof': image.source['proof']!,
                },
            ],
          });
        }
        _showSyncStatus('Preparing one ZIP for ${images.length} images…');
        final allocation = {
          for (final image in images) image.mediaId: image.variants,
        };
        final workspacePath = runs.database.workspace.rootPath;
        final zip = await _packageArchive(workspacePath, allocation);
        if (_disposed || publisher != reader) return;
        reference = zip.sha256Digest.substring(0, 16);
        final previousUpload = _lastUploadStarted;
        if (previousUpload != null) {
          final wait = uploadInterval - (_uploadClock.elapsed - previousUpload);
          if (wait > Duration.zero) {
            _showSyncStatus('ZIP ready. Waiting for the next upload window…');
            await Future<void>.delayed(wait);
          }
        }
        if (_disposed || publisher != reader) return;
        _lastUploadStarted = _uploadClock.elapsed;
        final uploadTime = Stopwatch()..start();
        await runs.recordUploadBatch(
          zip.sha256Digest,
          images.length,
          zip.sizeBytes,
          state: 'uploading',
        );
        _showSyncStatus('Uploading one ZIP for $syncTotal images…');
        final Set<String> committed;
        try {
          committed = await reader.publishArchive(
            file: File(zip.zipPath),
            digest: zip.sha256Digest,
            listings: listings,
            expectedIds: _activeBatchIds,
            onArchiveSent: () => _showSyncStatus(
              'ZIP sent. Waiting for production to confirm $syncTotal images…',
            ),
          );
        } on ArchiveListingConflict catch (error) {
          final keys = images
              .where((image) => error.mediaIds.contains(image.mediaId))
              .map((image) => image.runKey)
              .toSet();
          if (keys.isEmpty) rethrow;
          await runs.requeueConflictingRuns(keys);
          for (final key in keys) {
            final image = images.firstWhere((image) => image.runKey == key);
            await runs.scheduleProcessingRetry((
              feed: MediaFeed.values.firstWhere(
                (feed) => feed.route == image.source['vertical'],
              ),
              record: MediaReportRecord.fromJson({
                'external_id': image.source['id'],
                'provider': image.source['provider'],
                'public_source_id': image.listingId,
                'listing_slug': image.title.replaceAll(' ', '-'),
                'image_total': 5,
              }),
            ), 'Production source changed. Downloading current originals.');
          }
          await _refreshCounts();
          await record(
            LogLevel.warn,
            'Returned ${keys.length} listings to Pending because their production images changed.',
            reference,
          );
          _activeBatchIds = const {};
          await File(zip.zipPath).delete();
          if (pending == 0) {
            syncTotal = 0;
            _showSyncStatus('Conflicting listings were returned to Media.');
            return;
          }
          continue;
        }
        _showSyncStatus('Saving the production receipt…');
        if (committed.length != images.length ||
            images.any((image) => !committed.contains(image.mediaId))) {
          throw const ProductionMediaException(
            'The archive receipt was incomplete.',
          );
        }
        await runs.saveArchiveCommit({
          for (final entry in batches.entries)
            entry.key: entry.value.map((image) => image.mediaId).toList(),
        }, zip.sha256Digest);
        await runs.recordUploadBatch(
          zip.sha256Digest,
          images.length,
          zip.sizeBytes,
          state: 'confirmed',
          durationMs: uploadTime.elapsedMilliseconds,
        );
        syncedImages = images.length;
        _retryAttempt = 0;
        lastSyncError = null;
        _activeBatchIds = const {};
        String? cleanupWarning;
        try {
          await File(zip.zipPath).delete();
        } on FileSystemException {
          cleanupWarning =
              'Production committed. The local ZIP could not be removed.';
        }
        await _refreshCounts();
        await record(
          LogLevel.info,
          'VPS publication verified and production attachments committed for $syncedImages images',
          reference,
        );
        if (cleanupWarning != null) {
          await record(LogLevel.warn, cleanupWarning, reference);
        }
        _showSyncStatus('Sync complete.');
        requireFullBatch = true;
      }
    } on ProductionMediaException catch (error) {
      shouldRetry = error.retryable && !error.needsSignIn;
      retryDelay = error.retryAfter;
      await _showFailure(error.message, reference);
    } on SocketException {
      shouldRetry = true;
      await _showFailure('The network connection was lost.', reference);
    } on HttpException {
      shouldRetry = true;
      await _showFailure('The upload connection was interrupted.', reference);
    } on TimeoutException {
      shouldRetry = true;
      await _showFailure('The upload connection timed out.', reference);
    } on FormatException catch (error) {
      await _showFailure(error.message, reference);
    } on FileSystemException {
      await _showFailure(
        'Check the local image files and available disk space.',
        reference,
      );
    } catch (_) {
      await _showFailure(
        'The remaining images are still local. Try Sync now again.',
        reference,
      );
    } finally {
      await uploadLock?.close();
      syncing = false;
      _activeBatchIds = const {};
      final startNext =
          _autoRequested &&
          pending >= batchSize &&
          !syncFailed &&
          !_disposed &&
          publisher == reader;
      _autoRequested = false;
      _changed();
      if (shouldRetry) {
        _scheduleRetry(reader, retryDelay);
      } else if (startNext) {
        unawaited(syncNow(automatic: true));
      } else {
        _scheduleAutomatic();
      }
    }
  }

  static Future<ZipPackageResult> _packageArchive(
    String workspacePath,
    Map<String, List<ZipVariant>> allocation,
  ) => Isolate.run(
    () => ZipService(
      workspace: WorkspaceManager(customRootPath: workspacePath),
      storage: const StorageService(),
    ).packageFiles(jobId: 'sync-archive', allocatedImages: allocation),
  );

  Future<void> _showFailure(String message, String reference) async {
    syncFailed = true;
    lastSyncError = message;
    _showSyncStatus('Sync stopped. $message');
    try {
      await record(LogLevel.warn, syncStatus!, reference);
    } catch (_) {
      // The inline error is still available if the local log cannot be written.
    }
  }
}
