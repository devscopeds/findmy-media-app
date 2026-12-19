import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../models/device_info.dart';
import '../models/processing_config.dart';
import '../theme.dart';

class DevicePage extends StatefulWidget {
  const DevicePage({
    super.key,
    required this.config,
    required this.deviceInfo,
    required this.isRefreshingHardware,
    required this.onRefreshHardware,
    required this.onConfigChanged,
  });

  final ProcessingConfig config;
  final DeviceInfo? deviceInfo;
  final bool isRefreshingHardware;
  final VoidCallback onRefreshHardware;
  final ValueChanged<ProcessingConfig> onConfigChanged;

  @override
  State<DevicePage> createState() => _DevicePageState();
}

class _DevicePageState extends State<DevicePage> {
  late ShadSliderController _cpuSliderController;

  @override
  void initState() {
    super.initState();
    _cpuSliderController = ShadSliderController(
      initialValue: widget.config.cpuLimitPercent.toDouble(),
    );
  }

  @override
  void didUpdateWidget(covariant DevicePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.config.cpuLimitPercent != widget.config.cpuLimitPercent) {
      final target = widget.config.cpuLimitPercent.toDouble();
      if ((_cpuSliderController.value - target).abs() > 0.1) {
        _cpuSliderController.value = target;
      }
    }
  }

  @override
  void dispose() {
    _cpuSliderController.dispose();
    super.dispose();
  }

  void _selectPerformanceMode(PerformanceMode mode) {
    final maxThreads = widget.deviceInfo?.logicalProcessors ?? 1;
    final nextCpu = mode.defaultCpuLimit;
    final nextThreads = mode.recommendedThreads(maxThreads);
    _cpuSliderController.value = nextCpu.toDouble();
    widget.onConfigChanged(
      widget.config.copyWith(
        performanceMode: mode,
        cpuLimitPercent: nextCpu,
        workerThreads: nextThreads,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final maxThreads = widget.deviceInfo?.logicalProcessors ?? 1;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                'Device & Processing',
                style: theme.textTheme.h3.copyWith(fontWeight: FontWeight.w700),
              ),
              const Spacer(),
              ShadBadge.secondary(
                backgroundColor: theme.colorScheme.accent,
                foregroundColor: theme.colorScheme.accentForeground,
                child: Text(
                  'Active: ${widget.config.performanceMode.label} • '
                  '${widget.config.cpuLimitPercent}% CPU • '
                  '${widget.config.workerThreads} Threads',
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            'CPU settings control image encoding, not download speed. A 100% limit does not mean the CPU stays at 100%. Open Bucket to see downloads, encoding and server retry waits.',
            style: theme.textTheme.muted,
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                flex: 11,
                child: _buildProcessingCard(context, maxThreads),
              ),
              const SizedBox(width: 16),
              Expanded(
                flex: 10,
                child: Column(
                  children: [
                    _buildDeviceInfoCard(context),
                    const SizedBox(height: 16),
                    _buildGuideCard(context),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildProcessingCard(BuildContext context, int maxThreads) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;

    return ShadCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(LucideIcons.slidersHorizontal, size: 18),
              const SizedBox(width: 8),
              Text(
                'Processing Configuration',
                style: theme.textTheme.large.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Text(
                'Performance Mode',
                style: theme.textTheme.p.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 6),
              ShadTooltip(
                builder: (_) => const Text(
                  'Select a resource profile or fine-tune CPU limit and threads below.',
                ),
                child: Icon(
                  LucideIcons.info,
                  size: 15,
                  color: colors.mutedForeground,
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'Control CPU and thread usage for media processing',
            style: theme.textTheme.muted,
          ),
          const SizedBox(height: 12),
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < PerformanceMode.values.length; i++) ...[
                  if (i > 0) const SizedBox(width: 10),
                  Expanded(
                    child: _ProfileOptionCard(
                      mode: PerformanceMode.values[i],
                      selected:
                          widget.config.performanceMode ==
                          PerformanceMode.values[i],
                      onTap: () =>
                          _selectPerformanceMode(PerformanceMode.values[i]),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 20),
          Row(
            children: [
              Text(
                'CPU Usage Limit',
                style: theme.textTheme.p.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 6),
              ShadTooltip(
                builder: (_) => const Text(
                  'Throttles background worker duty cycle to stay within this CPU ceiling.',
                ),
                child: Icon(
                  LucideIcons.info,
                  size: 15,
                  color: colors.mutedForeground,
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: ShadSlider(
                  controller: _cpuSliderController,
                  min: 10,
                  max: 100,
                  divisions: 18,
                  onChanged: (value) {
                    widget.onConfigChanged(
                      widget.config.copyWith(
                        cpuLimitPercent: value.round().clamp(10, 100),
                      ),
                    );
                  },
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 44,
                child: Text(
                  '${widget.config.cpuLimitPercent}%',
                  textAlign: TextAlign.right,
                  style: theme.textTheme.p.copyWith(
                    fontWeight: FontWeight.w700,
                    color: FindMyTheme.orange,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Text(
                'Worker Threads',
                style: theme.textTheme.p.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 6),
              ShadTooltip(
                builder: (_) => Text(
                  'Maximum concurrent worker isolates (1 to $maxThreads detected logical processors).',
                ),
                child: Icon(
                  LucideIcons.info,
                  size: 15,
                  color: colors.mutedForeground,
                ),
              ),
              const SizedBox(width: 16),
              ShadIconButton.outline(
                enabled: widget.config.workerThreads > 1,
                icon: const Icon(LucideIcons.minus, size: 16),
                onPressed: () {
                  final next = (widget.config.workerThreads - 1).clamp(
                    1,
                    maxThreads,
                  );
                  widget.onConfigChanged(
                    widget.config.copyWith(workerThreads: next),
                  );
                },
              ),
              Container(
                width: 52,
                height: 36,
                margin: const EdgeInsets.symmetric(horizontal: 6),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: colors.muted,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: colors.border),
                ),
                child: Text(
                  '${widget.config.workerThreads}',
                  style: theme.textTheme.p.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              ShadIconButton.outline(
                enabled: widget.config.workerThreads < maxThreads,
                icon: const Icon(LucideIcons.plus, size: 16),
                onPressed: () {
                  final next = (widget.config.workerThreads + 1).clamp(
                    1,
                    maxThreads,
                  );
                  widget.onConfigChanged(
                    widget.config.copyWith(workerThreads: next),
                  );
                },
              ),
              const SizedBox(width: 12),
              Text('(Max: $maxThreads)', style: theme.textTheme.muted),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildDeviceInfoCard(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    final info = widget.deviceInfo;

    return ShadCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(LucideIcons.monitor, size: 18),
              const SizedBox(width: 8),
              Text(
                'Device Information',
                style: theme.textTheme.large.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const Spacer(),
              ShadButton.outline(
                size: ShadButtonSize.sm,
                enabled: !widget.isRefreshingHardware,
                onPressed: widget.onRefreshHardware,
                leading: const Icon(LucideIcons.refreshCw, size: 14),
                child: Text(
                  widget.isRefreshingHardware ? 'Detecting...' : 'Refresh',
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: colors.accent,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: FindMyTheme.orange.withValues(alpha: 0.35),
              ),
            ),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: FindMyTheme.orange.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Icon(
                    LucideIcons.laptop,
                    size: 22,
                    color: FindMyTheme.orange,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        info == null
                            ? 'Detecting Operating System...'
                            : '${info.osName} (${info.osArchitecture})',
                        style: theme.textTheme.p.copyWith(
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        info == null
                            ? 'Querying native system APIs'
                            : 'Version ${info.osVersion} (Build ${info.osBuild})',
                        style: theme.textTheme.muted,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          _DeviceSpecRow(
            icon: LucideIcons.cpu,
            label: 'CPU',
            value: info == null
                ? 'Detecting...'
                : '${info.cpuManufacturer} • ${info.cpuModel}',
          ),
          _DeviceSpecRow(
            icon: LucideIcons.layers,
            label: 'Cores / Threads',
            value: info == null
                ? 'Detecting...'
                : '${info.physicalCores} Physical Cores / ${info.logicalProcessors} Logical Threads',
          ),
          _DeviceSpecRow(
            icon: LucideIcons.activity,
            label: 'CPU Base / Max',
            value: info?.formattedClock ?? 'Unavailable',
          ),
          _DeviceSpecRow(
            icon: LucideIcons.memoryStick,
            label: 'Memory (RAM)',
            value: info == null
                ? 'Detecting...'
                : '${DeviceInfo.formatBytes(info.totalRamBytes)} '
                      '(${DeviceInfo.formatBytes(info.availableRamBytes)} available)',
          ),
          _DeviceSpecRow(
            icon: LucideIcons.tv,
            label: 'Graphics',
            value: (info?.gpuName?.isNotEmpty ?? false)
                ? info!.gpuName!
                : 'Unavailable',
          ),
          _DeviceSpecRow(
            icon: LucideIcons.hardDrive,
            label: 'Storage',
            value: info == null
                ? 'Detecting...'
                : '${DeviceInfo.formatBytes(info.totalStorageBytes)} '
                      '(${DeviceInfo.formatBytes(info.availableStorageBytes)} free)',
          ),
          const ShadSeparator.horizontal(
            margin: EdgeInsets.symmetric(vertical: 12),
          ),
          _LiveUsageRow(
            label: 'CPU Utilization',
            percent: info?.cpuUtilizationPercent ?? 0,
          ),
          const SizedBox(height: 10),
          _LiveUsageRow(
            label: 'RAM Utilization',
            percent: info?.ramUtilizationPercent ?? 0,
          ),
        ],
      ),
    );
  }

  Widget _buildGuideCard(BuildContext context) {
    final theme = ShadTheme.of(context);
    return ShadCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(LucideIcons.info, size: 18, color: FindMyTheme.orange),
              const SizedBox(width: 8),
              Text(
                'Performance Mode Guide',
                style: theme.textTheme.large.copyWith(
                  fontWeight: FontWeight.w700,
                  color: FindMyTheme.orange,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          for (var i = 0; i < PerformanceMode.values.length; i++) ...[
            if (i > 0)
              const ShadSeparator.horizontal(
                margin: EdgeInsets.symmetric(vertical: 10),
              ),
            _GuideRow(mode: PerformanceMode.values[i]),
          ],
        ],
      ),
    );
  }
}

class _ProfileOptionCard extends StatelessWidget {
  const _ProfileOptionCard({
    required this.mode,
    required this.selected,
    required this.onTap,
  });

  final PerformanceMode mode;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    final icon = switch (mode) {
      PerformanceMode.low => LucideIcons.leaf,
      PerformanceMode.balanced => LucideIcons.zap,
      PerformanceMode.high => LucideIcons.gauge,
    };

    return ShadTooltip(
      builder: (_) => Text(mode.tooltip),
      child: GestureDetector(
        onTap: onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: selected ? colors.accent : colors.background,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: selected ? FindMyTheme.orange : colors.border,
                width: selected ? 1.6 : 1.0,
              ),
            ),
            child: Column(
              children: [
                Align(
                  alignment: Alignment.topRight,
                  child: Icon(
                    selected ? LucideIcons.circleCheck : LucideIcons.circle,
                    size: 16,
                    color: selected
                        ? FindMyTheme.orange
                        : colors.mutedForeground,
                  ),
                ),
                Icon(
                  icon,
                  size: 22,
                  color: selected ? FindMyTheme.orange : colors.mutedForeground,
                ),
                const SizedBox(height: 8),
                Text(
                  mode.label,
                  style: theme.textTheme.p.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  mode.subtitle,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.muted.copyWith(fontSize: 11),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _DeviceSpecRow extends StatelessWidget {
  const _DeviceSpecRow({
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
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        children: [
          Icon(icon, size: 15, color: theme.colorScheme.mutedForeground),
          const SizedBox(width: 8),
          SizedBox(
            width: 120,
            child: Text(label, style: theme.textTheme.muted),
          ),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.right,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.small.copyWith(
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _LiveUsageRow extends StatelessWidget {
  const _LiveUsageRow({required this.label, required this.percent});

  final String label;
  final double percent;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final clamped = percent.clamp(0.0, 100.0);
    return Row(
      children: [
        SizedBox(width: 120, child: Text(label, style: theme.textTheme.small)),
        Expanded(child: ShadProgress(value: clamped / 100.0, minHeight: 8)),
        const SizedBox(width: 10),
        SizedBox(
          width: 44,
          child: Text(
            '${clamped.round()}%',
            textAlign: TextAlign.right,
            style: theme.textTheme.small.copyWith(fontWeight: FontWeight.w600),
          ),
        ),
      ],
    );
  }
}

class _GuideRow extends StatelessWidget {
  const _GuideRow({required this.mode});

  final PerformanceMode mode;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final icon = switch (mode) {
      PerformanceMode.low => LucideIcons.leaf,
      PerformanceMode.balanced => LucideIcons.zap,
      PerformanceMode.high => LucideIcons.gauge,
    };

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 16, color: theme.colorScheme.mutedForeground),
        const SizedBox(width: 10),
        SizedBox(
          width: 80,
          child: Text(
            mode.label,
            style: theme.textTheme.small.copyWith(fontWeight: FontWeight.w600),
          ),
        ),
        Expanded(child: Text(mode.guideText, style: theme.textTheme.muted)),
      ],
    );
  }
}
