import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show ThemeMode;
import 'package:shadcn_ui/shadcn_ui.dart';

import 'core/database/database_service.dart';
import 'core/database/repositories/sync_repository.dart';
import 'core/storage/disk_monitor.dart';
import 'core/storage/workspace_manager.dart';
import 'core/sync/sync_queue.dart';
import 'core/sync/sync_service.dart';
import 'models/device_info.dart';
import 'models/processing_config.dart';
import 'models/service_state.dart';
import 'pages/bucket_page.dart';
import 'pages/dashboard_page.dart';
import 'pages/device_page.dart';
import 'pages/logs_page.dart';
import 'pages/media_page.dart';
import 'pages/settings_page.dart';
import 'pages/sync_history_page.dart';
import 'pages/test_page.dart';
import 'services/config_persistence_service.dart';
import 'services/device_info_service.dart';
import 'services/media_processing_engine.dart';
import 'services/production_media_reader.dart';
import 'services/desktop_image_runs.dart';
import 'services/desktop_sync_pool.dart';
import 'services/desktop_pipeline_service.dart';
import 'services/neon_sync_service.dart';
import 'services/worker_api_service.dart';
import 'services/portable_self_test.dart';
import 'theme.dart';
import 'widgets/sidebar.dart';
import 'widgets/top_header.dart';

Future<void> main(List<String> arguments) async {
  if (arguments.contains('--self-test')) {
    WidgetsFlutterBinding.ensureInitialized();
    Map<String, Object> result;
    try {
      result = await runPortableSelfTest();
    } catch (error) {
      result = {'ok': false, 'error': error.toString(), 'apiContacted': false};
    }
    final output = arguments
        .where((arg) => arg.startsWith('--self-test-output='))
        .firstOrNull;
    if (output != null) {
      await File(output.substring('--self-test-output='.length))
          .writeAsString(jsonEncode(result), flush: true);
    }
    exit(result['ok'] == true ? 0 : 1);
  }
  runApp(const MediaServiceApp());
}

/// Root widget for the Findmy Media Service desktop application.
class MediaServiceApp extends StatefulWidget {
  const MediaServiceApp({
    super.key,
    this.deviceInfoService,
    this.persistenceService,
    this.enableLiveMetricsTimer = true,
    this.useInMemoryDb = false,
    this.requireProductionSignIn = true,
  });

  final DeviceInfoService? deviceInfoService;
  final ConfigPersistenceService? persistenceService;
  final bool enableLiveMetricsTimer;
  final bool useInMemoryDb;
  final bool requireProductionSignIn;

  @override
  State<MediaServiceApp> createState() => _MediaServiceAppState();
}

class _MediaServiceAppState extends State<MediaServiceApp> {
  late final DeviceInfoService _deviceInfoService;
  late final ConfigPersistenceService _persistenceService;
  late final WorkspaceManager _workspaceManager;
  late final DatabaseService _databaseService;
  late final DesktopImageRuns _desktopRuns;
  late final DesktopSyncPool _uploadPool;
  late final DesktopPipelineService _pipeline;
  late final NeonSyncService _neonSync;
  late final SyncRepository _syncRepository;
  late final SyncService _syncService;
  late final MediaProcessingEngine _engine;

  ProcessingConfig _config = ProcessingConfig.defaults(
    Platform.numberOfProcessors,
  );
  DeviceInfo? _deviceInfo;
  Map<String, int> _storageBreakdown = const {};
  bool _isRefreshingHardware = false;
  Timer? _liveMetricsTimer;

  @override
  void initState() {
    super.initState();
    _deviceInfoService = widget.deviceInfoService ?? DeviceInfoService.create();
    _persistenceService =
        widget.persistenceService ?? const ConfigPersistenceService();
    _workspaceManager = WorkspaceManager();
    _databaseService = DatabaseService(
      workspace: _workspaceManager,
      inMemory: widget.useInMemoryDb,
    );
    _desktopRuns = DesktopImageRuns(_databaseService);
    _uploadPool = DesktopSyncPool(_desktopRuns);
    _pipeline = DesktopPipelineService(
      _desktopRuns,
      _uploadPool,
      config: _config,
      enabled: !widget.useInMemoryDb,
    );
    _neonSync = NeonSyncService();
    _syncRepository = SyncRepository(_databaseService);
    final apiService = LocalWorkerApiService(online: false);
    _syncService = SyncService(
      repository: _syncRepository,
      queueService: SyncQueueService(_syncRepository),
      apiService: apiService,
    );
    _engine = MediaProcessingEngine(
      initialConfig: _config,
      logicalProcessors: Platform.numberOfProcessors,
    );
    _initialize();
  }

