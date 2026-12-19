import '../services/desktop_image_runs.dart';

class RecoveryEntry {
  const RecoveryEntry({
    required this.run,
    required this.candidate,
    required this.attempts,
    required this.nextAttemptAt,
    required this.reason,
  });
  final DesktopImageRun run;
  final DesktopBatchItem? candidate;
  final int attempts;
  final DateTime? nextAttemptAt;
  final String reason;
  bool get canRetry => candidate != null;
}
