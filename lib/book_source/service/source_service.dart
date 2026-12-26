// [book-source] Fetch pipeline: search / explore / info / toc / content.
// JS-aware: @js rules, {{js}} URL templates, bodyJs response transform.
import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;

import 'package:dio/dio.dart';
import '../engine/analyze_rule.dart';
import '../engine/analyze_url.dart';
import '../engine/js_engine.dart';
import '../models/book_source.dart';
import '../models/source_book.dart';
import '../epub/chapter_content_normalizer.dart';
import '../network/source_http.dart';
import 'source_diagnostic.dart';

export 'source_diagnostic.dart';

class SourceException implements Exception {
  final String sourceName, stage, message;

  /// When the failure is a captcha/human-verification (or login /
  /// anti-bot refusal) wall, the address the manual-verification
  /// WebView should open. Null for ordinary failures, which keep
  /// the plain retry entry.
  final String? challengeUrl;
  const SourceException(this.sourceName, this.stage, this.message,
      {this.challengeUrl});

  bool get needsManualVerify =>
      challengeUrl != null && challengeUrl!.startsWith('http');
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
  /// Hard wall-clock budgets for explore lanes, covering Header
  /// JS, JS queue wait, java.ajax, HTTP throttle/retries/backoff
  /// and list parsing — not just the HTTP request itself.
  static const exploreCategoryBudget = Duration(seconds: 30);
  static const exploreListBudget = Duration(seconds: 35);

  /// Why the last explore/search list was empty (parse vs truly empty).
  String lastEmptyReason = '';

  /// Which rule parsed the last explore list: 'ruleExplore', or
  /// 'ruleSearch(fallback:ruleExplore empty)' when the source left
  /// ruleExplore empty and the search rule was reused (labelled,
  /// never silent — see [lastExploreNotice]).
  String lastExploreRuleOrigin = '';

  /// User-visible note about the last explore list, e.g. the
  /// ruleExplore -> ruleSearch fallback. '' when nothing to note.
  String lastExploreNotice = '';

  /// Most recent explore diagnostic (also logged, sanitized).
  SourceDiagnostic? lastDiagnostic;
  final List<SourceDiagnostic> _diagnostics = [];

  /// Recent explore diagnostics, oldest first, capped at 50.
  List<SourceDiagnostic> get diagnostics =>
      List.unmodifiable(_diagnostics);
  int _nextRequestId = 0;

  final SourceHttp http;
  final JsEngine jsEngine;

  /// Optional diagnostic sink (tests / a future log viewer). The
  /// sanitized line is always emitted via dart:developer log too.
  final void Function(SourceDiagnostic)? onDiagnostic;
  SourceService(
      {SourceHttp? http,
      this.jsEngine = const StubJsEngine(),
      this.onDiagnostic})
      : http = http ?? SourceHttp();

  void _emitDiagnostic(SourceDiagnostic diagnostic) {
    lastDiagnostic = diagnostic;
    _diagnostics.add(diagnostic);
    if (_diagnostics.length > 50) {
      _diagnostics.removeRange(0, _diagnostics.length - 50);
    }
    developer.log(diagnostic.toLogLine(), name: 'book_source');
    try {
      onDiagnostic?.call(diagnostic);
    } catch (_) {
      // A broken sink must not break the request it observes.
    }
  }

  /// Outcome label for a failed explore request.
  static String _diagnosticOutcome(Object e) => _isCancel(e)
      ? 'cancelled'
      : (e is SourceException && e.message.contains('配置错误'))
          ? 'config_error'
          : 'error';

  /// Sanitized config summary for diagnostics/export. Presence
  /// and lengths only for script-bearing fields: exporting raw
  /// header/jsLib/loginCheckJs would leak tokens embedded in
  /// source configs.
  static Map<String, dynamic> _diagnosticConfig(BookSource source) {
    final header = source.header.trim();
    return {
      'enabled': source.enabled,
      'enabledExplore': source.enabledExplore,
      'enabledCookieJar': source.enabledCookieJar,
      'exploreUrl': SourceDiagnostic.sanitizeUrl(source.exploreUrl),
      'searchUrl': SourceDiagnostic.sanitizeUrl(source.searchUrl),
      'headerKind': header.isEmpty
          ? 'none'
          : (header.startsWith('<js>') || header.startsWith('@js'))
              ? 'script'
              : 'json',
      'headerLength': header.length,
      'jsLibLength': source.jsLib.length,
      'loginUrlPresent': source.loginUrl.trim().isNotEmpty,
      'loginCheckJsLength': source.loginCheckJs.length,
      'ruleExploreBookListPresent':
          source.ruleExplore.bookList.trim().isNotEmpty,
      'ruleExploreBookListLength': source.ruleExplore.bookList.length,
      'ruleSearchBookListPresent':
          source.ruleSearch.bookList.trim().isNotEmpty,
      'ruleSearchBookListLength': source.ruleSearch.bookList.length,
      'concurrentRate': SourceDiagnostic.sanitizeError(
          source.concurrentRate.trim()),
    };
  }

  /// @put/@get variables, per source (Legado book variables set by
  /// rules like `title@put:{bid:id}` and read via `@get:{bid}`).
  final Map<String, Map<String, String>> _putVars = {};

  /// Variable names owned by the runtime / JS bridge. Explore filter
  /// values (infoMap entries) must never shadow these when they are
  /// also exposed as individual variables.
  static const _systemVarNames = {
    'key', 'page', 'infoMap', 'result', 'baseUrl', 'src', 'source',
    'java', 'book', 'chapter', 'cookie', 'cache', 'org', 'Packages',
    'nextChapterUrl', 'loginCheck', 'bookUrl', 'tocUrl', 'chapterUrl',
  };

  JsContext _ctx(BookSource source,
      {String? result,
      String? baseUrl,
      String key = '',
      int page = 1,
      CancelToken? cancelToken,
      DateTime? deadline,
      SourceFetchTrace? trace,
      Map<String, dynamic> extra = const {}}) {
    // System variables win: an extra/filter entry named key/page
    // must not overwrite the real search key / page number.
    final variables = <String, dynamic>{
      for (final e in extra.entries)
        if (e.key != 'key' && e.key != 'page') e.key: e.value,
      'key': key,
      'page': page,
    };
    return JsContext(
      source: source,
      result: result,
      baseUrl: baseUrl,
      variables: variables,
      cancelToken: cancelToken,
      deadline: deadline,
      onHttpResponse: trace == null
          ? null
          : (status, url, length) {
              trace.status = status;
              if (url.isNotEmpty) trace.finalUrl = url;
              trace.responseLength = length;
            },
    );
  }

  /// Cancellation must reach callers unwrapped (never disguised as
  /// a source/stage error) so the UI can silently discard it.
  static bool _isCancel(Object e) =>
      e is DioException && CancelToken.isCancel(e);

  /// Remaining wall-clock budget until [deadline]; null when no
  /// deadline applies (search / info / toc / content keep their
  /// legacy unbounded behaviour).
  static Duration? _remaining(DateTime? deadline) {
    if (deadline == null) return null;
    final left = deadline.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }

  void _checkDeadline(BookSource source, String stage, DateTime? deadline) {
    if (deadline != null && !DateTime.now().isBefore(deadline)) {
      throw SourceException(source.bookSourceName, stage, '请求超时，请稍后重试');
    }
  }

  /// Enforce an overall [deadline] on [future]. The deadline and
  /// cancel token are also threaded into JS/HTTP so the underlying
  /// work stops; this is the outer guarantee for steps that ignore
  /// them. Cancellation passes through unwrapped.
  Future<T> _withDeadline<T>(BookSource source, String stage,
      DateTime deadline, Future<T> future) async {
    try {
      return await future.timeout(_remaining(deadline)!);
    } on TimeoutException {
      throw SourceException(source.bookSourceName, stage, '请求超时，请稍后重试');
    }
  }

  /// Build the JS-context extras for an explore [infoMap]: the map
  /// itself under `infoMap` (what the JS bridge reads), plus each
  /// filter entry as an individual variable — except names that
  /// would shadow a system variable. A snapshot copy is taken so
  /// later UI edits cannot mutate an in-flight request's filters.
  Map<String, dynamic> _infoMapExtra(Map<String, dynamic> infoMap) {
    if (infoMap.isEmpty) return const {};
    return {
      for (final e in infoMap.entries)
        if (!_systemVarNames.contains(e.key)) e.key: e.value,
      'infoMap': Map<String, dynamic>.from(infoMap),
    };
  }

