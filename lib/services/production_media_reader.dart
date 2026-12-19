import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'media_session_storage.dart';
import '../models/media_limits.dart';

enum MediaFeed {
  property('Property', 'property'),
  cars('Cars', 'cars'),
  events('Events', 'events');

  const MediaFeed(this.label, this.route);

  final String label;
  final String route;
}

enum MediaReportFilter {
  pending('Pending images', 'images_pending'),
  ready('Images ready', 'images_ready'),
  imported('All imported', 'inserted');

  const MediaReportFilter(this.label, this.value);

  final String label;
  final String value;
}

class MediaReportRecord {
  MediaReportRecord.fromJson(Map json)
    : sourceId = json['external_id'] as String,
      provider = json['provider'] as String,
      listingId =
          json['public_source_id'] as String? ??
          json['listing_id'] as String? ??
          '',
      listingSlug = json['listing_slug'] as String? ?? '',
      ready = (json['image_count'] as num?)?.toInt() ?? 0,
      expected = (json['image_total'] as num?)?.toInt() ?? 0,
      status = switch (json['media_status']) {
        'ready' => 'Ready',
        'processing' => 'Processing on server',
        'failed' => 'Failed',
        'upload_pending' => 'Pending',
        'none' when ((json['image_total'] as num?)?.toInt() ?? 0) == 0 =>
          'No images',
        _ => 'No status',
      };

  final String sourceId;
  final String provider;
  final String listingId;
  final String listingSlug;
  final int ready;
  final int expected;
  final String status;

  // The originals endpoint serves at most five slots per listing.
  int get bucketImageCount => expected.clamp(0, 5);
}

class MediaReportPage {
  MediaReportPage.fromParts({
    required this.records,
    required this.total,
    required this.pageSize,
    required this.imagesReady,
    required this.imagesExpected,
    required this.imagesProcessing,
  });

  MediaReportPage.fromJson(Map json)
    : records = [
        for (final item in json['records'] as List)
          MediaReportRecord.fromJson(item as Map),
      ],
      total = (json['total'] as num).toInt(),
      pageSize = (json['pageSize'] as num).toInt(),
      imagesReady = (json['stats']?['images_ready'] as num?)?.toInt() ?? 0,
      imagesExpected = (json['stats']?['images_total'] as num?)?.toInt() ?? 0,
      imagesProcessing =
          (json['stats']?['images_processing'] as num?)?.toInt() ?? 0;

  final List<MediaReportRecord> records;
  final int total;
  final int pageSize;
  final int imagesReady;
  final int imagesExpected;
  final int imagesProcessing;
}

class MediaTotals {
  const MediaTotals({
    required this.waiting,
    required this.total,
    required this.ready,
    required this.processing,
    required this.left,
    required this.today,
  });

  final int waiting;
  final int total;
  final int ready;
  final int processing;
  final int left;
  final int today;

  factory MediaTotals.fromRows(Iterable<Map> rows) {
    int sum(String key) =>
        rows.fold(0, (total, row) => total + (row[key] as int));
    return MediaTotals(
      waiting: sum('listings_pending'),
      total: sum('images_total'),
      ready: sum('images_ready'),
      processing: sum('images_processing'),
      left: sum('images_left'),
      today: sum('processed_today'),
    );
  }
}

typedef MediaSourceDetails = ({String title, List<String> sourcePaths});

class ProductionMediaException implements Exception {
  const ProductionMediaException(
    this.message, {
    this.needsSignIn = false,
    this.retryable = false,
    this.retryAfter,
  });

  final String message;
  final bool needsSignIn;
  final bool retryable;
  final Duration? retryAfter;
}

class ArchiveListingConflict extends ProductionMediaException {
  const ArchiveListingConflict(this.mediaIds)
    : super('One or more listings changed in production.');

  final Set<String> mediaIds;
}

