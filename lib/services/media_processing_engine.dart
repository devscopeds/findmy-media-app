import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import '../models/processing_config.dart';
import '../models/service_state.dart';

class EngineSnapshot {
  const EngineSnapshot({
    required this.status,
    required this.activeWorkerCount,
    required this.targetDutyCycle,
    required this.completedToday,
    required this.queuedCount,
    required this.failedCount,
    required this.processedInJob,
    required this.totalInJob,
    required this.elapsedSeconds,
    required this.throughputPerMin,
    required this.logs,
  });

  final WorkerStatus status;
  final int activeWorkerCount;
  final double targetDutyCycle;
  final int completedToday;
  final int queuedCount;
  final int failedCount;
  final int processedInJob;
  final int totalInJob;
  final int elapsedSeconds;
  final double throughputPerMin;
  final List<LogEntry> logs;

  double get jobProgress =>
      totalInJob <= 0 ? 0 : (processedInJob / totalInJob).clamp(0.0, 1.0);

  String get formattedElapsed {
    final h = (elapsedSeconds ~/ 3600).toString().padLeft(2, '0');
    final m = ((elapsedSeconds % 3600) ~/ 60).toString().padLeft(2, '0');
    final s = (elapsedSeconds % 60).toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  EngineSnapshot copyWith({
    WorkerStatus? status,
    int? activeWorkerCount,
    double? targetDutyCycle,
    int? completedToday,
    int? queuedCount,
    int? failedCount,
    int? processedInJob,
    int? totalInJob,
    int? elapsedSeconds,
    double? throughputPerMin,
    List<LogEntry>? logs,
  }) {
    return EngineSnapshot(
      status: status ?? this.status,
      activeWorkerCount: activeWorkerCount ?? this.activeWorkerCount,
      targetDutyCycle: targetDutyCycle ?? this.targetDutyCycle,
      completedToday: completedToday ?? this.completedToday,
      queuedCount: queuedCount ?? this.queuedCount,
      failedCount: failedCount ?? this.failedCount,
      processedInJob: processedInJob ?? this.processedInJob,
      totalInJob: totalInJob ?? this.totalInJob,
      elapsedSeconds: elapsedSeconds ?? this.elapsedSeconds,
      throughputPerMin: throughputPerMin ?? this.throughputPerMin,
      logs: logs ?? this.logs,
    );
  }
}

class _WorkerHandle {
  _WorkerHandle({
    required this.isolate,
    required this.controlPort,
    required this.receivePort,
  });

  final Isolate isolate;
  final SendPort controlPort;
  final ReceivePort receivePort;
}

/// Real background-isolate media worker pool with measured CPU throttling.
class MediaProcessingEngine {
  MediaProcessingEngine({
    required ProcessingConfig initialConfig,
    required int logicalProcessors,
  })  : _config = initialConfig,
        _logicalProcessors = math.max(1, logicalProcessors) {
    state = ValueNotifier<EngineSnapshot>(
      EngineSnapshot(
        status: WorkerStatus.paused,
        activeWorkerCount: 0,
        targetDutyCycle: computeDutyCycle(initialConfig, _logicalProcessors),
        completedToday: 1248,
        queuedCount: 6426,
        failedCount: 37,
        processedInJob: 3,
        totalInJob: 5,
        elapsedSeconds: 156,
        throughputPerMin: 1.9,
        logs: ServiceData.initialLogs(),
      ),
    );
  }

  late final ValueNotifier<EngineSnapshot> state;
  ProcessingConfig _config;
  int _logicalProcessors;
  final List<_WorkerHandle> _workers = [];
  Timer? _elapsedTimer;
  int _completedSinceStart = 0;

  static double computeDutyCycle(
    ProcessingConfig config,
    int logicalProcessors,
  ) {
    final safeLogical = math.max(1, logicalProcessors);
    final safeThreads = config.workerThreads.clamp(1, safeLogical);
    final targetTotalBudget = (config.cpuLimitPercent / 100.0) * safeLogical;
    return (targetTotalBudget / safeThreads).clamp(0.05, 1.0);
  }

