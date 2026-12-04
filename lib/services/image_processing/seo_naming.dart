const int _maxNameLength = 48;

/// Generates a deterministic, SEO-friendly slug matching the VPS convention.
String seoSlug(String name) {
  final cleaned = name
      .toLowerCase()
      .replaceAll(RegExp(r"['’]"), '')
      .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
      .replaceAll(RegExp(r'^-+|-+$'), '');
  final words = cleaned.split('-').where((w) => w.isNotEmpty).take(3).toList();
  if (words.isEmpty) return 'image';

  var slug = '';
  for (final word in words) {
    final candidate = slug.isEmpty ? word : '$slug-$word';
    if (candidate.length > _maxNameLength) break;
    slug = candidate;
  }
  if (slug.isNotEmpty) return slug;
  return words.first.length > _maxNameLength
      ? words.first.substring(0, _maxNameLength)
      : words.first;
}

String seoVariantFilename(
  String slug,
  String variant, [
  String extension = '.webp',
]) {
  if (variant == 'banner') return '$slug-full-banner$extension';
  if (variant == 'thumbnail') return '$slug-full-thumbnail$extension';
  return '$slug${variant == 'original' ? '-original' : ''}$extension';
}
