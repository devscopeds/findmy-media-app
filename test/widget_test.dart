import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_service_app/services/image_processing/native_image_processor.dart';
import 'package:media_service_app/core/database/database_service.dart';
import 'package:media_service_app/core/database/repositories/job_repository.dart';
import 'package:media_service_app/core/database/repositories/sync_repository.dart';
import 'package:media_service_app/core/storage/cleanup_service.dart';
import 'package:media_service_app/core/storage/workspace_manager.dart';
import 'package:media_service_app/core/sync/reconciliation_service.dart';
import 'package:media_service_app/core/sync/sync_queue.dart';
import 'package:media_service_app/core/sync/sync_service.dart';
import 'package:media_service_app/main.dart';
import 'package:media_service_app/widgets/top_header.dart';
import 'package:media_service_app/models/device_info.dart';
import 'package:media_service_app/models/processing_config.dart';
import 'package:media_service_app/models/service_state.dart';
import 'package:media_service_app/services/config_persistence_service.dart';
import 'package:media_service_app/services/device_info_service.dart';
import 'package:media_service_app/services/media_processing_engine.dart';
import 'package:media_service_app/services/worker_api_service.dart';
import 'package:flutter/widgets.dart';
import 'package:media_service_app/pages/media_page.dart';
import 'package:media_service_app/pages/bucket_page.dart';
import 'package:media_service_app/pages/dashboard_page.dart';
import 'package:media_service_app/pages/settings_page.dart';
import 'package:media_service_app/services/production_media_reader.dart';
import 'package:media_service_app/services/desktop_image_runs.dart';
import 'package:media_service_app/services/desktop_sync_pool.dart';
import 'package:media_service_app/services/neon_sync_service.dart';
import 'package:archive/archive.dart';
import 'package:media_service_app/core/storage/storage_service.dart';
import 'package:media_service_app/services/zip_service.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

class _ConcurrentMediaFixture extends _MediaReportFixture {
  @override
  Future<List<int>> pendingSlots(
    MediaFeed feed,
    MediaReportRecord record, {
    void Function(String)? onStatus,
  }) async => [0, 1, 2];
  final gate = Completer<void>();
  int active = 0;
  int maximumActive = 0;
  bool failSecond = false;
  @override
  Future<File> saveOriginal(
    MediaFeed feed,
    MediaReportRecord record,
    int slot,
    File target, {
    void Function(String)? onStatus,
  }) async {
    active++;
    if (active > maximumActive) maximumActive = active;
    if (active == 2 && !gate.isCompleted) gate.complete();
    try {
      await gate.future.timeout(const Duration(seconds: 3));
      if (slot == 1 && failSecond) {
        throw const SocketException('Fixture interrupted');
      }
      return await super.saveOriginal(
        feed,
        record,
        slot,
        target,
        onStatus: onStatus,
      );
    } finally {
      active--;
    }
  }
}

class _MediaReportFixture extends ProductionMediaReader {
  @override
  Future<void> refreshCapabilities() async {}
  final filters = <MediaReportFilter>[];
  final downloads = <int>[];

  @override
  Future<List<int>> pendingSlots(
    MediaFeed feed,
    MediaReportRecord record, {
    void Function(String)? onStatus,
  }) async => [0, 1];

  @override
  Future<File> saveOriginal(
    MediaFeed feed,
    MediaReportRecord record,
    int slot,
    File target, {
    void Function(String)? onStatus,
  }) {
    downloads.add(slot);
    return File('${target.path}.png').writeAsBytes(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
      ),
    );
  }

  @override
  Future<bool> resume() async => true;

  @override
  Future<MediaReportPage> list(
    MediaFeed feed,
    MediaReportFilter filter,
    int page,
    String search,
    String sort,
  ) async {
    filters.add(filter);
    return MediaReportPage.fromJson({
      'records': [
        {
          'external_id': '3555555',
          'provider': 'prop data',
          'public_source_id': '230950',
          'listing_slug': 'apartment-for-rent',
          'image_total': 5,
          'image_count': filter == MediaReportFilter.ready ? 5 : 0,
          'media_status': filter == MediaReportFilter.ready
              ? 'ready'
              : 'upload_pending',
        },
      ],
      'total': 1,
      'pageSize': 20,
      'stats': {'images_total': 5},
    });
  }
}

class _PublishFixture extends ProductionMediaReader {
  File? uploadedZip;
  bool fail = true;

  @override
  Future<Set<String>> publishArchive({
    required File file,
    required String digest,
    required List<Map<String, Object>> listings,
    required Set<String> expectedIds,
    void Function()? onArchiveSent,
  }) async {
    uploadedZip = file;
    onArchiveSent?.call();
    expect(await file.exists(), isTrue);
    expect((listings.single['source'] as Map)['listingId'], '123');
    final images = listings.single['images'] as List;
    expect(images, hasLength(2));
    expect(digest, hasLength(64));
    final archive = ZipDecoder().decodeBytes(await file.readAsBytes());
    for (final image in images) {
      expect(archive.findFile('${image['mediaId']}/banner.webp'), isNotNull);
      expect(archive.findFile('${image['mediaId']}/thumbnail.webp'), isNotNull);
    }
    if (fail) {
      throw const ProductionMediaException(
        'Publication temporarily unavailable.',
      );
    }
    return expectedIds;
  }
}

class _BatchReportFixture extends _MediaReportFixture {
  _BatchReportFixture({this.imagesPerListing = 1});
  final int imagesPerListing;
  int totalsReads = 0;

  @override
  Future<MediaTotals> totals() async {
    totalsReads++;
    return const MediaTotals(
      waiting: 22,
      total: 22,
      ready: 0,
      processing: 0,
      left: 22,
      today: 0,
    );
  }

  @override
  Future<MediaReportPage> list(
    MediaFeed feed,
    MediaReportFilter filter,
    int page,
    String search,
    String sort,
  ) async => MediaReportPage.fromJson({
    'records': [
      if (feed == MediaFeed.property && page == 1)
        for (var i = 0; i < 22; i++)
          {
            'external_id': 'item-$i',
            'provider': 'prop data',
            'image_total': imagesPerListing,
            'media_status': 'upload_pending',
          },
    ],
    'total': feed == MediaFeed.property ? 22 : 0,
    'pageSize': 22,
  });
}

