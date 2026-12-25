// [book-source] Fetch pipeline: search / explore / info / toc / content.
// JS-aware: @js rules, {{js}} URL templates, bodyJs response transform.
import 'dart:convert';

import 'package:dio/dio.dart';
import '../engine/analyze_rule.dart';
import '../engine/analyze_url.dart';
import '../engine/js_engine.dart';
import '../models/book_source.dart';
import '../models/source_book.dart';
import '../epub/chapter_content_normalizer.dart';
import '../network/source_http.dart';

class SourceException implements Exception {
  final String sourceName, stage, message;
  const SourceException(this.sourceName, this.stage, this.message);
  @override
  String toString() => '[$sourceName/$stage] $message';
}

typedef ExploreCategory = ({
  String name,
  String url,
  String type,
  String action,
  List<String> chars,
  String defaultValue
});

class SourceService {
  /// Why the last explore/search list was empty (parse vs truly empty).
  String lastEmptyReason = '';
  final SourceHttp http;
  final JsEngine jsEngine;
  SourceService({SourceHttp? http, this.jsEngine = const StubJsEngine()})
      : http = http ?? SourceHttp();

  JsContext _ctx(BookSource source,
          {String? result, String? baseUrl, String key = '', int page = 1}) =>
      JsContext(
        source: source,
        result: result,
        baseUrl: baseUrl,
        variables: {'key': key, 'page': page},
      );

  /// Evaluate one rule against [node], handling `base@js:script`,
  /// `@js:script` (result = node content), `<js>...</js>` (optionally
  /// chained with `@js:` or `##` purification), and `||` / `&&` / `%%`
  /// branches whose parts contain JS. Non-JS rules go through
  /// [AnalyzeRule.getString] exactly as before.
  Future<String> getValue(
      BookSource source, AnalyzeRule node, String rule) async {
    rule = rule.trim();
    if (rule.isEmpty) return '';
    if (!ruleNeedsJs(rule)) return node.getString(rule);

    for (final sep in ['||', '&&', '%%']) {
      final branches = _splitBranches(rule, sep);
      if (branches != null) {
        if (sep == '||') {
          for (final branch in branches) {
            final value = await getValue(source, node, branch);
            if (value.isNotEmpty) return value;
          }
          return '';
        }
        final values = <String>[];
        for (final branch in branches) {
          values.add(await getValue(source, node, branch));
        }
        return values.join();
      }
    }

    final jsIdx = rule.indexOf('@js:');
    final tagIdx = rule.indexOf('<js>');
    if (tagIdx >= 0 && (jsIdx < 0 || tagIdx < jsIdx)) {
      final end = rule.indexOf('</js>', tagIdx);
      final script =
          end < 0 ? rule.substring(tagIdx + 4) : rule.substring(tagIdx + 4, end);
      var base = rule.substring(0, tagIdx).trim();
      if (base.endsWith('@')) base = base.substring(0, base.length - 1);
      final result = base.isEmpty
          ? node.nodeContent
          : await _baseResult(source, node, base);
      final value = await jsEngine.eval(
          script, _ctx(source, result: result, baseUrl: node.baseUrl));
      final rest = end < 0 ? '' : rule.substring(end + 5).trim();
      if (rest.isEmpty) return value;
      if (rest.startsWith('@js:')) {
        return jsEngine.eval(rest.substring(4).trim(),
            _ctx(source, result: value, baseUrl: node.baseUrl));
      }
      if (rest.startsWith('##')) return _purify(value, rest);
      return value + rest;
    }
    // @js: form (jsIdx >= 0 here, since ruleNeedsJs matched something).
    final base = rule.substring(0, jsIdx).trim();
    final script = rule.substring(jsIdx + 4).trim();
    final result =
        base.isEmpty ? node.nodeContent : await _baseResult(source, node, base);
    return jsEngine.eval(
        script, _ctx(source, result: result, baseUrl: node.baseUrl));
  }

  /// Base part of a JS rule: recurse if it contains JS itself, else
  /// evaluate with JSON-aware result (objects/arrays as JSON text).
  Future<String> _baseResult(
      BookSource source, AnalyzeRule node, String base) {
    return ruleNeedsJs(base)
        ? getValue(source, node, base)
        : Future.value(node.getJsResult(base));
  }