  /// Substitute @get:{name} with values stored by earlier @put rules.
  String _applyGet(BookSource source, String rule) {
    if (!rule.contains('@get:')) return rule;
    final vars = _putVars[source.bookSourceUrl] ?? const {};
    return rule.replaceAllMapped(
        RegExp(r'@get:\{([A-Za-z0-9_]+)\}'), (m) => vars[m.group(1)] ?? '');
  }

  /// Strip a trailing @put:{...} from [rule], evaluate each value rule
  /// against [node] and store it. Returns the remaining rule.
  Future<String> _applyPut(
      BookSource source, AnalyzeRule node, String rule,
      {CancelToken? cancelToken,
      DateTime? deadline,
      Map<String, dynamic> extra = const {},
      String key = '',
      int page = 1}) async {
    final idx = rule.indexOf('@put:');
    if (idx < 0) return rule;
    final rest = rule.substring(idx + 5).trim();
    final main = rule.substring(0, idx).trim();
    // Pairs look like {bid:id}, {"bid":"$.id"}, {n:"[name$=x]@content"}.
    final pairRe = RegExp(
        r'''["']?([A-Za-z0-9_]+)["']?\s*:\s*("[^"]*"|'[^']*'|[^,}]+)''');
    final vars = _putVars.putIfAbsent(source.bookSourceUrl, () => {});
    for (final m in pairRe.allMatches(rest)) {
      var valueRule = m.group(2)!.trim();
      if (valueRule.length >= 2 &&
          ((valueRule.startsWith('"') && valueRule.endsWith('"')) ||
              (valueRule.startsWith("'") && valueRule.endsWith("'")))) {
        valueRule = valueRule.substring(1, valueRule.length - 1);
      }
      try {
        vars[m.group(1)!] = await getValue(source, node, valueRule,
            cancelToken: cancelToken,
            deadline: deadline,
            extra: extra,
            key: key,
            page: page);
      } catch (e) {
        if (_isCancel(e)) rethrow;
      }
    }
    return main;
  }

