import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../database_service.dart';

class JobCounts {
  const JobCounts({
    required this.queued,
    required this.processing,
    required this.completed,
    required this.failed,
  });

  final int queued;
  final int processing;
  final int completed;
  final int failed;
}

class JobRepository {
  const JobRepository(this.dbService);

  final DatabaseService dbService;

  String _nowIso() => DateTime.now().toUtc().toIso8601String();

  Future<void> claimJob({
    required String jobId,
    required String listingId,
    required String vertical,
    required String attemptId,
    required int sourceRevision,
    String status = 'processing',
    String? leaseExpiresAt,
  }) async {
    final now = _nowIso();
    await dbService.transaction((txn) async {
      final existing = await txn.query(
        'jobs',
        where: 'job_id = ?',
        whereArgs: [jobId],
      );
      if (existing.isNotEmpty) {
        final currentRev =
            (existing.first['source_revision'] as num?)?.toInt() ?? 0;
        if (sourceRevision < currentRev) {
          // Never overwrite newer server revision with stale local state.
          return;
        }
        await txn.update(
          'jobs',
          {
            'listing_id': listingId,
            'vertical': vertical,
            'status': status,
            'attempt_id': attemptId,
            'source_revision': sourceRevision,
            'lease_expires_at': leaseExpiresAt,
            'updated_at': now,
          },
          where: 'job_id = ?',
          whereArgs: [jobId],
        );
      } else {
        await txn.insert('jobs', {
          'job_id': jobId,
          'listing_id': listingId,
          'vertical': vertical,
          'status': status,
          'attempt_id': attemptId,
          'source_revision': sourceRevision,
          'lease_expires_at': leaseExpiresAt,
          'retry_count': 0,
          'cleaned_up': 0,
          'created_at': now,
          'updated_at': now,
        });
      }
    });
  }

