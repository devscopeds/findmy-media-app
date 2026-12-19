const appVersion = '1.2.0';
const appRevision = String.fromEnvironment(
  'MEDIA_BUILD_REVISION',
  defaultValue: 'local build',
);