class ProductionMediaReader {
  static ProductionMediaException? sourceFailure(Map data) {
    final code = data['code'];
    final messages = <String, String>{
      'MEDIA_SOURCE_TOO_LARGE':
          'The source image exceeds the 30 MiB download limit.',
      'MEDIA_SOURCE_UNSUPPORTED':
          'The provider returned an unsupported image type.',
      'MEDIA_SOURCE_NOT_FOUND':
          'The original image link no longer exists at the provider.',
      'MEDIA_SOURCE_ACCESS_DENIED':
          'The provider denied access to the original image (HTTP ${data['upstreamStatus'] is int ? data['upstreamStatus'] : 403}).',
      'MEDIA_SOURCE_REDIRECT': 'The source link redirects instead of returning a downloadable image.',
      'MEDIA_SOURCE_HTTP_ERROR':
          'The provider did not return a downloadable image.',
      'MEDIA_SOURCE_URL_INVALID':
          'The source image URL is invalid or is not a public HTTPS address.',
      'MEDIA_SOURCE_UNAVAILABLE':
          'The source image provider is temporarily unavailable.',
      'MEDIA_SOURCE_TIMEOUT': 'The source image provider timed out.',
      'MEDIA_SOURCE_DNS': 'The source image hostname could not be resolved.',
      'MEDIA_SOURCE_RATE_LIMITED':
          'The provider is rate limiting image downloads.',
      'MEDIA_ORIGINAL_LOOKUP_FAILED':
          'The API could not read the listing source records.',
    };
    var message = messages[code];
    if (message == null) return null;
    if (code == 'MEDIA_SOURCE_TOO_LARGE' &&
        data['sourceBytes'] is num &&
        data['maxBytes'] is num) {
      message =
          'The source image is ${(data['sourceBytes'] / (1024 * 1024)).toStringAsFixed(1)} MiB; the download limit is ${(data['maxBytes'] / (1024 * 1024)).toStringAsFixed(0)} MiB.';
    }
    return ProductionMediaException(
      message,
      retryable: const {
        'MEDIA_SOURCE_UNAVAILABLE',
        'MEDIA_SOURCE_TIMEOUT',
        'MEDIA_SOURCE_RATE_LIMITED',
        'MEDIA_ORIGINAL_LOOKUP_FAILED',
      }.contains(code),
    );
  }

  ProductionMediaReader({HttpClient? client, MediaSessionStorage? storage})
    : _client = client ?? HttpClient(),
      _storage = storage ?? const MediaSessionStorage() {
    _client.connectionTimeout = const Duration(seconds: 8);
  }

  final HttpClient _client;
  String? _token;
  bool canPublishArchive = false;
  bool supportsImageProofs = false;
  final MediaSessionStorage _storage;
  String get _storageKey => 'findmy-media-session:$origin';
  static const productionOrigin = 'https://www.findmy.co.za';
  static const origin = String.fromEnvironment(
    'MEDIA_DESKTOP_API_ORIGIN',
    defaultValue: productionOrigin,
  );
  static const maxPage = 1000;
  static const _prefix = '/api/v1/media-desktop';
  static String get environmentLabel => origin == productionOrigin
      ? 'Production'
      : origin == 'https://preview.findmy.co.za'
      ? 'Staging'
      : 'Local';

  static bool allowsOrigin(String value, {required bool debug}) =>
      value == productionOrigin ||
      (debug &&
          (value == 'https://preview.findmy.co.za' ||
              value == 'http://127.0.0.1:4100'));

  static String reportPath(
    MediaFeed feed,
    MediaReportFilter filter,
    int page,
    String search,
    String sort,
  ) => Uri(
    path: '$_prefix/reports/${feed.route}',
    queryParameters: {
      'status': filter.value,
      'page': page.toString(),
      'sort': sort,
      if (search.trim().isNotEmpty) 'search': search.trim(),
    },
  ).toString();

  Future<void> signIn(String username, String password) async {
    final json = await _request(
      '$_prefix/session',
      login: {'username': username, 'password': password},
    );
    final token = json['accessToken'];
    if (token is! String || !RegExp(r"^[A-Za-z0-9_-]{43}$").hasMatch(token)) {
      throw const ProductionMediaException(
        'The Media API returned an invalid session.',
      );
    }
    _token = token;
    try {
      await _storage.write(key: _storageKey, value: token);
    } catch (_) {
      try {
        await _request('$_prefix/session', method: 'DELETE');
      } finally {
        _token = null;
      }
      throw const ProductionMediaException(
        'Could not save the session securely.',
      );
    }
    // A transient capability outage must not revoke a securely saved session.
    await refreshCapabilities();
  }

  Future<bool> resume() async {
    final saved = await _storage.read(key: _storageKey);
    if (saved == null || !RegExp(r'^[a-zA-Z0-9_-]{43}$').hasMatch(saved)) {
      return false;
    }
    _token = saved;
    try {
      await refreshCapabilities();
      return true;
    } on ProductionMediaException catch (error) {
      if (error.needsSignIn) return false;
      _token = null;
      rethrow;
    }
  }

