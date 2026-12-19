import 'dart:io';

import 'package:material_ui/material_ui.dart' show CircularProgressIndicator;
import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../services/desktop_image_runs.dart';
import '../services/production_media_reader.dart';
import '../services/desktop_pipeline_service.dart';
import '../models/recovery_entry.dart';

class BucketItem {
  const BucketItem({
    required this.feed,
    required this.record,
    this.run,
    this.isActive = false,
    this.stage,
    this.isRecovery = false,
  });

  final MediaFeed feed;
  final MediaReportRecord record;
  final DesktopImageRun? run;
  final bool isActive;
  final String? stage;
  final bool isRecovery;
}

class BucketPage extends StatefulWidget {
  const BucketPage({
    super.key,
    required this.items,
    this.isProcessing = false,
    this.isStopping = false,
    this.pipeline,
  });

  final List<BucketItem> items;
  final bool isProcessing;
  final bool isStopping;
  final DesktopPipelineService? pipeline;

  @override
  State<BucketPage> createState() => _BucketPageState();
}

class _BucketPageState extends State<BucketPage> {
  bool _showFailures = false;
  List<BucketItem> get items => widget.items
      .where(
        (item) =>
            item.isActive ||
            !const [
              'Retry needed',
              'Waiting',
              'Skipped images',
              'Published elsewhere',
              'No images',
            ].contains(item.run?.status),
      )
      .toList();
  bool get isStopping => widget.isStopping;
  DesktopPipelineService? get pipeline => widget.pipeline;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    final imageCount = items.fold<int>(
      0,
      (total, item) =>
          total +
          ((item.run?.expected ?? 0) > 0
              ? item.run!.expected
              : item.record.bucketImageCount),
    );
    final activeImages = items
        .where((item) => item.isActive)
        .fold<int>(
          0,
          (n, i) =>
              n +
              (((i.run?.expected ?? 0) > 0
                          ? i.run!.expected
                          : i.record.bucketImageCount) -
                      (i.run?.completed ?? 0))
                  .clamp(0, 5),
        );
    final retries =
        pipeline?.recovery
            .where(
              (e) => !items.any(
                (i) =>
                    i.isActive &&
                    DesktopImageRuns.keyFor(i.feed, i.record) == e.run.key,
              ),
            )
            .toList() ??
        <RecoveryEntry>[];
    int remainingFor(RecoveryEntry entry) =>
        ((entry.run.expected > 0
                    ? entry.run.expected
                    : entry.candidate?.record.bucketImageCount ?? 0) -
                entry.run.completed)
            .clamp(0, 5);
    final scheduledImages = retries
        .where((e) => e.nextAttemptAt != null)
        .fold<int>(0, (n, e) => n + remainingFor(e));
    final attentionImages = retries
        .where((e) => e.nextAttemptAt == null)
        .fold<int>(0, (n, e) => n + remainingFor(e));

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
                    Text('Bucket', style: theme.textTheme.h3),
                    const SizedBox(height: 4),
                    Text(
                      items.isEmpty
                          ? 'No images in the processing bucket'
                          : isStopping
                          ? 'Finishing current bucket · $imageCount / 20 images'
                          : '$activeImages images processing · $imageCount images in bucket',
                      style: theme.textTheme.muted,
                    ),
                  ],
                ),
              ),
              ShadBadge.secondary(child: Text('$imageCount images')),
            ],
          ),
          const SizedBox(height: 16),
          ShadTabs<String>(
            scrollable: true,
            value: _showFailures ? 'failed' : 'current',
            onChanged: (tab) => setState(() => _showFailures = tab == 'failed'),
            tabs: [
              ShadTab(
                value: 'current',
                child: Text('Current bucket ($imageCount)'),
              ),
              ShadTab(
                value: 'failed',
                child: Text(
                  'Failed / retries (${scheduledImages + attentionImages})',
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          if (!_showFailures && pipeline?.blockedReason != null) ...[
            Text(
              pipeline!.blockedReason!,
              style: TextStyle(color: colors.destructive),
            ),
            ShadButton.ghost(
              onPressed: () => pipeline!.refresh(force: true),
              child: const Text('Recheck storage'),
            ),
          ],
          if (!_showFailures && pipeline?.diagnosticsWarning != null)
            Text(pipeline!.diagnosticsWarning!, style: theme.textTheme.muted),
          if (pipeline case final service? when _showFailures) ...[
            Text(service.recoveryStatus, style: theme.textTheme.small),
            Text(
              '$scheduledImages images queued for retry · $attentionImages images need attention',
              style: theme.textTheme.muted,
            ),
            if (service.unknownImageSources > 0)
              Text(
                '${service.unknownImageSources} sources still need their current image count checked.',
              ),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                ShadButton.outline(
                  enabled:
                      !service.retryWorking &&
                      !service.queueingRecovery &&
                      !service.foregroundRunning &&
                      service.attention > 0,
                  onPressed: () => service.retryFailed(),
                  child: const Text('Retry failed images'),
                ),
                ShadButton.ghost(
                  onPressed: () =>
                      service.setRecoveryPaused(!service.retriesPaused),
                  child: Text(
                    service.retriesPaused ? 'Resume retries' : 'Pause retries',
                  ),
                ),
              ],
            ),
            if (service.lastRecoveryResult != null)
              Text(service.lastRecoveryResult!),
            if (service.lastIssue != null)
              Text(
                service.lastIssue!,
                style: TextStyle(color: colors.destructive),
              ),
            const SizedBox(height: 12),
          ],
          Expanded(
            child: (_showFailures ? retries.isEmpty : items.isEmpty)
                ? Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 420),
                      child: ShadCard(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              LucideIcons.layers,
                              size: 32,
                              color: colors.mutedForeground,
                            ),
                            const SizedBox(height: 12),
                            Text(
                              _showFailures
                                  ? 'No failed images or retries'
                                  : 'No items in bucket',
                              style: theme.textTheme.large,
                            ),
                            const SizedBox(height: 6),
                            Text(
                              _showFailures
                                  ? 'Failed and skipped images will appear here. Current work is in the Current bucket tab.'
                                  : 'Start processing from Media to watch live image encoding progress here.',
                              textAlign: TextAlign.center,
                              style: theme.textTheme.muted,
                            ),
                          ],
                        ),
                      ),
                    ),
                  )
                : ListView.separated(
                    itemCount: _showFailures ? retries.length : items.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 14),
                    itemBuilder: (context, index) {
                      if (!_showFailures) {
                        return _BucketItemCard(item: items[index]);
                      }
                      final entry = retries[index];
                      final next = entry.nextAttemptAt?.toLocal();
                      final remaining =
                          ((entry.run.expected > 0
                                      ? entry.run.expected
                                      : entry
                                                .candidate
                                                ?.record
                                                .bucketImageCount ??
                                            0) -
                                  entry.run.completed)
                              .clamp(0, 5);
                      return ShadCard(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${entry.run.title} · $remaining images to retry',
                              style: theme.textTheme.small,
                            ),
                            Text(
                              'Listing ${entry.run.listingId} · ${entry.run.error?.startsWith('Skipped images:') == true ? 'Skipped; retry manually later' : '${entry.attempts.clamp(0, 2)}/2 processing attempts'}',
                            ),
                            Text(entry.reason, style: theme.textTheme.muted),
                            Text(
                              next == null
                                  ? 'Needs attention: no automatic retry scheduled.'
                                  : next.isAfter(DateTime.now())
                                  ? 'Waiting until $next'
                                  : 'Ready to retry; waiting for the current job.',
                            ),
                            if (!entry.canRetry)
                              const Text(
                                'Source identifiers unavailable. Open this listing in Media.',
                              ),
                            ShadButton.ghost(
                              enabled:
                                  entry.canRetry &&
                                  pipeline?.reader != null &&
                                  pipeline?.retryWorking == false &&
                                  pipeline?.foregroundRunning == false &&
                                  pipeline?.queueingRecovery == false,
                              onPressed: () =>
                                  pipeline?.retryFailed(key: entry.run.key),
                              child: const Text('Retry now'),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _BucketItemCard extends StatelessWidget {
  const _BucketItemCard({required this.item});

  final BucketItem item;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    final record = item.record;
    final run = item.run;
    final title = record.listingSlug.isEmpty
        ? 'Listing ${record.listingId}'
        : record.listingSlug.replaceAll('-', ' ');
    final expected = (run?.expected ?? 0) > 0 ? run!.expected : record.expected;
    final completed = run?.completed ?? 0;
    final progress = expected > 0
        ? (completed / expected).clamp(0.0, 1.0)
        : 0.0;
    final statusLabel = item.isActive
        ? item.isRecovery
              ? 'Processing retry'
              : 'Processing'
        : (run?.status ?? 'Queued in bucket');

    final slotEntries = (run?.outputs.entries.toList() ?? [])
      ..sort(
        (a, b) =>
            (int.tryParse(a.key) ?? 0).compareTo(int.tryParse(b.key) ?? 0),
      );

    return ShadCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title, style: theme.textTheme.large),
                    const SizedBox(height: 2),
                    Text(
                      '${item.feed.label} · ${record.provider} · ${record.sourceId} · $completed/$expected images',
                      style: theme.textTheme.muted,
                    ),
                  ],
                ),
              ),
              ShadBadge.secondary(
                backgroundColor: item.isActive
                    ? colors.primary.withValues(alpha: 0.16)
                    : colors.secondary,
                foregroundColor: item.isActive
                    ? colors.primary
                    : colors.secondaryForeground,
                child: Text(statusLabel),
              ),
            ],
          ),
          const SizedBox(height: 10),
          if (item.stage != null)
            Text(item.stage!, style: theme.textTheme.small),
          ShadProgress(value: progress, minHeight: 5),
          if (slotEntries.isNotEmpty && slotEntries.last.value.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              'Last saved image: source/cache read ${((slotEntries.last.value.first['sourceReadMs'] as num? ?? 0) / 1000).toStringAsFixed(1)}s · encoding ${((slotEntries.last.value.first['processingMs'] as num? ?? 0) / 1000).toStringAsFixed(1)}s',
              style: theme.textTheme.muted,
            ),
          ],
          if (run?.error != null) ...[
            const SizedBox(height: 8),
            Text(run!.error!, style: TextStyle(color: colors.destructive)),
          ],
          if (item.isActive && (expected == 0 || completed < expected)) ...[
            const SizedBox(height: 12),
            _ProcessingSlotRow(
              slotLabel: '${expected - completed} images remaining',
              provider: record.provider,
              stage: item.stage,
            ),
          ],
          for (final entry in slotEntries) ...[
            const SizedBox(height: 12),
            _EncodedSlotRow(
              slot: entry.key,
              record: record,
              variants: run!.variants(entry.key),
              rawVariants: entry.value,
            ),
          ],
        ],
      ),
    );
  }
}