  Future<void> _initialize() async {
    await _refreshHardware(isInitial: true);
    if (widget.enableLiveMetricsTimer) {
      _liveMetricsTimer = Timer.periodic(
        const Duration(seconds: 2),
        (_) => _sampleLiveMetrics(),
      );
    }

    try {
      await _databaseService.open();
      if (!widget.useInMemoryDb) {
        try {
          await _desktopRuns.returnUnverifiedRuns(previouslyReturnedOnly: true);
        } catch (_) {
          await _uploadPool.record(
            LogLevel.warn,
            'Could not clear previously returned media files. Close other app instances and restart.',
          );
        }
      }
      await _uploadPool.refresh();
      await _refreshStorageBreakdown();
      if (!widget.useInMemoryDb) {
        unawaited(
          _neonSync.init(_databaseService).then((_) async {
            if (_neonSync.connected) {
              await _uploadPool.refresh();
            }
          }),
        );
      }
    } catch (e) {
      debugPrint('Startup DB/sync initialization warning: $e');
    }
  }

  Future<void> _refreshStorageBreakdown() async {
    if (widget.useInMemoryDb) return;
    final breakdown = await DiskMonitor(_workspaceManager).workspaceBreakdown();
    if (mounted) {
      setState(() => _storageBreakdown = breakdown);
    }
  }

  Future<void> _refreshHardware({bool isInitial = false}) async {
    if (_isRefreshingHardware) return;
    setState(() => _isRefreshingHardware = true);

    try {
      final detected = await _deviceInfoService.detectHardware();
      if (!mounted) return;

      ProcessingConfig nextConfig = _config;
      if (isInitial) {
        final saved = await _persistenceService.load(
          detected.logicalProcessors,
        );
        if (saved != null) {
          nextConfig = saved;
        }
      }

      final validation = nextConfig.validate(detected.logicalProcessors);
      setState(() {
        _deviceInfo = detected;
        _config = validation.config;
        _isRefreshingHardware = false;
      });

      await _engine.updateHardware(detected.logicalProcessors);
      _pipeline.config = _config;
      await _engine.updateConfig(_config);
      if (validation.wasAdjusted) {
        await _persistenceService.save(_config);
      }
    } catch (_) {
      if (mounted) {
        setState(() => _isRefreshingHardware = false);
      }
    }
  }

  Future<void> _sampleLiveMetrics() async {
    final current = _deviceInfo;
    if (current == null) return;
    final live = await _deviceInfoService.sampleLiveMetrics();
    if (!mounted) return;
    setState(() {
      _deviceInfo = current.copyWithLive(
        cpuUtilizationPercent: live.cpuUtilizationPercent,
        ramUtilizationPercent: live.ramUtilizationPercent,
        totalRamBytes: live.totalRamBytes,
        availableRamBytes: live.availableRamBytes,
      );
    });
  }

  Future<void> _updateConfig(ProcessingConfig nextConfig) async {
    final maxThreads =
        _deviceInfo?.logicalProcessors ?? Platform.numberOfProcessors;
    final validated = nextConfig.validate(maxThreads).config;
    setState(() => _config = validated);
    _pipeline.config = validated;
    await _engine.updateConfig(validated);
    await _persistenceService.save(validated);
  }