  Future<void> refreshCapabilities() async {
    final session = await _request('$_prefix/session');
    supportsImageProofs = session.containsKey('canPublish');
    canPublishArchive = session['canPublishArchive'] == true;
  }

  Future<Set<String>> publishArchive({
    required File file,
    required String digest,
    required List<Map<String, Object>> listings,
    required Set<String> expectedIds,
    void Function()? onArchiveSent,
  }) async {
    final metadata = utf8.encode(
      jsonEncode({'digest': digest, 'listings': listings}),
    );
    final prefix = ByteData(4)..setUint32(0, metadata.length);
    final length = await file.length();
    final bytes = await _responseBytes(
      '$_prefix/publish-archive',
      method: 'POST',
      onArchiveSent: onArchiveSent,
      archive: (
        file: file,
        metadata: metadata,
        prefix: prefix.buffer.asUint8List(),
        length: length,
      ),
    );
    final result = jsonDecode(utf8.decode(bytes));
    if (result is! Map || result['digest'] != digest) {
      throw const ProductionMediaException('The archive receipt was invalid.');
    }
    final ids = result['mediaIds'];
    if (result['databaseCommitted'] != true ||
        ids is! List ||
        ids.length != expectedIds.length ||
        ids.any((id) => id is! String || !expectedIds.contains(id)) ||
        ids.toSet().length != expectedIds.length) {
      throw const ProductionMediaException(
        'The archive receipt was incomplete.',
      );
    }
    return ids.cast<String>().toSet();
  }

  Future<void> signOut() async {
    if (_token != null) await _request('$_prefix/session', method: 'DELETE');
    _token = null;
    await _storage.delete(key: _storageKey);
  }

  void close() => _client.close(force: true);

  Future<MediaReportPage> list(
    MediaFeed feed,
    MediaReportFilter filter,
    int page,
    String search,
    String sort,
  ) async => MediaReportPage.fromJson(
    await _request(reportPath(feed, filter, page, search, sort)),
  );

  Future<MediaSourceDetails> source(
    MediaFeed feed,
    MediaReportRecord record,
  ) async {
    final path = Uri(
      path: '$_prefix/sources',
      queryParameters: {
        'vertical': feed.route,
        'provider': record.provider,
        'id': record.sourceId,
      },
    ).toString();
    final json = await _request(path);
    return (
      title: json['title'] as String,
      sourcePaths: (json['sourcePaths'] as List).cast<String>(),
    );
  }

  Future<MediaTotals> totals() async {
    final response = await _request('$_prefix/totals');
    return MediaTotals.fromRows((response['feeds'] as List).cast<Map>());
  }

  String _originalPath(MediaFeed feed, MediaReportRecord record, [int? slot]) =>
      Uri(
        path: slot == null ? '$_prefix/originals' : '$_prefix/originals/$slot',
        queryParameters: {
          'vertical': feed.route,
          'provider': record.provider,
          'id': record.sourceId,
        },
      ).toString();

  final _requestClock = Stopwatch()..start();
  var _nextSlotRequestMs = 0;
  var _nextOriginalRequestMs = 0;

  Future<void> _paceOriginalRequest({required bool binary}) async {
    final now = _requestClock.elapsedMilliseconds;
    final next = binary ? _nextOriginalRequestMs : _nextSlotRequestMs;
    final waitMs = next > now ? next - now : 0;
    if (binary) {
      _nextOriginalRequestMs = now + waitMs + 2100;
    } else {
      _nextSlotRequestMs = now + waitMs + 4200;
    }
    if (waitMs > 0) await Future<void>.delayed(Duration(milliseconds: waitMs));
  }

  Future<List<int>> pendingSlots(
    MediaFeed feed,
    MediaReportRecord record, {
    void Function(String)? onStatus,
  }) async {
    await _paceOriginalRequest(binary: false);
    final result = await _request(
      _originalPath(feed, record),
      onStatus: onStatus,
      retryReads: false,
    );
    return (result['slots'] as List).cast<int>();
  }

