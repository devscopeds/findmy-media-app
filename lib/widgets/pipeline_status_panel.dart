import 'package:flutter/widgets.dart';

import 'dart:io';

import 'package:shadcn_ui/shadcn_ui.dart';

import '../services/desktop_pipeline_service.dart';
import '../services/desktop_sync_pool.dart';
import '../models/app_build.dart';
import '../services/production_media_reader.dart';

class PipelineStatusPanel extends StatelessWidget {
  const PipelineStatusPanel({
    super.key,
    required this.pipeline,
    required this.pool,
    this.onOpenRecovery,
  });
  final DesktopPipelineService pipeline;
  final DesktopSyncPool pool;
  final VoidCallback? onOpenRecovery;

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
          : pool.unverified > 0
          ? '${pool.unverified} unverified local images'
          : 'No uploads queued on this device';
      return ShadCard(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Column(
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
                  ],
                ),
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    if (onOpenRecovery != null)
                      ShadButton.ghost(
                        onPressed: onOpenRecovery,
                        child: const Text('View Bucket'),
                      ),
                    if (pipeline.attention > 0)
                      ShadButton.ghost(
                        enabled:
                            !pipeline.retryWorking &&
                            !pipeline.queueingRecovery &&
                            !pipeline.foregroundRunning,
                        onPressed: () => pipeline.retryFailed(),
                        child: const Text('Retry failed'),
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
                      'Storage on this device',
                      '${bytes(pipeline.freeBytes)} free',
                      '${bytes(pipeline.cachedBytes)} precached originals',
                    ),
                    metric(
                      'Local backlog',
                      '${pool.pending} images · ${bytes(pipeline.backlogBytes)}',
                      'Oldest local: ${age(pipeline.oldestWaiting)}',
                    ),
                    metric(
                      'Uploads on this device',
                      sync,
                      '${pipeline.confirmationFromHistory ? 'History receipt' : 'Last local confirmation'}: ${age(pipeline.lastConfirmedAt)}',
                    ),
                    metric(
                      'Recovery',
                      '${pipeline.scheduledImages} images queued · ${pipeline.attentionImages} need attention',
                      pipeline.recoveryStatus,
                    ),
                  ],
                );
              },
            ),
            const SizedBox(height: 8),
            Text(pipeline.recoveryStatus, style: theme.textTheme.muted),
            if (pipeline.diagnosticsWarning != null)
              Text(pipeline.diagnosticsWarning!, style: theme.textTheme.muted),
            if (pipeline.retryWorking && pipeline.activeRecovery != null) ...[
              Text(
                'Listing ${pipeline.activeRecovery!.listingId}: ${pipeline.recoveryStage} · ${pipeline.activeRecovery!.completed}/${pipeline.activeRecovery!.expected} images',
              ),
              ShadProgress(
                value: pipeline.activeRecovery!.expected > 0
                    ? pipeline.activeRecovery!.completed /
                          pipeline.activeRecovery!.expected
                    : null,
              ),
            ],
            Text(
              '${Platform.isMacOS
                  ? 'macOS'
                  : Platform.isWindows
                  ? 'Windows'
                  : Platform.operatingSystem} · App $appVersion · $appRevision · ${ProductionMediaReader.environmentLabel}',
              style: theme.textTheme.muted,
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