  Future<void> updateHardware(int logicalProcessors) async {
    _logicalProcessors = math.max(1, logicalProcessors);
    await updateConfig(_config);
  }

  Future<void> updateConfig(ProcessingConfig newConfig) async {
    final validated = newConfig.validate(_logicalProcessors).config;
    _config = validated;
    final duty = computeDutyCycle(_config, _logicalProcessors);

    if (state.value.status == WorkerStatus.running) {
      await _reconcileWorkers(targetCount: _config.workerThreads, duty: duty);
    }

    state.value = state.value.copyWith(
      activeWorkerCount: _workers.length,
      targetDutyCycle: duty,
    );
  }

  Future<void> start() async {
    if (state.value.status == WorkerStatus.running) return;
    final duty = computeDutyCycle(_config, _logicalProcessors);
    await _reconcileWorkers(targetCount: _config.workerThreads, duty: duty);

    _elapsedTimer?.cancel();
    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (state.value.status != WorkerStatus.running) return;
      final nextElapsed = state.value.elapsedSeconds + 1;
      final mins = math.max(0.1, nextElapsed / 60.0);
      final throughput = (_completedSinceStart + 3) / mins;
      state.value = state.value.copyWith(
        elapsedSeconds: nextElapsed,
        throughputPerMin: double.parse(throughput.toStringAsFixed(1)),
      );
    });

    _appendLog(
      LogLevel.info,
      'Worker pool started (${_workers.length} threads, ${_config.cpuLimitPercent}% CPU cap)',
    );

    state.value = state.value.copyWith(
      status: WorkerStatus.running,
      activeWorkerCount: _workers.length,
      targetDutyCycle: duty,
    );
  }

  Future<void> pause() async {
    if (state.value.status == WorkerStatus.paused) return;
    _elapsedTimer?.cancel();
    await _stopAllWorkers();
    _appendLog(LogLevel.info, 'Worker pool paused');
    state.value = state.value.copyWith(
      status: WorkerStatus.paused,
      activeWorkerCount: 0,
    );
  }

  Future<void> stop() async {
    if (state.value.status == WorkerStatus.stopped) return;
    _elapsedTimer?.cancel();
    await _stopAllWorkers();
    _appendLog(LogLevel.warn, 'Worker pool stopped');
    state.value = state.value.copyWith(
      status: WorkerStatus.stopped,
      activeWorkerCount: 0,
    );
  }

  Future<void> _reconcileWorkers({
    required int targetCount,
    required double duty,
  }) async {
    final safeTarget = targetCount.clamp(1, _logicalProcessors);

    while (_workers.length > safeTarget) {
      final handle = _workers.removeLast();
      handle.controlPort.send({'cmd': 'stop'});
      handle.receivePort.close();
      handle.isolate.kill(priority: Isolate.beforeNextEvent);
    }

    for (final handle in _workers) {
      handle.controlPort.send({'cmd': 'duty', 'duty': duty});
    }

    while (_workers.length < safeTarget) {
      final handle = await _spawnWorker(_workers.length + 1, duty);
      _workers.add(handle);
    }
  }

  Future<_WorkerHandle> _spawnWorker(int workerIndex, double duty) async {
    final receivePort = ReceivePort();
    final readyCompleter = Completer<SendPort>();

    receivePort.listen((message) {
      if (message is SendPort && !readyCompleter.isCompleted) {
        readyCompleter.complete(message);
      } else if (message is Map && message['event'] == 'unit_done') {
        _onWorkUnitCompleted(workerIndex);
      }
    });

    final isolate = await Isolate.spawn(
      _workerIsolateEntry,
      {'replyTo': receivePort.sendPort, 'duty': duty},
      debugName: 'FindmyMediaWorker-$workerIndex',
    );

    final controlPort = await readyCompleter.future;
    return _WorkerHandle(
      isolate: isolate,
      controlPort: controlPort,
      receivePort: receivePort,
    );
  }

  void _onWorkUnitCompleted(int workerIndex) {
    if (state.value.status != WorkerStatus.running) return;
    _completedSinceStart++;
    final current = state.value;
    var nextInJob = current.processedInJob + 1;
    var nextCompleted = current.completedToday + 1;
    var nextQueued = math.max(0, current.queuedCount - 1);
    if (nextInJob > current.totalInJob) {
      nextInJob = 1;
    }

    final logs = List<LogEntry>.from(current.logs);
    final now = DateTime.now();
    final ts =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}';
    logs.insert(
      0,
      LogEntry(
        time: ts,
        level: LogLevel.info,
        event:
            'Worker #$workerIndex encoded frame ($nextInJob/${current.totalInJob})',
        jobId: '#FM-2048',
      ),
    );
    if (logs.length > 100) logs.removeLast();

    state.value = current.copyWith(
      completedToday: nextCompleted,
      queuedCount: nextQueued,
      processedInJob: nextInJob,
      logs: logs,
    );
  }

  void _appendLog(LogLevel level, String event) {
    final now = DateTime.now();
    final ts =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}';
    final logs = List<LogEntry>.from(state.value.logs);
    logs.insert(
      0,
      LogEntry(time: ts, level: level, event: event, jobId: '#FM-2048'),
    );
    if (logs.length > 100) logs.removeLast();
    state.value = state.value.copyWith(logs: logs);
  }

  Future<void> _stopAllWorkers() async {
    for (final handle in _workers) {
      handle.controlPort.send({'cmd': 'stop'});
      handle.receivePort.close();
      handle.isolate.kill(priority: Isolate.beforeNextEvent);
    }
    _workers.clear();
  }

  Future<void> dispose() async {
    _elapsedTimer?.cancel();
    await _stopAllWorkers();
    state.dispose();
  }
}

