const appVersion = '1.2.1';
const appRevision = String.fromEnvironment(
  'MEDIA_BUILD_REVISION',
  defaultValue: 'local build',
);