class _EncodedSlotRow extends StatelessWidget {
  const _EncodedSlotRow({
    required this.slot,
    required this.record,
    required this.variants,
    required this.rawVariants,
  });

  final String slot;
  final MediaReportRecord record;
  final List<DesktopVariant> variants;
  final List<dynamic> rawVariants;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          _PreviewTile(
            badge: 'Original',
            badgeColor: theme.colorScheme.secondaryForeground,
            badgeBg: theme.colorScheme.secondary,
            imageFile: null,
            title: 'Slot #$slot · ${record.sourceId}',
            sizeText: record.provider,
            subtitle: 'Source image',
          ),
          const _ArrowConnector(),
          for (var i = 0; i < variants.length; i++) ...[
            if (i > 0) const SizedBox(width: 14),
            _PreviewTile(
              badge: variants[i].name.replaceAll('.webp', ''),
              badgeColor: theme.colorScheme.accentForeground,
              badgeBg: theme.colorScheme.accent,
              imageFile: File(variants[i].path),
              title:
                  '${variants[i].name} · ${variants[i].width} × ${variants[i].height}',
              sizeText: _formatBytes(rawVariants, i),
              subtitle: record.listingSlug.isEmpty
                  ? variants[i].name
                  : '${record.listingSlug}-${variants[i].name}',
            ),
          ],
        ],
      ),
    );
  }

  static String _formatBytes(List<dynamic> rawVariants, int index) {
    if (index < rawVariants.length) {
      final bytes = rawVariants[index]['bytes'];
      if (bytes is num) {
        return '${(bytes / 1024).toStringAsFixed(1)} KiB';
      }
    }
    return 'Encoded WebP';
  }
}

