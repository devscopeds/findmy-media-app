import 'dart:io';

import 'package:flutter/foundation.dart';

import '../core/storage/storage_service.dart';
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
  DesktopSyncPool(this.runs);

  static const capacity = 1000;
  final DesktopImageRuns runs;
  final _origin = ProductionMediaReader.origin;
  List<LogEntry> logs = const [];
  int pending = 0;
  int unverified = 0;
  bool syncing = false;
  bool reverting = false;
  ProductionMediaReader? publisher;
  bool get canPublish => publisher?.canPublishArchive == true;
  int syncedImages = 0;
  bool _disposed = false;
  int syncTotal = 0;
  String? syncStatus;
  bool syncFailed = false;

  @override
  void dispose() {
    _disposed = true;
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
        if (committed.contains(run.mediaId(slot))) continue;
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
          mediaId: run.mediaId(slot),
          title: run.title,
          listingId: run.listingId,
          runKey: run.key,
          slot: int.parse(slot),
          source: source.cast<String, String>(),
          variants: variants,
        ));
        if (pool.length == capacity) return pool;
      }
    }
    return pool;
  }

  Future<void> listingCompleted() async {
    if (_disposed) return;
    await _refreshCounts();
    _changed();
    if (pending >= capacity && canPublish) await syncNow();
  }

  Future<void> revertProcessing() async {
    if (syncing || reverting || _disposed) return;
    reverting = true;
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

  Future<void> syncNow() async {
    final reader = publisher;
    if (syncing || reverting || _disposed || reader == null) {
      return;
    }
    syncing = true;
    syncFailed = false;
    syncedImages = 0;
    syncTotal = pending.clamp(0, capacity);
    _showSyncStatus('Checking images ready to sync…');
    var reference = '';
    try {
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
      final images = await items();
      syncTotal = images.length;
      if (images.isEmpty) {
        await _refreshCounts();
        _showSyncStatus('No verified images are ready to sync.');
        return;
      }

      final batches = <String, List<SyncPoolItem>>{};
      for (final image in images) {
        batches.putIfAbsent(image.runKey, () => []).add(image);
      }
      final packer = ZipService(
        workspace: runs.database.workspace,
        storage: const StorageService(),
      );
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
      final zip = await packer.packageFiles(
        jobId: 'sync-archive',
        allocatedImages: {
          for (final image in images) image.mediaId: image.variants,
        },
      );
      if (_disposed) return;
      reference = zip.sha256Digest.substring(0, 16);
      _showSyncStatus('Uploading ZIP and waiting for production confirmation…');
      final committed = await reader.publishArchive(
        file: File(zip.zipPath),
        digest: zip.sha256Digest,
        listings: listings,
        expectedIds: images.map((image) => image.mediaId).toSet(),
      );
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
      syncedImages = images.length;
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
    } on ProductionMediaException catch (error) {
      await _showFailure(error.message, reference);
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
      syncing = false;
      _changed();
    }
  }

  Future<void> _showFailure(String message, String reference) async {
    syncFailed = true;
    _showSyncStatus('Sync stopped. $message');
    try {
      await record(LogLevel.warn, syncStatus!, reference);
    } catch (_) {
      // The inline error is still available if the local log cannot be written.
    }
  }
}
