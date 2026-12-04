import 'dart:math';

final _mediaIdRandom = Random.secure();

String generateMediaServiceId() {
  final id = StringBuffer('media_');
  for (var i = 0; i < 16; i++) {
    id.write(_mediaIdRandom.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return id.toString();
}
