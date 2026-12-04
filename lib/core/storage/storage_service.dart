import 'dart:io';
import 'package:crypto/crypto.dart';

/// File utilities for atomic writes and SHA-256 digest calculation.
class StorageService {
  const StorageService();

  Future<String> sha256File(String filePath) async {
    final file = File(filePath);
    final bytes = await file.readAsBytes();
    return sha256.convert(bytes).toString();
  }

  String sha256Bytes(List<int> bytes) {
    return sha256.convert(bytes).toString();
  }

  Future<int> fileSize(String filePath) async {
    final file = File(filePath);
    if (!file.existsSync()) return 0;
    return file.length();
  }

  Future<void> writeBytesAtomic(String targetPath, List<int> bytes) async {
    final target = File(targetPath);
    if (!target.parent.existsSync()) {
      await target.parent.create(recursive: true);
    }
    final temp = File('$targetPath.tmp');
    await temp.writeAsBytes(bytes, flush: true);
    await temp.rename(targetPath);
  }
}
