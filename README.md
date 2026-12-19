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
media. Opening the app does not start a new feed run. After sign-in, verified local
outputs resume automatic publication through the API. PostgreSQL attachment
finalization stays behind the API.

**Start** admits up to 20 images across listings from the current queue or selected rows and
prepares up to 20 more images in the background. The Precached card counts images in listings with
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

## Automatic production sync and recovery

Verified images upload only when the saved image limit is reached (default 500).
Set Images per production ZIP in Settings to a whole number from 1 to 500.
There is no timed small-pool upload. The limit counts original images, not
listings or output variants. SQLite persists the value; Neon shares it between
devices in the same environment using the latest saved setting. Shared settings
are checked every 30 seconds when Neon is connected.
Processing continues during sync. Sync now sends a smaller pool immediately.
After sign-in or restart, the pool is reconstructed from SQLite and scheduled
again. Unverified outputs require reprocessing before they can be published.

Network failures, timeouts, HTTP 408/429 and server errors retain the local
images and retry with exponential backoff starting around 30 seconds, capped at five minutes.
A small random delay prevents multiple PCs retrying together.
A longer server Retry-After takes precedence. Sign-out and app shutdown cancel
scheduled uploads. Invalid manifests, rejected variants, and expired sessions
stop for intervention rather than repeating the same invalid request. Safe API
reads retry transient failures once. Original downloads get one retry, then
the failed image is skipped while later images continue. Permanent source
rejections (too large, access denied, missing or unsupported image) skip immediately.
Successful images from a partially failed listing can still enter the sync pool.
Skipped image reasons remain visible in Bucket after successful images publish.

An upload is committed locally only after the API confirms the archive digest,
all expected media IDs and databaseCommitted. Retries preserve media IDs; the
platform recognizes already committed attachments, including a lost response
after a successful server commit. Local variants are removed after the SQLite
commit. Changed listings return to Pending and discard cached originals and
proofs so the next processing attempt downloads the current source.

Regression checks include 5- and 10-image ZIP pools with a simulated lost
response, preserved files before acknowledgement, automatic retries, permanent
failures, Retry-After, sign-out cancellation, and stale-proof invalidation.
These isolated tests do not publish production listings. The API's existing
media-desktop tests cover authentication, archive validation, conflict detection
and rollback. Live gateway/storage availability and production latency require
an end-to-end run against the deployed services.

## Pipeline safeguards and portable PCs

The foreground bucket and precache each hold at most 20 images. Prefetch stops
at an image boundary when the current bucket is finished, so a slow entire
precache group does not hold up the next bucket. Source downloads and encoding
pause when the workspace drive has less than 2 GiB plus one original's reserve,
or uncommitted outputs plus cached originals reach 1 GiB. Backlog admission
resumes below 75% of that limit. Publication continues while admission is paused.

Temporary processing failures are scheduled in SQLite with source descriptors,
backoff and one automatic processing retry. Paused recovery stays
paused across restarts. Sign-in resumes previously scheduled recovery when it
has not been paused; Start admits new feed work. Bad encodings and exhausted
retries appear under Needs attention. Retry work uses the same local processing
lock as the foreground bucket. No UI page owns the retry timer.

Media and Dashboard show workspace free space, cached bytes, local backlog,
oldest local output, production confirmation time, scheduled retries and failures.
Encoding rate and size reduction use measured local output history; no fabricated
API or storage latency figures are displayed. Archive digests remain stable when
an unchanged batch is repackaged, and the local ZIP is removed after confirmation.

Every PC uses its own user workspace and secure session; no computer ID, developer
folder, PostgreSQL connection or Neon URL is required for processing/publication.
Neon checkpoint sync remains optional. Ship the complete Windows release folder.
`scripts/package-windows.ps1` includes the Microsoft x64 CRT redistributable DLLs,
omits development manifests and runs offline diagnostics from the relocated
package with developer tools removed from PATH. The `--self-test` option checks
SQLite, native WebP encoding and drive free space without reading credentials or
contacting production. Windows 10/11 x64 is the verified package target.

macOS uses the same HTTPS API, per-user Application Support workspace and
Keychain session storage. A separate Mac build still needs native-library,
entitlement, signing/notarization and Intel/Apple Silicon validation on macOS.
Windows DLLs and credentials must not be copied into a Mac build.

## Cross-device totals and visible recovery (1.1.0)

Production totals are shared across all devices in the same environment. They
refresh every 30 seconds while signed in, and show the snapshot time or a refresh
error. Use Refresh totals for an immediate update. Processing queues, cached files,
free space and failed jobs belong to the current device, so those values can differ
between Windows and macOS. The pipeline footer shows the app version, OS and
build revision; rebuild both platforms from the same commit when comparing them.

Open Bucket from the sidebar or View Bucket on the dashboard. Each listing
shows its failure reason, attempt count and next retry time. Retry failed images
queues older interrupted jobs and resets their retry budget. Resume retries
only unpauses the existing queue. Normal and recovery processing share the same
Bucket view; its retry cards show waiting times separately from the active job. Live recovery shows the current listing,
download/encoding stage, saved-image progress and last result. Sync History tracks
publication; Logs records recovery starts and results. Jobs without enough source
identifiers must be reopened from Media. Transient failures retry with backoff and
stop after one retry, when the listing returns to needs attention.

Neon shares completed publication history and committed-media receipts. Unfinished
jobs and absolute filesystem paths stay on their originating device. An older
cloud history row cannot replace local unfinished work. Recovery checks production
before downloading; already-published listings finish as Published elsewhere.
Older imported interrupted records remain visible for explicit recovery rather
than being silently discarded. These changes do not change ZIP transport or its
bounded temporary storage and cleanup rules.

Recovery checks current production image counts for legacy zero-image records,
and continues immediately to the next due job without an extra polling delay.
API request retries report their attempt and waiting time in the active stage.

High mode uses all configured libvips threads and overlaps up to two source-image
jobs, including cached originals. Low and Balanced keep one image in flight.
The bounded overlap protects memory on 8 GB devices, and every in-flight job
finishes before failures are saved or the encoder is closed. Source reads and
encoding durations appear on the Bucket card. Download API limits (30 originals
per minute, two concurrent server downloads) still apply independently of CPU
mode; raising CPU usage cannot speed up a server/network wait.

Source failures now distinguish provider HTTP status, timeout, unsupported type
and exact size-limit rejection. Existing queues that already used their one retry
are stopped on upgrade; Retry now explicitly starts a new manual attempt budget.


Bucket has two tabs: Current bucket displays only admitted/active processing,
including an active recovery image; Failed / retries displays skipped, failed and
scheduled recovery records and their actions. Counts are in source images.
The capacity guard ignores files removed by normal concurrent cleanup and does
not block processing for a failed optional history/metrics refresh. Actual free
space or local queue inspection failures still pause admission and identify the
check that failed. A successful recheck clears the old storage error.
Upload retry messages retain the original failure reason and identify retries of
an existing upload separately from the threshold for new automatic batches.

Original image downloads and native input validation allow up to 30 MiB
(31,457,280 bytes) per image. The API, desktop reader, local image test UI and
capacity reserve use the same limit. Encoded banner/thumbnail limits are unchanged.
