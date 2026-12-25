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
    );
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
      BookSource source, AnalyzeRule node, String rule) async {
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
        vars[m.group(1)!] = await getValue(source, node, valueRule);
      } catch (_) {}
    }
    return main;
  }

  /// Evaluate one rule against [node], handling `base@js:script`,
  /// `@js:script` (result = node content), `<js>...</js>` (optionally
  /// chained with `@js:` or `##` purification), and `||` / `&&` / `%%`
  /// branches whose parts contain JS. Non-JS rules go through
  /// [AnalyzeRule.getString] exactly as before.
  Future<String> getValue(
      BookSource source, AnalyzeRule node, String rule) async {
    rule = rule.trim();
    if (rule.isEmpty) return '';
    // ### marks a list result (next-page URLs); the list itself is
    // parsed by callers, here it is just stripped.
    if (rule.endsWith('###')) rule = rule.substring(0, rule.length - 3).trim();
    rule = _applyGet(source, rule);
    if (rule.contains('@put:') && !ruleNeedsJs(rule)) {
      rule = await _applyPut(source, node, rule);
      if (rule.isEmpty) return '';
    }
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
      // Chained rule after </js>, e.g. bookList:
      // `<js>return java.ajax(url)</js>$.data.books` or
      // `<js>...</js>.novel_cell`: the rest is a rule applied to the
      // script output, not literal text to append.
      return _applyChainedRule(source, value, node.baseUrl, rest);
    }
    // @js: form (jsIdx >= 0 here, since ruleNeedsJs matched something).
    final base = rule.substring(0, jsIdx).trim();
    final script = rule.substring(jsIdx + 4).trim();
    final result =
        base.isEmpty ? node.nodeContent : await _baseResult(source, node, base);
    return jsEngine.eval(
        script, _ctx(source, result: result, baseUrl: node.baseUrl));
  }

  /// Apply a rule chained after `</js>` to the script [value].
  /// List-shaped results (several nodes, or a `[*]`/`||`/`&&` rule)
  /// are returned as a JSON array so list callers (_getElements)
  /// can expand them; a single scalar keeps getString semantics.
  Future<String> _applyChainedRule(
      BookSource source, String value, String baseUrl, String rest) async {
    final node = AnalyzeRule(value, baseUrl: baseUrl);
    if (ruleNeedsJs(rest)) return getValue(source, node, rest);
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
    var trimmed = listRule.trim();
    if (trimmed.isEmpty) return [];
    if (trimmed.endsWith('###')) {
      trimmed = trimmed.substring(0, trimmed.length - 3).trim();
    }
    trimmed = _applyGet(source, trimmed);
    if (trimmed.contains('@put:') && !ruleNeedsJs(trimmed)) {
      trimmed = await _applyPut(source, rule, trimmed);
    }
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
      {Map<String, dynamic> extra = const {}}) async {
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
          expr, _ctx(source, key: key, page: page, extra: extra));
      out = out.replaceRange(start, end, value);
    }
    return out;
  }

  /// Evaluate a script `header` (<js>...</js> / @js:...) into request
  /// headers. Plain JSON headers are handled by BookSource.headerMap.
  ///
  /// By default a failure is swallowed (keep previously evaluated
  /// headers; the request itself may still work without them).
  /// With [throwOnError] — used before the explore-category script,
  /// whose java.ajax calls depend on these headers — a source that
  /// *has* a header script gets an explicit error instead of a
  /// silent, hard-to-diagnose empty category list. Sources without
  /// a header script are unaffected either way.
  Future<void> _evalHeaderJs(BookSource source,
      {bool throwOnError = false,
      String stage = 'explore',
      Map<String, dynamic> extra = const {}}) async {
    final header = source.header.trim();
    String? script;
    if (header.startsWith('<js>')) {
      final end = header.indexOf('</js>');
      script = end < 0 ? header.substring(4) : header.substring(4, end);
    } else if (header.startsWith('@js:')) {
      script = header.substring(4);
    }
    if (script == null || script.trim().isEmpty) return;
    try {
      final out = await jsEngine.eval(script, _ctx(source, extra: extra));
      final trimmed = out.trim();
      // Side-effect-only header scripts may return nothing; that is
      // not a failure, there are simply no dynamic headers to set.
      if (trimmed.isEmpty || trimmed == 'undefined' || trimmed == 'null') {
        return;
      }
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        http.dynamicHeaders[source.bookSourceUrl] =
            decoded.map((k, v) => MapEntry('$k', '$v'));
      } else if (throwOnError) {
        throw SourceException(source.bookSourceName, stage,
            'Header JS 返回的不是 JSON 对象，无法生成请求头');
      }
    } on SourceException {
      rethrow;
    } catch (e) {
      if (throwOnError) {
        throw SourceException(
            source.bookSourceName, stage, 'Header JS 执行失败: $e');
      }
      // Keep previously evaluated headers; a header script failure
      // should not block the request itself.
    }
  }

  /// Whether a JSON body plausibly carries usable data (a non-empty
  /// list somewhere, or a success code), as opposed to an error
  /// envelope. Protects odd APIs that answer 4xx with real payloads.
  bool _jsonLooksUsable(String body) {
    final t = body.trim();
    if (!t.startsWith('{') && !t.startsWith('[')) return false;
    try {
      final decoded = jsonDecode(t);
      if (decoded is List) return decoded.isNotEmpty;
      if (decoded is Map) {
        for (final k in ['code', 'status', 'ret', 'errno']) {
          final v = decoded[k];
          if (v == 0 || v == 200 || v == '0' || v == '200') return true;
        }
        return decoded.values.any((v) => v is List && v.isNotEmpty);
      }
    } catch (_) {}
    return false;
  }

  /// Classify a response that is clearly a login / anti-bot / error
  /// page into a user-facing Chinese reason, or null when the body
  /// should be handed to the rule parser as before.
  ///
  /// Deliberately conservative so working sources are not killed:
  /// the HTTP layer has already tried its WebView fallback for
  /// 403/429/captcha stubs by the time we see the response, and
  /// this runs after loginCheckJs/bodyJs, so a body that was
  /// rescued into real content passes. Long bodies and usable JSON
  /// pass unless they carry an unmistakable interstitial phrase;
  /// a bare error status with a short/stub body is reported
  /// explicitly instead of surfacing as a mysterious empty list.
  String? _blockedReason(int status, String body) {
    final t = body.trim();
    final lower = t.toLowerCase();
    final short = t.length < 2000;
    bool has(List<String> marks) => marks.any(lower.contains);

    const interstitial = [
      'just a moment', 'verify you are human', 'cf-chl',
      'challenge-platform', '请完成验证', '滑动验证', '人机验证',
      '请输入验证码', '验证码校验',
    ];
    const weakCaptcha = [
      'captcha', '验证码', '安全验证', 'cloudflare', 'recaptcha',
      'hcaptcha', 'turnstile',
    ];
    if (_jsonLooksUsable(t)) return null;
    if (has(interstitial) && (status >= 400 || t.length < 8000)) {
      return '触发验证码/人机验证${status >= 400 ? '（HTTP $status）' : ''}，'
          '请在书源中登录或完成验证后重试';
    }
    if (status >= 400 && short && has(weakCaptcha)) {
      return '触发验证码/安全验证（HTTP $status），请在书源中登录或完成验证后重试';
    }
    switch (status) {
      case 401:
        if (short ||
            has(['unauthorized', '请登录', '未登录', '登录已失效',
                'login required', '请先登录'])) {
          return '需要登录或登录已失效（HTTP 401），请先登录该书源后重试';
        }
      case 403:
        if (short ||
            has(['access denied', '403 forbidden', '访问被拒绝', '拒绝访问'])) {
          return '访问被拒绝（HTTP 403），可能触发反爬或需要验证，'
              '请稍后重试或在书源中登录验证';
        }
      case 429:
        if (short ||
            has(['访问频繁', '请求过于频繁', 'too many requests',
                'rate limit', 'rate-limit'])) {
          return '请求过于频繁（HTTP 429），请稍后再试';
        }
      default:
        if (status >= 500 &&
            (short ||
                has(['internal server error', 'bad gateway',
                    'service unavailable', '服务器错误', '网关错误',
                    '服务不可用']))) {
          return '书源站点服务器错误（HTTP $status），请稍后重试';
        }
        // Other 4xx: only a tiny non-JSON stub with no links is
        // certainly not parseable content.
        if (status >= 400 &&
            t.length < 300 &&
            !t.startsWith('{') &&
            !t.startsWith('[') &&
            !lower.contains('<a ')) {
          return '请求失败（HTTP $status），该地址可能已失效';
        }
    }
    return null;
  }

  /// Same classification for statuses that arrive as exceptions
  /// (the HTTP layer rejects >= 500, so 5xx never reaches
  /// [_blockedReason] as a response). Only explicit status-code
  /// phrasings in the error are trusted.
  String? _httpErrorReason(Object e) {
    final msg = '$e';
    // Already classified by the HTTP layer (its message carries
    // scene/source context worth keeping verbatim).
    const classified = ['未授权', '访问被拒绝', '请求过于频繁', '服务器错误'];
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
      429 => '请求过于频繁（HTTP 429），请稍后再试',
      >= 500 => '书源站点服务器错误（HTTP $status），请稍后重试',
      _ => null,
    };
  }

  Future<AnalyzeRule> _fetchRule(
      BookSource source, String urlRule, String stage,
      {String key = '',
      int page = 1,
      CancelToken? cancelToken,
      Map<String, dynamic> extra = const {}}) async {
    try {
      await _evalHeaderJs(source, extra: extra);
      var text = _applyGet(source, urlRule.trim());
      if (text.contains('<js>')) {
        final tagIdx = text.indexOf('<js>');
        final tagEnd = text.indexOf('</js>', tagIdx);
        final script = tagEnd < 0
            ? text.substring(tagIdx + 4)
            : text.substring(tagIdx + 4, tagEnd);
        text = await jsEngine.eval(script,
            _ctx(source, result: '', key: key, page: page, extra: extra));
      }
      text = await _fillJsTemplates(source, text, key, page, extra: extra);
      var analyzed = AnalyzeUrl.parse(text,
          key: key, page: page, baseUrl: source.bookSourceUrl);
      if (analyzed.needsJs) {
        final out = await jsEngine.eval(
            analyzed.jsScript!,
            _ctx(source,
                result: analyzed.url, key: key, page: page, extra: extra));
        text = await _fillJsTemplates(source, out, key, page, extra: extra);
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
                  result: analyzed.url, key: key, page: page, extra: extra));
          if (out.trim().isNotEmpty && out.trim() != analyzed.url) {
            analyzed = AnalyzeUrl.parse(out.trim(),
                key: key, page: page, baseUrl: source.bookSourceUrl);
          }
        } catch (_) {}
      }
      final resp = await http.fetch(source, analyzed, cancelToken: cancelToken);
      var body = resp.bodyText;
      // loginCheckJs runs on every response in Legado: it may open a
      // browser for verification and return the (possibly new) body.
      if (source.loginCheckJs.trim().isNotEmpty) {
        try {
          final out = await jsEngine.eval(
              source.loginCheckJs,
              _ctx(source,
                  result: body,
                  baseUrl: resp.finalUrl,
                  key: key,
                  page: page,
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
        } catch (_) {
          // A failing login check must not lose a good response.
        }
      }
      final bodyJs = analyzed.bodyJs;
      if (bodyJs != null && bodyJs.isNotEmpty) {
        body = await jsEngine.eval(
            bodyJs,
            _ctx(source,
                result: body,
                baseUrl: resp.finalUrl,
                key: key,
                page: page,
                extra: extra));
      }
      // Classify only now, after the HTTP layer's WebView fallback
      // and loginCheckJs/bodyJs have had their chance to rescue the
      // response: a rescued body no longer looks blocked and passes.
      final blocked = _blockedReason(resp.status, body);
      if (blocked != null) {
        throw SourceException(source.bookSourceName, stage, blocked);
      }
      return AnalyzeRule(body, baseUrl: resp.finalUrl);
    } on JsNotSupported {
      rethrow;
    } on SourceException {
      rethrow;
    } catch (e) {
      // Cancellation stays recognizable to callers (the explore
      // page discards superseded requests by generation anyway).
      if (e is DioException && CancelToken.isCancel(e)) rethrow;
      // 5xx (and any status the HTTP layer throws on) arrives here
      // as an exception rather than a response; classify it too.
      final reason = _httpErrorReason(e);
      throw SourceException(
          source.bookSourceName, stage, reason ?? '$e');
    }
  }

  /// Node count from the most recent _parseBookList, for empty-list
  /// diagnostics without re-running the (possibly JS) list rule.
  int _lastNodeCount = 0;

  Future<List<SearchBook>> _parseBookList(
      BookSource source, AnalyzeRule rule, SearchRule r) async {
    final books = <SearchBook>[];
    final nodes = await _getElements(source, rule, r.bookList);
    _lastNodeCount = nodes.length;
    for (final node in nodes) {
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
      {Map<String, dynamic> infoMap = const {}}) async {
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
      await _evalHeaderJs(source,
          throwOnError: true, stage: 'explore', extra: _infoMapExtra(infoMap));
      final tagEnd = text.indexOf('</js>');
      final script = text.startsWith('<js>')
          ? text.substring(4, tagEnd < 0 ? null : tagEnd)
          : text.contains('@js:')
              ? text.substring(text.indexOf('@js:') + 4)
              : text;
      text = await jsEngine.eval(
          script.trim(), _ctx(source, extra: _infoMapExtra(infoMap)));
      if (text.trim().isEmpty) {
        throw SourceException(
            source.bookSourceName, 'explore', '发现分类脚本返回为空');
      }
    }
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
    final rule = await _fetchRule(source, categoryUrl, 'explore',
        page: page,
        cancelToken: cancelToken,
        extra: _infoMapExtra(infoMap));
    // Many sources leave ruleExplore empty and reuse ruleSearch (起点).
    final exploreRule = source.ruleExplore.bookList.trim().isEmpty
        ? source.ruleSearch
        : source.ruleExplore;
    final books = await _parseBookList(source, rule, exploreRule);
    if (books.isEmpty) {
      // Do not re-run the list rule for diagnostics: a JS bookList
      // would repeat its requests (and queue behind other sources).
      final nodes = exploreRule.bookList.trim().isEmpty ? 0 : _lastNodeCount;
      final listRule = exploreRule.bookList.trim();
      final shownRule =
          listRule.length > 80 ? '${listRule.substring(0, 80)}…' : listRule;
      lastEmptyReason = nodes == 0
          ? '列表规则未匹配到任何节点(bookList: $shownRule)，'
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

  Future<String> content(BookSource source, String chapterUrl) async {
    final parts = <String>[];
    final seenUrls = <String>{};
    final queue = <String>[chapterUrl];
    final r = source.ruleContent;
    var guard = 0;
    while (queue.isNotEmpty && guard++ < 20) {
      final next = queue.removeAt(0);
      if (next.isEmpty || !seenUrls.add(next)) continue;
      final rule = await _fetchRule(source, next, 'content',
          extra: {'chapterUrl': next});
      var text = await getValue(source, rule, r.content);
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
              script, _ctx(source, result: text, baseUrl: next));
          if (out.isNotEmpty) text = out;
        } catch (_) {}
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
        queue.addAll(
            _nextUrls(next, await getValue(source, rule, r.nextContentUrl)));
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
