// [book-source] Explore config gates + diagnostics:
// enabledExplore=false / empty exploreUrl / empty category URL /
// both list rules empty are explicit config errors with no
// request; ruleExplore empty falls back to ruleSearch *labelled*;
// 404 is neither retried nor disguised as empty; diagnostic log
// fields are present and sanitized.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/book_source/engine/analyze_url.dart';
import 'package:anx_reader/book_source/engine/js_engine.dart';
import 'package:anx_reader/book_source/models/book_source.dart';
import 'package:anx_reader/book_source/network/source_http.dart';
import 'package:anx_reader/book_source/service/source_diagnostic.dart';
import 'package:anx_reader/book_source/service/source_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _listHtml = '<html><body>'
    '<div class="book"><a class="title" href="/b1">书一</a></div>'
    '<div class="book"><a class="title" href="/b2">书二</a></div>'
    '</body></html>';

BookSource _source({
  bool enabledExplore = true,
  String exploreUrl = '分类::https://example.com/explore?page={{page}}',
  Map<String, dynamic>? ruleExplore,
  Map<String, dynamic>? ruleSearch,
}) {
  return BookSource.fromJson(<String, dynamic>{
    'bookSourceUrl': 'https://example.com',
    'bookSourceName': '测试源',
    'enabledExplore': enabledExplore,
    'exploreUrl': exploreUrl,
    'ruleExplore': ruleExplore ??
        {
          'bookList': 'class.book',
          'name': 'class.title@text',
          'bookUrl': 'class.title@href',
        },
    'ruleSearch': ruleSearch ??
        {
          'bookList': 'class.book',
          'name': 'class.title@text',
          'bookUrl': 'class.title@href',
        },
  });
}

/// Counting HTTP stub: records every fetch, replies canned.
class _FakeHttp extends SourceHttp {
  _FakeHttp({this.status = 200, this.body = _listHtml, this.error});
  final int status;
  final String body;
  final Object? error;
  int fetches = 0;
  String? lastUrl;

  @override
  Future<SourceResponse> fetch(BookSource source, AnalyzedUrl target,
      {CancelToken? cancelToken,
      int? retries,
      int? maxRetries,
      Duration? totalBudget,
      String? scene,
      bool allowErrorStatus = false}) async {
    fetches++;
    lastUrl = target.url;
    if (error != null) throw error!;
    return SourceResponse(
        status, target.url, body, Uint8List.fromList(utf8.encode(body)));
  }
}

class _CountingAdapter implements HttpClientAdapter {
  _CountingAdapter(this.status, this.body);
  final int status;
  final String body;
  int requests = 0;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests++;
    return ResponseBody.fromString(body, status, headers: {
      Headers.contentTypeHeader: ['text/html; charset=utf-8'],
    });
  }

  @override
  void close({bool force = false}) {}
}

