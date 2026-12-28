// [book-source] Search across enabled sources.
import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/page/book_source/book_detail_page.dart';
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/page/book_source/source_list_page.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/cupertino.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';

class SourceSearchPage extends StatefulWidget {
  const SourceSearchPage({super.key});

  @override
  State<SourceSearchPage> createState() => _SourceSearchPageState();
}

class _SourceSearchPageState extends State<SourceSearchPage> {
  final _controller = TextEditingController();
  List<BookSource> _sources = [];
  bool _sourcesLoaded = false;
  List<SearchBook> _results = [];
  bool _searching = false;
  bool _searched = false;
  String _status = '';
  CancelToken? _searchCancelToken;
  int _searchGeneration = 0;

  /// Result filter by source name; '' = all sources. Results stream
  /// in per source, so filtering is purely presentational.
  String _sourceFilter = '';

  @override
  void initState() {
    super.initState();
    _refreshSources();
  }

  Future<void> _refreshSources() async {
    try {
      final list = await bookSourceDao.listSources(onlyEnabled: true);
      if (mounted) {
        setState(() {
          _sources = list;
          _sourcesLoaded = true;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _sourcesLoaded = true);
    }
  }

  @override
  void dispose() {
    _searchGeneration++;
    _searchCancelToken?.cancel('disposed');
    _controller.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final keyword = _controller.text.trim();
    if (keyword.isEmpty || _searching) return;
    final sources = await bookSourceDao.listSources(onlyEnabled: true);
    // Pasting a book link: match sources by bookUrlPattern (host
    // fallback) and open the detail directly instead of searching.
    if (keyword.startsWith('http://') || keyword.startsWith('https://')) {
      if (!mounted) return;
      final matched =
          bookSourceService.matchingSourcesForUrl(sources, keyword);
      setState(() {
        _sources = sources;
        _searched = true;
        _sourceFilter = '';
        _results = matched
            .map((source) => SearchBook(
                  name: '链接书籍',
                  bookUrl: keyword,
                  sourceUrl: source.bookSourceUrl,
                  sourceName: source.bookSourceName,
                ))
            .toList();
        _status = matched.isEmpty
            ? '没有书源能匹配这个链接'
            : '链接匹配到 ${matched.length} 个书源';
      });
      if (matched.length == 1) _open(_results.first);
      return;
    }
    if (!mounted) return;
    setState(() {
      _sources = sources;
      _results = [];
      _searched = true;
      _sourceFilter = '';
      _searching = true;
      _status = '';
    });
    // Bounded concurrency with per-source isolation: one slow or
    // failing source neither blocks nor cancels the others, results
    // stream in as they arrive, and leaving the page (or tapping
    // stop) cancels the whole round through one token. Each source
    // gets its own hard deadline so a hung source cannot occupy the
    // search indefinitely.
    final generation = ++_searchGeneration;
    final cancelToken = CancelToken();
    _searchCancelToken = cancelToken;
    final queue = sources.where((s) => s.searchUrl.trim().isNotEmpty).toList();
    final total = queue.length;
    var done = 0;
    var failed = 0;
    Future<void> worker() async {
      while (queue.isNotEmpty && !cancelToken.isCancelled) {
        final source = queue.removeAt(0);
        try {
          final books = await bookSourceService.search(source, keyword,
              cancelToken: cancelToken,
              deadline: DateTime.now().add(const Duration(seconds: 35)));
          if (!mounted || generation != _searchGeneration) return;
          setState(() => _results = [..._results, ...books]);
        } catch (e) {
          if (e is DioException && CancelToken.isCancel(e)) return;
          failed++;
        } finally {
          done++;
          if (mounted && generation == _searchGeneration && _searching) {
            setState(() => _status =
                '已搜 $done/$total 个书源${failed > 0 ? '，$failed 个失败' : ''}…');
          }
        }
      }
    }

    await Future.wait([for (var i = 0; i < 4; i++) worker()]);
    if (mounted && generation == _searchGeneration) {
      setState(() {
        _searching = false;
        _status = cancelToken.isCancelled
            ? '已停止搜索，共 ${_results.length} 条'
            : _results.isEmpty
                ? '没有搜到结果${failed > 0 ? '（$failed 个书源失败）' : ''}'
                : '共 ${_results.length} 条${failed > 0 ? '，$failed 个书源失败' : ''}';
      });
    }
  }

  void _open(SearchBook book) {
    final source = _sources.firstWhere(
        (s) => s.bookSourceUrl == book.sourceUrl,
        orElse: () => _sources.first);
    Navigator.push(
      context,
      CupertinoPageRoute(
          builder: (_) => SourceBookDetailPage(source: source, book: book)),
    );
  }

  List<SearchBook> get _visibleResults => _sourceFilter.isEmpty
      ? _results
      : _results.where((b) => b.sourceName == _sourceFilter).toList();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final counts = <String, int>{};
    for (final book in _results) {
      counts[book.sourceName] = (counts[book.sourceName] ?? 0) + 1;
    }
    final visible = _visibleResults;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(
              left: WanxSpace.page,
              top: WanxSpace.md,
              right: WanxSpace.page,
              bottom: WanxSpace.sm,
          ),
          child: WanxSearchField(
            controller: _controller,
            hintText: '输入书名或作者，或粘贴书籍链接',
            semanticLabel: '找书搜索框，输入书名、作者或粘贴书籍链接',
            onSubmitted: (_) => _search(),
          ),
        ),
        if (_searching)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: WanxSpace.page),
            child: Row(children: [
              Expanded(
                child: WanxProgressBar(
                  value: null,
                  semanticLabel: '正在搜索，$_status',
                ),
              ),
              TextButton(
                onPressed: () => _searchCancelToken?.cancel('user'),
                child: const Text('停止'),
              ),
            ]),
          ),
        if (_status.isNotEmpty)
          Semantics(
            liveRegion: true,
            child: Padding(
              padding: const EdgeInsets.only(
                  left: WanxSpace.page,
                  top: WanxSpace.sm,
                  right: WanxSpace.page,
              ),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  _status,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                ),
              ),
            ),
          ),
        if (counts.length > 1)
          WanxFilterBar<String>(
            semanticLabel: '按书源筛选结果',
            selected: _sourceFilter,
            onSelected: (value) => setState(() => _sourceFilter = value),
            options: [
              WanxFilterOption(
                  value: '', label: '全部来源', count: _results.length),
              for (final entry in counts.entries)
                WanxFilterOption(
                    value: entry.key, label: entry.key, count: entry.value),
            ],
          ),
        Expanded(
          child: !_sourcesLoaded && !_searching
              ? const WanxStateView(
                  icon: Icons.hourglass_top_outlined,
                  title: '正在加载书源…',
                )
              : _sources.isEmpty && !_searching && _results.isEmpty
                  ? EmptySourcesHint(onManage: () async {
                      await Navigator.push(
                          context,
                          CupertinoPageRoute(
                              builder: (_) => const SourceListPage()));
                      // Sources may have been imported there; the tab
                      // is kept alive, so reload instead of showing
                      // the empty hint until restart.
                      await _refreshSources();
                    })
                  : !_searched
                  ? const WanxStateView(
                      icon: Icons.search,
                      title: '在所有已启用书源里找书',
                      message: '输入书名或作者开始搜索；也可以直接粘贴书籍链接打开详情。',
                    )
                  : visible.isEmpty && !_searching
                      ? WanxStateView(
                          icon: Icons.search_off,
                          title: _sourceFilter.isEmpty
                              ? '没有搜到结果'
                              : '该来源没有结果',
                          message: _sourceFilter.isEmpty
                              ? '换个关键词，或到书源管理里启用更多书源再试。'
                              : '切换到「全部来源」查看其他书源的结果。',
                          primaryLabel:
                              _sourceFilter.isEmpty ? null : '查看全部来源',
                          onPrimary: _sourceFilter.isEmpty
                              ? null
                              : () => setState(() => _sourceFilter = ''),
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.only(
                              top: WanxSpace.sm, bottom: WanxSpace.xl),
                          itemCount: visible.length,
                          itemBuilder: (context, i) => SearchBookTile(
                              book: visible[i],
                              onTap: () => _open(visible[i])),
                        ),
        ),
      ],
    );
  }
}
