enum WorkerStatus { running, paused, stopped }

enum LogLevel { info, warn, error }

class LogEntry {
  const LogEntry({
    required this.time,
    required this.level,
    required this.event,
    required this.jobId,
  });

  final String time;
  final LogLevel level;
  final String event;
  final String jobId;
}

class MediaAsset {
  MediaAsset({
    required this.id,
    required this.name,
    required this.jobId,
    required this.listingId,
    required this.businessName,
    required this.vertical,
    required this.category,
    required this.sourceUrl,
    required this.dimensions,
    required this.sizeFormat,
    required this.status,
    required this.statusDetail,
    this.progress,
    this.isHistory = false,
    this.isActive = true,
  });

  final String id;
  final String name;
  final String jobId;
  final String listingId;
  final String businessName;
  final String vertical;
  final String category;
  final String sourceUrl;
  final String dimensions;
  final String sizeFormat;
  String status;
  String statusDetail;
  double? progress;
  bool isHistory;
  bool isActive;

  String get spec => '$dimensions • $sizeFormat';
}

class ServiceData {
  static List<LogEntry> initialLogs() => const [
        LogEntry(
          time: '2026-12-01 09:24:18',
          level: LogLevel.info,
          event: 'Job claimed',
          jobId: '#FM-2048',
        ),
        LogEntry(
          time: '2026-12-01 09:24:41',
          level: LogLevel.info,
          event: 'Image encoded (2048_03.jpg -> 1600w, 800w, 400w)',
          jobId: '#FM-2048',
        ),
        LogEntry(
          time: '2026-12-01 09:24:58',
          level: LogLevel.info,
          event: 'Upload receipt verified (3/5)',
          jobId: '#FM-2048',
        ),
        LogEntry(
          time: '2026-12-01 09:25:12',
          level: LogLevel.warn,
          event: 'Source URL expired — retry scheduled (attempt 2/3)',
          jobId: '#FM-2048',
        ),
      ];

  static List<MediaAsset> initialMedia() {
    final queueSeeds = [
      (
        '2048_01_living_room.jpg',
        '#FM-2048-001',
        'FM-2048',
        'Beaulieu Gem Apartments',
        'Property',
        'Property > Apartment',
        'https://picsum.photos/seed/livingroom2048/800/450',
        '1600 × 800',
        '2.4 MB • JPG',
        'Processing',
        'Encoding variants',
        0.64,
      ),
      (
        '2048_02_kitchen.jpg',
        '#FM-2048-002',
        'FM-2048',
        'Beaulieu Gem Apartments',
        'Property',
        'Property > Apartment',
        'https://picsum.photos/seed/kitchen2048/800/450',
        '1600 × 800',
        '2.1 MB • JPG',
        'Encoded',
        'Ready to upload',
        null,
      ),
      (
        '2048_03_exterior.jpg',
        '#FM-2048-003',
        'FM-2048',
        'Summit Music Festival',
        'Events',
        'Events > Concert',
        'https://picsum.photos/seed/concert2048/800/450',
        '1600 × 800',
        '2.8 MB • JPG',
        'Uploaded',
        'Synced to Production',
        null,
      ),
      (
        '2048_04_sedan_front.jpg',
        '#FM-2048-004',
        'FM-2048',
        'Apex Motors Hub',
        'Transport',
        'Transport > Sedan',
        'https://picsum.photos/seed/transport2048/800/450',
        '1600 × 800',
        '2.6 MB • JPG',
        'Retrying',
        'Attempt 2 of 3',
        null,
      ),
      (
        '2048_05_balcony.jpg',
        '#FM-2048-005',
        'FM-2048',
        'Beaulieu Gem Apartments',
        'Property',
        'Property > Apartment',
        'https://picsum.photos/seed/balcony2048/800/450',
        '1600 × 800',
        '2.3 MB • JPG',
        'Queued',
        'Waiting for slot',
        null,
      ),
    ];

    final verticals = [
      ('Beaulieu Gem Apartments', 'Property', 'Property > Apartment'),
      ('Skyline Heights', 'Property', 'Property > Penthouse'),
      ('Summit Music Festival', 'Events', 'Events > Concert'),
      ('TechExpo Global 2026', 'Events', 'Events > Conference'),
      ('Apex Motors Hub', 'Transport', 'Transport > Sedan'),
      ('Metro Fleet Rentals', 'Transport', 'Transport > SUV'),
    ];
    final statuses = [
      ('Queued', 'Waiting for slot', null),
      ('Processing', 'Encoding variants', 0.42),
      ('Encoded', 'Ready to upload', null),
      ('Retrying', 'Attempt 2 of 3', null),
      ('Failed', 'Source URL 404', null),
    ];

    final list = <MediaAsset>[
      for (final s in queueSeeds)
        MediaAsset(
          id: s.$2,
          name: s.$1,
          jobId: s.$2,
          listingId: s.$3,
          businessName: s.$4,
          vertical: s.$5,
          category: s.$6,
          sourceUrl: s.$7,
          dimensions: s.$8,
          sizeFormat: s.$9,
          status: s.$10,
          statusDetail: s.$11,
          progress: s.$12,
          isActive: s.$10 != 'Queued' && s.$10 != 'Retrying',
        ),
    ];

    for (var i = 6; i <= 45; i++) {
      final v = verticals[i % verticals.length];
      final st = statuses[i % statuses.length];
      final numStr = i.toString().padLeft(3, '0');
      list.add(
        MediaAsset(
          id: '#FM-2049-$numStr',
          name: '2049_${numStr}_${v.$2.toLowerCase()}.jpg',
          jobId: '#FM-2049-$numStr',
          listingId: 'FM-2049',
          businessName: v.$1,
          vertical: v.$2,
          category: v.$3,
          sourceUrl:
              'https://picsum.photos/seed/${v.$2.toLowerCase()}_$numStr/800/450',
          dimensions: i.isEven ? '1920 × 1080' : '1600 × 900',
          sizeFormat: '${(1.6 + (i % 5) * 0.3).toStringAsFixed(1)} MB • JPG',
          status: st.$1,
          statusDetail: st.$2,
          progress: st.$3,
          isActive: st.$1 == 'Processing' || st.$1 == 'Encoded',
        ),
      );
    }

    for (var i = 1; i <= 25; i++) {
      final v = verticals[i % verticals.length];
      final numStr = i.toString().padLeft(3, '0');
      list.add(
        MediaAsset(
          id: '#FM-2040-$numStr',
          name: '2040_${numStr}_completed.webp',
          jobId: '#FM-2040-$numStr',
          listingId: 'FM-2040',
          businessName: v.$1,
          vertical: v.$2,
          category: v.$3,
          sourceUrl:
              'https://picsum.photos/seed/hist_${v.$2.toLowerCase()}_$numStr/800/450',
          dimensions: '1600 × 800',
          sizeFormat: '64.2 KB • WebP',
          status: 'Uploaded',
          statusDetail: 'Synced to Production',
          isHistory: true,
          isActive: true,
        ),
      );
    }

    return list;
  }
}
