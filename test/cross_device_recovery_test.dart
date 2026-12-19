import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';
import 'package:media_service_app/models/recovery_entry.dart';
import 'package:media_service_app/pages/bucket_page.dart';
import 'package:media_service_app/pages/settings_page.dart';
import 'package:media_service_app/widgets/pipeline_status_panel.dart';
import 'package:media_service_app/core/database/database_service.dart';
import 'package:media_service_app/core/storage/workspace_manager.dart';
import 'package:media_service_app/models/processing_config.dart';
import 'package:media_service_app/services/desktop_image_runs.dart';
import 'package:media_service_app/services/desktop_pipeline_service.dart';
import 'package:media_service_app/services/desktop_sync_pool.dart';
import 'package:media_service_app/services/neon_sync_service.dart';
import 'package:media_service_app/services/production_media_reader.dart';

class _Reader extends ProductionMediaReader {
  int ready = 5;
  int calls = 0;
  bool fail = false;
  Completer<MediaTotals>? response;
  @override
  Future<MediaTotals> totals() async {
    calls++;
    if (fail) throw StateError('Offline');
    return response?.future ??
        const MediaTotals(
          waiting: 12,
          total: 20,
          ready: 8,
          processing: 0,
          left: 60,
          today: 0,
        );
  }

  @override
  Future<List<int>> pendingSlots(
    MediaFeed feed,
    MediaReportRecord record, {
    void Function(String)? onStatus,
  }) async => [];

  @override
  Future<MediaReportPage> list(
    MediaFeed feed,
    MediaReportFilter filter,
    int page,
    String search,
    String sort,
  ) async => MediaReportPage.fromJson({
    'records': [
      {
        'external_id': 'fixture',
        'provider': 'prop data',
        'public_source_id': '123',
        'image_total': 5,
        'image_count': ready,
      },
    ],
    'total': 1,
    'pageSize': 20,
  });
}

