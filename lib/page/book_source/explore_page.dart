// [book-source] Explore (发现) page: pick source, category chips, book list.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/page/book_source/book_detail_page.dart';
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/page/book_source/source_list_page.dart';
import 'package:anx_reader/utils/share_file.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:dio/dio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

class SourceExplorePage extends StatefulWidget {
  const SourceExplorePage({super.key});

  @override
  State<SourceExplorePage> createState() => _SourceExplorePageState();
}

/// Which lane currently owns the book list. Search results and
/// explore-category results are separate states: next-page and
/// retry dispatch by this mode, so paging after a search never
/// appends category books (or vice versa).
enum _ListMode { none, explore, search }

class _SourceExplorePageState extends State<SourceExplorePage> {
  List<BookSource> _sources = [];

  /// Enabled sources exist but none may be explored (all
  /// enabledExplore=false or exploreUrl empty): say so instead of
  /// the generic "no sources yet" hint.
  bool _hasUnexplorableSources = false;
  BookSource? _source;
  List<ExploreCategory> _categories = [];
  ExploreCategory? _category;
  final Map<String, dynamic> _infoMap = {};
  List<SearchBook> _books = [];
  int _page = 1;
  _ListMode _listMode = _ListMode.none;
  String _searchKey = '';
  Timer? _filterDebounce;

  /// Category and list state are independent: a list failure must
  /// not clear categories, a category failure keeps the source
  /// picker (with retry), and empty is shown separately from error.
  bool _isLoadingCategories = true;
  bool _isLoadingBooks = false;
  String? _categoryError;
  String? _listError;

  /// Manual-verification address for the current category/list
  /// error, set only when that error is a captcha/human wall.
  /// Non-null turns the error banner's action into 「人机验证」
  /// and pops the verification dialog once per failure.
  String? _categoryVerifyUrl;
  String? _listVerifyUrl;
  bool _verifyPrompting = false;
  String? _categoryEmptyMessage;
  String? _listEmptyMessage;

  /// Labelled rule fallback note (ruleExplore empty -> ruleSearch)
  /// from the service; shown above the list, never silent.
  String? _listNotice;

  /// Separate monotonic request ids + cancel tokens per lane.
  /// Switching category supersedes only the list lane; switching
  /// source supersedes both; dispose cancels both. A response is
  /// applied only when mounted, its id is still current, and the
  /// source (and category, for the list lane) still match.
  int _sourceRequestId = 0;
  int _listRequestId = 0;
  CancelToken? _categoryCancelToken;
  CancelToken? _listCancelToken;

  int _beginCategoryRequest() {
    final id = ++_sourceRequestId;
    _categoryCancelToken?.cancel('superseded');
    _categoryCancelToken = CancelToken();
    return id;
  }

  int _beginListRequest() {
    final id = ++_listRequestId;
    _listCancelToken?.cancel('superseded');
    _listCancelToken = CancelToken();
    return id;
  }

  /// Cancel/invalidate the list lane without starting a new request
  /// (source switch, dispose).
  void _cancelListRequest() {
    _listRequestId++;
    _listCancelToken?.cancel('superseded');
    _listCancelToken = null;
  }

  bool _isCurrentCategory(int id, String sourceUrl) =>
      mounted &&
      id == _sourceRequestId &&
      _source?.bookSourceUrl == sourceUrl;

  bool _isCurrentList(int id, String sourceUrl,
          {ExploreCategory? category, String? searchKey}) =>
      mounted &&
      id == _listRequestId &&
      _source?.bookSourceUrl == sourceUrl &&
      (category == null ||
          (_listMode == _ListMode.explore &&
              _category?.name == category.name &&
              _category?.url == category.url)) &&
      (searchKey == null ||
          (_listMode == _ListMode.search && _searchKey == searchKey));

  static bool _isCancel(Object e) =>
      e is DioException && CancelToken.isCancel(e);

  @override
  void initState() {
    super.initState();
    bookSourceActionHandler = _handleAction;
    _init();
  }

