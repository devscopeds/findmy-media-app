import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../database_service.dart';

class SyncStateSnapshot {
  const SyncStateSnapshot({
    required this.pendingCount,
    required this.serverStatus,
    this.lastSyncAt,
  });

  final int pendingCount;
  final String serverStatus;
  final String? lastSyncAt;
}

class SyncRepository {
  const SyncRepository(this.dbService);

  final DatabaseService dbService;

  String _nowIso() => DateTime.now().toUtc().toIso8601String();

  Future<void> enqueue({
    required String idempotencyKey,
    required String jobId,
    required String attemptId,
    required int sourceRevision,
    required String operationType,
    required String payloadJson,
  }) async {
    final db = await dbService.database;
    await db.insert(
      'sync_queue',
      {
        'idempotency_key': idempotencyKey,
        'job_id': jobId,
        'attempt_id': attemptId,
        'source_revision': sourceRevision,
        'operation_type': operationType,
        'payload_json': payloadJson,
        'status': 'pending',
        'retry_count': 0,
        'next_retry_at': _nowIso(),
        'created_at': _nowIso(),
      },
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  Future<List<Map<String, Object?>>> getDueOperations({int limit = 25}) async {
    final db = await dbService.database;
    final now = _nowIso();
    return db.query(
      'sync_queue',
      where: "status IN ('pending', 'retry') AND (next_retry_at IS NULL OR next_retry_at <= ?)",
      whereArgs: [now],
      orderBy: 'id ASC',
      limit: limit,
    );
  }

  Future<void> markSynced(int id) async {
    final db = await dbService.database;
    await db.update(
      'sync_queue',
      {'status': 'synced'},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<void> scheduleRetry({
    required int id,
    required int retryCount,
    required DateTime nextRetryAt,
    required String error,
  }) async {
    final db = await dbService.database;
    await db.update(
      'sync_queue',
      {
        'status': 'retry',
        'retry_count': retryCount,
        'next_retry_at': nextRetryAt.toUtc().toIso8601String(),
        'last_error': error,
      },
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  Future<int> getPendingCount() async {
    final db = await dbService.database;
    final rows = await db.rawQuery(
      "SELECT COUNT(*) AS c FROM sync_queue WHERE status IN ('pending', 'retry')",
    );
    return (rows.first['c'] as num?)?.toInt() ?? 0;
  }

  Future<void> updateSyncCheckpoint({
    required String serverStatus,
    String? checkpointToken,
    bool markSyncedNow = false,
  }) async {
    final db = await dbService.database;
    final now = _nowIso();
    final existing = await db.query(
      'sync_state',
      where: "key = 'worker_api'",
    );
    final prevLastSync = existing.isNotEmpty
        ? existing.first['last_sync_at'] as String?
        : null;

    await db.insert(
      'sync_state',
      {
        'key': 'worker_api',
        'last_sync_at': markSyncedNow ? now : prevLastSync,
        'checkpoint_token': checkpointToken,
        'server_status': serverStatus,
        'updated_at': now,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<SyncStateSnapshot> getSyncSnapshot() async {
    final db = await dbService.database;
    final pending = await getPendingCount();
    final rows = await db.query('sync_state', where: "key = 'worker_api'");
    if (rows.isEmpty) {
      return SyncStateSnapshot(
        pendingCount: pending,
        serverStatus: 'Connected',
      );
    }
    return SyncStateSnapshot(
      pendingCount: pending,
      serverStatus: (rows.first['server_status'] as String?) ?? 'Connected',
      lastSyncAt: rows.first['last_sync_at'] as String?,
    );
  }
}
