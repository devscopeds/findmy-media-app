import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../core/database/database_service.dart';
import '../core/storage/storage_service.dart';
import '../models/media_service_id.dart';
import '../models/processing_config.dart';
import '../models/service_state.dart';
import '../models/recovery_entry.dart';
import 'image_processing/native_image_processor.dart';
import 'image_processing/seo_naming.dart';
import 'production_media_reader.dart';
import 'zip_service.dart';

typedef DesktopVariant = ({String name, String path, int width, int height});

class DesktopImageRun {
  DesktopImageRun.fromRow(Map<String, Object?> row)
    : key = row['key'] as String,
      title = row['title'] as String,
      status =
          row['status'] == 'Retry needed' &&
              row['error'] == _legacyUnverifiedError
          ? 'Pending'
          : row['status'] as String,
      expected = row['expected'] as int,
      error =
          row['status'] == 'Retry needed' &&
              row['error'] == _legacyUnverifiedError
          ? null
          : row['error'] as String?,
      _savedTimestamp = row['updated_at'] as String,
      mediaIds = (jsonDecode(row['media_ids'] as String) as Map)
          .cast<String, String>(),
      listingId = (row['listing_id'] as String?) ?? '',
      sourceId = (row['source_id'] as String?) ?? '',
      outputs = (jsonDecode(row['outputs'] as String) as Map)
          .cast<String, List<dynamic>>();

  static const _legacyUnverifiedError =
      'Reprocess to verify the production source.';

  final String key;
  final String title;
  final String status;
  final int expected;
  final String? error;
  final String _savedTimestamp;
  DateTime get updatedAt => DateTime.parse(_savedTimestamp);
  final Map<String, List<dynamic>> outputs;
  final Map<String, String> mediaIds;
  final String listingId;
  final String sourceId;

  bool get isProcessed =>
      status == 'Processed locally' ||
      status == 'Synced to production' ||
      status == 'Skipped images';

  int get completed => outputs.length;

  String mediaId(String slot) => mediaIds[slot]!;

  String remoteUrl(String slot, String variantName) {
    final id = mediaIds[slot];
    if (id == null || id.isEmpty) return '';
    final base = variantName.replaceAll(RegExp(r'\.[^.]+$'), '');
    final seoName = seoVariantFilename(seoSlug(title), base);
    return 'https://media.findmy.co.za/$id/$seoName';
  }

  List<DesktopVariant> variants(String slot) => [
    for (final row in outputs[slot] ?? const [])
      (
        name: row['name'] as String,
        path: row['path'] as String,
        width: row['width'] as int,
        height: row['height'] as int,
      ),
  ];
}

typedef DesktopBatchItem = ({MediaFeed feed, MediaReportRecord record});

class DesktopImageRuns {
  DesktopImageRuns(this.database);
  final DatabaseService database;
  Future<bool> Function(bool Function() cancelled)? waitForCapacity;

  Future<List<RecoveryEntry>> recoveryEntries() async {
    await enforceRetryBudget();
    final rows = await (await database.database).rawQuery(
      '''
      SELECT r.*, q.candidate AS retry_candidate, q.attempts AS retry_attempts,
        q.next_attempt_at AS retry_at, q.error AS retry_error
      FROM desktop_image_runs r LEFT JOIN desktop_processing_retries q
        ON q.key=r.key AND q.origin=r.origin
      WHERE r.origin=? AND (r.status IN ('Retry needed','Waiting','Paused','Skipped images')
        OR (r.status IN ('Processed locally','Synced to production') AND r.error IS NOT NULL)
        OR (r.status='Pending' AND (q.key IS NOT NULL OR r.outputs <> '{}'))
        OR r.status='Processing')
      ORDER BY CASE WHEN q.next_attempt_at IS NOT NULL THEN 0 ELSE 1 END,
        q.next_attempt_at, r.updated_at DESC
      LIMIT 500
    ''',
      [ProductionMediaReader.origin],
    );
    return [
      for (final row in rows)
        () {
          final run = DesktopImageRun.fromRow(row);
          DesktopBatchItem? candidate;
          final saved = row['retry_candidate'] as String?;
          if (saved != null) {
            try {
              final data = jsonDecode(saved) as Map;
              final item = (
                feed: MediaFeed.values.byName(data['feed'] as String),
                record: MediaReportRecord.fromJson(data),
              );
              if (keyFor(item.feed, item.record) == run.key) candidate = item;
            } catch (_) {
              /* Legacy rows are reconstructed below when identifiable. */
            }
          }
          if (candidate == null &&
              run.sourceId.isNotEmpty &&
              run.listingId.isNotEmpty) {
            const providers = {
              MediaFeed.property: ['prop data', 'entegral'],
              MediaFeed.cars: ['cms', 'ix', 'auto slm'],
              MediaFeed.events: ['quicket'],
            };
            for (final entry in providers.entries) {
              for (final provider in entry.value) {
                final record = MediaReportRecord.fromJson({
                  'external_id': run.sourceId,
                  'provider': provider,
                  'public_source_id': run.listingId,
                  'listing_slug': run.title.replaceAll(' ', '-'),
                  'image_total': run.expected.clamp(1, 5),
                });
                if (keyFor(entry.key, record) == run.key) {
                  candidate = (feed: entry.key, record: record);
                }
              }
            }
          }
          return RecoveryEntry(
            run: run,
            candidate: candidate,
            attempts: row['retry_attempts'] as int? ?? 0,
            nextAttemptAt: DateTime.tryParse(row['retry_at'] as String? ?? ''),
            reason:
                row['retry_error'] as String? ??
                run.error ??
                'Processing was interrupted.',
          );
        }(),
    ];
  }

