import '../../services/worker_api_service.dart';
import '../database/repositories/job_repository.dart';
import '../storage/cleanup_service.dart';

/// Startup recovery and local-vs-server state reconciliation.
class ReconciliationService {
  const ReconciliationService({
    required this.jobRepository,
    required this.apiService,
    required this.cleanupService,
  });

  final JobRepository jobRepository;
  final WorkerApiService apiService;
  final CleanupService cleanupService;

  Future<int> recoverOnStartup() async {
    await cleanupService.cleanTempAll();
    final unfinished = await jobRepository.getUnfinishedJobs();
    var reconciledCount = 0;

    for (final row in unfinished) {
      final jobId = row['job_id'] as String;
      final localRev = (row['source_revision'] as num?)?.toInt() ?? 1;
      final server = await apiService.fetchJobState(jobId);
      if (server == null) continue;

      if (server.sourceRevision > localRev) {
        await jobRepository.claimJob(
          jobId: jobId,
          listingId: row['listing_id'] as String,
          vertical: row['vertical'] as String,
          attemptId: server.attemptId,
          sourceRevision: server.sourceRevision,
          status: server.status,
        );
      }

      if (server.status == 'completed' && server.dbFinalized) {
        await cleanupService.cleanOriginalsForJob(jobId);
        await cleanupService.cleanProcessedAndUploadsForJob(jobId);
        await jobRepository.markJobCompleted(jobId, cleanedUp: true);
      }
      reconciledCount++;
    }
    return reconciledCount;
  }
}
