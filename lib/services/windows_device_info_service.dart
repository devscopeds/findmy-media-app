import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';
import '../models/device_info.dart';
import 'device_info_service.dart';

final class _FileTime extends Struct {
  @Uint32()
  external int dwLowDateTime;

  @Uint32()
  external int dwHighDateTime;

  int toUint64() => (dwHighDateTime << 32) | dwLowDateTime;
}

final class _MemoryStatusEx extends Struct {
  @Uint32()
  external int dwLength;

  @Uint32()
  external int dwMemoryLoad;

  @Uint64()
  external int ullTotalPhys;

  @Uint64()
  external int ullAvailPhys;

  @Uint64()
  external int ullTotalPageFile;

  @Uint64()
  external int ullAvailPageFile;

  @Uint64()
  external int ullTotalVirtual;

  @Uint64()
  external int ullAvailVirtual;

  @Uint64()
  external int ullAvailExtendedVirtual;
}

typedef _GetSystemTimesNative = Uint8 Function(
  Pointer<_FileTime> lpIdleTime,
  Pointer<_FileTime> lpKernelTime,
  Pointer<_FileTime> lpUserTime,
);
typedef _GetSystemTimesDart = int Function(
  Pointer<_FileTime> lpIdleTime,
  Pointer<_FileTime> lpKernelTime,
  Pointer<_FileTime> lpUserTime,
);

typedef _GlobalMemoryStatusExNative = Uint8 Function(
  Pointer<_MemoryStatusEx> lpBuffer,
);
typedef _GlobalMemoryStatusExDart = int Function(
  Pointer<_MemoryStatusEx> lpBuffer,
);

/// Windows implementation using Win32 FFI (kernel32.dll) for live metrics
/// and CIM/WMI for static hardware specifications.
class WindowsDeviceInfoService implements DeviceInfoService {
  WindowsDeviceInfoService() {
    if (Platform.isWindows) {
      final kernel32 = DynamicLibrary.open('kernel32.dll');
      _getSystemTimes = kernel32.lookupFunction<_GetSystemTimesNative,
          _GetSystemTimesDart>('GetSystemTimes');
      _globalMemoryStatusEx = kernel32.lookupFunction<
          _GlobalMemoryStatusExNative,
          _GlobalMemoryStatusExDart>('GlobalMemoryStatusEx');
    }
  }

  _GetSystemTimesDart? _getSystemTimes;
  _GlobalMemoryStatusExDart? _globalMemoryStatusEx;

  int? _prevIdle;
  int? _prevKernel;
  int? _prevUser;

