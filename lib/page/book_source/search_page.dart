// [book-source] Search across enabled sources.
import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/page/book_source/book_detail_page.dart';
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/page/book_source/source_list_page.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

class SourceSearchPage extends StatefulWidget {
  const SourceSearchPage({super.key});

  @override
  State<SourceSearchPage> createState() => _SourceSearchPageState();
}

class _SourceSearchPageState extends State<SourceSearchPage> {
  final _controller = TextEditingController();
  List<BookSource> _sources = [];
  List<SearchBook> _results = [];
  bool _searching = false;
  String _status = '';

  @override
  void initState() {
    super.initState();
    bookSourceDao.listSources(onlyEnabled: true).then((list) {
      if (mounted) setState(() => _sources = list);
    });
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
      _searching = true;
      _status = '';
    });
    for (final source in sources) {
      if (source.searchUrl.trim().isEmpty) continue;
      if (mounted) setState(() => _status = '正在搜 ${source.bookSourceName}…');
      try {
        final books = await bookSourceService.search(source, keyword);
        if (!mounted) return;
        setState(() => _results = [..._results, ...books]);
      } catch (e) {
        if (mounted) {
          setState(() => _status = '${source.bookSourceName} 搜索失败：$e');
        }
      }
    }
    if (mounted) {
      setState(() {
        _searching = false;
        _status = _results.isEmpty ? '没有搜到结果' : '共 ${_results.length} 条';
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

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: TextField(
            controller: _controller,
            textInputAction: TextInputAction.search,
            onSubmitted: (_) => _search(),
            decoration: InputDecoration(
              hintText: '输入书名或作者，或粘贴书籍链接',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: IconButton(
                  icon: const Icon(Icons.arrow_forward), onPressed: _search),
              border: const OutlineInputBorder(),
            ),
          ),
        ),
        if (_searching) const LinearProgressIndicator(),
        if (_status.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Align(
                alignment: Alignment.centerLeft, child: Text(_status)),
          ),
        Expanded(
          child: _sources.isEmpty && !_searching
              ? EmptySourcesHint(
                  onManage: () => Navigator.push(
                      context,
                      CupertinoPageRoute(
                          builder: (_) => const SourceListPage())))
              : ListView.builder(
                  itemCount: _results.length,
                  itemBuilder: (context, i) => SearchBookTile(
                      book: _results[i], onTap: () => _open(_results[i])),
                ),
        ),
      ],
    );
  }
}
