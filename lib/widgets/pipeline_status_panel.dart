import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../services/desktop_pipeline_service.dart';
import '../services/desktop_sync_pool.dart';

class PipelineStatusPanel extends StatelessWidget {
  const PipelineStatusPanel({
    super.key,
    required this.pipeline,
    required this.pool,
  });
  final DesktopPipelineService pipeline;
  final DesktopSyncPool pool;

  static String bytes(int? value) {
    if (value == null) return 'Checking…';
    if (value >= 1024 * 1024 * 1024) {
      return '${(value / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
    }
    return '${(value / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  static String age(DateTime? value) {
    if (value == null) return 'None recorded';
    final elapsed = DateTime.now().difference(value);
    if (elapsed.inSeconds < 60) return 'Just now';
    if (elapsed.inMinutes < 60) return '${elapsed.inMinutes}m ago';
    if (elapsed.inHours < 24) return '${elapsed.inHours}h ago';
    return '${elapsed.inDays}d ago';
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: Listenable.merge([pipeline, pool]),
    builder: (context, _) {
      final theme = ShadTheme.of(context);
      final issue = pipeline.blockedReason ?? pipeline.lastIssue;
      final retryAt = pool.nextRetryAt;
      final sync = pool.syncing
          ? pool.syncStatus ?? 'Syncing'
          : retryAt != null
          ? 'Retry in ${retryAt.difference(DateTime.now()).inSeconds.clamp(0, 86400)}s'
          : pool.syncFailed
          ? pool.syncStatus ?? 'Needs attention'
          : pool.pending > 0
          ? 'Waiting for next batch'
          : 'Up to date';
      return ShadCard(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(LucideIcons.activity, size: 16),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    issue ??
                        (pipeline.retryWorking
                            ? 'Recovering a listing'
                            : 'Pipeline status'),
                    style: theme.textTheme.small.copyWith(
                      color: issue == null
                          ? null
                          : theme.colorScheme.destructive,
                    ),
                  ),
                ),
                ShadButton.ghost(
                  onPressed: () =>
                      pipeline.setRecoveryPaused(!pipeline.retriesPaused),
                  child: Text(
                    pipeline.retriesPaused
                        ? 'Resume recovery'
                        : 'Pause recovery',
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            LayoutBuilder(
              builder: (context, constraints) {
                final columns = constraints.maxWidth >= 800 ? 4 : 2;
                final width =
                    (constraints.maxWidth - (columns - 1) * 12) / columns;
                Widget metric(String title, String value, String detail) =>
                    SizedBox(
                      width: width,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(title, style: theme.textTheme.muted),
                          Text(
                            value,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.small,
                          ),
                          Text(
                            detail,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.muted.copyWith(fontSize: 11),
                          ),
                        ],
                      ),
                    );
                return Wrap(
                  spacing: 12,
                  runSpacing: 10,
                  children: [
                    metric(
                      'Local storage',
                      '${bytes(pipeline.freeBytes)} free',
                      '${bytes(pipeline.cachedBytes)} precached originals',
                    ),
                    metric(
                      'Local backlog',
                      '${pool.pending} images · ${bytes(pipeline.backlogBytes)}',
                      'Oldest local: ${age(pipeline.oldestWaiting)}',
                    ),
                    metric(
                      'Production sync',
                      sync,
                      'Last confirmation: ${age(pipeline.lastConfirmedAt)}',
                    ),
                    metric(
                      'Recovery',
                      '${pipeline.scheduledRetries} retrying · ${pipeline.attention} need attention',
                      pipeline.processingImagesPerMinute == null
                          ? 'Encoding metrics appear after processing'
                          : 'Encoding ${pipeline.processingImagesPerMinute!.toStringAsFixed(1)}/min · ${pipeline.compressionPercent?.toStringAsFixed(0) ?? '—'}% smaller',
                    ),
                  ],
                );
              },
            ),
            if (pool.syncFailed && retryAt == null) ...[
              const SizedBox(height: 8),
              Text(
                pool.syncStatus ?? 'Sync needs attention',
                style: TextStyle(color: theme.colorScheme.destructive),
              ),
            ],
          ],
        ),
      );
    },
  );
}