  /// Split `a@js:x||$.b@js:y` style branches. Returns null when the
  /// separator is more likely a JS operator inside a script (rule starts
  /// with @js:/<js>, or following parts do not look like rules).
  List<String>? _splitBranches(String rule, String sep) {
    if (rule.startsWith('@js:') || rule.startsWith('<js>')) return null;
    final parts = rule.split(sep);
    if (parts.length < 2) return null;
    final ruleLike =
        RegExp(r'^(\$\.|\$\[|@css:|@js:|<js>|class\.|id\.|tag\.|text\.|//|https?://)');
    if (!parts.skip(1).every((e) => ruleLike.hasMatch(e.trim()))) {
      return null;
    }
    return parts.map((e) => e.trim()).toList();
  }

  String _purify(String value, String rest) {
    var out = value;
    final parts = rest.substring(2).split('##');
    // Replacement may be omitted (##regex): defaults to empty.
    for (var i = 0; i < parts.length; i += 2) {
      try {
        out = out.replaceAll(
            RegExp(parts[i]), i + 1 < parts.length ? parts[i + 1] : '');
      } catch (_) {}
    }
    return out;
  }

  /// List rules (bookList / chapterList). Non-JS rules use
  /// [AnalyzeRule.getElements] as before; JS rules are evaluated with
  /// [getValue] and the output (JSON array of objects/strings, HTML, or
  /// newline-separated entries) becomes the child node list.
  Future<List<AnalyzeRule>> _getElements(
      BookSource source, AnalyzeRule rule, String listRule) async {
    final trimmed = listRule.trim();
    if (trimmed.isEmpty) return [];
    if (!ruleNeedsJs(trimmed)) return rule.getElements(trimmed);
    final out = await getValue(source, rule, trimmed);
    return _nodesFromJsOutput(out, rule.baseUrl);
  }

  List<AnalyzeRule> _nodesFromJsOutput(String out, String baseUrl) {
    final text = out.trim();
    if (text.isEmpty) return [];
    try {
      final decoded = jsonDecode(text);
      if (decoded is List) {
        return decoded
            .map((e) => e is String
                ? AnalyzeRule(e, baseUrl: baseUrl)
                : AnalyzeRule.fromJsonNode(e, baseUrl: baseUrl))
            .toList();
      }
      if (decoded is Map) {
        for (final v in decoded.values) {
          if (v is List) {
            return _nodesFromJsOutput(jsonEncode(v), baseUrl);
          }
        }
        return [AnalyzeRule.fromJsonNode(decoded, baseUrl: baseUrl)];
      }
    } catch (_) {}
    if (text.contains('<')) return [AnalyzeRule(text, baseUrl: baseUrl)];
    return text
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .map((e) => AnalyzeRule.fromJsonNode(e, baseUrl: baseUrl))
        .toList();
  }

  /// Fill remaining {{expr}} templates that AnalyzeUrl cannot handle
  /// (JS expressions like {{fqFilter(source.getLoginInfo())}}).
  Future<String> _fillJsTemplates(
      BookSource source, String text, String key, int page) async {
    final matches =
        RegExp(r'\{\{(.*?)\}\}', dotAll: true).allMatches(text).toList();
    var out = text;
    for (final m in matches) {
      final expr = m.group(1)!.trim();
      if (expr == 'key' ||
          expr == 'page' ||
          RegExp(r'^[\d\s+\-*/().page]+$').hasMatch(expr) ||
          expr.startsWith(r'$.')) {
        continue;
      }
      final value = await jsEngine.eval(
          expr, _ctx(source, key: key, page: page));
      out = out.replaceFirst(m.group(0)!, value);
    }
    return out;
  }

  Future<AnalyzeRule> _fetchRule(
      BookSource source, String urlRule, String stage,
      {String key = '', int page = 1, CancelToken? cancelToken}) async {
    try {
      var text = urlRule.trim();
      if (text.contains('<js>')) {
        final tagIdx = text.indexOf('<js>');
        final tagEnd = text.indexOf('</js>', tagIdx);
        final script = tagEnd < 0
            ? text.substring(tagIdx + 4)
            : text.substring(tagIdx + 4, tagEnd);
        text = await jsEngine.eval(
            script, _ctx(source, result: '', key: key, page: page));
      }
      text = await _fillJsTemplates(source, text, key, page);
      var analyzed = AnalyzeUrl.parse(text,
          key: key, page: page, baseUrl: source.bookSourceUrl);
      if (analyzed.needsJs) {
        final out = await jsEngine.eval(analyzed.jsScript!,
            _ctx(source, result: analyzed.url, key: key, page: page));
        text = await _fillJsTemplates(source, out, key, page);
        analyzed = AnalyzeUrl.parse(text,
            key: key, page: page, baseUrl: source.bookSourceUrl);
      }
      final resp = await http.fetch(source, analyzed, cancelToken: cancelToken);
      var body = resp.bodyText;
      final bodyJs = analyzed.bodyJs;
      if (bodyJs != null && bodyJs.isNotEmpty) {
        body = await jsEngine.eval(
            bodyJs, _ctx(source, result: body, baseUrl: resp.finalUrl));
      }
      return AnalyzeRule(body, baseUrl: resp.finalUrl);
    } on JsNotSupported {
      rethrow;
    } catch (e) {
      throw SourceException(source.bookSourceName, stage, '$e');
    }
  }

