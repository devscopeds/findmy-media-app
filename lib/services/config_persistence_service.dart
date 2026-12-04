import 'dart:convert';
import 'dart:io';
import '../models/processing_config.dart';

/// Persists Findmy Media Service settings locally across restarts.
class ConfigPersistenceService {
  const ConfigPersistenceService({this.customFile});

  final File? customFile;

  File _resolveFile() {
    if (customFile != null) return customFile!;
    final String baseDir;
    if (Platform.isWindows) {
      baseDir = Platform.environment['LOCALAPPDATA'] ??
          Directory.systemTemp.path;
    } else if (Platform.isMacOS) {
      final home = Platform.environment['HOME'] ?? Directory.systemTemp.path;
      baseDir = '$home/Library/Application Support';
    } else {
      baseDir = Directory.systemTemp.path;
    }
    return File('$baseDir${Platform.pathSeparator}FindmyMediaService'
        '${Platform.pathSeparator}config.json');
  }

  Future<ProcessingConfig?> load(int logicalProcessors) async {
    try {
      final file = _resolveFile();
      if (!file.existsSync()) return null;
      final content = file.readAsStringSync();
      if (content.trim().isEmpty) return null;
      final json = jsonDecode(content) as Map<String, dynamic>;
      return ProcessingConfig.fromJson(json, logicalProcessors);
    } catch (_) {
      return null;
    }
  }

  Future<void> save(ProcessingConfig config) async {
    try {
      final file = _resolveFile();
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
      file.writeAsStringSync(jsonEncode(config.toJson()));
    } catch (_) {
      // Ignore write failures in restricted environments.
    }
  }
}