class _ThresholdRuns extends _BatchRuns {
  int queuedImages = 499;

  @override
  Future<int> countUploadImages({bool verifiedOnly = false}) async =>
      queuedImages;
}

class _ThresholdPool extends DesktopSyncPool {
  _ThresholdPool(super.runs);

  final upload = Completer<void>();
  var starts = 0;
  bool? startedAutomatically;

  @override
  bool get canPublish => true;

  @override
  Future<void> syncNow({bool automatic = false}) {
    starts++;
    startedAutomatically = automatic;
    return upload.future;
  }
}

class _ArchiveSnapshotRuns extends DesktopImageRuns {
  _ArchiveSnapshotRuns(super.database);

  final listings = <DesktopImageRun>[];
  final confirmed = <String>{};

  @override
  Future<void> requeueUnavailableOutputs() async {}

  @override
  Future<int> countUploadImages({bool verifiedOnly = false}) async => listings
      .expand((run) => run.mediaIds.values)
      .where((id) => !confirmed.contains(id))
      .length;

  @override
  Future<List<DesktopImageRun>> uploadCandidates({
    bool verifiedOnly = false,
  }) async => List.of(listings);

  @override
  Future<Set<String>> committedIds(List<String> candidates) async =>
      confirmed.intersection(candidates.toSet());

  @override
  Future<void> saveArchiveCommit(
    Map<String, List<String>> published,
    String digest,
  ) async {
    confirmed.addAll(published.values.expand((ids) => ids));
  }
}

class _PausedArchivePublisher extends ProductionMediaReader {
  final uploaded = Completer<Set<String>>();
  final release = Completer<void>();

  @override
  Future<Set<String>> publishArchive({
    required File file,
    required String digest,
    required List<Map<String, Object>> listings,
    required Set<String> expectedIds,
    void Function()? onArchiveSent,
  }) async {
    final zip = ZipDecoder().decodeBytes(await file.readAsBytes());
    expect(
      zip.files,
      hasLength(1001),
    ); // 500 images, two variants each, and the manifest.
    uploaded.complete(expectedIds);
    onArchiveSent?.call();
    await release.future;
    return expectedIds;
  }
}

class _FixtureProcessingLock implements RandomAccessFile {
  @override
  Future<void> close() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _BatchRuns extends DesktopImageRuns {
  _BatchRuns()
    : super(DatabaseService(workspace: WorkspaceManager(), inMemory: true));
  List<DesktopBatchItem> saved = [];
  List<DesktopBatchItem> queued = [];
  final cached = <String>{};
  final started = <String>[];
  final releaseFirst = Completer<void>();
  List<DesktopImageRun> history = [];

  @override
  Future<RandomAccessFile?> tryLockProcessing() async =>
      _FixtureProcessingLock();

  @override
  Future<List<DesktopImageRun>> recent() async => history;

  @override
  Future<List<DesktopBatchItem>> restoreBatch({bool prefetch = false}) async =>
      List.of(prefetch ? queued : saved);

  @override
  Future<void> saveBatch(
    List<DesktopBatchItem> items, {
    bool prefetch = false,
  }) async {
    if (items.length > 20) throw StateError('Batch exceeded 20 listings.');
    if (prefetch) {
      queued = List.of(items);
    } else {
      saved = List.of(items);
    }
  }

  @override
  bool originalsReady(DesktopBatchItem item) =>
      cached.contains(item.record.sourceId);

  @override
  int cachedOriginalCount(DesktopBatchItem item) =>
      originalsReady(item) ? item.record.bucketImageCount : 0;

  @override
  Future<bool> cacheOriginals(
    ProductionMediaReader reader,
    DesktopBatchItem item,
    bool Function() stopping,
  ) async {
    if (stopping()) return false;
    cached.add(item.record.sourceId);
    return true;
  }

  @override
  Future<void> clearOriginals(DesktopBatchItem item) async {}
  @override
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
    started.add(record.sourceId);
    if (saved.first.record.sourceId != record.sourceId || paused()) {
      throw StateError('Batch did not preserve the active item.');
    }

    if (started.length == 1) await releaseFirst.future;
  }
}

class _FakeDeviceInfoService implements DeviceInfoService {
  @override
  Future<DeviceInfo> detectHardware() async {
    return DeviceInfo(
      osName: 'Microsoft Windows 10 IoT Enterprise LTSC',
      osVersion: '10.0.19044',
      osBuild: '19044',
      osArchitecture: '64-bit',
      cpuManufacturer: 'AuthenticAMD',
      cpuModel: 'AMD Ryzen 5 PRO 4650U with Radeon Graphics',
      physicalCores: 6,
      logicalProcessors: 12,
      baseClockMhz: 2100,
      maxClockMhz: 4000,
      totalRamBytes: 16 * 1024 * 1024 * 1024,
      availableRamBytes: 8 * 1024 * 1024 * 1024,
      gpuName: 'AMD Radeon(TM) Graphics',
      totalStorageBytes: 512 * 1024 * 1024 * 1024,
      availableStorageBytes: 380 * 1024 * 1024 * 1024,
      cpuUtilizationPercent: 24,
      ramUtilizationPercent: 50,
      detectedAt: DateTime(2026, 12, 2, 10, 0),
    );
  }

  @override
  Future<LiveMetrics> sampleLiveMetrics() async {
    return const LiveMetrics(
      cpuUtilizationPercent: 28,
      ramUtilizationPercent: 52,
      totalRamBytes: 16 * 1024 * 1024 * 1024,
      availableRamBytes: 7 * 1024 * 1024 * 1024,
    );
  }
}