  @override
  void dispose() {
    _liveMetricsTimer?.cancel();
    _syncService.dispose();
    _pipeline.dispose();
    _uploadPool.dispose();
    _neonSync.dispose();
    _engine.dispose();
    _databaseService.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ShadApp(
      title: 'Findmy Media Service',
      debugShowCheckedModeBanner: false,
      themeMode: _config.isDarkMode ? ThemeMode.dark : ThemeMode.light,
      theme: FindMyTheme.light(),
      darkTheme: FindMyTheme.dark(),
      home: MainShell(
        requireProductionSignIn: widget.requireProductionSignIn,
        resumeMediaSession: !widget.useInMemoryDb,
        config: _config,
        deviceInfo: _deviceInfo,
        isRefreshingHardware: _isRefreshingHardware,
        engine: _engine,
        syncService: _syncService,
        desktopRuns: _desktopRuns,
        uploadPool: _uploadPool,
        pipeline: _pipeline,
        neonSync: _neonSync,
        onConnectNeon: (url) async {
          final ok = await _neonSync.connect(url, _databaseService);
          if (ok) {
            await _uploadPool.refresh();
          }
        },
        onSyncNeon: () async {
          await _neonSync.syncNow(_databaseService);
          await _uploadPool.refresh();
        },
        onDisconnectNeon: _neonSync.disconnect,
        workspacePath: _workspaceManager.rootPath,
        databasePath: _workspaceManager.databasePath,
        storageBreakdown: _storageBreakdown,
        onRefreshStorage: _refreshStorageBreakdown,
        onRefreshHardware: _refreshHardware,
        onRefreshMetrics: _sampleLiveMetrics,
        onConfigChanged: _updateConfig,
      ),
    );
  }
}

/// Main desktop shell with Findmy sidebar and top header.
class MainShell extends StatefulWidget {
  const MainShell({
    super.key,
    required this.requireProductionSignIn,
    required this.resumeMediaSession,
    required this.config,
    required this.deviceInfo,
    required this.isRefreshingHardware,
    required this.engine,
    required this.syncService,
    required this.desktopRuns,
    required this.uploadPool,
    this.pipeline,
    this.mediaReader,
    this.neonSync,
    this.onConnectNeon,
    this.onSyncNeon,
    this.onDisconnectNeon,
    required this.workspacePath,
    required this.databasePath,
    required this.storageBreakdown,
    required this.onRefreshStorage,
    required this.onRefreshHardware,
    required this.onRefreshMetrics,
    required this.onConfigChanged,
  });

  final bool requireProductionSignIn;
  final bool resumeMediaSession;
  final ProcessingConfig config;
  final DeviceInfo? deviceInfo;
  final bool isRefreshingHardware;
  final MediaProcessingEngine engine;
  final SyncService syncService;
  final DesktopImageRuns desktopRuns;
  final DesktopSyncPool uploadPool;
  final DesktopPipelineService? pipeline;
  final ProductionMediaReader? mediaReader;
  final NeonSyncService? neonSync;
  final Future<void> Function(String url)? onConnectNeon;
  final Future<void> Function()? onSyncNeon;
  final Future<void> Function()? onDisconnectNeon;
  final String workspacePath;
  final String databasePath;
  final Map<String, int> storageBreakdown;
  final Future<void> Function() onRefreshStorage;
  final Future<void> Function() onRefreshHardware;
  final Future<void> Function() onRefreshMetrics;
  final ValueChanged<ProcessingConfig> onConfigChanged;

  @override
  State<MainShell> createState() => _MainShellState();
}

class _MainShellState extends State<MainShell> {
  final GlobalKey<MediaPageState> _mediaPageKey = GlobalKey<MediaPageState>();
  final _testPageKey = GlobalKey<TestPageState>();
  bool _refreshingAll = false;
  bool _poolWasSyncing = false;
  int _selectedIndex = 0;
  bool _productionAuthorized = false;
  bool _mediaLoading = false;
  bool _bucketRunning = false;
  bool _bucketStopping = false;
  int _bucketActive = 0;
  int _localCompleted = 0;
  DesktopRunnerStats? _lastRunner;
  bool _reverting = false;
  List<BucketItem> _bucketItems = const [];
  MediaTotals? _mediaTotals;

  bool get _locked => widget.requireProductionSignIn && !_productionAuthorized;
  int get _visibleIndex => _locked ? 1 : _selectedIndex;

