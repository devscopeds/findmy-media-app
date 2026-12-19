import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../models/service_state.dart';
import '../services/desktop_sync_pool.dart';

class SyncHistoryPage extends StatelessWidget {
  const SyncHistoryPage({super.key, required this.uploadPool});

  final DesktopSyncPool uploadPool;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;

    return AnimatedBuilder(
      animation: uploadPool,
      builder: (context, _) {
        final logs = uploadPool.logs;
        return Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Sync History', style: theme.textTheme.h3),
                        const SizedBox(height: 4),
                        Text(
                          'Production upload pool and confirmed sync events',
                          style: theme.textTheme.muted,
                        ),
                      ],
                    ),
                  ),
                  ShadButton.outline(
                    onPressed: uploadPool.refresh,
                    leading: const Icon(LucideIcons.refreshCw, size: 15),
                    child: const Text('Refresh'),
                  ),
                  const SizedBox(width: 8),
                  ShadButton(
                    enabled:
                        uploadPool.canPublish &&
                        !uploadPool.syncing &&
                        !uploadPool.reverting &&
                        uploadPool.pending > 0,
                    onPressed: uploadPool.syncNow,
                    leading: const Icon(LucideIcons.cloudUpload, size: 15),
                    child: Text(uploadPool.syncing ? 'Syncing…' : 'Sync now'),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              ShadCard(
                padding: const EdgeInsets.all(18),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${math.min(uploadPool.pending, uploadPool.batchSize)} / ${uploadPool.batchSize} images in upload pool',
                            style: theme.textTheme.small.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (uploadPool.syncTotal > 0)
                          ShadBadge.secondary(
                            child: Text(
                              '${uploadPool.syncedImages} / ${uploadPool.syncTotal} confirmed',
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    ShadProgress(
                      value: (uploadPool.pending / uploadPool.batchSize).clamp(
                        0.0,
                        1.0,
                      ),
                      minHeight: 6,
                    ),
                    if (uploadPool.syncStatus != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        uploadPool.syncStatus!,
                        style: uploadPool.syncFailed
                            ? TextStyle(color: colors.destructive)
                            : theme.textTheme.small,
                      ),
                      if (uploadPool.syncing || uploadPool.syncTotal > 0) ...[
                        const SizedBox(height: 8),
                        ShadProgress(
                          value:
                              uploadPool.syncing && uploadPool.syncedImages == 0
                              ? null
                              : uploadPool.syncedImages / uploadPool.syncTotal,
                          minHeight: 6,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '${uploadPool.syncedImages} / ${uploadPool.syncTotal} images confirmed by production',
                          style: theme.textTheme.muted,
                        ),
                      ],
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Expanded(
                child: logs.isEmpty
                    ? Center(
                        child: Text(
                          'No sync events recorded yet.',
                          style: theme.textTheme.muted,
                        ),
                      )
                    : ShadCard(
                        padding: EdgeInsets.zero,
                        child: Column(
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 12,
                              ),
                              decoration: BoxDecoration(
                                border: Border(
                                  bottom: BorderSide(color: colors.border),
                                ),
                              ),
                              child: Row(
                                children: [
                                  SizedBox(
                                    width: 155,
                                    child: Text(
                                      'Time',
                                      style: theme.textTheme.small,
                                    ),
                                  ),
                                  SizedBox(
                                    width: 85,
                                    child: Text(
                                      'Level',
                                      style: theme.textTheme.small,
                                    ),
                                  ),
                                  Expanded(
                                    child: Text(
                                      'Event',
                                      style: theme.textTheme.small,
                                    ),
                                  ),
                                  SizedBox(
                                    width: 150,
                                    child: Align(
                                      alignment: Alignment.centerRight,
                                      child: Text(
                                        'Reference',
                                        style: theme.textTheme.small,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Expanded(
                              child: ListView.separated(
                                itemCount: logs.length,
                                separatorBuilder: (_, _) =>
                                    Container(height: 1, color: colors.border),
                                itemBuilder: (context, index) {
                                  final log = logs[index];
                                  return Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 16,
                                      vertical: 10,
                                    ),
                                    child: Row(
                                      children: [
                                        SizedBox(
                                          width: 155,
                                          child: Text(
                                            log.time,
                                            style: theme.textTheme.muted,
                                          ),
                                        ),
                                        SizedBox(
                                          width: 85,
                                          child: Align(
                                            alignment: Alignment.centerLeft,
                                            child: _LevelBadge(
                                              level: log.level,
                                            ),
                                          ),
                                        ),
                                        Expanded(
                                          child: Padding(
                                            padding: const EdgeInsets.only(
                                              right: 12,
                                            ),
                                            child: Text(
                                              log.event,
                                              style: theme.textTheme.small,
                                            ),
                                          ),
                                        ),
                                        SizedBox(
                                          width: 150,
                                          child: Align(
                                            alignment: Alignment.centerRight,
                                            child: Text(
                                              log.jobId.isEmpty
                                                  ? '—'
                                                  : log.jobId,
                                              overflow: TextOverflow.ellipsis,
                                              style: theme.textTheme.muted,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _LevelBadge extends StatelessWidget {
  const _LevelBadge({required this.level});

  final LogLevel level;

  @override
  Widget build(BuildContext context) {
    final (bg, fg, label) = switch (level) {
      LogLevel.info => (
        const Color(0xFF22C55E).withValues(alpha: 0.14),
        const Color(0xFF22C55E),
        'INFO',
      ),
      LogLevel.warn => (
        const Color(0xFFD97706).withValues(alpha: 0.14),
        const Color(0xFFD97706),
        'WARN',
      ),
      LogLevel.error => (
        const Color(0xFFEF4444).withValues(alpha: 0.14),
        const Color(0xFFEF4444),
        'ERROR',
      ),
    };
    return ShadBadge.secondary(
      backgroundColor: bg,
      foregroundColor: fg,
      child: Text(label),
    );
  }
}