/// JS stub reporting an HTTP response through the context
/// observer, like java.ajax in the real engines.
class _StatusJsEngine implements JsEngine {
  _StatusJsEngine(this.status, this.result);
  final int status;
  final String result;
  @override
  Future<String> eval(String script, JsContext context) async {
    context.onHttpResponse
        ?.call(status, 'https://example.com/cats?token=sekret', 1234);
    return result;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('explore config gates issue no request', () {
    test('enabledExplore=false: categories and list both refuse',
        () async {
      final http = _FakeHttp();
      final service = SourceService(http: http);
      final source = _source(enabledExplore: false);
      await expectLater(service.exploreCategories(source),
          throwsA(predicate((e) => '$e'.contains('enabledExplore=false'))));
      await expectLater(
          service.explore(source, 'https://example.com/explore'),
          throwsA(predicate((e) => '$e'.contains('enabledExplore=false'))));
      expect(http.fetches, 0);
      expect(service.lastDiagnostic?.outcome, 'config_error');
      expect(service.lastDiagnostic?.sourceId,
          startsWith('https://example.com#'));
      expect(service.lastDiagnostic?.timestamp, isNotEmpty);
    });

    test('empty exploreUrl is a config error, not empty categories',
        () async {
      final http = _FakeHttp();
      final service = SourceService(http: http);
      await expectLater(
          service.exploreCategories(_source(exploreUrl: '  ')),
          throwsA(predicate((e) => '$e'.contains('exploreUrl 为空'))));
      expect(http.fetches, 0);
      expect(service.lastDiagnostic?.stage, 'exploreCategories');
      expect(service.lastDiagnostic?.outcome, 'config_error');
    });

    test('empty category URL is not resolved against the base',
        () async {
      final http = _FakeHttp();
      final service = SourceService(http: http);
      await expectLater(service.explore(_source(), '  '),
          throwsA(predicate((e) => '$e'.contains('分类 URL 为空'))));
      expect(http.fetches, 0);
      expect(http.lastUrl, isNull);
    });

    test('explore list/action with empty exploreUrl refuse',
        () async {
      final http = _FakeHttp();
      final service = SourceService(http: http);
      final source = _source(exploreUrl: ' ');
      await expectLater(
          service.explore(source, 'https://example.com/explore'),
          throwsA(predicate((e) => '$e'.contains('exploreUrl 为空'))));
      await expectLater(service.evalAction(source, 'java.toast("x")'),
          throwsA(predicate((e) => '$e'.contains('exploreUrl 为空'))));
      await expectLater(service.evalAction(_source(), '  '),
          throwsA(predicate((e) => '$e'.contains('动作脚本为空'))));
      expect(http.fetches, 0);
      expect(service.lastDiagnostic?.outcome, 'config_error');
    });

    test('both list rules empty: config error before fetching',
        () async {
      final http = _FakeHttp();
      final service = SourceService(http: http);
      final source = _source(ruleExplore: {}, ruleSearch: {});
      await expectLater(
          service.explore(source, 'https://example.com/explore'),
          throwsA(predicate((e) => '$e'.contains('bookList 均为空'))));
      expect(http.fetches, 0);
    });
  });

  group('ruleExplore empty: labelled ruleSearch fallback', () {
    test('working source keeps working, fallback is surfaced',
        () async {
      final http = _FakeHttp();
      final diagnostics = <SourceDiagnostic>[];
      final service =
          SourceService(http: http, onDiagnostic: diagnostics.add);
      final books = await service.explore(
          _source(ruleExplore: {}),
          'https://example.com/explore?page={{page}}&token=sekret');
      expect(books.map((b) => b.name), ['书一', '书二']);
      expect(service.lastExploreRuleOrigin,
          'ruleSearch(fallback:ruleExplore empty)');
      expect(service.lastExploreNotice, contains('已回退使用 ruleSearch'));
      final d = diagnostics.single;
      expect(d.ruleOrigin, 'ruleSearch(fallback:ruleExplore empty)');
      expect(d.matchedNodeCount, 2);
      expect(d.bookCount, 2);
      expect(d.status, 200);
      expect(d.responseLength, _listHtml.length);
      expect(d.outcome, 'ok');
      expect(d.requestId, greaterThan(0));
      // Sanitized: query names survive, values never do.
      expect(d.rawUrl, contains('token'));
      expect(d.toLogLine(), isNot(contains('sekret')));
      expect(d.resolvedUrl, isNot(contains('sekret')));
      expect(d.finalUrl, isNot(contains('sekret')));
    });

    test('ruleExplore configured: no fallback, no notice', () async {
      final service = SourceService(http: _FakeHttp());
      final books = await service.explore(
          _source(), 'https://example.com/explore');
      expect(books, hasLength(2));
      expect(service.lastExploreRuleOrigin, 'ruleExplore');
      expect(service.lastExploreNotice, isEmpty);
      expect(service.lastDiagnostic?.ruleOrigin, 'ruleExplore');
    });

    test('empty list reason names the fallback and the status',
        () async {
      final service =
          SourceService(http: _FakeHttp(body: '<html><body>空</body></html>'));
      final books = await service.explore(
          _source(ruleExplore: {}), 'https://example.com/explore');
      expect(books, isEmpty);
      expect(service.lastEmptyReason, contains('ruleSearch'));
      expect(service.lastEmptyReason, contains('HTTP 200'));
      expect(service.lastDiagnostic?.outcome, 'empty');
      expect(service.lastDiagnostic?.matchedNodeCount, 0);
    });
  });

  group('categories diagnostic status', () {
    test('script categories carry ajax status/finalUrl/length',
        () async {
      final service = SourceService(
          http: _FakeHttp(),
          jsEngine: _StatusJsEngine(
              200, '[{"title":"分类","url":"https://example.com/e"}]'));
      final cats = await service.exploreCategories(
          _source(exploreUrl: '@js:java.ajax("https://example.com/cats")'));
      expect(cats, hasLength(1));
      final d = service.lastDiagnostic!;
      expect(d.stage, 'exploreCategories');
      expect(d.status, 200);
      expect(d.responseLength, 1234);
      expect(d.finalUrl, contains('token'));
      expect(d.toLogLine(), isNot(contains('sekret')));
      expect(d.phase, 'categories');
    });

    test('diagnostic config summary is present and sanitized',
        () async {
      final service = SourceService(http: _FakeHttp());
      final source = BookSource.fromJson(<String, dynamic>{
        'bookSourceUrl': 'https://example.com',
        'bookSourceName': '测试源',
        'enabledExplore': true,
        'exploreUrl': '分类::https://example.com/explore',
        'header': '{"Authorization":"Bearer sekret"}',
        'jsLib': 'var token = "sekret";',
        'ruleExplore': {
          'bookList': 'class.book',
          'name': 'class.title@text',
          'bookUrl': 'class.title@href',
        },
        'ruleSearch': {'bookList': 'class.book'},
      });
      await service.exploreCategories(source);
      final d = service.lastDiagnostic!;
      expect(d.config['enabledExplore'], isTrue);
      expect(d.config['headerKind'], 'json');
      expect(d.config['jsLibLength'], greaterThan(0));
      expect(d.config['ruleExploreBookListPresent'], isTrue);
      expect(d.toLogLine(), isNot(contains('sekret')));
      expect(d.toJson()['config'], isA<Map>());
    });

    test('plain categories: status null, length present', () async {
      final service = SourceService(http: _FakeHttp());
      await service.exploreCategories(_source());
      expect(service.lastDiagnostic?.status, isNull);
      expect(service.lastDiagnostic?.responseLength, greaterThan(0));
    });
  });

  group('404', () {
    test('explore surfaces 404 as an error, once, with status logged',
        () async {
      final http = _FakeHttp(
          error: const SourceHttpException(
              SourceHttpErrorKind.notFound, 'HTTP 404 页面不存在',
              statusCode: 404));
      final service = SourceService(http: http);
      await expectLater(
          service.explore(_source(), 'https://example.com/gone'),
          throwsA(predicate((e) => '$e'.contains('404'))));
      expect(http.fetches, 1);
      expect(service.lastDiagnostic?.status, 404);
      expect(service.lastDiagnostic?.outcome, 'error');
    });

    test('HTTP layer: 404 not retried, no WebView re-fetch', () async {
      SharedPreferences.setMockInitialValues({});
      final adapter = _CountingAdapter(404, '<html><body>gone</body></html>');
      final dio = Dio(BaseOptions(
        responseType: ResponseType.bytes,
        validateStatus: (s) => s != null && s < 500,
      ))
        ..httpClientAdapter = adapter;
      var webViewFetches = 0;
      final http = SourceHttp(dio: dio, minInterval: Duration.zero)
        ..webViewFetch = (url, headers, sourceUrl) async {
          webViewFetches++;
          return '<html><body>rescued</body></html>';
        };
      await expectLater(
        http.fetch(_source(),
            AnalyzeUrl.parse('https://example.com/gone'),
            maxRetries: 3, scene: 'explore'),
        throwsA(predicate((e) =>
            e is SourceHttpException &&
            e.kind == SourceHttpErrorKind.notFound &&
            e.statusCode == 404)),
      );
      expect(adapter.requests, 1);
      expect(webViewFetches, 0);
    });
  });

  group('diagnostic sanitization', () {
    test('sanitizeUrl strips values, user-info, options, scripts', () {
      expect(
          SourceDiagnostic.sanitizeUrl(
              'https://user:pass@example.com/x?a=1&token=sekret#frag'),
          'https://example.com/x?a&token');
      expect(
          SourceDiagnostic.sanitizeUrl(
              'https://example.com/x,{"headers":{"Authorization":"sekret"}}'),
          'https://example.com/x <options omitted>');
      expect(SourceDiagnostic.sanitizeUrl('@js:java.ajax("sekret")'),
          startsWith('<script'));
      expect(
          SourceDiagnostic.sanitizeUrl('分类::https://example.com/e\n'
              '榜单::https://example.com/r'),
          startsWith('<multiline'));
      expect(SourceDiagnostic.sanitizeUrl(''), '');
      expect(SourceDiagnostic.sanitizeUrl('/explore?page={{page}}'),
          '/explore?page');
    });

    test('sanitizeError masks token assignments and URL queries', () {
      final out = SourceDiagnostic.sanitizeError(
          'failed token=sekret https://example.com/x?key=sekret');
      expect(out, isNot(contains('sekret')));
    });

    test('sanitizeError masks Bearer, Cookie dump, JSON secrets, JWT',
        () {
      final out = SourceDiagnostic.sanitizeError(
          'Authorization: Bearer abc.def.ghi\n'
          'Cookie: session=sekret1; theme=dark\n'
          '{"token":"sekret2","apiKey":"sekret3"} '
          'jwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.signature');
      expect(out, isNot(contains('sekret')));
      expect(out, isNot(contains('abc.def')));
      expect(out, isNot(contains('eyJhbGci')));
      expect(out, contains('***'));
    });

    test('sourceIdOf distinguishes sanitized collisions, no secrets',
        () {
      final a =
          SourceDiagnostic.sourceIdOf('https://example.com/?token=aaa');
      final b =
          SourceDiagnostic.sourceIdOf('https://example.com/?token=bbb');
      expect(a, isNot(b));
      expect(a, startsWith('https://example.com/?token#'));
      expect(a, isNot(contains('aaa')));
      expect(SourceDiagnostic.sourceIdOf('https://example.com/'),
          SourceDiagnostic.sourceIdOf('https://example.com/'));
      expect(SourceDiagnostic.sanitizeName('源 token=sekret'),
          isNot(contains('sekret')));
    });

    test('errorKindOf classifies bridge/http/config failures', () {
      expect(
          SourceDiagnostic.errorKindOf(
              'RHINO_BRIDGE_MISSING stage=prelude missing=x'),
          'bridge_missing');
      expect(SourceDiagnostic.errorKindOf('HTTP 404 页面不存在'),
          'http_404');
      expect(SourceDiagnostic.errorKindOf('配置错误，未发起请求'),
          'config');
      expect(SourceDiagnostic.errorKindOf(null), '');
    });
  });

  group('404 escapes closed', () {
    test('content-rich and usable-JSON 404 still classify as error',
        () {
      final rich = '<html><body>${'正文内容' * 1000}</body></html>';
      expect(SourceHttp.classifyResponse(404, rich, '源')?.kind,
          SourceHttpErrorKind.notFound);
      expect(
          SourceHttp.classifyResponse(
                  404, '{"code":0,"data":[1,2]}', '源')
              ?.kind,
          SourceHttpErrorKind.notFound);
      expect(
          SourceHttp.classifyResponse(403, '{"code":0,"data":[1]}', '源'),
          isNull);
    });

    test('cookie Domain public suffixes rejected, parent allowed', () {
      expect(SourceHttp.cookieDomainAllowed('www.example.com', 'com'),
          isFalse);
      expect(
          SourceHttp.cookieDomainAllowed('www.example.co.uk', 'co.uk'),
          isFalse);
      expect(
          SourceHttp.cookieDomainAllowed('a.github.io', 'github.io'),
          isFalse);
      expect(
          SourceHttp.cookieDomainAllowed(
              'www.example.com', '.example.com'),
          isTrue);
      expect(
          SourceHttp.cookieDomainAllowed('www.example.com', 'other.com'),
          isFalse);
    });
  });
}
