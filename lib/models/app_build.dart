const appVersion = '1.2.2';
const appRevision = String.fromEnvironment(
  'MEDIA_BUILD_REVISION',
  defaultValue: 'local build',
);