  /// Evaluate one rule against [node], handling `base@js:script`,
  /// `@js:script` (result = node content), `<js>...</js>` (optionally
  /// chained with `@js:` or `##` purification), and `||` / `&&` / `%%`
  /// branches whose parts contain JS. Non-JS rules go through
  /// [AnalyzeRule.getString] exactly as before.
  Future<String> getValue(
      BookSource source, AnalyzeRule node, String rule,
      {CancelToken? cancelToken,
      DateTime? deadline,
      Map<String, dynamic> extra = const {},
      String key = '',
      int page = 1}) async {
    rule = rule.trim();
    if (rule.isEmpty) return '';
    // ### marks a list result (next-page URLs); the list itself is
    // parsed by callers, here it is just stripped.
    if (rule.endsWith('###')) rule = rule.substring(0, rule.length - 3).trim();
    rule = _applyGet(source, rule);
    if (rule.contains('@put:') && !ruleNeedsJs(rule)) {
      rule = await _applyPut(source, node, rule,
          cancelToken: cancelToken,
          deadline: deadline,
          extra: extra,
          key: key,
          page: page);
      if (rule.isEmpty) return '';
    }
    if (!ruleNeedsJs(rule)) return node.getString(rule);

    for (final sep in ['||', '&&', '%%']) {
      final branches = _splitBranches(rule, sep);
      if (branches != null) {
        if (sep == '||') {
          for (final branch in branches) {
            final value = await getValue(source, node, branch,
                cancelToken: cancelToken,
                deadline: deadline,
                extra: extra,
                key: key,
                page: page);
            if (value.isNotEmpty) return value;
          }
          return '';
        }
        final values = <String>[];
        for (final branch in branches) {
          values.add(await getValue(source, node, branch,
              cancelToken: cancelToken,
              deadline: deadline,
              extra: extra,
              key: key,
              page: page));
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
          : await _baseResult(source, node, base,
              cancelToken: cancelToken,
              deadline: deadline,
              extra: extra,
              key: key,
              page: page);
      final value = await jsEngine.eval(
          script,
          _ctx(source,
              result: result,
              baseUrl: node.baseUrl,
              key: key,
              page: page,
              extra: extra,
              cancelToken: cancelToken,
              deadline: deadline));
      final rest = end < 0 ? '' : rule.substring(end + 5).trim();
      if (rest.isEmpty) return value;
      if (rest.startsWith('@js:')) {
        return jsEngine.eval(
            rest.substring(4).trim(),
            _ctx(source,
                result: value,
                baseUrl: node.baseUrl,
                key: key,
                page: page,
                extra: extra,
                cancelToken: cancelToken,
                deadline: deadline));
      }
      if (rest.startsWith('##')) return _purify(value, rest);
      // Chained rule after </js>, e.g. bookList:
      // `<js>return java.ajax(url)</js>$.data.books` or
      // `<js>...</js>.novel_cell`: the rest is a rule applied to the
      // script output, not literal text to append.
      return _applyChainedRule(source, value, node.baseUrl, rest,
          cancelToken: cancelToken,
          deadline: deadline,
          extra: extra,
          key: key,
          page: page);
    }
    // @js: form (jsIdx >= 0 here, since ruleNeedsJs matched something).
    final base = rule.substring(0, jsIdx).trim();
    final script = rule.substring(jsIdx + 4).trim();
    final result = base.isEmpty
        ? node.nodeContent
        : await _baseResult(source, node, base,
            cancelToken: cancelToken,
            deadline: deadline,
            extra: extra,
            key: key,
            page: page);
    return jsEngine.eval(
        script,
        _ctx(source,
            result: result,
            baseUrl: node.baseUrl,
            key: key,
            page: page,
            extra: extra,
            cancelToken: cancelToken,
            deadline: deadline));
  }

  /// Apply a rule chained after `</js>` to the script [value].
  /// List-shaped results (several nodes, or a `[*]`/`||`/`&&` rule)
  /// are returned as a JSON array so list callers (_getElements)
  /// can expand them; a single scalar keeps getString semantics.
  Future<String> _applyChainedRule(
      BookSource source, String value, String baseUrl, String rest,
      {CancelToken? cancelToken,
      DateTime? deadline,
      Map<String, dynamic> extra = const {},
      String key = '',
      int page = 1}) async {
    final node = AnalyzeRule(value, baseUrl: baseUrl);
    if (ruleNeedsJs(rest)) {
      return getValue(source, node, rest,
          cancelToken: cancelToken,
          deadline: deadline,
          extra: extra,
          key: key,
          page: page);
    }
    final List<AnalyzeRule> nodes;
    try {
      nodes = node.getElements(rest);
    } catch (_) {
      return node.getString(rest);
    }
    final listLike = rest.contains('[*]') ||
        rest.contains('||') ||
        rest.contains('&&') ||
        nodes.length > 1;
    if (!listLike) {
      final scalar = node.getString(rest);
      return scalar.isNotEmpty
          ? scalar
          : (nodes.isEmpty ? '' : nodes.first.nodeContent);
    }
    if (nodes.isEmpty) return '[]';
    final items = nodes.map((n) {
      final content = n.nodeContent;
      try {
        return jsonDecode(content);
      } catch (_) {
        return content;
      }
    }).toList();
    return jsonEncode(items);
  }

  /// Base part of a JS rule: recurse if it contains JS itself, else
  /// evaluate with JSON-aware result (objects/arrays as JSON text).
  Future<String> _baseResult(
      BookSource source, AnalyzeRule node, String base,
      {CancelToken? cancelToken,
      DateTime? deadline,
      Map<String, dynamic> extra = const {},
      String key = '',
      int page = 1}) {
    return ruleNeedsJs(base)
        ? getValue(source, node, base,
            cancelToken: cancelToken,
            deadline: deadline,
            extra: extra,
            key: key,
            page: page)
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
      BookSource source, AnalyzeRule rule, String listRule,
      {CancelToken? cancelToken,
      DateTime? deadline,
      Map<String, dynamic> extra = const {},
      String key = '',
      int page = 1}) async {
    var trimmed = listRule.trim();
    if (trimmed.isEmpty) return [];
    if (trimmed.endsWith('###')) {
      trimmed = trimmed.substring(0, trimmed.length - 3).trim();
    }
    trimmed = _applyGet(source, trimmed);
    if (trimmed.contains('@put:') && !ruleNeedsJs(trimmed)) {
      trimmed = await _applyPut(source, rule, trimmed,
          cancelToken: cancelToken,
          deadline: deadline,
          extra: extra,
          key: key,
          page: page);
    }
    if (!ruleNeedsJs(trimmed)) return rule.getElements(trimmed);
    final out = await getValue(source, rule, trimmed,
        cancelToken: cancelToken,
        deadline: deadline,
        extra: extra,
        key: key,
        page: page);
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
    if (text.contains('<')) {
      // JS list rules may return sibling elements as one HTML string;
      // split top-level children so each becomes a book/chapter node.
      try {
        final children =
            AnalyzeRule(text, baseUrl: baseUrl).getElements('body > *');
        if (children.length > 1) return children;
      } catch (_) {}
      return [AnalyzeRule(text, baseUrl: baseUrl)];
    }
    return text
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .map((e) => AnalyzeRule.fromJsonNode(e, baseUrl: baseUrl))
        .toList();
  }

  /// Fill remaining {{expr}} templates that AnalyzeUrl cannot handle
  /// (JS expressions like {{fqFilter(source.getLoginInfo())}}).
  Future<String> _fillJsTemplates(BookSource source, String text,
      String key, int page,
      {Map<String, dynamic> extra = const {},
      CancelToken? cancelToken,
      DateTime? deadline}) async {
    // Balance-scan {{...}} so nested braces in JS expressions
    // (objects, template literals) do not end the template early.
    final spans = <(int, int, String)>[]; // start, end, expr
    var i = 0;
    while (i < text.length - 1) {
      final start = text.indexOf('{{', i);
      if (start < 0) break;
      var depth = 1;
      var j = start + 2;
      while (j < text.length - 1 && depth > 0) {
        if (text.startsWith('{{', j)) {
          depth++;
          j += 2;
        } else if (text.startsWith('}}', j)) {
          depth--;
          if (depth == 0) break;
          j += 2;
        } else {
          j++;
        }
      }
      if (depth != 0) break;
      spans.add((start, j + 2, text.substring(start + 2, j)));
      i = j + 2;
    }
    var out = text;
    // Replace back to front so earlier offsets stay valid.
    for (final (start, end, rawExpr) in spans.reversed) {
      final expr = rawExpr.trim();
      if (expr == 'key' ||
          expr == 'page' ||
          RegExp(r'^[\d\s+\-*/().page]+$').hasMatch(expr) ||
          expr.startsWith(r'$.') ||
          expr.startsWith('@')) {
        continue;
      }
      final value = await jsEngine.eval(
          expr,
          _ctx(source,
              key: key,
              page: page,
              extra: extra,
              cancelToken: cancelToken,
              deadline: deadline));
      out = out.replaceRange(start, end, value);
    }
    return out;
  }

  /// Header-JS result cache, keyed by a signature of everything
  /// the script can observe (source, script text, key, page,
  /// infoMap extras). Within one explore flow the same context
  /// recurs (categories -> list, action -> refresh -> list,
  /// pagination) and re-running the script each time repeats its
  /// java.ajax token fetches; a short TTL reuses the result while
  /// still picking up rotated tokens. A context change (filter,
  /// key, page) is a different signature and re-evaluates, and an
  /// auth/challenge failure invalidates the entry (see
  /// [_invalidateHeaderCache]) so the next attempt re-runs it.
  final Map<String, ({DateTime at, Map<String, String>? headers})>
      _headerCache = {};
  final Map<
      String,
      Future<
          ({
            Map<String, String>? headers,
            String? error,
            bool cacheable,
            bool cancelled
          })>> _headerInFlight = {};
  static const _headerCacheTtl = Duration(seconds: 30);

  /// Re-read the persisted login session and drop everything
  /// derived from the previous (possibly anonymous) one: cached
  /// header-JS results and dynamic headers. The next request then
  /// runs header scripts and sends cookies as the now-logged-in
  /// user instead of replaying pre-login state.
  Future<void> refreshLoginState(BookSource source) async {
    await http.ensureCookiesLoaded();
    _invalidateHeaderCache(source);
    http.dynamicHeaders.remove(source.bookSourceUrl);
    http.clearReaderFullNegativeCache(source.bookSourceUrl);
  }

  void _invalidateHeaderCache(BookSource source) {
    final prefix = '${source.bookSourceUrl}\n';
    _headerCache.removeWhere((k, _) => k.startsWith(prefix));
  }

  static String _stableEncode(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((k) => '$k').toList()..sort();
      return '{${keys.map((k) => '$k:${_stableEncode(value[k])}').join(',')}}';
    }
    if (value is List) return '[${value.map(_stableEncode).join(',')}]';
    return '$value';
  }

  void _applyDynamicHeaders(
      BookSource source, Map<String, String>? headers) {
    // Always replace, never merge: headers from an older context
    // (previous filter/key, or a since-removed header script)
    // must not linger into this request.
    if (headers == null || headers.isEmpty) {
      http.dynamicHeaders.remove(source.bookSourceUrl);
    } else {
      http.dynamicHeaders[source.bookSourceUrl] =
          Map<String, String>.from(headers);
    }
  }

  /// Evaluate a script `header` (<js>...</js> / @js:...) into request
  /// headers. Plain JSON headers are handled by BookSource.headerMap.
  /// [key]/[page]/[extra] are the exact context of the request the
  /// headers are for, so a script signing over key/page/infoMap
  /// signs the same values the URL/list scripts see.
  ///
  /// By default a failure is swallowed (the request itself may
  /// still work without dynamic headers, and stale ones are
  /// cleared rather than replayed). With [throwOnError] — used on
  /// explore paths, whose java.ajax calls depend on these headers
  /// — a source that *has* a header script gets an explicit error
  /// instead of a silent, hard-to-diagnose empty list. Sources
  /// without a header script are unaffected either way.
  Future<void> _evalHeaderJs(BookSource source,
      {bool throwOnError = false,
      String stage = 'explore',
      CancelToken? cancelToken,
      DateTime? deadline,
      Map<String, dynamic> extra = const {},
      String key = '',
      int page = 1,
      SourceFetchTrace? trace}) async {
    final header = source.header.trim();
    String? script;
    if (header.startsWith('<js>')) {
      final end = header.indexOf('</js>');
      script = end < 0 ? header.substring(4) : header.substring(4, end);
    } else if (header.startsWith('@js:')) {
      script = header.substring(4);
    }
    if (script == null || script.trim().isEmpty) {
      _applyDynamicHeaders(source, null);
      _invalidateHeaderCache(source);
      return;
    }
    final signature = '${source.bookSourceUrl}\n$header\n$key\n$page\n'
        '${_stableEncode(extra)}';
    final cached = _headerCache[signature];
    if (cached != null &&
        DateTime.now().difference(cached.at) < _headerCacheTtl) {
      _applyDynamicHeaders(source, cached.headers);
      return;
    }
    // Dedupe concurrent identical evaluations (parallel list +
    // category loads) onto one script run.
    final running = _headerInFlight[signature] ??=
        _runHeaderJs(
                source, script, extra, key, page, cancelToken, deadline,
                trace: trace)
            .whenComplete(() => _headerInFlight.remove(signature));
    final outcome = deadline == null
        ? await running
        : await _withDeadline(source, stage, deadline, running);
    if (outcome.cancelled) {
      _applyDynamicHeaders(source, null);
      if (cancelToken?.isCancelled ?? false) {
        throw SourceHttp.cancelException(source.bookSourceUrl);
      }
      if (throwOnError) {
        throw SourceException(
            source.bookSourceName, stage, 'Header JS 执行已取消');
      }
      return;
    }
    if (outcome.cacheable) {
      _headerCache[signature] =
          (at: DateTime.now(), headers: outcome.headers);
    }
    _applyDynamicHeaders(source, outcome.headers);
    if (outcome.error != null && throwOnError) {
      throw SourceException(source.bookSourceName, stage, outcome.error!);
    }
  }

  Future<
      ({
        Map<String, String>? headers,
        String? error,
        bool cacheable,
        bool cancelled
      })> _runHeaderJs(
      BookSource source,
      String script,
      Map<String, dynamic> extra,
      String key,
      int page,
      CancelToken? cancelToken,
      DateTime? deadline,
      {SourceFetchTrace? trace}) async {
    try {
      final out = await jsEngine.eval(
          script,
          _ctx(source,
              key: key,
              page: page,
              extra: extra,
              cancelToken: cancelToken,
              deadline: deadline,
              trace: trace));
      final trimmed = out.trim();
      // Side-effect-only header scripts may return nothing; that is
      // not a failure, there are simply no dynamic headers to set
      // (and any from an older context are cleared by the caller).
      if (trimmed.isEmpty || trimmed == 'undefined' || trimmed == 'null') {
        return (headers: null, error: null, cacheable: true, cancelled: false);
      }
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        return (
          headers: decoded.map((k, v) => MapEntry('$k', '$v')),
          error: null,
          cacheable: true,
          cancelled: false
        );
      }
      return (
        headers: null,
        error: 'Header JS 返回的不是 JSON 对象，无法生成请求头',
        cacheable: true,
        cancelled: false
      );
    } catch (e) {
      if (_isCancel(e)) {
        return (
          headers: null,
          error: null,
          cacheable: false,
          cancelled: true
        );
      }
      return (
        headers: null,
        error: 'Header JS 执行失败: $e',
        cacheable: false,
        cancelled: false
      );
    }
  }

