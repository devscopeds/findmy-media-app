import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_service_app/core/database/database_service.dart';
import 'package:media_service_app/core/storage/disk_monitor.dart';
import 'package:media_service_app/core/storage/workspace_manager.dart';
import 'package:media_service_app/models/processing_config.dart';
import 'package:media_service_app/services/desktop_image_runs.dart';
import 'package:media_service_app/services/desktop_pipeline_service.dart';
import 'package:media_service_app/services/desktop_sync_pool.dart';
import 'package:media_service_app/services/production_media_reader.dart';
import 'package:media_service_app/core/database/repositories/settings_repository.dart';

void main() {
  test('recovery pause is saved and restored before background work', () async {
    final root = await Directory.systemTemp.createTemp('pipeline-pause-');
    final db = DatabaseService(
      workspace: WorkspaceManager(customRootPath: root.path),
    );
    final runs = DesktopImageRuns(db);
    final pool = DesktopSyncPool(runs);
    final first = DesktopPipelineService(
      runs,
      pool,
      config: ProcessingConfig.defaults(1),
      sampleFreeBytes: () async => 0,
    );
    final reader = ProductionMediaReader();
    DesktopPipelineService? restored;
    addTearDown(() async {
      restored?.dispose();
      pool.dispose();
      reader.close();
      await db.close();
      await root.delete(recursive: true);
    });
    first.setRecoveryPaused(true);
    final key = 'desktop-recovery-paused:${ProductionMediaReader.origin}';
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (await SettingsRepository(db).getSetting(key) != 'true') {
      if (DateTime.now().isAfter(deadline)) fail('Pause was not persisted');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    first.dispose();
    await db.close();
    restored = DesktopPipelineService(
      runs,
      pool,
      config: ProcessingConfig.defaults(1),
      sampleFreeBytes: () async => 0,
    );
    restored.reader = reader;
    while (!restored.retriesPaused) {
      if (DateTime.now().isAfter(deadline)) fail('Pause was not restored');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(restored.retryWorking, isFalse);
    restored.reader = null;
  });

  test(
    'workspace free-space guard pauses and resumes with backlog hysteresis',
    () async {
      final root = await Directory.systemTemp.createTemp('pipeline-guard-');
      final db = DatabaseService(
        workspace: WorkspaceManager(customRootPath: root.path),
        inMemory: true,
      );
      final runs = DesktopImageRuns(db);
      final pool = DesktopSyncPool(runs);
      var free = 0;
      final pipeline = DesktopPipelineService(
        runs,
        pool,
        config: ProcessingConfig.defaults(2),
        sampleFreeBytes: () async => free,
        minimumFreeBytes: 100,
        maximumBacklogBytes: 100,
      );
      addTearDown(() async {
        pipeline.dispose();
        pool.dispose();
        await db.close();
        await root.delete(recursive: true);
      });
      await pipeline.refresh(force: true);
      expect(pipeline.blockedReason, contains('Low free space'));
      free = 1000000000;
      final database = await db.database;
      Map<String, Object> output(int bytes) => {
        '0': [
          {'bytes': bytes},
          {'bytes': bytes},
        ],
      };
      await database.insert('desktop_image_runs', {
        'key': 'test',
        'origin': ProductionMediaReader.origin,
        'title': 'Fixture',
        'status': 'Processed locally',
        'outputs': jsonEncode(output(60)),
        'media_ids': jsonEncode({'0': 'media_fixture'}),
        'expected': 1,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      });
      await pipeline.refresh(force: true);
      expect(pipeline.backlogBytes, 120);
      expect(pipeline.blockedReason, contains('Waiting for uploads'));
      await database.update('desktop_image_runs', {
        'outputs': jsonEncode(output(45)),
      });
      await pipeline.refresh(force: true);
      expect(pipeline.blockedReason, contains('Waiting for uploads'));
      await database.update('desktop_image_runs', {
        'outputs': jsonEncode(output(30)),
      });
      await pipeline.refresh(force: true);
      expect(pipeline.blockedReason, isNull);
      expect(await pipeline.waitForCapacity(() => true), isFalse);
    },
  );

  test(
    'processing retries survive reopening SQLite and stop after five failures',
    () async {
      final root = await Directory.systemTemp.createTemp('pipeline-retry-');
      final workspace = WorkspaceManager(customRootPath: root.path);
      final db = DatabaseService(workspace: workspace);
      addTearDown(() async {
        await db.close();
        await root.delete(recursive: true);
      });
      var runs = DesktopImageRuns(db);
      final item = (
        feed: MediaFeed.property,
        record: MediaReportRecord.fromJson({
          'external_id': 'fixture',
          'provider': 'prop data',
          'public_source_id': '123',
          'image_total': 5,
        }),
      );
      final key = DesktopImageRuns.keyFor(item.feed, item.record);
      await (await db.database).insert('desktop_image_runs', {
        'key': key,
        'origin': ProductionMediaReader.origin,
        'title': 'Fixture',
        'status': 'Retry needed',
        'outputs': '{}',
        'media_ids': '{}',
        'expected': 5,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      });
      await runs.scheduleProcessingRetry(item, 'Transient download failure');
      await db.close();
      runs = DesktopImageRuns(db);
      expect(await runs.dueProcessingRetries(), isEmpty);
      final due = await runs.dueProcessingRetries(
        now: DateTime.now().add(const Duration(days: 1)),
      );
      expect(due.single.record.sourceId, 'fixture');
      for (var n = 1; n < 5; n++) {
        await runs.scheduleProcessingRetry(item, 'Still unavailable');
      }
      expect(
        await runs.dueProcessingRetries(
          now: DateTime.now().add(const Duration(days: 1)),
        ),
        isEmpty,
      );
      final stats = await runs.pipelineStats();
      expect(stats.attention, 1);
      expect(stats.retrying, 0);
      await runs.clearProcessingRetry(key);
      expect(
        await (await db.database).query('desktop_processing_retries'),
        isEmpty,
      );
    },
  );

  test('free-space probe reads the workspace filesystem', () async {
    final root = await Directory.systemTemp.createTemp('pipeline-disk-');
    addTearDown(() => root.delete(recursive: true));
    expect(
      await DiskMonitor(WorkspaceManager(customRootPath: root.path))
          .availableBytes(),
      greaterThan(0),
    );
  });
}
