import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../models/processing_config.dart';
import '../theme.dart';
import '../services/production_media_reader.dart';
import '../services/desktop_sync_pool.dart';
import '../services/neon_sync_service.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.config,
    required this.onConfigChanged,
    this.workspacePath,
    this.databasePath,
    this.storageBreakdown = const {},
    this.onRefreshStorage,
    this.uploadPool,
    this.onRevertProcessing,
    this.neonSync,
    this.onConnectNeon,
    this.onSyncNeon,
    this.onDisconnectNeon,
  });

  final ProcessingConfig config;
  final ValueChanged<ProcessingConfig> onConfigChanged;
  final String? workspacePath;
  final String? databasePath;
  final Map<String, int> storageBreakdown;
  final VoidCallback? onRefreshStorage;
  final DesktopSyncPool? uploadPool;
  final VoidCallback? onRevertProcessing;
  final NeonSyncService? neonSync;
  final Future<void> Function(String url)? onConnectNeon;
  final VoidCallback? onSyncNeon;
  final VoidCallback? onDisconnectNeon;

  Future<void> _confirmRevert(BuildContext context) async {
    final confirm = await showShadDialog<bool>(
      context: context,
      builder: (context) => ShadDialog(
        title: const Text('Revert local processing?'),
        description: const Text(
          'Unsynced listings will return to Media. Their local variants and ZIPs will be discarded. Published images will stay in production.',
        ),
        actions: [
          ShadButton.outline(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          ShadButton.destructive(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Revert processing'),
          ),
        ],
      ),
    );
    if (confirm == true && context.mounted) onRevertProcessing?.call();
  }

  Future<void> _showPool(BuildContext context, DesktopSyncPool pool) async {
    final items = await pool.items();
    if (!context.mounted) return;
    await showShadDialog<void>(
      context: context,
      builder: (context) => ShadDialog(
        title: const Text('Upload pool'),
        description: Text(
          '${items.length} locally transformed images in this pool',
        ),
        child: SizedBox(
          width: 660,
          height: 480,
          child: ListView.builder(
            itemCount: items.length,
            itemBuilder: (_, index) {
              final item = items[index];
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(item.title),
                    Text(
                      '${item.mediaId} · ${item.variants.map((file) => file.name).join(', ')}',
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final pool = uploadPool;
    final waiting = pool?.waitingForNextBatch ?? 0;
    final limit = pool?.batchSize ?? DesktopSyncPool.capacity;
    return ListView(
      padding: const EdgeInsets.all(20),
      children: [
        Text(
          'Settings',
          style: theme.textTheme.h3.copyWith(fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 16),
        ShadCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Production sync', style: theme.textTheme.large),
              if (pool != null)
                _BatchSizeSetting(pool: pool, onCloudSync: onSyncNeon),
              const SizedBox(height: 8),
              Text(
                '${math.min(waiting, limit)} / $limit images waiting for the next ZIP',
              ),
              const SizedBox(height: 8),
              ShadProgress(
                value: (waiting / limit).clamp(0.0, 1.0),
                minHeight: 6,
              ),
              if (waiting > limit)
                Text('${waiting - limit} more images waiting locally.'),
              const SizedBox(height: 8),
              Text(
                pool?.canPublish == true
                    ? 'Automatic sync waits for $limit ready images. No timed uploads. Sync now explicitly sends a smaller pool. Failed uploads retry automatically.'
                    : 'Sync now checks whether production accepts a single ZIP.',
                style: theme.textTheme.muted,
              ),
              if ((pool?.unverified ?? 0) > 0) ...[
                const SizedBox(height: 8),
                Text(
                  '${pool!.unverified} older images need reprocessing before they can sync.',
                ),
              ],
              if (pool?.syncStatus != null) ...[
                const SizedBox(height: 16),
                Semantics(
                  liveRegion: true,
                  child: Text(
                    pool!.syncStatus!,
                    style: pool.syncFailed
                        ? TextStyle(color: theme.colorScheme.destructive)
                        : null,
                  ),
                ),
                if (pool.syncing || pool.syncTotal > 0) ...[
                  const SizedBox(height: 8),
                  ShadProgress(
                    value: pool.syncing && pool.syncedImages == 0
                        ? null
                        : pool.syncedImages / pool.syncTotal,
                    minHeight: 8,
                    semanticsLabel: 'Production sync progress',
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${pool.syncedImages} / ${pool.syncTotal} images confirmed by production',
                    style: theme.textTheme.muted,
                  ),
                ],
              ],
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ShadButton(
                    enabled:
                        pool?.syncing == false &&
                        pool?.reverting == false &&
                        (pool?.pending ?? 0) > 0,
                    onPressed: pool?.syncNow,
                    child: Text(
                      pool?.syncing == true ? 'Syncing…' : 'Sync now',
                    ),
                  ),
                  ShadButton.outline(
                    onPressed:
                        onRevertProcessing != null &&
                            pool?.syncing == false &&
                            pool?.reverting == false &&
                            ((pool?.pending ?? 0) + (pool?.unverified ?? 0)) > 0
                        ? () => _confirmRevert(context)
                        : null,
                    child: const Text('Revert processing'),
                  ),
                  ShadButton.outline(
                    onPressed: waiting > 0
                        ? () => _showPool(context, pool!)
                        : null,
                    child: const Text('View pool'),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        ShadCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(LucideIcons.settings, size: 18),
                  const SizedBox(width: 8),
                  Text(
                    'General',
                    style: theme.textTheme.large.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Dark Mode',
                          style: theme.textTheme.p.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Switch between Light and Charcoal Dark theme',
                          style: theme.textTheme.muted,
                        ),
                      ],
                    ),
                  ),
                  ShadSwitch(
                    value: config.isDarkMode,
                    onChanged: (v) =>
                        onConfigChanged(config.copyWith(isDarkMode: v)),
                  ),
                ],
              ),
              const ShadSeparator.horizontal(
                margin: EdgeInsets.symmetric(vertical: 14),
              ),
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Environment',
                          style: theme.textTheme.p.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          'Active Findmy Media Service target',
                          style: theme.textTheme.muted,
                        ),
                      ],
                    ),
                  ),
                  ShadBadge.secondary(
                    child: Text(ProductionMediaReader.environmentLabel),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (workspacePath != null) ...[
          const SizedBox(height: 16),
          ShadCard(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(LucideIcons.database, size: 18),
                    const SizedBox(width: 8),
                    Text(
                      'Local Workspace & SQLite',
                      style: theme.textTheme.large.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const Spacer(),
                    if (onRefreshStorage != null)
                      ShadButton.outline(
                        size: ShadButtonSize.sm,
                        onPressed: onRefreshStorage,
                        leading: const Icon(LucideIcons.refreshCw, size: 14),
                        child: const Text('Refresh'),
                      ),
                  ],
                ),
                const SizedBox(height: 14),
                _StorageRow(
                  icon: LucideIcons.folder,
                  label: 'Workspace',
                  value: workspacePath ?? '',
                ),
                const SizedBox(height: 8),
                _StorageRow(
                  icon: LucideIcons.hardDrive,
                  label: 'SQLite DB',
                  value: databasePath ?? '',
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          _buildStorageChartsRow(context),
        ],
        if (neonSync != null) ...[
          const SizedBox(height: 16),
          _NeonDbCard(
            neonSync: neonSync!,
            onConnect: onConnectNeon,
            onSyncNow: onSyncNeon,
            onDisconnect: onDisconnectNeon,
          ),
        ],
      ],
    );
  }

  Widget _buildStorageChartsRow(BuildContext context) {
    final originalsBytes = storageBreakdown['cache'] ?? 0;
    final processedBytes = storageBreakdown['processed'] ?? 0;
    final uploadsBytes = storageBreakdown['uploads'] ?? 0;
    final dataBytes = storageBreakdown['data'] ?? 0;
    final tempBytes = storageBreakdown['temp'] ?? 0;
    final totalBytes =
        originalsBytes + processedBytes + uploadsBytes + dataBytes + tempBytes;

    final originalsRatio = totalBytes > 0 ? originalsBytes / totalBytes : 0.0;
    final transformedBytes = processedBytes + uploadsBytes;
    final transformedRatio = totalBytes > 0
        ? transformedBytes / totalBytes
        : 0.0;

    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: _StorageRingCard(
              title: 'Originals Storage',
              subtitle: 'cache/originals/',
              bytes: originalsBytes,
              ratio: originalsRatio,
              ringColor: FindMyTheme.orange,
              details: [
                ('Originals Cache', _fmtBytes(originalsBytes)),
                ('Temp Scratch', _fmtBytes(tempBytes)),
                ('SQLite History', _fmtBytes(dataBytes)),
              ],
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: _StorageRingCard(
              title: 'Transformed Storage',
              subtitle: 'processed/ & uploads/',
              bytes: transformedBytes,
              ratio: transformedRatio,
              ringColor: FindMyTheme.greenBright,
              details: [
                ('Processed Variants', _fmtBytes(processedBytes)),
                ('Upload ZIPs', _fmtBytes(uploadsBytes)),
                ('Total Workspace', _fmtBytes(totalBytes)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  static String _fmtBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const gb = 1024 * 1024 * 1024;
    const mb = 1024 * 1024;
    const kb = 1024;
    if (bytes >= gb) return '${(bytes / gb).toStringAsFixed(2)} GB';
    if (bytes >= mb) return '${(bytes / mb).toStringAsFixed(1)} MB';
    if (bytes >= kb) return '${(bytes / kb).toStringAsFixed(1)} KB';
    return '$bytes B';
  }
}

class _StorageRingCard extends StatelessWidget {
  const _StorageRingCard({
    required this.title,
    required this.subtitle,
    required this.bytes,
    required this.ratio,
    required this.ringColor,
    required this.details,
  });

  final String title;
  final String subtitle;
  final int bytes;
  final double ratio;
  final Color ringColor;
  final List<(String, String)> details;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    final pct = (ratio.clamp(0.0, 1.0) * 100).round();

    return ShadCard(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.large.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  subtitle,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.muted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              SizedBox(
                width: 88,
                height: 88,
                child: CustomPaint(
                  painter: _StorageDonutPainter(
                    progress: ratio.clamp(0.0, 1.0),
                    trackColor: colors.muted,
                    progressColor: ringColor,
                  ),
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          '$pct%',
                          style: theme.textTheme.p.copyWith(
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          SettingsPage._fmtBytes(bytes),
                          style: theme.textTheme.muted.copyWith(fontSize: 10),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 20),
              Expanded(
                child: Column(
                  children: [
                    for (var i = 0; i < details.length; i++) ...[
                      if (i > 0) const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              details[i].$1,
                              style: theme.textTheme.muted,
                            ),
                          ),
                          Text(
                            details[i].$2,
                            style: theme.textTheme.small.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _StorageDonutPainter extends CustomPainter {
  _StorageDonutPainter({
    required this.progress,
    required this.trackColor,
    required this.progressColor,
  });

  final double progress;
  final Color trackColor;
  final Color progressColor;

  @override
  void paint(Canvas canvas, Size size) {
    const strokeWidth = 9.0;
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
    if (progress > 0) {
      canvas.drawArc(
        Rect.fromCircle(center: center, radius: radius),
        -math.pi / 2,
        2 * math.pi * progress,
        false,
        progressPaint,
      );
    }
  }

  @override
  bool shouldRepaint(_StorageDonutPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.trackColor != trackColor ||
      oldDelegate.progressColor != progressColor;
}

class _StorageRow extends StatelessWidget {
  const _StorageRow({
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
    return Row(
      children: [
        Icon(icon, size: 15, color: theme.colorScheme.mutedForeground),
        const SizedBox(width: 8),
        SizedBox(width: 100, child: Text(label, style: theme.textTheme.muted)),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.right,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.small.copyWith(fontWeight: FontWeight.w500),
          ),
        ),
      ],
    );
  }
}

class _NeonDbCard extends StatefulWidget {
  const _NeonDbCard({
    required this.neonSync,
    this.onConnect,
    this.onSyncNow,
    this.onDisconnect,
  });

  final NeonSyncService neonSync;
  final Future<void> Function(String url)? onConnect;
  final VoidCallback? onSyncNow;
  final VoidCallback? onDisconnect;

  @override
  State<_NeonDbCard> createState() => _NeonDbCardState();
}

class _NeonDbCardState extends State<_NeonDbCard> {
  final _urlController = TextEditingController();
  bool _obscure = true;

  @override
  void dispose() {
    _urlController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    return AnimatedBuilder(
      animation: widget.neonSync,
      builder: (context, _) {
        final neon = widget.neonSync;
        final badgeBg = neon.connected
            ? const Color(0xFF22C55E).withValues(alpha: 0.14)
            : (neon.error != null
                  ? colors.destructive.withValues(alpha: 0.14)
                  : colors.secondary);
        final badgeFg = neon.connected
            ? const Color(0xFF22C55E)
            : (neon.error != null
                  ? colors.destructive
                  : colors.secondaryForeground);
        final badgeLabel = neon.syncing
            ? 'Syncing…'
            : neon.connected
            ? 'Connected'
            : neon.reconnecting
            ? 'Reconnecting…'
            : 'Not connected';

        return ShadCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Icon(LucideIcons.database, size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Neon Cloud Database',
                      style: theme.textTheme.large.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  ShadBadge.secondary(
                    backgroundColor: badgeBg,
                    foregroundColor: badgeFg,
                    child: Text(badgeLabel),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                'Optional cloud checkpoint sync. Processing and production uploads work with local SQLite and API sign-in.',
                style: theme.textTheme.muted,
              ),
              if (neon.maskedUrl != null) ...[
                const SizedBox(height: 8),
                Text(
                  'Active URL: ${neon.maskedUrl}',
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.small,
                ),
              ],
              const SizedBox(height: 12),
              ShadInput(
                controller: _urlController,
                enabled: !neon.syncing,
                obscureText: _obscure,
                onChanged: (_) => setState(() {}),
                placeholder: const Text(
                  'postgresql://user:password@host/neondb?sslmode=require',
                ),
                trailing: ShadIconButton.ghost(
                  icon: Icon(
                    _obscure ? LucideIcons.eye : LucideIcons.eyeOff,
                    size: 16,
                  ),
                  onPressed: () => setState(() => _obscure = !_obscure),
                ),
              ),
              if (neon.error != null) ...[
                const SizedBox(height: 8),
                Text(neon.error!, style: TextStyle(color: colors.destructive)),
              ] else if (neon.statusMessage != null) ...[
                const SizedBox(height: 8),
                Text(neon.statusMessage!, style: theme.textTheme.muted),
              ],
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  ShadButton(
                    enabled:
                        !neon.syncing && _urlController.text.trim().isNotEmpty,
                    onPressed: () async {
                      final url = _urlController.text.trim();
                      if (url.isEmpty) return;
                      await widget.onConnect?.call(url);
                    },
                    child: const Text('Connect & Save'),
                  ),
                  if (neon.configured) ...[
                    ShadButton.outline(
                      enabled: !neon.syncing,
                      onPressed: widget.onSyncNow,
                      child: const Text('Sync DB now'),
                    ),
                    ShadButton.ghost(
                      enabled: !neon.syncing,
                      onPressed: widget.onDisconnect,
                      child: const Text('Disconnect'),
                    ),
                  ],
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}

class _BatchSizeSetting extends StatefulWidget {
  const _BatchSizeSetting({required this.pool, this.onCloudSync});
  final DesktopSyncPool pool;
  final VoidCallback? onCloudSync;
  @override
  State<_BatchSizeSetting> createState() => _BatchSizeSettingState();
}

class _BatchSizeSettingState extends State<_BatchSizeSetting> {
  late final TextEditingController _controller;
  bool _saving = false;
  bool _dirty = false;
  String? _message;
  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: '${widget.pool.batchSize}');
  }

  @override
  void didUpdateWidget(covariant _BatchSizeSetting oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_dirty && !_saving) _controller.text = '${widget.pool.batchSize}';
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final size = int.tryParse(_controller.text.trim());
    if (size == null || size < 1 || size > DesktopSyncPool.capacity) {
      setState(() => _message = 'Enter a whole number from 1 to 500 images.');
      return;
    }
    setState(() {
      _saving = true;
      _message = null;
    });
    try {
      await widget.pool.setBatchSize(size);
      if (!mounted) return;
      setState(() {
        _dirty = false;
        _message = 'Saved $size images per ZIP in the local database.';
      });
      widget.onCloudSync?.call();
    } catch (_) {
      if (mounted) {
        setState(
          () => _message =
              'Could not save the limit. The previous value remains active.',
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('Images per production ZIP (1–500)'),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            SizedBox(
              width: 180,
              child: ShadInput(
                controller: _controller,
                keyboardType: TextInputType.number,
                enabled: !_saving,
                onChanged: (_) => _dirty = true,
              ),
            ),
            ShadButton.outline(
              enabled: !_saving,
              onPressed: _save,
              child: Text(_saving ? 'Saving…' : 'Save sync limit'),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(
          _message ?? 'Counts source images, not listings or output variants. Shared through Neon when connected.',
          style: ShadTheme.of(context).textTheme.muted,
        ),
      ],
    ),
  );
}
