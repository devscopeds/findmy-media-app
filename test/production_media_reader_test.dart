import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_service_app/services/production_media_reader.dart';
import 'package:media_service_app/services/media_session_storage.dart';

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
      await storage.delete(key: key);
      expect(await storage.read(key: key), isNull);
    },
    skip: !Platform.isWindows,
  );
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
