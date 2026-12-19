import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../services/desktop_pipeline_service.dart';
import '../widgets/pipeline_status_panel.dart';

class RecoveryPage extends StatelessWidget {
  const RecoveryPage({super.key, required this.pipeline});
  final DesktopPipelineService pipeline;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: pipeline,
    builder: (context, _) {
      final theme = ShadTheme.of(context);
      final active = pipeline.activeRecovery;
      final busy =
          pipeline.retryWorking ||
          pipeline.queueingRecovery ||
          pipeline.foregroundRunning;
      return Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: 12,
              runSpacing: 8,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Recovery on this device', style: theme.textTheme.h3),
                    Text(
                      '${pipeline.scheduledRetries} scheduled · ${pipeline.attention} need attention',
                      style: theme.textTheme.muted,
                    ),
                  ],
                ),
                Wrap(
                  spacing: 8,
                  children: [
                    ShadButton.outline(
                      onPressed: () => pipeline.refresh(force: true),
                      child: const Text('Refresh'),
                    ),
                    ShadButton(
                      enabled:
                          !busy &&
                          pipeline.attention > 0 &&
                          pipeline.reader != null,
                      onPressed: () => pipeline.retryFailed(),
                      child: const Text('Retry failed listings'),
                    ),
                    ShadButton.outline(
                      onPressed: () =>
                          pipeline.setRecoveryPaused(!pipeline.retriesPaused),
                      child: Text(
                        pipeline.retriesPaused
                            ? 'Resume scheduled jobs'
                            : 'Pause recovery',
                      ),
                    ),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 12),
            ShadCard(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(pipeline.recoveryStatus, style: theme.textTheme.small),
                  if (pipeline.retryWorking && active != null) ...[
                    const SizedBox(height: 8),
                    Text('Listing ${active.listingId} · ${active.title}'),
                    Text(
                      '${active.completed} / ${active.expected} images checkpointed',
                    ),
                    const SizedBox(height: 8),
                    ShadProgress(
                      value: active.expected > 0
                          ? active.completed / active.expected
                          : null,
                    ),
                    Text(
                      'Last progress: ${PipelineStatusPanel.age(pipeline.lastRecoveryProgressAt)}',
                      style: theme.textTheme.muted,
                    ),
                  ],
                  if (pipeline.lastRecoveryResult != null)
                    Text(pipeline.lastRecoveryResult!),
                  if (pipeline.lastIssue != null)
                    Text(
                      pipeline.lastIssue!,
                      style: TextStyle(color: theme.colorScheme.destructive),
                    ),
                  const SizedBox(height: 6),
                  Text(
                    'Recovery attempts appear in Logs. Publication results appear in Sync History. Unfinished work belongs to this computer.',
                    style: theme.textTheme.muted,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: pipeline.recovery.isEmpty
                  ? const Center(
                      child: Text(
                        'No failed or paused listings on this device.',
                      ),
                    )
                  : ListView.separated(
                      itemCount: pipeline.recovery.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (context, index) {
                        final entry = pipeline.recovery[index];
                        final next = entry.nextAttemptAt?.toLocal();
                        return ShadCard(
                          padding: const EdgeInsets.all(14),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      'Listing ${entry.run.listingId.isEmpty ? entry.run.sourceId : entry.run.listingId} · ${entry.run.title}',
                                      style: theme.textTheme.small,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  ShadButton.outline(
                                    enabled:
                                        !busy &&
                                        entry.canRetry &&
                                        pipeline.reader != null,
                                    onPressed: () => pipeline.retryFailed(
                                      key: entry.run.key,
                                    ),
                                    child: const Text('Retry now'),
                                  ),
                                ],
                              ),
                              Text(
                                '${entry.run.status} · ${entry.run.completed}/${entry.run.expected} local images · ${entry.attempts}/5 failed attempts',
                              ),
                              Text(entry.reason, style: theme.textTheme.muted),
                              Text(
                                next == null
                                    ? 'Not scheduled: manual action is required.'
                                    : 'Next attempt: ${next.toIso8601String().split('.').first.replaceFirst('T', ' ')}${pipeline.retriesPaused ? ' (paused)' : ''}',
                              ),
                              if (!entry.canRetry)
                                const Text(
                                  'Source identifiers are missing. Find this listing in Media and use Play to recreate its checkpoint.',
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
    },
  );
}
