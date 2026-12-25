// [book-source] V2 download task detail: per-chapter status list.
import 'dart:async';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/page/book_source/download_manager.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class DownloadTaskDetailPage extends ConsumerStatefulWidget {
  const DownloadTaskDetailPage({super.key, required this.record});
  final DownloadTaskRecord record;

  @override
  ConsumerState<DownloadTaskDetailPage> createState() =>
      _DownloadTaskDetailPageState();
}

class _DownloadTaskDetailPageState
    extends ConsumerState<DownloadTaskDetailPage> {
  List<DownloadChapterRecord> _chapters = [];
  DownloadTaskRecord? _record;
  bool _loading = true;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _record = widget.record;
    _load();
    _timer = Timer.periodic(const Duration(seconds: 2), (_) => _load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final all = await bookDownloadManager.listAllTasks();
      final chapters =
          await bookDownloadManager.listChapters(widget.record);
      if (!mounted) return;
      setState(() {
        _chapters = chapters;
        for (final r in all) {
          if (r.id == widget.record.id) _record = r;
        }
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _chapterLabel(DownloadChapterStatus s) => switch (s) {
        DownloadChapterStatus.pending => '待下载',
        DownloadChapterStatus.downloading => '下载中',
        DownloadChapterStatus.succeeded => '已完成',
        DownloadChapterStatus.failed => '失败',
        DownloadChapterStatus.skipped => '已跳过',
      };

  IconData _chapterIcon(DownloadChapterRecord c) {
    if (c.isVolume) return Icons.folder_outlined;
    return switch (c.status) {
      DownloadChapterStatus.succeeded => Icons.check_circle_outline,
      DownloadChapterStatus.failed => Icons.error_outline,
      DownloadChapterStatus.downloading => Icons.downloading,
      DownloadChapterStatus.skipped => Icons.skip_next_outlined,
      DownloadChapterStatus.pending => Icons.schedule_outlined,
    };
  }

  Future<void> _resume({bool retryFailedOnly = false}) async {
    final record = _record;
    if (record == null) return;
    await bookDownloadManager.resumeRecord(
      record,
      container: ProviderScope.containerOf(context, listen: false),
      retryFailedOnly: retryFailedOnly,
    );
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final record = _record ?? widget.record;
    final runtime = bookDownloadManager.runtimeTaskFor(record);
    final active = runtime?.running ?? false;
    final failedCount =
        _chapters.where((c) => c.status == DownloadChapterStatus.failed).length;
    final doneCount = _chapters
        .where((c) => c.status == DownloadChapterStatus.succeeded)
        .length;
    return Scaffold(
      appBar: AppBar(
        title: Text(record.bookName.isEmpty ? '下载任务' : record.bookName,
            maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          if (active) ...[
            IconButton(
              icon: const Icon(Icons.pause),
              tooltip: '暂停',
              onPressed: () {
                bookDownloadManager.pauseRecord(record);
                _load();
              },
            ),
            IconButton(
              icon: const Icon(Icons.close),
              tooltip: '取消',
              onPressed: () {
                bookDownloadManager.cancelRecord(record);
                _load();
              },
            ),
          ] else ...[
            if (record.status == DownloadTaskStatus.paused ||
                record.status == DownloadTaskStatus.waitingRetry ||
                record.status == DownloadTaskStatus.failed ||
                record.status == DownloadTaskStatus.cancelled)
              IconButton(
                icon: const Icon(Icons.play_arrow),
                tooltip: '继续下载',
                onPressed: () => _resume(),
              ),
            if (failedCount > 0)
              IconButton(
                icon: const Icon(Icons.refresh),
                tooltip: '重试失败章节',
                onPressed: () => _resume(retryFailedOnly: true),
              ),
          ],
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                  child: Text(
                    '共 ${_chapters.length} 章 · 已完成 $doneCount 章'
                    '${failedCount > 0 ? ' · 失败 $failedCount 章' : ''}',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                if (record.errorMessage != null &&
                    record.errorMessage!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
                    child: Text(
                      record.errorMessage!,
                      style:
                          TextStyle(color: Theme.of(context).colorScheme.error),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                Expanded(
                  child: _chapters.isEmpty
                      ? const Center(child: Text('暂无章节记录'))
                      : ListView.builder(
                          itemCount: _chapters.length,
                          itemBuilder: (context, i) {
                            final c = _chapters[i];
                            final subtitle = [
                              _chapterLabel(c.status),
                              if (c.isVip) 'VIP',
                              if (c.retryCount > 0) '重试 ${c.retryCount} 次',
                              if (c.errorMessage != null &&
                                  c.errorMessage!.isNotEmpty)
                                c.errorMessage!,
                            ].join(' · ');
                            return ListTile(
                              dense: true,
                              leading: Icon(
                                _chapterIcon(c),
                                color: c.status == DownloadChapterStatus.failed
                                    ? Theme.of(context).colorScheme.error
                                    : null,
                              ),
                              title: Text(
                                c.chapterTitle.isEmpty
                                    ? '第 ${c.chapterIndex + 1} 章'
                                    : c.chapterTitle,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: c.isVolume
                                    ? const TextStyle(
                                        fontWeight: FontWeight.bold)
                                    : null,
                              ),
                              subtitle: Text(subtitle,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis),
                            );
                          },
                        ),
                ),
              ],
            ),
    );
  }
}