  @override
  Future<DeviceInfo> detectHardware() async {
    const script = r'''
$os = Get-CimInstance Win32_OperatingSystem | Select-Object Caption, Version, BuildNumber, OSArchitecture, TotalVisibleMemorySize, FreePhysicalMemory
$cpu = Get-CimInstance Win32_Processor | Select-Object -First 1 Manufacturer, Name, NumberOfCores, NumberOfLogicalProcessors, CurrentClockSpeed, MaxClockSpeed
$gpu = Get-CimInstance Win32_VideoController | Select-Object -First 1 Name
$disk = Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' | Measure-Object -Property Size, FreeSpace -Sum
@{
  os = $os
  cpu = $cpu
  gpu = $gpu
  diskTotal = ($disk | Where-Object { $_.Property -eq 'Size' }).Sum
  diskFree = ($disk | Where-Object { $_.Property -eq 'FreeSpace' }).Sum
} | ConvertTo-Json -Compress
''';

    Map<String, dynamic> data = {};
    try {
      final result = await Process.run(
        'powershell',
        ['-NoProfile', '-NonInteractive', '-Command', script],
      );
      if (result.exitCode == 0 &&
          result.stdout.toString().trim().isNotEmpty) {
        data = jsonDecode(result.stdout.toString().trim())
            as Map<String, dynamic>;
      }
    } catch (_) {
      // Fallback to basic Platform info below if CIM fails.
    }

    final os = (data['os'] as Map<String, dynamic>?) ?? const {};
    final cpu = (data['cpu'] as Map<String, dynamic>?) ?? const {};
    final gpu = (data['gpu'] as Map<String, dynamic>?) ?? const {};

    final live = await sampleLiveMetrics();

    final totalRamKb = (os['TotalVisibleMemorySize'] as num?)?.toInt() ?? 0;
    final freeRamKb = (os['FreePhysicalMemory'] as num?)?.toInt() ?? 0;
    final totalRam =
        live.totalRamBytes > 0 ? live.totalRamBytes : totalRamKb * 1024;
    final availRam =
        live.availableRamBytes > 0 ? live.availableRamBytes : freeRamKb * 1024;

    final logical = (cpu['NumberOfLogicalProcessors'] as num?)?.toInt() ??
        Platform.numberOfProcessors;
    final physical = (cpu['NumberOfCores'] as num?)?.toInt() ?? logical;

    return DeviceInfo(
      osName: (os['Caption'] as String?)?.trim() ?? 'Microsoft Windows',
      osVersion: (os['Version'] as String?)?.trim() ??
          Platform.operatingSystemVersion,
      osBuild: (os['BuildNumber'] as String?)?.trim() ?? 'Unknown',
      osArchitecture: (os['OSArchitecture'] as String?)?.trim() ?? '64-bit',
      cpuManufacturer: (cpu['Manufacturer'] as String?)?.trim() ?? 'Unknown',
      cpuModel: (cpu['Name'] as String?)?.trim() ?? 'Unknown Processor',
      physicalCores: physical,
      logicalProcessors: logical,
      baseClockMhz: (cpu['CurrentClockSpeed'] as num?)?.toInt(),
      maxClockMhz: (cpu['MaxClockSpeed'] as num?)?.toInt(),
      totalRamBytes: totalRam,
      availableRamBytes: availRam,
      gpuName: (gpu['Name'] as String?)?.trim(),
      totalStorageBytes: (data['diskTotal'] as num?)?.toInt() ?? 0,
      availableStorageBytes: (data['diskFree'] as num?)?.toInt() ?? 0,
      cpuUtilizationPercent: live.cpuUtilizationPercent,
      ramUtilizationPercent: live.ramUtilizationPercent,
      detectedAt: DateTime.now(),
    );
  }

  @override
  Future<LiveMetrics> sampleLiveMetrics() async {
    double cpuPercent = 0;
    double ramPercent = 0;
    int totalRam = 0;
    int availRam = 0;

    final getSystemTimes = _getSystemTimes;
    if (getSystemTimes != null) {
      final idlePtr = calloc<_FileTime>();
      final kernelPtr = calloc<_FileTime>();
      final userPtr = calloc<_FileTime>();
      try {
        if (getSystemTimes(idlePtr, kernelPtr, userPtr) != 0) {
          final idle = idlePtr.ref.toUint64();
          final kernel = kernelPtr.ref.toUint64();
          final user = userPtr.ref.toUint64();

          if (_prevIdle != null && _prevKernel != null && _prevUser != null) {
            final dIdle = idle - _prevIdle!;
            final dKernel = kernel - _prevKernel!;
            final dUser = user - _prevUser!;
            final total = dKernel + dUser;
            if (total > 0) {
              cpuPercent = ((total - dIdle) * 100.0 / total).clamp(0.0, 100.0);
            }
          }
          _prevIdle = idle;
          _prevKernel = kernel;
          _prevUser = user;
        }
      } finally {
        calloc.free(idlePtr);
        calloc.free(kernelPtr);
        calloc.free(userPtr);
      }
    }

    final globalMem = _globalMemoryStatusEx;
    if (globalMem != null) {
      final memPtr = calloc<_MemoryStatusEx>();
      try {
        memPtr.ref.dwLength = sizeOf<_MemoryStatusEx>();
        if (globalMem(memPtr) != 0) {
          totalRam = memPtr.ref.ullTotalPhys;
          availRam = memPtr.ref.ullAvailPhys;
          if (totalRam > 0) {
            ramPercent =
                ((totalRam - availRam) * 100.0 / totalRam).clamp(0.0, 100.0);
          } else {
            ramPercent = memPtr.ref.dwMemoryLoad.toDouble().clamp(0.0, 100.0);
          }
        }
      } finally {
        calloc.free(memPtr);
      }
    }

    return LiveMetrics(
      cpuUtilizationPercent: cpuPercent,
      ramUtilizationPercent: ramPercent,
      totalRamBytes: totalRam,
      availableRamBytes: availRam,
    );
  }
}
