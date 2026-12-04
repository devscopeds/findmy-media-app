import 'dart:io';
import 'workspace_manager.dart';

/// Handles safe, rule-compliant cleanup of temporary and confirmed job folders.
/// Never deletes SQLite job history in `data/`.
class CleanupService {
  const CleanupService(this.workspace);

  final WorkspaceManager workspace;

  Future<void> cleanTempAll() async {
    final root = Directory(workspace.tempRootDir);
    if (!root.existsSync()) return;
    await for (final entity in root.list()) {
      try {
        await entity.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<void> cleanTempForJob(String jobId) async {
    final dir = Directory(workspace.tempDir(jobId));
    if (dir.existsSync()) {
      await dir.delete(recursive: true);
    }
  }

  /// Deletes original downloads only after processing succeeded and no retry
  /// needs the original file.
  Future<void> cleanOriginalsForJob(String jobId) async {
    final dir = Directory(workspace.originalsDir(jobId));
    if (dir.existsSync()) {
      await dir.delete(recursive: true);
    }
  }

  /// Deletes processed variants and upload ZIPs only after server-side
  /// publication and DB finalization are confirmed.
  Future<void> cleanProcessedAndUploadsForJob(String jobId) async {
    final processed = Directory(workspace.processedJobDir(jobId));
    if (processed.existsSync()) {
      await processed.delete(recursive: true);
    }
    final uploads = Directory(workspace.uploadsDir(jobId));
    if (uploads.existsSync()) {
      await uploads.delete(recursive: true);
    }
  }
}