  @override
  void initState() {
    super.initState();
    widget.uploadPool.addListener(_poolChanged);
    widget.pipeline?.addListener(_pipelineChanged);
    unawaited(
      widget.desktopRuns.readLastRunner().then((stats) {
        if (mounted && _lastRunner == null && stats != null) {
          setState(() => _lastRunner = stats);
        }
      }),
    );
    widget.neonSync?.addListener(_neonChanged);
  }

  @override
  void dispose() {
    widget.uploadPool.removeListener(_poolChanged);
    widget.pipeline?.removeListener(_pipelineChanged);
    widget.neonSync?.removeListener(_neonChanged);
    super.dispose();
  }

  List<BucketItem> get _visibleBucketItems {
    final service = widget.pipeline;
    final active = service?.activeRecoveryItem;
    if (service?.retryWorking != true || active == null) return _bucketItems;
    return [
      BucketItem(
        feed: active.feed,
        record: active.record,
        run: service!.activeRecovery,
        isActive: true,
        stage: service.recoveryStage,
        isRecovery: true,
      ),
      ..._bucketItems.where(
        (i) =>
            i.run?.isProcessed != true &&
            DesktopImageRuns.keyFor(i.feed, i.record) !=
                DesktopImageRuns.keyFor(active.feed, active.record),
      ),
    ];
  }

  bool _retryWasWorking = false;
  DateTime? _lastProductionSnapshot;
  void _pipelineChanged() {
    if (!mounted) return;
    final stamp = widget.pipeline?.productionUpdatedAt;
    if (stamp != null && stamp != _lastProductionSnapshot) {
      _lastProductionSnapshot = stamp;
      unawaited(_mediaPageKey.currentState?.refreshProductionSnapshot());
    }
    if (_retryWasWorking && widget.pipeline?.retryWorking != true) {
      unawaited(_mediaPageKey.currentState?.refreshLocalData());
    }
    if (widget.pipeline?.productionTotals != null) {
      _mediaTotals = widget.pipeline!.productionTotals;
    }
    _retryWasWorking = widget.pipeline?.retryWorking == true;
    setState(() {});
  }

  DateTime? _lastNeonRefresh;

  void _neonChanged() {
    if (!mounted) return;
    final syncedAt = widget.neonSync?.lastSyncedAt;
    if (syncedAt != null && syncedAt != _lastNeonRefresh) {
      _lastNeonRefresh = syncedAt;
      unawaited(
        widget.uploadPool
            .refresh()
            .then((_) async {
              if (mounted) await _mediaPageKey.currentState?.refreshLocalData();
            })
            .catchError((Object _) {
              // The next app refresh can pick up the committed SQLite changes.
            }),
      );
    }
    setState(() {});
  }

  void _poolChanged() {
    if (!mounted) return;
    final syncEnded = _poolWasSyncing && !widget.uploadPool.syncing;
    _poolWasSyncing = widget.uploadPool.syncing;
    if (syncEnded) {
      unawaited(widget.onRefreshStorage());
      if (widget.uploadPool.syncedImages > 0) {
        final media = _mediaPageKey.currentState;
        if (media != null) unawaited(media.refreshProductionTotals());
        unawaited(widget.pipeline?.refreshProductionTotals(force: true));
      }
      if (widget.onSyncNeon != null) {
        unawaited(
          widget.onSyncNeon!().then((_) {
            final media = _mediaPageKey.currentState;
            if (media != null) unawaited(media.refreshLocalData());
          }),
        );
      } else {
        final media = _mediaPageKey.currentState;
        if (media != null) unawaited(media.refreshLocalData());
      }
    }
    if (mounted) setState(() {});
  }

  Future<void> _recordMediaEvent(
    LogLevel level,
    String event, [
    String reference = '',
  ]) async {
    try {
      await widget.uploadPool.record(level, event, reference);
    } catch (_) {
      // Local storage may be unavailable. Keep the worker's original error visible.
    }
  }

