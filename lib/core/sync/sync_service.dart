import 'dart:async';
import 'package:flutter/foundation.dart';
import '../../services/worker_api_service.dart';
import '../database/repositories/sync_repository.dart';
import 'sync_queue.dart';

/// Incremental synchronization service between local SQLite and Worker API.
class SyncService {
  SyncService({
    required this.repository,
    required this.queueService,
    required this.apiService,
  });

  final SyncRepository repository;
  final SyncQueueService queueService;
  final WorkerApiService apiService;

  final ValueNotifier<SyncStateSnapshot> state = ValueNotifier(
    const SyncStateSnapshot(pendingCount: 0, serverStatus: 'Connected'),
  );

  Timer? _periodicTimer;
  bool _isSyncing = false;

  void startPeriodicSync({
    Duration interval = const Duration(seconds: 45),
  }) {
    _periodicTimer?.cancel();
    _periodicTimer = Timer.periodic(interval, (_) => syncNow());
  }

  Future<void> refreshSnapshot() async {
    state.value = await repository.getSyncSnapshot();
  }

  Future<void> syncCriticalTransition({
    required String idempotencyKey,
    required String jobId,
    required String attemptId,
    required int sourceRevision,
    required String operationType,
    required String payloadJson,
  }) async {
    await queueService.enqueueOperation(
      idempotencyKey: idempotencyKey,
      jobId: jobId,
      attemptId: attemptId,
      sourceRevision: sourceRevision,
      operationType: operationType,
      payloadJson: payloadJson,
    );
    await syncNow();
  }

  Future<void> syncNow() async {
    if (_isSyncing) return;
    _isSyncing = true;
    try {
      final online = await apiService.checkHealth();
      if (!online) {
        await repository.updateSyncCheckpoint(serverStatus: 'Offline');
        state.value = await repository.getSyncSnapshot();
        return;
      }

      final due = await repository.getDueOperations();
      var anyFailure = false;
      for (final row in due) {
        final id = row['id'] as int;
        final retryCount = (row['retry_count'] as num).toInt();
        final ok = await apiService.pushSyncOperation(
          idempotencyKey: row['idempotency_key'] as String,
          jobId: row['job_id'] as String,
          attemptId: row['attempt_id'] as String,
          sourceRevision: (row['source_revision'] as num).toInt(),
          operationType: row['operation_type'] as String,
          payloadJson: row['payload_json'] as String,
        );
        if (ok) {
          await repository.markSynced(id);
        } else {
          anyFailure = true;
          await repository.scheduleRetry(
            id: id,
            retryCount: retryCount + 1,
            nextRetryAt: queueService.computeNextRetry(retryCount + 1),
            error: 'Worker API unavailable',
          );
        }
      }

      await repository.updateSyncCheckpoint(
        serverStatus: anyFailure ? 'Offline' : 'Connected',
        markSyncedNow: !anyFailure,
      );
      state.value = await repository.getSyncSnapshot();
    } finally {
      _isSyncing = false;
    }
  }

  void dispose() {
    _periodicTimer?.cancel();
    state.dispose();
  }
}
