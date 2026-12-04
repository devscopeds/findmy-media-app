import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import '../database_service.dart';

class SettingsRepository {
  const SettingsRepository(this.dbService);

  final DatabaseService dbService;

  Future<String?> getSetting(String key) async {
    final db = await dbService.database;
    final rows = await db.query(
      'app_settings',
      where: 'key = ?',
      whereArgs: [key],
    );
    if (rows.isEmpty) return null;
    return rows.first['value_json'] as String?;
  }

  Future<void> setSetting(String key, String valueJson) async {
    final db = await dbService.database;
    await db.insert(
      'app_settings',
      {
        'key': key,
        'value_json': valueJson,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }
}