  /// Classify a response body into a user-facing reason, or null
  /// when it should be handed to the rule parser. Delegates to
  /// [SourceHttp.classifyResponse] — the same classification the
  /// HTTP return path already applied before this body reached
  /// loginCheckJs/bodyJs — so a body those scripts transform into
  /// a challenge/login page is still caught, while usable JSON
  /// and long content-rich bodies pass at any status.
  SourceHttpException? _blockedReason(
          BookSource source, int status, String body) =>
      SourceHttp.classifyResponse(status, body, source.bookSourceName);

  /// Same classification for statuses that arrive as exceptions
  /// (the HTTP layer rejects >= 500, so 5xx never reaches
  /// [_blockedReason] as a response). Only explicit status-code
  /// phrasings in the error are trusted.
  String? _httpErrorReason(Object e) {
    final msg = '$e';
    // Already classified by the HTTP layer (its message carries
    // scene/source context worth keeping verbatim).
    const classified = [
      '未授权', '访问被拒绝', '请求过于频繁', '服务器错误', '页面不存在',
      '验证码', '人机验证', '需要登录', '预算已耗尽',
    ];
    if (classified.any(msg.contains)) return null;
    final m = RegExp(r'status code of (\d{3})').firstMatch(msg) ??
        RegExp(r'statusCode[:= ]+(\d{3})').firstMatch(msg) ??
        RegExp(r'HTTP[/ ](\d{3})\b').firstMatch(msg);
    if (m == null) return null;
    final status = int.parse(m.group(1)!);
    return switch (status) {
      401 => '需要登录或登录已失效（HTTP 401），请先登录该书源后重试',
      403 => '访问被拒绝（HTTP 403），可能触发反爬或需要验证，'
          '请稍后重试或在书源中登录验证',
      404 => '页面不存在（HTTP 404），链接可能已失效或源站已下线该内容',
      429 => '请求过于频繁（HTTP 429），请稍后再试',
      >= 500 => '书源站点服务器错误（HTTP $status），请稍后重试',
      _ => null,
    };
  }

