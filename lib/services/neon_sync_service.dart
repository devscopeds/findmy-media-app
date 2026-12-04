import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:postgres/postgres.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../core/database/database_service.dart';
import 'media_session_storage.dart';
import 'production_media_reader.dart';

class NeonSyncService extends ChangeNotifier {
  NeonSyncService({MediaSessionStorage? storage})
    : _storage = storage ?? const MediaSessionStorage();

  static const _storageKey = 'findmy-neon-db-url';

  final MediaSessionStorage _storage;
  Connection? _connection;
  String? _url;
  bool _connected = false;
  bool _syncing = false;
  bool _disposed = false;
  String? _error;
  String? _statusMessage;
  DateTime? _lastSyncedAt;

  bool get configured => _url != null && _url!.isNotEmpty;
  bool get connected => _connected;
  bool get syncing => _syncing;
  String? get error => _error;
  String? get statusMessage => _statusMessage;
  DateTime? get lastSyncedAt => _lastSyncedAt;

  String? get maskedUrl {
    final raw = _url;
    if (raw == null || raw.isEmpty) return null;
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.host.isEmpty) return raw;
    final user = uri.userInfo.split(':').first;
    final auth = user.isNotEmpty ? '$user:***@' : '';
    final portPart = uri.hasPort ? ':${uri.port}' : '';
    return '${uri.scheme}://$auth${uri.host}$portPart${uri.path}';
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  static ({Endpoint endpoint, SslMode sslMode}) parseUrl(String raw) {
    final trimmed = raw.trim();
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        (uri.scheme != 'postgresql' && uri.scheme != 'postgres') ||
        uri.host.isEmpty) {
      throw const FormatException(
        'Enter a valid PostgreSQL URL (postgresql://user:pass@host/db).',
      );
    }
    final dbName = uri.path.replaceFirst(RegExp(r'^/'), '');
    if (dbName.isEmpty) {
      throw const FormatException(
        'PostgreSQL URL must include a database name.',
      );
    }
    final userInfo = uri.userInfo;
    final colon = userInfo.indexOf(':');
    final username = colon >= 0
        ? Uri.decodeComponent(userInfo.substring(0, colon))
        : (userInfo.isNotEmpty ? Uri.decodeComponent(userInfo) : null);
    final password = colon >= 0
        ? Uri.decodeComponent(userInfo.substring(colon + 1))
        : null;
    final sslParam = uri.queryParameters['sslmode']?.toLowerCase();
    final sslMode = switch (sslParam) {
      'disable' => SslMode.disable,
      'verify-full' => SslMode.verifyFull,
      _ => SslMode.require,
    };
    return (
      endpoint: Endpoint(
        host: uri.host,
        port: uri.hasPort ? uri.port : 5432,
        database: dbName,
        username: username,
        password: password,
      ),
      sslMode: sslMode,
    );
  }

  Future<void> init(DatabaseService database) async {
    try {
      final saved = await _storage.read(key: _storageKey);
      if (saved == null || saved.trim().isEmpty) return;
      _url = saved.trim();
      _notify();
      await connect(_url!, database, saveUrl: false);
    } catch (_) {
      // Keep app startup resilient if secure storage or network is unavailable.
    }
  }

  Future<bool> connect(
    String rawUrl,
    DatabaseService database, {
    bool saveUrl = true,
  }) async {
    if (_syncing) return false;
    _error = null;
    _statusMessage = 'Connecting to Neon PostgreSQL…';
    _syncing = true;
    _notify();

    try {
      final parsed = parseUrl(rawUrl);
      await _closeConnection();
      final conn = await Connection.open(
        parsed.endpoint,
        settings: ConnectionSettings(
          sslMode: parsed.sslMode,
          connectTimeout: const Duration(seconds: 15),
          queryTimeout: const Duration(seconds: 30),
        ),
      );
      _connection = conn;
      _url = rawUrl.trim();
      _connected = true;
      await _ensureSchema(conn);
      if (saveUrl) {
        await _storage.write(key: _storageKey, value: _url!);
      }
      _statusMessage = 'Connected. Syncing with Neon…';
      _notify();
      await _syncInternal(conn, database);
      _lastSyncedAt = DateTime.now();
      _statusMessage = 'Synced with Neon PostgreSQL.';
      return true;
    } on FormatException catch (e) {
      _connected = false;
      _error = e.message;
      _statusMessage = null;
      return false;
    } catch (e) {
      _connected = false;
      _error = 'Could not connect to Neon: $e';
      _statusMessage = null;
      await _closeConnection();
      return false;
    } finally {
      _syncing = false;
      _notify();
    }
  }

  Future<void> syncNow(DatabaseService database) async {
    if (_syncing || _url == null || _url!.isEmpty) return;
    _syncing = true;
    _error = null;
    _statusMessage = 'Syncing with Neon…';
    _notify();

    try {
      var conn = _connection;
      if (conn == null || !conn.isOpen) {
        final parsed = parseUrl(_url!);
        conn = await Connection.open(
          parsed.endpoint,
          settings: ConnectionSettings(
            sslMode: parsed.sslMode,
            connectTimeout: const Duration(seconds: 15),
            queryTimeout: const Duration(seconds: 30),
          ),
        );
        _connection = conn;
        _connected = true;
        await _ensureSchema(conn);
      }
      await _syncInternal(conn, database);
      _lastSyncedAt = DateTime.now();
      _statusMessage = 'Synced with Neon PostgreSQL.';
    } catch (e) {
      _connected = false;
      _error = 'Neon sync failed: $e';
      _statusMessage = null;
      await _closeConnection();
    } finally {
      _syncing = false;
      _notify();
    }
  }

  Future<void> disconnect() async {
    await _closeConnection();
    _url = null;
    _connected = false;
    _error = null;
    _statusMessage = null;
    _lastSyncedAt = null;
    try {
      await _storage.delete(key: _storageKey);
    } catch (_) {}
    _notify();
  }

  Future<void> _closeConnection() async {
    final conn = _connection;
    _connection = null;
    if (conn != null) {
      try {
        await conn.close();
      } catch (_) {}
    }
  }

  Future<void> _ensureSchema(Connection conn) async {
    await conn.execute('''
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
    await conn.execute('''
      CREATE TABLE IF NOT EXISTS desktop_committed_media (
        origin TEXT NOT NULL,
        media_id TEXT NOT NULL,
        digest TEXT NOT NULL,
        PRIMARY KEY (origin, media_id)
      )
    ''');
    await conn.execute('''
      CREATE TABLE IF NOT EXISTS desktop_sync_events (
        id SERIAL PRIMARY KEY,
        origin TEXT NOT NULL,
        created_at TEXT NOT NULL,
        severity TEXT NOT NULL,
        event TEXT NOT NULL,
        reference TEXT NOT NULL,
        UNIQUE (origin, created_at, severity, event, reference)
      )
    ''');
  }

  Future<void> _syncInternal(Connection conn, DatabaseService database) async {
    final origin = ProductionMediaReader.origin;

    final snapshot = await database.transaction((txn) async {
      return (
        runs: await txn.query(
          'desktop_image_runs',
          where: 'origin = ?',
          whereArgs: [origin],
        ),
        commits: await txn.query(
          'desktop_committed_media',
          where: 'origin = ?',
          whereArgs: [origin],
        ),
        events: await txn.query(
          'desktop_sync_events',
          where: 'origin = ?',
          whereArgs: [origin],
          orderBy: 'id DESC',
          limit: 500,
        ),
      );
    });
    await conn.runTx((transaction) async {
      // 1. Push local runs -> Neon in one batch query
      if (snapshot.runs.isNotEmpty) {
        final runsJson = jsonEncode([
          for (final row in snapshot.runs)
            {
              'key': row['key'] as String,
              'origin': row['origin'] as String,
              'title': row['title'] as String,
              'status': row['status'] as String,
              'outputs': row['outputs'] as String,
              'media_ids': (row['media_ids'] as String?) ?? '{}',
              'listing_id': (row['listing_id'] as String?) ?? '',
              'source_id': (row['source_id'] as String?) ?? '',
              'expected': row['expected'] as int,
              'updated_at': row['updated_at'] as String,
              'error': row['error'] as String?,
            },
        ]);
        await transaction.execute(
          Sql.named('''
            INSERT INTO desktop_image_runs (
              key, origin, title, status, outputs, media_ids,
              listing_id, source_id, expected, updated_at, error
            )
            SELECT
              x.key, x.origin, x.title, x.status, x.outputs, x.media_ids,
              x.listing_id, x.source_id, x.expected, x.updated_at, x.error
            FROM jsonb_to_recordset(@rows::jsonb) AS x(
              key TEXT,
              origin TEXT,
              title TEXT,
              status TEXT,
              outputs TEXT,
              media_ids TEXT,
              listing_id TEXT,
              source_id TEXT,
              expected INTEGER,
              updated_at TEXT,
              error TEXT
            )
            ON CONFLICT (key) DO UPDATE SET
              title = EXCLUDED.title,
              status = EXCLUDED.status,
              outputs = EXCLUDED.outputs,
              media_ids = EXCLUDED.media_ids,
              listing_id = EXCLUDED.listing_id,
              source_id = EXCLUDED.source_id,
              expected = EXCLUDED.expected,
              updated_at = EXCLUDED.updated_at,
              error = EXCLUDED.error
            WHERE desktop_image_runs.updated_at::timestamptz < EXCLUDED.updated_at::timestamptz
              AND (desktop_image_runs.status <> 'Synced to production' OR
                EXCLUDED.status = 'Synced to production')
          '''),
          parameters: {'rows': runsJson},
        );
      }

      // 2. Push local committed media -> Neon in one batch query
      if (snapshot.commits.isNotEmpty) {
        final commitsJson = jsonEncode([
          for (final row in snapshot.commits)
            {
              'origin': row['origin'] as String,
              'media_id': row['media_id'] as String,
              'digest': row['digest'] as String,
            },
        ]);
        await transaction.execute(
          Sql.named('''
            INSERT INTO desktop_committed_media (origin, media_id, digest)
            SELECT x.origin, x.media_id, x.digest
            FROM jsonb_to_recordset(@rows::jsonb) AS x(
              origin TEXT,
              media_id TEXT,
              digest TEXT
            )
            ON CONFLICT (origin, media_id) DO NOTHING
          '''),
          parameters: {'rows': commitsJson},
        );
      }

      // 3. Push local sync events -> Neon in one batch query
      if (snapshot.events.isNotEmpty) {
        final eventsJson = jsonEncode([
          for (final row in snapshot.events)
            {
              'origin': row['origin'] as String,
              'created_at': row['created_at'] as String,
              'severity': row['severity'] as String,
              'event': row['event'] as String,
              'reference': row['reference'] as String,
            },
        ]);
        await transaction.execute(
          Sql.named('''
            INSERT INTO desktop_sync_events (
              origin, created_at, severity, event, reference
            )
            SELECT x.origin, x.created_at, x.severity, x.event, x.reference
            FROM jsonb_to_recordset(@rows::jsonb) AS x(
              origin TEXT,
              created_at TEXT,
              severity TEXT,
              event TEXT,
              reference TEXT
            )
            ON CONFLICT (origin, created_at, severity, event, reference) DO NOTHING
          '''),
          parameters: {'rows': eventsJson},
        );
      }
    });

    // 4. Pull Neon runs -> local SQLite (when missing locally or newer)
    final remoteRuns = await conn.execute(
      Sql.named('''
        SELECT key, origin, title, status, outputs, media_ids,
               listing_id, source_id, expected, updated_at, error
        FROM desktop_image_runs
        WHERE origin = @origin
      '''),
      parameters: {'origin': origin},
    );
    // 5. Pull Neon committed media -> local SQLite
    final remoteCommits = await conn.execute(
      Sql.named('''
        SELECT origin, media_id, digest
        FROM desktop_committed_media
        WHERE origin = @origin
      '''),
      parameters: {'origin': origin},
    );

    // 6. Pull Neon sync events -> local SQLite
    final remoteEvents = await conn.execute(
      Sql.named('''
        SELECT origin, created_at, severity, event, reference
        FROM desktop_sync_events
        WHERE origin = @origin
        ORDER BY id DESC
        LIMIT 500
      '''),
      parameters: {'origin': origin},
    );

    await database.transaction((txn) async {
      for (final row in remoteRuns) {
        final cols = row.toColumnMap();
        final key = cols['key'] as String;
        final remoteUpdated = cols['updated_at'] as String;
        final current = await txn.query(
          'desktop_image_runs',
          columns: ['status', 'updated_at'],
          where: 'key = ? AND origin = ?',
          whereArgs: [key, origin],
        );
        if (current.isNotEmpty) {
          final local = current.single;
          if ((local['status'] == 'Synced to production' &&
                  cols['status'] != 'Synced to production') ||
              !DateTime.parse(remoteUpdated)
                  .isAfter(DateTime.parse(local['updated_at'] as String))) {
            continue;
          }
        }
        await txn.insert('desktop_image_runs', {
          'key': key,
          'origin': cols['origin'] as String,
          'title': cols['title'] as String,
          'status': cols['status'] as String,
          'outputs': cols['outputs'] as String,
          'media_ids': cols['media_ids'] as String,
          'listing_id': cols['listing_id'] as String,
          'source_id': cols['source_id'] as String,
          'expected': cols['expected'] as int,
          'updated_at': remoteUpdated,
          'error': cols['error'] as String?,
        }, conflictAlgorithm: ConflictAlgorithm.replace);
      }

      for (final row in remoteCommits) {
        final cols = row.toColumnMap();
        await txn.insert('desktop_committed_media', {
          'origin': cols['origin'] as String,
          'media_id': cols['media_id'] as String,
          'digest': cols['digest'] as String,
        }, conflictAlgorithm: ConflictAlgorithm.ignore);
      }

      final existingEvents = await txn.query(
        'desktop_sync_events',
        columns: ['created_at', 'severity', 'event', 'reference'],
        where: 'origin = ?',
        whereArgs: [origin],
      );
      final seen = <String>{
        for (final e in existingEvents)
          '${e['created_at']}|${e['severity']}|${e['event']}|${e['reference']}',
      };
      for (final row in remoteEvents.reversed) {
        final cols = row.toColumnMap();
        final sig =
            '${cols['created_at']}|${cols['severity']}|${cols['event']}|${cols['reference']}';
        if (seen.contains(sig)) continue;
        seen.add(sig);
        await txn.insert('desktop_sync_events', {
          'origin': cols['origin'] as String,
          'created_at': cols['created_at'] as String,
          'severity': cols['severity'] as String,
          'event': cols['event'] as String,
          'reference': cols['reference'] as String,
        });
      }
    });
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_closeConnection());
    super.dispose();
  }
}
