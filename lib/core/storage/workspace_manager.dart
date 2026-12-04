import 'dart:io';
import 'package:path/path.dart' as p;

/// Manages the FindMy Media Service local workspace directory layout
/// consistently across Windows and macOS.
class WorkspaceManager {
  WorkspaceManager({String? customRootPath})
      : _rootPath = customRootPath?.trim().isNotEmpty == true
            ? customRootPath!.trim()
            : defaultRootPath();

  String _rootPath;

  String get rootPath => _rootPath;

  static String defaultRootPath() {
    if (Platform.isWindows) {
      final localAppData = Platform.environment['LOCALAPPDATA'] ??
          Directory.systemTemp.path;
      return p.join(localAppData, 'FindMy', 'MediaService');
    }
    if (Platform.isMacOS) {
      final home = Platform.environment['HOME'] ?? Directory.systemTemp.path;
      return p.join(home, 'Library', 'Application Support', 'FindMy', 'MediaService');
    }
    return p.join(Directory.systemTemp.path, 'FindMy', 'MediaService');
  }

  void setCustomRootPath(String? path) {
    _rootPath = (path != null && path.trim().isNotEmpty)
        ? path.trim()
        : defaultRootPath();
  }

  String get dataDir => p.join(_rootPath, 'data');
  String get databasePath => p.join(dataDir, 'media_service.db');

  String get cacheDir => p.join(_rootPath, 'cache');
  String get originalsRootDir => p.join(cacheDir, 'originals');
  String originalsDir(String jobId) => p.join(originalsRootDir, jobId);

  String get processedRootDir => p.join(_rootPath, 'processed');
  String processedJobDir(String jobId) => p.join(processedRootDir, jobId);
  String processedMediaDir(String jobId, String mediaId) =>
      p.join(processedJobDir(jobId), 'media_$mediaId');

  String bannerPath(String jobId, String mediaId, String seoSlug) => p.join(
        processedMediaDir(jobId, mediaId),
        '$seoSlug-full-banner.webp',
      );

  String thumbnailPath(String jobId, String mediaId, String seoSlug) => p.join(
        processedMediaDir(jobId, mediaId),
        '$seoSlug-full-thumbnail.webp',
      );

  String get uploadsRootDir => p.join(_rootPath, 'uploads');
  String uploadsDir(String jobId) => p.join(uploadsRootDir, jobId);
  String uploadZipPath(String jobId) => p.join(uploadsDir(jobId), 'upload.zip');
  String uploadManifestPath(String jobId) =>
      p.join(uploadsDir(jobId), 'manifest.json');

  String get tempRootDir => p.join(_rootPath, 'temp');
  String tempDir(String jobId) => p.join(tempRootDir, jobId);

  String get logsDir => p.join(_rootPath, 'logs');
  String get backupsDir => p.join(_rootPath, 'backups', 'database');

  Future<void> ensureWorkspaceInitialized() async {
    final dirs = [
      dataDir,
      originalsRootDir,
      processedRootDir,
      uploadsRootDir,
      tempRootDir,
      logsDir,
      backupsDir,
    ];
    for (final dirPath in dirs) {
      final dir = Directory(dirPath);
      if (!dir.existsSync()) {
        await dir.create(recursive: true);
      }
    }
  }
}