  @override
  void dispose() {
    _filterDebounce?.cancel();
    // Invalidate and cancel both lanes so no result can land
    // after the page is gone.
    _sourceRequestId++;
    _categoryCancelToken?.cancel('disposed');
    _categoryCancelToken = null;
    _cancelListRequest();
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
        if (_source == null) {
          sourceToast('请先选择书源');
          return;
        }
        await _searchBooks(key, 1);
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

  /// Where manual verification should open for [e], or null when
  /// [e] is not a captcha/human wall. Classified errors carry the
  /// exact address; JS-path failures only carry the wording, so
  /// those open the source home (which re-triggers / clears the
  /// same wall and syncs its cookies to this source).
  String? _verifyUrlFor(Object e) {
    if (e is SourceException && e.needsManualVerify) {
      return e.challengeUrl;
    }
    final message = '$e';
    if (message.contains('验证码') || message.contains('人机验证')) {
      final home = _source?.bookSourceUrl ?? '';
      if (home.startsWith('http')) return home;
    }
    return null;
  }

  void _noteListError(Object e) {
    _listError = '$e';
    _listVerifyUrl = _verifyUrlFor(e);
    final url = _listVerifyUrl;
    if (url != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _promptVerify(url, _retryList);
      });
    }
  }

  void _noteCategoryError(Object e) {
    _categoryError = '$e';
    _categoryVerifyUrl = _verifyUrlFor(e);
    final url = _categoryVerifyUrl;
    final source = _source;
    if (url != null && source != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _promptVerify(
              url, () => _selectSource(source, restoreCategory: true));
        }
      });
    }
  }

  /// Captcha detected: dialog first, then the verification
  /// WebView, then retry the request that hit the wall.
  Future<void> _promptVerify(String url, VoidCallback retry) async {
    final source = _source;
    if (source == null || _verifyPrompting || !mounted) return;
    _verifyPrompting = true;
    try {
      final done = await promptManualVerify(context, source, url: url);
      if (done && mounted) retry();
    } finally {
      _verifyPrompting = false;
    }
  }

  /// Banner tap: straight into the verification WebView (the user
  /// already chose it), then retry.
  Future<void> _verifyThen(String url, VoidCallback retry) async {
    final source = _source;
    if (source == null || _verifyPrompting || !mounted) return;
    _verifyPrompting = true;
    try {
      await openManualVerify(context, source, url: url);
      if (mounted) retry();
    } finally {
      _verifyPrompting = false;
    }
  }

  Future<void> _runCategoryAction(ExploreCategory c) async {
    final source = _source;
    if (source == null) return;
    if (c.action.trim().isEmpty) {
      await _applyFilterChange(c);
      return;
    }
    // List lane: an action that itself starts a search/explore/
    // refresh supersedes this continuation via the list id (a
    // source refresh cancels the list lane too). The action runs
    // with this lane's cancel token and the service's hard
    // deadline (Header JS included), so a hung script ends in a
    // timeout error instead of spinning forever.
    final id = _beginListRequest();
    final token = _listCancelToken!;
    setState(() {
      _isLoadingBooks = true;
      _listError = null;
      _listVerifyUrl = null;
    });
    try {
      await bookSourceService.evalAction(source, c.action,
          infoMap: Map<String, dynamic>.from(_infoMap),
          cancelToken: token,
          key: _listMode == _ListMode.search ? _searchKey : '',
          page: _page);
      if (!_isCurrentList(id, source.bookSourceUrl)) return;
      setState(() => _isLoadingBooks = false);
      // Actions usually change config; refresh categories to reflect
      // it, restoring the category the user was viewing (with the
      // new filter values). Search actions already filled the
      // list; don't overwrite it.
      if (!c.action.contains('searchBook')) {
        await _selectSource(source, restoreCategory: true);
      }
    } catch (e) {
      if (!_isCurrentList(id, source.bookSourceUrl)) return;
      setState(() {
        _isLoadingBooks = false;
        if (!_isCancel(e)) _noteListError(e);
      });
    }
  }

  /// A filter value changed (select/text). With an action, run it;
  /// without one, the value feeds the category script and the
  /// list-parse JS, so regenerate categories and reload the
  /// viewed category with the new values — the change takes
  /// effect immediately instead of waiting for a manual refresh.
  /// When nothing is being viewed yet, the next category tap
  /// simply picks the stored value up.
  Future<void> _applyFilterChange(ExploreCategory c) async {
    if (!mounted || _source == null) return;
    if (c.action.trim().isNotEmpty) {
      await _runCategoryAction(c);
      return;
    }
    if (_listMode == _ListMode.explore && _category != null) {
      await _selectSource(_source!, restoreCategory: true);
    } else if (mounted) {
      setState(() {});
    }
  }

  void _onTextFilterChanged(ExploreCategory c, String value) {
    _infoMap[c.name] = value;
    _filterDebounce?.cancel();
    _filterDebounce = Timer(const Duration(milliseconds: 900), () {
      if (mounted) _applyFilterChange(c);
    });
  }

  /// Search lane: own mode/key/page, hard deadline like the
  /// explore list, results never mixed with category books.
  Future<void> _searchBooks(String key, int page) async {
    final source = _source;
    if (source == null || !mounted) return;
    _filterDebounce?.cancel();
    final id = _beginListRequest();
    final token = _listCancelToken!;
    setState(() {
      _listMode = _ListMode.search;
      _searchKey = key;
      _isLoadingBooks = true;
      _listError = null;
      _listVerifyUrl = null;
      if (page == 1) {
        _listEmptyMessage = null;
        _listNotice = null;
        _books = [];
        _page = 1;
      }
    });
    try {
      final books = await bookSourceService.search(source, key,
          page: page,
          cancelToken: token,
          deadline: DateTime.now().add(SourceService.exploreListBudget));
      if (!_isCurrentList(id, source.bookSourceUrl, searchKey: key)) return;
      setState(() {
        _books = page == 1 ? books : [..._books, ...books];
        _page = page;
        _isLoadingBooks = false;
        if (books.isEmpty && page == 1) _listEmptyMessage = '搜索无结果';
      });
    } catch (e) {
      if (!_isCurrentList(id, source.bookSourceUrl, searchKey: key)) return;
      setState(() {
        _isLoadingBooks = false;
        if (!_isCancel(e)) _noteListError(e);
      });
    }
  }

  void _loadNextPage() {
    if (_isLoadingBooks) return;
    switch (_listMode) {
      case _ListMode.explore:
        _loadPage(_page + 1);
      case _ListMode.search:
        _searchBooks(_searchKey, _page + 1);
      case _ListMode.none:
        break;
    }
  }

  void _retryList() {
    if (_isLoadingBooks) return;
    final page = _books.isEmpty ? 1 : _page + 1;
    switch (_listMode) {
      case _ListMode.explore:
        _loadPage(page);
      case _ListMode.search:
        _searchBooks(_searchKey, page);
      case _ListMode.none:
        break;
    }
  }

  /// Open source management, then reload: this tab is kept alive,
  /// so sources imported there would otherwise never appear here.
  Future<void> _manageSources() async {
    await Navigator.push(context,
        CupertinoPageRoute(builder: (_) => const SourceListPage()));
    if (!mounted) return;
    setState(() => _isLoadingCategories = true);
    await _init();
  }

  Future<void> _init() async {
    final List<BookSource> sources;
    try {
      sources = await bookSourceDao.listSources(onlyEnabled: true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _isLoadingCategories = false;
          _categoryError = '$e';
        });
      }
      return;
    }
    if (!mounted) return;
    // Only sources that may actually be explored: enabledExplore
    // off or no exploreUrl means no request is ever issued for
    // them (the service layer enforces the same gates with an
    // explicit config error). Dedupe by the stable source id
    // (bookSourceUrl) so the picker can key on it safely.
    final seenIds = <String>{};
    setState(() {
      _sources = sources
          .where((s) =>
              s.enabledExplore &&
              s.exploreUrl.trim().isNotEmpty &&
              seenIds.add(s.bookSourceUrl))
          .toList();
      _hasUnexplorableSources = sources.isNotEmpty && _sources.isEmpty;
    });
    if (_sources.isNotEmpty) {
      await _selectSource(_sources.first);
    } else if (mounted) {
      setState(() => _isLoadingCategories = false);
    }
  }

  /// Load [source]'s categories, cancelling both lanes first.
  /// Switching to a different source clears filter values;
  /// refreshing the same source keeps them. Categories are *not*
  /// auto-requested afterwards — the user taps a category to load
  /// it. [restoreCategory] (explicit refresh / filter action)
  /// reloads the category already being viewed, which is a
  /// continuation, not an auto first-category.
  Future<void> _selectSource(BookSource source,
      {bool restoreCategory = false}) async {
    if (!mounted) return;
    final switching = _source?.bookSourceUrl != source.bookSourceUrl;
    final prevCategory =
        (restoreCategory && !switching) ? _category : null;
    _filterDebounce?.cancel();
    _cancelListRequest();
    final id = _beginCategoryRequest();
    final token = _categoryCancelToken!;
    setState(() {
      _source = source;
      if (switching) _infoMap.clear();
      _categories = [];
      _category = null;
      _books = [];
      _page = 1;
      _listMode = _ListMode.none;
      _searchKey = '';
      _isLoadingCategories = true;
      _isLoadingBooks = false;
      _categoryError = null;
      _categoryVerifyUrl = null;
      _listError = null;
      _listVerifyUrl = null;
      _categoryEmptyMessage = null;
      _listEmptyMessage = null;
      _listNotice = null;
    });
    try {
      final categories = await bookSourceService.exploreCategories(source,
          infoMap: Map<String, dynamic>.from(_infoMap),
          cancelToken: token);
      if (!_isCurrentCategory(id, source.bookSourceUrl)) return;
      for (final c in categories) {
        if (c.defaultValue.isNotEmpty) {
          _infoMap.putIfAbsent(c.name, () => c.defaultValue);
        }
      }
      setState(() {
        _categories = categories;
        _isLoadingCategories = false;
        if (categories.isEmpty) {
          _categoryEmptyMessage =
              '该书源没有发现分类（exploreUrl 返回为空或无法解析），可刷新重试或切换书源';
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
        if (restore != null && _isCurrentCategory(id, source.bookSourceUrl)) {
          await _selectCategory(restore);
        }
      }
    } catch (e) {
      if (!_isCurrentCategory(id, source.bookSourceUrl)) return;
      setState(() {
        _isLoadingCategories = false;
        // Cancellation is not an error; the source picker and
        // refresh stay available either way for a retry.
        if (!_isCancel(e)) _noteCategoryError(e);
      });
    }
  }

  Future<void> _selectCategory(ExploreCategory category) async {
    if (_source == null || !mounted) return;
    if (category.url.trim().isEmpty) {
      // Explicit config error, not a silent no-op and never a
      // synthesised '<base>/explore' request. (Group-heading
      // categories are not tappable; this covers script-driven
      // explore actions with an empty URL.)
      setState(() {
        _isLoadingBooks = false;
        _listError = '发现分类 URL 为空（配置错误），未发起请求';
      });
      return;
    }
    // Only the list lane is superseded (in _loadPage); an
    // in-flight category load is untouched.
    _filterDebounce?.cancel();
    setState(() {
      _listMode = _ListMode.explore;
      _searchKey = '';
      _category = category;
      _books = [];
      _page = 1;
      _isLoadingBooks = true;
      _listError = null;
      _listVerifyUrl = null;
      _listEmptyMessage = null;
      _listNotice = null;
    });
    await _loadPage(1);
  }

  Future<void> _loadPage(int page) async {
    final source = _source;
    final category = _category;
    if (source == null || category == null || !mounted) return;
    final id = _beginListRequest();
    final token = _listCancelToken!;
    // Snapshot filters at request start so mid-flight edits do not
    // change what this request asks for.
    final infoMap = Map<String, dynamic>.from(_infoMap);
    setState(() {
      _isLoadingBooks = true;
      _listError = null;
      _listVerifyUrl = null;
      if (page == 1) _listEmptyMessage = null;
    });
    try {
      final books = await bookSourceService.explore(source, category.url,
          page: page, cancelToken: token, infoMap: infoMap);
      if (!_isCurrentList(id, source.bookSourceUrl, category: category)) return;
      setState(() {
        _books = page == 1 ? books : [..._books, ...books];
        _page = page;
        _isLoadingBooks = false;
        _listNotice = bookSourceService.lastExploreNotice.isEmpty
            ? null
            : bookSourceService.lastExploreNotice;
        if (books.isEmpty && page == 1) {
          _listEmptyMessage = bookSourceService.lastEmptyReason.isEmpty
              ? '该分类没有书籍'
              : '该分类没有书籍：${bookSourceService.lastEmptyReason}';
        }
      });
    } catch (e) {
      if (!_isCurrentList(id, source.bookSourceUrl, category: category)) return;
      setState(() {
        _isLoadingBooks = false;
        // Categories (and already-loaded books) stay; cancellation
        // shows no error.
        if (!_isCancel(e)) _noteListError(e);
      });
    }
  }

  /// Export recent explore diagnostics (already sanitized:
  /// no credentials, query values or script text) as JSON via
  /// the system share sheet, so failures can be reported with
  /// stage/phase/status/errorKind instead of a screenshot.
  Future<void> _exportDiagnostics() async {
    final diagnostics = bookSourceService.diagnostics;
    if (diagnostics.isEmpty) {
      sourceToast('暂无发现诊断记录');
      return;
    }
    try {
      final payload = {
        'schema': 2,
        'exportedAt': DateTime.now().toIso8601String(),
        'count': diagnostics.length,
        'diagnostics': [for (final d in diagnostics) d.toJson()],
      };
      final dir = await getTemporaryDirectory();
      final stamp = DateTime.now()
          .toIso8601String()
          .replaceAll(RegExp(r'[:.]'), '-')
          .substring(0, 19);
      final file = File('${dir.path}/explore-diagnostics-$stamp.json');
      await file.writeAsString(
          const JsonEncoder.withIndent('  ').convert(payload));
      await shareFile(file: file, title: '发现诊断记录');
    } catch (e) {
      sourceToast('导出诊断失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (_sources.isEmpty && !_isLoadingCategories) {
      if (_hasUnexplorableSources) {
        return WanxStateView(
          icon: Icons.travel_explore,
          title: '已有书源，但无法发现',
          message: '现有书源均未启用发现（enabledExplore=false）'
              '或未配置发现地址（exploreUrl 为空），未发起请求。'
              '可到书源管理里检查，或改用找书搜索。',
          tone: WanxTone.warning,
          primaryLabel: '去管理书源',
          onPrimary: _manageSources,
        );
      }
      return EmptySourcesHint(onManage: _manageSources);
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(
              left: WanxSpace.page,
              top: WanxSpace.md,
              right: WanxSpace.page,
              bottom: WanxSpace.xs,
          ),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(
                  horizontal: WanxSpace.md, vertical: WanxSpace.xs),
              child: Row(
                children: [
                  Icon(Icons.rss_feed,
                      size: WanxIconSize.md, color: theme.colorScheme.primary),
                  const SizedBox(width: WanxSpace.sm),
                  Expanded(
                    // Keyed by the stable source id (bookSourceUrl),
                    // not object identity or display name: names
                    // collide, and a reloaded source list produces
                    // new objects for the same source.
                    child: Semantics(
                      label: '选择发现书源，当前 ${_source?.bookSourceName ?? '未选择'}',
                      child: DropdownButton<String>(
                        isExpanded: true,
                        underline: const SizedBox.shrink(),
                        value: _sources.any((s) =>
                                s.bookSourceUrl == _source?.bookSourceUrl)
                            ? _source?.bookSourceUrl
                            : null,
                        hint: const Text('选择书源'),
                        items: [
                          for (final s in _sources)
                            DropdownMenuItem(
                                value: s.bookSourceUrl,
                                child: Text(s.bookSourceName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis)),
                        ],
                        onChanged: (sourceId) {
                          if (sourceId == null) return;
                          for (final s in _sources) {
                            if (s.bookSourceUrl == sourceId) {
                              _selectSource(s,
                                  restoreCategory:
                                      sourceId == _source?.bookSourceUrl);
                              break;
                            }
                          }
                        },
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.refresh),
                    tooltip: '刷新分类',
                    onPressed: _source == null
                        ? null
                        : () =>
                            _selectSource(_source!, restoreCategory: true),
                  ),
                  IconButton(
                    icon: const Icon(Icons.bug_report_outlined),
                    tooltip: '导出诊断记录',
                    onPressed: _exportDiagnostics,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (_isLoadingCategories)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: WanxSpace.page),
            child: WanxProgressBar(
                value: null, semanticLabel: '正在加载发现分类'),
          ),
        if (_categoryError != null)
          WanxBanner(
            icon: Icons.error_outline,
            tone: WanxTone.danger,
            message: '发现分类加载失败：${_categoryError!}',
            actionLabel: _categoryVerifyUrl != null ? '人机验证' : '重试',
            onAction: _source == null
                ? null
                : _categoryVerifyUrl != null
                    ? () => _verifyThen(_categoryVerifyUrl!,
                        () => _selectSource(_source!, restoreCategory: true))
                    : () => _selectSource(_source!),
          ),
        if (_categoryEmptyMessage != null)
          WanxBanner(
            icon: Icons.info_outline,
            tone: WanxTone.warning,
            message: _categoryEmptyMessage!,
          ),
        if (_categories.isNotEmpty)
          SizedBox(
            // 48dp touch strip + vertical padding; grows with the
            // system text size so chips / filter fields never clip.
            height: (kWanxMinTouchTarget + WanxSpace.sm) *
                MediaQuery.textScalerOf(context).scale(1).clamp(1.0, 1.6),
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(
                  horizontal: WanxSpace.page, vertical: WanxSpace.sm),
              itemCount: _categories.length,
              separatorBuilder: (_, __) =>
                  const SizedBox(width: WanxSpace.sm),
              itemBuilder: (context, i) {
                final c = _categories[i];
                if (c.type == 'text') {
                  return SizedBox(
                    width: 180,
                    child: TextFormField(
                      key: ValueKey(
                          'filter-${_source?.bookSourceUrl}-${c.name}'),
                      initialValue: '${_infoMap[c.name] ?? ''}',
                      decoration:
                          InputDecoration(labelText: c.name, isDense: true),
                      onChanged: (v) => _onTextFilterChanged(c, v),
                      onFieldSubmitted: (v) {
                        _infoMap[c.name] = v;
                        _filterDebounce?.cancel();
                        _applyFilterChange(c);
                      },
                    ),
                  );
                } else if (c.type == 'select' && c.chars.isNotEmpty) {
                  final selected = _infoMap[c.name] as String? ??
                      (c.defaultValue.isEmpty ? null : c.defaultValue);
                  return Semantics(
                    label: '筛选 ${c.name}',
                    child: DropdownButton<String>(
                      hint: Text(c.name),
                      value: c.chars.contains(selected) ? selected : null,
                      items: [
                        for (final ch in c.chars)
                          DropdownMenuItem(value: ch, child: Text(ch)),
                      ],
                      onChanged: (v) async {
                        setState(() => _infoMap[c.name] = v);
                        await _applyFilterChange(c);
                      },
                    ),
                  );
                } else if (c.type == 'button' || c.action.isNotEmpty) {
                  return Semantics(
                    button: true,
                    label: c.name,
                    onTap: () => _runCategoryAction(c),
                    child: ExcludeSemantics(
                      child: Center(
                        child: ActionChip(
                          avatar:
                              const Icon(Icons.bolt, size: WanxIconSize.xs),
                          label: Text(c.name),
                          onPressed: () => _runCategoryAction(c),
                        ),
                      ),
                    ),
                  );
                } else if (c.url.isEmpty) {
                  return Semantics(
                    header: true,
                    child: Center(
                      child: Text(c.name,
                          style: theme.textTheme.labelLarge?.copyWith(
                              fontWeight: FontWeight.w700,
                              color: theme.colorScheme.onSurfaceVariant)),
                    ),
                  );
                } else {
                  final selected = _listMode == _ListMode.explore &&
                      _category?.url == c.url &&
                      _category?.name == c.name;
                  return Semantics(
                    button: true,
                    selected: selected,
                    label: '分类 ${c.name}',
                    child: ExcludeSemantics(
                      child: Center(
                        child: ChoiceChip(
                          label: Text(c.name),
                          selected: selected,
                          showCheckmark: false,
                          onSelected: (_) => _selectCategory(c),
                        ),
                      ),
                    ),
                  );
                }
              },
            ),
          ),
        if (_isLoadingBooks)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: WanxSpace.page),
            child:
                WanxProgressBar(value: null, semanticLabel: '正在加载书籍'),
          ),
        if (_listError != null)
          WanxBanner(
            icon: Icons.error_outline,
            tone: WanxTone.danger,
            message: _listError!,
            actionLabel: _listMode == _ListMode.none
                ? null
                : _listVerifyUrl != null
                    ? '人机验证'
                    : '重试',
            onAction: _listMode == _ListMode.none || _isLoadingBooks
                ? null
                : _listVerifyUrl != null
                    ? () => _verifyThen(_listVerifyUrl!, _retryList)
                    : _retryList,
          ),
        if (_listNotice != null && _listError == null)
          WanxBanner(
            icon: Icons.info_outline,
            tone: WanxTone.info,
            message: _listNotice!,
          ),
        Expanded(child: _buildBookArea(context)),
      ],
    );
  }

  Widget _buildBookArea(BuildContext context) {
    if (_books.isNotEmpty) {
      return ListView.builder(
        // Bottom padding clears the floating bottom bar (64dp +
        // its offset) so 「加载下一页」 can scroll fully above it
        // instead of resting underneath; add the system bottom
        // inset for gesture-nav devices.
        padding: EdgeInsets.only(
            top: WanxSpace.sm,
            bottom: WanxSpace.xxl +
                WanxSpace.xxl +
                WanxSpace.xxl +
                WanxSpace.sm +
                MediaQuery.paddingOf(context).bottom),
        itemCount: _books.length + 1,
        itemBuilder: (context, i) {
          if (i == _books.length) {
            return Padding(
              padding: const EdgeInsets.only(
                  left: WanxSpace.page,
                  top: WanxSpace.md,
                  right: WanxSpace.page,
              ),
              child: OutlinedButton.icon(
                onPressed: _isLoadingBooks ? null : _loadNextPage,
                icon: _isLoadingBooks
                    ? const SizedBox(
                        width: WanxIconSize.sm,
                        height: WanxIconSize.sm,
                        child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.expand_more),
                label: Text(_isLoadingBooks ? '加载中…' : '加载下一页'),
              ),
            );
          }
          final book = _books[i];
          return SearchBookTile(
            book: book,
            onTap: () => Navigator.push(
              context,
              CupertinoPageRoute(
                  builder: (_) =>
                      SourceBookDetailPage(source: _source!, book: book)),
            ),
          );
        },
      );
    }
    if (_isLoadingBooks || _isLoadingCategories) {
      return const WanxStateView(
        icon: Icons.hourglass_top_outlined,
        title: '加载中…',
        message: '正在向书源请求，慢源可能需要几秒。',
      );
    }
    if (_listEmptyMessage != null && _listError == null) {
      return WanxStateView(
        icon: Icons.menu_book_outlined,
        title: '这里没有书籍',
        message: _listEmptyMessage!,
        primaryLabel: _listMode == _ListMode.none ? null : '重新加载',
        onPrimary: _listMode == _ListMode.none ? null : _retryList,
      );
    }
    if (_categoryError == null &&
        _listError == null &&
        _categoryEmptyMessage == null &&
        _listMode == _ListMode.none &&
        _categories.any((c) => c.url.isNotEmpty && c.action.isEmpty)) {
      return const WanxStateView(
        icon: Icons.touch_app,
        title: '请选择分类查看书籍',
        message: '点上方任意分类加载该榜单；切换书源可看其他来源的发现页。',
      );
    }
    return const SizedBox.shrink();
  }
}