  /// [deadline]/[scene]/[maxRetries] are opt-in (explore passes
  /// them); omitted, search/info/toc/content keep legacy behaviour:
  /// no overall budget, default HTTP retries, swallowed Header JS
  /// failures. Explore-stage Header JS failure is explicit.
  Future<AnalyzeRule> _fetchRule(
      BookSource source, String urlRule, String stage,
      {String key = '',
      int page = 1,
      CancelToken? cancelToken,
      DateTime? deadline,
      String? scene,
      int? maxRetries,
      SourceFetchTrace? trace,
      bool allowErrorStatus = false,
      Map<String, dynamic> extra = const {}}) async {
    trace?.rawUrl = urlRule;
    try {
      _checkDeadline(source, stage, deadline);
      trace?.phase = 'headerJs';
      await _evalHeaderJs(source,
          throwOnError: stage == 'explore',
          stage: stage,
          cancelToken: cancelToken,
          deadline: deadline,
          extra: extra,
          key: key,
          page: page,
          trace: trace);
      trace?.phase = 'urlJs';
      var text = _applyGet(source, urlRule.trim());
      if (text.contains('<js>')) {
        final tagIdx = text.indexOf('<js>');
        final tagEnd = text.indexOf('</js>', tagIdx);
        final script = tagEnd < 0
            ? text.substring(tagIdx + 4)
            : text.substring(tagIdx + 4, tagEnd);
        text = await jsEngine.eval(
            script,
            _ctx(source,
                result: '',
                key: key,
                page: page,
                extra: extra,
                cancelToken: cancelToken,
                deadline: deadline));
      }
      text = await _fillJsTemplates(source, text, key, page,
          extra: extra, cancelToken: cancelToken, deadline: deadline);
      var analyzed = AnalyzeUrl.parse(text,
          key: key, page: page, baseUrl: source.bookSourceUrl);
      if (analyzed.needsJs) {
        final out = await jsEngine.eval(
            analyzed.jsScript!,
            _ctx(source,
                result: analyzed.url,
                key: key,
                page: page,
                extra: extra,
                cancelToken: cancelToken,
                deadline: deadline));
        text = await _fillJsTemplates(source, out, key, page,
            extra: extra, cancelToken: cancelToken, deadline: deadline);
        analyzed = AnalyzeUrl.parse(text,
            key: key, page: page, baseUrl: source.bookSourceUrl);
      }
      // URL option "js": evaluated with result=url; a non-empty
      // return value replaces the URL (toast-only scripts return '').
      final jsOption = analyzed.jsOption;
      if (jsOption != null && jsOption.trim().isNotEmpty) {
        try {
          final out = await jsEngine.eval(
              jsOption,
              _ctx(source,
                  result: analyzed.url,
                  key: key,
                  page: page,
                  extra: extra,
                  cancelToken: cancelToken,
                  deadline: deadline));
          if (out.trim().isNotEmpty && out.trim() != analyzed.url) {
            analyzed = AnalyzeUrl.parse(out.trim(),
                key: key, page: page, baseUrl: source.bookSourceUrl);
          }
        } catch (e) {
          if (_isCancel(e)) rethrow;
        }
      }
      trace?.resolvedUrl = analyzed.url;
      // An empty resolved URL is a config error, never a request:
      // do not resolve it against the source base (which would
      // silently fetch the source home page, or a made-up
      // '<base>/explore' style address) and do not hand dio an
      // empty path to fail generically.
      if (analyzed.url.trim().isEmpty) {
        throw SourceException(source.bookSourceName, stage,
            '请求 URL 为空（配置错误），未发起请求');
      }
      _checkDeadline(source, stage, deadline);
      trace?.phase = 'http';
      final resp = await http.fetch(source, analyzed,
          cancelToken: cancelToken,
          totalBudget: _remaining(deadline),
          maxRetries: maxRetries,
          scene: scene,
          allowErrorStatus: allowErrorStatus);
      trace?.finalUrl = resp.finalUrl;
      trace?.status = resp.status;
      trace?.responseLength = resp.bodyText.length;
      var body = resp.bodyText;
      // A chapter page that reports itself locked (SSR lock flag):
      // the SSR page only ever carries the trial fragment past the
      // free chapters, even with a valid entitled login session —
      // the web client fetches the full chapter afterwards via
      // its signed in-page API. Try that first (inside a WebView
      // seeded with this source's login cookies, so the page SDK
      // signs the call), then one plain headless-WebView retry,
      // before accepting the fragment as content.
      if (stage == 'content' &&
          !analyzed.webView &&
          RegExp(r'"isChapterLock"\s*:\s*(true|"true")').hasMatch(body)) {
        try {
          final full = await http.fetchReaderFull(source, analyzed.url,
              extraHeaders: analyzed.headers, cancelToken: cancelToken);
          if (full != null &&
              !RegExp(r'"isChapterLock"\s*:\s*(true|"true")')
                  .hasMatch(full)) {
            body = full;
            trace?.responseLength = body.length;
          }
        } catch (e) {
          if (_isCancel(e)) rethrow;
        }
      }
      if (stage == 'content' &&
          !analyzed.webView &&
          RegExp(r'"isChapterLock"\s*:\s*(true|"true")').hasMatch(body)) {
        try {
          final retry = await http.fetch(
              source,
              AnalyzedUrl(
                url: analyzed.url,
                method: analyzed.method,
                headers: analyzed.headers,
                body: analyzed.body,
                charset: analyzed.charset,
                webView: true,
              ),
              cancelToken: cancelToken,
              totalBudget: _remaining(deadline),
              maxRetries: 0,
              scene: scene);
          if (!RegExp(r'"isChapterLock"\s*:\s*(true|"true")')
                  .hasMatch(retry.bodyText) &&
              retry.bodyText.length >= body.length ~/ 2) {
            body = retry.bodyText;
            trace?.finalUrl = retry.finalUrl;
            trace?.responseLength = body.length;
          }
        } catch (e) {
          if (_isCancel(e)) rethrow;
          // Keep the original fragment; the rule still runs.
        }
      }
      _checkDeadline(source, stage, deadline);
      // loginCheckJs runs on every response in Legado: it may open a
      // browser for verification and return the (possibly new) body.
      if (source.loginCheckJs.trim().isNotEmpty) {
        trace?.phase = 'loginCheckJs';
        try {
          final out = await jsEngine.eval(
              source.loginCheckJs,
              _ctx(source,
                  result: body,
                  baseUrl: resp.finalUrl,
                  key: key,
                  page: page,
                  cancelToken: cancelToken,
                  deadline: deadline,
                  extra: {...extra, 'loginCheck': true}));
          // Only adopt the output when it plausibly is a response
          // body; scripts ending in a headers/object expression
          // stringify to small JSON and must not replace the page.
          const junk = {'[object Object]', '{}', '[]', 'true', 'false', 'null', 'undefined'};
          if (out.isNotEmpty &&
              !junk.contains(out.trim()) &&
              out.length >= body.length ~/ 4) {
            body = out;
          }
        } catch (e) {
          if (_isCancel(e)) rethrow;
          // A failing login check must not lose a good response.
        }
      }
      final bodyJs = analyzed.bodyJs;
      if (bodyJs != null && bodyJs.isNotEmpty) {
        trace?.phase = 'bodyJs';
        body = await jsEngine.eval(
            bodyJs,
            _ctx(source,
                result: body,
                baseUrl: resp.finalUrl,
                key: key,
                page: page,
                cancelToken: cancelToken,
                deadline: deadline,
                extra: extra));
      }
      // Classify only now, after the HTTP layer's WebView fallback
      // and loginCheckJs/bodyJs have had their chance to rescue the
      // response: a rescued body no longer looks blocked and passes.
      final blocked =
          allowErrorStatus ? null : _blockedReason(source, resp.status, body);
      if (blocked != null) {
        // Auth/challenge verdict: cached dynamic headers may be
        // the stale token that caused it; force re-evaluation on
        // the next attempt instead of replaying them.
        _invalidateHeaderCache(source);
        throw SourceException(source.bookSourceName, stage, blocked.message,
            challengeUrl: blocked.kind == SourceHttpErrorKind.challenge ||
                    blocked.kind == SourceHttpErrorKind.loginRequired
                ? resp.finalUrl
                : null);
      }
      trace?.phase = 'parse';
      return AnalyzeRule(body, baseUrl: resp.finalUrl);
    } on JsNotSupported catch (e) {
      trace?.status ??= int.tryParse(
          RegExp(r'HTTP[/ ](\d{3})\b').firstMatch('$e')?.group(1) ?? '');
      rethrow;
    } on SourceException {
      rethrow;
    } catch (e) {
      // Cancellation stays recognizable to callers (the explore
      // page discards superseded requests by generation anyway).
      if (_isCancel(e)) rethrow;
      if (e is SourceHttpException) {
        // Keep the classified status (404 etc.) for diagnostics
        // even though the body never reached the parser.
        trace?.status ??= e.statusCode;
        if (e.kind == SourceHttpErrorKind.challenge ||
            e.kind == SourceHttpErrorKind.loginRequired ||
            e.kind == SourceHttpErrorKind.unauthorized ||
            e.kind == SourceHttpErrorKind.forbidden) {
          _invalidateHeaderCache(source);
        }
        // Already classified (401/403/404/429/5xx/challenge/login/
        // TLS/budget) with source context: surface it verbatim.
        // A challenge/login/anti-bot verdict also carries the
        // address for the manual-verification WebView.
        throw SourceException(source.bookSourceName, stage, e.message,
            challengeUrl: e.kind == SourceHttpErrorKind.challenge ||
                    e.kind == SourceHttpErrorKind.loginRequired ||
                    e.kind == SourceHttpErrorKind.forbidden
                ? (e.url ?? trace?.resolvedUrl)
                : null);
      }
      // JS-path failures (java.ajax 404 etc.) carry the status in
      // the message; keep it for diagnostics too.
      trace?.status ??= int.tryParse(
          RegExp(r'HTTP[/ ](\d{3})\b').firstMatch('$e')?.group(1) ?? '');
      // 5xx (and any status the HTTP layer throws on) arrives here
      // as an exception rather than a response; classify it too.
      final reason = _httpErrorReason(e);
      throw SourceException(
          source.bookSourceName, stage, reason ?? '$e');
    }
  }

  /// A JS-only list rule (<js>...</js> optionally chained, or
  /// @js:) may ignore the fetched body entirely and issue its
  /// own request from the URL parameters — placeholder-host
  /// categories (e.g. a dummy host carrying gender/category_id)
  /// 404 on the placeholder fetch in Legado too, but there the
  /// body still reaches the rule. Allow the error status through
  /// so the rule can run; declarative rules keep the strict
  /// classified-error behaviour.
  static bool _isJsListRule(String bookList) {
    final t = bookList.trim();
    return t.startsWith('<js>') || t.startsWith('@js:');
  }

