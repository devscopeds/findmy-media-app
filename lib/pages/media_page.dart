import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart' show TextInputAction;
import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../services/production_media_reader.dart';
import '../services/desktop_image_runs.dart';
import '../models/processing_config.dart';
import 'bucket_page.dart';

class MediaPage extends StatefulWidget {
  const MediaPage({
    super.key,
    this.requireSignIn = false,
    this.resumeSessionOnLaunch = true,
    this.onAuthenticationChanged,
    this.onLoadingChanged,
    this.onTotalsChanged,
    this.onLocalCompletedChanged,
    this.onRunSettled,
    this.onApiIssue,
    this.onBucketChanged,
    this.onBucketItemsChanged,
    this.runs,
    this.config,
    this.reader,
  });

  final bool requireSignIn;
  final bool resumeSessionOnLaunch;
  final ValueChanged<bool>? onAuthenticationChanged;
  final ValueChanged<bool>? onLoadingChanged;
  final ValueChanged<MediaTotals?>? onTotalsChanged;
  final ValueChanged<int>? onLocalCompletedChanged;
  final ValueChanged<DesktopImageRun>? onRunSettled;
  final ValueChanged<String>? onApiIssue;
  final void Function(bool running, int active, bool stopping)? onBucketChanged;
  final ValueChanged<List<BucketItem>>? onBucketItemsChanged;
  final DesktopImageRuns? runs;
  final ProcessingConfig? config;
  final ProductionMediaReader? reader;

  @override
  State<MediaPage> createState() => MediaPageState();
}

class MediaPageState extends State<MediaPage> {
  static const int _bucketLimit = DesktopImageRuns.batchLimit;

  late final _reader = widget.reader ?? ProductionMediaReader();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _searchController = TextEditingController();
  final _processedSearch = TextEditingController();
  final _scrollController = ScrollController();
  String _processedQuery = '';
  MediaFeed? _feed;
  MediaReportFilter _filter = MediaReportFilter.pending;
  MediaReportPage? _report;
  final List<MediaReportRecord> _records = [];
  final Map<String, MediaFeed> _recordFeeds = {};
  int _page = 1;
  String _sort = 'newest';
  String _search = '';
  String? _error;
  final _selected = <(String, String)>{};
  bool get _history => _filter == MediaReportFilter.ready;
  bool _busy = false;
  bool _loadingMore = false;
  bool _hasMore = false;
  bool _authenticated = false;
  bool _showPassword = false;
  final _runs = <String, DesktopImageRun>{};
  String? _running;
  bool _bucketRunning = false;
  bool _stopRequested = false;
  int _bucketSize = 0;
  int _cachedQueueSize = 0;
  final _admittedKeys = <String>{};
  final _queuedKeys = <String>{};
  final _startingRows = <DesktopBatchItem>[];
  Future<void> Function(DesktopBatchItem)? _enqueueActive;
  bool _manualRun = false;

  String _itemKey(DesktopBatchItem item) =>
      DesktopImageRuns.keyFor(item.feed, item.record);
  bool _pauseRequested = false;
  Future<void>? _totalsRefresh;
  bool _refreshListingsAfterBatch = false;
  String? _totalsError;

  MediaFeed _feedFor(MediaReportRecord record) =>
      _recordFeeds['${record.provider}:${record.sourceId}'] ??
      _feed ??
      MediaFeed.property;

  Future<void> signOut() => _signOut();
  ProductionMediaReader? get signedInReader => _authenticated ? _reader : null;
  Future<void> refreshLocalData() => _refreshRuns(reloadFiles: true);
  Future<void> startProcessing() => _startBucket();

  Future<void> refreshAll() async {
    if (!_authenticated) return;
    await Future.wait([
      _refreshRuns(reloadFiles: true),
      _refreshTotals(),
      _reader.refreshCapabilities(),
      _load(forcePending: true, snapshotOnly: _bucketRunning),
    ]);
  }

  void stopProcessing() {
    if ((!_bucketRunning && _running == null) || _stopRequested) return;
    setState(() => _stopRequested = true);
    widget.onBucketChanged?.call(true, _bucketSize, true);
  }

  void setFilter(MediaReportFilter filter) {
    if (_filter == filter) return;
    setState(() {
      _filter = filter;
      _error = null;
    });
    if (_history) {
      unawaited(_refreshRuns());
    } else if (_records.isEmpty) {
      unawaited(_load());
    }
  }

