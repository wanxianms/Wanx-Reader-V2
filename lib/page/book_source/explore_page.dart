// [book-source] Explore (发现) page: pick source, category chips, book list.
import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/page/book_source/book_detail_page.dart';
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/page/book_source/source_list_page.dart';
import 'package:dio/dio.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

class SourceExplorePage extends StatefulWidget {
  const SourceExplorePage({super.key});

  @override
  State<SourceExplorePage> createState() => _SourceExplorePageState();
}

class _SourceExplorePageState extends State<SourceExplorePage> {
  List<BookSource> _sources = [];
  BookSource? _source;
  List<ExploreCategory> _categories = [];
  ExploreCategory? _category;
  final Map<String, dynamic> _infoMap = {};
  List<SearchBook> _books = [];
  int _page = 1;
  bool _loading = false;
  String? _error;

  /// Monotonic request generation: every new source/category/page/
  /// action request supersedes the previous one. A response whose
  /// generation is no longer current is discarded instead of
  /// overwriting newer state (switching source or category while a
  /// slow request is in flight). The matching [CancelToken] also
  /// aborts the underlying HTTP fetch where the stack supports it;
  /// JS evaluation cannot be cancelled, so generation discard is
  /// the guarantee there.
  int _generation = 0;
  CancelToken? _cancelToken;

  int _beginRequest() {
    final gen = ++_generation;
    _cancelToken?.cancel('superseded');
    _cancelToken = CancelToken();
    return gen;
  }

  bool _isCurrent(int gen) => mounted && gen == _generation;

  @override
  void initState() {
    super.initState();
    bookSourceActionHandler = _handleAction;
    _init();
  }

  @override
  void dispose() {
    // Invalidate and cancel any in-flight request so its result
    // can never land after the page is gone.
    _generation++;
    _cancelToken?.cancel('disposed');
    _cancelToken = null;
    if (bookSourceActionHandler == _handleAction) {
      bookSourceActionHandler = null;
    }
    super.dispose();
  }

  Future<void> _handleAction(Map<String, dynamic> action) async {
    if (!mounted) return;
    switch (action['type']) {
      case 'search':
        final key = '${action['key'] ?? ''}'.trim();
        if (key.isEmpty) {
          sourceToast('请输入关键字');
          return;
        }
        final source = _source;
        if (source == null) {
          sourceToast('请先选择书源');
          return;
        }
        final gen = _beginRequest();
        final token = _cancelToken!;
        setState(() { _loading = true; _error = null; _books = []; });
        try {
          final books =
              await bookSourceService.search(source, key, cancelToken: token);
          if (!_isCurrent(gen)) return;
          setState(() { _books = books; _loading = false;
            if (books.isEmpty) _error = '搜索无结果'; });
        } catch (e) {
          if (_isCurrent(gen)) {
            setState(() { _loading = false; _error = '$e'; });
          }
        }
      case 'refreshExplore':
        if (_source != null) {
          await _selectSource(_source!, restoreCategory: true);
        }
      case 'login':
        if (_source != null) await openSourceLogin(context, _source!);
      case 'explore':
        final url = '${action['url'] ?? ''}';
        if (url.isNotEmpty) {
          await _selectCategory((name: '${action['title'] ?? ''}', url: url,
              type: '', action: '', chars: <String>[], defaultValue: ''));
        }
    }
  }

  Future<void> _runCategoryAction(ExploreCategory c) async {
    final source = _source;
    if (source == null || c.action.trim().isEmpty) return;
    final gen = _beginRequest();
    setState(() { _loading = true; _error = null; });
    try {
      await bookSourceService.evalAction(source, c.action, infoMap: _infoMap);
      // The action may itself have started a search / explore /
      // refresh via the action handler; that newer request owns
      // the state now, so this continuation must not touch it.
      if (!_isCurrent(gen)) return;
      setState(() => _loading = false);
      // Actions usually change config; refresh categories to reflect
      // it, restoring the category the user was viewing (with the
      // new filter values). Search actions already filled the
      // list; don't overwrite it.
      if (!c.action.contains('searchBook')) {
        await _selectSource(source, restoreCategory: true);
      }
    } catch (e) {
      if (_isCurrent(gen)) {
        setState(() { _loading = false; _error = '$e'; });
      }
    }
  }

