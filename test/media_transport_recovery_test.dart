import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_service_app/services/media_session_storage.dart';
import 'package:media_service_app/services/production_media_reader.dart';

class _Storage extends MediaSessionStorage {
  String? token;
  @override
  Future<void> write({required String key, required String value}) async {
    token = value;
  }

  @override
  Future<void> delete({required String key}) async {
    token = null;
  }
}

// Exercise real HTTP streaming against a local fixture without production access.
class _LocalClient implements HttpClient {
  _LocalClient(this.port);
  final int port;
  final delegate = HttpClient();
  @override
  set connectionTimeout(Duration? value) {
    delegate.connectionTimeout = value;
  }

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) => delegate.openUrl(
    method,
    url.replace(scheme: 'http', host: '127.0.0.1', port: port),
  );
  @override
  void close({bool force = false}) => delegate.close(force: force);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test(
    'original downloads retry once, permanent source failures do not retry',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final reader = ProductionMediaReader(
        client: _LocalClient(server.port),
        storage: _Storage(),
      );
      addTearDown(reader.close);
      var calls = 0;
      var tooLarge = false;
      server.listen((request) async {
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        if (request.uri.path.endsWith('/session')) {
          request.response.write(
            jsonEncode({'accessToken': 'a' * 43, 'canPublish': true}),
          );
        } else {
          calls++;
          request.response.statusCode = tooLarge ? 413 : 502;
          request.response.headers.set('retry-after', '0');
          request.response.write(
            jsonEncode(
              tooLarge
                  ? {
                      'code': 'MEDIA_SOURCE_TOO_LARGE',
                      'sourceBytes': 30212096,
                      'maxBytes': 26214400,
                    }
                  : {'code': 'MEDIA_SOURCE_UNAVAILABLE'},
            ),
          );
        }
        await request.response.close();
      });
      await reader.signIn('fixture', 'fixture-password');
      final root = await Directory.systemTemp.createTemp('single-image-retry-');
      addTearDown(() => root.delete(recursive: true));
      final record = MediaReportRecord.fromJson({
        'external_id': 'fixture',
        'provider': 'prop data',
        'public_source_id': '123',
        'image_total': 1,
      });
      await expectLater(
        reader.saveOriginal(
          MediaFeed.property,
          record,
          0,
          File('${root.path}/download'),
        ),
        throwsA(
          isA<ProductionMediaException>().having(
            (e) => e.retryable,
            'temporary',
            true,
          ),
        ),
      );
      expect(calls, 2);
      calls = 0;
      tooLarge = true;
      await expectLater(
        reader.saveOriginal(
          MediaFeed.property,
          record,
          0,
          File('${root.path}/download'),
        ),
        throwsA(
          isA<ProductionMediaException>()
              .having((e) => e.retryable, 'permanent', false)
              .having((e) => e.message, 'reason', contains('28.8 MiB')),
        ),
      );
      expect(calls, 1);
    },
  );
  test('HTTP retries reads, preserves archive errors, and rejects disabled publication', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final storage = _Storage();
    final reader = ProductionMediaReader(
      client: _LocalClient(server.port),
      storage: storage,
    );
    addTearDown(reader.close);
    var transientReads = 0;
    var sessionReads = 0;
    var status = 502;
    var code = 'MEDIA_PUBLISH_FAILED';
    final frames = <List<int>>[];
    server.listen((request) async {
      final body = await request.fold<List<int>>(
        [],
        (bytes, chunk) => bytes..addAll(chunk),
      );
      request.response.headers.contentType = ContentType.json;
      if (request.method == 'POST' && request.uri.path.endsWith('/session')) {
        request.response.write(jsonEncode({'accessToken': 'a' * 43}));
      } else if (request.uri.path.endsWith('/session')) {
        sessionReads++;
        if (transientReads > 0) {
          transientReads--;
          request.response.statusCode = 429;
          request.response.headers.set('retry-after', '0');
          request.response.write('{"code":"MEDIA_BUSY"}');
        } else {
          request.response.write(
            '{"canPublish":true,"canPublishArchive":true}',
          );
        }
      } else {
        frames.add(body);
        request.response.statusCode = status;
        request.response.headers.set('retry-after', '60');
        request.response.write(jsonEncode({'code': code}));
      }
      await request.response.close();
    });
    await reader.signIn('fixture', 'fixture-password');
    transientReads = 1;
    final before = sessionReads;
    await reader.refreshCapabilities();
    expect(sessionReads - before, 2);
    expect(reader.canPublishArchive, isTrue);
    final folder = await Directory.systemTemp.createTemp('media-http-');
    addTearDown(() => folder.delete(recursive: true));
    final file = await File('${folder.path}/upload.zip')
        .writeAsBytes([1, 2, 3]);
    Future<Set<String>> publish() => reader.publishArchive(
      file: file,
      digest: 'd' * 64,
      listings: [],
      expectedIds: {},
    );
    await expectLater(
      publish(),
      throwsA(
        isA<ProductionMediaException>()
            .having((e) => e.retryable, 'retryable', isTrue)
            .having(
              (e) => e.retryAfter,
              'retryAfter',
              const Duration(seconds: 60),
            ),
      ),
    );
    expect(frames, hasLength(1)); // Upload retries belong to the durable pool.
    expect(frames.single.sublist(frames.single.length - 3), [1, 2, 3]);
    status = 413;
    await expectLater(
      publish(),
      throwsA(
        isA<ProductionMediaException>().having(
          (e) => e.retryable,
          'retryable',
          isFalse,
        ),
      ),
    );
    status = 503;
    code = 'MEDIA_PUBLISH_DISABLED';
    await expectLater(
      publish(),
      throwsA(
        isA<ProductionMediaException>().having(
          (e) => e.retryable,
          'retryable',
          isFalse,
        ),
      ),
    );
    status = 401;
    code = 'MEDIA_DESKTOP_UNAUTHORIZED';
    await expectLater(
      publish(),
      throwsA(
        isA<ProductionMediaException>().having(
          (e) => e.needsSignIn,
          'needsSignIn',
          isTrue,
        ),
      ),
    );
    expect(storage.token, isNull);
  });
}
