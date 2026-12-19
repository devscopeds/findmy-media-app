import 'dart:math' as math;

enum PerformanceMode {
  low(
    label: 'Low',
    subtitle: 'Minimal resource usage\n(Background)',
    guideText: 'Uses ~25% CPU and fewer threads. Best when you are actively working on the computer.',
    tooltip: 'Uses fewer resources. Best when the operator is working on the computer.',
    defaultCpuLimit: 25,
  ),
  balanced(
    label: 'Balanced',
    subtitle: 'Recommended\n(Best overall)',
    guideText: 'Uses ~50–80% CPU with multiple threads. Recommended for normal daily processing.',
    tooltip:
        'Uses moderate CPU resources. Recommended for normal daily processing.',
    defaultCpuLimit: 75,
  ),
  high(
    label: 'High',
    subtitle: 'Use maximum system\nresources (Fastest)',
    guideText: 'Uses up to 100% CPU and all available threads. Best when the PC is dedicated to media processing.',
    tooltip: 'Uses maximum available processing capacity. Best when the PC is dedicated to media processing.',
    defaultCpuLimit: 100,
  );

  const PerformanceMode({
    required this.label,
    required this.subtitle,
    required this.guideText,
    required this.tooltip,
    required this.defaultCpuLimit,
  });

  final String label;
  final String subtitle;
  final String guideText;
  final String tooltip;
  final int defaultCpuLimit;

  int recommendedThreads(int maxLogicalProcessors) {
    final maxT = math.max(1, maxLogicalProcessors);
    return switch (this) {
      PerformanceMode.low => math.max(1, (maxT * 0.25).floor()),
      PerformanceMode.balanced => math.max(1, (maxT * 0.65).round()),
      PerformanceMode.high => maxT,
    };
  }
}

class ConfigValidationResult {
  const ConfigValidationResult({
    required this.config,
    required this.wasAdjusted,
    this.adjustmentMessage,
  });

  final ProcessingConfig config;
  final bool wasAdjusted;
  final String? adjustmentMessage;
}

class ProcessingConfig {
  const ProcessingConfig({
    required this.performanceMode,
    required this.cpuLimitPercent,
    required this.workerThreads,
    required this.isDarkMode,
  });

  factory ProcessingConfig.defaults(int logicalProcessors) {
    final maxT = math.max(1, logicalProcessors);
    return ProcessingConfig(
      performanceMode: PerformanceMode.balanced,
      cpuLimitPercent: PerformanceMode.balanced.defaultCpuLimit,
      workerThreads: PerformanceMode.balanced.recommendedThreads(maxT),
      isDarkMode: false,
    );
  }

  final PerformanceMode performanceMode;
  final int cpuLimitPercent;
  final int workerThreads;
  final bool isDarkMode;

  // Overlap native encoding and paced downloads without buffering a whole batch.
  int get imageConcurrency =>
      performanceMode == PerformanceMode.high &&
          workerThreads >= 2 &&
          cpuLimitPercent >= 75
      ? 2
      : 1;

  ProcessingConfig copyWith({
    PerformanceMode? performanceMode,
    int? cpuLimitPercent,
    int? workerThreads,
    bool? isDarkMode,
  }) {
    return ProcessingConfig(
      performanceMode: performanceMode ?? this.performanceMode,
      cpuLimitPercent: cpuLimitPercent ?? this.cpuLimitPercent,
      workerThreads: workerThreads ?? this.workerThreads,
      isDarkMode: isDarkMode ?? this.isDarkMode,
    );
  }

  /// Validates saved settings against detected logical processor count.
  /// Never alters the user's selected [performanceMode].
  ConfigValidationResult validate(int maxLogicalProcessors) {
    final safeMax = math.max(1, maxLogicalProcessors);
    final clampedCpu = cpuLimitPercent.clamp(10, 100);
    final clampedThreads = workerThreads.clamp(1, safeMax);

    final reasons = <String>[];
    if (clampedThreads != workerThreads) {
      reasons.add(
        'Worker threads adjusted from $workerThreads to $clampedThreads (detected max: $safeMax).',
      );
    }
    if (clampedCpu != cpuLimitPercent) {
      reasons.add('CPU limit adjusted to $clampedCpu%.');
    }

    return ConfigValidationResult(
      config: copyWith(
        cpuLimitPercent: clampedCpu,
        workerThreads: clampedThreads,
      ),
      wasAdjusted: reasons.isNotEmpty,
      adjustmentMessage: reasons.isEmpty ? null : reasons.join(' '),
    );
  }

  Map<String, dynamic> toJson() => {
    'performanceMode': performanceMode.name,
    'cpuLimitPercent': cpuLimitPercent,
    'workerThreads': workerThreads,
    'isDarkMode': isDarkMode,
  };

  factory ProcessingConfig.fromJson(
    Map<String, dynamic> json,
    int logicalProcessors,
  ) {
    final modeName = json['performanceMode'] as String?;
    final mode = PerformanceMode.values.firstWhere(
      (m) => m.name == modeName,
      orElse: () => PerformanceMode.balanced,
    );
    final defaults = ProcessingConfig.defaults(logicalProcessors);
    return ProcessingConfig(
      performanceMode: mode,
      cpuLimitPercent:
          (json['cpuLimitPercent'] as num?)?.toInt() ??
          defaults.cpuLimitPercent,
      workerThreads:
          (json['workerThreads'] as num?)?.toInt() ?? defaults.workerThreads,
      isDarkMode: (json['isDarkMode'] as bool?) ?? defaults.isDarkMode,
    );
  }
}