  Future<void> _init() async {
    final gen = _generation;
    final sources = await bookSourceDao.listSources(onlyEnabled: true);
    if (!mounted || gen != _generation) return;
    setState(() => _sources =
        sources.where((s) => s.exploreUrl.trim().isNotEmpty).toList());
    if (_sources.isNotEmpty) await _selectSource(_sources.first);
  }

  /// Load [source]'s categories. Switching to a different source
  /// clears filter values; refreshing the same source keeps them.
  /// Categories are *not* auto-requested afterwards — the user
  /// taps a category to load it. [restoreCategory] (explicit
  /// refresh / filter action) reloads the category already being
  /// viewed, which is a continuation, not an auto first-category.
  Future<void> _selectSource(BookSource source,
      {bool restoreCategory = false}) async {
    if (!mounted) return;
    final switching = _source?.bookSourceUrl != source.bookSourceUrl;
    final prevCategory =
        (restoreCategory && !switching) ? _category : null;
    final gen = _beginRequest();
    setState(() {
      _source = source;
      if (switching) _infoMap.clear();
      _categories = [];
      _category = null;
      _books = [];
      _loading = true;
      _error = null;
    });
    try {
      final categories = await bookSourceService.exploreCategories(source,
          infoMap: Map<String, dynamic>.from(_infoMap));
      if (!_isCurrent(gen)) return;
      for (final c in categories) {
        if (c.defaultValue.isNotEmpty) {
          _infoMap.putIfAbsent(c.name, () => c.defaultValue);
        }
      }
      setState(() {
        _categories = categories;
        _loading = false;
        if (categories.isEmpty) {
          _error = '该书源没有发现分类（exploreUrl 返回为空或无法解析）';
        }
      });
      if (prevCategory != null) {
        ExploreCategory? restore;
        for (final c in categories) {
          if (c.url.isNotEmpty &&
              c.action.isEmpty &&
              c.name == prevCategory.name &&
              c.url == prevCategory.url) {
            restore = c;
            break;
          }
        }
        // Filter scripts may regenerate URLs; fall back to name.
        if (restore == null) {
          for (final c in categories) {
            if (c.url.isNotEmpty &&
                c.action.isEmpty &&
                c.name == prevCategory.name) {
              restore = c;
              break;
            }
          }
        }
        if (restore != null && _isCurrent(gen)) {
          await _selectCategory(restore);
        }
      }
    } catch (e) {
      if (_isCurrent(gen)) {
        setState(() {
          _loading = false;
          _error = '$e';
        });
      }
    }
  }

  Future<void> _selectCategory(ExploreCategory category) async {
    if (category.url.isEmpty) return;
    setState(() {
      _category = category;
      _books = [];
      _page = 1;
      _loading = true;
      _error = null;
    });
    await _loadPage(1);
  }

