import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_service_app/core/database/repositories/settings_repository.dart';
import 'package:media_service_app/core/database/database_service.dart';
import 'package:media_service_app/core/storage/workspace_manager.dart';
import 'package:media_service_app/services/desktop_image_runs.dart';
import 'package:media_service_app/services/desktop_sync_pool.dart';
import 'package:media_service_app/services/production_media_reader.dart';

class _Publisher extends ProductionMediaReader {
  _Publisher({this.failure}) {
    canPublishArchive = true;
  }
  Object? failure;
  final attempts = <Set<String>>[];
  final digests = <String>[];

  @override
  Future<Set<String>> publishArchive({
    required File file,
    required String digest,
    required List<Map<String, Object>> listings,
    required Set<String> expectedIds,
    void Function()? onArchiveSent,
  }) async {
    final bytes = await file.readAsBytes();
    expect(sha256.convert(bytes).toString(), digest);
    final archive = ZipDecoder().decodeBytes(bytes);
    expect(archive.files.length, expectedIds.length * 2 + 1);
    for (final id in expectedIds) {
      expect(archive.findFile('$id/banner.webp'), isNotNull);
      expect(archive.findFile('$id/thumbnail.webp'), isNotNull);
    }
    attempts.add(Set.of(expectedIds));
    digests.add(digest);
    onArchiveSent?.call();
    final error = failure;
    failure = null;
    if (error != null) throw error;
    return expectedIds;
  }
}

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Sync did not finish');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  Future<({DesktopImageRuns runs, DesktopSyncPool pool, DatabaseService db})>
  fixture(int count, {bool persistent = false}) async {
    final root = await Directory.systemTemp.createTemp('sync-recovery-');
    final workspace = WorkspaceManager(customRootPath: root.path);
    final db = DatabaseService(workspace: workspace, inMemory: !persistent);
    final database = await db.database;
    final runs = DesktopImageRuns(db);
    for (var n = 0; n < count; n++) {
      final key = n.toRadixString(16).padLeft(64, '0');
      final id = 'media_${n.toRadixString(16).padLeft(32, '0')}';
      final folder = Directory('${workspace.processedRootDir}/desktop/$key/0');
      await folder.create(recursive: true);
      final variants = <Map<String, Object>>[];
      for (final name in ['banner.webp', 'thumbnail.webp']) {
        final bytes = List<int>.generate(32, (i) => i);
        final file = await File('${folder.path}/$name').writeAsBytes(bytes);
        variants.add({
          'name': name,
          'path': file.path,
          'width': 1,
          'height': 1,
          'bytes': bytes.length,
          'sha256': sha256.convert(bytes).toString(),
          'source': {
            'vertical': 'property',
            'provider': 'prop data',
            'id': '$n',
            'listingId': '${n + 1}',
            'proof': 'a' * 64,
          },
        });
      }
      await database.insert('desktop_image_runs', {
        'key': key,
        'origin': ProductionMediaReader.origin,
        'title': 'Fixture',
        'status': 'Processed locally',
        'expected': 1,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
        'outputs': jsonEncode({'0': variants}),
        'media_ids': jsonEncode({'0': id}),
        'listing_id': '${n + 1}',
        'source_id': '$n',
      });
    }
    final pool = DesktopSyncPool(
      runs,
      retryBaseDelay: const Duration(milliseconds: 100),
      uploadInterval: Duration.zero,
    );
    await pool.setBatchSize(count);
    addTearDown(() async {
      pool.dispose();
      await db.close();
      await root.delete(recursive: true);
    });
    return (runs: runs, pool: pool, db: db);
  }

  for (final count in [5, 10]) {
    test(
      '$count images flush automatically and recover a lost upload response',
      () async {
        final f = await fixture(count);
        final publisher = _Publisher(
          failure: const SocketException('lost receipt'),
        );
        addTearDown(publisher.close);
        f.pool.publisher = publisher;
        await f.pool.refresh();
        await _until(() => f.pool.nextRetryAt != null);
        expect(f.pool.lastSyncError, contains('network connection was lost'));
        expect(f.pool.syncStatus, contains('network connection was lost'));
        expect(f.pool.syncStatus, contains('previous upload'));
        expect(await f.runs.countUploadImages(), count);
        expect(
          await File(f.db.workspace.uploadZipPath('sync-archive')).exists(),
          isTrue,
        );
        await _until(() => !f.pool.syncing && f.pool.pending == 0);
        expect(publisher.attempts, hasLength(2));
        expect(publisher.attempts[0], publisher.attempts[1]);
        expect(publisher.digests[0], publisher.digests[1]);
        expect(f.pool.syncFailed, isFalse);
        expect(f.pool.syncedImages, count);
        expect(await f.runs.countUploadImages(), 0);
        expect(
          await File(f.db.workspace.uploadZipPath('sync-archive')).exists(),
          isFalse,
        );
      },
    );
  }

  testWidgets(
    'below-limit images never upload on a timer; manual sync is explicit',
    (tester) async {
      final f = (await tester.runAsync(() => fixture(5)))!;
      await tester.runAsync(() async {
        await f.pool.setBatchSize(20);
        await f.pool.refresh();
      });
      final publisher = _Publisher();
      addTearDown(publisher.close);
      f.pool.publisher = publisher;
      await tester.pump(const Duration(minutes: 10));
      expect(publisher.attempts, isEmpty);
      expect(f.pool.pending, 5);
      await tester.runAsync(() => f.pool.syncNow());
      expect(publisher.attempts.single, hasLength(5));
    },
  );

  test(
    'configured image limit is exact and a partial remainder stays local',
    () async {
      final f = await fixture(10);
      await f.pool.setBatchSize(7);
      final publisher = _Publisher();
      addTearDown(publisher.close);
      f.pool.publisher = publisher;
      await f.pool.refresh();
      await _until(() => publisher.attempts.isNotEmpty && !f.pool.syncing);
      expect(publisher.attempts.single, hasLength(7));
      expect(f.pool.pending, 3);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(publisher.attempts, hasLength(1));
      await f.pool.setBatchSize(3);
      await _until(() => publisher.attempts.length == 2 && !f.pool.syncing);
      expect(publisher.attempts.last, hasLength(3));
      expect(f.pool.pending, 0);
    },
  );

  test('database limit changes reload; invalid values never replace saved settings', () async {
    final f = await fixture(5);
    await f.pool.setBatchSize(25);
    await expectLater(f.pool.setBatchSize(0), throwsRangeError);
    await expectLater(f.pool.setBatchSize(501), throwsRangeError);
    expect(f.pool.batchSize, 25);
    await SettingsRepository(f.db)
        .setSetting(f.pool.settingsKey, '{"imagesPerBatch":10}');
    await f.pool.refresh();
    expect(f.pool.batchSize, 10);
  });

  test(
    'restart reloads a failed 5-image pool from file-backed SQLite',
    () async {
      final f = await fixture(5, persistent: true);
      final failed = _Publisher(
        failure: const ProductionMediaException('Interrupted run'),
      );
      addTearDown(failed.close);
      f.pool.publisher = failed;
      await f.pool.refresh();
      await _until(() => f.pool.syncFailed && !f.pool.syncing);
      final originalIds = failed.attempts.single;
      f.pool.publisher = null;
      await f.db.close();

      final reopened = DatabaseService(workspace: f.db.workspace);
      final restored = DesktopSyncPool(DesktopImageRuns(reopened));
      final publisher = _Publisher();
      addTearDown(() async {
        restored.dispose();
        publisher.close();
        await reopened.close();
      });
      restored.publisher = publisher;
      await restored.refresh();
      expect(restored.pending, 5);
      await _until(() => !restored.syncing && restored.pending == 0);
      expect(publisher.attempts.single, originalIds);
      expect(await restored.runs.countUploadImages(), 0);
    },
  );

  test('permanent failures preserve files and do not retry', () async {
    final f = await fixture(5);
    final publisher = _Publisher(
      failure: const ProductionMediaException('Invalid manifest'),
    );
    addTearDown(publisher.close);
    f.pool.publisher = publisher;
    await f.pool.refresh();
    await _until(() => f.pool.syncFailed);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(publisher.attempts, hasLength(1));
    expect(f.pool.nextRetryAt, isNull);
    expect(await f.runs.countUploadImages(), 5);
  });

  test('publishing healthy images preserves skipped-image reasons for later manual action', () async {
    final f = await fixture(1);
    final key = '0' * 64;
    final id = 'media_${'0' * 32}';
    await (await f.db.database).update(
      'desktop_image_runs',
      {
        'expected': 2,
        'error': 'Skipped images: Image 2: source image exceeds 25 MiB. Retry manually later.',
      },
      where: 'key=?',
      whereArgs: [key],
    );
    expect(await f.runs.countUploadImages(verifiedOnly: true), 1);
    await f.runs.saveArchiveCommit({
      key: [id],
    }, 'fixture-receipt');
    expect(await f.runs.countUploadImages(), 0);
    final entry = (await f.runs.recoveryEntries()).single;
    expect(entry.run.status, 'Synced to production');
    expect(entry.run.error, contains('Image 2'));
    expect(entry.nextAttemptAt, isNull);
  });

  test('server Retry-After is respected and sign-out cancels retry', () async {
    final f = await fixture(5);
    final publisher = _Publisher(
      failure: const ProductionMediaException(
        'Busy',
        retryable: true,
        retryAfter: Duration(seconds: 60),
      ),
    );
    addTearDown(publisher.close);
    f.pool.publisher = publisher;
    await f.pool.refresh();
    await _until(() => f.pool.nextRetryAt != null);
    expect(
      f.pool.nextRetryAt!.difference(DateTime.now()).inSeconds,
      greaterThanOrEqualTo(58),
    );
    f.pool.publisher = null;
    expect(f.pool.nextRetryAt, isNull);
    expect(await f.runs.countUploadImages(), 5);
  });

  test(
    'conflicting listings discard cached originals and source proofs',
    () async {
      final f = await fixture(5);
      final key = '0' * 64;
      final folder = Directory(f.db.workspace.originalsDir('desktop-$key'));
      await folder.create(recursive: true);
      await File('${folder.path}/ready').writeAsString('0');
      await File('${folder.path}/download.proof').writeAsString('stale');
      await f.runs.requeueConflictingRuns({key});
      expect(await folder.exists(), isFalse);
      final row = (await f.runs.recent()).firstWhere((run) => run.key == key);
      expect(row.status, 'Pending');
      expect(await f.runs.countUploadImages(), 4);
      final item = (
        feed: MediaFeed.property,
        record: MediaReportRecord.fromJson({
          'external_id': '0',
          'provider': 'prop data',
          'public_source_id': '1',
          'image_total': 1,
        }),
      );
      // Requeued Pending conflicts can be recovered without starting a new feed run.
      await f.runs.scheduleProcessingRetry(item, 'Source changed');
      await (await f.db.database).update('desktop_processing_retries', {
        'key': key,
      });
      final due = await f.runs.dueProcessingRetries(
        now: DateTime.now().add(const Duration(days: 1)),
      );
      expect(due.single.record.sourceId, '0');
    },
  );

  test('Retry-After accepts seconds and HTTP dates', () {
    final now = DateTime.utc(2026, 12, 18);
    expect(
      ProductionMediaReader.parseRetryAfter('60'),
      const Duration(seconds: 60),
    );
    expect(
      ProductionMediaReader.parseRetryAfter(
        HttpDate.format(now.add(const Duration(minutes: 1))),
        now: now,
      ),
      const Duration(minutes: 1),
    );
    expect(ProductionMediaReader.parseRetryAfter('invalid'), isNull);
  });
}