  Future<void> enqueueRecovery(RecoveryEntry entry) async {
    final item = entry.candidate;
    if (item == null) {
      throw StateError(
        'Source identifiers are unavailable. Open this listing in Media.',
      );
    }
    // Reuse only checkpoints whose files belong to this workspace, never another PC.
    final expectedRoot = p.join(
      database.workspace.processedRootDir,
      'desktop',
      entry.run.key,
    );
    final foreign = entry.run.outputs.values
        .expand((v) => v)
        .any(
          (v) =>
              v is! Map ||
              v['path'] is! String ||
              !p.isWithin(expectedRoot, v['path'] as String),
        );
    await database.transaction((txn) async {
      final updated = await txn.update(
        'desktop_image_runs',
        {
          'status': 'Retry needed',
          'error': null,
          if (foreign) 'outputs': '{}',
          if (foreign) 'media_ids': '{}',
        },
        where: "origin=? AND key=? AND (status IN ('Retry needed','Waiting','Paused','Pending','Processing','Skipped images') OR (status IN ('Processed locally','Synced to production') AND error IS NOT NULL))",
        whereArgs: [ProductionMediaReader.origin, entry.run.key],
      );
      if (updated != 1) {
        throw StateError('This listing no longer needs recovery.');
      }
      await txn.insert('desktop_processing_retries', {
        'key': entry.run.key,
        'origin': ProductionMediaReader.origin,
        'candidate': jsonEncode(serializeItem(item)),
        'attempts': 0,
        'next_attempt_at': DateTime.now().toUtc().toIso8601String(),
        'error': 'Queued by user',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  static Map<String, Object> serializeItem(DesktopBatchItem item) => {
    'feed': item.feed.name,
    'external_id': item.record.sourceId,
    'provider': item.record.provider,
    'public_source_id': item.record.listingId,
    'listing_slug': item.record.listingSlug,
    'image_total': item.record.expected,
  };

  Future<void> clearProcessingRetry(String key) async {
    await (await database.database).delete(
      'desktop_processing_retries',
      where: 'origin = ? AND key = ?',
      whereArgs: [ProductionMediaReader.origin, key],
    );
  }

  Future<void> scheduleProcessingRetry(
    DesktopBatchItem item,
    String error, {
    Duration? retryAfter,
    bool retryable = true,
  }) async {
    final db = await database.database;
    final key = keyFor(item.feed, item.record);
    final rows = await db.query(
      'desktop_processing_retries',
      where: 'origin = ? AND key = ?',
      whereArgs: [ProductionMediaReader.origin, key],
    );
    final attempts = (rows.firstOrNull?['attempts'] as int? ?? 0) + 1;
    var delay = Duration(seconds: 30 * (1 << (attempts - 1).clamp(0, 4)));
    if (retryAfter != null && retryAfter > delay) delay = retryAfter;
    await db.insert('desktop_processing_retries', {
      'key': key,
      'origin': ProductionMediaReader.origin,
      'candidate': jsonEncode(serializeItem(item)),
      'attempts': attempts,
      'next_attempt_at': retryable && attempts < 2
          ? DateTime.now().toUtc().add(delay).toIso8601String()
          : null,
      'error': error,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<DesktopBatchItem>> dueProcessingRetries({DateTime? now}) async {
    await enforceRetryBudget();
    final rows = await (await database.database).rawQuery(
      '''
      SELECT q.candidate FROM desktop_processing_retries q
      JOIN desktop_image_runs r ON r.key=q.key AND r.origin=q.origin
      WHERE q.origin=? AND q.next_attempt_at <= ? AND r.status IN ('Retry needed','Paused','Pending','Waiting','Processing')
      ORDER BY q.next_attempt_at LIMIT 20
    ''',
      [
        ProductionMediaReader.origin,
        (now ?? DateTime.now()).toUtc().toIso8601String(),
      ],
    );
    return [
      for (final row in rows)
        () {
          final data = jsonDecode(row['candidate'] as String) as Map;
          return (
            feed: MediaFeed.values.byName(data['feed'] as String),
            record: MediaReportRecord.fromJson(data),
          );
        }(),
    ];
  }

  Future<void> enforceRetryBudget() async {
    await (await database.database).rawUpdate(
      '''
      UPDATE desktop_processing_retries SET next_attempt_at=NULL
      WHERE origin=? AND attempts>=2 AND next_attempt_at IS NOT NULL
    ''',
      [ProductionMediaReader.origin],
    );
  }

  Future<({int bytes, DateTime? oldest, int attention, int retrying})>
  pipelineStats() async {
    final db = await database.database;
    final data = (await db.rawQuery(
      '''
      SELECT COALESCE(SUM(json_extract(variant.value, '\$.bytes')), 0) AS bytes,
        MIN(r.updated_at) AS oldest
      FROM desktop_image_runs r, json_each(r.outputs) output,
        json_each(output.value) variant
      JOIN json_each(r.media_ids) media ON media.key=output.key
      WHERE r.origin=? AND r.status <> 'Synced to production'
        AND NOT EXISTS (SELECT 1 FROM desktop_committed_media c
          WHERE c.origin=r.origin AND c.media_id=media.value)
    ''',
      [ProductionMediaReader.origin],
    )).single;
    final attention =
        (await db.rawQuery(
              '''SELECT COUNT(*) AS count
      FROM desktop_image_runs r WHERE r.origin=? AND r.status IN ('Retry needed','Waiting')
        AND NOT EXISTS (SELECT 1 FROM desktop_processing_retries q
          WHERE q.key=r.key AND q.origin=r.origin AND q.next_attempt_at IS NOT NULL)
    ''',
              [ProductionMediaReader.origin],
            )).single['count']
            as int;
    final retrying =
        (await db.rawQuery(
              '''SELECT COUNT(*) AS count
      FROM desktop_processing_retries q JOIN desktop_image_runs r ON r.key=q.key AND r.origin=q.origin
      WHERE q.origin=? AND q.next_attempt_at IS NOT NULL AND r.status IN ('Retry needed','Paused')
    ''',
              [ProductionMediaReader.origin],
            )).single['count']
            as int;
    return (
      bytes: (data['bytes'] as num).toInt(),
      oldest: DateTime.tryParse(data['oldest'] as String? ?? ''),
      attention: attention,
      retrying: retrying,
    );
  }

  Future<void> recordUploadBatch(
    String digest,
    int images,
    int bytes, {
    required String state,
    int? durationMs,
  }) async {
    final db = await database.database;
    final now = DateTime.now().toUtc().toIso8601String();
    await db.rawInsert(
      '''INSERT INTO desktop_upload_batches
      (digest,origin,images,bytes,attempts,state,updated_at,duration_ms)
      VALUES (?,?,?,?,1,?,?,?) ON CONFLICT(digest) DO UPDATE SET
        attempts=attempts+CASE WHEN excluded.state='uploading' THEN 1 ELSE 0 END,
        state=excluded.state, updated_at=excluded.updated_at, duration_ms=excluded.duration_ms
    ''',
      [
        digest,
        ProductionMediaReader.origin,
        images,
        bytes,
        state,
        now,
        durationMs,
      ],
    );
    await db.rawDelete(
      '''DELETE FROM desktop_upload_batches WHERE digest IN (
      SELECT digest FROM desktop_upload_batches WHERE origin=?
      ORDER BY updated_at DESC LIMIT -1 OFFSET 1000)
    ''',
      [ProductionMediaReader.origin],
    );
  }

  String get _lastRunnerPath =>
      p.join(database.workspace.dataDir, 'desktop-last-run.json');

  Future<DesktopRunnerStats?> readLastRunner() async {
    if (database.inMemory) return null;
    try {
      final data = jsonDecode(await File(_lastRunnerPath).readAsString());
      if (data
          case {
            'images': final int images,
            'retries': final int retries,
            'elapsedMicros': final int elapsed,
          }
          when images >= 0 && retries >= 0 && elapsed >= 0) {
        return (
          images: images,
          retries: retries,
          elapsed: Duration(microseconds: elapsed),
        );
      }
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
    return null;
  }

  Future<void> saveLastRunner(DesktopRunnerStats stats) async {
    if (database.inMemory) return;
    await const StorageService().writeBytesAtomic(
      _lastRunnerPath,
      utf8.encode(
        jsonEncode({
          'images': stats.images,
          'retries': stats.retries,
          'elapsedMicros': stats.elapsed.inMicroseconds,
        }),
      ),
    );
  }

  static String keyFor(MediaFeed feed, MediaReportRecord record) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            ProductionMediaReader.origin,
            feed.route,
            record.provider,
            record.sourceId,
          ]),
        ),
      )
      .toString();

  static const batchLimit = 20;

  static int batchImageCount(Iterable<DesktopBatchItem> items) =>
      items.fold(0, (total, item) => total + item.record.bucketImageCount);

  Future<RandomAccessFile?> tryLockProcessing() async {
    await database.database;
    final lockPath = p.join(
      database.workspace.dataDir,
      'desktop-processing.lock',
    );
    await Directory(p.dirname(lockPath)).create(recursive: true);
    final handle = await File(lockPath).open(mode: FileMode.append);
    try {
      return await handle.lock();
    } on FileSystemException {
      await handle.close();
      return null;
    }
  }

  String _batchOrigin(bool prefetch) => prefetch
      ? '${ProductionMediaReader.origin}#prefetch'
      : ProductionMediaReader.origin;

  Directory _originals(String key) =>
      Directory(database.workspace.originalsDir('desktop-$key'));

  File _readyMarker(String key) => File(p.join(_originals(key).path, 'ready'));

  int cachedOriginalCount(DesktopBatchItem item) {
    try {
      return _readyMarker(keyFor(item.feed, item.record))
          .readAsStringSync()
          .split(',')
          .where((slot) => int.tryParse(slot) != null)
          .length;
    } on FileSystemException {
      return 0;
    }
  }

  bool originalsReady(DesktopBatchItem item) =>
      _readyMarker(keyFor(item.feed, item.record)).existsSync();

  Future<bool> cacheOriginals(
    ProductionMediaReader reader,
    DesktopBatchItem item,
    bool Function() stopping,
  ) async {
    final key = keyFor(item.feed, item.record);
    if (originalsReady(item)) return true;
    final slots = await reader.pendingSlots(item.feed, item.record);
    if (slots.isEmpty) return false;
    for (final slot in slots) {
      if (stopping()) return false;
      await _original(
        reader,
        item.feed,
        item.record,
        key,
        slot,
        cancelled: stopping,
      );
    }
    await _readyMarker(key).writeAsString(slots.join(','), flush: true);
    return true;
  }

  Future<File> _original(
    ProductionMediaReader reader,
    MediaFeed feed,
    MediaReportRecord record,
    String key,
    int slot, {
    bool Function()? cancelled,
    void Function(String)? onStatus,
  }) async {
    final directory = Directory(p.join(_originals(key).path, '$slot'));
    await directory.create(recursive: true);
    final proof = File(p.join(directory.path, 'download.proof'));
    final canReuse = !reader.supportsImageProofs || await proof.exists();
    for (final extension in ['jpg', 'png', 'avif', 'tif']) {
      final cached = File(p.join(directory.path, 'original.$extension'));
      if (!await cached.exists()) continue;
      if (canReuse && await cached.length() > 0) return cached;
      await cached.delete();
    }
    if (await proof.exists()) await proof.delete();
    final gate = waitForCapacity;
    if (gate != null && !await gate(cancelled ?? () => false)) {
      throw const LocalCapacityPaused();
    }
    final download = await reader.saveOriginal(
      feed,
      record,
      slot,
      File(p.join(directory.path, 'download')),
      onStatus: onStatus,
    );
    return download.rename(
      p.join(directory.path, 'original${p.extension(download.path)}'),
    );
  }

  Future<void> clearOriginals(DesktopBatchItem item) async {
    final directory = _originals(keyFor(item.feed, item.record));
    if (await directory.exists()) await directory.delete(recursive: true);
  }

  Future<List<DesktopBatchItem>> restoreBatch({bool prefetch = false}) async {
    final db = await database.database;
    final rows = await db.query(
      'desktop_media_batches',
      where: 'origin = ?',
      whereArgs: [_batchOrigin(prefetch)],
    );
    if (rows.isEmpty) return [];
    final items = jsonDecode(rows.single['candidates'] as String) as List;
    return [
      for (final item in items)
        (
          feed: MediaFeed.values.byName(item['feed'] as String),
          record: MediaReportRecord.fromJson(item as Map),
        ),
    ];
  }

  Future<void> saveBatch(
    List<DesktopBatchItem> items, {
    bool prefetch = false,
  }) async {
    if (batchImageCount(items) > batchLimit) {
      throw ArgumentError('Batch exceeds 20 images.');
    }
    final db = await database.database;
    if (items.isEmpty) {
      await db.delete(
        'desktop_media_batches',
        where: 'origin = ?',
        whereArgs: [_batchOrigin(prefetch)],
      );
      return;
    }
    await db.insert('desktop_media_batches', {
      'origin': _batchOrigin(prefetch),
      'candidates': jsonEncode([
        for (final item in items)
          {
            'feed': item.feed.name,
            'external_id': item.record.sourceId,
            'provider': item.record.provider,
            'public_source_id': item.record.listingId,
            'listing_slug': item.record.listingSlug,
            'image_total': item.record.expected,
          },
      ]),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<List<DesktopImageRun>> recent() async {
    final db = await database.database;
    return [
      for (final row in await db.query(
        'desktop_image_runs',
        where: 'origin = ?',
        whereArgs: [ProductionMediaReader.origin],
        orderBy: 'updated_at DESC',
        limit: 250,
      ))
        DesktopImageRun.fromRow(row),
    ];
  }

  static const _verifiedOutput = r"""
    COALESCE(json_type(output.value, '$[0].source.proof') = 'text'
      AND length(json_extract(output.value, '$[0].source.proof')) > 0, 0)
  """;

  Future<int> countUploadImages({bool verifiedOnly = false}) async {
    final db = await database.database;
    final counts = await db.rawQuery(
      '''
      SELECT count(*) AS count
      FROM desktop_image_runs r, json_each(r.outputs) output
      JOIN json_each(r.media_ids) media ON output.key = media.key
      WHERE r.origin = ? AND r.status = 'Processed locally'
        ${verifiedOnly ? 'AND $_verifiedOutput' : ''}
        AND NOT EXISTS (
          SELECT 1 FROM desktop_committed_media c WHERE c.origin = r.origin AND c.media_id = media.value
        )
      ''',
      [ProductionMediaReader.origin],
    );
    return counts.single['count'] as int;
  }

  Future<List<DesktopImageRun>> uploadCandidates({
    bool verifiedOnly = false,
  }) async {
    final db = await database.database;
    final rows = await db.rawQuery(
      '''
      SELECT r.* FROM desktop_image_runs r
      WHERE r.origin = ? AND r.status = 'Processed locally'
        AND EXISTS (
          SELECT 1 FROM json_each(r.outputs) output JOIN json_each(r.media_ids) media ON output.key = media.key
          WHERE ${verifiedOnly ? '$_verifiedOutput AND ' : ''}NOT EXISTS (SELECT 1 FROM desktop_committed_media c
            WHERE c.origin = r.origin AND c.media_id = media.value)
        )
      ORDER BY r.updated_at, r.key LIMIT 1000
    ''',
      [ProductionMediaReader.origin],
    );
    return rows.map(DesktopImageRun.fromRow).toList();
  }

  Future<Set<String>> committedIds(List<String> candidates) async {
    if (candidates.isEmpty) return {};
    final db = await database.database;
    final rows = await db.rawQuery(
      'SELECT media_id FROM desktop_committed_media WHERE origin = ? AND media_id IN (SELECT value FROM json_each(?))',
      [ProductionMediaReader.origin, jsonEncode(candidates)],
    );
    return rows.map((row) => row['media_id'] as String).toSet();
  }

  Future<void> saveArchiveCommit(
    Map<String, List<String>> published,
    String digest,
  ) async {
    await database.transaction((txn) async {
      for (final entry in published.entries) {
        for (final id in entry.value) {
          await txn.insert('desktop_committed_media', {
            'origin': ProductionMediaReader.origin,
            'media_id': id,
            'digest': digest,
          }, conflictAlgorithm: ConflictAlgorithm.ignore);
        }
        await txn.rawUpdate(
          '''
          UPDATE desktop_image_runs AS r
          SET status = 'Synced to production', updated_at = ?
          WHERE r.origin = ? AND r.key = ? AND r.status = 'Processed locally'
            AND NOT EXISTS (
              SELECT 1 FROM json_each(r.outputs) output
              LEFT JOIN json_each(r.media_ids) media ON output.key = media.key
              WHERE NOT EXISTS (SELECT 1 FROM desktop_committed_media c
                WHERE c.origin = r.origin AND c.media_id = media.value)
            )
          ''',
          [
            DateTime.now().toUtc().toIso8601String(),
            ProductionMediaReader.origin,
            entry.key,
          ],
        );
      }
    });
    for (final entry in published.entries) {
      await _deleteCommittedLocalFiles(entry.key, entry.value.toSet());
    }
  }

  Future<void> requeueConflictingRuns(Set<String> keys) async {
    // A conflict invalidates the cached source proof as well as its variants.
    // Clear before marking Pending so interrupted recovery is safe to repeat.
    for (final key in keys) {
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(key)) {
        throw const FormatException('Invalid local listing key.');
      }
      final originals = _originals(key);
      if (await originals.exists()) {
        final root = await Directory(database.workspace.originalsRootDir)
            .resolveSymbolicLinks();
        final target = await originals.resolveSymbolicLinks();
        if (!p.isWithin(root, target)) {
          throw const FileSystemException(
            'Originals are outside their local media folder.',
          );
        }
        await originals.delete(recursive: true);
      }
    }
    await database.transaction((txn) async {
      for (final key in keys) {
        await txn.update(
          'desktop_image_runs',
          {
            'status': 'Pending',
            'error': null,
            'updated_at': DateTime.now().toUtc().toIso8601String(),
          },
          where: "origin = ? AND key = ? AND status = 'Processed locally'",
          whereArgs: [ProductionMediaReader.origin, key],
        );
      }
    });
  }

  Future<void> requeueUnavailableOutputs() async {
    final candidates = await uploadCandidates();
    final committed = await committedIds([
      for (final run in candidates) ...run.mediaIds.values,
    ]);
    final db = await database.database;
    for (final run in candidates) {
      final key = run.key;
      final missing = run.outputs.keys.any((slot) {
        final id = run.mediaIds[slot];
        if (id == null || committed.contains(id)) return false;
        final variants = run.variants(slot);
        final root = p.join(
          database.workspace.processedRootDir,
          'desktop',
          key,
          slot,
        );
        return variants.length != 2 ||
            variants.any(
              (variant) =>
                  !p.equals(variant.path, p.join(root, variant.name)) ||
                  !File(variant.path).existsSync(),
            );
      });
      if (!missing) continue;
      await db.update(
        'desktop_image_runs',
        {'status': 'Pending', 'error': null},
        where: "origin = ? AND key = ? AND status = 'Processed locally' AND updated_at = ?",
        whereArgs: [ProductionMediaReader.origin, key, run._savedTimestamp],
      );
    }
  }

  Future<void> _deleteCommittedLocalFiles(
    String runKey,
    Set<String> committedIds,
  ) async {
    final db = await database.database;
    final rows = await db.query(
      'desktop_image_runs',
      columns: ['media_ids'],
      where: 'origin = ? AND key = ?',
      whereArgs: [ProductionMediaReader.origin, runKey],
    );
    if (rows.isEmpty) return;
    final mediaIds = (jsonDecode(rows.single['media_ids'] as String) as Map)
        .cast<String, String>();
    final runDir = Directory(
      p.join(database.workspace.processedRootDir, 'desktop', runKey),
    );
    if (!await runDir.exists()) return;
    for (final entry in mediaIds.entries) {
      if (!committedIds.contains(entry.value)) continue;
      final slotDir = Directory(p.join(runDir.path, entry.key));
      if (await slotDir.exists()) {
        try {
          await slotDir.delete(recursive: true);
        } on FileSystemException {
          // Best-effort cleanup; ignore if locked.
        }
      }
    }
    try {
      if (await runDir.list().isEmpty) {
        await runDir.delete();
      }
    } on FileSystemException {
      // Ignore if directory is non-empty or locked.
    }
  }

  Future<void> returnUnverifiedRuns({
    bool previouslyReturnedOnly = false,
    bool includeVerified = false,
  }) async {
    final lock = await tryLockProcessing();
    if (lock == null) {
      throw StateError('The local media worker is busy.');
    }
    try {
      await database.transaction((txn) async {
        final rows = await txn.rawQuery(
          '''
          SELECT r.* FROM desktop_image_runs r
          WHERE r.origin = ?
            AND (
              (r.status = 'Retry needed' AND r.error = ?)
              OR (r.status = 'Pending' AND r.outputs <> '{}')
              ${previouslyReturnedOnly ? '' : '''
              OR (r.status = 'Processed locally' AND EXISTS (
                SELECT 1 FROM json_each(r.outputs) output
                WHERE ${includeVerified ? '1 = 1' : 'NOT $_verifiedOutput'}
              ))
              '''}
            )
            AND NOT EXISTS (SELECT 1 FROM json_each(r.media_ids) media
              JOIN desktop_committed_media c ON c.origin = r.origin AND c.media_id = media.value)
          ''',
          [
            ProductionMediaReader.origin,
            DesktopImageRun._legacyUnverifiedError,
          ],
        );
        if (rows.isEmpty) return;
        final runs = rows.map(DesktopImageRun.fromRow).toList();
        await _removeReturnedZips({
          for (final run in runs) ...run.mediaIds.values,
        });
        for (final run in runs) {
          if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(run.key)) {
            throw const FormatException('Invalid local listing key.');
          }
          final root = p.join(database.workspace.processedRootDir, 'desktop');
          for (final slot in run.outputs.keys) {
            if (!RegExp(r'^\d+$').hasMatch(slot)) continue;
            for (final variant in ['banner.webp', 'thumbnail.webp']) {
              await _deleteLocalFile(
                File(p.join(root, run.key, slot, variant)),
                root,
              );
            }
          }
          await txn.update(
            'desktop_image_runs',
            {
              'status': 'Pending',
              'error': null,
              'outputs': '{}',
              'media_ids': '{}',
              'updated_at': DateTime.now().toUtc().toIso8601String(),
            },
            where: 'origin = ? AND key = ?',
            whereArgs: [ProductionMediaReader.origin, run.key],
          );
        }
      });
    } finally {
      await lock.close();
    }
  }

  Future<void> _removeReturnedZips(Set<String> mediaIds) async {
    final root = database.workspace.uploadsRootDir;
    final uploads = Directory(root);
    if (mediaIds.isEmpty || !await uploads.exists()) return;
    final desktopArchive = RegExp(
      r'^(?:pool-[a-f0-9]{16}-\d+|sync-[a-f0-9]{16}|sync-archive)$',
    );
    await for (final entry in uploads.list(followLinks: false)) {
      if (entry is! Directory ||
          !desktopArchive.hasMatch(p.basename(entry.path))) {
        continue;
      }
      final zip = File(p.join(entry.path, 'upload.zip'));
      if (!await zip.exists() ||
          await zip.length() > ZipService.maxArchiveBytes) {
        continue;
      }
      final Archive contents;
      try {
        contents = ZipDecoder().decodeBytes(await zip.readAsBytes());
      } on FormatException {
        continue;
      }
      if (contents.files.any(
        (file) => mediaIds.contains(file.name.split('/').first),
      )) {
        await _deleteLocalFile(zip, root);
      }
    }
  }

  Future<void> _deleteLocalFile(File file, String root) async {
    if (!await file.exists()) return;
    final resolvedRoot = await Directory(root).resolveSymbolicLinks();
    final resolvedFile = await file.resolveSymbolicLinks();
    if (!p.isWithin(resolvedRoot, resolvedFile)) {
      throw const FileSystemException(
        'File is outside its local media folder.',
      );
    }
    await file.delete();
  }

  Future<void> process({
    required ProductionMediaReader reader,
    required MediaFeed feed,
    required MediaReportRecord record,
    required ProcessingConfig config,
    required bool Function() paused,
    required void Function(DesktopImageRun) onChanged,
    void Function()? onImageProcessed,
    void Function(String stage)? onStage,
    bool automaticRetry = false,
  }) async {
    final db = await database.database;
    final key = keyFor(feed, record);
    if (!automaticRetry) await clearProcessingRetry(key);
    final rows = await db.query(
      'desktop_image_runs',
      where: 'key = ?',
      whereArgs: [key],
    );
    final previous = rows.isEmpty ? null : DesktopImageRun.fromRow(rows.single);
    if (previous?.status == 'Processed locally' ||
        previous?.status == 'Synced to production') {
      return;
    }
    final reuseCheckpoint = previous?.status != 'Pending';
    final mediaIds =
        (reuseCheckpoint ? previous?.mediaIds : null) ?? <String, String>{};
    final outputs =
        (reuseCheckpoint ? previous?.outputs : null) ??
        <String, List<dynamic>>{};
    final title = record.listingSlug.isEmpty
        ? 'Listing ${record.listingId}'
        : record.listingSlug.replaceAll('-', ' ');
    var expected = (previous?.expected ?? 0) > 0
        ? previous!.expected
        : record.bucketImageCount;
    Future<void> save(String status, [String? error]) async {
      final row = <String, Object?>{
        'key': key,
        'origin': ProductionMediaReader.origin,
        'title': title,
        'status': status,
        'expected': expected,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
        'outputs': jsonEncode(outputs),
        'media_ids': jsonEncode(mediaIds),
        'listing_id': record.listingId,
        'source_id': record.sourceId,
        'error': error,
      };
      await db.insert(
        'desktop_image_runs',
        row,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      onChanged(DesktopImageRun.fromRow(row));
    }

    final processor = NativeImageProcessor();
    try {
      await save('Processing');
      onStage?.call('Checking current originals in production');
      final slots = await reader.pendingSlots(feed, record, onStatus: onStage);
      if (slots.isEmpty) {
        final page = await reader.list(
          feed,
          MediaReportFilter.imported,
          1,
          record.sourceId,
          'source',
        );
        final current = page.records
            .where(
              (r) =>
                  r.sourceId == record.sourceId &&
                  r.provider == record.provider,
            )
            .firstOrNull;
        if (current != null) expected = current.bucketImageCount;
        if (current != null && current.expected == 0) {
          outputs.clear();
          mediaIds.clear();
          await save('No images');
          await clearProcessingRetry(key);
          return;
        }
        if (current != null &&
            current.ready >= current.bucketImageCount &&
            current.bucketImageCount > 0) {
          outputs.clear();
          mediaIds.clear();
          await save('Published elsewhere');
          await clearProcessingRetry(key);
          onStage?.call('Already published in production by another device');
          return;
        }
        await save(
          'Waiting',
          'The feed has no downloadable pending originals.',
        );
        await scheduleProcessingRetry((
          feed: feed,
          record: record,
        ), 'The feed has no downloadable pending originals.');
        return;
      }
      final needed = slots.toSet();
      final skipped = <int, String>{};
      String? skippedReason() => skipped.isEmpty
          ? null
          : 'Skipped images: ${skipped.entries.map((e) => 'Image ${e.key + 1}: ${e.value}').join(' | ')}. Retry manually later.';
      outputs.removeWhere((slot, _) => !needed.contains(int.tryParse(slot)));
      expected = needed.length;
      await save('Processing');
      await processor.configure(config);
      Future<void> processSlot(int slot) async {
        if (paused()) {
          throw const LocalCapacityPaused();
        }
        final existing = outputs['$slot'];
        if (existing != null &&
            existing.isNotEmpty &&
            (!reader.supportsImageProofs || existing.first['source'] != null) &&
            await _matchesCheckpoint(existing)) {
          return;
        }
        final gate = waitForCapacity;
        if (gate != null && !await gate(paused)) {
          throw const LocalCapacityPaused();
        }
        outputs.remove('$slot');
        final destination = Directory(
          p.join(database.workspace.processedRootDir, 'desktop', key, '$slot'),
        );
        await destination.create(recursive: true);
        onStage?.call(
          'Downloading source image ${slot + 1} · ${outputs.length}/$expected saved · ${config.imageConcurrency} image lane(s)',
        );
        final sourceTime = Stopwatch()..start();
        final original = await _original(
          reader,
          feed,
          record,
          key,
          slot,
          cancelled: paused,
          onStatus: onStage,
        );
        sourceTime.stop();
        try {
          onStage?.call(
            'Encoding source image ${slot + 1} · ${outputs.length}/$expected saved · ${config.workerThreads} threads available',
          );
          final encodingTime = Stopwatch()..start();
          final originalBytes = await original.length();
          final image = await processor.processFile(
            inputPath: original.path,
            outputDir: destination.path,
            config: config,
          );
          final proof = File(
            p.join(p.dirname(original.path), 'download.proof'),
          );
          final Map? source = await proof.exists()
              ? jsonDecode(await proof.readAsString()) as Map
              : null;
          mediaIds.putIfAbsent('$slot', generateMediaServiceId);
          outputs['$slot'] = [
            for (final variant in image.variants)
              {
                'name': variant.name,
                'path': p.join(destination.path, variant.name),
                'width': variant.width,
                'height': variant.height,
                'bytes': variant.bytes,
                'originalBytes': originalBytes,
                'processingMs': encodingTime.elapsedMilliseconds,
                'sourceReadMs': sourceTime.elapsedMilliseconds,
                'sha256': variant.sha256,
                if (source != null)
                  'source': {
                    ...source,
                    'vertical': feed.route,
                    'provider': record.provider,
                    'id': record.sourceId,
                  },
              },
          ];
        } finally {
          if (await original.exists()) await original.delete();
        }
        await save('Processing', skippedReason());
        onImageProcessed?.call();
      }

      Future<void> processOrSkip(int slot) async {
        try {
          await processSlot(slot);
        } on LocalCapacityPaused {
          rethrow;
        } on ProductionMediaException catch (error) {
          if (error.needsSignIn) rethrow;
          skipped[slot] = error.message;
        } on SocketException {
          skipped[slot] =
              'The source connection was lost after the final attempt';
        } on TimeoutException {
          skipped[slot] =
              'The source download timed out after the final attempt';
        } on HttpException {
          skipped[slot] =
              'The source download was interrupted after the final attempt';
        } on FormatException catch (error) {
          skipped[slot] = error.message;
        }
        if (skipped.containsKey(slot)) {
          onStage?.call(
            'Skipped source image ${slot + 1}: ${skipped[slot]}. Continuing with other images.',
          );
          await save('Processing', skippedReason());
        }
      }

      final work = needed.toList();
      for (
        var start = 0;
        start < work.length;
        start += config.imageConcurrency
      ) {
        // Wait for every in-flight image before persisting a failure or disposing libvips.
        await Future.wait([
          for (final slot in work.skip(start).take(config.imageConcurrency))
            processOrSkip(slot),
        ], eagerError: false);
      }
      await save(
        outputs.isEmpty && skipped.isNotEmpty
            ? 'Skipped images'
            : 'Processed locally',
        skippedReason(),
      );
      await clearProcessingRetry(key);
    } on LocalCapacityPaused {
      await save('Paused');
    } on ProductionMediaException catch (error) {
      await save('Retry needed', error.message);
      await scheduleProcessingRetry(
        (feed: feed, record: record),
        error.message,
        retryable: error.retryable && !error.needsSignIn,
        retryAfter: error.retryAfter,
      );
      if (error.needsSignIn) rethrow;
    } on SocketException {
      await save('Retry needed', 'The image download connection was lost.');
      await scheduleProcessingRetry((
        feed: feed,
        record: record,
      ), 'Download connection lost.');
    } on HttpException {
      await save('Retry needed', 'The image download was interrupted.');
      await scheduleProcessingRetry((
        feed: feed,
        record: record,
      ), 'Download interrupted.');
    } on TimeoutException {
      await save('Retry needed', 'The image download timed out.');
      await scheduleProcessingRetry((
        feed: feed,
        record: record,
      ), 'Download timed out.');
    } catch (_) {
      await save(
        'Retry needed',
        'The original could not be encoded. Retry this listing.',
      );
      await scheduleProcessingRetry((
        feed: feed,
        record: record,
      ), 'The original could not be encoded.');
    } finally {
      await processor.dispose();
    }
  }

  Future<bool> _matchesCheckpoint(List<dynamic> variants) async {
    if (variants.length != 2) return false;
    for (final variant in variants) {
      final file = File(variant['path'] as String);
      try {
        if (await file.length() != variant['bytes'] ||
            (await sha256.bind(file.openRead()).first).toString() !=
                variant['sha256']) {
          return false;
        }
      } on FileSystemException {
        return false;
      }
    }
    return true;
  }
}

class LocalCapacityPaused implements Exception {
  const LocalCapacityPaused();
}