  Future<List<SearchBook>> _parseBookList(
      BookSource source, AnalyzeRule rule, SearchRule r) async {
    final books = <SearchBook>[];
    for (final node in await _getElements(source, rule, r.bookList)) {
      Future<String> g(String x) =>
          x.isEmpty ? Future.value('') : getValue(source, node, x);
      final name = await g(r.name);
      final bookUrl = await g(r.bookUrl);
      if (name.isEmpty || bookUrl.isEmpty) continue;
      books.add(SearchBook(
        name: name,
        author: await g(r.author),
        intro: await g(r.intro),
        kind: await g(r.kind),
        lastChapter: await g(r.lastChapter),
        coverUrl: AnalyzeUrl.resolve(source.bookSourceUrl, await g(r.coverUrl)),
        bookUrl: AnalyzeUrl.resolve(source.bookSourceUrl, bookUrl),
        wordCount: await g(r.wordCount),
        sourceUrl: source.bookSourceUrl,
        sourceName: source.bookSourceName,
      ));
    }
    return books;
  }

  Future<List<SearchBook>> search(BookSource source, String keyword,
      {int page = 1, CancelToken? cancelToken}) async {
    final rule = await _fetchRule(source, source.searchUrl, 'search',
        key: keyword, page: page, cancelToken: cancelToken);
    return _parseBookList(source, rule, source.ruleSearch);
  }

