// [book-source] Book detail + toc + download into bookshelf (EPUB import).
//
// Local-first: the bookshelf copy (exact source mapping, else a
// same title+author match) is looked up before/regardless of the
// network detail request, so an already-downloaded book can be
// opened offline even when the source is down.
import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/dao/book.dart' show bookDao;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/page/book_source/download_center_page.dart';
import 'package:anx_reader/page/book_source/download_manager.dart';
import 'package:anx_reader/page/book_source/preview_reader_page.dart';
import 'package:anx_reader/service/book.dart' show pushToReadingPage;
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class SourceBookDetailPage extends ConsumerStatefulWidget {
  const SourceBookDetailPage(
      {super.key, required this.source, required this.book});
  final BookSource source;
  final SearchBook book;

  @override
  ConsumerState<SourceBookDetailPage> createState() =>
      _SourceBookDetailPageState();
}

class _SourceBookDetailPageState
    extends ConsumerState<SourceBookDetailPage> {
  SourceBookInfo? _info;
  List<SourceChapter> _chapters = [];
  String? _error;
  bool _loading = true;
  bool _refreshing = false;
  bool _introExpanded = false;
  bool _tocReversed = false;
  final _tocSearchController = TextEditingController();
  String _tocQuery = '';

  /// Already-downloaded library copy, if any. [_libraryExact] is
  /// true for the source-mapping hit (this exact download), false
  /// for a same title+author bookshelf match.
  Book? _libraryBook;
  bool _libraryExact = false;
  BookDownloadTask? _watchedTask;
  VoidCallback? _taskListener;

  @override
  void initState() {
    super.initState();
    // Offline entry first: do not wait for the source to respond.
    _loadLibraryBook();
    _load();
  }

  @override
  void dispose() {
    _tocSearchController.dispose();
    if (_watchedTask != null && _taskListener != null) {
      _watchedTask!.removeListener(_taskListener!);
    }
    super.dispose();
  }

  Future<bool> _load({bool keepExistingOnError = false}) async {
    try {
      final info =
          await bookSourceService.bookInfo(widget.source, widget.book.bookUrl);
      final chapters =
          await bookSourceService.toc(widget.source, info.tocUrl);
      if (!mounted) return false;
      setState(() {
        _info = info;
        _chapters = chapters;
        _loading = false;
        _error = null;
      });
      return true;
    } catch (e) {
      if (!mounted) return false;
      setState(() {
        // A refresh that fails keeps the already-shown detail/toc
        // instead of blanking the page the user is looking at.
        if (!keepExistingOnError || _info == null) _error = '$e';
        _loading = false;
      });
      return false;
    }
  }

  Future<void> _retry() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    await _loadLibraryBook();
    await _load();
  }

  /// Refresh with the current login state: re-read the persisted
  /// session, drop header/dynamic state derived from the old one,
  /// invalidate pre-login cached fragments, then refetch detail
  /// and toc from the network. Without this, logging in and
  /// coming back could keep serving the anonymous cached content
  /// (e.g. only the first chapters readable) as if login had not
  /// happened.
  Future<void> _refresh() async {
    if (_refreshing || _loading) return;
    setState(() => _refreshing = true);
    var cleared = 0;
    try {
      await bookSourceService.refreshLoginState(widget.source);
      cleared = await bookDownloadManager.invalidateStaleCache(
          widget.source.bookSourceUrl, widget.book.bookUrl);
    } catch (_) {
      // Cache invalidation is best-effort; still refetch below.
    }
    await _loadLibraryBook();
    final ok = await _load(keepExistingOnError: true);
    if (!mounted) return;
    setState(() => _refreshing = false);
    if (!ok) {
      sourceToast('刷新失败，已保留当前内容，请检查网络后重试');
    } else if (cleared < 0) {
      sourceToast('已按最新登录状态刷新详情与目录；下载进行中，未清章节缓存');
    } else if (cleared > 0) {
      sourceToast('已按最新登录状态刷新，清除 $cleared 章旧缓存，重新下载/预读将抓取全文');
    } else {
      sourceToast('已按最新登录状态刷新详情与目录');
    }
  }

  static String _normalize(String value) =>
      value.trim().toLowerCase().replaceAll(RegExp(r'\s+'), '');

  Future<void> _loadLibraryBook() async {
    try {
      final row = await bookSourceDao.getSourceBook(
          widget.source.bookSourceUrl, widget.book.bookUrl);
      final idText = row?['library_book_id'] as String?;
      final id = idText == null ? null : int.tryParse(idText);
      if (id != null) {
        final book = await bookDao.selectBookById(id);
        if (!mounted) return;
        if (!book.isDeleted) {
          setState(() {
            _libraryBook = book;
            _libraryExact = true;
          });
          return;
        }
      }
      // No exact mapping (e.g. imported manually): offer a same
      // title+author bookshelf copy, clearly labelled as such.
      final title = _normalize(widget.book.name);
      final author = _normalize(widget.book.author);
      if (title.isNotEmpty) {
        final books = await bookDao.selectNotDeleteBooks();
        for (final book in books) {
          if (_normalize(book.title) == title &&
              (author.isEmpty || _normalize(book.author) == author)) {
            if (!mounted) return;
            setState(() {
              _libraryBook = book;
              _libraryExact = false;
              });
            return;
          }
        }
      }
    } catch (_) {
      // No library copy (or it was deleted): download entry stays.
    }
    if (mounted) setState(() {});
  }

  void _download() {
    final info = _info;
    if (info == null || _chapters.isEmpty) return;
    // Global task: keeps downloading after leaving this page.
    bookDownloadManager.start(
      source: widget.source,
      book: widget.book,
      info: info,
      chapters: _chapters,
      container: ProviderScope.containerOf(context, listen: false),
    );
    setState(() {});
    sourceToast('已开始下载，返回上一页也会继续');
    final task = bookDownloadManager.taskFor(
        widget.source.bookSourceUrl, widget.book.bookUrl);
    if (task != null) {
      _watchedTask = task;
      void onTaskChanged() {
        if (!task.running) {
          task.removeListener(onTaskChanged);
          _loadLibraryBook();
          if (mounted) setState(() {});
        }
      }

      _taskListener = onTaskChanged;
      task.addListener(onTaskChanged);
    }
  }

  void _openLibraryBook() {
    final book = _libraryBook;
    if (book == null) return;
    pushToReadingPage(ref, context, book);
  }

  /// Undownloaded books may preview the first
  /// [previewChapterLimit] chapters online from the toc.
  bool _canPreview(int index) =>
      _libraryBook == null &&
      previewChapterIndexes(_chapters).contains(index);

  void _openPreview(int index) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PreviewReaderPage(
          source: widget.source,
          bookTitle: _title,
          chapters: _chapters,
          initialChapterIndex: index,
          onDownload: _download,
        ),
      ),
    );
  }

  void _onChapterTap(int index) {
    if (_chapters[index].isVolume) return;
    if (_libraryBook != null) {
      _openLibraryBook();
      return;
    }
    if (_canPreview(index)) {
      _openPreview(index);
    } else {
      sourceToast(
          '预阅读只支持前 $previewChapterLimit 章，下载全本后可读全部章节');
    }
  }

  void _openDownloadCenter() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => Scaffold(
          appBar: AppBar(title: const Text('下载')),
          body: const DownloadCenterPage(),
        ),
      ),
    );
  }

  String get _title {
    final infoName = _info?.name ?? '';
    return infoName.isNotEmpty ? infoName : widget.book.name;
  }

  Widget _header(BuildContext context) {
    final theme = Theme.of(context);
    final book = widget.book;
    final info = _info;
    final author = (info?.author.isNotEmpty ?? false)
        ? info!.author
        : book.author;
    final kind =
        (info?.kind.isNotEmpty ?? false) ? info!.kind : book.kind;
    final wordCount = (info?.wordCount.isNotEmpty ?? false)
        ? info!.wordCount
        : book.wordCount;
    final lastChapter = (info?.lastChapter.isNotEmpty ?? false)
        ? info!.lastChapter
        : book.lastChapter;
    final intro =
        (info?.intro.isNotEmpty ?? false) ? info!.intro : book.intro;
    return Card(
      margin: const EdgeInsets.only(
          left: WanxSpace.page,
          top: WanxSpace.md,
          right: WanxSpace.page,
          bottom: WanxSpace.sm,
      ),
      child: Padding(
        padding: const EdgeInsets.all(WanxSpace.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                WanxCover(
                  title: _title,
                  imageUrl: info?.coverUrl ?? '',
                  fallbackUrl: book.coverUrl,
                  width: 84,
                  height: 116,
                  semanticLabel: '《$_title》封面',
                ),
                const SizedBox(width: WanxSpace.lg),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Semantics(
                        header: true,
                        child: Text(
                          _title,
                          style: theme.textTheme.titleLarge
                              ?.copyWith(fontWeight: FontWeight.w700),
                        ),
                      ),
                      if (author.isNotEmpty) ...[
                        const SizedBox(height: WanxSpace.xs),
                        WanxMetaLine(
                            icon: Icons.person_outline, text: author),
                      ],
                      const SizedBox(height: WanxSpace.sm),
                      Wrap(
                        spacing: WanxSpace.sm,
                        runSpacing: WanxSpace.xs,
                        children: [
                          WanxStatusChip(
                            label: widget.source.bookSourceName,
                            icon: Icons.rss_feed,
                            tone: WanxTone.info,
                          ),
                          if (kind.isNotEmpty)
                            WanxStatusChip(
                                label: kind,
                                icon: Icons.category),
                          if (wordCount.isNotEmpty)
                            WanxStatusChip(
                                label: wordCount,
                                icon: Icons.text_fields),
                          if (_chapters.isNotEmpty)
                            WanxStatusChip(
                                label: '共 ${_chapters.length} 章',
                                icon: Icons.format_list_numbered),
                        ],
                      ),
                      if (lastChapter.isNotEmpty) ...[
                        const SizedBox(height: WanxSpace.sm),
                        WanxMetaLine(
                            icon: Icons.update,
                            text: '最新：$lastChapter'),
                      ],
                    ],
                  ),
                ),
              ],
            ),
            if (intro.isNotEmpty) ...[
              const SizedBox(height: WanxSpace.md),
              Semantics(
                label: '简介：$intro',
                child: ExcludeSemantics(
                  child: Text(
                    intro,
                    maxLines: _introExpanded ? null : 4,
                    overflow:
                        _introExpanded ? null : TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                        height: 1.5),
                  ),
                ),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () =>
                      setState(() => _introExpanded = !_introExpanded),
                  icon: Icon(_introExpanded
                      ? Icons.expand_less
                      : Icons.expand_more),
                  label: Text(_introExpanded ? '收起简介' : '展开简介'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// Offline entry card: shown as soon as the local lookup finishes,
  /// before (and independently of) the network detail.
  Widget? _offlineCard(BuildContext context) {
    final book = _libraryBook;
    if (book == null) return null;
    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.only(
          left: WanxSpace.page,
          top: WanxSpace.xs,
          right: WanxSpace.page,
          bottom: WanxSpace.sm,
      ),
      color: WanxTone.success.background(theme.colorScheme),
      child: Padding(
        padding: const EdgeInsets.all(WanxSpace.md),
        child: Row(
          children: [
            Icon(Icons.offline_pin,
                color: WanxTone.success.foreground(theme.colorScheme)),
            const SizedBox(width: WanxSpace.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _libraryExact ? '已下载到书架，可离线阅读' : '书架已有同名书籍',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color:
                          WanxTone.success.foreground(theme.colorScheme),
                    ),
                  ),
                  Text(
                    '《${book.title}》'
                    '${book.author.isEmpty ? '' : ' · ${book.author}'}'
                    ' · 已读 ${(book.readingPercentage * 100).round()}%'
                    ' · 更新 ${wanxRelativeTime(book.updateTime)}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall?.copyWith(
                        color:
                            WanxTone.success.foreground(theme.colorScheme)),
                  ),
                ],
              ),
            ),
            const SizedBox(width: WanxSpace.sm),
            FilledButton.icon(
              onPressed: _openLibraryBook,
              icon: const Icon(Icons.menu_book_outlined),
              label: const Text('打开'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _actionBar(BuildContext context) {
    final theme = Theme.of(context);
    final task = bookDownloadManager.taskFor(
        widget.source.bookSourceUrl, widget.book.bookUrl);
    return SafeArea(
      top: false,
      child: Container(
        padding: const EdgeInsets.only(
            left: WanxSpace.page,
            top: WanxSpace.sm,
            right: WanxSpace.page,
            bottom: WanxSpace.md,
        ),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerLow,
          border: Border(
              top: BorderSide(color: theme.colorScheme.outlineVariant)),
        ),
        child: Builder(builder: (context) {
          if (task != null && task.running) {
            return ListenableBuilder(
              listenable: task,
              builder: (context, _) => Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  WanxProgressBar(
                    value: task.total == 0 ? null : task.progress,
                    semanticLabel:
                        '下载进度 ${task.done}/${task.total} 章',
                  ),
                  const SizedBox(height: WanxSpace.sm),
                  Row(
                    children: [
                      Expanded(
                        child: Semantics(
                          liveRegion: true,
                          child: Text(
                            '下载中 ${task.done}/${task.total}'
                            '${task.failed > 0 ? '，失败 ${task.failed}' : ''}'
                            '（返回也会继续）',
                            style: theme.textTheme.bodySmall,
                          ),
                        ),
                      ),
                      TextButton.icon(
                        onPressed: _openDownloadCenter,
                        icon: const Icon(Icons.download_outlined),
                        label: const Text('下载中心'),
                      ),
                    ],
                  ),
                ],
              ),
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (task != null && task.finished)
                Padding(
                  padding: const EdgeInsets.only(bottom: WanxSpace.sm),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      task.failed == 0
                          ? '已下载并加入书架'
                          : '已加入书架，${task.failed} 章下载失败，可在下载中心重试',
                      style: theme.textTheme.bodySmall?.copyWith(
                          color: task.failed == 0
                              ? WanxTone.success
                                  .foreground(theme.colorScheme)
                              : WanxTone.warning
                                  .foreground(theme.colorScheme)),
                    ),
                  ),
                ),
              if (task != null && task.error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: WanxSpace.sm),
                  child: Semantics(
                    liveRegion: true,
                    child: Text(
                      '下载失败：${task.error}',
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: theme.colorScheme.error),
                    ),
                  ),
                ),
              Row(
                children: [
                  if (_libraryBook == null &&
                      previewChapterIndexes(_chapters).isNotEmpty) ...[
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => _openPreview(
                            previewChapterIndexes(_chapters).first),
                        icon: const Icon(Icons.visibility_outlined),
                        label: const Text('预读前十章'),
                      ),
                    ),
                    const SizedBox(width: WanxSpace.sm),
                  ],
                  if (_libraryBook != null) ...[
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: _openLibraryBook,
                        icon: const Icon(Icons.menu_book_outlined),
                        label: const Text('打开本地书籍'),
                      ),
                    ),
                    const SizedBox(width: WanxSpace.sm),
                  ],
                  Expanded(
                    child: _libraryBook == null
                        ? FilledButton.icon(
                            onPressed:
                                _chapters.isEmpty ? null : _download,
                            icon: const Icon(Icons.download_outlined),
                            label: Text(_chapters.isEmpty
                                ? '下载全本入书架'
                                : '下载全本（${_chapters.length} 章）'),
                          )
                        : OutlinedButton.icon(
                            onPressed:
                                _chapters.isEmpty ? null : _download,
                            icon: const Icon(Icons.refresh),
                            label: const Text('重新下载'),
                          ),
                  ),
                ],
              ),
            ],
          );
        }),
      ),
    );
  }

  List<int> get _visibleChapterIndexes {
    final query = _tocQuery.trim().toLowerCase();
    final indexes = <int>[
      for (var i = 0; i < _chapters.length; i++)
        if (query.isEmpty ||
            _chapters[i].title.toLowerCase().contains(query))
          i,
    ];
    return _tocReversed ? indexes.reversed.toList() : indexes;
  }

  /// Whole page is ONE scroll view: header, toc controls and the
  /// chapter list are all slivers of the same CustomScrollView, so
  /// a swipe anywhere (cover/intro included) scrolls the page.
  /// Previously the header was capped at 45% with its own scroll
  /// and only the small Expanded toc strip at the bottom moved.
  List<Widget> _tocSlivers(BuildContext context) {
    final theme = Theme.of(context);
    final visible = _visibleChapterIndexes;
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.only(
              left: WanxSpace.page,
              top: WanxSpace.sm,
              right: WanxSpace.page,
              bottom: WanxSpace.xs,
          ),
          // Wrap, not Row: at large text sizes the heading and the
          // two actions reflow instead of overflowing.
          child: Wrap(
            spacing: WanxSpace.sm,
            runSpacing: WanxSpace.xs,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Semantics(
                header: true,
                label: '目录，共 ${_chapters.length} 章',
                child: ExcludeSemantics(
                  child: Text(
                    '目录 · ${_chapters.length} 章',
                    style: theme.textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.w700),
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: (_loading || _refreshing) ? null : _refresh,
                icon: _refreshing
                    ? const SizedBox(
                        width: WanxIconSize.xs,
                        height: WanxIconSize.xs,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh),
                label: const Text('刷新登录状态'),
              ),
              Semantics(
                button: true,
                label: _tocReversed ? '当前倒序，切换为正序' : '当前正序，切换为倒序',
                child: ExcludeSemantics(
                  child: TextButton.icon(
                    onPressed: () =>
                        setState(() => _tocReversed = !_tocReversed),
                    icon: Icon(_tocReversed
                        ? Icons.arrow_upward
                        : Icons.arrow_downward),
                    label: Text(_tocReversed ? '倒序' : '正序'),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      if (_libraryBook == null && _chapters.isNotEmpty)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(
                left: WanxSpace.page,
                right: WanxSpace.page,
                bottom: WanxSpace.sm,
            ),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '未下载可在线预读前 $previewChapterLimit 章，点击章节开始',
                style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant),
              ),
            ),
          ),
        ),
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: WanxSpace.page),
          child: WanxSearchField(
            controller: _tocSearchController,
            hintText: '搜索章节标题',
            semanticLabel: '搜索目录章节',
            onChanged: (value) => setState(() => _tocQuery = value),
          ),
        ),
      ),
      if (_tocQuery.trim().isNotEmpty)
        SliverToBoxAdapter(
          child: Semantics(
            liveRegion: true,
            child: Padding(
              padding: const EdgeInsets.only(
                  left: WanxSpace.page,
                  top: WanxSpace.sm,
                  right: WanxSpace.page,
              ),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('找到 ${visible.length} 章',
                    style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant)),
              ),
            ),
          ),
        ),
      if (_chapters.isEmpty)
        const SliverToBoxAdapter(
          child: SizedBox(
            height: WanxSpace.xxl * 7 + WanxSpace.lg,
            child: WanxStateView(
            icon: Icons.format_list_bulleted,
            title: '目录为空',
            message: '该书源没有返回章节目录，无法下载。换个书源再试。',
            compact: true,
            ),
          ),
        )
      else if (visible.isEmpty)
        SliverToBoxAdapter(
          child: SizedBox(
            height: WanxSpace.xxl * 7 + WanxSpace.lg,
            child: WanxStateView(
            icon: Icons.search_off,
            title: '没有匹配的章节',
            message: '目录里没有标题包含「$_tocQuery」的章节。',
            compact: true,
            primaryLabel: '清除搜索',
            onPrimary: () => setState(() {
              _tocQuery = '';
              _tocSearchController.clear();
            }),
            ),
          ),
        )
      else
        SliverPadding(
          padding: const EdgeInsets.only(
              top: WanxSpace.sm, bottom: WanxSpace.xl),
          sliver: SliverList.builder(
            itemCount: visible.length,
            itemBuilder: (context, position) {
              final index = visible[position];
              final chapter = _chapters[index];
              final canPreview = _canPreview(index);
              return Semantics(
                button: !chapter.isVolume,
                label: chapter.isVolume
                    ? '卷：${chapter.title}'
                    : '第 ${index + 1} 章 ${chapter.title}'
                        '${chapter.isVip ? '，VIP 章节' : ''}'
                        '${canPreview ? '，可预阅读' : ''}',
                child: ExcludeSemantics(
                  child: ListTile(
                    dense: false,
                    onTap: chapter.isVolume
                        ? null
                        : () => _onChapterTap(index),
                    leading: ConstrainedBox(
                      constraints: const BoxConstraints(
                          minWidth: WanxSpace.xxl + WanxSpace.sm),
                      child: Text(
                        chapter.isVolume ? '卷' : '${index + 1}',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.labelMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant),
                      ),
                    ),
                    title: Text(
                      chapter.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: chapter.isVolume
                          ? const TextStyle(fontWeight: FontWeight.w700)
                          : null,
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (canPreview)
                          const WanxStatusChip(
                            label: '可预览',
                            icon: Icons.visibility_outlined,
                            tone: WanxTone.info,
                          ),
                        if (chapter.isVip) ...[
                          if (canPreview)
                            const SizedBox(width: WanxSpace.xs),
                          const WanxStatusChip(
                            label: 'VIP',
                            icon: Icons.lock_outline,
                            tone: WanxTone.warning,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final offlineCard = _offlineCard(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.book.name,
            maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            icon: _refreshing
                ? const SizedBox(
                    width: WanxIconSize.md,
                    height: WanxIconSize.md,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
            tooltip: '刷新登录状态并重新加载',
            onPressed: (_loading || _refreshing) ? null : _refresh,
          ),
        ],
      ),
      bottomNavigationBar: _loading || _error != null
          ? (_libraryBook == null ? null : _actionBar(context))
          : _actionBar(context),
      body: CustomScrollView(
        // Always scrollable so the whole page (header included)
        // responds to swipes even while loading / on error.
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverToBoxAdapter(child: _header(context)),
          if (offlineCard != null) SliverToBoxAdapter(child: offlineCard),
          if (_loading)
            SliverFillRemaining(
              hasScrollBody: false,
              child: WanxStateView(
                icon: Icons.hourglass_top_outlined,
                title: '正在加载详情与目录…',
                message: _libraryBook != null
                    ? '本地书籍已可打开，不必等书源响应。'
                    : '正在向 ${widget.source.bookSourceName} 请求，慢源可能需要几秒。',
              ),
            )
          else if (_error != null)
            SliverFillRemaining(
              hasScrollBody: false,
              child: WanxStateView(
                icon: Icons.cloud_off,
                title: '详情加载失败',
                message: _libraryBook != null
                    ? '书源暂时不可用，但本地书籍可以离线打开。\n$_error'
                    : '$_error\n可重试，或换个书源打开这本书。',
                tone: WanxTone.danger,
                primaryLabel: '重试',
                onPrimary: _retry,
                secondaryLabel:
                    _libraryBook == null ? null : '打开本地书籍',
                onSecondary:
                    _libraryBook == null ? null : _openLibraryBook,
              ),
            )
          else
            ..._tocSlivers(context),
        ],
      ),
    );
  }
}
