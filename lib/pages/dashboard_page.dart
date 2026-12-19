import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../core/database/repositories/sync_repository.dart';
import '../models/device_info.dart';
import '../models/processing_config.dart';
import '../models/service_state.dart';
import '../services/production_media_reader.dart';
import '../theme.dart';
import 'bucket_page.dart';
import '../services/desktop_pipeline_service.dart';
import '../services/desktop_sync_pool.dart';
import '../widgets/pipeline_status_panel.dart';

class DashboardPage extends StatelessWidget {
  const DashboardPage({
    super.key,
    required this.deviceInfo,
    required this.config,
    this.bucket = const [],
    this.isProcessing = false,
    this.isStopping = false,
    this.syncState,
    this.mediaTotals,
    this.readyToSync = 0,
    this.lastRunner,
    this.logs = const [],
    this.pipeline,
    this.onOpenRecovery,
    this.uploadPool,
  });

  final DeviceInfo? deviceInfo;
  final ProcessingConfig config;
  final List<BucketItem> bucket;
  final bool isProcessing;
  final bool isStopping;
  final SyncStateSnapshot? syncState;
  final MediaTotals? mediaTotals;
  final int readyToSync;
  final DesktopRunnerStats? lastRunner;
  final List<LogEntry> logs;
  final DesktopPipelineService? pipeline;
  final VoidCallback? onOpenRecovery;
  final DesktopSyncPool? uploadPool;

