// [book-source] Book detail + toc + download into bookshelf (EPUB import).
import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/dao/book.dart' show bookDao;
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/page/book_source/download_manager.dart';
import 'package:anx_reader/service/book.dart' show pushToReadingPage;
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

  /// Already-downloaded library copy, if any (V2): detail page offers
  /// opening it directly instead of only re-downloading.
  Book? _libraryBook;
  BookDownloadTask? _watchedTask;
  VoidCallback? _taskListener;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final info =
          await bookSourceService.bookInfo(widget.source, widget.book.bookUrl);
      final chapters =
          await bookSourceService.toc(widget.source, info.tocUrl);
      if (!mounted) return;
      setState(() {
        _info = info;
        _chapters = chapters;
        _loading = false;
      });
      await _loadLibraryBook();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '$e';
        _loading = false;
      });
    }
  }

  Future<void> _loadLibraryBook() async {
    try {
      final row = await bookSourceDao.getSourceBook(
          widget.source.bookSourceUrl, widget.book.bookUrl);
      final idText = row?['library_book_id'] as String?;
      final id = idText == null ? null : int.tryParse(idText);
      if (id == null) return;
      final book = await bookDao.selectBookById(id);
      if (!mounted || book.isDeleted) return;
      setState(() => _libraryBook = book);
    } catch (_) {
      // No library copy (or it was deleted): download entry stays.
    }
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

  /// Detail cover first; fall back to the search/explore cover when the
  /// detail rule returns empty or the image fails to load.
  Widget _cover(SourceBookInfo? info, SearchBook book) {
    const placeholder = SizedBox(
      width: 56,
      height: 76,
      child: Icon(Icons.menu_book_outlined, size: 40),
    );
    final primary =
        (info?.coverUrl.isNotEmpty ?? false) ? info!.coverUrl : book.coverUrl;
    if (primary.isEmpty) return placeholder;
    return Image.network(
      primary,
      width: 56,
      height: 76,
      fit: BoxFit.cover,
      errorBuilder: (_, __, ___) {
        if (book.coverUrl.isNotEmpty && book.coverUrl != primary) {
          return Image.network(book.coverUrl,
              width: 56,
              height: 76,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => placeholder);
        }
        return placeholder;
      },
    );
  }

  @override
  void dispose() {
    if (_watchedTask != null && _taskListener != null) {
      _watchedTask!.removeListener(_taskListener!);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final book = widget.book;
    final info = _info;
    return Scaffold(
      appBar: AppBar(title: Text(book.name)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(_error!, textAlign: TextAlign.center),
                        const SizedBox(height: 12),
                        FilledButton(
                            onPressed: () {
                              setState(() {
                                _loading = true;
                                _error = null;
                              });
                              _load();
                            },
                            child: const Text('重试')),
                      ],
                    ),
                  ),
                )
              : Column(
                  children: [
                    ListTile(
                      leading: _cover(info, book),
                      title: Text(info?.name.isEmpty == false
                          ? info!.name
                          : book.name),
                      subtitle: Text([
                        if ((info?.author ?? book.author).isNotEmpty)
                          info?.author ?? book.author,
                        if ((info?.kind ?? book.kind).isNotEmpty)
                          info?.kind ?? book.kind,
                        if ((info?.wordCount ?? book.wordCount).isNotEmpty)
                          info?.wordCount ?? book.wordCount,
                        if ((info?.lastChapter ?? '').isNotEmpty)
                          '最新：${info!.lastChapter}',
                      ].join(' · ')),
                    ),
                    if ((info?.intro ?? book.intro).isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Text(info?.intro ?? book.intro,
                            maxLines: 4, overflow: TextOverflow.ellipsis),
                      ),
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: Builder(builder: (context) {
                        final task = bookDownloadManager.taskFor(
                            widget.source.bookSourceUrl, widget.book.bookUrl);
                        if (task == null || !task.running) {
                          return Column(
                            children: [
                              if (_libraryBook != null) ...[
                                FilledButton.icon(
                                  onPressed: () => pushToReadingPage(
                                      ref, context, _libraryBook!),
                                  icon: const Icon(Icons.menu_book),
                                  label: const Text('已在书架，打开本地书籍'),
                                ),
                                const SizedBox(height: 8),
                              ],
                              FilledButton.icon(
                                onPressed:
                                    _chapters.isEmpty ? null : _download,
                                icon: const Icon(Icons.download),
                                label:
                                    Text('下载全本入书架（${_chapters.length} 章）'),
                              ),
                              if (task != null && task.finished)
                                Padding(
                                  padding: const EdgeInsets.only(top: 8),
                                  child: Text(task.failed == 0
                                      ? '已下载并加入书架'
                                      : '已加入书架，${task.failed} 章下载失败'),
                                ),
                              if (task != null && task.error != null)
                                Padding(
                                  padding: const EdgeInsets.only(top: 8),
                                  child: Text('下载失败：${task.error}'),
                                ),
                            ],
                          );
                        }
                        return ListenableBuilder(
                          listenable: task,
                          builder: (context, _) => Column(
                            children: [
                              LinearProgressIndicator(
                                  value:
                                      task.total == 0 ? null : task.progress),
                              const SizedBox(height: 8),
                              Text('下载中 ${task.done}/${task.total}'
                                  '${task.failed > 0 ? '，失败 ${task.failed}' : ''}'
                                  '（返回上一页也会继续）'),
                            ],
                          ),
                        );
                      }),
                    ),
                    const Divider(height: 1),
                    Expanded(
                      child: ListView.builder(
                        itemCount: _chapters.length,
                        itemBuilder: (context, i) {
                          final c = _chapters[i];
                          return ListTile(
                            dense: true,
                            title: Text(c.title,
                                style: c.isVolume
                                    ? const TextStyle(
                                        fontWeight: FontWeight.bold)
                                    : null),
                            trailing: c.isVip
                                ? const Chip(
                                    label: Text('VIP'),
                                    visualDensity: VisualDensity.compact)
                                : null,
                          );
                        },
                      ),
                    ),
                  ],
                ),
    );
  }
}