  /// Parse a book list, returning the matched-node count alongside
  /// the books so empty-list diagnostics never re-run the
  /// (possibly JS) list rule, and concurrent parses cannot read
  /// each other's count through shared state.
  Future<({List<SearchBook> books, int matchedNodeCount})> _parseBookList(
      BookSource source, AnalyzeRule rule, SearchRule r,
      {CancelToken? cancelToken,
      DateTime? deadline,
      Map<String, dynamic> extra = const {},
      String key = '',
      int page = 1}) async {
    final books = <SearchBook>[];
    // List-parse JS sees the same context as the fetch that
    // produced the body: infoMap filters, key and page.
    final nodes = await _getElements(source, rule, r.bookList,
        cancelToken: cancelToken,
        deadline: deadline,
        extra: extra,
        key: key,
        page: page);
    for (final node in nodes) {
      Future<String> g(String x) => x.isEmpty
          ? Future.value('')
          : getValue(source, node, x,
              cancelToken: cancelToken,
              deadline: deadline,
              extra: extra,
              key: key,
              page: page);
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
    return (books: books, matchedNodeCount: nodes.length);
  }

  /// [deadline] is opt-in: the explore page's search action passes
  /// one so that lane is hard-bounded like the explore list;
  /// standalone search keeps its legacy unbounded behaviour.
  Future<List<SearchBook>> search(BookSource source, String keyword,
      {int page = 1, CancelToken? cancelToken, DateTime? deadline}) {
    Future<List<SearchBook>> run() async {
      final rule = await _fetchRule(source, source.searchUrl, 'search',
          key: keyword,
          page: page,
          cancelToken: cancelToken,
          deadline: deadline,
          scene: deadline == null ? null : 'explore',
          allowErrorStatus: _isJsListRule(source.ruleSearch.bookList),
          maxRetries: deadline == null ? null : 1);
      final parsed = await _parseBookList(source, rule, source.ruleSearch,
          cancelToken: cancelToken,
          deadline: deadline,
          key: keyword,
          page: page);
      return parsed.books;
    }

    return deadline == null
        ? run()
        : _withDeadline(source, 'search', deadline, run());
  }

  /// Sources whose bookUrlPattern matches [url] (Legado link
  /// matching for opening a book by URL). When no pattern matches,
  /// falls back to sources on the same host as the URL.
  List<BookSource> matchingSourcesForUrl(
      List<BookSource> sources, String url) {
    final target = url.trim();
    if (target.isEmpty) return const [];
    final byPattern =
        sources.where((source) => source.matchesBookUrl(target)).toList();
    if (byPattern.isNotEmpty) return byPattern;
    final host = Uri.tryParse(target)?.host ?? '';
    if (host.isEmpty) return const [];
    return sources
        .where((source) => Uri.tryParse(source.bookSourceUrl)?.host == host)
        .toList();
  }

  /// Check one source the Legado way: search with
  /// ruleSearch.checkKeyWord (falling back to a common title when
  /// empty). A checkKeyWord of the form `--<url>` checks that book
  /// URL directly instead of searching. Never throws; the result
  /// says whether the source answered and with how many books.
  Future<({bool ok, String keyword, int count, String message})> checkSource(
      BookSource source,
      {CancelToken? cancelToken}) async {
    var keyword = source.ruleSearch.checkKeyWord.trim();
    if (keyword.startsWith('--')) {
      final url = keyword.substring(2).trim();
      if (url.startsWith('http://') || url.startsWith('https://')) {
        try {
          final info = await bookInfo(source, url);
          final ok = info.name.isNotEmpty || info.tocUrl.isNotEmpty;
          return (
            ok: ok,
            keyword: url,
            count: ok ? 1 : 0,
            message: ok ? '详情可打开' : '详情为空'
          );
        } catch (e) {
          return (ok: false, keyword: url, count: 0, message: '$e');
        }
      }
      keyword = url;
    }
    if (keyword.isEmpty) keyword = '斗破苍穹';
    if (source.searchUrl.trim().isEmpty) {
      return (ok: false, keyword: keyword, count: 0, message: '没有搜索地址');
    }
    try {
      final books =
          await search(source, keyword, cancelToken: cancelToken);
      return (
        ok: books.isNotEmpty,
        keyword: keyword,
        count: books.length,
        message: books.isEmpty ? '搜「$keyword」无结果' : '搜「$keyword」${books.length} 条'
      );
    } catch (e) {
      return (ok: false, keyword: keyword, count: 0, message: '$e');
    }
  }

  /// Explore categories. Supports "name::url" lines and @js returning a
  /// JSON array of {title, url} (Legado explore style, e.g. 番茄源).
  /// [infoMap] carries current filter values into the category
  /// script (and its Header JS) without shadowing system variables.
  Future<List<ExploreCategory>> exploreCategories(BookSource source,
      {Map<String, dynamic> infoMap = const {},
      CancelToken? cancelToken}) async {
    final requestId = ++_nextRequestId;
    final started = DateTime.now();
    final trace = SourceFetchTrace()
      ..rawUrl = source.exploreUrl
      ..phase = 'config';
    void emit(String outcome,
        {int? categoryCount, Object? error}) {
      // Status may only exist in the error text (JS ajax 404
      // thrown before any response observer fired).
      trace.status ??= int.tryParse(
          RegExp(r'HTTP[/ ](\d{3})\b')
                  .firstMatch('${error ?? ''}')
                  ?.group(1) ??
              '');
      _emitDiagnostic(SourceDiagnostic(
        requestId: requestId,
        sourceId: SourceDiagnostic.sourceIdOf(source.bookSourceUrl),
        timestamp: DateTime.now().toIso8601String(),
        sourceName: SourceDiagnostic.sanitizeName(source.bookSourceName),
        stage: 'exploreCategories',
        rawUrl: SourceDiagnostic.sanitizeUrl(source.exploreUrl),
        resolvedUrl: SourceDiagnostic.sanitizeUrl(trace.resolvedUrl),
        finalUrl: SourceDiagnostic.sanitizeUrl(trace.finalUrl),
        status: trace.status,
        responseLength: trace.responseLength,
        ruleOrigin: 'exploreUrl',
        matchedNodeCount: categoryCount,
        outcome: outcome,
        errorKind: SourceDiagnostic.errorKindOf(error),
        phase: trace.phase,
        bridge: '${jsEngine.runtimeType}',
        config: _diagnosticConfig(source),
        error: error == null ? '' : SourceDiagnostic.sanitizeError(error),
        elapsedMs: DateTime.now().difference(started).inMilliseconds,
      ));
    }

    try {
      // Config gates run before Header JS / any script / network:
      // a source with explore disabled, or with no exploreUrl at
      // all, must not issue a request. Both are explicit config
      // errors, not a silently empty category list.
      if (!source.enabledExplore) {
        throw SourceException(source.bookSourceName, 'explore',
            '该书源已禁用发现（enabledExplore=false，配置错误），未发起请求');
      }
      if (source.exploreUrl.trim().isEmpty) {
        throw SourceException(source.bookSourceName, 'explore',
            '该书源未配置发现地址（exploreUrl 为空，配置错误），未发起请求');
      }
      final deadline = DateTime.now().add(exploreCategoryBudget);
      final categories = await _withDeadline(source, 'explore', deadline,
          _exploreCategories(
              source, infoMap, cancelToken, deadline, trace));
      emit(categories.isEmpty ? 'empty' : 'ok',
          categoryCount: categories.length);
      return categories;
    } catch (e) {
      emit(_diagnosticOutcome(e), error: e);
      rethrow;
    }
  }

  Future<List<ExploreCategory>> _exploreCategories(
      BookSource source,
      Map<String, dynamic> infoMap,
      CancelToken? cancelToken,
      DateTime deadline,
      SourceFetchTrace trace) async {
    var text = source.exploreUrl.trim();
    // Some sources ship exploreUrl as a bare JS expression (no
    // @js:/<js> marker) returning the category array; recognise the
    // obvious shapes instead of reporting "no categories". Plain
    // "name::url" line lists never match these.
    final looksLikeScript = !text.contains('::') &&
        (text.contains('JSON.stringify') ||
            RegExp(r'^(var|let|const|function|return)\b')
                .hasMatch(text) ||
            text.contains('java.') ||
            text.contains('source.'));
    final isScript = text.startsWith('@js:') ||
        text.startsWith('<js>') ||
        (ruleNeedsJs(text) && !text.contains('::')) ||
        looksLikeScript;
    if (isScript) {
      // The category script typically calls java.ajax, which needs
      // the dynamic headers first. A failing Header JS must surface
      // explicitly here (not as a silent empty category list);
      // sources without a header script skip straight through.
      trace.phase = 'headerJs';
      await _evalHeaderJs(source,
          throwOnError: true,
          stage: 'explore',
          cancelToken: cancelToken,
          deadline: deadline,
          extra: _infoMapExtra(infoMap),
          trace: trace);
      final tagEnd = text.indexOf('</js>');
      final script = text.startsWith('<js>')
          ? text.substring(4, tagEnd < 0 ? null : tagEnd)
          : text.contains('@js:')
              ? text.substring(text.indexOf('@js:') + 4)
              : text;
      trace.phase = 'categories';
      text = await jsEngine.eval(
          script.trim(),
          _ctx(source,
              extra: _infoMapExtra(infoMap),
              cancelToken: cancelToken,
              deadline: deadline,
              trace: trace));
      // No HTTP observer fired (pure local script): the script
      // result length is still a useful response size; status
      // stays null rather than inventing a 200.
      trace.responseLength ??= text.length;
      if (text.trim().isEmpty) {
        throw SourceException(
            source.bookSourceName, 'explore', '发现分类脚本返回为空');
      }
    }
    trace.phase = 'categories';
    trace.responseLength ??= text.length;
    text = text.trim();
    if (text.startsWith('[')) {
      try {
        final decoded = _looseJsonDecode(text);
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
        if (_isCancel(e)) rethrow;
        if (isScript) {
          throw SourceException(source.bookSourceName, 'explore',
              '发现分类解析失败: $e，返回开头: ${text.length > 80 ? text.substring(0, 80) : text}');
        }
      }
    }
    if (text.startsWith('{')) {
      try {
        final decoded = _looseJsonDecode(text);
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
        .where((line) =>
            line.contains('::') && !line.startsWith('//'))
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
      {int page = 1,
      CancelToken? cancelToken,
      Map<String, dynamic> infoMap = const {}}) async {
    final requestId = ++_nextRequestId;
    final started = DateTime.now();
    final trace = SourceFetchTrace()..rawUrl = categoryUrl;
    // Rule selection, decided before any request: ruleExplore
    // when configured; otherwise a *labelled* fallback to
    // ruleSearch (many working sources leave ruleExplore empty
    // and reuse the search rule — breaking them for a purist
    // "explicit error" would regress real sources, so the
    // fallback is kept but surfaced in the diagnostic, in
    // [lastExploreNotice] for the UI, and in the empty reason).
    // Only when both are empty is it a config error, raised
    // before fetching instead of after a wasted request.
    final useFallback = source.ruleExplore.bookList.trim().isEmpty;
    final exploreRule = useFallback ? source.ruleSearch : source.ruleExplore;
    final ruleOrigin =
        useFallback ? 'ruleSearch(fallback:ruleExplore empty)' : 'ruleExplore';
    int? matchedNodeCount;
    int? bookCount;
    void emit(String outcome, {Object? error}) {
      _emitDiagnostic(SourceDiagnostic(
        requestId: requestId,
        sourceId: SourceDiagnostic.sourceIdOf(source.bookSourceUrl),
        timestamp: DateTime.now().toIso8601String(),
        sourceName: SourceDiagnostic.sanitizeName(source.bookSourceName),
        stage: 'explore',
        rawUrl: SourceDiagnostic.sanitizeUrl(trace.rawUrl),
        resolvedUrl: SourceDiagnostic.sanitizeUrl(trace.resolvedUrl),
        finalUrl: SourceDiagnostic.sanitizeUrl(trace.finalUrl),
        status: trace.status,
        responseLength: trace.responseLength,
        ruleOrigin: ruleOrigin,
        matchedNodeCount: matchedNodeCount,
        bookCount: bookCount,
        outcome: outcome,
        errorKind: SourceDiagnostic.errorKindOf(error),
        phase: trace.phase,
        bridge: '${jsEngine.runtimeType}',
        config: _diagnosticConfig(source),
        error: error == null ? '' : SourceDiagnostic.sanitizeError(error),
        page: page,
        elapsedMs: DateTime.now().difference(started).inMilliseconds,
      ));
    }

    try {
      if (!source.enabledExplore) {
        throw SourceException(source.bookSourceName, 'explore',
            '该书源已禁用发现（enabledExplore=false，配置错误），未发起请求');
      }
      if (source.exploreUrl.trim().isEmpty) {
        throw SourceException(source.bookSourceName, 'explore',
            '该书源未配置发现地址（exploreUrl 为空，配置错误），未发起请求');
      }
      if (categoryUrl.trim().isEmpty) {
        // Never synthesise an address from an empty category URL
        // (no '<base>/explore', no source home page).
        throw SourceException(source.bookSourceName, 'explore',
            '发现分类 URL 为空（配置错误），未发起请求');
      }
      if (exploreRule.bookList.trim().isEmpty) {
        throw SourceException(source.bookSourceName, 'explore',
            '该书源未配置发现列表规则（ruleExplore 与 ruleSearch 的 '
            'bookList 均为空，配置错误），未发起请求');
      }
      final deadline = DateTime.now().add(exploreListBudget);
      final books = await _withDeadline(
          source,
          'explore',
          deadline,
          _explore(source, categoryUrl, page, cancelToken, infoMap,
              deadline, exploreRule, trace, (parsed) {
            matchedNodeCount = parsed.matchedNodeCount;
            bookCount = parsed.books.length;
          }));
      lastExploreRuleOrigin = ruleOrigin;
      lastExploreNotice = useFallback
          ? '该书源未配置 ruleExplore，已回退使用 ruleSearch 解析发现列表'
          : '';
      emit(books.isEmpty ? 'empty' : 'ok');
      return books;
    } catch (e) {
      emit(_diagnosticOutcome(e), error: e);
      rethrow;
    }
  }

  Future<List<SearchBook>> _explore(
      BookSource source,
      String categoryUrl,
      int page,
      CancelToken? cancelToken,
      Map<String, dynamic> infoMap,
      DateTime deadline,
      SearchRule exploreRule,
      SourceFetchTrace trace,
      void Function(
              ({List<SearchBook> books, int matchedNodeCount}) parsed)
          onParsed) async {
    final rule = await _fetchRule(source, categoryUrl, 'explore',
        page: page,
        cancelToken: cancelToken,
        deadline: deadline,
        scene: 'explore',
        maxRetries: 1,
        trace: trace,
        allowErrorStatus: _isJsListRule(exploreRule.bookList),
        extra: _infoMapExtra(infoMap));
    _checkDeadline(source, 'explore', deadline);
    final parsed = await _parseBookList(source, rule, exploreRule,
        cancelToken: cancelToken,
        deadline: deadline,
        extra: _infoMapExtra(infoMap),
        page: page);
    onParsed(parsed);
    final books = parsed.books;
    if (books.isEmpty) {
      // Do not re-run the list rule for diagnostics: a JS bookList
      // would repeat its requests (and queue behind other sources).
      // The HTTP status is part of the reason, so an error-status
      // body that slipped through the usable-content escape (e.g.
      // a content-rich 404) is never disguised as a plain empty.
      final nodes = parsed.matchedNodeCount;
      final listRule = exploreRule.bookList.trim();
      final shownRule =
          listRule.length > 80 ? '${listRule.substring(0, 80)}…' : listRule;
      final origin = source.ruleExplore.bookList.trim().isEmpty
          ? '，规则来源 ruleSearch（ruleExplore 为空，已回退）'
          : '，规则来源 ruleExplore';
      final statusNote =
          trace.status == null ? '' : '，HTTP ${trace.status}';
      lastEmptyReason = nodes == 0
          ? '列表规则未匹配到任何节点(bookList: $shownRule)，'
              '响应长度 ${rule.content.length}$statusNote$origin'
          : '匹配到 $nodes 个节点但书名/链接为空(name: ${exploreRule.name}, '
              'bookUrl: ${exploreRule.bookUrl})$statusNote$origin';
    } else {
      lastEmptyReason = '';
    }
    return books;
  }

  /// Run an explore-category / loginUi action script.
  ///
  /// Bounded like the explore list lane: Header JS runs first
  /// (explicit failure, same key/page/infoMap context), then the
  /// action itself, both under [cancelToken] and a hard
  /// [exploreListBudget] deadline covering JS queue wait and any
  /// java.ajax the script makes — a hung action surfaces as a
  /// timeout error instead of spinning forever. [infoMap] is
  /// snapshotted so mid-flight filter edits cannot change what
  /// this action sees.
  Future<String> evalAction(BookSource source, String action,
      {Map<String, dynamic> infoMap = const {},
      CancelToken? cancelToken,
      String key = '',
      int page = 1}) async {
    final requestId = ++_nextRequestId;
    final started = DateTime.now();
    final trace = SourceFetchTrace()..phase = 'action';
    void emit(String outcome, {Object? error}) {
      trace.status ??= int.tryParse(
          RegExp(r'HTTP[/ ](\d{3})\b')
                  .firstMatch('${error ?? ''}')
                  ?.group(1) ??
              '');
      _emitDiagnostic(SourceDiagnostic(
        requestId: requestId,
        sourceId: SourceDiagnostic.sourceIdOf(source.bookSourceUrl),
        timestamp: DateTime.now().toIso8601String(),
        sourceName: SourceDiagnostic.sanitizeName(source.bookSourceName),
        stage: 'exploreAction',
        // The action is a script: length only, never its text.
        rawUrl: '<script len=${action.length}>',
        finalUrl: SourceDiagnostic.sanitizeUrl(trace.finalUrl),
        status: trace.status,
        responseLength: trace.responseLength,
        ruleOrigin: 'exploreUrl.action',
        outcome: outcome,
        errorKind: SourceDiagnostic.errorKindOf(error),
        phase: 'action',
        bridge: '${jsEngine.runtimeType}',
        config: _diagnosticConfig(source),
        error: error == null ? '' : SourceDiagnostic.sanitizeError(error),
        page: page,
        elapsedMs: DateTime.now().difference(started).inMilliseconds,
      ));
    }

    final deadline = DateTime.now().add(exploreListBudget);
    final extra = _infoMapExtra(infoMap);
    Future<String> run() async {
      if (!source.enabledExplore) {
        throw SourceException(source.bookSourceName, 'explore',
            '该书源已禁用发现（enabledExplore=false，配置错误），未发起请求');
      }
      if (source.exploreUrl.trim().isEmpty) {
        throw SourceException(source.bookSourceName, 'explore',
            '该书源未配置发现地址（exploreUrl 为空，配置错误），未发起请求');
      }
      if (action.trim().isEmpty) {
        throw SourceException(source.bookSourceName, 'explore',
            '发现动作脚本为空（配置错误），未发起请求');
      }
      await _evalHeaderJs(source,
          throwOnError: true,
          stage: 'explore',
          cancelToken: cancelToken,
          deadline: deadline,
          extra: extra,
          key: key,
          page: page,
          trace: trace);
      _checkDeadline(source, 'explore', deadline);
      return jsEngine.eval(
          action,
          _ctx(source,
              key: key,
              page: page,
              extra: extra,
              cancelToken: cancelToken,
              deadline: deadline,
              trace: trace));
    }

    try {
      final result = await _withDeadline(source, 'explore', deadline, run());
      emit('ok');
      return result;
    } catch (e) {
      emit(_diagnosticOutcome(e), error: e);
      rethrow;
    }
  }

  /// JSON decode tolerating single-quoted strings and trailing
  /// commas, as some sources write explore categories that way.
  dynamic _looseJsonDecode(String text) {
    try {
      return jsonDecode(text);
    } catch (_) {
      final fixed = text
          .replaceAllMapped(
              RegExp(r"'([^'\\]*(?:\\.[^'\\]*)*)'"),
              (m) => jsonEncode(m.group(1)!.replaceAll("\\'", "'")))
          .replaceAll(RegExp(r',\s*([\]}])'), r'$1');
      return jsonDecode(fixed);
    }
  }

  /// Parse a next-page rule result: single URL, JSON array of URLs
  /// (### list rules), or newline-separated URLs.
  List<String> _nextUrls(String base, String value) {
    final text = value.trim();
    if (text.isEmpty) return [];
    if (text.startsWith('[')) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is List) {
          return decoded
              .map((e) => AnalyzeUrl.resolve(base, '$e'.trim()))
              .where((e) => e.isNotEmpty)
              .toList();
        }
      } catch (_) {}
    }
    if (text.contains('\n')) {
      return text
          .split('\n')
          .map((e) => AnalyzeUrl.resolve(base, e.trim()))
          .where((e) => e.isNotEmpty)
          .toList();
    }
    return [AnalyzeUrl.resolve(base, text)];
  }

