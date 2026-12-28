// [book-source] V2 download center: persisted task list grouped /
// filtered by status, with cover, source, update time, pause /
// resume / cancel / retry-failed, failure reasons, and opening the
// finished book straight from the task.
import 'dart:async';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/dao/book.dart' show bookDao;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_source/book_source_ui.dart';
import 'package:anx_reader/page/book_source/download_manager.dart';
import 'package:anx_reader/page/book_source/download_task_detail_page.dart';
import 'package:anx_reader/service/book.dart' show pushToReadingPage;
import 'package:anx_reader/service/download_storage.dart';
import 'package:anx_reader/service/storage_space.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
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
  String? _loadError;
  DownloadGroup _group = DownloadGroup.all;
  Timer? _timer;
  bool _loadInFlight = false;

  /// Resolved bookshelf copies for completed tasks (finalBookId),
  /// keyed by task id. Null value = looked up, book gone.
  final Map<String, Book?> _libraryBooks = {};
  final Set<String> _resolvingBooks = {};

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
    if (_loadInFlight) return;
    _loadInFlight = true;
    try {
      // De-duplicated once here: filter counts, section counts and
      // cards all derive from this list, so they cannot disagree.
      final records =
          dedupeDownloadTasks(await bookDownloadManager.listAllTasks());
      if (!mounted) return;
      setState(() {
        _records = records;
        _loading = false;
        _loadError = null;
      });
      for (final record in records) {
        _resolveLibraryBook(record);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = '$e';
        });
      }
    } finally {
      _loadInFlight = false;
    }
  }

  /// Completed tasks open their bookshelf copy. Resolve lazily and
  /// cache; a deleted book resolves to null (button explains why).
  void _resolveLibraryBook(DownloadTaskRecord record) {
    final done = record.status == DownloadTaskStatus.completed ||
        record.status == DownloadTaskStatus.completedPartial;
    if (!done || _libraryBooks.containsKey(record.id)) return;
    if (!_resolvingBooks.add(record.id)) return;
    () async {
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
      _resolvingBooks.remove(record.id);
      if (!mounted) return;
      setState(() => _libraryBooks[record.id] = book);
    }();
  }

  bool _isActive(DownloadTaskRecord r) {
    final runtime = bookDownloadManager.runtimeTaskFor(r);
    return runtime?.running ?? false;
  }

  DownloadTaskStatus _effectiveStatus(DownloadTaskRecord r) {
    // Persisted terminal state wins over a stale runtime entry, so
    // a completed task always lands in the completed filter.
    if (r.status.isTerminal) return r.status;
    final runtime = bookDownloadManager.runtimeTaskFor(r);
    return runtime?.running == true ? runtime!.status : r.status;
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

  Future<void> _confirmPartial(DownloadTaskRecord r) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('确认部分入库'),
        content: Text('《${r.bookName}》有 ${r.failedChapters} 章下载失败，'
            '成功 ${r.completedChapters} 章。确认先把已下载部分加入书架？'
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
      r,
      container: ProviderScope.containerOf(context, listen: false),
    );
    await _load();
  }

  ButtonStyle _destructiveStyle(BuildContext context) =>
      FilledButton.styleFrom(
        backgroundColor: Theme.of(context).brightness == Brightness.dark
            ? WanxSemantic.destructiveFillDark
            : WanxSemantic.destructiveFillLight,
        foregroundColor: WanxSemantic.labelDark,
      );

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
          FilledButton(
              style: _destructiveStyle(context),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (ok != true) return;
    await bookDownloadManager.deleteRecord(r);
    _libraryBooks.remove(r.id);
    await _load();
  }

  Future<void> _scanOrphans() async {
    final report = await bookDownloadManager.scanOrphans();
    if (!mounted) return;
    if (report.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('没有发现无用缓存')));
      return;
    }
    final mb = (report.totalBytes / 1024 / 1024).toStringAsFixed(1);
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('清理无用缓存'),
        content: Text('发现 ${report.count} 项未被引用的文件，共约 $mb MB。'
            '只清理 24 小时以前的文件，书架书籍不受影响。确定清理？'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              style: _destructiveStyle(context),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('清理')),
        ],
      ),
    );
    if (ok != true) return;
    final removed = await bookDownloadManager.cleanupOrphans(report);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已清理 $removed 项无用缓存')));
  }

  /// Download-directory / temp-space management: sizes, free
  /// space, and confirmed cleanups (temp files, completed-task
  /// chapter cache, orphan files). Active tasks are never touched.
  Future<void> _showStorageManager() async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('下载空间管理'),
        content: SizedBox(
          width: double.maxFinite,
          child: StatefulBuilder(
            builder: (context, setDialogState) {
              return FutureBuilder<(DownloadStorageInfo, int?)>(
                future: () async {
                  final info =
                      await bookDownloadManager.downloadStorageInfo();
                  final free = await StorageSpace.freeBytes();
                  return (info, free);
                }(),
                builder: (context, snapshot) {
                  if (snapshot.hasError) {
                    return WanxStateView(
                      icon: Icons.error_outline,
                      title: '下载空间加载失败',
                      message: '${snapshot.error}',
                      tone: WanxTone.danger,
                      compact: true,
                    );
                  }
                  if (!snapshot.hasData) {
                    return Padding(
                      padding: const EdgeInsets.all(WanxSpace.xl),
                      child: Semantics(
                        liveRegion: true,
                        label: '正在加载下载空间',
                        child: const Center(
                          child: ExcludeSemantics(
                              child: CircularProgressIndicator()),
                        ),
                      ),
                    );
                  }
                  final (info, free) = snapshot.data!;
                  Widget row(String label, String value) => Padding(
                        padding: const EdgeInsets.symmetric(
                            vertical: WanxSpace.xs),
                        child: Row(
                          children: [
                            Expanded(child: Text(label)),
                            const SizedBox(width: WanxSpace.sm),
                            Flexible(
                              child: Text(value,
                                  textAlign: TextAlign.end,
                                  style: const TextStyle(
                                      fontWeight: FontWeight.w600)),
                            ),
                          ],
                        ),
                      );
                  Future<void> confirmAndRun(
                    String title,
                    String message,
                    Future<(int, int)> Function() run,
                    String doneLabel,
                  ) async {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (context) => AlertDialog(
                        title: Text(title),
                        content: Text(message),
                        actions: [
                          TextButton(
                              onPressed: () => Navigator.pop(context, false),
                              child: const Text('取消')),
                          FilledButton(
                              style: _destructiveStyle(context),
                              onPressed: () => Navigator.pop(context, true),
                              child: const Text('清理')),
                        ],
                      ),
                    );
                    if (ok != true || !context.mounted) return;
                    final (count, bytes) = await run();
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                        content: Text(
                            '$doneLabel $count 项，释放 ${formatStorageBytes(bytes)}')));
                    setDialogState(() {});
                  }

                  return SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        row('下载目录（章节缓存）',
                            formatStorageBytes(info.downloadsBytes)),
                        row('临时文件（${info.tempCount} 项）',
                            formatStorageBytes(info.tempBytes)),
                        row('已完成任务缓存（${info.completedCacheCount} 本）',
                            formatStorageBytes(info.completedCacheBytes)),
                        if (free != null)
                          row('设备可用空间', formatStorageBytes(free)),
                        const SizedBox(height: WanxSpace.md),
                        Wrap(
                          spacing: WanxSpace.sm,
                          runSpacing: WanxSpace.sm,
                          children: [
                            OutlinedButton.icon(
                              onPressed: info.tempCount == 0
                                  ? null
                                  : () => confirmAndRun(
                                        '清理临时文件',
                                        '删除 ${info.tempCount} 项未被引用的临时文件'
                                            '（约 ${formatStorageBytes(info.tempBytes)}）？'
                                            '正在下载的任务不受影响。',
                                        bookDownloadManager
                                            .cleanupDownloadTempFiles,
                                        '已清理临时文件',
                                      ),
                              icon: const Icon(Icons.cleaning_services),
                              label: const Text('清理临时文件'),
                            ),
                            OutlinedButton.icon(
                              onPressed: info.completedCacheCount == 0
                                  ? null
                                  : () => confirmAndRun(
                                        '清理已完成缓存',
                                        '删除 ${info.completedCacheCount} 本已完成书籍的章节缓存'
                                            '（约 ${formatStorageBytes(info.completedCacheBytes)}）？'
                                            '书架里的书不受影响，重新下载时需重新获取章节。',
                                        bookDownloadManager
                                            .cleanupCompletedDownloadCache,
                                        '已清理完成缓存',
                                      ),
                              icon: const Icon(Icons.folder_delete_outlined),
                              label: const Text('清理已完成缓存'),
                            ),
                            OutlinedButton.icon(
                              onPressed: () {
                                Navigator.pop(context);
                                _scanOrphans();
                              },
                              icon: const Icon(Icons.search),
                              label: const Text('扫描无用缓存'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  );
                },
              );
            },
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('关闭')),
        ],
      ),
    );
  }

  Widget _settingsBar() {
    final prefs = Prefs();
    return Card(
      margin: const EdgeInsets.only(
          left: WanxSpace.page,
          top: WanxSpace.md,
          right: WanxSpace.page,
          bottom: WanxSpace.xs,
      ),
      child: ExpansionTile(
        leading: const Icon(Icons.tune),
        title: const Text('下载设置'),
        subtitle: Text(
            '全局并发 ${prefs.downloadConcurrency} · 单源并发 ${prefs.downloadPerSourceConcurrency}'),
        childrenPadding: const EdgeInsets.only(
            left: WanxSpace.lg,
            right: WanxSpace.lg,
            bottom: WanxSpace.md,
        ),
        children: [
          Row(
            children: [
              ConstrainedBox(
                  constraints: const BoxConstraints(
                      minWidth: WanxSpace.xxl * 2 + WanxSpace.sm),
                  child: const Text('全局并发')),
              Expanded(
                child: Semantics(
                  label: '全局下载并发',
                  child: Slider(
                    value: prefs.downloadConcurrency.toDouble(),
                    min: 1,
                    max: 10,
                    divisions: 9,
                    label: '${prefs.downloadConcurrency}',
                    semanticFormatterCallback: (v) => '${v.round()} 个任务',
                    onChanged: (v) =>
                        setState(() => prefs.downloadConcurrency = v.round()),
                  ),
                ),
              ),
              ConstrainedBox(
                  constraints: const BoxConstraints(
                      minWidth: WanxSpace.xl + WanxSpace.xs),
                  child: Text('${prefs.downloadConcurrency}',
                      textAlign: TextAlign.end)),
            ],
          ),
          Row(
            children: [
              ConstrainedBox(
                  constraints: const BoxConstraints(
                      minWidth: WanxSpace.xxl * 2 + WanxSpace.sm),
                  child: const Text('单源并发')),
              Expanded(
                child: Semantics(
                  label: '单个书源下载并发',
                  child: Slider(
                    value: prefs.downloadPerSourceConcurrency.toDouble(),
                    min: 1,
                    max: 5,
                    divisions: 4,
                    label: '${prefs.downloadPerSourceConcurrency}',
                    semanticFormatterCallback: (v) => '${v.round()} 个任务',
                    onChanged: (v) => setState(
                        () => prefs.downloadPerSourceConcurrency = v.round()),
                  ),
                ),
              ),
              ConstrainedBox(
                  constraints: const BoxConstraints(
                      minWidth: WanxSpace.xl + WanxSpace.xs),
                  child: Text('${prefs.downloadPerSourceConcurrency}',
                      textAlign: TextAlign.end)),
            ],
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: Wrap(
              spacing: WanxSpace.sm,
              children: [
                TextButton.icon(
                  onPressed: _showStorageManager,
                  icon: const Icon(Icons.storage_outlined),
                  label: const Text('下载空间管理'),
                ),
                TextButton.icon(
                  onPressed: _scanOrphans,
                  icon: const Icon(Icons.cleaning_services),
                  label: const Text('扫描无用缓存'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Contextual primary action + overflow menu. One obvious next
  /// step per state instead of a row of equal-weight icons.
  Widget _actions(DownloadTaskRecord r) {
    final active = _isActive(r);
    final status = _effectiveStatus(r);
    final libraryBook = _libraryBooks[r.id];
    final resolved = _libraryBooks.containsKey(r.id);
    Widget? primary;
    if (active) {
      primary = OutlinedButton.icon(
        onPressed: () {
          bookDownloadManager.pauseRecord(r);
          _load();
        },
        icon: const Icon(Icons.pause),
        label: const Text('暂停'),
      );
    } else if (status == DownloadTaskStatus.completed ||
        status == DownloadTaskStatus.completedPartial) {
      primary = FilledButton.icon(
        onPressed: libraryBook == null
            ? null
            : () => pushToReadingPage(ref, context, libraryBook),
        icon: const Icon(Icons.menu_book_outlined),
        label: Text(libraryBook != null
            ? '打开书籍'
            : resolved
                ? '书架书籍已不存在'
                : '打开书籍'),
      );
    } else if (status == DownloadTaskStatus.paused ||
        status == DownloadTaskStatus.waitingRetry ||
        status == DownloadTaskStatus.failed ||
        status == DownloadTaskStatus.cancelled) {
      primary = FilledButton.icon(
        onPressed: () => _resume(r),
        icon: const Icon(Icons.play_arrow),
        label: const Text('继续下载'),
      );
    }
    return Row(
      children: [
        if (primary != null) Expanded(child: primary),
        if (r.failedChapters > 0 &&
            status != DownloadTaskStatus.completed &&
            !active) ...[
          const SizedBox(width: WanxSpace.sm),
          Expanded(
            child: OutlinedButton.icon(
              onPressed: () => _resume(r, retryFailedOnly: true),
              icon: const Icon(Icons.refresh),
              label: Text('重试失败 ${r.failedChapters} 章',
                  maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ),
        ],
        if (r.failedChapters > 0 &&
            r.completedChapters > 0 &&
            !r.userConfirmedPartial &&
            status == DownloadTaskStatus.waitingRetry &&
            !active) ...[
          const SizedBox(width: WanxSpace.sm),
          Expanded(
            child: OutlinedButton.icon(
              onPressed: () => _confirmPartial(r),
              icon: const Icon(Icons.check_circle_outline),
              label: const Text('确认部分入库',
                  maxLines: 1, overflow: TextOverflow.ellipsis),
            ),
          ),
        ],
        PopupMenuButton<String>(
          tooltip: '《${r.bookName}》更多操作',
          icon: const Icon(Icons.more_vert),
          onSelected: (action) async {
            switch (action) {
              case 'detail':
                await Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => DownloadTaskDetailPage(record: r),
                  ),
                );
              case 'priorityUp':
                await bookDownloadManager.setPriority(r, r.priority + 1);
                await _load();
              case 'priorityDown':
                await bookDownloadManager.setPriority(r, r.priority - 1);
                await _load();
              case 'cancel':
                bookDownloadManager.cancelRecord(r);
                await _load();
              case 'delete':
                await _delete(r);
            }
          },
          itemBuilder: (context) => [
            const PopupMenuItem(
              value: 'detail',
              child: ListTile(
                leading: Icon(Icons.list_alt),
                title: Text('任务详情'),
                contentPadding: EdgeInsets.zero,
              ),
            ),
            const PopupMenuItem(
              value: 'priorityUp',
              child: ListTile(
                leading: Icon(Icons.arrow_upward),
                title: Text('提高优先级'),
                contentPadding: EdgeInsets.zero,
              ),
            ),
            if (!active)
              const PopupMenuItem(
                value: 'priorityDown',
                child: ListTile(
                  leading: Icon(Icons.arrow_downward),
                  title: Text('降低优先级'),
                  contentPadding: EdgeInsets.zero,
                ),
              ),
            if (active)
              const PopupMenuItem(
                value: 'cancel',
                child: ListTile(
                  leading: Icon(Icons.close),
                  title: Text('取消下载'),
                  contentPadding: EdgeInsets.zero,
                ),
              ),
            if (!active)
              PopupMenuItem(
                value: 'delete',
                child: ListTile(
                  leading: Icon(Icons.delete_outline,
                      color: Theme.of(context).colorScheme.error),
                  title: Text('删除记录',
                      style: TextStyle(
                          color: Theme.of(context).colorScheme.error)),
                  contentPadding: EdgeInsets.zero,
                ),
              ),
          ],
        ),
      ],
    );
  }

  Widget _taskCard(DownloadTaskRecord r) {
    final theme = Theme.of(context);
    final runtime = bookDownloadManager.runtimeTaskFor(r);
    final status = _effectiveStatus(r);
    final done = runtime?.running == true
        ? runtime!.done
        : r.completedChapters + r.failedChapters;
    final failed =
        runtime?.running == true ? runtime!.failed : r.failedChapters;
    final total = r.totalChapters;
    final progress = total == 0 ? 0.0 : done / total;
    final error = displayDownloadError(
        r.errorCode, runtime?.error ?? r.errorMessage);
    final title = r.bookName.isEmpty ? '未命名书籍' : r.bookName;
    final updated = r.updatedAt > 0
        ? DateTime.fromMillisecondsSinceEpoch(r.updatedAt)
        : null;
    return Padding(
      // Key on the direct ListView child so each task keeps one
      // stable element across the 2-second progress reloads.
      key: ValueKey('download-${r.id}'),
      padding: const EdgeInsets.only(
          left: WanxSpace.page,
          top: WanxSpace.xs,
          right: WanxSpace.page,
          bottom: WanxSpace.xs,
      ),
      child: Card(
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.all(WanxSpace.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(
                button: true,
                label: '《$title》'
                    '${r.author.isEmpty ? '' : '，作者 ${r.author}'}'
                    '，${downloadStatusLabel(status)}'
                    '，$done/$total 章'
                    '${failed > 0 ? '，失败 $failed 章' : ''}'
                    '${r.sourceName.isEmpty ? '' : '，来源 ${r.sourceName}'}'
                    '${updated == null ? '' : '，更新于 ${wanxRelativeTime(updated)}'}'
                    '，点按查看任务详情',
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => DownloadTaskDetailPage(record: r),
                  ),
                ),
                child: ExcludeSemantics(
                  child: InkWell(
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => DownloadTaskDetailPage(record: r),
                      ),
                    ),
                    borderRadius: BorderRadius.circular(WanxRadius.md),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        WanxCover(
                          title: title,
                          imageUrl: r.coverUrl,
                          width: 52,
                          height: 72,
                        ),
                        const SizedBox(width: WanxSpace.md),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleMedium
                                    ?.copyWith(fontWeight: FontWeight.w700),
                              ),
                              if (r.author.isNotEmpty) ...[
                                const SizedBox(height: WanxSpace.xs),
                                WanxMetaLine(
                                    icon: Icons.person_outline,
                                    text: r.author),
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
                                  if (r.sourceName.isNotEmpty)
                                    WanxStatusChip(
                                      label: r.sourceName,
                                      icon: Icons.rss_feed,
                                      tone: WanxTone.info,
                                    ),
                                  if (updated != null)
                                    WanxStatusChip(
                                      label:
                                          '更新 ${wanxRelativeTime(updated)}',
                                      icon: Icons.update,
                                    ),
                                  if (r.priority != 0)
                                    WanxStatusChip(
                                      label: '优先级 ${r.priority}',
                                      icon: Icons.flag,
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        Icon(Icons.chevron_right,
                            color: theme.colorScheme.onSurfaceVariant),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(height: WanxSpace.md),
              WanxProgressBar(
                value: progress,
                semanticLabel: '《$title》下载进度',
                tone: downloadStatusTone(status),
              ),
              const SizedBox(height: WanxSpace.xs),
              Semantics(
                liveRegion: _isActive(r),
                child: Text(
                  '$done/$total 章 · ${(progress.clamp(0, 1) * 100).round()}%'
                  '${failed > 0 ? ' · $failed 章失败' : ''}'
                  '${r.skippedChapters > 0 ? ' · 跳过 ${r.skippedChapters} 章' : ''}',
                  style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant),
                ),
              ),
              if (runtime != null && runtime.imageFailed > 0) ...[
                const SizedBox(height: WanxSpace.sm),
                Row(
                  children: [
                    Icon(Icons.image_not_supported_outlined,
                        size: WanxIconSize.xs,
                        color: theme.colorScheme.onSurfaceVariant),
                    const SizedBox(width: WanxSpace.xs),
                    Expanded(
                      child: Text(
                        '${runtime.imageTotal} 张章节图片中 '
                        '${runtime.imageFailed} 张下载失败，书中已留占位',
                        style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ],
              if (error.isNotEmpty) ...[
                const SizedBox(height: WanxSpace.sm),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.error_outline,
                        size: WanxIconSize.xs, color: theme.colorScheme.error),
                    const SizedBox(width: WanxSpace.xs),
                    Expanded(
                      child: Text(
                        error,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: theme.colorScheme.error),
                      ),
                    ),
                  ],
                ),
              ],
              const SizedBox(height: WanxSpace.md),
              _actions(r),
            ],
          ),
        ),
      ),
    );
  }

  /// One card per task, exactly once.
  ///
  /// Built with plain statements on purpose: the previous
  /// collection-literal version nested `if (all) for (...) if (...)
  /// ... else for (...)`, and Dart binds that `else` to the inner
  /// `if` — so every non-matching group (全部/已暂停/已完成/失败)
  /// re-rendered the whole visible list, and one task showed up
  /// five times while the filter counts correctly said 1.
  List<Widget> _taskListChildren(
      List<DownloadTaskRecord> visible, Map<DownloadGroup, int> counts) {
    if (_group != DownloadGroup.all) {
      return [for (final record in visible) _taskCard(record)];
    }
    final sections = groupDownloadTasks(visible, _effectiveStatus);
    final children = <Widget>[];
    for (final group in DownloadGroup.values) {
      if (group == DownloadGroup.all) continue;
      final inGroup = sections[group] ?? const [];
      if (inGroup.isEmpty) continue;
      children.add(WanxSectionHeader(
        title: group.label,
        count: counts[group],
      ));
      // Exactly one group per task, so a card can never repeat
      // across sections.
      children.addAll(inGroup.map(_taskCard));
    }
    return children;
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const WanxStateView(
        icon: Icons.hourglass_top_outlined,
        title: '正在加载下载任务…',
      );
    }
    if (_loadError != null && _records.isEmpty) {
      return WanxStateView(
        icon: Icons.error_outline,
        title: '下载任务加载失败',
        message: _loadError!,
        tone: WanxTone.danger,
        primaryLabel: '重试',
        onPrimary: _load,
      );
    }
    final counts = <DownloadGroup, int>{
      for (final group in DownloadGroup.values)
        group: group == DownloadGroup.all
            ? _records.length
            : _records
                .where(
                    (r) => downloadGroupOf(_effectiveStatus(r)) == group)
                .length,
    };
    final visible = _records
        .where((r) => _group.contains(_effectiveStatus(r)))
        .toList();
    return Column(
      children: [
        _settingsBar(),
        WanxFilterBar<DownloadGroup>(
          semanticLabel: '按下载状态筛选',
          selected: _group,
          onSelected: (value) => setState(() => _group = value),
          options: [
            for (final group in DownloadGroup.values)
              WanxFilterOption(
                value: group,
                label: group.label,
                icon: group.icon,
                count: counts[group],
              ),
          ],
        ),
        Expanded(
          child: _records.isEmpty
              ? const WanxStateView(
                  icon: Icons.download_outlined,
                  title: '暂无下载任务',
                  message: '在找书或发现里打开书籍详情，点「下载全本」后任务会出现在这里，'
                      '下载完成即可离线阅读。',
                )
              : visible.isEmpty
                  ? WanxStateView(
                      icon: Icons.filter_alt_off,
                      title: '没有${_group.label}的任务',
                      message: '切换到其他状态查看，或查看全部任务。',
                      primaryLabel: '查看全部',
                      onPrimary: () =>
                          setState(() => _group = DownloadGroup.all),
                    )
                  : RefreshIndicator(
                      onRefresh: _load,
                      child: ListView(
                        padding: const EdgeInsets.only(
                            top: WanxSpace.xs, bottom: WanxSpace.xl),
                        children: _taskListChildren(visible, counts),
                      ),
                    ),
        ),
      ],
    );
  }
}
