import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/database/database_service.dart';
import '../core/storage/disk_monitor.dart';
import '../core/storage/workspace_manager.dart';
import '../models/processing_config.dart';
import 'image_processing/native_image_processor.dart';

/// Offline diagnostics for a relocated release. Never reads sessions or cloud URLs.
Future<Map<String, Object>> runPortableSelfTest() async {
  final root = await Directory.systemTemp.createTemp('findmy-portable-check-');
  final workspace = WorkspaceManager(customRootPath: root.path);
  final db = DatabaseService(workspace: workspace);
  final processor = NativeImageProcessor();
  try {
    final database = await db.database;
    await database.rawQuery('SELECT 1');
    final input = await File(p.join(root.path, 'fixture.png')).writeAsBytes(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
      ),
    );
    final result = await processor.processFile(
      inputPath: input.path,
      outputDir: p.join(root.path, 'variants'),
      config: ProcessingConfig.defaults(1),
    );
    if (result.variants.length != 2 ||
        result.variants.any((v) => v.bytes <= 0)) {
      throw StateError('Native encoder did not produce both variants');
    }
    final free = await DiskMonitor(workspace).availableBytes();
    if (free <= 0) throw StateError('Workspace free space is unavailable');
    return {
      'ok': true,
      'platform': Platform.operatingSystem,
      'sqlite': true,
      'nativeVariants': result.variants.length,
      'diskProbe': true,
      'apiContacted': false,
    };
  } finally {
    await processor.dispose();
    await db.close();
    final target = await root.resolveSymbolicLinks();
    final temporary = await Directory.systemTemp.resolveSymbolicLinks();
    if (p.equals(p.dirname(target), temporary)) {
      await root.delete(recursive: true);
    }
  }
}
