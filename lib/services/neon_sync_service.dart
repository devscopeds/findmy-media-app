import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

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

  /// Cloud history is shareable; unfinished work and filesystem checkpoints are not.
  static bool shouldImportRun(
    Map<String, Object?>? local,
    Map<String, Object?> remote,
  ) {
    if (remote['status'] != 'Synced to production') return false;
    if (local == null) return true;
    if (local['status'] != 'Synced to production') return false;
    return DateTime.parse(remote['updated_at'] as String)
        .isAfter(DateTime.parse(local['updated_at'] as String));
  }

  static String sharedOutputs(String raw) {
    final outputs = jsonDecode(raw) as Map;
    return jsonEncode({
      for (final entry in outputs.entries)
        entry.key: [
          for (final variant in entry.value as List)
            {
              ...variant as Map,
              'path': '',
              if (variant['source'] is Map)
                'source': {...variant['source'] as Map}..remove('proof'),
            },
        ],
    });
  }

  final MediaSessionStorage _storage;
  Connection? _connection;
  String? _url;
  bool _connected = false;
  bool _syncing = false;
  bool _disposed = false;
  String? _error;
  String? _statusMessage;
  DateTime? _lastSyncedAt;
  Future<bool>? _syncOperation;
  Timer? _retryTimer;
  Timer? _settingsTimer;
  Future<void>? _settingsOperation;
  int _retryAttempt = 0;

  bool get configured => _url != null && _url!.isNotEmpty;
  bool get connected => _connected;
  bool get syncing => _syncing;
  bool get reconnecting => _retryTimer?.isActive ?? false;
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
      if (!_disposed && saved != null && saved.trim().isNotEmpty) {
        await connect(saved, database, saveUrl: false);
      }
    } catch (_) {
      if (!_disposed) {
        _error =
            'Could not read the saved Neon connection. Enter the URL again.';
        _notify();
      }
    }
  }

  Future<bool> connect(
    String rawUrl,
    DatabaseService database, {
    bool saveUrl = true,
  }) async {
    if (_disposed || _syncing) return false;
    final url = rawUrl.trim();
    try {
      parseUrl(url);
      if (saveUrl) await _storage.write(key: _storageKey, value: url);
    } on FormatException catch (error) {
      _error = error.message;
      _notify();
      return false;
    } catch (_) {
      _error = 'Could not save the Neon connection securely.';
      _notify();
      return false;
    }
    if (_disposed) return false;
    if (_url != url) {
      _url = url;
      _connected = false;
      _lastSyncedAt = null;
      _retryAttempt = 0;
      await _closeConnection();
    }
    return _startSync(database);
  }

  Future<void> syncNow(DatabaseService database) async {
    await _startSync(database);
  }

  Future<bool> _startSync(DatabaseService database) {
    if (_settingsOperation case final pending?) {
      return pending.then((_) => _startSync(database));
    }
    final active = _syncOperation;
    if (active != null) return active;
    final url = _url;
    if (_disposed || url == null) return Future.value(false);
    _settingsTimer?.cancel();
    _retryTimer?.cancel();
    _retryTimer = null;

    // Install the shared future before notifying observers.
    return _syncOperation = Future<bool>.microtask(() => _sync(database, url))
        .whenComplete(() {
          _syncOperation = null;
          _syncing = false;
          _notify();
        });
  }

  Future<bool> _sync(DatabaseService database, String url) async {
    if (_disposed || _url != url) return false;
    _syncing = true;
    _error = null;
    _statusMessage = _connected ? 'Syncing with Neon…' : 'Connecting to Neon…';
    _notify();

    try {
      var conn = _connection;
      if (conn == null || !conn.isOpen) {
        final parsed = parseUrl(url);
        conn = await Connection.open(
          parsed.endpoint,
          settings: ConnectionSettings(
            sslMode: parsed.sslMode,
            connectTimeout: const Duration(seconds: 10),
            queryTimeout: const Duration(seconds: 30),
          ),
        );
        if (_disposed || _url != url) {
          await conn.close();
          return false;
        }
        _connection = conn;
        await _ensureSchema(conn);
      }
      if (_disposed || _url != url) return false;
      await _syncInternal(conn, database);
      if (_disposed || _url != url) return false;
      _connected = true;
      _retryAttempt = 0;
      _lastSyncedAt = DateTime.now();
      _statusMessage = 'Synced with Neon PostgreSQL.';
      _settingsTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        if (!_syncing && !_disposed) unawaited(_pollSettings(database));
      });
      return true;
    } catch (error) {
      _connected = false;
      await _closeConnection();
      if (_disposed || _url != url) return false;

      final code = error is ServerException ? error.code ?? '' : '';
      if (code.startsWith('28') || code == '3D000' || code == '42501') {
        _error = 'Neon rejected the saved database settings. Check the login and permissions.';
        _statusMessage = null;
        return false;
      }
      final delay = Duration(seconds: math.min(60, 5 << _retryAttempt));
      _retryAttempt = math.min(_retryAttempt + 1, 4);
      final network = error is SocketException || error is TimeoutException;
      _statusMessage = network
          ? 'Neon is unreachable. Retrying in ${delay.inSeconds} seconds.'
          : 'Neon sync was interrupted. Retrying in ${delay.inSeconds} seconds.';
      _retryTimer = Timer(delay, () => unawaited(_startSync(database)));
      return false;
    }
  }

  Future<void> disconnect() async {
    _url = null;
    _settingsTimer?.cancel();
    _retryTimer?.cancel();
    _retryTimer = null;
    _retryAttempt = 0;
    await _syncOperation;
    await _closeConnection();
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
      CREATE TABLE IF NOT EXISTS desktop_sync_settings (
        origin TEXT PRIMARY KEY, images_per_batch INTEGER NOT NULL
          CHECK (images_per_batch BETWEEN 1 AND 500), updated_at TEXT NOT NULL
      )
    ''');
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

  Future<void> _pollSettings(DatabaseService database) {
    if (_settingsOperation != null || _syncing || _disposed) {
      return Future.value();
    }
    final operation = _runSettingsPoll(database);
    _settingsOperation = operation;
    return operation.whenComplete(() => _settingsOperation = null);
  }

  Future<void> _runSettingsPoll(DatabaseService database) async {
    final conn = _connection;
    if (conn == null || !conn.isOpen || _syncing) return;
    _syncing = true;
    var changed = false;
    try {
      if (await _syncSharedSettings(conn, database)) {
        _lastSyncedAt = DateTime.now();
        changed = true;
      }
    } catch (_) {
      // The normal reconnect flow retries the saved connection.
      _settingsTimer?.cancel();
      unawaited(
        Future<void>.microtask(() async {
          await _startSync(database);
        }),
      );
    } finally {
      _syncing = false;
      if (changed) _notify();
    }
  }

  Future<bool> _syncSharedSettings(
    Connection conn,
    DatabaseService database,
  ) async {
    final origin = ProductionMediaReader.origin;
    final key = 'desktop-production-sync:$origin';
    final db = await database.database;
    final settings = await db.query(
      'app_settings',
      where: 'key=?',
      whereArgs: [key],
    );
    for (final local in settings) {
      final size =
          (jsonDecode(local['value_json'] as String) as Map)['imagesPerBatch'];
      if (size is! int || size < 1 || size > 500) continue;
      await conn.execute(
        Sql.named("""
        INSERT INTO desktop_sync_settings(origin, images_per_batch, updated_at)
        VALUES (@origin, @size, @updated)
        ON CONFLICT(origin) DO UPDATE SET images_per_batch=EXCLUDED.images_per_batch,
          updated_at=EXCLUDED.updated_at
        WHERE desktop_sync_settings.updated_at < EXCLUDED.updated_at
      """),
        parameters: {
          'origin': origin,
          'size': size,
          'updated': local['updated_at'],
        },
      );
    }
    final remote = await conn.execute(
      Sql.named(
        'SELECT images_per_batch, updated_at FROM desktop_sync_settings WHERE origin=@origin',
      ),
      parameters: {'origin': origin},
    );
    var changed = false;
    await database.transaction((txn) async {
      for (final row in remote) {
        final value = row.toColumnMap();
        final current = await txn.query(
          'app_settings',
          where: 'key=?',
          whereArgs: [key],
        );
        if (current.isNotEmpty &&
            DateTime.parse(current.single['updated_at'] as String)
                    .compareTo(DateTime.parse(value['updated_at'] as String)) >=
                0) {
          continue;
        }
        await txn.insert('app_settings', {
          'key': key,
          'value_json': jsonEncode({
            'imagesPerBatch': value['images_per_batch'],
          }),
          'updated_at': value['updated_at'],
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        changed = true;
      }
    });
    return changed;
  }

  Future<void> _syncInternal(Connection conn, DatabaseService database) async {
    final origin = ProductionMediaReader.origin;

    await _syncSharedSettings(conn, database);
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
          for (final row in snapshot.runs.where(
            (r) => r['status'] == 'Synced to production',
          ))
            {
              'key': row['key'] as String,
              'origin': row['origin'] as String,
              'title': row['title'] as String,
              'status': row['status'] as String,
              'outputs': sharedOutputs(row['outputs'] as String),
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

    // 4. Pull published history; local unfinished work remains on this device.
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
        if (!shouldImportRun(current.firstOrNull, cols)) continue;
        await txn.insert('desktop_image_runs', {
          'key': key,
          'origin': cols['origin'] as String,
          'title': cols['title'] as String,
          'status': cols['status'] as String,
          'outputs': sharedOutputs(cols['outputs'] as String),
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
    _settingsTimer?.cancel();
    _retryTimer?.cancel();
    unawaited(_closeConnection());
    super.dispose();
  }
}
