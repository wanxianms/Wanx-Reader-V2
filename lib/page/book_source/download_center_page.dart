// [book-source] V2 download center: persisted task list with
// pause / resume / cancel / retry-failed and failure reasons.
import 'dart:async';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/page/book_source/download_manager.dart';
import 'package:anx_reader/page/book_source/download_task_detail_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class DownloadCenterPage extends ConsumerStatefulWidget {
  const DownloadCenterPage({super.key});

  @override
  ConsumerState<DownloadCenterPage> createState() =>
      _DownloadCenterPageState();
}

class _DownloadCenterPageState extends ConsumerState<DownloadCenterPage> {
  List<DownloadTaskRecord> _records = [];
  bool _loading = true;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _load();
    // Runtime progress lives in memory; poll persisted state so the
    // list stays truthful without a stream from the DAO.
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final records = await bookDownloadManager.listAllTasks();
      if (!mounted) return;
      setState(() {
        _records = records;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _statusLabel(DownloadTaskStatus s) => switch (s) {
        DownloadTaskStatus.queued => '等待中',
        DownloadTaskStatus.preparing => '准备中',
        DownloadTaskStatus.downloading => '下载中',
        DownloadTaskStatus.paused => '已暂停',
        DownloadTaskStatus.waitingRetry => '待重试',
        DownloadTaskStatus.building => '生成中',
        DownloadTaskStatus.validating => '校验中',
        DownloadTaskStatus.importing => '入库中',
        DownloadTaskStatus.completed => '已完成',
        DownloadTaskStatus.completedPartial => '部分完成',
        DownloadTaskStatus.failed => '失败',
        DownloadTaskStatus.cancelled => '已取消',
      };

  bool _isActive(DownloadTaskRecord r) {
    final runtime = bookDownloadManager.runtimeTaskFor(r);
    return runtime?.running ?? false;
  }

  Future<void> _resume(DownloadTaskRecord r,
      {bool retryFailedOnly = false}) async {
    await bookDownloadManager.resumeRecord(
      r,
      container: ProviderScope.containerOf(context, listen: false),
      retryFailedOnly: retryFailedOnly,
    );
    await _load();
  }

  Future<void> _delete(DownloadTaskRecord r) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除下载记录'),
        content: Text('删除《${r.bookName}》的下载记录和章节缓存？'
            '已加入书架的书不受影响。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (ok != true) return;
    await bookDownloadManager.deleteRecord(r);
    await _load();
  }

  Widget _actions(DownloadTaskRecord r) {
    final active = _isActive(r);
    final buttons = <Widget>[];
    if (active) {
      buttons.add(IconButton(
        icon: const Icon(Icons.arrow_upward),
        tooltip: '提高优先级',
        onPressed: () async {
          await bookDownloadManager.setPriority(r, r.priority + 1);
          await _load();
        },
      ));
      buttons.add(IconButton(
        icon: const Icon(Icons.pause),
        tooltip: '暂停',
        onPressed: () {
          bookDownloadManager.pauseRecord(r);
          _load();
        },
      ));
      buttons.add(IconButton(
        icon: const Icon(Icons.close),
        tooltip: '取消',
        onPressed: () {
          bookDownloadManager.cancelRecord(r);
          _load();
        },
      ));
    } else {
      if (r.status == DownloadTaskStatus.paused ||
          r.status == DownloadTaskStatus.waitingRetry ||
          r.status == DownloadTaskStatus.failed ||
          r.status == DownloadTaskStatus.cancelled) {
        buttons.add(IconButton(
          icon: const Icon(Icons.play_arrow),
          tooltip: '继续下载',
          onPressed: () => _resume(r),
        ));
      }
      if (r.failedChapters > 0 &&
          r.status != DownloadTaskStatus.completed) {
        buttons.add(IconButton(
          icon: const Icon(Icons.refresh),
          tooltip: '重试失败章节',
          onPressed: () => _resume(r, retryFailedOnly: true),
        ));
      }
      buttons.add(IconButton(
        icon: const Icon(Icons.arrow_upward),
        tooltip: '提高优先级',
        onPressed: () async {
          await bookDownloadManager.setPriority(r, r.priority + 1);
          await _load();
        },
      ));
      buttons.add(IconButton(
        icon: const Icon(Icons.arrow_downward),
        tooltip: '降低优先级',
        onPressed: () async {
          await bookDownloadManager.setPriority(r, r.priority - 1);
          await _load();
        },
      ));
      buttons.add(IconButton(
        icon: const Icon(Icons.delete_outline),
        tooltip: '删除记录',
        onPressed: () => _delete(r),
      ));
    }
    return Row(mainAxisSize: MainAxisSize.min, children: buttons);
  }


  Future<void> _scanOrphans() async {
    final report = await bookDownloadManager.scanOrphans();
    if (!mounted) return;
    if (report.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('没有发现孤儿文件')));
      return;
    }
    final mb = (report.totalBytes / 1024 / 1024).toStringAsFixed(1);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清理孤儿文件'),
        content: Text('发现 ${report.count} 项未被引用的文件，共约 $mb MB。'
            '只清理 24 小时以前的文件，书架书籍不受影响。确定清理？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          TextButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('清理')),
        ],
      ),
    );
    if (ok != true) return;
    final removed = await bookDownloadManager.cleanupOrphans(report);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已清理 $removed 项孤儿文件')));
  }

  Widget _settingsBar() {
    final prefs = Prefs();
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 12, 12, 6),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        child: Column(
          children: [
            Row(
              children: [
                const Text('全局并发'),
                Expanded(
                  child: Slider(
                    value: prefs.downloadConcurrency.toDouble(),
                    min: 1,
                    max: 10,
                    divisions: 9,
                    label: '${prefs.downloadConcurrency}',
                    onChanged: (v) =>
                        setState(() => prefs.downloadConcurrency = v.round()),
                  ),
                ),
                Text('${prefs.downloadConcurrency}'),
                IconButton(
                  icon: const Icon(Icons.cleaning_services_outlined),
                  tooltip: '扫描孤儿文件',
                  onPressed: _scanOrphans,
                ),
              ],
            ),
            Row(
              children: [
                const Text('单源并发'),
                Expanded(
                  child: Slider(
                    value: prefs.downloadPerSourceConcurrency.toDouble(),
                    min: 1,
                    max: 5,
                    divisions: 4,
                    label: '${prefs.downloadPerSourceConcurrency}',
                    onChanged: (v) => setState(
                        () => prefs.downloadPerSourceConcurrency = v.round()),
                  ),
                ),
                Text('${prefs.downloadPerSourceConcurrency}'),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_records.isEmpty) {
      return Column(
        children: [
          _settingsBar(),
          const Expanded(
            child: Center(
              child: Text('暂无下载任务\n在找书或发现里打开书籍详情即可下载',
                  textAlign: TextAlign.center),
            ),
          ),
        ],
      );
    }
    return Column(
      children: [
        _settingsBar(),
        Expanded(
          child: RefreshIndicator(
      onRefresh: _load,
      child: ListView.builder(
        itemCount: _records.length,
        itemBuilder: (context, i) {
          final r = _records[i];
          final runtime = bookDownloadManager.runtimeTaskFor(r);
          final done = runtime?.running == true
              ? runtime!.done
              : r.completedChapters + r.failedChapters;
          final failed =
              runtime?.running == true ? runtime!.failed : r.failedChapters;
          final total = r.totalChapters;
          final progress = total == 0 ? 0.0 : done / total;
          final error = runtime?.error ?? r.errorMessage;
          return Card(
            margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: InkWell(
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => DownloadTaskDetailPage(record: r),
                ),
              ),
              child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          r.bookName.isEmpty ? '未命名书籍' : r.bookName,
                          style: Theme.of(context).textTheme.titleMedium,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Chip(
                        label: Text(_statusLabel(
                            runtime?.running == true
                                ? runtime!.status
                                : r.status)),
                        visualDensity: VisualDensity.compact,
                      ),
                      _actions(r),
                    ],
                  ),
                  Text([if (r.author.isNotEmpty) r.author, '优先级 ${r.priority}'].join(' · ')),
                  const SizedBox(height: 8),
                  LinearProgressIndicator(value: progress.clamp(0, 1)),
                  const SizedBox(height: 4),
                  Text('$done/$total 章'
                      '${failed > 0 ? ' · $failed 章失败' : ''}'),
                  if (error != null && error.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        error,
                        style: TextStyle(
                            color: Theme.of(context).colorScheme.error),
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
              ),
            ),
          );
        },
      ),
          ),
        ),
      ],
    );
  }
}