  Future<SourceBookInfo> bookInfo(BookSource source, String bookUrl) async {
    var rule = await _fetchRule(source, bookUrl, 'info',
        extra: {'bookUrl': bookUrl});
    final r = source.ruleBookInfo;
    // ruleBookInfo.init transforms the response (or sets variables /
    // content) before field rules run.
    if (r.init.trim().isNotEmpty) {
      try {
        final script = r.init.contains('<js>')
            ? r.init.substring(r.init.indexOf('<js>') + 4,
                r.init.indexOf('</js>') < 0 ? null : r.init.indexOf('</js>'))
            : r.init.replaceFirst(RegExp(r'^\s*@js:'), '');
        final out = await jsEngine.eval(
            script,
            _ctx(source,
                result: rule.content,
                baseUrl: rule.baseUrl,
                extra: {'bookUrl': bookUrl}));
        if (out.isNotEmpty && out != rule.content) {
          rule = AnalyzeRule(out, baseUrl: rule.baseUrl);
        }
      } catch (_) {
        // Fall back to the raw response when init fails.
      }
    }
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
    final queue = <String>[tocUrl];
    final r = source.ruleToc;
    // preUpdateJs may refresh tokens / rewrite book.tocUrl.
    if (r.preUpdateJs.trim().isNotEmpty) {
      try {
        await jsEngine.eval(
            r.preUpdateJs,
            _ctx(source,
                baseUrl: tocUrl,
                extra: {'bookUrl': tocUrl, 'tocUrl': tocUrl}));
      } catch (_) {}
    }
    var guard = 0;
    while (queue.isNotEmpty && guard++ < 50) {
      final next = queue.removeAt(0);
      if (next.isEmpty || !seenUrls.add(next)) continue;
      final rule = await _fetchRule(source, next, 'toc',
          extra: {'bookUrl': tocUrl, 'tocUrl': next});
      for (final node in await _getElements(source, rule, r.chapterList)) {
        Future<String> g(String x) =>
            x.isEmpty ? Future.value('') : getValue(source, node, x);
        var title = await g(r.chapterName);
        if (title.isEmpty) continue;
        if (r.formatJs.trim().isNotEmpty) {
          try {
            final formatted = await jsEngine.eval(
                r.formatJs,
                _ctx(source,
                    result: title,
                    baseUrl: next,
                    extra: {'title': title, 'chapterTitle': title}));
            if (formatted.isNotEmpty) title = formatted;
          } catch (_) {}
        }
        final vip = await g(r.isVip);
        chapters.add(SourceChapter(
          title: title,
          url: AnalyzeUrl.resolve(next, await g(r.chapterUrl)),
          isVolume: await g(r.isVolume) == 'true',
          isVip: vip == 'true' || vip == '1',
        ));
      }
      if (r.nextTocUrl.isNotEmpty) {
        queue.addAll(
            _nextUrls(next, await getValue(source, rule, r.nextTocUrl)));
      }
    }
    return chapters;
  }

