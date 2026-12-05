import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_service_app/services/production_media_reader.dart';
import 'package:media_service_app/services/media_session_storage.dart';
import 'package:media_service_app/services/neon_sync_service.dart';
import 'package:media_service_app/core/database/database_service.dart';
import 'package:media_service_app/core/storage/workspace_manager.dart';

class _MemoryStorage extends MediaSessionStorage {
  String? value;

  @override
  Future<String?> read({required String key}) async => value;

  @override
  Future<void> write({required String key, required String value}) async {
    this.value = value;
  }

  @override
  Future<void> delete({required String key}) async {
    value = null;
  }
}

void main() {
  test(
    'Windows credential storage persists and removes a Media token',
    () async {
      const storage = MediaSessionStorage();
      final key =
          'findmy-media-storage-test:${DateTime.now().microsecondsSinceEpoch}';
      final token = 'x' * 43;
      addTearDown(() => storage.delete(key: key));
      expect(await storage.read(key: key), isNull);
      await storage.write(key: key, value: token);
      expect(await const MediaSessionStorage().read(key: key), token);
      const url =
          'postgresql://fixture:secret@localhost/neondb?sslmode=require';
      await storage.write(key: key, value: url);
      expect(await const MediaSessionStorage().read(key: key), url);
      await storage.delete(key: key);
      expect(await storage.read(key: key), isNull);
    },
    skip: !Platform.isWindows,
  );
  test('a saved Neon URL retries after a lost connection', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    var attempts = 0;
    final retried = Completer<void>();
    server.listen((client) {
      if (++attempts == 2) retried.complete();
      client.destroy();
    });
    final storage = _MemoryStorage();
    final service = NeonSyncService(storage: storage);
    addTearDown(service.dispose);
    final db = DatabaseService(workspace: WorkspaceManager(), inMemory: true);
    final url =
        'postgresql://fixture@127.0.0.1:${server.port}/neondb?sslmode=disable';
    expect(await service.connect(url, db), isFalse);
    expect(await storage.read(key: 'ignored'), url);
    expect(service.configured, isTrue);
    expect(service.reconnecting, isTrue);
    await retried.future.timeout(const Duration(seconds: 12));
    await service.disconnect();
    expect(service.configured, isFalse);
    expect(service.reconnecting, isFalse);
  });

  test(
    'production report requests use the matching read-only filter and route',
    () {
      for (final feed in MediaFeed.values) {
        final uri = Uri.parse(
          ProductionMediaReader.reportPath(
            feed,
            MediaReportFilter.pending,
            2,
            '  sample & 123  ',
            'oldest',
          ),
        );
        expect(uri.hasAuthority, isFalse);
        expect(uri.path, '/api/v1/media-desktop/reports/${feed.route}');
        expect(uri.queryParameters, {
          'status': 'images_pending',
          'page': '2',
          'sort': 'oldest',
          'search': 'sample & 123',
        });
      }
    },
  );

  test('only approved API origins can receive a Media password', () {
    expect(
      ProductionMediaReader.allowsOrigin(
        'https://www.findmy.co.za',
        debug: false,
      ),
      isTrue,
    );
    for (final url in [
      'http://www.findmy.co.za',
      'https://www.findmy.co.za.example.test',
      'https://www.findmy.co.za@other.example',
      'https://preview.findmy.co.za',
      'http://127.0.0.1:4100',
    ]) {
      expect(ProductionMediaReader.allowsOrigin(url, debug: false), isFalse);
    }
    expect(
      ProductionMediaReader.allowsOrigin(
        'https://preview.findmy.co.za',
        debug: true,
      ),
      isTrue,
    );
    expect(
      ProductionMediaReader.allowsOrigin('http://127.0.0.1:4100', debug: true),
      isTrue,
    );
  });

  test('production counts and status come from the report rows', () {
    final page = MediaReportPage.fromJson({
      'total': 6634,
      'pageSize': 20,
      'stats': {'images_ready': 5, 'images_total': 10, 'images_processing': 0},
      'records': [
        {
          'provider': 'prop data',
          'external_id': '1150533',
          'listing_id': '123',
          'public_source_id': '130964',
          'listing_slug': 'sample-listing',
          'image_count': 0,
          'image_total': 5,
          'media_status': 'upload_pending',
        },
      ],
    });
    expect(page.total, 6634);
    expect(page.imagesExpected, 10);
    final record = page.records.single;
    expect(record.sourceId, '1150533');
    expect(record.listingId, '130964');
    expect(record.status, 'Pending');
    expect(record.ready, 0);
    expect(record.expected, 5);
  });
}
