import 'dart:convert';
import 'dart:io';

import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../../models/media_service_id.dart';
import '../storage/workspace_manager.dart';
import 'migrations/migration_v1.dart';

/// Manages the local SQLite connection with WAL mode, foreign keys,
/// versioned migrations, and transactional execution.
class DatabaseService {
  DatabaseService({required this.workspace, this.inMemory = false});

  final WorkspaceManager workspace;
  final bool inMemory;

  Database? _db;
  static bool _ffiInitialized = false;

  static void ensureFfiInitialized() {
    if (_ffiInitialized) return;
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    }
    _ffiInitialized = true;
  }

  Future<Database> get database async {
    if (_db != null && _db!.isOpen) return _db!;
    return open();
  }

  Future<Database> open() async {
    if (_db != null && _db!.isOpen) return _db!;
    ensureFfiInitialized();

    if (!inMemory) {
      await workspace.ensureWorkspaceInitialized();
    }

    final dbPath = inMemory ? inMemoryDatabasePath : workspace.databasePath;
    _db = await databaseFactory.openDatabase(
      dbPath,
      options: OpenDatabaseOptions(
        version: 8,
        onConfigure: (db) async {
          await db.execute('PRAGMA foreign_keys = ON');
          if (!inMemory) {
            await db.rawQuery('PRAGMA journal_mode = WAL');
            await db.execute('PRAGMA synchronous = FULL');
          }
        },
        onCreate: (db, version) async {
          await db.transaction((txn) async {
            await MigrationV1.apply(txn);
            await _createDesktopRuns(txn);
            await _createDesktopBatches(txn);
            await _createDesktopSyncEvents(txn);
            await _createDesktopCommitReceipts(txn);
            await _createPipelineRecovery(txn);
          });
        },
        onUpgrade: (db, oldVersion, newVersion) async {
          if (oldVersion < 2) await _createDesktopRuns(db);
          if (oldVersion < 3) await _createDesktopBatches(db);
          if (oldVersion < 4) await _backfillDesktopMediaIds(db);
          if (oldVersion < 5) await _addDesktopListingColumns(db);
          if (oldVersion < 6) await _createDesktopSyncEvents(db);
          if (oldVersion < 7) await _createDesktopCommitReceipts(db);
          if (oldVersion < 8) await _createPipelineRecovery(db);
        },
      ),
    );
    return _db!;
  }

  Future<void> _createDesktopRuns(DatabaseExecutor db) => db.execute('''
    CREATE TABLE IF NOT EXISTS desktop_image_runs (
      key TEXT PRIMARY KEY,
      origin TEXT NOT NULL,
      title TEXT NOT NULL,
      status TEXT NOT NULL,
      outputs TEXT NOT NULL,
      media_ids TEXT NOT NULL DEFAULT '{}',
      listing_id TEXT NOT NULL DEFAULT '',
      source_id TEXT NOT NULL DEFAULT '',
      expected INTEGER NOT NULL,
      updated_at TEXT NOT NULL,
      error TEXT
    )
  ''');
  Future<void> _createDesktopBatches(DatabaseExecutor db) => db.execute('''
    CREATE TABLE desktop_media_batches (
      origin TEXT PRIMARY KEY,
      candidates TEXT NOT NULL
    )
  ''');
  Future<void> _backfillDesktopMediaIds(DatabaseExecutor db) async {
    // Upgrades from v1 create the runs table with the current schema already.
    final columns = await db.rawQuery('PRAGMA table_info(desktop_image_runs)');
    if (!columns.any((column) => column['name'] == 'media_ids')) {
      await db.execute(
        "ALTER TABLE desktop_image_runs ADD COLUMN media_ids TEXT NOT NULL DEFAULT '{}'",
      );
    }

    String? after;
    while (true) {
      final rows = await db.query(
        'desktop_image_runs',
        columns: ['key', 'outputs', 'media_ids'],
        where: after == null ? null : 'key > ?',
        whereArgs: after == null ? null : [after],
        orderBy: 'key',
        limit: 100,
      );
      if (rows.isEmpty) break;
      final batch = db.batch();
      for (final row in rows) {
        final outputs = jsonDecode(row['outputs'] as String) as Map;
        if (outputs.isEmpty) continue;
        final ids = (jsonDecode(row['media_ids'] as String) as Map)
            .cast<String, String>();
        for (final slot in outputs.keys.cast<String>()) {
          ids.putIfAbsent(slot, generateMediaServiceId);
        }
        batch.update(
          'desktop_image_runs',
          {'media_ids': jsonEncode(ids)},
          where: 'key = ?',
          whereArgs: [row['key']],
        );
      }
      await batch.commit(noResult: true);
      after = rows.last['key'] as String;
    }
  }

  Future<void> _addDesktopListingColumns(DatabaseExecutor db) async {
    final columns = await db.rawQuery('PRAGMA table_info(desktop_image_runs)');
    if (!columns.any((column) => column['name'] == 'listing_id')) {
      await db.execute(
        "ALTER TABLE desktop_image_runs ADD COLUMN listing_id TEXT NOT NULL DEFAULT ''",
      );
    }
    if (!columns.any((column) => column['name'] == 'source_id')) {
      await db.execute(
        "ALTER TABLE desktop_image_runs ADD COLUMN source_id TEXT NOT NULL DEFAULT ''",
      );
    }
  }

  Future<void> _createDesktopSyncEvents(DatabaseExecutor db) => db.execute('''
    CREATE TABLE IF NOT EXISTS desktop_sync_events (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      origin TEXT NOT NULL,
      created_at TEXT NOT NULL,
      severity TEXT NOT NULL,
      event TEXT NOT NULL,
      reference TEXT NOT NULL
    )
  ''');
  Future<void> _createDesktopCommitReceipts(DatabaseExecutor db) =>
      db.execute('''
    CREATE TABLE IF NOT EXISTS desktop_committed_media (
      origin TEXT NOT NULL,
      media_id TEXT NOT NULL,
      digest TEXT NOT NULL,
      PRIMARY KEY (origin, media_id)
    )
  ''');
  Future<T> transaction<T>(Future<T> Function(Transaction txn) action) async {
    final db = await database;
    return db.transaction(action);
  }

  Future<void> _createPipelineRecovery(DatabaseExecutor db) async {
    await db.execute('''CREATE TABLE IF NOT EXISTS desktop_processing_retries (
      key TEXT PRIMARY KEY, origin TEXT NOT NULL, candidate TEXT NOT NULL,
      attempts INTEGER NOT NULL, next_attempt_at TEXT, error TEXT NOT NULL
    )''');
    await db.execute(
      '''CREATE INDEX IF NOT EXISTS desktop_processing_retries_due
      ON desktop_processing_retries(origin, next_attempt_at)''',
    );
    await db.execute('''CREATE TABLE IF NOT EXISTS desktop_upload_batches (
      digest TEXT PRIMARY KEY, origin TEXT NOT NULL, images INTEGER NOT NULL,
      bytes INTEGER NOT NULL, attempts INTEGER NOT NULL DEFAULT 1,
      state TEXT NOT NULL, updated_at TEXT NOT NULL, duration_ms INTEGER
    )''');
  }

  Future<void> close() async {
    if (_db != null && _db!.isOpen) {
      await _db!.close();
      _db = null;
    }
  }
}
