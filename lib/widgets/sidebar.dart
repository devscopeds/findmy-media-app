import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../theme.dart';

class NavItemData {
  const NavItemData({required this.label, required this.icon});

  final String label;
  final IconData icon;
}

class AppSidebar extends StatelessWidget {
  const AppSidebar({
    super.key,
    required this.selectedIndex,
    required this.onSelected,
    this.onBucketTap,
    this.activeWorkers = 0,
    this.completedCount = 0,
    this.remainingCount = 0,
    this.progress = 0.0,
    this.isProcessing = false,
    this.bucketCount = 0,
    this.bucketCapacity = 20,
    this.settingsOnly = false,
  });

  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final VoidCallback? onBucketTap;
  final int activeWorkers;
  final int completedCount;
  final int remainingCount;
  final double progress;
  final bool isProcessing;
  final int bucketCount;
  final int bucketCapacity;
  final bool settingsOnly;

  static String _fmtInt(int n) {
    final s = n.toString();
    final buf = StringBuffer();
    for (var i = 0; i < s.length; i++) {
      if (i > 0 && (s.length - i) % 3 == 0) buf.write(',');
      buf.write(s[i]);
    }
    return buf.toString();
  }

  static const List<NavItemData> items = [
    NavItemData(label: 'Dashboard', icon: LucideIcons.layoutDashboard),
    NavItemData(label: 'Media', icon: LucideIcons.clapperboard),
    NavItemData(label: 'Bucket', icon: LucideIcons.layers),
    NavItemData(label: 'Processed', icon: LucideIcons.history),
    NavItemData(label: 'Logs', icon: LucideIcons.fileText),
    NavItemData(label: 'Device', icon: LucideIcons.cpu),
    NavItemData(label: 'Test', icon: LucideIcons.flaskConical),
    NavItemData(label: 'Sync History', icon: LucideIcons.cloudUpload),
    NavItemData(label: 'Settings', icon: LucideIcons.settings),
    NavItemData(label: 'Recovery', icon: LucideIcons.refreshCw),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;

    return Container(
      width: 215,
      decoration: BoxDecoration(
        color: colors.card,
        border: Border(right: BorderSide(color: colors.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 20, 20, 22),
            child: Row(
              children: [
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: FindMyTheme.orange,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Icon(
                    LucideIcons.search,
                    size: 18,
                    color: Color(0xFFFFFFFF),
                  ),
                ),
                const SizedBox(width: 10),
                RichText(
                  text: TextSpan(
                    style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.5,
                      color: colors.foreground,
                    ),
                    children: const [
                      TextSpan(text: 'Find'),
                      TextSpan(
                        text: 'my',
                        style: TextStyle(color: FindMyTheme.orange),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              itemCount: items.length,
              separatorBuilder: (_, _) => const SizedBox(height: 6),
              itemBuilder: (context, index) {
                final item = items[index];
                final enabled = !settingsOnly || item.label == 'Settings';
                final selected = index == selectedIndex;
                return selected
                    ? ShadButton(
                        enabled: enabled,
                        mainAxisAlignment: MainAxisAlignment.start,
                        onPressed: () => onSelected(index),
                        leading: Icon(item.icon, size: 18),
                        child: Flexible(
                          child: Text(
                            item.label,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      )
                    : ShadButton.ghost(
                        enabled: enabled,
                        mainAxisAlignment: MainAxisAlignment.start,
                        onPressed: () => onSelected(index),
                        leading: Icon(
                          item.icon,
                          size: 18,
                          color: colors.mutedForeground,
                        ),
                        child: Flexible(
                          child: Text(
                            item.label,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: colors.foreground),
                          ),
                        ),
                      );
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: GestureDetector(
              onTap: settingsOnly ? null : onBucketTap,
              child: MouseRegion(
                cursor: !settingsOnly && onBucketTap != null
                    ? SystemMouseCursors.click
                    : SystemMouseCursors.basic,
                child: ShadCard(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(6),
                            decoration: BoxDecoration(
                              color: FindMyTheme.orange.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Icon(
                              LucideIcons.layers,
                              size: 15,
                              color: FindMyTheme.orange,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Bucket',
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.small.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                Text(
                                  '$bucketCount / $bucketCapacity in bucket',
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.muted.copyWith(
                                    fontSize: 11,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      ShadProgress(
                        value: bucketCapacity > 0
                            ? (bucketCount / bucketCapacity).clamp(0.0, 1.0)
                            : 0.0,
                        minHeight: 4,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
            child: ShadCard(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(6),
                        decoration: BoxDecoration(
                          color: FindMyTheme.orange.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Icon(
                          LucideIcons.zap,
                          size: 15,
                          color: FindMyTheme.orange,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              isProcessing
                                  ? 'Processing ($activeWorkers)'
                                  : 'Worker Idle',
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.small.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Text(
                              '${_fmtInt(completedCount)} processed • ${_fmtInt(remainingCount)} to sync',
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.muted.copyWith(
                                fontSize: 11,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  ShadProgress(value: progress.clamp(0.0, 1.0), minHeight: 5),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