  Future<File> saveOriginal(
    MediaFeed feed,
    MediaReportRecord record,
    int slot,
    File target, {
    void Function(String)? onStatus,
  }) async {
    await _paceOriginalRequest(binary: true);
    String? proof;
    String? listingId;
    final bytes = await _readWithRetry(
      () => _responseBytes(
        _originalPath(feed, record, slot),
        binary: true,
        onHeaders: (headers) {
          proof = headers.value('x-findmy-image-proof');
          listingId = headers.value('x-findmy-listing-id');
        },
      ),
      onStatus: onStatus,
    );
    if (bytes.length < 12) {
      throw const FormatException('Image header is missing.');
    }
    final tag = String.fromCharCodes(bytes.sublist(0, 4));
    final extended = String.fromCharCodes(bytes.sublist(4, 12));
    final extension = switch ((tag, extended)) {
      (_, 'ftypavif' || 'ftypavis' || 'ftypmif1') => 'avif',
      ('II*\x00' || 'MM\x00*', _) => 'tif',
      _ => 'jpg', // libvips detects JPEG, PNG, GIF and WebP from bytes.
    };
    final image = await File('${target.path}.$extension')
        .writeAsBytes(bytes, flush: true);
    if (proof != null && listingId != null) {
      await File('${target.path}.proof').writeAsString(
        jsonEncode({'proof': proof, 'listingId': listingId}),
        flush: true,
      );
    }
    return image;
  }

  static Duration? parseRetryAfter(String? value, {DateTime? now}) {
    if (value == null) return null;
    final seconds = int.tryParse(value);
    if (seconds != null) return Duration(seconds: seconds < 0 ? 0 : seconds);
    try {
      final delay = HttpDate.parse(value).difference(now ?? DateTime.now());
      return delay.isNegative ? Duration.zero : delay;
    } on HttpException {
      return null;
    } on FormatException {
      return null;
    }
  }

  Future<Uint8List> _readWithRetry(
    Future<Uint8List> Function() operation, {
    bool enabled = true,
    void Function(String)? onStatus,
  }) async {
    for (var attempt = 0; ; attempt++) {
      Duration? serverDelay;
      try {
        return await operation();
      } on ProductionMediaException catch (error) {
        if (!enabled || !error.retryable || attempt >= 1) rethrow;
        serverDelay = error.retryAfter;
      } on IOException {
        if (!enabled || attempt >= 1) rethrow;
      } on TimeoutException {
        if (!enabled || attempt >= 1) rethrow;
      }
      final delay = serverDelay ?? Duration(seconds: 5 * (attempt + 1));
      // Leave long throttles to the caller rather than silently retrying early.
      if (delay > const Duration(minutes: 2)) {
        throw ProductionMediaException(
          'The Media API asked to wait before retrying.',
          retryable: true,
          retryAfter: delay,
        );
      }
      onStatus?.call(
        'Request failed. Retrying once in ${delay.inSeconds}s; if it fails again this image will be skipped.',
      );
      await Future<void>.delayed(delay);
      onStatus?.call('Retrying image request once (final attempt)');
    }
  }

  Future<Map> _request(
    String path, {
    Map<String, String>? login,
    String method = 'GET',
    Map<String, Object>? payload,
    void Function(String)? onStatus,
    bool retryReads = true,
  }) async {
    final bytes = await _readWithRetry(
      () =>
          _responseBytes(path, login: login, method: method, payload: payload),
      enabled: retryReads && login == null && method == 'GET',
      onStatus: onStatus,
    );
    if (method == 'DELETE' && bytes.isEmpty) return {};
    final json = jsonDecode(utf8.decode(bytes));
    if (json is! Map) {
      throw const ProductionMediaException(
        'The Media API returned an invalid response.',
      );
    }
    return json;
  }

