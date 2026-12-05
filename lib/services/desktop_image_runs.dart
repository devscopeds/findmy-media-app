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
      status == 'Processed locally' || status == 'Synced to production';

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
      await _original(reader, item.feed, item.record, key, slot);
    }
    await _readyMarker(key).writeAsString(slots.join(','), flush: true);
    return true;
  }

  Future<File> _original(
    ProductionMediaReader reader,
    MediaFeed feed,
    MediaReportRecord record,
    String key,
    int slot,
  ) async {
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
    final download = await reader.saveOriginal(
      feed,
      record,
      slot,
      File(p.join(directory.path, 'download')),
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
          SET status = 'Synced to production', updated_at = ?, error = NULL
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
  }) async {
    final db = await database.database;
    final key = keyFor(feed, record);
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
    var expected = previous?.expected ?? 0;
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
      final slots = await reader.pendingSlots(feed, record);
      if (slots.isEmpty) {
        if (record.expected == 0) {
          expected = 0;
          await save('No images');
        } else {
          await save(
            'Waiting',
            'The feed has no downloadable pending originals.',
          );
        }
        return;
      }
      final needed = slots.toSet();
      outputs.removeWhere((slot, _) => !needed.contains(int.tryParse(slot)));
      expected = needed.length;
      await save('Processing');
      for (final slot in needed) {
        if (paused()) {
          await save('Paused');
          return;
        }
        final existing = outputs['$slot'];
        if (existing != null &&
            (!reader.supportsImageProofs || existing.first['source'] != null) &&
            await _matchesCheckpoint(existing)) {
          continue;
        }
        outputs.remove('$slot');
        final destination = Directory(
          p.join(database.workspace.processedRootDir, 'desktop', key, '$slot'),
        );
        await destination.create(recursive: true);
        final original = await _original(reader, feed, record, key, slot);
        try {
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
        await save('Processing');
        onImageProcessed?.call();
      }
      await save('Processed locally');
    } on ProductionMediaException catch (error) {
      await save('Retry needed', error.message);
      if (error.needsSignIn) rethrow;
    } catch (_) {
      await save(
        'Retry needed',
        'The original could not be encoded. Retry this listing.',
      );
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