  Future<void> _refreshRuns({bool reloadFiles = false}) async {
    if (widget.runs == null || !_authenticated) return;
    try {
      final wasIdle = !_bucketRunning && _running == null;
      final runs = await widget.runs!.recent();
      final service = widget.runs!;
      final savedQueue = await service.restoreBatch(prefetch: true);
      if (!mounted || !_authenticated) return;
      if (reloadFiles) {
        for (final run in runs) {
          for (final slot in run.outputs.keys) {
            for (final variant in run.variants(slot)) {
              await FileImage(File(variant.path)).evict();
            }
          }
        }
      }
      if (!mounted || !_authenticated) return;
      setState(() {
        if (!_bucketRunning) {
          _cachedQueueSize = savedQueue.where(service.originalsReady).length;
        }
        if (reloadFiles && wasIdle && !_bucketRunning && _running == null) {
          _runs.clear();
        }
        for (final run in runs) {
          if (_runs[run.key]?.updatedAt.isAfter(run.updatedAt) ?? false) {
            continue;
          }
          _runs[run.key] = run;
        }
      });
      _notifyLocalCompleted();
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Could not read local processing history.');
      }
    }
  }

  void _notifyLocalCompleted() {
    final count = _runs.values
        .where((run) => run.isProcessed)
        .fold<int>(0, (sum, run) => sum + run.completed);
    widget.onLocalCompletedChanged?.call(count);
  }

  void _emitBucketItems(List<DesktopBatchItem> bucket, {String? activeKey}) {
    if (!mounted) return;
    widget.onBucketItemsChanged?.call([
      for (final item in bucket)
        () {
          final key = DesktopImageRuns.keyFor(item.feed, item.record);
          return BucketItem(
            feed: item.feed,
            record: item.record,
            run: _runs[key],
            isActive: key == activeKey,
          );
        }(),
    ]);
  }

  Future<void> _process(MediaReportRecord record) async {
    if (!_authenticated ||
        widget.runs == null ||
        _stopRequested ||
        _pauseRequested) {
      return;
    }
    final item = (feed: _feedFor(record), record: record);
    final key = _itemKey(item);
    if (_admittedKeys.contains(key) || _queuedKeys.contains(key)) return;
    if (!_bucketRunning) {
      await _startBucket(first: item);
      return;
    }
    if (_queuedKeys.length >= _bucketLimit) return;
    final enqueue = _enqueueActive;
    if (enqueue == null) {
      setState(() {
        _startingRows.add(item);
        _queuedKeys.add(key);
      });
      return;
    }
    try {
      await enqueue(item);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = 'Could not save the queued listing. Try again.',
        );
      }
    }
  }

  Future<void> _startBucket({DesktopBatchItem? first}) async {
    final runs = widget.runs;
    final config = widget.config;
    if (!_authenticated ||
        _busy ||
        _loadingMore ||
        _bucketRunning ||
        _running != null ||
        runs == null ||
        config == null) {
      return;
    }

    final selection = Set<(String, String)>.of(_selected);
    final admitted = _admittedKeys..clear();
    var cursor = 0;
    var canFetch = true;
    setState(() {
      _bucketRunning = true;
      _manualRun = first != null;
      _queuedKeys.clear();
      _stopRequested = false;
      _pauseRequested = false;
      _error = null;
    });
    widget.onBucketChanged?.call(true, 0, false);

    String keyFor(DesktopBatchItem item) =>
        DesktopImageRuns.keyFor(item.feed, item.record);

    Future<void> fill(List<DesktopBatchItem> items) async {
      if (first != null) return;
      while (!_stopRequested &&
          mounted &&
          _authenticated &&
          items.length < _bucketLimit) {
        if (cursor < _records.length) {
          final record = _records[cursor++];
          final item = (feed: _feedFor(record), record: record);
          final key = keyFor(item);
          if ((selection.isEmpty ||
                  selection.contains((record.provider, record.sourceId))) &&
              record.status != 'Processing on server' &&
              _runs[key]?.status != 'Processed locally' &&
              _runs[key]?.status != 'Synced to production' &&
              admitted.add(key)) {
            items.add(item);
          }
          continue;
        }
        if (!canFetch ||
            selection.isNotEmpty ||
            !_hasMore ||
            _page >= ProductionMediaReader.maxPage) {
          return;
        }
        final previousLength = _records.length;
        _page++;
        await _load(append: true, forBatch: true);
        if (_records.length <= previousLength) {
          if (_hasMore) _page--;
          canFetch = false;
        }
      }
    }

    RandomAccessFile? processingLock;
    try {
      processingLock = await runs.tryLockProcessing();
      if (!mounted) return;
      if (processingLock == null) {
        setState(
          () => _error = 'Processing is already running in another window.',
        );
        return;
      }
      final bucket = await runs.restoreBatch();
      final queue = await runs.restoreBatch(prefetch: true);
      admitted.addAll(bucket.map(keyFor));
      queue.removeWhere((item) => !admitted.add(keyFor(item)));

      void showQueue() {
        if (mounted) {
          setState(() {
            _queuedKeys
              ..clear()
              ..addAll(queue.map(keyFor));
            _cachedQueueSize = queue.where(runs.originalsReady).length;
          });
        }
      }

      Future<void> queueWrites = Future<void>.value();
      Future<void> saveQueue() {
        final snapshot = List<DesktopBatchItem>.of(queue);
        final write = queueWrites.then(
          (_) => runs.saveBatch(snapshot, prefetch: true),
        );
        queueWrites = write.then<void>((_) {}, onError: (Object _) {});
        return write;
      }

      Completer<void>? wakePrefetch;
      void wake() {
        final signal = wakePrefetch;
        if (signal != null && !signal.isCompleted) signal.complete();
      }

      Future<void> enqueue(DesktopBatchItem item) async {
        if (queue.length >= _bucketLimit || !admitted.add(keyFor(item))) return;
        queue.add(item);
        showQueue();
        try {
          await saveQueue();
        } catch (_) {
          queue.remove(item);
          admitted.remove(keyFor(item));
          showQueue();
          rethrow;
        }
        wake();
      }

      if (first != null && bucket.isEmpty && queue.isEmpty) {
        bucket.add(first);
        admitted.add(keyFor(first));
        await runs.saveBatch(bucket);
      } else if (first != null) {
        await enqueue(first);
      }
      // Drain clicks received while the saved bucket and queue were loading.
      while (_startingRows.isNotEmpty) {
        await enqueue(_startingRows.removeAt(0));
      }
      _enqueueActive = enqueue;
      showQueue();
      while (mounted && _authenticated) {
        if (bucket.isEmpty && !_stopRequested) {
          bucket.addAll(queue);
          await runs.saveBatch(bucket);
          queue.clear();
          await saveQueue();
          showQueue();
          await fill(bucket);
        }
        await runs.saveBatch(bucket);
        if (!mounted || !_authenticated) break;
        if (bucket.isEmpty) {
          if (!_stopRequested && queue.isNotEmpty) continue;
          break;
        }
        await fill(queue);
        await saveQueue();
        showQueue();

        var cancelPrefetch = false;
        var bucketFinished = false;
        bool stopPrefetch() =>
            !mounted || !_authenticated || _stopRequested || cancelPrefetch;
        Future<void> prefetch() async {
          var cursor = 0;
          while (!stopPrefetch()) {
            if (cursor >= queue.length) {
              if (bucketFinished) break;
              wakePrefetch = Completer<void>();
              await wakePrefetch!.future;
              wakePrefetch = null;
              continue;
            }
            await queueWrites;
            if (stopPrefetch() || cursor >= queue.length) break;
            final item = queue[cursor++];
            try {
              await runs.cacheOriginals(_reader, item, stopPrefetch);
              showQueue();
            } on ProductionMediaException catch (error) {
              if (error.needsSignIn) rethrow;
              // The listing stays queued. The processor can retry the download.
            } on FileSystemException {
              // The processor records a retry if storage remains unavailable.
            } on FormatException {
              // The processor records an invalid original if it remains unreadable.
            }
          }
        }

        final downloading = prefetch().then<ProductionMediaException?>(
          (_) => null,
          onError: (Object error) {
            cancelPrefetch = true;
            return error is ProductionMediaException
                ? error
                : const ProductionMediaException(
                    'Original prefetch was interrupted.',
                  );
          },
        );
        try {
          while (bucket.isNotEmpty && mounted && _authenticated) {
            final item = bucket.first;
            final key = keyFor(item);
            setState(() {
              _bucketSize = bucket.length;
              _running = key;
            });
            widget.onBucketChanged?.call(true, _bucketSize, _stopRequested);
            _emitBucketItems(bucket, activeKey: key);
            await runs.process(
              reader: _reader,
              feed: item.feed,
              record: item.record,
              config: config,
              paused: () =>
                  !mounted ||
                  (_manualRun && _pauseRequested && !_stopRequested),
              onChanged: (run) {
                if (mounted) {
                  setState(() => _runs[run.key] = run);
                  if (run.status == 'Processed locally' ||
                      run.status == 'Retry needed') {
                    widget.onRunSettled?.call(run);
                  }
                  _notifyLocalCompleted();
                  _emitBucketItems(bucket, activeKey: key);
                }
              },
            );
            if (!mounted) return;
            if (_manualRun && _pauseRequested && !_stopRequested) break;
            bucket.removeAt(0);
            await runs.saveBatch(bucket);
            await runs.clearOriginals(item);
            _emitBucketItems(bucket);
          }
          if (mounted) {
            setState(() {
              _running = null;
              _bucketSize = bucket.length;
            });
            widget.onBucketChanged?.call(true, _bucketSize, _stopRequested);
          }
        } catch (_) {
          cancelPrefetch = true;
          rethrow;
        } finally {
          bucketFinished = true;
          if (_pauseRequested && !_stopRequested) cancelPrefetch = true;
          wake();
          final error = await downloading;
          if (error != null && error.needsSignIn) throw error;
        }
        if (_stopRequested || _pauseRequested) break;
      }
    } on ProductionMediaException catch (error) {
      if (mounted) _showApiError(error);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = 'Processing was interrupted. Click Start to resume the saved batch.',
        );
      }
    } finally {
      _stopRequested = true;
      await processingLock?.close();
      if (mounted) {
        setState(() {
          _bucketRunning = false;
          _manualRun = false;
          _pauseRequested = false;
          _enqueueActive = null;
          _startingRows.clear();
          _admittedKeys.clear();
          _running = null;
          _stopRequested = false;
          _bucketSize = 0;
        });
        widget.onBucketChanged?.call(false, 0, false);
        _emitBucketItems(const []);
        if (_refreshListingsAfterBatch && _authenticated) {
          _refreshListingsAfterBatch = false;
          await _load(forcePending: true);
        }
      }
    }
  }

  Future<void> _refreshTotals() => _totalsRefresh ??= _readTotals()
      .whenComplete(() => _totalsRefresh = null);

  Future<void> _readTotals() async {
    try {
      final totals = await _reader.totals();
      if (mounted && _authenticated) {
        setState(() => _totalsError = null);
        widget.onTotalsChanged?.call(totals);
      }
    } on ProductionMediaException catch (error) {
      if (mounted && error.needsSignIn) _showApiError(error);
      if (mounted && _authenticated) {
        setState(
          () =>
              _totalsError = 'Production totals unavailable. Refresh to retry.',
        );
      }
    } catch (_) {
      if (mounted && _authenticated) {
        setState(
          () =>
              _totalsError = 'Production totals unavailable. Refresh to retry.',
        );
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _scrollController.addListener(_onScroll);
    if (widget.requireSignIn && widget.resumeSessionOnLaunch) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_startSession(_reader.resume));
      });
    }
  }

  void _onScroll() {
    if (!_scrollController.hasClients) return;
    final pos = _scrollController.position;
    if (pos.pixels >= pos.maxScrollExtent - 200) {
      if (_authenticated &&
          !_busy &&
          !_loadingMore &&
          _hasMore &&
          !_bucketRunning) {
        _page++;
        unawaited(_load(append: true));
      }
    }
  }

  Future<void> _signIn() async {
    final name = _username.text.trim().toLowerCase();
    final password = _password.text;
    if (name.isEmpty || password.isEmpty) {
      setState(() => _error = 'Enter your Media username and password.');
      return;
    }
    _password.clear();
    await _startSession(() async {
      await _reader.signIn(name, password);
      return true;
    });
  }

  Future<void> _startSession(Future<bool> Function() start) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    var authorized = false;
    try {
      authorized = await start();
      if (!mounted || !authorized) return;
      setState(() => _authenticated = true);
      widget.onAuthenticationChanged?.call(true);
    } on ProductionMediaException catch (error) {
      if (mounted) _showApiError(error);
    } catch (_) {
      if (mounted) {
        setState(
          () => _error = 'Could not connect to the Media API. Try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (mounted && authorized) {
      await _refreshRuns();
      if (mounted) await _load();
    }
  }

  Future<void> _signOut() async {
    if (_busy || _running != null || _bucketRunning) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _reader.signOut();
      if (!mounted) return;
      _username.clear();
      _password.clear();
      setState(() {
        _authenticated = false;
        _report = null;
        _records.clear();
        _hasMore = false;
        _selected.clear();
        _showPassword = false;
        _runs.clear();
        _cachedQueueSize = 0;
        _totalsError = null;
      });
      widget.onTotalsChanged?.call(null);
      widget.onLocalCompletedChanged?.call(0);
      widget.onAuthenticationChanged?.call(false);
    } on ProductionMediaException catch (error) {
      if (mounted) _showApiError(error);
    } catch (_) {
      if (mounted) {
        setState(
          () =>
              _error = 'Could not complete sign-out. Reconnect and try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showApiError(ProductionMediaException error) {
    widget.onApiIssue?.call(
      error.needsSignIn
          ? 'Media API session expired.'
          : 'Media API request failed.',
    );
    setState(() {
      _error = error.message;
      if (error.needsSignIn) {
        _authenticated = false;
        _report = null;
        _records.clear();
        _hasMore = false;
        _selected.clear();
      }
    });
    if (error.needsSignIn) {
      widget.onTotalsChanged?.call(null);
      widget.onLocalCompletedChanged?.call(0);
      widget.onAuthenticationChanged?.call(false);
    }
  }

  Future<void> _load({
    bool append = false,
    bool forBatch = false,
    bool forcePending = false,
    bool snapshotOnly = false,
  }) async {
    if (!_authenticated ||
        (_history && !forBatch && !forcePending) ||
        (_bucketRunning && !forBatch && !snapshotOnly)) {
      return;
    }
    if (snapshotOnly) {
      _refreshListingsAfterBatch = true;
    }
    final requestedPage = append ? _page : 1;
    final filter = (forcePending || forBatch)
        ? MediaReportFilter.pending
        : _filter;
    final currentFeed = _feed;
    if (!snapshotOnly && append) {
      if (_loadingMore || _busy || !_hasMore) return;
      setState(() => _loadingMore = true);
    } else if (!snapshotOnly) {
      if (_busy || _loadingMore) return;
      setState(() {
        _busy = true;
        _error = null;
        if (!forcePending) {
          _page = 1;
          _records.clear();
          _hasMore = false;
        }
      });
    }
    if (!snapshotOnly) widget.onLoadingChanged?.call(true);
    try {
      final MediaReportPage report;
      if (currentFeed != null) {
        final single = await _reader.list(
          currentFeed,
          filter,
          requestedPage,
          _search,
          _sort,
        );
        for (final r in single.records) {
          _recordFeeds['${r.provider}:${r.sourceId}'] = currentFeed;
        }
        report = single;
      } else {
        final pages = await Future.wait([
          for (final f in MediaFeed.values)
            _reader.list(f, filter, requestedPage, _search, _sort),
        ]);
        final merged = <MediaReportRecord>[];
        var total = 0;
        var ready = 0;
        var expected = 0;
        var processing = 0;
        var pageSize = 20;
        for (var i = 0; i < MediaFeed.values.length; i++) {
          final feed = MediaFeed.values[i];
          final p = pages[i];
          for (final r in p.records) {
            _recordFeeds['${r.provider}:${r.sourceId}'] = feed;
            merged.add(r);
          }
          total += p.total;
          ready += p.imagesReady;
          expected += p.imagesExpected;
          processing += p.imagesProcessing;
          if (p.pageSize > pageSize) pageSize = p.pageSize;
        }
        report = MediaReportPage.fromParts(
          records: merged,
          total: total,
          pageSize: pageSize,
          imagesReady: ready,
          imagesExpected: expected,
          imagesProcessing: processing,
        );
      }
      if (!mounted || (snapshotOnly && !_bucketRunning)) return;
      setState(() {
        _report = report;
        if (snapshotOnly) return;
        if (!snapshotOnly && append) {
          _records.addAll(report.records);
        } else {
          _page = requestedPage;
          _records
            ..clear()
            ..addAll(report.records);
        }
        _hasMore =
            report.records.isNotEmpty &&
            _records.length < report.total &&
            _page < ProductionMediaReader.maxPage;
      });
      if (!append && !forcePending && widget.onTotalsChanged != null) {
        unawaited(_refreshTotals());
      }
    } on ProductionMediaException catch (error) {
      if (mounted) _showApiError(error);
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Could not read the media report. Try again.');
      }
    } finally {
      if (mounted && !snapshotOnly) {
        setState(() {
          _busy = false;
          _loadingMore = false;
        });
        widget.onLoadingChanged?.call(false);
      }
    }
  }

  void _applyFilters(VoidCallback apply) {
    if (_busy || _loadingMore || _bucketRunning) return;
    setState(() {
      apply();
      _page = 1;
      _report = null;
      _records.clear();
      _hasMore = false;
      _selected.clear();
    });
    unawaited(_load());
  }

  Future<void> _showSource(MediaReportRecord record) async {
    if (!_authenticated || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final details = await _reader.source(_feedFor(record), record);
      if (!mounted) return;
      await showShadDialog<void>(
        context: context,
        builder: (context) => ShadDialog(
          title: Text(
            details.title.isEmpty ? 'Source ${record.sourceId}' : details.title,
          ),
          description: Text(
            details.sourcePaths.isEmpty
                ? 'The feed has no stored image URLs for this listing.'
                : 'Stored image paths. Private URL parameters are hidden.',
          ),
          actions: [
            ShadButton.outline(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Close'),
            ),
          ],
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final path in details.sourcePaths)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(path, softWrap: true),
                ),
            ],
          ),
        ),
      );
    } on ProductionMediaException catch (error) {
      if (mounted) _showApiError(error);
    } catch (_) {
      if (mounted) {
        setState(() => _error = 'Could not read the listing source.');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    if (widget.reader == null) _reader.close();
    _scrollController.dispose();
    _username.dispose();
    _password.dispose();
    _searchController.dispose();
    _processedSearch.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    if (!_authenticated) return _buildSignIn(theme);
    return Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 16,
            runSpacing: 12,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _history ? 'Processed' : 'Media Processing',
                    style: theme.textTheme.h3,
                  ),
                  Text(
                    '${ProductionMediaReader.environmentLabel} feed images · ${_history ? 'Processed on this device' : 'Pending production listings'}',
                    style: theme.textTheme.muted,
                  ),
                ],
              ),
              if (!_history)
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  children: [
                    _KpiPill(
                      icon: LucideIcons.layers,
                      iconColor: const Color(0xFFFF6B00),
                      value: '$_bucketSize / $_bucketLimit',
                      label: 'Bucket',
                    ),
                    _KpiPill(
                      icon: LucideIcons.download,
                      iconColor: const Color(0xFF22C55E),
                      value: '$_cachedQueueSize / $_bucketLimit',
                      label: 'Queue',
                    ),
                    _KpiPill(
                      icon: LucideIcons.image,
                      iconColor: const Color(0xFFD97706),
                      value:
                          '${math.max(0, (_report?.imagesExpected ?? 0) - (_report?.imagesReady ?? 0))}',
                      label: 'Images left',
                    ),
                  ],
                ),
            ],
          ),
          if ((_error ?? _totalsError) case final error?)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                error,
                style: TextStyle(color: theme.colorScheme.destructive),
              ),
            ),
          const SizedBox(height: 14),
          Expanded(
            child: _history ? _buildProcessed() : _buildList(theme, _report),
          ),
        ],
      ),
    );
  }

  Widget _buildSignIn(ShadThemeData theme) {
    final colors = theme.colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: ShadCard(
            padding: const EdgeInsets.all(28),
            child: AutofillGroup(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        color: colors.primary.withValues(alpha: .16),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Icon(
                          LucideIcons.shieldCheck,
                          color: colors.primary,
                          size: 23,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),
                  Text('Sign in to FindMy', style: theme.textTheme.h3),
                  const SizedBox(height: 5),
                  Text(
                    'Use your Media account to view ${ProductionMediaReader.environmentLabel.toLowerCase()} feed images.',
                    style: theme.textTheme.muted,
                  ),
                  const SizedBox(height: 21),
                  const Text('Username'),
                  const SizedBox(height: 7),
                  ShadInput(
                    controller: _username,
                    enabled: !_busy,
                    autofillHints: const [AutofillHints.username],
                    textInputAction: TextInputAction.next,
                    placeholder: const Text('Media username'),
                  ),
                  const SizedBox(height: 14),
                  const Text('Password'),
                  const SizedBox(height: 7),
                  ShadInput(
                    controller: _password,
                    enabled: !_busy,
                    obscureText: !_showPassword,
                    autofillHints: const [AutofillHints.password],
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) {
                      if (!_busy) unawaited(_signIn());
                    },
                    trailing: ShadIconButton.ghost(
                      icon: Icon(
                        _showPassword ? LucideIcons.eyeOff : LucideIcons.eye,
                        size: 16,
                      ),
                      onPressed: _busy
                          ? null
                          : () =>
                                setState(() => _showPassword = !_showPassword),
                    ),
                  ),
                  if ((_error ?? _totalsError) case final error?) ...[
                    const SizedBox(height: 12),
                    Text(error, style: TextStyle(color: colors.destructive)),
                  ],
                  const SizedBox(height: 17),
                  ShadButton(
                    onPressed: _busy ? null : _signIn,
                    child: Text(_busy ? 'Connecting…' : 'Sign in'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildProcessed() {
    final allRuns =
        _runs.values
            .where((run) => run.isProcessed && run.outputs.isNotEmpty)
            .toList()
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    if (allRuns.isEmpty) {
      return const Center(
        child: Text('Images processed with this app will appear here.'),
      );
    }
    final recordByKey = <String, MediaReportRecord>{
      for (final record in _records)
        DesktopImageRuns.keyFor(_feedFor(record), record): record,
    };
    final query = _processedQuery.trim().toLowerCase();
    final rows =
        <({DesktopImageRun run, String slot, MediaReportRecord? record})>[
          for (final run in allRuns)
            for (final slot
                in (run.outputs.keys.toList()..sort(
                  (a, b) =>
                      (int.tryParse(a) ?? 0).compareTo(int.tryParse(b) ?? 0),
                )))
              if (query.isEmpty ||
                  _matchesProcessedQuery(
                    run,
                    slot,
                    recordByKey[run.key],
                    query,
                  ))
                (run: run, slot: slot, record: recordByKey[run.key]),
        ];
    final theme = ShadTheme.of(context);
    final colors = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: ShadInput(
                controller: _processedSearch,
                placeholder: const Text(
                  'Search by listing name, listing ID, or media ID...',
                ),
                leading: const Icon(LucideIcons.search, size: 15),
                onChanged: (value) => setState(() => _processedQuery = value),
                trailing: query.isEmpty
                    ? null
                    : ShadIconButton.ghost(
                        icon: const Icon(LucideIcons.x, size: 14),
                        onPressed: () {
                          _processedSearch.clear();
                          setState(() => _processedQuery = '');
                        },
                      ),
              ),
            ),
            const SizedBox(width: 12),
            ShadBadge.secondary(
              child: Text('${rows.length} image${rows.length == 1 ? '' : 's'}'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Expanded(
          child: rows.isEmpty
              ? Center(
                  child: Text(
                    'No processed images match "$_processedQuery".',
                    style: theme.textTheme.muted,
                  ),
                )
              : ShadCard(
                  padding: EdgeInsets.zero,
                  child: Column(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          border: Border(
                            bottom: BorderSide(color: colors.border),
                          ),
                        ),
                        child: Row(
                          children: [
                            SizedBox(
                              width: 96,
                              child: Text(
                                'Preview',
                                style: theme.textTheme.small,
                              ),
                            ),
                            Expanded(
                              flex: 3,
                              child: Text(
                                'Image / Listing',
                                style: theme.textTheme.small,
                              ),
                            ),
                            Expanded(
                              flex: 2,
                              child: Text(
                                'Variants',
                                style: theme.textTheme.small,
                              ),
                            ),
                            SizedBox(
                              width: 140,
                              child: Text(
                                'Status',
                                style: theme.textTheme.small,
                              ),
                            ),
                            SizedBox(
                              width: 100,
                              child: Align(
                                alignment: Alignment.centerRight,
                                child: Text(
                                  'Action',
                                  style: theme.textTheme.small,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: ListView.separated(
                          itemCount: rows.length,
                          separatorBuilder: (_, _) =>
                              Container(height: 1, color: colors.border),
                          itemBuilder: (context, index) {
                            final entry = rows[index];
                            final run = entry.run;
                            final slot = entry.slot;
                            final listingId = run.listingId.isNotEmpty
                                ? run.listingId
                                : (entry.record != null
                                      ? entry.record!.listingId
                                      : '');
                            final variants = run.variants(slot);
                            final previewVariant = variants.isEmpty
                                ? null
                                : variants.firstWhere(
                                    (v) => v.name.contains('thumbnail'),
                                    orElse: () => variants.first,
                                  );
                            return Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 10,
                              ),
                              child: Row(
                                children: [
                                  SizedBox(
                                    width: 96,
                                    child: Align(
                                      alignment: Alignment.centerLeft,
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(6),
                                        child: previewVariant != null
                                            ? ((run.status ==
                                                          'Synced to production' ||
                                                      !File(
                                                        previewVariant.path,
                                                      ).existsSync()) &&
                                                  run
                                                      .remoteUrl(
                                                        slot,
                                                        previewVariant.name,
                                                      )
                                                      .isNotEmpty)
                                                  ? Image.network(
                                                      run.remoteUrl(
                                                        slot,
                                                        previewVariant.name,
                                                      ),
                                                      width: 76,
                                                      height: 46,
                                                      fit: BoxFit.cover,
                                                      cacheWidth: 160,
                                                      errorBuilder: (_, _, _) =>
                                                          Container(
                                                            width: 76,
                                                            height: 46,
                                                            color: colors.muted,
                                                            child: Icon(
                                                              LucideIcons.image,
                                                              size: 18,
                                                              color: colors
                                                                  .mutedForeground,
                                                            ),
                                                          ),
                                                    )
                                                  : Image.file(
                                                      File(previewVariant.path),
                                                      width: 76,
                                                      height: 46,
                                                      fit: BoxFit.cover,
                                                      cacheWidth: 160,
                                                      errorBuilder: (_, _, _) =>
                                                          Container(
                                                            width: 76,
                                                            height: 46,
                                                            color: colors.muted,
                                                            child: Icon(
                                                              LucideIcons.image,
                                                              size: 18,
                                                              color: colors
                                                                  .mutedForeground,
                                                            ),
                                                          ),
                                                    )
                                            : Container(
                                                width: 76,
                                                height: 46,
                                                color: colors.muted,
                                                child: Icon(
                                                  LucideIcons.image,
                                                  size: 18,
                                                  color: colors.mutedForeground,
                                                ),
                                              ),
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    flex: 3,
                                    child: Padding(
                                      padding: const EdgeInsets.only(right: 12),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            run.mediaId(slot),
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.small
                                                .copyWith(
                                                  fontWeight: FontWeight.w600,
                                                ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            listingId.isNotEmpty
                                                ? '${run.title} · Listing $listingId'
                                                : run.title,
                                            overflow: TextOverflow.ellipsis,
                                            style: theme.textTheme.muted,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                  Expanded(
                                    flex: 2,
                                    child: Text(
                                      variants
                                          .map(
                                            (v) =>
                                                '${v.name} (${v.width}×${v.height})',
                                          )
                                          .join(' · '),
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.small,
                                    ),
                                  ),
                                  SizedBox(
                                    width: 140,
                                    child: Align(
                                      alignment: Alignment.centerLeft,
                                      child: ShadBadge.secondary(
                                        child: Text(run.status),
                                      ),
                                    ),
                                  ),
                                  SizedBox(
                                    width: 100,
                                    child: Align(
                                      alignment: Alignment.centerRight,
                                      child: ShadButton.outline(
                                        onPressed: () => _preview(run, slot),
                                        child: const Text('Preview'),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                ),
        ),
      ],
    );
  }

  static bool _matchesProcessedQuery(
    DesktopImageRun run,
    String slot,
    MediaReportRecord? record,
    String query,
  ) {
    if (run.title.toLowerCase().contains(query)) return true;
    if (run.mediaId(slot).toLowerCase().contains(query)) return true;
    if (run.listingId.toLowerCase().contains(query)) return true;
    if (run.sourceId.toLowerCase().contains(query)) return true;
    if (record != null) {
      if (record.listingId.toLowerCase().contains(query)) return true;
      if (record.sourceId.toLowerCase().contains(query)) return true;
      if (record.listingSlug.toLowerCase().contains(query)) return true;
    }
    return false;
  }

  void _preview(DesktopImageRun run, String slot) {
    final synced = run.status == 'Synced to production';
    showShadDialog<void>(
      context: context,
      builder: (context) => ShadDialog(
        title: Text(run.mediaId(slot)),
        description: Text(
          synced ? 'Synced to production · Remote preview' : 'Awaiting publication',
        ),
        child: SizedBox(
          width: 620,
          height: 470,
          child: ListView(
            children: [
              for (final variant in run.variants(slot)) ...[
                Text('${variant.name} · ${variant.width} × ${variant.height}'),
                Builder(
                  builder: (context) {
                    final remoteUrl = run.remoteUrl(slot, variant.name);
                    final useRemote =
                        (synced || !File(variant.path).existsSync()) &&
                        remoteUrl.isNotEmpty;
                    if (!useRemote) {
                      return Image.file(
                        File(variant.path),
                        height: 190,
                        fit: BoxFit.contain,
                        errorBuilder: (_, _, _) =>
                            const Text('Local file unavailable.'),
                      );
                    }
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          remoteUrl,
                          style: ShadTheme.of(context).textTheme.muted,
                        ),
                        const SizedBox(height: 6),
                        Image.network(
                          remoteUrl,
                          height: 190,
                          fit: BoxFit.contain,
                          errorBuilder: (_, _, _) =>
                              const Text('Remote image unavailable.'),
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 12),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildList(ShadThemeData theme, MediaReportPage? report) {
    final records = _records.where((record) {
      final status =
          _runs[DesktopImageRuns.keyFor(_feedFor(record), record)]?.status;
      return status != 'Processed locally' && status != 'Synced to production';
    }).toList();
    final keys = records.map((record) => (record.provider, record.sourceId));
    final selected = keys.where(_selected.contains).length;
    final allSelected = records.isNotEmpty && selected == records.length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (!_history) ...[
              ShadCheckbox(
                value: allSelected,
                enabled: !_busy && records.isNotEmpty,
                label: Text('$selected selected'),
                onChanged: (checked) => setState(() {
                  _selected.clear();
                  if (checked) _selected.addAll(keys);
                }),
              ),
              if (selected > 0 || _bucketRunning || _running != null) ...[
                ShadButton.outline(
                  enabled:
                      !_busy &&
                      !_bucketRunning &&
                      _running == null &&
                      widget.runs != null &&
                      records.isNotEmpty,
                  onPressed: _startBucket,
                  leading: const Icon(LucideIcons.play, size: 15),
                  child: const Text('Process'),
                ),
                ShadButton.outline(
                  enabled: _manualRun && _running != null && !_stopRequested,
                  onPressed: () => setState(() => _pauseRequested = true),
                  leading: const Icon(LucideIcons.pause, size: 15),
                  child: const Text('Pause'),
                ),
                const ShadButton.outline(
                  enabled: false,
                  leading: Icon(LucideIcons.trash2, size: 15),
                  child: Text('Remove'),
                ),
              ],
            ],
            ShadSelect<String>(
              initialValue: _feed?.name ?? 'all',
              enabled: !_busy,
              onChanged: (value) {
                if (value == null) return;
                final next = value == 'all'
                    ? null
                    : MediaFeed.values.firstWhere((f) => f.name == value);
                _applyFilters(() => _feed = next);
              },
              options: [
                const ShadOption(value: 'all', child: Text('All')),
                for (final feed in MediaFeed.values)
                  ShadOption(value: feed.name, child: Text(feed.label)),
              ],
              selectedOptionBuilder: (_, value) => Text(
                value == 'all'
                    ? 'All'
                    : MediaFeed.values.firstWhere((f) => f.name == value).label,
              ),
            ),
            ShadSelect<String>(
              initialValue: _sort,
              enabled: !_busy,
              onChanged: (value) {
                if (value != null) _applyFilters(() => _sort = value);
              },
              options: const [
                ShadOption(value: 'newest', child: Text('Newest first')),
                ShadOption(value: 'oldest', child: Text('Oldest first')),
                ShadOption(value: 'source', child: Text('Source ID')),
              ],
              selectedOptionBuilder: (_, value) => Text(switch (value) {
                'oldest' => 'Oldest first',
                'source' => 'Source ID',
                _ => 'Newest first',
              }),
            ),
            SizedBox(
              width: 240,
              child: ShadInput(
                controller: _searchController,
                enabled: !_busy,
                maxLength: 100,
                placeholder: const Text('Search source ID or title'),
                onSubmitted: (value) => _applyFilters(() => _search = value),
              ),
            ),
            ShadButton.outline(
              onPressed: _busy
                  ? null
                  : () => _applyFilters(() => _search = _searchController.text),
              child: const Text('Search'),
            ),
            ShadButton.outline(
              onPressed: _busy ? null : _load,
              leading: const Icon(LucideIcons.refreshCw, size: 15),
              child: const Text('Refresh'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Expanded(
          child: ShadCard(
            padding: EdgeInsets.zero,
            child: report == null || records.isEmpty
                ? Center(
                    child: Text(
                      _busy
                          ? 'Reading production…'
                          : report == null
                          ? 'Load the production report.'
                          : 'No listings match these filters.',
                    ),
                  )
                : LayoutBuilder(
                    builder: (context, constraints) => SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: SizedBox(
                        width: math.max(constraints.maxWidth, 970.0),
                        height: constraints.maxHeight,
                        child: Column(
                          children: [
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                vertical: 14,
                                horizontal: 14,
                              ),
                              child: DefaultTextStyle(
                                style: theme.textTheme.muted.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                                child: Row(
                                  children: [
                                    if (!_history) const SizedBox(width: 28),
                                    const Expanded(
                                      flex: 2,
                                      child: Text('Media'),
                                    ),
                                    const Expanded(
                                      flex: 4,
                                      child: Text('Business / Listing'),
                                    ),
                                    const Expanded(
                                      flex: 2,
                                      child: Text('Source URL'),
                                    ),
                                    const Expanded(
                                      flex: 2,
                                      child: Text('Status'),
                                    ),
                                    if (!_history)
                                      const SizedBox(
                                        width: 112,
                                        child: Padding(
                                          padding: EdgeInsets.only(right: 6),
                                          child: Text(
                                            'Actions',
                                            textAlign: TextAlign.right,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                            const ShadSeparator.horizontal(),
                            Expanded(
                              child: ListView.separated(
                                controller: _scrollController,
                                itemCount:
                                    records.length + (_loadingMore ? 1 : 0),
                                separatorBuilder: (_, _) =>
                                    const ShadSeparator.horizontal(),
                                itemBuilder: (_, index) {
                                  if (index >= records.length) {
                                    return Padding(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 16,
                                      ),
                                      child: Center(
                                        child: Text(
                                          'Loading next 20…',
                                          style: theme.textTheme.muted,
                                        ),
                                      ),
                                    );
                                  }
                                  final record = records[index];
                                  final feed = _feedFor(record);
                                  final keyForRun = DesktopImageRuns.keyFor(
                                    feed,
                                    record,
                                  );
                                  final run = _runs[keyForRun];
                                  final active = _running == keyForRun;
                                  final key = (
                                    record.provider,
                                    record.sourceId,
                                  );
                                  return Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 12,
                                      horizontal: 14,
                                    ),
                                    child: Row(
                                      children: [
                                        if (!_history)
                                          SizedBox(
                                            width: 28,
                                            child: Align(
                                              alignment: Alignment.centerLeft,
                                              child: ShadCheckbox(
                                                value: _selected.contains(key),
                                                enabled: !_busy,
                                                onChanged: (checked) =>
                                                    setState(() {
                                                      if (checked) {
                                                        _selected.add(key);
                                                      } else {
                                                        _selected.remove(key);
                                                      }
                                                    }),
                                              ),
                                            ),
                                          ),
                                        Expanded(
                                          flex: 2,
                                          child: Row(
                                            children: [
                                              Icon(
                                                LucideIcons.image,
                                                size: 19,
                                                color:
                                                    theme.colorScheme.primary,
                                              ),
                                              const SizedBox(width: 8),
                                              Expanded(
                                                child: _rowText(
                                                  theme,
                                                  record.sourceId,
                                                  record.provider,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                        Expanded(
                                          flex: 4,
                                          child: _rowText(
                                            theme,
                                            record.listingSlug.isEmpty
                                                ? 'Listing'
                                                : record.listingSlug.replaceAll(
                                                    '-',
                                                    ' ',
                                                  ),
                                            record.listingId.isEmpty
                                                ? feed.label
                                                : '${feed.label} · Listing ${record.listingId}',
                                          ),
                                        ),
                                        Expanded(
                                          flex: 2,
                                          child: Align(
                                            alignment: Alignment.centerLeft,
                                            child: ShadButton.ghost(
                                              onPressed: _busy
                                                  ? null
                                                  : () => _showSource(record),
                                              size: ShadButtonSize.sm,
                                              child: const Text('View'),
                                            ),
                                          ),
                                        ),
                                        Expanded(
                                          flex: 2,
                                          child: _queuedKeys.contains(keyForRun)
                                              ? Text(
                                                  widget.runs!.originalsReady((
                                                        feed: feed,
                                                        record: record,
                                                      ))
                                                      ? 'Ready in queue'
                                                      : 'Queued for download',
                                                )
                                              : run == null ||
                                                    run.status == 'Pending'
                                              ? _status(theme, record)
                                              : Column(
                                                  crossAxisAlignment:
                                                      CrossAxisAlignment.start,
                                                  children: [
                                                    Text(
                                                      active &&
                                                              _pauseRequested &&
                                                              !_stopRequested
                                                          ? 'Pausing'
                                                          : !active &&
                                                                run.status ==
                                                                    'Processing'
                                                          ? 'Paused'
                                                          : run.status,
                                                    ),
                                                    Text(
                                                      '${run.completed}/${run.expected} locally',
                                                    ),
                                                    if (run.error
                                                        case final error?)
                                                      Text(
                                                        error,
                                                        maxLines: 2,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                      ),
                                                  ],
                                                ),
                                        ),
                                        if (!_history)
                                          SizedBox(
                                            width: 112,
                                            child: Padding(
                                              padding: const EdgeInsets.only(
                                                right: 6,
                                              ),
                                              child: Row(
                                                mainAxisAlignment:
                                                    MainAxisAlignment.end,
                                                children: [
                                                  ShadTooltip(
                                                    builder: (_) => Text(
                                                      active
                                                          ? 'Pause after current image'
                                                          : (_bucketRunning
                                                                ? 'Add to queue'
                                                                : 'Process now on this PC'),
                                                    ),
                                                    child: ShadIconButton.outline(
                                                      key: ValueKey((
                                                        'row-play',
                                                        record.provider,
                                                        record.sourceId,
                                                      )),
                                                      onPressed: active
                                                          ? ((_pauseRequested ||
                                                                    _stopRequested ||
                                                                    !_manualRun)
                                                                ? null
                                                                : () => setState(
                                                                    () =>
                                                                        _pauseRequested =
                                                                            true,
                                                                  ))
                                                          : (_stopRequested ||
                                                                    _pauseRequested ||
                                                                    _queuedKeys
                                                                            .length >=
                                                                        _bucketLimit ||
                                                                    _queuedKeys
                                                                        .contains(
                                                                          keyForRun,
                                                                        ) ||
                                                                    _admittedKeys
                                                                        .contains(
                                                                          keyForRun,
                                                                        ) ||
                                                                    _busy ||
                                                                    widget.runs ==
                                                                        null ||
                                                                    record.status ==
                                                                        'Processing on server'
                                                                ? null
                                                                : () => unawaited(
                                                                    _process(
                                                                      record,
                                                                    ),
                                                                  )),
                                                      icon: Icon(
                                                        active
                                                            ? LucideIcons.pause
                                                            : LucideIcons.play,
                                                        size: 14,
                                                      ),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 6),
                                                  ShadTooltip(
                                                    builder: (_) =>
                                                        const Text('Upload'),
                                                    child:
                                                        const ShadIconButton.outline(
                                                          enabled: false,
                                                          icon: Icon(
                                                            LucideIcons.upload,
                                                            size: 14,
                                                          ),
                                                        ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
          ),
        ),
        if (report != null)
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                'Showing ${records.length} of ${report.total}',
                style: theme.textTheme.muted,
              ),
              if (_loadingMore)
                Text('Loading more…', style: theme.textTheme.muted)
              else if (_hasMore)
                Text(
                  'Scroll down to load 20 more',
                  style: theme.textTheme.muted,
                ),
            ],
          ),
      ],
    );
  }

  Widget _rowText(ShadThemeData theme, String title, String detail) => Padding(
    padding: const EdgeInsets.only(right: 10),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.small.copyWith(fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 3),
        Text(
          detail,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.muted,
        ),
      ],
    ),
  );

  Widget _status(ShadThemeData theme, MediaReportRecord record) {
    final (icon, color) = switch (record.status) {
      'Ready' => (LucideIcons.circleCheck, const Color(0xFF22C55E)),
      'Processing on server' => (
        LucideIcons.refreshCw,
        const Color(0xFF60A5FA),
      ),
      'Failed' => (LucideIcons.triangleAlert, theme.colorScheme.destructive),
      _ => (LucideIcons.clock, theme.colorScheme.primary),
    };
    final progress = record.expected > 0
        ? (record.ready / record.expected).clamp(0.0, 1.0)
        : 0.0;
    final pct = (progress * 100).round();

    return Padding(
      padding: const EdgeInsets.only(right: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ShadBadge.secondary(
            backgroundColor: color.withValues(alpha: .12),
            foregroundColor: color,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 12),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(record.status, overflow: TextOverflow.ellipsis),
                ),
              ],
            ),
          ),
          const SizedBox(height: 5),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 120),
            child: Row(
              children: [
                Text(
                  '$pct%',
                  style: theme.textTheme.small.copyWith(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(width: 6),
                Expanded(child: ShadProgress(value: progress, minHeight: 4)),
              ],
            ),
          ),
          const SizedBox(height: 2),
          Text(
            '${record.ready}/${record.expected} images ready',
            style: theme.textTheme.muted.copyWith(fontSize: 11),
          ),
        ],
      ),
    );
  }
}

class _KpiPill extends StatelessWidget {
  const _KpiPill({
    required this.icon,
    required this.iconColor,
    required this.value,
    required this.label,
  });

  final IconData icon;
  final Color iconColor;
  final String value;
  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return ShadCard(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 17, color: iconColor),
          const SizedBox(width: 9),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                value,
                style: theme.textTheme.small.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              Text(label, style: theme.textTheme.muted.copyWith(fontSize: 11)),
            ],
          ),
        ],
      ),
    );
  }
}
