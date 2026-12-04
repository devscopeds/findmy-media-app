import 'dart:io';
import 'workspace_manager.dart';

/// Inspects workspace folder sizes without touching SQLite history.
class DiskMonitor {
  const DiskMonitor(this.workspace);

  final WorkspaceManager workspace;

  Future<int> directorySizeBytes(String dirPath) async {
    final dir = Directory(dirPath);
    if (!dir.existsSync()) return 0;
    var total = 0;
    await for (final entity in dir.list(recursive: true, followLinks: false)) {
      if (entity is File) {
        total += await entity.length();
      }
    }
    return total;
  }

  Future<Map<String, int>> workspaceBreakdown() async {
    return {
      'data': await directorySizeBytes(workspace.dataDir),
      'cache': await directorySizeBytes(workspace.originalsRootDir),
      'processed': await directorySizeBytes(workspace.processedRootDir),
      'uploads': await directorySizeBytes(workspace.uploadsRootDir),
      'temp': await directorySizeBytes(workspace.tempRootDir),
    };
  }
}
