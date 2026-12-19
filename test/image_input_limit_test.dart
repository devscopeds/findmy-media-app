import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:media_service_app/models/media_limits.dart';
import 'package:media_service_app/services/image_processing/image_validation.dart';

void main() {
  test(
    'source validation accepts exactly 30 MiB and rejects one byte more',
    () async {
      final root = await Directory.systemTemp.createTemp('image-limit-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/boundary.jpg');
      final handle = await file.open(mode: FileMode.write);
      await handle.truncate(maximumOriginalImageBytes);
      await handle.close();
      expect(maximumOriginalImageBytes, 31457280);
      expect(ImageValidator.maxInputBytes, maximumOriginalImageBytes);
      final valid = await ImageValidator.validateFile(file.path);
      expect(valid.bytes.length, maximumOriginalImageBytes);
      final larger = await file.open(mode: FileMode.append);
      await larger.truncate(maximumOriginalImageBytes + 1);
      await larger.close();
      await expectLater(
        ImageValidator.validateFile(file.path),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'reason',
            contains('30 MiB'),
          ),
        ),
      );
    },
  );
}
