import 'dart:convert';
import 'dart:io';
import '../models/device_info.dart';
import 'device_info_service.dart';

/// macOS implementation using native sysctl, sw_vers, system_profiler,
/// vm_stat, df, and top APIs.
class MacOSDeviceInfoService implements DeviceInfoService {
  Future<String?> _run(String executable, List<String> args) async {
    try {
      final res = await Process.run(executable, args);
      if (res.exitCode == 0) {
        final out = res.stdout.toString().trim();
        return out.isEmpty ? null : out;
      }
    } catch (_) {}
    return null;
  }

  @override
  Future<DeviceInfo> detectHardware() async {
    final osName = await _run('sw_vers', ['-productName']) ?? 'macOS';
    final osVersion = await _run('sw_vers', ['-productVersion']) ?? 'Unknown';
    final osBuild = await _run('sw_vers', ['-buildVersion']) ?? 'Unknown';
    final archRaw = await _run('uname', ['-m']) ?? 'x86_64';
    final arch = archRaw == 'arm64'
        ? '64-bit (Apple Silicon)'
        : '64-bit ($archRaw)';

    final cpuModel =
        await _run('sysctl', ['-n', 'machdep.cpu.brand_string']) ??
            (archRaw == 'arm64' ? 'Apple Silicon' : 'Unknown Processor');
    final manufacturer = cpuModel.toLowerCase().contains('apple')
        ? 'Apple'
        : (cpuModel.toLowerCase().contains('intel') ? 'Intel' : 'Unknown');

    final physical = int.tryParse(
          await _run('sysctl', ['-n', 'hw.physicalcpu']) ?? '',
        ) ??
        Platform.numberOfProcessors;
    final logical = int.tryParse(
          await _run('sysctl', ['-n', 'hw.logicalcpu']) ?? '',
        ) ??
        Platform.numberOfProcessors;

    final baseHz = int.tryParse(
      await _run('sysctl', ['-n', 'hw.cpufrequency']) ?? '',
    );
    final maxHz = int.tryParse(
      await _run('sysctl', ['-n', 'hw.cpufrequency_max']) ?? '',
    );

    final memBytes = int.tryParse(
          await _run('sysctl', ['-n', 'hw.memsize']) ?? '',
        ) ??
        0;

    String? gpuName;
    final gpuJson = await _run('system_profiler', ['SPDisplaysDataType', '-json']);
    if (gpuJson != null) {
      try {
        final decoded = jsonDecode(gpuJson) as Map<String, dynamic>;
        final displays = decoded['SPDisplaysDataType'] as List<dynamic>?;
        if (displays != null && displays.isNotEmpty) {
          final first = displays.first as Map<String, dynamic>;
          gpuName = first['sppci_model'] as String?;
        }
      } catch (_) {}
    }

    int diskTotal = 0;
    int diskAvail = 0;
    final dfOut = await _run('df', ['-k', '/']);
    if (dfOut != null) {
      final lines = dfOut.split('\n');
      if (lines.length >= 2) {
        final cols = lines[1].trim().split(RegExp(r'\s+'));
        if (cols.length >= 4) {
          diskTotal = (int.tryParse(cols[1]) ?? 0) * 1024;
          diskAvail = (int.tryParse(cols[3]) ?? 0) * 1024;
        }
      }
    }

    final live = await sampleLiveMetrics();

    return DeviceInfo(
      osName: osName,
      osVersion: osVersion,
      osBuild: osBuild,
      osArchitecture: arch,
      cpuManufacturer: manufacturer,
      cpuModel: cpuModel,
      physicalCores: physical,
      logicalProcessors: logical,
      baseClockMhz: baseHz != null ? (baseHz ~/ 1000000) : null,
      maxClockMhz: maxHz != null ? (maxHz ~/ 1000000) : null,
      totalRamBytes: memBytes,
      availableRamBytes: live.availableRamBytes,
      gpuName: gpuName,
      totalStorageBytes: diskTotal,
      availableStorageBytes: diskAvail,
      cpuUtilizationPercent: live.cpuUtilizationPercent,
      ramUtilizationPercent: live.ramUtilizationPercent,
      detectedAt: DateTime.now(),
    );
  }

  @override
  Future<LiveMetrics> sampleLiveMetrics() async {
    double cpuPercent = 0;
    double ramPercent = 0;
    final totalRam = int.tryParse(
          await _run('sysctl', ['-n', 'hw.memsize']) ?? '',
        ) ??
        0;
    int availRam = 0;

    final vmOut = await _run('vm_stat', []);
    if (vmOut != null && totalRam > 0) {
      final pageMatch = RegExp(r'page size of (\d+) bytes').firstMatch(vmOut);
      final pageSize = int.tryParse(pageMatch?.group(1) ?? '') ?? 4096;

      int parsePages(String key) {
        final m = RegExp('$key:\\s+(\\d+)\\.').firstMatch(vmOut);
        return int.tryParse(m?.group(1) ?? '') ?? 0;
      }

      final freePages =
          parsePages('Pages free') + parsePages('Pages inactive');
      availRam = freePages * pageSize;
      ramPercent =
          ((totalRam - availRam) * 100.0 / totalRam).clamp(0.0, 100.0);
    }

    final topOut = await _run('top', ['-l', '1', '-n', '0']);
    if (topOut != null) {
      final cpuMatch = RegExp(
        r'CPU usage:\s+([\d.]+)% user,\s+([\d.]+)% sys',
      ).firstMatch(topOut);
      if (cpuMatch != null) {
        final user = double.tryParse(cpuMatch.group(1) ?? '') ?? 0;
        final sys = double.tryParse(cpuMatch.group(2) ?? '') ?? 0;
        cpuPercent = (user + sys).clamp(0.0, 100.0);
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
