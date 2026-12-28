// [book-source] V2 download task detail: header summary, chapter
// status filter / search / reverse order, per-chapter status list,
// and opening the finished book.
import 'dart:async';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/dao/book.dart' show bookDao;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_source/book_source_ui.dart';
import 'package:anx_reader/page/book_source/download_manager.dart';
import 'package:anx_reader/service/book.dart' show pushToReadingPage;
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

enum _ChapterFilter { all, failed, succeeded, pending, skipped }

extension on _ChapterFilter {
  String get label => switch (this) {
        _ChapterFilter.all => '全部',
        _ChapterFilter.failed => '失败',
        _ChapterFilter.succeeded => '已完成',
        _ChapterFilter.pending => '待下载',
        _ChapterFilter.skipped => '已跳过',
      };

  bool matches(DownloadChapterRecord c) => switch (this) {
        _ChapterFilter.all => true,
        _ChapterFilter.failed =>
          c.status == DownloadChapterStatus.failed,
        _ChapterFilter.succeeded =>
          c.status == DownloadChapterStatus.succeeded,
        _ChapterFilter.pending =>
          c.status == DownloadChapterStatus.pending ||
              c.status == DownloadChapterStatus.downloading,
        _ChapterFilter.skipped =>
          c.status == DownloadChapterStatus.skipped,
      };
}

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
  String? _loadError;
  _ChapterFilter _filter = _ChapterFilter.all;
  bool _reversed = false;
  final _searchController = TextEditingController();
  String _query = '';
  Book? _libraryBook;
  bool _libraryResolved = false;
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
    _searchController.dispose();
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
        _loadError = null;
      });
      _resolveLibraryBook();
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = '$e';
        });
      }
    }
  }

  Future<void> _resolveLibraryBook() async {
    final record = _record ?? widget.record;
    final done = record.status == DownloadTaskStatus.completed ||
        record.status == DownloadTaskStatus.completedPartial;
    if (!done || _libraryResolved) return;
    Book? book;
    try {
      final id = int.tryParse(record.finalBookId ?? '');
      if (id != null) {
        final found = await bookDao.selectBookById(id);
        if (!found.isDeleted) book = found;
      }
    } catch (_) {
      book = null;
    }
    if (!mounted) return;
    setState(() {
      _libraryBook = book;
      _libraryResolved = true;
    });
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

  Future<void> _confirmPartial() async {
    final record = _record;
    if (record == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('确认部分入库'),
        content: Text('有 ${record.failedChapters} 章下载失败，'
            '成功 ${record.completedChapters} 章。确认先把已下载部分加入书架？'
            '之后仍可重试失败章节补齐。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认入库')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await bookDownloadManager.confirmPartialAndResume(
      record,
      container: ProviderScope.containerOf(context, listen: false),
    );
    await _load();
  }

  Widget _header(BuildContext context, DownloadTaskRecord record,
      DownloadTaskStatus status, int doneCount, int failedCount) {
    final theme = Theme.of(context);
    final title = record.bookName.isEmpty ? '未命名书籍' : record.bookName;
    final total = _chapters.isNotEmpty
        ? _chapters.length
        : record.totalChapters;
    final progress = total == 0 ? 0.0 : (doneCount + failedCount) / total;
    final updated = record.updatedAt > 0
        ? DateTime.fromMillisecondsSinceEpoch(record.updatedAt)
        : null;
    final active = bookDownloadManager.runtimeTaskFor(record)?.running ??
        false;
    return Card(
      margin: const EdgeInsets.only(
          left: WanxSpace.page,
          top: WanxSpace.md,
          right: WanxSpace.page,
          bottom: WanxSpace.sm,
      ),
      child: Padding(
        padding: const EdgeInsets.all(WanxSpace.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                WanxCover(
                  title: title,
                  imageUrl: record.coverUrl,
                  width: 64,
                  height: 88,
                  semanticLabel: '《$title》封面',
                ),
                const SizedBox(width: WanxSpace.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Semantics(
                        header: true,
                        child: Text(
                          title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                      if (record.author.isNotEmpty) ...[
                        const SizedBox(height: WanxSpace.xs),
                        WanxMetaLine(
                            icon: Icons.person_outline,
                            text: record.author),
                      ],
                      const SizedBox(height: WanxSpace.sm),
                      Wrap(
                        spacing: WanxSpace.sm,
                        runSpacing: WanxSpace.xs,
                        children: [
                          WanxStatusChip(
                            label: downloadStatusLabel(status),
                            icon: downloadStatusIcon(status),
                            tone: downloadStatusTone(status),
                          ),
                          if (record.sourceName.isNotEmpty)
                            WanxStatusChip(
                              label: record.sourceName,
                              icon: Icons.rss_feed,
                              tone: WanxTone.info,
                            ),
                          if (updated != null)
                            WanxStatusChip(
                              label: '更新 ${wanxRelativeTime(updated)}',
                              icon: Icons.update,
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: WanxSpace.md),
            WanxProgressBar(
              value: progress,
              semanticLabel: '任务进度',
              tone: downloadStatusTone(status),
            ),
            const SizedBox(height: WanxSpace.xs),
            Semantics(
              liveRegion: active,
              child: Text(
                '共 $total 章 · 已完成 $doneCount 章'
                '${failedCount > 0 ? ' · 失败 $failedCount 章' : ''}'
                ' · ${(progress.clamp(0, 1) * 100).round()}%',
                style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant),
              ),
            ),
            if (displayDownloadError(record.errorCode, record.errorMessage)
                .isNotEmpty) ...[
              const SizedBox(height: WanxSpace.sm),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.error_outline,
                      size: WanxIconSize.xs, color: theme.colorScheme.error),
                  const SizedBox(width: WanxSpace.xs),
                  Expanded(
                    child: SelectableText(
                      displayDownloadError(
                          record.errorCode, record.errorMessage),
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: theme.colorScheme.error),
                    ),
                  ),
                ],
              ),
            ],
            const SizedBox(height: WanxSpace.md),
            Row(
              children: [
                if (active) ...[
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () {
                        bookDownloadManager.pauseRecord(record);
                        _load();
                      },
                      icon: const Icon(Icons.pause),
                      label: const Text('暂停'),
                    ),
                  ),
                  const SizedBox(width: WanxSpace.sm),
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: () {
                        bookDownloadManager.cancelRecord(record);
                        _load();
                      },
                      icon: const Icon(Icons.close),
                      label: const Text('取消'),
                    ),
                  ),
                ] else if (status == DownloadTaskStatus.completed ||
                    status == DownloadTaskStatus.completedPartial) ...[
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _libraryBook == null
                          ? null
                          : () => pushToReadingPage(
                              ref, context, _libraryBook!),
                      icon: const Icon(Icons.menu_book_outlined),
                      label: Text(_libraryBook != null
                          ? '打开书籍'
                          : _libraryResolved
                              ? '书架书籍已不存在'
                              : '打开书籍'),
                    ),
                  ),
                  if (failedCount > 0) ...[
                    const SizedBox(width: WanxSpace.sm),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => _resume(retryFailedOnly: true),
                        icon: const Icon(Icons.refresh),
                        label: Text('重试失败 $failedCount 章'),
                      ),
                    ),
                  ],
                ] else ...[
                  if (status == DownloadTaskStatus.paused ||
                      status == DownloadTaskStatus.waitingRetry ||
                      status == DownloadTaskStatus.failed ||
                      status == DownloadTaskStatus.cancelled)
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: () => _resume(),
                        icon: const Icon(Icons.play_arrow),
                        label: const Text('继续下载'),
                      ),
                    ),
                  if (failedCount > 0) ...[
                    const SizedBox(width: WanxSpace.sm),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => _resume(retryFailedOnly: true),
                        icon: const Icon(Icons.refresh),
                        label: Text('重试失败 $failedCount 章',
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                      ),
                    ),
                  ],
                  if (failedCount > 0 &&
                      doneCount > 0 &&
                      !record.userConfirmedPartial &&
                      status == DownloadTaskStatus.waitingRetry) ...[
                    const SizedBox(width: WanxSpace.sm),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _confirmPartial,
                        icon: const Icon(Icons.check_circle_outline),
                        label: const Text('确认部分入库',
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                      ),
                    ),
                  ],
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final record = _record ?? widget.record;
    final runtime = bookDownloadManager.runtimeTaskFor(record);
    final status =
        runtime?.running == true ? runtime!.status : record.status;
    final failedCount =
        _chapters.where((c) => c.status == DownloadChapterStatus.failed).length;
    final doneCount = _chapters
        .where((c) => c.status == DownloadChapterStatus.succeeded)
        .length;
    final query = _query.trim().toLowerCase();
    var visible = _chapters
        .where((c) =>
            _filter.matches(c) &&
            (query.isEmpty ||
                c.chapterTitle.toLowerCase().contains(query)))
        .toList();
    if (_reversed) visible = visible.reversed.toList();

    return Scaffold(
      appBar: AppBar(
        title: Text(record.bookName.isEmpty ? '下载任务' : record.bookName,
            maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      body: _loading
          ? const WanxStateView(
              icon: Icons.hourglass_top_outlined,
              title: '正在加载任务详情…',
            )
          : _loadError != null && _chapters.isEmpty
              ? WanxStateView(
                  icon: Icons.error_outline,
                  title: '任务详情加载失败',
                  message: _loadError!,
                  tone: WanxTone.danger,
                  primaryLabel: '重试',
                  onPrimary: _load,
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Flexible + scroll: at large text sizes the
                    // header scrolls internally instead of pushing
                    // the chapter list off screen / overflowing.
                    Flexible(
                      child: SingleChildScrollView(
                        child: _header(
                            context, record, status, doneCount, failedCount),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: WanxSpace.page),
                      child: Row(
                        children: [
                          Expanded(
                            child: WanxSearchField(
                              controller: _searchController,
                              hintText: '搜索章节标题',
                              semanticLabel: '搜索任务章节',
                              onChanged: (value) =>
                                  setState(() => _query = value),
                            ),
                          ),
                          const SizedBox(width: WanxSpace.sm),
                          Semantics(
                            button: true,
                            label:
                                _reversed ? '当前倒序，切换为正序' : '当前正序，切换为倒序',
                            child: ExcludeSemantics(
                              child: OutlinedButton.icon(
                                onPressed: () =>
                                    setState(() => _reversed = !_reversed),
                                icon: Icon(_reversed
                                    ? Icons.arrow_upward
                                    : Icons.arrow_downward),
                                label: Text(_reversed ? '倒序' : '正序'),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    WanxFilterBar<_ChapterFilter>(
                      semanticLabel: '按章节状态筛选',
                      selected: _filter,
                      onSelected: (value) =>
                          setState(() => _filter = value),
                      options: [
                        for (final filter in _ChapterFilter.values)
                          WanxFilterOption(
                            value: filter,
                            label: filter.label,
                            count:
                                _chapters.where(filter.matches).length,
                          ),
                      ],
                    ),
                    Expanded(
                      child: _chapters.isEmpty
                          ? const WanxStateView(
                              icon: Icons.format_list_bulleted,
                              title: '暂无章节记录',
                              message: '任务开始后，每章的下载状态会记录在这里。',
                              compact: true,
                            )
                          : visible.isEmpty
                              ? WanxStateView(
                                  icon: Icons.filter_alt_off,
                                  title: '没有符合条件的章节',
                                  message: '换个状态筛选或清除搜索词再试。',
                                  compact: true,
                                  primaryLabel: '清除筛选',
                                  onPrimary: () => setState(() {
                                    _filter = _ChapterFilter.all;
                                    _query = '';
                                    _searchController.clear();
                                  }),
                                )
                              : ListView.builder(
                                  padding: const EdgeInsets.only(
                                      bottom: WanxSpace.xl),
                                  itemCount: visible.length,
                                  itemBuilder: (context, i) {
                                    final c = visible[i];
                                    final title = c.chapterTitle.isEmpty
                                        ? '第 ${c.chapterIndex + 1} 章'
                                        : c.chapterTitle;
                                    final detail = [
                                      chapterStatusLabel(c.status),
                                      if (c.isVip) 'VIP',
                                      if (c.retryCount > 0)
                                        '重试 ${c.retryCount} 次',
                                      if (displayDownloadError(
                                              c.errorCode, c.errorMessage)
                                          .isNotEmpty)
                                        displayDownloadError(
                                            c.errorCode, c.errorMessage),
                                    ].join(' · ');
                                    return Semantics(
                                      label: '第 ${c.chapterIndex + 1} 章 '
                                          '$title，$detail',
                                      child: ExcludeSemantics(
                                        child: ListTile(
                                          leading: Icon(
                                            chapterStatusIcon(c),
                                            color: chapterStatusTone(c.status)
                                                .foreground(Theme.of(context)
                                                    .colorScheme),
                                          ),
                                          title: Text(
                                            title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: c.isVolume
                                                ? const TextStyle(
                                                    fontWeight:
                                                        FontWeight.w700)
                                                : null,
                                          ),
                                          subtitle: Text(detail,
                                              maxLines: 2,
                                              overflow:
                                                  TextOverflow.ellipsis),
                                          trailing: WanxStatusChip(
                                            label:
                                                chapterStatusLabel(c.status),
                                            tone: chapterStatusTone(c.status),
                                          ),
                                        ),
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