  Future<void> _loadPage(int page) async {
    final source = _source;
    final category = _category;
    if (source == null || category == null || !mounted) return;
    final gen = _beginRequest();
    final token = _cancelToken!;
    // Snapshot filters at request start so mid-flight edits do not
    // change what this request asks for.
    final infoMap = Map<String, dynamic>.from(_infoMap);
    setState(() => _loading = true);
    try {
      final books = await bookSourceService.explore(source, category.url,
          page: page, cancelToken: token, infoMap: infoMap);
      if (!_isCurrent(gen)) return;
      setState(() {
        _books = page == 1 ? books : [..._books, ...books];
        _page = page;
        _loading = false;
        if (books.isEmpty && page == 1) {
          _error = bookSourceService.lastEmptyReason.isEmpty
              ? '该分类没有书籍'
              : '该分类没有书籍：${bookSourceService.lastEmptyReason}';
        }
      });
    } catch (e) {
      if (_isCurrent(gen)) {
        setState(() {
          _loading = false;
          _error = '$e';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_sources.isEmpty && !_loading) {
      return EmptySourcesHint(
          onManage: () => Navigator.push(context,
              CupertinoPageRoute(builder: (_) => const SourceListPage())));
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Row(
            children: [
              Expanded(
                child: DropdownButton<BookSource>(
                  isExpanded: true,
                  value: _source,
                  hint: const Text('选择书源'),
                  items: [
                    for (final s in _sources)
                      DropdownMenuItem(
                          value: s, child: Text(s.bookSourceName)),
                  ],
                  onChanged: (s) {
                    if (s != null) {
                      _selectSource(s,
                          restoreCategory:
                              s.bookSourceUrl == _source?.bookSourceUrl);
                    }
                  },
                ),
              ),
              IconButton(
                icon: const Icon(Icons.refresh),
                tooltip: '刷新分类',
                onPressed: _source == null
                    ? null
                    : () => _selectSource(_source!, restoreCategory: true),
              ),
            ],
          ),
        ),
        if (_categories.isNotEmpty)
          SizedBox(
            height: 56,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              itemCount: _categories.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (context, i) {
                final c = _categories[i];
                if (c.type == 'text') {
                  return SizedBox(
                    width: 180,
                    child: TextField(
                      decoration:
                          InputDecoration(labelText: c.name, isDense: true),
                      onChanged: (v) => _infoMap[c.name] = v,
                    ),
                  );
                } else if (c.type == 'select' && c.chars.isNotEmpty) {
                  return DropdownButton<String>(
                    hint: Text(c.name),
                    value: _infoMap[c.name] as String? ??
                        (c.defaultValue.isEmpty ? null : c.defaultValue),
                    items: [
                      for (final ch in c.chars)
                        DropdownMenuItem(value: ch, child: Text(ch)),
                    ],
                    onChanged: (v) async {
                      setState(() => _infoMap[c.name] = v);
                      await _runCategoryAction(c);
                    },
                  );
                } else if (c.type == 'button' || c.action.isNotEmpty) {
                  return ActionChip(
                    label: Text(c.name),
                    onPressed: () => _runCategoryAction(c),
                  );
                } else if (c.url.isEmpty) {
                  return Center(
                    child: Text(c.name,
                        style: const TextStyle(fontWeight: FontWeight.bold)),
                  );
                } else {
                  return ChoiceChip(
                    label: Text(c.name),
                    selected:
                        _category?.url == c.url && _category?.name == c.name,
                    onSelected: (_) => _selectCategory(c),
                  );
                }
              },
            ),
          ),
        if (!_loading &&
            _error == null &&
            _category == null &&
            _books.isEmpty &&
            _categories.any((c) => c.url.isNotEmpty && c.action.isEmpty))
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('请选择分类查看书籍', textAlign: TextAlign.center),
          ),
        if (_loading) const LinearProgressIndicator(),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.all(16),
            child: Text(_error!, textAlign: TextAlign.center),
          ),
        Expanded(
          child: ListView.builder(
            itemCount: _books.length + (_books.isEmpty ? 0 : 1),
            itemBuilder: (context, i) {
              if (i == _books.length) {
                return Padding(
                  padding: const EdgeInsets.all(16),
                  child: OutlinedButton(
                    onPressed: _loading ? null : () => _loadPage(_page + 1),
                    child: const Text('加载下一页'),
                  ),
                );
              }
              final book = _books[i];
              return SearchBookTile(
                book: book,
                onTap: () => Navigator.push(
                  context,
                  CupertinoPageRoute(
                      builder: (_) => SourceBookDetailPage(
                          source: _source!, book: book)),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}