class _ProcessingSlotRow extends StatelessWidget {
  const _ProcessingSlotRow({
    required this.slotLabel,
    required this.provider,
    this.stage,
  });

  final String slotLabel;
  final String provider;
  final String? stage;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Container(
            width: 220,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: theme.colorScheme.background,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: theme.colorScheme.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ShadBadge.secondary(
                  backgroundColor: theme.colorScheme.secondary,
                  foregroundColor: theme.colorScheme.secondaryForeground,
                  child: const Text('Original'),
                ),
                const SizedBox(height: 8),
                SizedBox(
                  width: 200,
                  height: 112,
                  child: Center(
                    child: SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.5,
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  slotLabel,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.small.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(provider, style: theme.textTheme.small),
                Text(
                  stage?.startsWith('Encoding') == true
                      ? 'Encoding…'
                      : 'Waiting for source image…',
                  style: theme.textTheme.muted,
                ),
              ],
            ),
          ),
          const _ArrowConnector(),
          const _VariantSkeletonTile(label: 'banner'),
          const SizedBox(width: 14),
          const _VariantSkeletonTile(label: 'thumbnail'),
        ],
      ),
    );
  }
}

class _ArrowConnector extends StatelessWidget {
  const _ArrowConnector();

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(width: 28, height: 2, color: theme.colorScheme.primary),
          Icon(
            LucideIcons.arrowRight,
            size: 20,
            color: theme.colorScheme.primary,
          ),
        ],
      ),
    );
  }
}

