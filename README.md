# media_service_app

A new Flutter project.

## Getting Started

This project is a starting point for a Flutter application.

A few resources to get you started if this is your first Flutter project:

- [Learn Flutter](https://docs.flutter.dev/get-started/learn-flutter)
- [Write your first Flutter app](https://docs.flutter.dev/get-started/codelab)
- [Flutter learning resources](https://docs.flutter.dev/reference/learning-resources)

For help getting started with Flutter development, view the
[online documentation](https://docs.flutter.dev/), which offers tutorials,
samples, guidance on mobile development, and a full API reference.

## FindMy Media sign-in

Run `flutter run -d windows` on Windows. Enter your Media username and password
in the native Flutter form. The dedicated API confirms access before the app
shows the Media list. The app stores only the session token in platform secure
storage. It restores that session after restart. **Sign out** revokes that
session at the server. Changing or removing an account's password revokes all
of its sessions after server configuration reload.

**Media** shows the pending production listings for one vertical. Dashboard
totals cover Property, Cars and Events together and the daily count uses South
African time. **View** shows the stored source paths with private URL parameters
hidden.

Use the row's Play button to transform that listing on this PC. Pause finishes
the current image and saves progress before stopping. **Processed** reads this
device's SQLite history and previews locally generated variants. Each image
gets a stable media ID with the same compact format used by existing FindMy
media. Desktop outputs remain local until publication is connected. Desktop startup does not process
media. **Sync now** remains unavailable until publication and database
finalization are connected. PostgreSQL stays behind the API.

**Start** admits up to 20 listings from the current queue or selected rows and
prepares up to 20 more in the background. The Queue card counts listings with
every pending original downloaded. **Stop** finishes the listings already admitted and
stops adding work. The batch and completed image variants are checkpointed in
SQLite. After an unexpected shutdown, reopen the app and click **Start** to
recover the batch. Valid completed image files are reused.

Production is the default origin. For local testing after the backend is
configured, run a debug build with
`--dart-define=MEDIA_DESKTOP_API_ORIGIN=http://127.0.0.1:4100`.
A debug build can also select the approved HTTPS staging origin. Keep production
passwords out of loopback and staging tests.

When distributing to another Windows PC, ship the complete release folder
with its DLLs and data. Each user signs in on that PC with their Media account.
The Flutter sign-in and HTTPS client are platform-neutral. To ship macOS later,
add and verify the macOS Keychain entitlements for secure storage and test the
macOS build and native encoder on a Mac.

## Windows image processing test

Open **Test** below **Device**, choose up to 1,000 images, and run the test.
The Flutter encoder shows both output variants and per-image timing and writes
a local manifest and ZIP. Open the test folder to find past outputs.
**Clear all test data** clears those runs and preserves selected originals.
