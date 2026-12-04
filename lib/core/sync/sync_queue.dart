import 'dart:math';
import '../database/repositories/sync_repository.dart';

/// Durable SQLite-backed sync queue with exponential backoff + jitter.
class SyncQueueService {
  SyncQueueService(this.repository);

  final SyncRepository repository;
  final Random _random = Random();

  Future<void> enqueueOperation({
    required String idempotencyKey,
    required String jobId,
    required String attemptId,
    required int sourceRevision,
    required String operationType,
    required String payloadJson,
  }) {
    return repository.enqueue(
      idempotencyKey: idempotencyKey,
      jobId: jobId,
      attemptId: attemptId,
      sourceRevision: sourceRevision,
      operationType: operationType,
      payloadJson: payloadJson,
    );
  }

  DateTime computeNextRetry(int retryCount) {
    final baseSeconds = min(300, pow(2, min(retryCount, 8)).toInt() * 2);
    final jitterSeconds = _random.nextInt(max(1, baseSeconds ~/ 3));
    return DateTime.now().toUtc().add(
          Duration(seconds: baseSeconds + jitterSeconds),
        );
  }
}