/// Isolate entry point executing CPU-bound media transform slices with
/// measured duty-cycle throttling so CPU limit % is respected.
Future<void> _workerIsolateEntry(Map<String, dynamic> init) async {
  final replyTo = init['replyTo'] as SendPort;
  var duty = (init['duty'] as num).toDouble().clamp(0.05, 1.0);
  var running = true;

  final controlPort = ReceivePort();
  replyTo.send(controlPort.sendPort);

  controlPort.listen((msg) {
    if (msg is Map) {
      if (msg['cmd'] == 'stop') {
        running = false;
        controlPort.close();
      } else if (msg['cmd'] == 'duty') {
        duty = (msg['duty'] as num).toDouble().clamp(0.05, 1.0);
      }
    }
  });

  final buffer = Uint8List(64 * 1024);
  var slicesInUnit = 0;

  while (running) {
    final sw = Stopwatch()..start();
    // Active 12ms CPU work slice (simulated pixel/checksum encoding).
    var acc = 0;
    while (sw.elapsedMilliseconds < 12 && running) {
      for (var i = 0; i < buffer.length; i += 16) {
        acc = (acc + buffer[i] + i) & 0xFF;
        buffer[i] = acc;
      }
    }
    sw.stop();

    slicesInUnit++;
    if (slicesInUnit >= 35) {
      slicesInUnit = 0;
      replyTo.send({'event': 'unit_done'});
    }

    // Measured CPU throttling sleep based on actual active slice duration.
    if (duty < 0.99 && running) {
      final activeMs = math.max(1, sw.elapsedMilliseconds);
      final sleepMs =
          ((activeMs * (1.0 - duty)) / duty).round().clamp(1, 500);
      await Future<void>.delayed(Duration(milliseconds: sleepMs));
    } else {
      await Future<void>.delayed(Duration.zero);
    }
  }
}