  Future<void> upsertMediaAsset({
    required String mediaId,
    required String jobId,
    required String seoSlug,
    required String expectedVariants,
    required String status,
  }) async {
    final db = await dbService.database;
    final now = _nowIso();
    await db.insert('media_assets', {
      'media_id': mediaId,
      'job_id': jobId,
      'seo_slug': seoSlug,
      'expected_variants': expectedVariants,
      'status': status,
      'created_at': now,
      'updated_at': now,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> recordDownload({
    required String jobId,
    required String mediaId,
    required String sourceUrl,
    required String downloadStatus,
    String? localPath,
    int sizeBytes = 0,
    String? sha256Hash,
    String? lastError,
  }) async {
    final db = await dbService.database;
    await db.insert('downloads', {
      'job_id': jobId,
      'media_id': mediaId,
      'source_url': sourceUrl,
      'download_status': downloadStatus,
      'local_path': localPath,
      'size_bytes': sizeBytes,
      'sha256_hash': sha256Hash,
      'last_error': lastError,
      'updated_at': _nowIso(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> recordVariant({
    required String mediaId,
    required String variantType,
    required String filePath,
    required int width,
    required int height,
    required int sizeBytes,
    required String sha256Hash,
  }) async {
    final db = await dbService.database;
    await db.insert('media_variants', {
      'media_id': mediaId,
      'variant_type': variantType,
      'file_path': filePath,
      'width': width,
      'height': height,
      'size_bytes': sizeBytes,
      'sha256_hash': sha256Hash,
      'created_at': _nowIso(),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> recordProcessingTask({
    required String jobId,
    required String mediaId,
    required String status,
    String? startedAt,
    String? endedAt,
    String? errorMessage,
  }) async {
    final db = await dbService.database;
    await db.insert('processing_tasks', {
      'job_id': jobId,
      'media_id': mediaId,
      'status': status,
      'started_at': startedAt ?? _nowIso(),
      'ended_at': endedAt,
      'error_message': errorMessage,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<int> recordUploadBatch({
    required String jobId,
    required String zipPath,
    required String sha256Digest,
    required String uploadStatus,
    String? lastError,
  }) {
    return dbService.transaction((txn) async {
      await txn.insert('upload_batches', {
        'job_id': jobId,
        'zip_path': zipPath,
        'sha256_digest': sha256Digest,
        'upload_status': uploadStatus,
        'last_error': lastError,
        'updated_at': _nowIso(),
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
      final rows = await txn.query(
        'upload_batches',
        columns: ['id'],
        where: 'job_id = ? AND sha256_digest = ?',
        whereArgs: [jobId, sha256Digest],
      );
      return rows.single['id'] as int;
    });
  }

  Future<void> recordUploadReceipt({
    required String jobId,
    required int batchId,
    required String receiptId,
    required String publicationStatus,
    required bool dbFinalized,
  }) async {
    if (dbFinalized && publicationStatus != 'published') {
      throw ArgumentError('Finalization requires a publication receipt.');
    }
    await dbService.transaction((txn) async {
      final batch = await txn.query(
        'upload_batches',
        columns: ['id'],
        where: 'id = ? AND job_id = ?',
        whereArgs: [batchId, jobId],
      );
      if (batch.isEmpty) {
        throw StateError('Receipt is for another job or batch.');
      }
      final saved = await txn.query(
        'upload_receipts',
        where: 'receipt_id = ?',
        whereArgs: [receiptId],
      );
      if (saved.isEmpty) {
        await txn.insert('upload_receipts', {
          'job_id': jobId,
          'batch_id': batchId,
          'receipt_id': receiptId,
          'publication_status': publicationStatus,
          'db_finalized': dbFinalized ? 1 : 0,
          'confirmed_at': _nowIso(),
        });
        return;
      }
      final existing = saved.single;
      if (existing['job_id'] != jobId || existing['batch_id'] != batchId) {
        throw StateError('Receipt is already linked to another job or batch.');
      }
      final wasPublished = existing['publication_status'] == 'published';
      final wasFinalized = existing['db_finalized'] == 1;
      await txn.update(
        'upload_receipts',
        {
          'publication_status': wasPublished ? 'published' : publicationStatus,
          'db_finalized': wasFinalized || dbFinalized ? 1 : 0,
        },
        where: 'receipt_id = ?',
        whereArgs: [receiptId],
      );
    });
  }

  Future<void> markJobCompleted(String jobId, {bool cleanedUp = false}) async {
    final db = await dbService.database;
    final now = _nowIso();
    await db.update(
      'jobs',
      {
        'status': 'completed',
        'cleaned_up': cleanedUp ? 1 : 0,
        'completed_at': now,
        'updated_at': now,
      },
      where: 'job_id = ?',
      whereArgs: [jobId],
    );
  }

  Future<List<Map<String, Object?>>> getUnfinishedJobs() async {
    final db = await dbService.database;
    return db.query(
      'jobs',
      where: "status NOT IN ('completed', 'cancelled')",
      orderBy: 'updated_at ASC',
    );
  }

  Future<List<Map<String, Object?>>> getAllJobs({int limit = 50}) async {
    final db = await dbService.database;
    return db.query('jobs', orderBy: 'updated_at DESC', limit: limit);
  }

  Future<List<Map<String, Object?>>> getMediaAssets({int limit = 100}) async {
    final db = await dbService.database;
    return db.query('media_assets', orderBy: 'updated_at DESC', limit: limit);
  }

  Future<JobCounts> getDashboardCounts() async {
    final db = await dbService.database;
    Future<int> countWhere(String status) async {
      final res = await db.rawQuery(
        'SELECT COUNT(*) AS c FROM jobs WHERE status = ?',
        [status],
      );
      return (res.first['c'] as num?)?.toInt() ?? 0;
    }

    return JobCounts(
      queued: await countWhere('queued'),
      processing: await countWhere('processing'),
      completed: await countWhere('completed'),
      failed: await countWhere('failed'),
    );
  }

  Future<void> seedDemoDataIfEmpty() async {
    final db = await dbService.database;
    final rows = await db.rawQuery('SELECT COUNT(*) AS c FROM jobs');
    final existing = (rows.first['c'] as num?)?.toInt() ?? 0;
    if (existing > 0) return;

    await claimJob(
      jobId: 'FM-2048',
      listingId: 'LST-9941',
      vertical: 'real_estate',
      attemptId: 'att-001',
      sourceRevision: 1,
      status: 'processing',
    );
    await claimJob(
      jobId: 'FM-2049',
      listingId: 'LST-9942',
      vertical: 'real_estate',
      attemptId: 'att-001',
      sourceRevision: 1,
      status: 'queued',
    );
    await claimJob(
      jobId: 'FM-2047',
      listingId: 'LST-9940',
      vertical: 'automotive',
      attemptId: 'att-001',
      sourceRevision: 1,
      status: 'completed',
    );

    final assets = [
      ('f7ff9501', 'living-room-hero', 'encoded'),
      ('f7ff9502', 'modern-kitchen', 'encoded'),
      ('f7ff9503', 'exterior-front', 'uploaded'),
      ('f7ff9504', 'master-bedroom', 'retrying'),
      ('f7ff9505', 'balcony-view', 'queued'),
    ];
    for (final (id, slug, status) in assets) {
      await upsertMediaAsset(
        mediaId: id,
        jobId: 'FM-2048',
        seoSlug: slug,
        expectedVariants: 'banner,thumbnail',
        status: status,
      );
    }
  }
}
