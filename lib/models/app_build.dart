const appVersion = '1.1.0';
const appRevision = String.fromEnvironment(
  'MEDIA_BUILD_REVISION',
  defaultValue: 'local build',
);
