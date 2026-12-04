import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../models/service_state.dart';
import '../theme.dart';

class LogsPage extends StatefulWidget {
  const LogsPage({super.key, required this.logs});

  final List<LogEntry> logs;

  @override
  State<LogsPage> createState() => _LogsPageState();
}

class _LogsPageState extends State<LogsPage> {
  String _tab = 'all';
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final filtered = widget.logs.where((entry) {
      final matchesTab = switch (_tab) {
        'info' => entry.level == LogLevel.info,
        'warn' => entry.level != LogLevel.info,
        _ => true,
      };
      if (!matchesTab) return false;
      if (_query.isEmpty) return true;
      return entry.event.toLowerCase().contains(_query.toLowerCase()) ||
          entry.jobId.toLowerCase().contains(_query.toLowerCase());
    }).toList();

    return Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                'Service Logs',
                style: theme.textTheme.h3.copyWith(fontWeight: FontWeight.w700),
              ),
              const Spacer(),
              SizedBox(
                width: 240,
                child: ShadInput(
                  placeholder: const Text('Search events...'),
                  leading: const Padding(
                    padding: EdgeInsets.only(right: 6),
                    child: Icon(LucideIcons.search, size: 16),
                  ),
                  onChanged: (value) => setState(() => _query = value),
                ),
              ),
              const SizedBox(width: 12),
              SizedBox(
                width: 300,
                child: ShadTabs<String>(
                  value: _tab,
                  onChanged: (value) => setState(() => _tab = value),
                  tabs: const [
                    ShadTab(value: 'all', child: Text('All')),
                    ShadTab(value: 'info', child: Text('INFO')),
                    ShadTab(value: 'warn', child: Text('WARN')),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Expanded(
            child: ShadCard(
              padding: const EdgeInsets.all(16),
              child: filtered.isEmpty
                  ? Center(
                      child: Text(
                        widget.logs.isEmpty
                            ? 'No service events yet.'
                            : 'No matching events.',
                      ),
                    )
                  : ListView.separated(
                      itemCount: filtered.length,
                      separatorBuilder: (_, _) =>
                          const ShadSeparator.horizontal(
                            margin: EdgeInsets.symmetric(vertical: 10),
                          ),
                      itemBuilder: (context, index) {
                        final entry = filtered[index];
                        final isWarn = entry.level != LogLevel.info;
                        final color = isWarn
                            ? FindMyTheme.amber
                            : FindMyTheme.green;
                        return Row(
                          children: [
                            SizedBox(
                              width: 155,
                              child: Text(
                                entry.time,
                                style: theme.textTheme.muted,
                              ),
                            ),
                            ShadBadge.secondary(
                              backgroundColor: color.withValues(alpha: 0.16),
                              foregroundColor: color,
                              child: Text(entry.level.name.toUpperCase()),
                            ),
                            const SizedBox(width: 16),
                            Expanded(
                              child: Text(
                                entry.event,
                                style: theme.textTheme.small,
                              ),
                            ),
                            Text(entry.jobId, style: theme.textTheme.muted),
                          ],
                        );
                      },
                    ),
            ),
          ),
        ],
      ),
    );
  }
}