  Future<Uint8List> _responseBytes(
    String path, {
    Map<String, String>? login,
    String method = 'GET',
    Map<String, Object>? payload,
    ({File file, List<int> metadata, Uint8List prefix, int length})? archive,
    bool binary = false,
    void Function(HttpHeaders)? onHeaders,
    void Function()? onArchiveSent,
  }) async {
    if (!allowsOrigin(origin, debug: kDebugMode)) {
      throw const ProductionMediaException(
        'The Media API address is invalid for this build.',
      );
    }
    final token = _token;
    if (login == null && token == null) {
      throw const ProductionMediaException(
        'Sign in to load media.',
        needsSignIn: true,
      );
    }
    final uri = Uri.parse(origin).resolve(path);
    final request = await _client.openUrl(login == null ? method : 'POST', uri);
    request.followRedirects = false;
    request.headers.set(
      HttpHeaders.acceptHeader,
      binary ? 'application/octet-stream' : 'application/json',
    );
    if (login != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(login));
    } else {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      if (archive != null) {
        request.headers.contentType = ContentType(
          'application',
          'vnd.findmy.media-archive',
        );
        request.contentLength =
            archive.prefix.length + archive.metadata.length + archive.length;
        try {
          request.add(archive.prefix);
          request.add(archive.metadata);
          await request
              .addStream(archive.file.openRead())
              .timeout(const Duration(minutes: 5));
          onArchiveSent?.call();
        } on TimeoutException {
          request.abort();
          throw const ProductionMediaException(
            'Uploading the ZIP took too long.',
            retryable: true,
          );
        } catch (_) {
          request.abort();
          rethrow;
        }
      } else if (payload != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(payload));
      }
    }

    final response = await request.close().timeout(
      Duration(
        seconds: archive != null ? 320 : (binary || payload != null ? 55 : 20),
      ),
      onTimeout: () {
        request.abort();
        throw const ProductionMediaException(
          'The Media API took too long to reply.',
          retryable: true,
        );
      },
    );
    if (method == 'DELETE' && response.statusCode == 204) return Uint8List(0);
    if (response.statusCode != 200) {
      final retryAfter = parseRetryAfter(response.headers.value('retry-after'));
      final body = BytesBuilder(copy: false);
      Map errorData = const {};
      try {
        await for (final chunk in response.timeout(
          const Duration(seconds: 5),
        )) {
          if (body.length + chunk.length > 64 * 1024) {
            request.abort();
            break;
          }
          body.add(chunk);
        }
        final decoded = jsonDecode(utf8.decode(body.takeBytes()));
        if (decoded is Map) errorData = decoded;
      } on FormatException {
        // Gateways may return HTML; preserve the HTTP status in that case.
      } on TimeoutException {
        request.abort();
      } on IOException {
        request.abort();
      }
      if (archive != null && response.statusCode == 409) {
        final ids = errorData['conflictingMediaIds'];
        if (ids is List && ids.isNotEmpty && ids.every((id) => id is String)) {
          throw ArchiveListingConflict(ids.cast<String>().toSet());
        }
      }
      final sourceError = sourceFailure(errorData);
      if (sourceError != null) throw sourceError;
      if (response.statusCode == 503 &&
          (errorData['code'] == 'MEDIA_DESKTOP_DISABLED' ||
              errorData['code'] == 'MEDIA_PUBLISH_DISABLED')) {
        throw const ProductionMediaException(
          'Production media publication is disabled. Check the server configuration.',
        );
      }
      if (response.statusCode == 401 && login == null) {
        _token = null;
        await _storage.delete(key: _storageKey);
      }
      if (response.statusCode == 408 ||
          response.statusCode == 429 ||
          response.statusCode >= 500) {
        throw ProductionMediaException(
          binary
              ? 'The API could not fetch the source image (HTTP ${response.statusCode}). The server did not provide a specific reason.'
              : 'The Media API is temporarily unavailable (HTTP ${response.statusCode}).',
          retryable: true,
          retryAfter: retryAfter,
        );
      }
      throw switch (response.statusCode) {
        400 when login != null => const ProductionMediaException(
          'Check the username and password format.',
        ),
        401 => ProductionMediaException(
          login == null
              ? 'Your session expired. Sign in again.'
              : 'Username or password is incorrect.',
          needsSignIn: login == null,
        ),
        404 when login != null => const ProductionMediaException(
          'The Media API is not available at this address.',
        ),
        404 => const ProductionMediaException(
          'This listing is no longer available.',
        ),
        400 when archive != null => const ProductionMediaException(
          'Production rejected the ZIP manifest. Refresh Media and try again.',
        ),
        413 => const ProductionMediaException(
          'The ZIP exceeds the server upload limit.',
        ),
        409 => const ProductionMediaException(
          'The listing image changed or the slot is already filled in production.',
        ),
        422 when archive != null => const ProductionMediaException(
          'The media VPS rejected the ZIP. Check the local variants before retrying.',
        ),
        _ => const ProductionMediaException(
          'The Media API could not complete the request.',
        ),
      };
    }
    onHeaders?.call(response.headers);
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 10))) {
      if (bytes.length + chunk.length >
          (binary ? maximumOriginalImageBytes : 1024 * 1024)) {
        throw const ProductionMediaException(
          'The Media API returned too much data.',
        );
      }
      bytes.add(chunk);
    }
    return bytes.takeBytes();
  }
}