  /// Explore categories. Supports "name::url" lines and @js returning a
  /// JSON array of {title, url} (Legado explore style, e.g. 番茄源).
  Future<List<ExploreCategory>> exploreCategories(
      BookSource source) async {
    var text = source.exploreUrl.trim();
    final isScript = text.startsWith('@js:') ||
        text.startsWith('<js>') ||
        (ruleNeedsJs(text) && !text.contains('::'));
    if (isScript) {
      final tagEnd = text.indexOf('</js>');
      final script = text.startsWith('<js>')
          ? text.substring(4, tagEnd < 0 ? null : tagEnd)
          : text.substring(text.indexOf('@js:') + 4);
      text = await jsEngine.eval(script.trim(), _ctx(source));
      if (text.trim().isEmpty) {
        throw SourceException(
            source.bookSourceName, 'explore', '发现分类脚本返回为空');
      }
    }
    text = text.trim();
    if (text.startsWith('[')) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is List) {
          return decoded
              .whereType<Map>()
              .map((e) => (
                    name: '${e['title'] ?? e['name'] ?? ''}',
                    url: '${e['url'] ?? ''}',
                    type: '${e['type'] ?? ''}',
                    action: '${e['action'] ?? ''}',
                    chars: e['chars'] is List
                        ? (e['chars'] as List).map((c) => '$c').toList()
                        : <String>[],
                    defaultValue: '${e['default'] ?? ''}'
                  ))
              .where((e) => e.name.isNotEmpty)
              .toList();
        }
      } catch (e) {
        if (isScript) {
          throw SourceException(source.bookSourceName, 'explore',
              '发现分类解析失败: $e，返回开头: ${text.length > 80 ? text.substring(0, 80) : text}');
        }
      }
    }
    if (text.startsWith('{')) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) {
          return decoded.entries
              .map((e) => (
                    name: '${e.key}',
                    url: '${e.value ?? ''}',
                    type: '',
                    action: '',
                    chars: <String>[],
                    defaultValue: ''
                  ))
              .where((e) => e.name.isNotEmpty)
              .toList();
        }
      } catch (_) {}
    }
    return text
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.contains('::'))
        .map((line) {
          final i = line.indexOf('::');
          return (
            name: line.substring(0, i),
            url: line.substring(i + 2),
            type: '',
            action: '',
            chars: <String>[],
            defaultValue: ''
          );
        })
        .toList();
  }

  Future<List<SearchBook>> explore(BookSource source, String categoryUrl,
      {int page = 1, CancelToken? cancelToken}) async {
    final rule = await _fetchRule(source, categoryUrl, 'explore',
        page: page, cancelToken: cancelToken);
    // Many sources leave ruleExplore empty and reuse ruleSearch (起点).
    final exploreRule = source.ruleExplore.bookList.trim().isEmpty
        ? source.ruleSearch
        : source.ruleExplore;
    final books = await _parseBookList(source, rule, exploreRule);
    if (books.isEmpty) {
      final nodes = exploreRule.bookList.trim().isEmpty
          ? 0
          : (await _getElements(source, rule, exploreRule.bookList)).length;
      lastEmptyReason = nodes == 0
          ? '列表规则未匹配到任何节点(bookList: ${exploreRule.bookList})，'
              '响应长度 ${rule.content.length}'
          : '匹配到 $nodes 个节点但书名/链接为空(name: ${exploreRule.name}, '
              'bookUrl: ${exploreRule.bookUrl})';
    } else {
      lastEmptyReason = '';
    }
    return books;
  }

  /// Run an explore-category / loginUi action script with infoMap.
  Future<String> evalAction(BookSource source, String action,
      {Map<String, dynamic> infoMap = const {}}) {
    return jsEngine.eval(
        action,
        JsContext(
            source: source, variables: {'infoMap': infoMap, 'page': 1}));
  }

  Future<SourceBookInfo> bookInfo(BookSource source, String bookUrl) async {
    final rule = await _fetchRule(source, bookUrl, 'info');
    final r = source.ruleBookInfo;
    Future<String> g(String x) =>
        x.isEmpty ? Future.value('') : getValue(source, rule, x);
    final toc = await g(r.tocUrl);
    return SourceBookInfo(
      name: await g(r.name),
      author: await g(r.author),
      intro: await g(r.intro),
      kind: await g(r.kind),
      lastChapter: await g(r.lastChapter),
      coverUrl: AnalyzeUrl.resolve(bookUrl, await g(r.coverUrl)),
      tocUrl: toc.isEmpty ? bookUrl : AnalyzeUrl.resolve(bookUrl, toc),
      wordCount: await g(r.wordCount),
      bookUrl: bookUrl,
      sourceUrl: source.bookSourceUrl,
    );
  }

  Future<List<SourceChapter>> toc(BookSource source, String tocUrl) async {
    final chapters = <SourceChapter>[];
    final seenUrls = <String>{};
    var next = tocUrl;
    var guard = 0;
    while (next.isNotEmpty && guard++ < 50 && seenUrls.add(next)) {
      final rule = await _fetchRule(source, next, 'toc');
      final r = source.ruleToc;
      for (final node in await _getElements(source, rule, r.chapterList)) {
        Future<String> g(String x) =>
            x.isEmpty ? Future.value('') : getValue(source, node, x);
        final title = await g(r.chapterName);
        if (title.isEmpty) continue;
        chapters.add(SourceChapter(
          title: title,
          url: AnalyzeUrl.resolve(next, await g(r.chapterUrl)),
          isVolume: await g(r.isVolume) == 'true',
          isVip: (await g(r.isVip)) == 'true' ||
              (await g(r.isVip)) == '1',
        ));
      }
      next = r.nextTocUrl.isEmpty
          ? ''
          : AnalyzeUrl.resolve(next, await getValue(source, rule, r.nextTocUrl));
    }
    return chapters;
  }

  Future<String> content(BookSource source, String chapterUrl) async {
    final parts = <String>[];
    final seenUrls = <String>{};
    var next = chapterUrl;
    var guard = 0;
    while (next.isNotEmpty && guard++ < 20 && seenUrls.add(next)) {
      final rule = await _fetchRule(source, next, 'content');
      final r = source.ruleContent;
      var text = await getValue(source, rule, r.content);
      if (r.replaceRegex.contains('##')) {
        final segs = r.replaceRegex.split('##');
        for (var i = 0; i + 1 < segs.length; i += 2) {
          try {
            text = text.replaceAll(RegExp(segs[i]), segs[i + 1]);
          } catch (_) {}
        }
      }
      parts.add(_cleanContent(text, baseUrl: next));
      next = r.nextContentUrl.isEmpty
          ? ''
          : AnalyzeUrl.resolve(
              next, await getValue(source, rule, r.nextContentUrl));
    }
    return parts.join('\n');
  }

  String _cleanContent(String text, {String baseUrl = ''}) {
    // V2: strip script/iframe/ads/handlers, keep paragraphs and
    // image markers so chapter images can be embedded in the EPUB.
    // Plain-text results are unchanged apart from trimming.
    var t = ChapterContentNormalizer.toCacheText(text, baseUrl: baseUrl);
    t = t
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"');
    return t
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .join('\n');
  }
}
