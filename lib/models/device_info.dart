/// Snapshot of detected hardware, OS, and live resource utilization.
class DeviceInfo {
  const DeviceInfo({
    required this.osName,
    required this.osVersion,
    required this.osBuild,
    required this.osArchitecture,
    required this.cpuManufacturer,
    required this.cpuModel,
    required this.physicalCores,
    required this.logicalProcessors,
    this.baseClockMhz,
    this.maxClockMhz,
    required this.totalRamBytes,
    required this.availableRamBytes,
    this.gpuName,
    required this.totalStorageBytes,
    required this.availableStorageBytes,
    required this.cpuUtilizationPercent,
    required this.ramUtilizationPercent,
    required this.detectedAt,
  });

  final String osName;
  final String osVersion;
  final String osBuild;
  final String osArchitecture;
  final String cpuManufacturer;
  final String cpuModel;
  final int physicalCores;
  final int logicalProcessors;
  final int? baseClockMhz;
  final int? maxClockMhz;
  final int totalRamBytes;
  final int availableRamBytes;
  final String? gpuName;
  final int totalStorageBytes;
  final int availableStorageBytes;
  final double cpuUtilizationPercent;
  final double ramUtilizationPercent;
  final DateTime detectedAt;

  DeviceInfo copyWithLive({
    required double cpuUtilizationPercent,
    required double ramUtilizationPercent,
    required int totalRamBytes,
    required int availableRamBytes,
  }) {
    return DeviceInfo(
      osName: osName,
      osVersion: osVersion,
      osBuild: osBuild,
      osArchitecture: osArchitecture,
      cpuManufacturer: cpuManufacturer,
      cpuModel: cpuModel,
      physicalCores: physicalCores,
      logicalProcessors: logicalProcessors,
      baseClockMhz: baseClockMhz,
      maxClockMhz: maxClockMhz,
      totalRamBytes: totalRamBytes > 0 ? totalRamBytes : this.totalRamBytes,
      availableRamBytes:
          availableRamBytes >= 0 ? availableRamBytes : this.availableRamBytes,
      gpuName: gpuName,
      totalStorageBytes: totalStorageBytes,
      availableStorageBytes: availableStorageBytes,
      cpuUtilizationPercent: cpuUtilizationPercent,
      ramUtilizationPercent: ramUtilizationPercent,
      detectedAt: detectedAt,
    );
  }

  static String formatBytes(int bytes) {
    if (bytes <= 0) return 'Unavailable';
    const gb = 1024 * 1024 * 1024;
    const mb = 1024 * 1024;
    if (bytes >= gb) {
      return '${(bytes / gb).toStringAsFixed(1)} GB';
    }
    return '${(bytes / mb).toStringAsFixed(0)} MB';
  }

  String get formattedClock {
    if (baseClockMhz == null && maxClockMhz == null) {
      return 'Unavailable';
    }
    String fmt(int? mhz) =>
        mhz == null || mhz <= 0 ? 'N/A' : '${(mhz / 1000).toStringAsFixed(2)} GHz';
    if (baseClockMhz != null && maxClockMhz != null) {
      return '${fmt(baseClockMhz)} / ${fmt(maxClockMhz)}';
    }
    return fmt(maxClockMhz ?? baseClockMhz);
  }
}

class LiveMetrics {
  const LiveMetrics({
    required this.cpuUtilizationPercent,
    required this.ramUtilizationPercent,
    required this.totalRamBytes,
    required this.availableRamBytes,
  });

  final double cpuUtilizationPercent;
  final double ramUtilizationPercent;
  final int totalRamBytes;
  final int availableRamBytes;
}