  String _fmtInt(int n) {
    final s = n.toString();
    final buf = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) buf.write(',');
      buf.write(s[i]);
    }
    return buf.toString();
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (pipeline != null) ...[
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Production totals · all devices · ${ProductionMediaReader.environmentLabel}',
                    style: ShadTheme.of(context).textTheme.small,
                  ),
                ),
                ShadButton.ghost(
                  onPressed: () =>
                      pipeline!.refreshProductionTotals(force: true),
                  child: const Text('Refresh totals'),
                ),
              ],
            ),
            Text(
              pipeline!.productionError ??
                  (pipeline!.productionUpdatedAt == null
                      ? 'Waiting for production snapshot'
                      : 'Updated ${pipeline!.productionUpdatedAt!.toLocal().toIso8601String().split('.').first.replaceFirst('T', ' ')} · refreshes every 30s'),
              style: ShadTheme.of(context).textTheme.muted,
            ),
            const SizedBox(height: 8),
          ],
          _buildKpiRow(context),
          if (pipeline != null && uploadPool != null) ...[
            const SizedBox(height: 16),
            PipelineStatusPanel(
              pipeline: pipeline!,
              pool: uploadPool!,
              onOpenRecovery: onOpenRecovery,
            ),
          ],
          const SizedBox(height: 16),
          _buildProcessingRow(context),
          const SizedBox(height: 16),
          _buildBottomRow(context),
        ],
      ),
    );
  }

  Widget _buildKpiRow(BuildContext context) {
    final totals = mediaTotals;
    String value(int? count) => count == null ? '—' : _fmtInt(count);
    return Row(
      children: [
        Expanded(
          child: _KpiCard(
            icon: LucideIcons.layers,
            label: 'Listings remaining',
            value: value(totals?.waiting),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: _KpiCard(
            icon: LucideIcons.image,
            label: 'Images remaining',
            value: value(totals?.left),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: _KpiCard(
            icon: LucideIcons.images,
            label: 'Images ready to sync',
            value: _fmtInt(readyToSync),
          ),
        ),
      ],
    );
  }

  Widget _buildProcessingRow(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    final active = bucket.where((item) => item.isActive).firstOrNull;
    final run = active?.run;
    final expected = run != null && run.expected > 0
        ? run.expected
        : active?.record.expected ?? 0;
    final completed = run?.completed ?? 0;
    final progress = expected > 0
        ? (completed / expected).clamp(0.0, 1.0)
        : null;
    final listingId = active?.record.listingId;
    final title = run?.title ?? active?.record.listingSlug.replaceAll('-', ' ');
    final status = isStopping
        ? 'Stopping after current bucket'
        : isProcessing
        ? (active?.stage ?? run?.status ?? 'Preparing listing')
        : 'Idle';

    return ShadCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                'Processing',
                style: theme.textTheme.large.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const Spacer(),
              ShadBadge.secondary(
                backgroundColor: colors.accent,
                foregroundColor: colors.accentForeground,
                child: Text(
                  '${config.performanceMode.label} • ${config.cpuLimitPercent}% CPU cap',
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Semantics(
            liveRegion: true,
            child: Text(status, style: theme.textTheme.large),
          ),
          const SizedBox(height: 6),
          if (!isProcessing && lastRunner == null)
            Text(
              'Select a listing in Media or click Start.',
              style: theme.textTheme.muted,
            ),
          if (isProcessing) ...[
            if (active != null)
              Text(
                '${title?.isNotEmpty == true ? title : 'Listing'} · $listingId',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            if (expected > 0)
              Text('$completed of $expected images processed on this device'),
            if (run?.error case final error?)
              Text(error, style: TextStyle(color: colors.destructive)),
            const SizedBox(height: 12),
            ShadProgress(
              value: progress,
              minHeight: 8,
              semanticsLabel: 'Current listing processing progress',
            ),
          ],
          if (lastRunner case final stats?) ...[
            if (isProcessing) const SizedBox(height: 12),
            Text(
              'Last run · ${_fmtInt(stats.images)} images · '
              '${stats.elapsed.inMinutes}m ${stats.elapsed.inSeconds % 60}s · '
              '${stats.elapsed.inMilliseconds == 0 ? "—" : (stats.images * 60000 / stats.elapsed.inMilliseconds).toStringAsFixed(1)} images/min'
              ' · ${stats.retries} listings need retry',
              style: theme.textTheme.muted,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildBottomRow(BuildContext context) {
    final theme = ShadTheme.of(context);
    final cpuPct = (deviceInfo?.cpuUtilizationPercent ?? 0) / 100.0;
    final ramPct = (deviceInfo?.ramUtilizationPercent ?? 0) / 100.0;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          flex: 7,
          child: ShadCard(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(LucideIcons.fileText, size: 18),
                    const SizedBox(width: 8),
                    Text(
                      'Recent Activity (Logs)',
                      style: theme.textTheme.large.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const Spacer(),
                    Text('Last 100 events', style: theme.textTheme.muted),
                  ],
                ),
                const SizedBox(height: 14),
                const _LogHeaderRow(),
                const ShadSeparator.horizontal(
                  margin: EdgeInsets.symmetric(vertical: 10),
                ),
                ...logs.take(5).map((entry) => _LogDataRow(entry: entry)),
              ],
            ),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          flex: 4,
          child: ShadCard(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(LucideIcons.activity, size: 18),
                    const SizedBox(width: 8),
                    Text(
                      'System Health',
                      style: theme.textTheme.large.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 14),
                _HealthRow(
                  name: 'API',
                  status: uploadPool?.publisher != null
                      ? 'Signed in'
                      : 'Unknown',
                  metric: 'Publication status above',
                  isHealthy: uploadPool?.publisher != null,
                ),
                const SizedBox(height: 10),
                _HealthRow(
                  name: 'Publication history',
                  status: pipeline?.lastConfirmedAt != null
                      ? 'Recorded'
                      : 'No receipt',
                  metric: 'Last successful receipt',
                  isHealthy: pipeline?.lastConfirmedAt == null ? null : true,
                ),
                const SizedBox(height: 10),
                _HealthRow(
                  name: 'Worker',
                  status: isProcessing ? 'Active' : 'Idle',
                  metric: isStopping
                      ? 'Finishing bucket'
                      : isProcessing
                      ? '${bucket.where((item) => item.isActive).length} active'
                      : 'Waiting for work',
                ),
                const SizedBox(height: 10),
                _HealthRow(
                  name: 'SQLite Sync',
                  status: syncState?.serverStatus ?? 'Connected',
                  metric: '${syncState?.pendingCount ?? 0} pending',
                  isHealthy: syncState?.serverStatus != 'Offline',
                ),
                const ShadSeparator.horizontal(
                  margin: EdgeInsets.symmetric(vertical: 14),
                ),
                _UtilizationBar(label: 'CPU Utilization', percent: cpuPct),
                const SizedBox(height: 12),
                _UtilizationBar(label: 'RAM Utilization', percent: ramPct),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _KpiCard extends StatelessWidget {
  const _KpiCard({
    required this.icon,
    required this.label,
    required this.value,
  });

  final IconData icon;
  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return ShadCard(
      padding: const EdgeInsets.all(16),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: FindMyTheme.orange.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(icon, color: FindMyTheme.orange, size: 22),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.muted,
                ),
                const SizedBox(height: 4),
                Text(
                  value,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.h3.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _LogHeaderRow extends StatelessWidget {
  const _LogHeaderRow();

  @override
  Widget build(BuildContext context) {
    final style = ShadTheme.of(context).textTheme.small
        .copyWith(fontWeight: FontWeight.w600);
    return Row(
      children: [
        SizedBox(width: 145, child: Text('Time', style: style)),
        SizedBox(width: 68, child: Text('Level', style: style)),
        Expanded(child: Text('Event', style: style)),
        SizedBox(
          width: 80,
          child: Text('Job ID', style: style, textAlign: TextAlign.right),
        ),
      ],
    );
  }
}

class _LogDataRow extends StatelessWidget {
  const _LogDataRow({required this.entry});

  final LogEntry entry;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final isWarn = entry.level == LogLevel.warn;
    final isError = entry.level == LogLevel.error;
    final badgeColor = isError
        ? theme.colorScheme.destructive
        : (isWarn ? FindMyTheme.amber : FindMyTheme.green);
    final label = switch (entry.level) {
      LogLevel.info => 'INFO',
      LogLevel.warn => 'WARN',
      LogLevel.error => 'ERROR',
    };

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          SizedBox(
            width: 145,
            child: Text(entry.time, style: theme.textTheme.muted),
          ),
          SizedBox(
            width: 68,
            child: Align(
              alignment: Alignment.centerLeft,
              child: ShadBadge.secondary(
                backgroundColor: badgeColor.withValues(alpha: 0.16),
                foregroundColor: badgeColor,
                child: Text(label),
              ),
            ),
          ),
          Expanded(
            child: Text(
              entry.event,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.small,
            ),
          ),
          SizedBox(
            width: 80,
            child: Text(
              entry.jobId,
              textAlign: TextAlign.right,
              style: theme.textTheme.muted,
            ),
          ),
        ],
      ),
    );
  }
}

class _HealthRow extends StatelessWidget {
  const _HealthRow({
    required this.name,
    required this.status,
    required this.metric,
    this.isHealthy = true,
  });

  final String name;
  final String status;
  final String metric;
  final bool? isHealthy;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final badgeColor = isHealthy == null
        ? theme.colorScheme.mutedForeground
        : isHealthy!
        ? FindMyTheme.green
        : theme.colorScheme.destructive;

    return Row(
      children: [
        Icon(
          isHealthy == null
              ? LucideIcons.info
              : isHealthy!
              ? LucideIcons.circleCheck
              : LucideIcons.circleX,
          size: 16,
          color: badgeColor,
        ),
        const SizedBox(width: 8),
        Expanded(
          flex: 3,
          child: Text(
            name,
            style: theme.textTheme.small.copyWith(fontWeight: FontWeight.w500),
          ),
        ),
        ShadBadge.secondary(
          backgroundColor: badgeColor.withValues(alpha: 0.16),
          foregroundColor: badgeColor,
          child: Text(status),
        ),
        Expanded(
          flex: 2,
          child: Text(
            metric,
            textAlign: TextAlign.right,
            style: theme.textTheme.muted,
          ),
        ),
      ],
    );
  }
}

class _UtilizationBar extends StatelessWidget {
  const _UtilizationBar({required this.label, required this.percent});

  final String label;
  final double percent;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final clamped = percent.clamp(0.0, 1.0);
    return Row(
      children: [
        Expanded(
          flex: 4,
          child: Text(
            label,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.small.copyWith(fontWeight: FontWeight.w500),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(flex: 4, child: ShadProgress(value: clamped, minHeight: 8)),
        const SizedBox(width: 8),
        SizedBox(
          width: 36,
          child: Text(
            '${(clamped * 100).round()}%',
            textAlign: TextAlign.right,
            style: theme.textTheme.small.copyWith(fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
  }
}
