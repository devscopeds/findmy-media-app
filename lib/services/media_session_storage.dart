import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:win32/win32.dart';

class MediaSessionStorage {
  const MediaSessionStorage();

  static const _macOptions = {
    'accountName': 'FindMy Media',
    'accessibility': 'unlocked_this_device',
    'synchronizable': 'false',
  };

  Future<String?> read({required String key}) async {
    if (Platform.isMacOS) {
      return FlutterSecureStoragePlatform.instance.read(
        key: key,
        options: _macOptions,
      );
    }
    _requireWindows();
    return using((arena) {
      final target = PCWSTR(key.toNativeUtf16(allocator: arena));
      final output = arena<Pointer<CREDENTIAL>>();
      final result = CredRead(target, CRED_TYPE_GENERIC, output);
      if (!result.value) {
        if (result.error == ERROR_NOT_FOUND) return null;
        throw StateError('Could not read the Windows Media session.');
      }
      final item = output.value;
      try {
        final blob = item.ref.CredentialBlob;
        final size = item.ref.CredentialBlobSize;
        if (size != 43 || blob == nullptr) {
          throw StateError('The stored Media session is invalid.');
        }
        return ascii.decode(blob.asTypedList(size));
      } finally {
        CredFree(item);
      }
    });
  }

  Future<void> write({required String key, required String value}) async {
    if (Platform.isMacOS) {
      return FlutterSecureStoragePlatform.instance.write(
        key: key,
        value: value,
        options: _macOptions,
      );
    }
    _requireWindows();
    using((arena) {
      final target = PWSTR(key.toNativeUtf16(allocator: arena));
      final bytes = ascii.encode(value);
      final blob = arena<Uint8>(bytes.length);
      final buffer = blob.asTypedList(bytes.length)..setAll(0, bytes);
      final item = arena<CREDENTIAL>();
      item.ref
        ..TargetName = target
        ..Type = CRED_TYPE_GENERIC
        ..Persist = CRED_PERSIST_LOCAL_MACHINE
        ..CredentialBlobSize = bytes.length
        ..CredentialBlob = blob;
      try {
        if (!CredWrite(item, 0).value) {
          throw StateError('Could not save the Windows Media session.');
        }
      } finally {
        buffer.fillRange(0, buffer.length, 0);
      }
    });
  }

  Future<void> delete({required String key}) async {
    if (Platform.isMacOS) {
      return FlutterSecureStoragePlatform.instance.delete(
        key: key,
        options: _macOptions,
      );
    }
    _requireWindows();
    using((arena) {
      final target = PCWSTR(key.toNativeUtf16(allocator: arena));
      final result = CredDelete(target, CRED_TYPE_GENERIC);
      if (!result.value && result.error != ERROR_NOT_FOUND) {
        throw StateError('Could not clear the Windows Media session.');
      }
    });
  }

  void _requireWindows() {
    if (!Platform.isWindows) {
      throw UnsupportedError(
        'Media session storage requires Windows or macOS.',
      );
    }
  }
}
