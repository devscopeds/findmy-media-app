import 'dart:io';
import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'workspace_manager.dart';

/// Inspects workspace folder sizes without touching SQLite history.
class DiskMonitor {
  const DiskMonitor(this.workspace);

  final WorkspaceManager workspace;

  /// Free bytes on the filesystem containing the workspace, not all PC disks.
  Future<int> availableBytes() async {
    if (Platform.isWindows) {
      final read = DynamicLibrary.open('kernel32.dll')
          .lookupFunction<
            Int32 Function(
              Pointer<Utf16>,
              Pointer<Uint64>,
              Pointer<Uint64>,
              Pointer<Uint64>,
            ),
            int Function(
              Pointer<Utf16>,
              Pointer<Uint64>,
              Pointer<Uint64>,
              Pointer<Uint64>,
            )
          >('GetDiskFreeSpaceExW');
      final folder = workspace.rootPath.toNativeUtf16();
      final values = calloc<Uint64>(3);
      try {
        if (read(folder, values, values + 1, values + 2) == 0) {
          throw const FileSystemException('Cannot read workspace free space.');
        }
        return values.value;
      } finally {
        calloc.free(folder);
        calloc.free(values);
      }
    }
    final result = await Process.run('df', ['-Pk', workspace.rootPath]);
    if (result.exitCode != 0) {
      throw const FileSystemException('Cannot read workspace free space.');
    }
    final fields = (result.stdout as String)
        .trim()
        .split('\n')
        .last
        .trim()
        .split(RegExp(r'\s+'));
    return int.parse(fields[3]) * 1024;
  }

  Future<int> directorySizeBytes(String dirPath) async {
    final dir = Directory(dirPath);
    if (!dir.existsSync()) return 0;
    var total = 0;
    try {
      await for (final entity in dir.list(
        recursive: true,
        followLinks: false,
      )) {
        if (entity is File) {
          try {
            total += await entity.length();
          } on FileSystemException catch (error) {
            // Downloads and upload cleanup remove files during this live scan.
            if (!_wasRemoved(error)) rethrow;
          }
        }
      }
    } on FileSystemException catch (error) {
      if (!_wasRemoved(error)) rethrow;
    }
    return total;
  }

  static bool _wasRemoved(FileSystemException error) =>
      error.osError?.errorCode == 2 ||
      (Platform.isWindows && error.osError?.errorCode == 3);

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
