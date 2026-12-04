import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Initial SQLite schema (v1) with all 10 required tables, foreign keys,
/// unique constraints, timestamps, and indexes.
class MigrationV1 {
  static const int version = 1;

  static Future<void> apply(DatabaseExecutor db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS jobs (
        job_id TEXT PRIMARY KEY,
        listing_id TEXT NOT NULL,
        vertical TEXT NOT NULL,
        status TEXT NOT NULL,
        attempt_id TEXT NOT NULL,
        source_revision INTEGER NOT NULL DEFAULT 1,
        lease_expires_at TEXT,
        retry_count INTEGER NOT NULL DEFAULT 0,
        last_error TEXT,
        cleaned_up INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        completed_at TEXT
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS media_assets (
        media_id TEXT PRIMARY KEY,
        job_id TEXT NOT NULL,
        seo_slug TEXT NOT NULL,
        expected_variants TEXT NOT NULL,
        status TEXT NOT NULL,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        FOREIGN KEY (job_id) REFERENCES jobs(job_id) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS media_variants (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        media_id TEXT NOT NULL,
        variant_type TEXT NOT NULL,
        file_path TEXT NOT NULL,
        width INTEGER NOT NULL,
        height INTEGER NOT NULL,
        size_bytes INTEGER NOT NULL,
        sha256_hash TEXT NOT NULL,
        created_at TEXT NOT NULL,
        UNIQUE (media_id, variant_type),
        FOREIGN KEY (media_id) REFERENCES media_assets(media_id) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS downloads (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        job_id TEXT NOT NULL,
        media_id TEXT NOT NULL,
        source_url TEXT NOT NULL,
        download_status TEXT NOT NULL,
        local_path TEXT,
        size_bytes INTEGER NOT NULL DEFAULT 0,
        sha256_hash TEXT,
        retry_count INTEGER NOT NULL DEFAULT 0,
        last_error TEXT,
        updated_at TEXT NOT NULL,
        UNIQUE (job_id, media_id),
        FOREIGN KEY (job_id) REFERENCES jobs(job_id) ON DELETE CASCADE,
        FOREIGN KEY (media_id) REFERENCES media_assets(media_id) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS processing_tasks (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        job_id TEXT NOT NULL,
        media_id TEXT NOT NULL,
        status TEXT NOT NULL,
        started_at TEXT,
        ended_at TEXT,
        error_message TEXT,
        UNIQUE (job_id, media_id),
        FOREIGN KEY (job_id) REFERENCES jobs(job_id) ON DELETE CASCADE,
        FOREIGN KEY (media_id) REFERENCES media_assets(media_id) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS upload_batches (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        job_id TEXT NOT NULL,
        zip_path TEXT NOT NULL,
        sha256_digest TEXT NOT NULL,
        upload_status TEXT NOT NULL,
        retry_count INTEGER NOT NULL DEFAULT 0,
        last_error TEXT,
        updated_at TEXT NOT NULL,
        UNIQUE (job_id, sha256_digest),
        FOREIGN KEY (job_id) REFERENCES jobs(job_id) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS upload_receipts (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        job_id TEXT NOT NULL,
        batch_id INTEGER NOT NULL,
        receipt_id TEXT NOT NULL UNIQUE,
        publication_status TEXT NOT NULL,
        db_finalized INTEGER NOT NULL DEFAULT 0,
        cleaned_up INTEGER NOT NULL DEFAULT 0,
        confirmed_at TEXT NOT NULL,
        FOREIGN KEY (job_id) REFERENCES jobs(job_id) ON DELETE CASCADE,
        FOREIGN KEY (batch_id) REFERENCES upload_batches(id) ON DELETE CASCADE
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_queue (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        idempotency_key TEXT NOT NULL UNIQUE,
        job_id TEXT NOT NULL,
        attempt_id TEXT NOT NULL,
        source_revision INTEGER NOT NULL,
        operation_type TEXT NOT NULL,
        payload_json TEXT NOT NULL,
        status TEXT NOT NULL,
        retry_count INTEGER NOT NULL DEFAULT 0,
        next_retry_at TEXT,
        last_error TEXT,
        created_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS sync_state (
        key TEXT PRIMARY KEY,
        last_sync_at TEXT,
        checkpoint_token TEXT,
        server_status TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');

    await db.execute('''
      CREATE TABLE IF NOT EXISTS app_settings (
        key TEXT PRIMARY KEY,
        value_json TEXT NOT NULL,
        updated_at TEXT NOT NULL
      )
    ''');

    await db.execute('CREATE INDEX IF NOT EXISTS idx_jobs_status ON jobs(status)');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_media_assets_job ON media_assets(job_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_sync_queue_status ON sync_queue(status, next_retry_at)',
    );
  }
}
