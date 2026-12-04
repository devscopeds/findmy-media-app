import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../core/database/repositories/sync_repository.dart';
import '../theme.dart';

class TopHeader extends StatelessWidget {
  const TopHeader({
    super.key,
    required this.isDarkMode,
    required this.onThemeChanged,
    this.syncState,
    this.statusLabel,
    this.onSignOut,
    this.showProcessingControls = false,
    this.processingLabel,
    this.onRefresh,
    this.isRefreshing = false,
    this.stopMode = false,
    this.isStopping = false,
    this.onStart,
    this.onStop,
    this.isLoading = false,
    this.apiConnected,
    this.dbLabel,
    this.dbColor,
  });

  final bool isDarkMode;
  final ValueChanged<bool> onThemeChanged;
  final SyncStateSnapshot? syncState;
  final String? statusLabel;
  final VoidCallback? onSignOut;
  final bool showProcessingControls;
  final String? processingLabel;
  final VoidCallback? onRefresh;
  final bool isRefreshing;
  final bool stopMode;
  final bool isStopping;
  final VoidCallback? onStart;
  final VoidCallback? onStop;
  final bool isLoading;
  final bool? apiConnected;
  final String? dbLabel;
  final Color? dbColor;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    final isOffline = syncState?.serverStatus == 'Offline';
    final statusColor = statusLabel != null
        ? colors.mutedForeground
        : isOffline
        ? FindMyTheme.amber
        : FindMyTheme.greenBright;
    final statusText = statusLabel ?? syncState?.serverStatus ?? 'Connected';
    final pending = statusLabel == null ? syncState?.pendingCount ?? 0 : 0;

    return Stack(
      alignment: Alignment.bottomCenter,
      children: [
        Container(
          height: 64,
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 24),
          decoration: BoxDecoration(
            color: colors.card,
            border: Border(bottom: BorderSide(color: colors.border)),
          ),
          child: Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (statusLabel != null) ...[
                        Container(
                          width: 9,
                          height: 9,
                          decoration: BoxDecoration(
                            color: statusColor,
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Text(
                          statusText,
                          style: theme.textTheme.small.copyWith(
                            color: colors.foreground,
                          ),
                        ),
                      ],
                      if (apiConnected != null) ...[
                        if (statusLabel != null) const SizedBox(width: 12),
                        _StatusPill(
                          icon: LucideIcons.globe,
                          dotColor: apiConnected!
                              ? FindMyTheme.greenBright
                              : FindMyTheme.amber,
                          label: apiConnected!
                              ? 'API: Connected'
                              : 'API: Sign in required',
                        ),
                      ],
                      if (dbLabel != null) ...[
                        const SizedBox(width: 8),
                        _StatusPill(
                          icon: LucideIcons.database,
                          dotColor: dbColor ?? colors.mutedForeground,
                          label: dbLabel!,
                        ),
                      ],
                      if (pending > 0) ...[
                        const SizedBox(width: 10),
                        ShadBadge.secondary(
                          backgroundColor: FindMyTheme.amber.withValues(
                            alpha: 0.16,
                          ),
                          foregroundColor: FindMyTheme.amber,
                          child: Text('$pending pending sync'),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 12),
              if (showProcessingControls) ...[
                if (processingLabel case final label?)
                  Padding(
                    padding: const EdgeInsets.only(right: 8),
                    child: Text(label),
                  ),
                ShadTooltip(
                  builder: (_) => const Text('Refresh all app data'),
                  child: ShadIconButton.outline(
                    onPressed: isRefreshing ? null : onRefresh,
                    icon: Icon(
                      LucideIcons.refreshCw,
                      size: 16,
                      semanticLabel: isRefreshing
                          ? 'Refreshing all data'
                          : 'Refresh all data',
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                if (stopMode)
                  ShadButton.outline(
                    size: ShadButtonSize.sm,
                    onPressed: onStop,
                    leading: const Icon(LucideIcons.square, size: 14),
                    child: Text(isStopping ? 'Stopping…' : 'Stop'),
                  )
                else
                  ShadButton(
                    size: ShadButtonSize.sm,
                    onPressed: onStart,
                    leading: const Icon(LucideIcons.play, size: 14),
                    child: const Text('Start'),
                  ),
                const SizedBox(width: 10),
              ],
              if (onSignOut != null) ...[
                ShadButton.outline(
                  size: ShadButtonSize.sm,
                  onPressed: onSignOut,
                  leading: const Icon(LucideIcons.logOut, size: 14),
                  child: const Text('Sign out'),
                ),
                const SizedBox(width: 8),
              ],
              ShadTooltip(
                builder: (_) => Text(
                  isDarkMode ? 'Switch to Light theme' : 'Switch to Dark theme',
                ),
                child: ShadIconButton.outline(
                  icon: Icon(
                    isDarkMode ? LucideIcons.sun : LucideIcons.moon,
                    size: 18,
                  ),
                  onPressed: () => onThemeChanged(!isDarkMode),
                ),
              ),
            ],
          ),
        ),
        if (isLoading || isRefreshing)
          const Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: ShadProgress(minHeight: 3, borderRadius: BorderRadius.zero),
          ),
      ],
    );
  }
}

class _StatusPill extends StatelessWidget {
  const _StatusPill({
    required this.icon,
    required this.dotColor,
    required this.label,
  });

  final IconData icon;
  final Color dotColor;
  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: colors.background,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: colors.border),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 13, color: colors.mutedForeground),
          const SizedBox(width: 6),
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: dotColor,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 6),
          Text(
            label,
            style: theme.textTheme.muted.copyWith(
              fontSize: 12,
              color: colors.foreground,
            ),
          ),
        ],
      ),
    );
  }
}
