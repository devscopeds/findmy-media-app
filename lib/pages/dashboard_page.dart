import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../core/database/repositories/sync_repository.dart';
import '../models/device_info.dart';
import '../models/processing_config.dart';
import '../models/service_state.dart';
import '../services/media_processing_engine.dart';
import '../services/production_media_reader.dart';
import '../theme.dart';

class DashboardPage extends StatelessWidget {
  const DashboardPage({
    super.key,
    required this.snapshot,
    required this.deviceInfo,
    required this.config,
    required this.onStart,
    required this.onPause,
    required this.onStop,
    this.syncState,
    this.mediaTotals,
    this.logs = const [],
  });

  final EngineSnapshot snapshot;
  final DeviceInfo? deviceInfo;
  final ProcessingConfig config;
  final VoidCallback? onStart;
  final VoidCallback? onPause;
  final VoidCallback? onStop;
  final SyncStateSnapshot? syncState;
  final MediaTotals? mediaTotals;
  final List<LogEntry> logs;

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
          _buildKpiRow(context),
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
            label: 'Listings waiting',
            value: value(totals?.waiting),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: _KpiCard(
            icon: LucideIcons.image,
            label: 'Images left',
            value: value(totals?.left),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: _KpiCard(
            icon: LucideIcons.images,
            label: 'Expected images',
            value: value(totals?.total),
          ),
        ),
      ],
    );
  }

  Widget _buildProcessingRow(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    const progress = 0.0;
    const pctText = '0%';
    const jobTitle = 'Select a listing in Media';
    const imageCountText = 'Manual processing';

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
          Row(
            children: [
              SizedBox(
                width: 72,
                height: 72,
                child: CustomPaint(
                  painter: _RingPainter(
                    progress: progress,
                    trackColor: colors.muted,
                    progressColor: FindMyTheme.orange,
                  ),
                  child: Center(
                    child: Text(
                      pctText,
                      style: theme.textTheme.small.copyWith(
                        fontWeight: FontWeight.w700,
                        fontSize: 15,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 20),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      jobTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.p.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 6),
                    SizedBox(
                      width: double.infinity,
                      child: Wrap(
                        alignment: WrapAlignment.spaceBetween,
                        spacing: 12,
                        runSpacing: 4,
                        children: [
                          Text(
                            imageCountText,
                            style: theme.textTheme.small,
                          ),
                          Text(
                            'Elapsed: ${snapshot.formattedElapsed}  |  '
                            'Throughput: ${snapshot.throughputPerMin} img/min',
                            style: theme.textTheme.muted,
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),
                    ShadProgress(value: progress, minHeight: 8),
                  ],
                ),
              ),
            ],
          ),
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
                const _HealthRow(
                  name: 'API',
                  status: 'Healthy',
                  metric: '62 ms',
                ),
                const SizedBox(height: 10),
                const _HealthRow(
                  name: 'Media Storage',
                  status: 'Healthy',
                  metric: '118 ms',
                ),
                const SizedBox(height: 10),
                _HealthRow(
                  name: 'Worker',
                  status: snapshot.status == WorkerStatus.stopped
                      ? 'Stopped'
                      : 'Healthy',
                  metric: switch (snapshot.status) {
                    WorkerStatus.running =>
                      'Running (${snapshot.activeWorkerCount}t)',
                    WorkerStatus.paused => 'Paused',
                    WorkerStatus.stopped => 'Stopped',
                  },
                  isHealthy: snapshot.status != WorkerStatus.stopped,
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

class _RingPainter extends CustomPainter {
  _RingPainter({
    required this.progress,
    required this.trackColor,
    required this.progressColor,
  });

  final double progress;
  final Color trackColor;
  final Color progressColor;

  @override
  void paint(Canvas canvas, Size size) {
    const strokeWidth = 7.0;
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (size.width - strokeWidth) / 2;

    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;

    final progressPaint = Paint()
      ..color = progressColor
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeWidth = strokeWidth;

    canvas.drawCircle(center, radius, trackPaint);
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      -math.pi / 2,
      2 * math.pi * progress,
      false,
      progressPaint,
    );
  }

  @override
  bool shouldRepaint(_RingPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.trackColor != trackColor ||
      oldDelegate.progressColor != progressColor;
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
  final bool isHealthy;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final badgeColor = isHealthy
        ? FindMyTheme.green
        : theme.colorScheme.destructive;

    return Row(
      children: [
        Icon(
          isHealthy ? LucideIcons.circleCheck : LucideIcons.circleX,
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
        Expanded(
          flex: 4,
          child: ShadProgress(value: clamped, minHeight: 8),
        ),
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