void main() {
  testWidgets(
    'recovery explains failure and live progress, compact panel fits',
    (tester) async {
      final runs = DesktopImageRuns(
        DatabaseService(workspace: WorkspaceManager(), inMemory: true),
      );
      final pool = DesktopSyncPool(runs);
      final pipeline = DesktopPipelineService(
        runs,
        pool,
        enabled: false,
        config: ProcessingConfig.defaults(1),
      );
      addTearDown(pipeline.dispose);
      addTearDown(pool.dispose);
      final run = DesktopImageRun.fromRow({
        'key': 'fixture',
        'title': 'A listing',
        'status': 'Processing',
        'listing_id': '123',
        'source_id': 'fixture',
        'expected': 5,
        'outputs': '{"0":[]}',
        'media_ids': '{}',
        'updated_at': '2026-12-19T00:00:00Z',
      });
      pipeline.attention = 1;
      pipeline.recovery = [
        RecoveryEntry(
          run: run,
          candidate: null,
          attempts: 5,
          nextAttemptAt: null,
          reason: 'Original download timed out',
        ),
      ];
      pipeline.retryWorking = true;
      pipeline.activeRecovery = run;
      pipeline.recoveryStage = 'Downloading image 2 of 5';
      final reader = _Reader();
      pipeline.reader = reader;
      addTearDown(reader.close);
      await tester.pumpWidget(
        ShadApp(
          home: BucketPage(pipeline: pipeline, items: const []),
        ),
      );
      await tester.pump();
      expect(find.text('Original download timed out'), findsNothing);
      await tester.tap(find.textContaining('Failed / retries (').first);
      await tester.pumpAndSettle();
      expect(find.text('Original download timed out'), findsOneWidget);
      expect(
        find.textContaining('Source identifiers unavailable'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      final activeRecord = MediaReportRecord.fromJson({
        'external_id': 'active',
        'provider': 'prop data',
        'public_source_id': '999',
        'image_total': 5,
        'listing_slug': 'active-images',
      });
      await tester.pumpWidget(
        ShadApp(
          home: BucketPage(
            pipeline: pipeline,
            isProcessing: true,
            items: [
              BucketItem(
                feed: MediaFeed.property,
                record: activeRecord,
                isActive: true,
                isRecovery: true,
                stage: 'Encoding source image 2',
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Processing retry'), findsNothing);
      await tester.tap(find.textContaining('Current bucket (').first);
      await tester.pump();
      expect(find.text('Original download timed out'), findsNothing);
      expect(find.text('Processing retry'), findsOneWidget);
      expect(find.text('Encoding source image 2'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        ShadApp(
          home: Center(
            child: SizedBox(
              width: 440,
              child: PipelineStatusPanel(
                pipeline: pipeline,
                pool: pool,
                onOpenRecovery: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('View Bucket'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets('Settings validates and saves an image-based production limit', (
    tester,
  ) async {
    final db = DatabaseService(workspace: WorkspaceManager(), inMemory: true);
    final pool = DesktopSyncPool(DesktopImageRuns(db));
    addTearDown(() async {
      pool.dispose();
      await db.close();
    });
    await tester.pumpWidget(
      ShadApp(
        home: SettingsPage(
          config: ProcessingConfig.defaults(8),
          onConfigChanged: (_) {},
          uploadPool: pool,
        ),
      ),
    );
    await tester.enterText(find.byType(EditableText).first, '0');
    await tester.tap(find.text('Save sync limit'));
    await tester.pump();
    expect(
      find.text('Enter a whole number from 1 to 500 images.'),
      findsOneWidget,
    );
    expect(pool.batchSize, 500);
    await tester.enterText(find.byType(EditableText).first, '25');
    await tester.tap(find.text('Save sync limit'));
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (pool.batchSize != 25 && DateTime.now().isBefore(deadline)) {
      // Drive widget microtasks as well as SQLite's real isolate messages.
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump();
    }
    await tester.pump();
    expect(pool.batchSize, 25);
    expect(
      find.text('Saved 25 images per ZIP in the local database.'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  test(
    'cloud history cannot overwrite unfinished work or share local paths',
    () {
      final complete = <String, Object?>{
        'status': 'Synced to production',
        'updated_at': '2026-12-19T01:00:00Z',
      };
      expect(NeonSyncService.shouldImportRun(null, complete), isTrue);
      expect(
        NeonSyncService.shouldImportRun({'status': 'Paused'}, complete),
        isFalse,
      );
      expect(
        NeonSyncService.shouldImportRun(null, {'status': 'Processing'}),
        isFalse,
      );
      expect(NeonSyncService.shouldImportRun(complete, complete), isFalse);
      final shared = jsonDecode(
        NeonSyncService.sharedOutputs(
          jsonEncode({
            '0': [
              {
                'path': '/Users/mac/processed/a.webp',
                'bytes': 12,
                'source': {
                  'proof': 'private',
                  'url': 'https://example.com/image',
                },
              },
            ],
          }),
        ),
      ) as Map;
      expect(shared['0'][0]['path'], '');
      expect(shared['0'][0]['source'], {'url': 'https://example.com/image'});
      expect(shared['0'][0]['bytes'], 12);
    },
  );

  group('durable recovery', () {
    late Directory root;
    late DatabaseService db;
    late DesktopImageRuns runs;
    late DesktopSyncPool pool;
    late DesktopPipelineService pipeline;
    late _Reader reader;
    late DesktopBatchItem item;
    setUp(() async {
      root = await Directory.systemTemp.createTemp('cross-device-recovery-');
      db = DatabaseService(
        workspace: WorkspaceManager(customRootPath: root.path),
        inMemory: true,
      );
      runs = DesktopImageRuns(db);
      pool = DesktopSyncPool(runs);
      reader = _Reader();
      pipeline = DesktopPipelineService(
        runs,
        pool,
        enabled: false,
        config: ProcessingConfig.defaults(1),
        sampleFreeBytes: () async => 10000000000,
      );
      pipeline.reader = reader;
      item = (
        feed: MediaFeed.property,
        record: MediaReportRecord.fromJson({
          'external_id': 'fixture',
          'provider': 'prop data',
          'public_source_id': '123',
          'image_total': 5,
        }),
      );
    });
    tearDown(() async {
      pipeline.dispose();
      pool.dispose();
      reader.close();
      await db.close();
      await root.delete(recursive: true);
    });
    Future<void> seed(
      String status, {
      String? key,
      String outputs = '{}',
    }) async {
      await (await db.database).insert('desktop_image_runs', {
        'key': key ?? DesktopImageRuns.keyFor(item.feed, item.record),
        'origin': ProductionMediaReader.origin,
        'title': 'Fixture',
        'status': status,
        'listing_id': '123',
        'source_id': 'fixture',
        'expected': 5,
        'outputs': outputs,
        'media_ids': '{}',
        'error': 'Interrupted download',
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      });
    }

    test('legacy and interrupted jobs queue immediately; foreign paths are discarded', () async {
      await seed(
        'Processing',
        outputs: jsonEncode({
          '0': [
            {'path': '/Users/mac/a.webp'},
          ],
        }),
      );
      final entry = (await runs.recoveryEntries()).single;
      expect(entry.canRetry, isTrue);
      expect(entry.nextAttemptAt, isNull);
      expect(entry.reason, 'Interrupted download');
      expect(await pipeline.retryFailed(), 1);
      final due = await runs.dueProcessingRetries();
      expect(due.single.record.sourceId, 'fixture');
      final queued = (await runs.recoveryEntries()).single;
      expect(queued.attempts, 0);
      expect(queued.nextAttemptAt, isNotNull);
      expect(queued.run.outputs, isEmpty);
      expect(pipeline.lastRecoveryResult, contains('Queued 1'));
      // Never create a retry for a stale UI row after publication.
      await (await db.database).update('desktop_image_runs', {
        'status': 'Synced to production',
      });
      await runs.clearProcessingRetry(entry.run.key);
      await expectLater(runs.enqueueRecovery(entry), throwsStateError);
      expect(await runs.dueProcessingRetries(), isEmpty);
    });
    test(
      'unidentifiable legacy rows remain visible with an actionable reason',
      () async {
        await seed('Waiting', key: 'unknown-old-key');
        final entry = (await runs.recoveryEntries()).single;
        expect(entry.canRetry, isFalse);
        expect(await pipeline.retryFailed(), 0);
        expect(pipeline.lastRecoveryResult, contains('No identifiable'));
      },
    );
    test(
      'a listing published on another device finishes recovery without upload',
      () async {
        await seed('Waiting');
        await runs.enqueueRecovery((await runs.recoveryEntries()).single);
        final stages = <String>[];
        DesktopImageRun? result;
        await runs.process(
          reader: reader,
          feed: item.feed,
          record: item.record,
          config: ProcessingConfig.defaults(1),
          paused: () => false,
          onChanged: (run) => result = run,
          onStage: stages.add,
          automaticRetry: true,
        );
        expect(result!.status, 'Published elsewhere');
        expect(stages.last, contains('another device'));
        expect(await runs.dueProcessingRetries(), isEmpty);
        expect(await runs.recoveryEntries(), isEmpty);
      },
    );
    test(
      'empty originals consume retry budget and eventually need attention',
      () async {
        reader.ready = 0;
        await seed('Waiting');
        for (var n = 0; n < 2; n++) {
          await runs.process(
            reader: reader,
            feed: item.feed,
            record: item.record,
            config: ProcessingConfig.defaults(1),
            paused: () => false,
            onChanged: (_) {},
            automaticRetry: true,
          );
        }
        final entry = (await runs.recoveryEntries()).single;
        expect(entry.attempts, 2);
        expect(entry.nextAttemptAt, isNull);
        expect(entry.run.expected, 5);
        expect(
          await runs.dueProcessingRetries(
            now: DateTime.now().add(const Duration(days: 1)),
          ),
          isEmpty,
        );
      },
    );
    test(
      'legacy zero-image jobs check current production before clearing retry',
      () async {
        reader.ready = 0;
        await seed('Waiting');
        await (await db.database).update('desktop_image_runs', {'expected': 0});
        final stale = MediaReportRecord.fromJson({
          'external_id': 'fixture',
          'provider': 'prop data',
          'public_source_id': '123',
          'image_total': 0,
        });
        DesktopImageRun? result;
        await runs.process(
          reader: reader,
          feed: item.feed,
          record: stale,
          config: ProcessingConfig.defaults(1),
          paused: () => false,
          onChanged: (r) => result = r,
          automaticRetry: true,
        );
        expect(result!.status, 'Waiting');
        expect(result!.expected, 5);
        expect((await runs.recoveryEntries()).single.nextAttemptAt, isNotNull);
      },
    );
    test(
      'production snapshots coalesce, refresh and retain last totals offline',
      () async {
        reader.response = Completer<MediaTotals>();
        final first = pipeline.refreshProductionTotals(force: true);
        final second = pipeline.refreshProductionTotals(force: true);
        expect(reader.calls, 1);
        reader.response!.complete(
          const MediaTotals(
            waiting: 6,
            total: 20,
            ready: 14,
            processing: 0,
            left: 30,
            today: 0,
          ),
        );
        await Future.wait([first, second]);
        expect(pipeline.productionTotals!.waiting, 6);
        await pipeline.refreshProductionTotals();
        expect(reader.calls, 1);
        reader.fail = true;
        await pipeline.refreshProductionTotals(force: true);
        expect(pipeline.productionTotals!.waiting, 6);
        expect(pipeline.productionError, contains('last snapshot'));
      },
    );
    test(
      'signed-out sessions cannot install a late production snapshot',
      () async {
        reader.response = Completer<MediaTotals>();
        final pending = pipeline.refreshProductionTotals(force: true);
        pipeline.reader = null;
        reader.response!.complete(
          const MediaTotals(
            waiting: 1,
            total: 1,
            ready: 0,
            processing: 0,
            left: 5,
            today: 0,
          ),
        );
        await pending;
        expect(pipeline.productionTotals, isNull);
      },
    );
  });
}