class _PreviewTile extends StatelessWidget {
  const _PreviewTile({
    required this.badge,
    required this.badgeColor,
    required this.badgeBg,
    required this.imageFile,
    required this.title,
    required this.sizeText,
    required this.subtitle,
  });

  final String badge;
  final Color badgeColor;
  final Color badgeBg;
  final File? imageFile;
  final String title;
  final String sizeText;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return Container(
      width: 220,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: theme.colorScheme.background,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: theme.colorScheme.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ShadBadge.secondary(
            backgroundColor: badgeBg,
            foregroundColor: badgeColor,
            child: Text(badge),
          ),
          const SizedBox(height: 8),
          if (imageFile != null)
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: Image.file(
                imageFile!,
                width: 200,
                height: 112,
                fit: BoxFit.contain,
                cacheWidth: 400,
                errorBuilder: (_, _, _) => const SizedBox(
                  width: 200,
                  height: 112,
                  child: Center(child: Text('Preview unavailable')),
                ),
              ),
            )
          else
            Container(
              width: 200,
              height: 112,
              decoration: BoxDecoration(
                color: theme.colorScheme.muted.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Icon(
                LucideIcons.image,
                size: 28,
                color: theme.colorScheme.mutedForeground,
              ),
            ),
          const SizedBox(height: 8),
          Text(
            title,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.small.copyWith(fontWeight: FontWeight.w600),
          ),
          Text(sizeText, style: theme.textTheme.small),
          Text(
            subtitle,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.muted,
          ),
        ],
      ),
    );
  }
}

class _VariantSkeletonTile extends StatelessWidget {
  const _VariantSkeletonTile({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    return Container(
      width: 220,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: colors.background,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ShadBadge.secondary(
            backgroundColor: colors.accent,
            foregroundColor: colors.accentForeground,
            child: Text(label),
          ),
          const SizedBox(height: 8),
          Container(
            width: 200,
            height: 112,
            decoration: BoxDecoration(
              color: colors.muted.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Center(
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: colors.mutedForeground,
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Container(
            width: 140,
            height: 12,
            decoration: BoxDecoration(
              color: colors.muted,
              borderRadius: BorderRadius.circular(4),
            ),
          ),
          const SizedBox(height: 6),
          Container(
            width: 80,
            height: 10,
            decoration: BoxDecoration(
              color: colors.muted.withValues(alpha: 0.7),
              borderRadius: BorderRadius.circular(4),
            ),
          ),
        ],
      ),
    );
  }
}