  /// Fetch one chapter's content (following nextContentUrl pages).
  /// [cancelToken] is threaded into every HTTP fetch, JS evaluation
  /// and rule evaluation so pause/cancel of a download stops the
  /// in-flight chapter instead of waiting for it to finish; a
  /// cancellation surfaces as a dio cancel exception
  /// (CancelToken.isCancel), never as empty/failed content.
  Future<String> content(BookSource source, String chapterUrl,
      {CancelToken? cancelToken}) async {
    final parts = <String>[];
    final seenUrls = <String>{};
    final queue = <String>[chapterUrl];
    final r = source.ruleContent;
    var guard = 0;
    while (queue.isNotEmpty && guard++ < 20) {
      if (cancelToken?.isCancelled ?? false) {
        throw SourceHttp.cancelException(chapterUrl);
      }
      final next = queue.removeAt(0);
      if (next.isEmpty || !seenUrls.add(next)) continue;
      final rule = await _fetchRule(source, next, 'content',
          extra: {'chapterUrl': next}, cancelToken: cancelToken);
      var text =
          await getValue(source, rule, r.content, cancelToken: cancelToken);
      if (r.replaceRegex.contains('<js>') || r.replaceRegex.contains('@js:')) {
        // Script replaceRegex transforms the whole content.
        try {
          final script = r.replaceRegex.contains('<js>')
              ? r.replaceRegex.substring(
                  r.replaceRegex.indexOf('<js>') + 4,
                  r.replaceRegex.indexOf('</js>') < 0
                      ? null
                      : r.replaceRegex.indexOf('</js>'))
              : r.replaceRegex.replaceFirst(RegExp(r'^\s*@js:'), '');
          final out = await jsEngine.eval(
              script,
              _ctx(source,
                  result: text, baseUrl: next, cancelToken: cancelToken));
          if (out.isNotEmpty) text = out;
        } catch (e) {
          if (_isCancel(e)) rethrow;
        }
      } else if (r.replaceRegex.contains('##')) {
        final segs = r.replaceRegex.split('##');
        for (var i = 0; i + 1 < segs.length; i += 2) {
          try {
            text = text.replaceAll(RegExp(segs[i]), segs[i + 1]);
          } catch (_) {}
        }
      }
      parts.add(_cleanContent(text, baseUrl: next));
      if (r.nextContentUrl.isNotEmpty) {
        queue.addAll(_nextUrls(
            next,
            await getValue(source, rule, r.nextContentUrl,
                cancelToken: cancelToken)));
      }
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