  Future<void> _refreshEverything() async {
    if (_refreshingAll || _mediaLoading || !_productionAuthorized) return;
    setState(() => _refreshingAll = true);
    try {
      final media = _mediaPageKey.currentState;
      _testPageKey.currentState?.refreshFiles();
      Future<void> refreshDevice() async {
        await widget.onRefreshHardware();
        await widget.onRefreshMetrics();
      }

      if (widget.onSyncNeon != null) await widget.onSyncNeon!();
      await widget.uploadPool.refresh();
      await Future.wait([
        if (media != null) media.refreshAll(),
        widget.onRefreshStorage(),
        refreshDevice(),
        widget.syncService.refreshSnapshot(),
      ]);
    } catch (_) {
      if (mounted) {
        ShadToaster.of(context).show(
          const ShadToast(
            title: Text('Refresh incomplete'),
            description: Text(
              'Some app data could not be refreshed. Try again.',
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _refreshingAll = false);
    }
  }

  void _authenticationChanged(bool authorized) {
    widget.uploadPool.publisher = authorized
        ? _mediaPageKey.currentState?.signedInReader
        : null;
    widget.pipeline?.reader = widget.uploadPool.publisher;
    if (_productionAuthorized == authorized) return;
    setState(() {
      _productionAuthorized = authorized;
      _selectedIndex = 1;
    });
  }

  @override
  Widget build(BuildContext context) {
    final bgColor = ShadTheme.of(context).colorScheme.background;
    return DecoratedBox(
      decoration: BoxDecoration(color: bgColor),
      child: Row(
        children: [
          if (!_locked)
            ValueListenableBuilder<EngineSnapshot>(
              valueListenable: widget.engine.state,
              builder: (context, snapshot, _) {
                final remaining = widget.uploadPool.pending;
                return AppSidebar(
                  selectedIndex: _visibleIndex,
                  activeWorkers: widget.pipeline?.retryWorking == true
                      ? 1
                      : _bucketRunning
                      ? _bucketItems.where((item) => item.isActive).length
                      : snapshot.activeWorkerCount,
                  completedCount: _localCompleted,
                  remainingCount: remaining,
                  progress: (remaining / widget.uploadPool.batchSize).clamp(
                    0.0,
                    1.0,
                  ),
                  isProcessing:
                      _bucketRunning ||
                      widget.pipeline?.retryWorking == true ||
                      snapshot.status == WorkerStatus.running,
                  bucketCount: _visibleBucketItems.fold<int>(
                    0,
                    (total, item) => total + item.record.bucketImageCount,
                  ),
                  bucketCapacity: 20,
                  onBucketTap: () => setState(() => _selectedIndex = 2),
                  onSelected: (index) {
                    setState(() => _selectedIndex = index);
                    if (index == 1) {
                      _mediaPageKey.currentState?.setFilter(
                        MediaReportFilter.pending,
                      );
                    } else if (index == 3) {
                      _mediaPageKey.currentState?.setFilter(
                        MediaReportFilter.ready,
                      );
                    }
                  },
                );
              },
            ),
          Expanded(
            child: Column(
              children: [
                ValueListenableBuilder<SyncStateSnapshot>(
                  valueListenable: widget.syncService.state,
                  builder: (context, syncState, _) {
                    final neon = widget.neonSync;
                    final (dbLabel, dbColor) = neon == null || !neon.configured
                        ? ('DB: Local SQLite', const Color(0xFF94A3B8))
                        : neon.syncing
                        ? ('DB: Syncing…', FindMyTheme.amber)
                        : neon.connected
                        ? ('DB: Neon Connected', FindMyTheme.greenBright)
                        : neon.reconnecting
                        ? ('DB: Reconnecting…', FindMyTheme.amber)
                        : neon.error != null
                        ? ('DB: Error', const Color(0xFFEF4444))
                        : neon.configured
                        ? ('DB: Connecting…', FindMyTheme.amber)
                        : ('DB: Not configured', const Color(0xFFEF4444));
                    return TopHeader(
                      isDarkMode: widget.config.isDarkMode,
                      syncState: syncState,
                      statusLabel: _locked
                          ? '${ProductionMediaReader.environmentLabel} · Sign in required'
                          : null,
                      apiConnected: _productionAuthorized,
                      dbLabel: dbLabel,
                      dbColor: dbColor,
                      isLoading: _mediaLoading,
                      isRefreshing: _refreshingAll,
                      onRefresh: _mediaLoading ? null : _refreshEverything,
                      stopMode: _bucketActive > 0,
                      isStopping: _bucketStopping,
                      showProcessingControls: _productionAuthorized,
                      processingLabel: _bucketRunning
                          ? '${_bucketStopping ? 'Finishing' : 'Processing'} ($_bucketActive images)'
                          : null,
                      onStart:
                          _productionAuthorized &&
                              !_bucketRunning &&
                              widget.pipeline?.retryWorking != true &&
                              !_mediaLoading &&
                              !_refreshingAll
                          ? () {
                              _mediaPageKey.currentState?.startProcessing();
                            }
                          : null,
                      onStop: _bucketRunning && !_bucketStopping
                          ? () => _mediaPageKey.currentState?.stopProcessing()
                          : null,
                      onSignOut:
                          _productionAuthorized &&
                              !_bucketRunning &&
                              !_refreshingAll
                          ? () => _mediaPageKey.currentState?.signOut()
                          : null,
                      onThemeChanged: (dark) => widget.onConfigChanged(
                        widget.config.copyWith(isDarkMode: dark),
                      ),
                    );
                  },
                ),
                Expanded(
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Offstage(
                        offstage:
                            _visibleIndex == 1 ||
                            _visibleIndex == 3 ||
                            _visibleIndex == 6,
                        child: ValueListenableBuilder<EngineSnapshot>(
                          valueListenable: widget.engine.state,
                          builder: (context, snapshot, _) {
                            return ValueListenableBuilder<SyncStateSnapshot>(
                              valueListenable: widget.syncService.state,
                              builder: (context, syncState, _) {
                                return switch (_visibleIndex) {
                                  0 => DashboardPage(
                                    deviceInfo: widget.deviceInfo,
                                    config: widget.config,
                                    syncState: syncState,
                                    mediaTotals: _mediaTotals,
                                    readyToSync: widget.uploadPool.pending,
                                    pipeline: widget.pipeline,
                                    onOpenRecovery: () =>
                                        setState(() => _selectedIndex = 2),
                                    uploadPool: widget.uploadPool,
                                    lastRunner: _lastRunner,
                                    logs: widget.uploadPool.logs,
                                    bucket: _visibleBucketItems,
                                    isProcessing:
                                        _bucketRunning ||
                                        widget.pipeline?.retryWorking == true,
                                    isStopping: _bucketStopping,
                                  ),
                                  2 => BucketPage(
                                    items: _visibleBucketItems,
                                    pipeline: widget.pipeline,
                                    isProcessing:
                                        _bucketRunning ||
                                        widget.pipeline?.retryWorking == true,
                                    isStopping: _bucketStopping,
                                  ),
                                  4 => LogsPage(logs: widget.uploadPool.logs),
                                  5 => DevicePage(
                                    config: widget.config,
                                    deviceInfo: widget.deviceInfo,
                                    isRefreshingHardware:
                                        widget.isRefreshingHardware,
                                    onRefreshHardware: widget.onRefreshHardware,
                                    onConfigChanged: widget.onConfigChanged,
                                  ),
                                  7 => SyncHistoryPage(
                                    uploadPool: widget.uploadPool,
                                  ),
                                  _ => SettingsPage(
                                    uploadPool: widget.uploadPool,
                                    neonSync: widget.neonSync,
                                    onConnectNeon: widget.onConnectNeon,
                                    onSyncNeon: () {
                                      if (widget.onSyncNeon != null) {
                                        unawaited(
                                          widget.onSyncNeon!().then((_) {
                                            final media =
                                                _mediaPageKey.currentState;
                                            if (media != null) {
                                              unawaited(
                                                media.refreshLocalData(),
                                              );
                                            }
                                          }),
                                        );
                                      }
                                    },
                                    onDisconnectNeon: () {
                                      if (widget.onDisconnectNeon != null) {
                                        unawaited(widget.onDisconnectNeon!());
                                      }
                                    },
                                    onRevertProcessing:
                                        _bucketRunning ||
                                            widget.uploadPool.syncing ||
                                            _reverting
                                        ? null
                                        : () async {
                                            if (_bucketRunning ||
                                                widget.uploadPool.syncing ||
                                                _reverting) {
                                              return;
                                            }
                                            setState(() => _reverting = true);
                                            try {
                                              await widget.uploadPool
                                                  .revertProcessing();
                                              await widget.onSyncNeon?.call();
                                              await Future.wait([
                                                widget.uploadPool.refresh(),
                                                widget.onRefreshStorage(),
                                                if (_mediaPageKey.currentState
                                                    case final media?)
                                                  media.refreshLocalData(),
                                              ]);
                                            } catch (_) {
                                              if (!context.mounted) return;
                                              ShadToaster.of(context).show(
                                                const ShadToast(
                                                  title: Text(
                                                    'Revert incomplete',
                                                  ),
                                                  description: Text(
                                                    'Could not clear the local files. Close other app instances and try again.',
                                                  ),
                                                ),
                                              );
                                            } finally {
                                              if (mounted) {
                                                setState(
                                                  () => _reverting = false,
                                                );
                                              }
                                            }
                                          },
                                    config: widget.config,
                                    workspacePath: widget.workspacePath,
                                    databasePath: widget.databasePath,
                                    storageBreakdown: widget.storageBreakdown,
                                    onRefreshStorage: widget.onRefreshStorage,
                                    onConfigChanged: widget.onConfigChanged,
                                  ),
                                };
                              },
                            );
                          },
                        ),
                      ),
                      Offstage(
                        offstage: _visibleIndex != 1 && _visibleIndex != 3,
                        child: MediaPage(
                          key: _mediaPageKey,
                          reader: widget.mediaReader,
                          runs: widget.desktopRuns,
                          pipeline: widget.pipeline,
                          onOpenRecovery: () =>
                              setState(() => _selectedIndex = 2),
                          uploadPool: widget.uploadPool,
                          onRunSettled: (run) async {
                            unawaited(widget.pipeline?.refresh(force: true));
                            if (run.status == 'Processed locally') {
                              try {
                                await widget.uploadPool.listingCompleted();
                              } catch (_) {
                                await _recordMediaEvent(
                                  LogLevel.warn,
                                  'Could not refresh the local upload pool.',
                                );
                              }
                            } else if (run.status == 'Retry needed') {
                              await _recordMediaEvent(
                                LogLevel.warn,
                                'Listing image processing needs retry.',
                                run.listingId,
                              );
                            }
                          },
                          onApiIssue: (message) =>
                              _recordMediaEvent(LogLevel.warn, message),
                          config: widget.config,
                          requireSignIn: widget.requireProductionSignIn,
                          onTotalsChanged: (totals) {
                            if (mounted) setState(() => _mediaTotals = totals);
                            widget.pipeline?.acceptProductionTotals(totals);
                          },
                          onLocalCompletedChanged: (count) {
                            if (mounted && _localCompleted != count) {
                              setState(() => _localCompleted = count);
                            }
                          },
                          onLoadingChanged: (loading) {
                            if (mounted && _mediaLoading != loading) {
                              setState(() => _mediaLoading = loading);
                            }
                          },
                          onBucketChanged: (running, active, stopping) {
                            if (mounted) {
                              setState(() {
                                _bucketRunning = running;
                                _bucketActive = active;
                                _bucketStopping = stopping;
                              });
                            }
                          },
                          onRunnerFinished: (stats) async {
                            if (mounted) setState(() => _lastRunner = stats);
                            try {
                              await widget.desktopRuns.saveLastRunner(stats);
                            } on FileSystemException {
                              // Keep the current measurement visible if the workspace is unavailable.
                            }
                          },
                          onBucketItemsChanged: (items) {
                            if (mounted) setState(() => _bucketItems = items);
                          },
                          resumeSessionOnLaunch: widget.resumeMediaSession,
                          onAuthenticationChanged: _authenticationChanged,
                        ),
                      ),
                      Offstage(
                        offstage: _visibleIndex != 6,
                        child: TestPage(
                          key: _testPageKey,
                          active: _visibleIndex == 6,
                          config: widget.config,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