void main() {
  test(
    'High mode overlaps two image jobs, preserves checkpoints after one fails',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'high-image-pipeline-',
      );
      final db = DatabaseService(
        workspace: WorkspaceManager(customRootPath: root.path),
        inMemory: true,
      );
      final runs = DesktopImageRuns(db);
      final reader = _ConcurrentMediaFixture()..failSecond = true;
      addTearDown(() async {
        reader.close();
        await db.close();
        await root.delete(recursive: true);
      });
      final record = MediaReportRecord.fromJson({
        'external_id': 'fixture',
        'provider': 'prop data',
        'public_source_id': '123',
        'image_total': 3,
      });
      final high = ProcessingConfig.defaults(8).copyWith(
        performanceMode: PerformanceMode.high,
        workerThreads: 8,
        cpuLimitPercent: 100,
      );
      expect(high.imageConcurrency, 2);
      expect(
        high.copyWith(performanceMode: PerformanceMode.low).imageConcurrency,
        1,
      );
      expect(high.copyWith(workerThreads: 1).imageConcurrency, 1);
      DesktopImageRun? result;
      await runs.process(
        reader: reader,
        feed: MediaFeed.property,
        record: record,
        config: high,
        paused: () => false,
        onChanged: (run) => result = run,
      );
      expect(reader.maximumActive, 2);
      expect(reader.active, 0);
      expect(result!.status, 'Processed locally');
      expect(result!.error, contains('Skipped images:'));
      expect(result!.completed, 2);
      final checkpoint = result!.mediaId('0');
      await runs.enqueueRecovery((await runs.recoveryEntries()).single);
      reader.failSecond = false;
      await runs.process(
        reader: reader,
        feed: MediaFeed.property,
        record: record,
        config: high,
        paused: () => false,
        onChanged: (run) => result = run,
        automaticRetry: true,
      );
      expect(result!.status, 'Processed locally');
      expect(result!.completed, 3);
      expect(result!.mediaId('0'), checkpoint);
      expect(result!.outputs['1']!.first['sourceReadMs'], isNonNegative);
      for (final slot in ['0', '1', '2']) {
        for (final variant in result!.variants(slot)) {
          expect(await File(variant.path).exists(), isTrue);
        }
      }
    },
  );

  test('ProcessingConfig validation clamps threads without changing mode', () {
    const config = ProcessingConfig(
      performanceMode: PerformanceMode.high,
      cpuLimitPercent: 120,
      workerThreads: 24,
      isDarkMode: true,
    );
    final result = config.validate(12);
    expect(result.wasAdjusted, isTrue);
    expect(result.config.workerThreads, 12);
    expect(result.config.cpuLimitPercent, 100);
    expect(result.config.performanceMode, PerformanceMode.high);
  });

  test('MediaProcessingEngine computes throttled duty cycle correctly', () {
    const throttled = ProcessingConfig(
      performanceMode: PerformanceMode.low,
      cpuLimitPercent: 25,
      workerThreads: 6,
      isDarkMode: false,
    );
    expect(
      MediaProcessingEngine.computeDutyCycle(throttled, 12),
      closeTo(0.5, 0.01),
    );
  });

  test(
    'SQLite schema, offline sync queue, conflict guard & cleanup work',
    () async {
      final tempDir = Directory.systemTemp.createTempSync('findmy_db_test_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      final workspace = WorkspaceManager(customRootPath: tempDir.path);
      await workspace.ensureWorkspaceInitialized();

      expect(
        workspace.bannerPath('FM-2048', 'f7ff95', 'luxury-villa'),
        endsWith(
          'media_f7ff95${Platform.pathSeparator}luxury-villa-full-banner.webp',
        ),
      );

      final dbService = DatabaseService(workspace: workspace, inMemory: false);
      final db = await dbService.open();
      addTearDown(dbService.close);

      // Verify all 10 tables exist.
      final tables = (await db.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table'",
      )).map((r) => r['name'] as String).toSet();
      for (final expected in [
        'jobs',
        'media_assets',
        'media_variants',
        'downloads',
        'processing_tasks',
        'upload_batches',
        'upload_receipts',
        'sync_queue',
        'sync_state',
        'app_settings',
      ]) {
        expect(tables.contains(expected), isTrue, reason: 'Missing $expected');
      }

      final jobRepo = JobRepository(dbService);
      await jobRepo.claimJob(
        jobId: 'FM-900',
        listingId: 'LST-1',
        vertical: 'real_estate',
        attemptId: 'att-2',
        sourceRevision: 5,
        status: 'processing',
      );
      // Stale revision 2 must not overwrite revision 5.
      await jobRepo.claimJob(
        jobId: 'FM-900',
        listingId: 'LST-1',
        vertical: 'real_estate',
        attemptId: 'att-1',
        sourceRevision: 2,
        status: 'queued',
      );
      final rows = await db.query('jobs', where: "job_id = 'FM-900'");
      expect(rows.first['source_revision'], 5);
      expect(rows.first['status'], 'processing');

      Future<int> saveBatch() => jobRepo.recordUploadBatch(
        jobId: 'FM-900',
        zipPath: 'fixture.zip',
        sha256Digest: 'digest',
        uploadStatus: 'pending',
      );
      final batchId = await saveBatch();
      Future<void> saveReceipt(String status, {bool finalized = false}) =>
          jobRepo.recordUploadReceipt(
            jobId: 'FM-900',
            batchId: batchId,
            receiptId: 'fixture-receipt',
            publicationStatus: status,
            dbFinalized: finalized,
          );
      await expectLater(
        saveReceipt('staged', finalized: true),
        throwsArgumentError,
      );
      await saveReceipt('published', finalized: true);
      expect(await saveBatch(), batchId);
      await saveReceipt('staged');
      final receipt = (await db.query('upload_receipts')).single;
      expect(receipt['publication_status'], 'published');
      expect(receipt['db_finalized'], 1);

      // Offline sync queue retains pending operations until API is online.
      final syncRepo = SyncRepository(dbService);
      final api = LocalWorkerApiService(online: false);
      final syncService = SyncService(
        repository: syncRepo,
        queueService: SyncQueueService(syncRepo),
        apiService: api,
      );
      await syncService.syncCriticalTransition(
        idempotencyKey: 'key-1',
        jobId: 'FM-900',
        attemptId: 'att-2',
        sourceRevision: 5,
        operationType: 'job_claimed',
        payloadJson: '{}',
      );
      expect(await syncRepo.getPendingCount(), 1);
      expect(syncService.state.value.serverStatus, 'Offline');

      api.online = true;
      await syncService.syncNow();
      expect(await syncRepo.getPendingCount(), 0);
      expect(syncService.state.value.serverStatus, 'Connected');

      // Startup reconciliation + cleanup preserves SQLite history.
      final rec = ReconciliationService(
        jobRepository: jobRepo,
        apiService: api,
        cleanupService: CleanupService(workspace),
      );
      await rec.recoverOnStartup();
      expect((await db.query('jobs', where: "job_id = 'FM-900'")).length, 1);

      syncService.dispose();
    },
  );

  testWidgets('fresh PCs can process with API sign-in and no cloud DB URL', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    final database = DatabaseService(
      workspace: WorkspaceManager(),
      inMemory: true,
    );
    final runs = DesktopImageRuns(database);
    final pool = DesktopSyncPool(runs);
    final neon = NeonSyncService();
    final reader = _BatchReportFixture();
    final repository = SyncRepository(database);
    final sync = SyncService(
      repository: repository,
      queueService: SyncQueueService(repository),
      apiService: LocalWorkerApiService(online: false),
    );
    final config = ProcessingConfig.defaults(2);
    final engine = MediaProcessingEngine(
      initialConfig: config,
      logicalProcessors: 2,
    );
    addTearDown(() async {
      pool.dispose();
      neon.dispose();
      reader.close();
      sync.dispose();
      await engine.dispose();
      await database.close();
    });
    await tester.pumpWidget(
      ShadApp(
        home: MainShell(
          requireProductionSignIn: true,
          resumeMediaSession: true,
          config: config,
          deviceInfo: null,
          isRefreshingHardware: false,
          engine: engine,
          syncService: sync,
          desktopRuns: runs,
          uploadPool: pool,
          neonSync: neon,
          mediaReader: reader,
          workspacePath: '',
          databasePath: '',
          storageBreakdown: const {},
          onRefreshStorage: () async {},
          onRefreshHardware: () async {},
          onRefreshMetrics: () async {},
          onConfigChanged: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(neon.configured, isFalse);
    expect(find.text('Media Processing'), findsOneWidget);
    expect(find.text('Cloud DB required'), findsNothing);
    final start = tester.widget<ShadButton>(
      find.widgetWithText(ShadButton, 'Start'),
    );
    expect(start.enabled, isTrue);
    expect(start.onPressed, isNotNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test(
    'NativeImageProcessor encodes PNG via FFI libvips with SEO & SHA256',
    () async {
      final tempDir = Directory.systemTemp.createTempSync('findmy_vips_test_');
      addTearDown(() {
        if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
      });

      // Valid 1x1 red PNG.
      final pngBytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
      );
      final inputFile = File(
        '${tempDir.path}${Platform.pathSeparator}Luxury Villa Front.png',
      );
      await inputFile.writeAsBytes(pngBytes);

      final outDir = '${tempDir.path}${Platform.pathSeparator}out';
      final processor = NativeImageProcessor();
      addTearDown(processor.dispose);

      final bundle = await processor.processFile(
        inputPath: inputFile.path,
        outputDir: outDir,
        config: ProcessingConfig.defaults(4),
      );

      expect(bundle.variants.length, 2);
      final banner = bundle.variants.firstWhere((v) => v.variant == 'banner');
      final thumb = bundle.variants.firstWhere((v) => v.variant == 'thumbnail');

      expect(banner.publicName, 'luxury-villa-front-full-banner.webp');
      expect(thumb.publicName, 'luxury-villa-front-full-thumbnail.webp');
      expect(
        banner.bytes,
        lessThanOrEqualTo(NativeImageProcessor.bannerMaxBytes),
      );
      expect(
        thumb.bytes,
        lessThanOrEqualTo(NativeImageProcessor.thumbnailMaxBytes),
      );
      expect(thumb.bytes, lessThan(banner.bytes));
      expect(banner.sha256.length, 64);
      expect(thumb.sha256.length, 64);
      expect(
        File('$outDir${Platform.pathSeparator}banner.webp').existsSync(),
        isTrue,
      );
      expect(
        File('$outDir${Platform.pathSeparator}thumbnail.webp').existsSync(),
        isTrue,
      );
      const storage = StorageService();
      final workspace = WorkspaceManager(customRootPath: outDir);
      final packer = ZipService(workspace: workspace, storage: storage);
      const mediaId = 'media_af24467fbecefe4d07c4030c69b6950c';
      final zip = await packer.packageJob(
        jobId: 'gallery-fixture',
        allocatedImages: {mediaId: bundle},
      );
      expect(zip.sha256Digest, await storage.sha256File(zip.zipPath));
      final archive = ZipDecoder().decodeBytes(
        await File(zip.zipPath).readAsBytes(),
      );
      final manifest = jsonDecode(
        utf8.decode(archive.findFile('manifest.json')!.content),
      );
      expect(manifest, {
        'version': 1,
        'files': {
          '$mediaId/banner.webp': {
            'bytes': banner.bytes,
            'sha256': banner.sha256,
          },
          '$mediaId/thumbnail.webp': {
            'bytes': thumb.bytes,
            'sha256': thumb.sha256,
          },
        },
      });
      expect(archive.findFile('$mediaId/banner.webp')!.size, banner.bytes);
      expect(archive.findFile('$mediaId/thumbnail.webp')!.size, thumb.bytes);
    },
  );

  test('manual run pauses between images and resumes from SQLite', () async {
    final temp = Directory.systemTemp.createTempSync('findmy_desktop_runs_');
    final db = DatabaseService(
      workspace: WorkspaceManager(customRootPath: temp.path),
    );
    final reader = _MediaReportFixture();
    addTearDown(() async {
      reader.close();
      await db.close();
      await temp.delete(recursive: true);
    });
    final runs = DesktopImageRuns(db);
    final listing = (await reader.list(
      MediaFeed.property,
      MediaReportFilter.pending,
      1,
      '',
      'newest',
    )).records.single;
    var pause = false;
    Future<void> go({required bool pauseAfterFirst}) => runs.process(
      reader: reader,
      feed: MediaFeed.property,
      record: listing,
      config: ProcessingConfig.defaults(2),
      paused: () => pause,
      onChanged: (run) {
        if (pauseAfterFirst && run.completed == 1) pause = true;
      },
    );
    expect(await runs.recent(), isEmpty);
    final queueItem = (feed: MediaFeed.property, record: listing);
    await runs.saveBatch([queueItem], prefetch: true);
    expect(runs.originalsReady(queueItem), isFalse);
    expect(await runs.cacheOriginals(reader, queueItem, () => false), isTrue);
    expect(runs.originalsReady(queueItem), isTrue);
    expect(reader.downloads, [0, 1]);
    reader.downloads.clear();
    await db.close();
    final queued = await runs.restoreBatch(prefetch: true);
    expect(queued.single.record.sourceId, listing.sourceId);
    expect(runs.originalsReady(queued.single), isTrue);
    await go(pauseAfterFirst: true);
    expect(reader.downloads, isEmpty);
    final first = (await runs.recent()).single;
    expect(first.status, 'Paused');
    final mediaId = first.mediaId('0');
    expect(mediaId, matches(r'^media_[a-f0-9]{32}$'));
    await runs.saveBatch([(feed: MediaFeed.property, record: listing)]);
    await db.close();
    final recovered = await runs.restoreBatch();
    expect(recovered.single.record.sourceId, listing.sourceId);
    expect(recovered.single.feed, MediaFeed.property);
    for (final variant in (await runs.recent()).single.variants('0')) {
      expect(await File(variant.path).exists(), isTrue);
    }
    pause = false;
    await go(pauseAfterFirst: false);
    expect(reader.downloads, isEmpty);
    final ready = (await runs.recent()).single;
    expect(ready.status, 'Processed locally');
    expect(ready.mediaId('0'), mediaId);
    expect(ready.mediaId('1'), matches(r'^media_[a-f0-9]{32}$'));
    expect(ready.mediaId('1'), isNot(mediaId));
    expect(
      ready.variants('1').map((row) => row.name),
      unorderedEquals(['banner.webp', 'thumbnail.webp']),
    );
    expect(
      ready.variants('0').every((row) => File(row.path).existsSync()),
      isTrue,
    );

    final uploadPool = DesktopSyncPool(runs);
    addTearDown(uploadPool.dispose);
    await uploadPool.refresh();
    expect(uploadPool.pending, 0);
    expect(uploadPool.unverified, 2);
    expect(await uploadPool.items(), isEmpty);
    await uploadPool.listingCompleted();
    expect(uploadPool.logs, isEmpty);
    await db.close();
    await uploadPool.refresh();
    expect(uploadPool.unverified, 2);
    // Recreate the previous on-disk schema to exercise upgrading saved outputs.
    final legacyDb = await db.database;
    await legacyDb.execute(
      'ALTER TABLE desktop_image_runs DROP COLUMN media_ids',
    );
    await legacyDb.execute('PRAGMA user_version = 3');
    await db.close();
    final migrated = (await runs.recent()).single;
    expect(migrated.outputs, ready.outputs);
    expect(migrated.mediaIds.keys, unorderedEquals(['0', '1']));
    expect(migrated.mediaId('0'), matches(r'^media_[a-f0-9]{32}$'));
    expect(migrated.mediaId('1'), matches(r'^media_[a-f0-9]{32}$'));
    expect(migrated.mediaId('1'), isNot(migrated.mediaId('0')));
    await db.close();
    expect((await runs.recent()).single.mediaIds, migrated.mediaIds);
    expect(reader.downloads, isEmpty);
    final largeOutputs = <String, Object?>{};
    final largeIds = <String, String>{};
    for (var i = 0; i < 1001; i++) {
      largeOutputs['$i'] = migrated.outputs['0'];
      largeIds['$i'] = 'media_${(i + 1).toRadixString(16).padLeft(32, '0')}';
    }
    await (await db.database).update(
      'desktop_image_runs',
      {'outputs': jsonEncode(largeOutputs), 'media_ids': jsonEncode(largeIds)},
      where: 'key = ?',
      whereArgs: [migrated.key],
    );
    await uploadPool.listingCompleted();
    expect(uploadPool.pending, 0);
    expect(uploadPool.unverified, 1001);
    expect(uploadPool.logs, isEmpty);
    final oldZip =
        await ZipService(
          workspace: db.workspace,
          storage: const StorageService(),
        ).packageFiles(
          jobId: 'pool-0011223344556677-1',
          allocatedImages: {
            for (final entry in ready.outputs.entries)
              migrated.mediaId(entry.key): [
                for (final variant in entry.value)
                  (
                    name: variant['name'] as String,
                    path: variant['path'] as String,
                    bytes: variant['bytes'] as int,
                    sha256: variant['sha256'] as String,
                  ),
              ],
          },
        );
    await (await db.database).update(
      'desktop_image_runs',
      {
        'status': 'Retry needed',
        'error': 'Reprocess to verify the production source.',
        'outputs': jsonEncode(migrated.outputs),
        'media_ids': jsonEncode(migrated.mediaIds),
      },
      where: 'key = ?',
      whereArgs: [migrated.key],
    );
    await runs.returnUnverifiedRuns(previouslyReturnedOnly: true);
    await uploadPool.refresh();
    expect(uploadPool.unverified, 0);
    final returned = (await runs.recent()).single;
    expect(returned.status, 'Pending');
    expect(returned.outputs, isEmpty);
    expect(await File(oldZip.zipPath).exists(), isFalse);
    for (final slot in ready.outputs.keys) {
      for (final variant in ready.variants(slot)) {
        expect(await File(variant.path).exists(), isFalse);
      }
    }
    await go(pauseAfterFirst: false);
    expect(reader.downloads, [0, 1]);
    final publisher = _PublishFixture()..canPublishArchive = true;
    addTearDown(publisher.close);
    final verified = {
      for (final entry in ready.outputs.entries)
        entry.key: [
          for (final variant in entry.value)
            {
              ...(variant as Map),
              'source': {
                'vertical': 'property',
                'provider': 'prop data',
                'id': 'fixture',
                'listingId': '123',
                'proof': 'a' * 64,
              },
            },
        ],
    };
    await (await db.database).update(
      'desktop_image_runs',
      {
        'status': 'Processed locally',
        'outputs': jsonEncode(verified),
        'media_ids': jsonEncode(ready.mediaIds),
      },
      where: 'key = ?',
      whereArgs: [ready.key],
    );
    uploadPool.publisher = publisher;
    await uploadPool.refresh();
    expect(uploadPool.pending, 2);
    expect(uploadPool.unverified, 0);
    await uploadPool.syncNow(automatic: true);
    expect(publisher.uploadedZip, isNull);
    expect(uploadPool.waitingForNextBatch, 2);
    expect(uploadPool.syncStatus, 'Waiting for 500 ready images.');
    final stages = <String>{};
    uploadPool.addListener(() {
      if (uploadPool.syncStatus case final status?) stages.add(status);
    });
    await uploadPool.syncNow();
    expect(stages, contains('Preparing one ZIP for 2 images…'));
    expect(
      stages,
      contains('ZIP sent. Waiting for production to confirm 2 images…'),
    );
    expect(
      uploadPool.syncStatus,
      'Sync stopped. Publication temporarily unavailable.',
    );
    expect(uploadPool.syncFailed, isTrue);
    expect(await publisher.uploadedZip!.exists(), isTrue);
    expect(await runs.countUploadImages(), 2);
    publisher.fail = false;
    await uploadPool.syncNow();
    expect(await publisher.uploadedZip!.exists(), isFalse);
    expect(uploadPool.syncStatus, 'Sync complete.');
    expect(uploadPool.syncFailed, isFalse);
    expect(uploadPool.syncedImages, 2);
    expect(uploadPool.syncTotal, 2);
    expect(await runs.countUploadImages(), 0);
    expect((await runs.recent()).single.status, 'Synced to production');
  });

  test('500 ready images trigger upload without blocking the worker', () async {
    final runs = _ThresholdRuns();
    final pool = _ThresholdPool(runs);
    addTearDown(pool.dispose);
    await pool.listingCompleted();
    expect(pool.starts, 0);
    runs.queuedImages = 500;
    await pool.listingCompleted().timeout(const Duration(seconds: 1));
    expect(pool.starts, 1);
    expect(pool.startedAutomatically, isTrue);
    expect(pool.upload.isCompleted, isFalse);
    pool.upload.complete();
  });

  test(
    'one automatic ZIP freezes 500 images and leaves new outputs queued',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'findmy-archive-snapshot-',
      );
      final db = DatabaseService(
        workspace: WorkspaceManager(customRootPath: dir.path),
        inMemory: true,
      );
      final runs = _ArchiveSnapshotRuns(db);
      final pool = DesktopSyncPool(runs);
      final publisher = _PausedArchivePublisher()..canPublishArchive = true;
      pool.publisher = publisher;
      addTearDown(() async {
        pool.dispose();
        publisher.close();
        await db.close();
        await dir.delete(recursive: true);
      });

      final variant = File('${dir.path}/fixture.webp');
      final bytes = List<int>.filled(24, 1);
      await variant.writeAsBytes(bytes);
      final digest = const StorageService().sha256Bytes(bytes);
      DesktopImageRun listing(int i) => DesktopImageRun.fromRow({
        'key': 'listing-$i',
        'title': 'Fixture $i',
        'status': 'Processed locally',
        'expected': 5,
        'updated_at': '2026-12-05T00:00:00Z',
        'listing_id': '$i',
        'media_ids': jsonEncode({
          for (var slot = 0; slot < 5; slot++)
            '$slot':
                'media_${(i * 5 + slot).toRadixString(16).padLeft(32, '0')}',
        }),
        'outputs': jsonEncode({
          for (var slot = 0; slot < 5; slot++)
            '$slot': [
              for (final name in ['banner.webp', 'thumbnail.webp'])
                {
                  'name': name,
                  'path': variant.path,
                  'bytes': bytes.length,
                  'sha256': digest,
                  'source': {
                    'vertical': 'property',
                    'provider': 'prop data',
                    'id': '$i',
                    'listingId': '$i',
                    'proof': '0' * 64,
                  },
                },
            ],
        }),
      });

      runs.listings.addAll(List.generate(100, listing));
      final upload = pool.syncNow(automatic: true);
      final sent = await Future.any([
        publisher.uploaded.future,
        upload.then<Set<String>>(
          (_) => throw StateError(
            pool.syncStatus ?? "Sync finished before uploading.",
          ),
        ),
      ]).timeout(const Duration(seconds: 15));
      expect(sent, hasLength(500));
      runs.listings.add(listing(100));
      await pool.listingCompleted();
      expect(pool.waitingForNextBatch, 5);
      expect(await pool.items(), hasLength(5));
      publisher.release.complete();
      await upload;
      expect(runs.confirmed, sent);
      expect(pool.syncedImages, 500);
      expect(pool.pending, 5);
    },
  );

  testWidgets('Dashboard shows actual listing progress and idle state', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 950);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final active = BucketItem(
      feed: MediaFeed.property,
      isActive: true,
      record: MediaReportRecord.fromJson({
        'external_id': '2995097',
        'provider': 'prop data',
        'public_source_id': '232142',
        'image_total': 5,
      }),
      run: DesktopImageRun.fromRow({
        'key': 'test-listing',
        'title': 'Test listing',
        'status': 'Processing',
        'expected': 5,
        'updated_at': '2026-12-04T00:00:00Z',
        'outputs': '{"0":[],"1":[]}',
        'media_ids': '{}',
      }),
    );
    DesktopRunnerStats? lastRunner;
    Widget screen({List<BucketItem> items = const [], bool stopping = false}) =>
        ShadApp(
          home: DashboardPage(
            config: ProcessingConfig.defaults(2),
            deviceInfo: null,
            bucket: items,
            readyToSync: 40,
            mediaTotals: MediaTotals.fromRows([
              for (final (listings, images) in [
                (100, 500),
                (200, 600),
                (9, 134),
              ])
                {
                  'listings_pending': listings,
                  'images_left': images,
                  'images_total': images + 10,
                  'images_ready': 10,
                  'images_processing': 0,
                  'processed_today': 0,
                },
            ]),
            lastRunner: lastRunner,
            isProcessing: items.isNotEmpty,
            isStopping: stopping,
          ),
        );
    await tester.pumpWidget(screen());
    expect(find.text('Images ready to sync'), findsOneWidget);
    expect(find.text('40'), findsOneWidget);
    expect(find.text('Listings remaining'), findsOneWidget);
    expect(find.text('309'), findsOneWidget);
    expect(find.text('Images remaining'), findsOneWidget);
    expect(find.text('1,234'), findsOneWidget);
    expect(find.text('Images cached & ready'), findsNothing);
    expect(
      find.text('Select a listing in Media or click Start.'),
      findsOneWidget,
    );
    expect(find.textContaining('Throughput:'), findsNothing);
    await tester.pumpWidget(screen(items: [active]));
    expect(find.text('Test listing · 232142'), findsOneWidget);
    expect(find.text('2 of 5 images processed on this device'), findsOneWidget);
    await tester.pumpWidget(screen(items: [active], stopping: true));
    expect(find.text('Stopping after current bucket'), findsOneWidget);
    lastRunner = (images: 40, retries: 1, elapsed: const Duration(minutes: 2));
    await tester.pumpWidget(screen());
    expect(find.textContaining('20.0 images/min'), findsOneWidget);
  });

  testWidgets('Settings shows active sync progress and the outcome', (
    tester,
  ) async {
    var reverted = false;
    final pool = DesktopSyncPool(_BatchRuns())
      ..syncing = true
      ..syncTotal = 5
      ..syncStatus = 'Preparing ZIP';
    addTearDown(pool.dispose);
    Widget screen() => ShadApp(
      home: SettingsPage(
        config: ProcessingConfig.defaults(2),
        onConfigChanged: (_) {},
        uploadPool: pool,
        onRevertProcessing: () => reverted = true,
      ),
    );
    await tester.pumpWidget(screen());
    expect(find.text('Preparing ZIP'), findsOneWidget);
    final progress = find.byWidgetPredicate(
      (widget) =>
          widget is ShadProgress &&
          widget.semanticsLabel == 'Production sync progress',
    );
    expect(tester.widget<ShadProgress>(progress).value, isNull);

    pool
      ..syncing = false
      ..syncedImages = 5
      ..syncStatus = 'Sync complete.';
    await tester.pumpWidget(screen());
    await tester.pumpAndSettle();
    expect(tester.widget<ShadProgress>(progress).value, 1);
    expect(find.text('5 / 5 images confirmed by production'), findsOneWidget);
    pool.pending = 40;
    await tester.pumpWidget(screen());
    final syncButton = find.widgetWithText(ShadButton, 'Sync now');
    expect(tester.widget<ShadButton>(syncButton).enabled, isTrue);
    await tester.tap(find.text('Revert processing'));
    await tester.pumpAndSettle();
    expect(find.text('Revert local processing?'), findsOneWidget);
    await tester.tap(find.widgetWithText(ShadButton, 'Revert processing').last);
    await tester.pumpAndSettle();
    expect(reverted, isTrue);
  });

  testWidgets(
    'Media uses production listings while Processed only shows local outputs',
    (tester) async {
      final reader = _MediaReportFixture();
      final mediaKey = GlobalKey<MediaPageState>();
      addTearDown(reader.close);
      await tester.pumpWidget(
        ShadApp(
          home: MediaPage(key: mediaKey, requireSignIn: true, reader: reader),
        ),
      );
      await tester.pumpAndSettle();

      expect(reader.filters, [
        MediaReportFilter.pending,
        MediaReportFilter.pending,
        MediaReportFilter.pending,
      ]);
      expect(find.text('Business / Listing'), findsOneWidget);
      expect(find.text('Source URL'), findsOneWidget);
      expect(find.text('3555555'), findsAtLeastNWidgets(1));
      expect(find.text('Process'), findsNothing);
      expect(find.byIcon(LucideIcons.play), findsAtLeastNWidgets(1));
      expect(find.byIcon(LucideIcons.upload), findsAtLeastNWidgets(1));
      await tester.tap(find.byType(ShadCheckbox).first);
      await tester.pumpAndSettle();
      expect(find.text('3 selected'), findsOneWidget);
      expect(find.text('Process'), findsOneWidget);

      mediaKey.currentState!.setFilter(MediaReportFilter.ready);
      await tester.pumpAndSettle();
      expect(reader.filters, [
        MediaReportFilter.pending,
        MediaReportFilter.pending,
        MediaReportFilter.pending,
      ]);
      expect(
        find.text('Images processed with this app will appear here.'),
        findsOneWidget,
      );
      expect(find.byIcon(LucideIcons.play), findsNothing);
    },
  );
  testWidgets('returning old outputs to Media removes them from Done', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final reader = _MediaReportFixture();
    addTearDown(reader.close);
    final mediaKey = GlobalKey<MediaPageState>();
    final runs = _BatchRuns();
    DesktopImageRun run(String status, {String? error}) =>
        DesktopImageRun.fromRow({
          'key': 'test-listing',
          'title': 'Test listing',
          'status': status,
          'expected': 5,
          'updated_at': '2026-12-02T00:00:00Z',
          'outputs': jsonEncode({for (var i = 0; i < 5; i++) '$i': []}),
          'media_ids': jsonEncode({
            for (var i = 0; i < 5; i++) '$i': 'image-$i',
          }),
          'listing_id': '232142',
          'error': error,
        });
    runs.history = [run('Processed locally')];
    final totals = <int>[];
    await tester.pumpWidget(
      ShadApp(
        home: MediaPage(
          key: mediaKey,
          requireSignIn: true,
          reader: reader,
          runs: runs,
          onLocalCompletedChanged: totals.add,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(totals.last, 5);
    mediaKey.currentState!.setFilter(MediaReportFilter.ready);
    await tester.pumpAndSettle();
    expect(find.text('Listing ID'), findsOneWidget);
    expect(find.text('232142'), findsNWidgets(5));
    expect(find.widgetWithText(ShadButton, 'Preview'), findsNWidgets(5));

    runs.history = [
      run('Retry needed', error: 'Reprocess to verify the production source.'),
    ];
    await mediaKey.currentState!.refreshLocalData();
    await tester.pumpAndSettle();
    expect(totals.last, 0);
  });

  testWidgets('Stop drains the 20-image bucket without admitting more', (
    tester,
  ) async {
    final reader = _BatchReportFixture(imagesPerListing: 5);
    final runs = _BatchRuns();
    final key = GlobalKey<MediaPageState>();
    addTearDown(reader.close);
    await tester.pumpWidget(
      ShadApp(
        home: MediaPage(
          key: key,
          requireSignIn: true,
          reader: reader,
          config: ProcessingConfig.defaults(2),
          runs: runs,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(runs.started, isEmpty);
    final processing = key.currentState!.startProcessing();
    await tester.pumpAndSettle();
    expect(runs.started, ['item-0']);
    expect(runs.saved.length, 4);
    expect(runs.cached, {'item-4', 'item-5', 'item-6', 'item-7'});
    expect(find.text('20 / 20'), findsNWidgets(2));
    final refresh = key.currentState!.refreshAll();
    await tester.pumpAndSettle();
    await refresh;
    expect(reader.totalsReads, 1);
    expect(runs.started, ['item-0']);
    expect(runs.saved.length, 4);
    key.currentState!.stopProcessing();
    runs.releaseFirst.complete();
    await tester.pumpAndSettle();
    await processing;
    expect(runs.started, List.generate(4, (i) => 'item-$i'));
    expect(runs.saved, isEmpty);
    expect(runs.queued.map((item) => item.record.sourceId), [
      'item-4',
      'item-5',
      'item-6',
      'item-7',
    ]);
  });
  testWidgets(
    'row Play saves later listings and processes them in click order',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 1150);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final reader = _BatchReportFixture();
      final runs = _BatchRuns();
      addTearDown(reader.close);

      await tester.pumpWidget(
        ShadApp(
          home: MediaPage(
            requireSignIn: true,
            reader: reader,
            runs: runs,
            config: ProcessingConfig.defaults(2),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Finder play(int index) =>
          find.byKey(ValueKey(('row-play', 'prop data', 'item-$index')));
      await tester.tap(play(0));
      await tester.pumpAndSettle();
      expect(runs.started, ['item-0']);

      await tester.tap(play(2));
      await tester.tap(play(1));
      await tester.pumpAndSettle();
      expect(runs.started, ['item-0']);
      expect(runs.queued.map((item) => item.record.sourceId), [
        'item-2',
        'item-1',
      ]);
      expect(runs.cached, {'item-2', 'item-1'});
      expect(find.text('Ready in queue'), findsNWidgets(2));
      expect(tester.widget<ShadIconButton>(play(1)).onPressed, isNull);

      runs.releaseFirst.complete();
      await tester.pumpAndSettle();
      expect(runs.started, ['item-0', 'item-2', 'item-1']);
      expect(runs.saved, isEmpty);
      expect(runs.queued, isEmpty);
    },
  );
  testWidgets('top bar shows Refresh and one Start or Stop action', (
    tester,
  ) async {
    var refreshes = 0;
    Future<void> show({bool busy = false, bool stopping = false}) async {
      await tester.pumpWidget(
        ShadApp(
          home: TopHeader(
            isDarkMode: true,
            onThemeChanged: (_) {},
            showProcessingControls: true,
            onStart: () {},
            onStop: stopping ? null : () {},
            stopMode: busy,
            isStopping: stopping,
            onRefresh: () => refreshes++,
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await show();
    expect(find.text('Start'), findsOneWidget);
    expect(find.text('Stop'), findsNothing);
    await tester.tap(find.byIcon(LucideIcons.refreshCw));
    expect(refreshes, 1);

    await show(busy: true);
    expect(find.text('Start'), findsNothing);
    expect(find.text('Stop'), findsOneWidget);

    await show(busy: true, stopping: true);
    expect(find.text('Stopping…'), findsOneWidget);
    expect(find.text('Start'), findsNothing);
    expect(find.text('Stop'), findsNothing);
  });
  testWidgets('startup keeps protected app navigation locked before sign-in', (
    tester,
  ) async {
    await tester.pumpWidget(
      MediaServiceApp(
        deviceInfoService: _FakeDeviceInfoService(),
        enableLiveMetricsTimer: false,
        useInMemoryDb: true,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Sign in to FindMy'), findsOneWidget);
    expect(find.text('Dashboard'), findsNothing);
    expect(find.text('Test'), findsNothing);
    expect(find.text('Production · Sign in required'), findsOneWidget);
  });

  testWidgets('Settings Device Info & Processing Configuration UI test', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    final tempDir = Directory.systemTemp.createTempSync('findmy_test_');
    addTearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });
    final persistence = ConfigPersistenceService(
      customFile: File('${tempDir.path}/config.json'),
    );

    await tester.pumpWidget(
      MediaServiceApp(
        deviceInfoService: _FakeDeviceInfoService(),
        persistenceService: persistence,
        enableLiveMetricsTimer: false,
        useInMemoryDb: true,
        requireProductionSignIn: false,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byIcon(LucideIcons.search), findsOneWidget);
    expect(find.text('Connected'), findsAtLeastNWidgets(1));

    await tester.tap(find.text('Media'));
    await tester.pumpAndSettle();
    expect(find.text('Sign in'), findsOneWidget);
    expect(find.text('API: Sign in required'), findsOneWidget);
    expect(find.text('Add Sample URL'), findsNothing);

    await tester.tap(find.text('Device'));
    await tester.pumpAndSettle();

    expect(find.text('Device Information'), findsOneWidget);
    expect(find.text('Processing Configuration'), findsOneWidget);
    expect(find.text('Performance Mode Guide'), findsOneWidget);
    expect(find.text('6 Physical Cores / 12 Logical Threads'), findsOneWidget);
    expect(find.text('(Max: 12)'), findsOneWidget);

    await tester.tap(find.text('Low').first);
    await tester.pumpAndSettle();
    expect(find.text('Active: Low • 25% CPU • 3 Threads'), findsOneWidget);

    await tester.tap(find.text('High').first);
    await tester.pumpAndSettle();
    expect(find.text('Active: High • 100% CPU • 12 Threads'), findsOneWidget);

    await tester.tap(find.text('Test'));
    await tester.pumpAndSettle();
    expect(find.text('Drop images here'), findsOneWidget);
    expect(find.text('Browse images'), findsOneWidget);
    await tester.tap(find.text('Run test'));
    await tester.pumpAndSettle();
    expect(
      find.text('Choose at least one image to run the test.'),
      findsOneWidget,
    );

    await tester.tap(find.text('Clear all test data'));
    await tester.pumpAndSettle();
    expect(find.text('Clear all test data?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Media'));
    await tester.pumpAndSettle();
    expect(find.text('Sign in to FindMy'), findsOneWidget);
    expect(find.text('Sign in'), findsOneWidget);

    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Dark Mode'), findsOneWidget);
    expect(find.text('Production'), findsOneWidget);
    expect(find.text('STAGING'), findsNothing);
    expect(find.text('Local Workspace & SQLite'), findsOneWidget);
    expect(
      find.text('0 / 500 images waiting for the next ZIP'),
      findsOneWidget,
    );
    expect(find.text('View pool'), findsOneWidget);
    expect(find.text('Prepare ZIPs'), findsNothing);
    expect(
      tester
          .widget<ShadButton>(find.widgetWithText(ShadButton, 'Sync now'))
          .enabled,
      isFalse,
    );
    expect(find.text('Originals Storage'), findsOneWidget);
    expect(find.text('Transformed Storage'), findsOneWidget);
  });
}
