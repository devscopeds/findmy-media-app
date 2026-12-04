import 'dart:io';
import '../models/device_info.dart';
import 'macos_device_info_service.dart';
import 'windows_device_info_service.dart';

/// Platform-independent interface for hardware and live resource detection.
abstract class DeviceInfoService {
  /// Queries static OS, CPU, RAM, GPU, and storage specifications.
  Future<DeviceInfo> detectHardware();

  /// Samples live CPU and RAM utilization without re-querying static hardware.
  Future<LiveMetrics> sampleLiveMetrics();

  /// Selects the appropriate native implementation for the current OS.
  factory DeviceInfoService.create() {
    if (Platform.isWindows) {
      return WindowsDeviceInfoService();
    }
    if (Platform.isMacOS) {
      return MacOSDeviceInfoService();
    }
    return FallbackDeviceInfoService();
  }
}

class FallbackDeviceInfoService implements DeviceInfoService {
  @override
  Future<DeviceInfo> detectHardware() async {
    return DeviceInfo(
      osName: Platform.operatingSystem,
      osVersion: Platform.operatingSystemVersion,
      osBuild: 'Unknown',
      osArchitecture: '64-bit',
      cpuManufacturer: 'Unknown',
      cpuModel: 'Unknown Processor',
      physicalCores: Platform.numberOfProcessors,
      logicalProcessors: Platform.numberOfProcessors,
      totalRamBytes: 0,
      availableRamBytes: 0,
      totalStorageBytes: 0,
      availableStorageBytes: 0,
      cpuUtilizationPercent: 0,
      ramUtilizationPercent: 0,
      detectedAt: DateTime.now(),
    );
  }

  @override
  Future<LiveMetrics> sampleLiveMetrics() async {
    return const LiveMetrics(
      cpuUtilizationPercent: 0,
      ramUtilizationPercent: 0,
      totalRamBytes: 0,
      availableRamBytes: 0,
    );
  }
}
