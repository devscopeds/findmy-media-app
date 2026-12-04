class ServerJobState {
  const ServerJobState({
    required this.jobId,
    required this.status,
    required this.attemptId,
    required this.sourceRevision,
    required this.dbFinalized,
  });

  final String jobId;
  final String status;
  final String attemptId;
  final int sourceRevision;
  final bool dbFinalized;
}

/// Authenticated HTTPS contract to the FindMy Worker API.
/// Desktop clients never connect directly to production PostgreSQL.
abstract class WorkerApiService {
  Future<bool> checkHealth();
  Future<ServerJobState?> fetchJobState(String jobId);
  Future<bool> pushSyncOperation({
    required String idempotencyKey,
    required String jobId,
    required String attemptId,
    required int sourceRevision,
    required String operationType,
    required String payloadJson,
  });
}

class LocalWorkerApiService implements WorkerApiService {
  LocalWorkerApiService({this.online = true});

  bool online;
  final Set<String> _seenIdempotencyKeys = {};

  @override
  Future<bool> checkHealth() async => online;

  @override
  Future<ServerJobState?> fetchJobState(String jobId) async {
    if (!online) return null;
    return ServerJobState(
      jobId: jobId,
      status: 'processing',
      attemptId: 'att-001',
      sourceRevision: 1,
      dbFinalized: false,
    );
  }

  @override
  Future<bool> pushSyncOperation({
    required String idempotencyKey,
    required String jobId,
    required String attemptId,
    required int sourceRevision,
    required String operationType,
    required String payloadJson,
  }) async {
    if (!online) return false;
    // Idempotent acceptance on server.
    _seenIdempotencyKeys.add(idempotencyKey);
    return true;
  }
}
