// [book-source] Stability: cancellation isolation + error
// classification (V2 plan ch.12.1: a single source failing must
// not interrupt other sources; timeout and rule/config errors
// must be distinguishable; empty results are not disguised
// errors and errors are not disguised as empty).
//
// Complements book_source_explore_config_test.dart (explore
// config gates / fallback / sanitization), which does not cover
// cancel-token propagation, the full errorKindOf table, HTTP
// status classification, diagnostic ring behaviour, or
// cross-source isolation at the service layer.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:anx_reader/book_source/engine/analyze_url.dart';
import 'package:anx_reader/book_source/engine/js_engine.dart';
import 'package:anx_reader/book_source/engine/webview_js_engine.dart';
import 'package:anx_reader/book_source/models/book_source.dart';
import 'package:anx_reader/book_source/network/source_http.dart';
import 'package:anx_reader/book_source/service/source_diagnostic.dart';
import 'package:anx_reader/book_source/service/source_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

const _listHtml = '<html><body>'
    '<div class="book"><a class="title" href="/b1">书一</a></div>'
    '<div class="book"><a class="title" href="/b2">书二</a></div>'
    '</body></html>';

BookSource _source(String host, {String searchUrl = ''}) {
  return BookSource.fromJson(<String, dynamic>{
    'bookSourceUrl': 'https://$host',
    'bookSourceName': '源-$host',
    'enabledExplore': true,
    'exploreUrl': '分类::https://$host/explore',
    'searchUrl': searchUrl.isEmpty ? 'https://$host/search' : searchUrl,
    'ruleExplore': {
      'bookList': 'class.book',
      'name': 'class.title@text',
      'bookUrl': 'class.title@href',
    },
    'ruleSearch': {
      'bookList': 'class.book',
      'name': 'class.title@text',
      'bookUrl': 'class.title@href',
      'checkKeyWord': '测试',
    },
  });
}

SourceResponse _ok(AnalyzedUrl target, [String body = _listHtml]) =>
    SourceResponse(
        200, target.url, body, Uint8List.fromList(utf8.encode(body)));

typedef _Handler = Future<SourceResponse> Function(
    BookSource source, AnalyzedUrl target, CancelToken? cancelToken);

/// HTTP stub routed by bookSourceUrl, so several sources can run
/// through one service with different outcomes (isolation).
class _RoutingHttp extends SourceHttp {
  _RoutingHttp(this.handlers);
  final Map<String, _Handler> handlers;
  final Map<String, int> fetches = {};
  CancelToken? lastCancelToken;

  @override
  Future<SourceResponse> fetch(BookSource source, AnalyzedUrl target,
      {CancelToken? cancelToken,
      int? retries,
      int? maxRetries,
      Duration? totalBudget,
      String? scene,
      bool allowErrorStatus = false}) {
    fetches[source.bookSourceUrl] =
        (fetches[source.bookSourceUrl] ?? 0) + 1;
    lastCancelToken = cancelToken;
    final handler = handlers[source.bookSourceUrl];
    if (handler == null) return Future.value(_ok(target));
    return handler(source, target, cancelToken);
  }
}

class _FixedJsEngine implements JsEngine {
  _FixedJsEngine(this.value);
  final String value;
  @override
  Future<String> eval(String script, JsContext context) async => value;
}

class _ThrowJsEngine implements JsEngine {
  _ThrowJsEngine(this.error);
  final Object error;
  @override
  Future<String> eval(String script, JsContext context) async =>
      throw error;
}

Matcher _isCancel() => predicate(
    (e) => e is DioException && CancelToken.isCancel(e), 'dio cancel');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('errorKindOf full classification table', () {
    test('every documented kind is reachable from real messages', () {
      final cases = <String, String>{
        'RHINO_BRIDGE_MISSING stage=prelude': 'bridge_missing',
        'RHINO_CANCELLED': 'cancelled',
        '请求已取消': 'cancelled',
        'Header JS 执行已取消': 'cancelled',
        'RHINO_TIMEOUT': 'timeout',
        'JS 执行超时，已停止该书源脚本': 'timeout',
        // Deadline / HTTP-layer wording (source_service and
        // source_http), not just the JS wording.
        '请求超时，请稍后重试': 'timeout',
        '请求超时预算已耗尽(源)，已停止重试': 'timeout',
        'RHINO_BUSY': 'busy',
        '上一 JS 仍在执行': 'busy',
        '配置错误，未发起请求': 'config',
        'HTTP 401 未授权': 'http_401',
        'HTTP 403 访问被拒绝': 'http_403',
        'HTTP 404 页面不存在': 'http_404',
        'HTTP 429 请求过于频繁': 'http_429',
        'HTTP 500 服务器错误': 'http_5xx',
        'HTTP 503 服务器错误': 'http_5xx',
        'HTTP 400 请求错误': 'http_400',
        '触发验证码/人机验证，请完成验证后重试': 'challenge',
        '需要登录或登录已失效，请先登录': 'login',
        'TLS证书校验失败，证书不受信任': 'tls',
        'TLS握手失败': 'tls',
        'JsNotSupported: java.xxx': 'js',
        'JS 执行失败: ReferenceError': 'js',
        '发现分类解析失败: FormatException': 'parse',
        '列表规则未匹配到任何节点': 'parse',
        '网络连接失败(源)': 'network',
        '请求失败(源): SocketException': 'network',
        'DioException [request cancelled]: manually cancelled\n'
            'Error: superseded': 'cancelled',
        'something entirely unexpected': 'unknown',
      };
      cases.forEach((message, kind) {
        expect(SourceDiagnostic.errorKindOf(message), kind,
            reason: message);
      });
      expect(SourceDiagnostic.errorKindOf(null), '');
    });

    test('timeout and config stay distinguishable (ch.12.1)', () {
      expect(SourceDiagnostic.errorKindOf('请求超时，请稍后重试'),
          isNot(SourceDiagnostic.errorKindOf('配置错误，未发起请求')));
    });
  });

  group('HTTP status / response classification', () {
    test('classifyStatus covers 401/403/404/429/5xx/other-4xx/ok', () {
      expect(SourceHttp.classifyStatus(200), isNull);
      expect(SourceHttp.classifyStatus(302), isNull);
      expect(SourceHttp.classifyStatus(401),
          SourceHttpErrorKind.unauthorized);
      expect(
          SourceHttp.classifyStatus(403), SourceHttpErrorKind.forbidden);
      expect(
          SourceHttp.classifyStatus(404), SourceHttpErrorKind.notFound);
      expect(SourceHttp.classifyStatus(429),
          SourceHttpErrorKind.rateLimited);
      expect(SourceHttp.classifyStatus(503),
          SourceHttpErrorKind.serverError);
      expect(SourceHttp.classifyStatus(400),
          SourceHttpErrorKind.clientError);
      expect(SourceHttp.statusMessage(429, '源'), contains('429'));
      expect(SourceHttp.statusMessage(503, '源'), contains('服务器错误'));
    });

    test('401/403/429/503 are not blindly retried, 5xx others are', () {
      for (final s in [401, 403, 404, 429]) {
        expect(SourceHttp.isNonRetryableStatus(s), isTrue, reason: '$s');
      }
      for (final s in [200, 400, 500, 503]) {
        expect(SourceHttp.isNonRetryableStatus(s), isFalse, reason: '$s');
      }
    });

    test('classifyResponse: auth/rate/server verdicts, not empty', () {
      expect(
          SourceHttp.classifyResponse(401, '<html>no</html>', '源')?.kind,
          SourceHttpErrorKind.loginRequired);
      expect(
          SourceHttp.classifyResponse(403, '<html>no</html>', '源')?.kind,
          SourceHttpErrorKind.forbidden);
      expect(
          SourceHttp.classifyResponse(429, '<html>slow</html>', '源')
              ?.kind,
          SourceHttpErrorKind.rateLimited);
      expect(
          SourceHttp.classifyResponse(503, '<html>down</html>', '源')
              ?.kind,
          SourceHttpErrorKind.serverError);
      expect(
          SourceHttp.classifyResponse(200, _listHtml, '源'), isNull);
    });

    test('classifyResponse: challenge and login interstitials', () {
      const challenge = '<html><head><title>请输入验证码</title></head>'
          '<body>verify</body></html>';
      expect(SourceHttp.classifyResponse(200, challenge, '源')?.kind,
          SourceHttpErrorKind.challenge);
      const login = '<html><head><title>用户登录</title></head><body>'
          '请先登录<input type="password"></body></html>';
      expect(SourceHttp.classifyResponse(200, login, '源')?.kind,
          SourceHttpErrorKind.loginRequired);
    });

    test('challenge verdict carries manual-verify address', () {
      const challenge = '<html><head><title>人机验证</title></head>'
          '<body>verify</body></html>';
      final e = SourceHttp.classifyResponse(403, challenge, '源',
          url: 'https://example.com/explore');
      expect(e?.kind, SourceHttpErrorKind.challenge);
      expect(e?.url, 'https://example.com/explore');
      expect(e?.message, contains('手动验证'));
      const withUrl = SourceException('源', 'explore', '触发人机验证',
          challengeUrl: 'https://example.com/explore');
      expect(withUrl.needsManualVerify, isTrue);
      const plain = SourceException('源', 'explore', '请求超时');
      expect(plain.needsManualVerify, isFalse);
    });

    test('classifyResponse escapes: usable JSON / content-rich 403', () {
      expect(SourceHttp.jsonLooksUsable('{"code":0,"data":[]}'), isTrue);
      expect(SourceHttp.jsonLooksUsable('{"data":[1]}'), isTrue);
      expect(SourceHttp.jsonLooksUsable('[1]'), isTrue);
      expect(SourceHttp.jsonLooksUsable('{"code":1,"msg":"x"}'), isFalse);
      expect(SourceHttp.jsonLooksUsable('[]'), isFalse);
      expect(SourceHttp.jsonLooksUsable('not json'), isFalse);
      expect(
          SourceHttp.classifyResponse(403, '{"code":0,"data":[1]}', '源'),
          isNull);
      final rich = '<html><body>${'正文内容' * 1000}</body></html>';
      expect(SourceHttp.classifyResponse(403, rich, '源'), isNull);
    });

    test('classifyResponse: anti-bot JS-probe stub is challenge', () {
      const probe = '<!DOCTYPE html><html><head><meta charset="UTF-8">'
          '<script>var buid = "ffffffff"</script>'
          '<script src="/C2WF/probe.js?v=1"></script></head>'
          '<body></body></html>';
      expect(SourceHttp.classifyResponse(200, probe, '源')?.kind,
          SourceHttpErrorKind.challenge);
      expect(SourceHttp.classifyResponse(202, probe, '源')?.kind,
          SourceHttpErrorKind.challenge);
    });

    test('Rhino DOMParser error falls back (Chinese locale)', () {
      expect(
          WebViewJsEngine.debugRhinoErrorFallsBack(
              'ReferenceError', '“DOMParser” 未定义。'),
          isTrue);
      expect(
          WebViewJsEngine.debugRhinoErrorFallsBack(
              'ReferenceError', 'DOMParser is not defined'),
          isTrue);
      expect(
          WebViewJsEngine.debugRhinoErrorFallsBack(
              'ReferenceError', '“myThing” 未定义。'),
          isFalse);
    });

    test('cancelException is recognised as cancellation', () {
      final e = SourceHttp.cancelException('https://a.example.com/x');
      expect(CancelToken.isCancel(e), isTrue);
      expect(SourceDiagnostic.errorKindOf(e), 'cancelled');
    });
  });

  group('cancellation passes through unwrapped', () {
    test('search: cancel is not disguised as a source error', () async {
      final http = _RoutingHttp({
        'https://a.example.com': (s, t, token) async =>
            throw SourceHttp.cancelException(t.url),
      });
      final service = SourceService(http: http);
      final token = CancelToken();
      await expectLater(
          service.search(_source('a.example.com'), '书',
              cancelToken: token),
          throwsA(_isCancel()));
      // The caller's token is the one threaded into HTTP.
      expect(identical(http.lastCancelToken, token), isTrue);
    });

    test('explore: cancel diagnostic outcome/errorKind = cancelled',
        () async {
      final http = _RoutingHttp({
        'https://a.example.com': (s, t, token) async =>
            throw SourceHttp.cancelException(t.url),
      });
      final service = SourceService(http: http);
      await expectLater(
          service.explore(
              _source('a.example.com'), 'https://a.example.com/explore',
              cancelToken: CancelToken()),
          throwsA(_isCancel()));
      final d = service.lastDiagnostic!;
      expect(d.stage, 'explore');
      expect(d.outcome, 'cancelled');
      expect(d.errorKind, 'cancelled');
    });

    test('exploreCategories/evalAction: JS cancel stays a cancel',
        () async {
      final cancel = SourceHttp.cancelException('https://a.example.com');
      final service = SourceService(
          http: _RoutingHttp({}), jsEngine: _ThrowJsEngine(cancel));
      final source = BookSource.fromJson(<String, dynamic>{
        'bookSourceUrl': 'https://a.example.com',
        'bookSourceName': '源',
        'enabledExplore': true,
        'exploreUrl': '@js:java.ajax("https://a.example.com/cats")',
      });
      await expectLater(service.exploreCategories(source,
          cancelToken: CancelToken()), throwsA(_isCancel()));
      expect(service.lastDiagnostic?.stage, 'exploreCategories');
      expect(service.lastDiagnostic?.outcome, 'cancelled');
      await expectLater(
          service.evalAction(_source('a.example.com'), 'java.toast("x")',
              cancelToken: CancelToken()),
          throwsA(_isCancel()));
      expect(service.lastDiagnostic?.stage, 'exploreAction');
      expect(service.lastDiagnostic?.outcome, 'cancelled');
      expect(service.lastDiagnostic?.errorKind, 'cancelled');
    });

    test('search deadline: timeout error, distinct from cancel',
        () async {
      final gate = Completer<SourceResponse>();
      final http = _RoutingHttp({
        'https://a.example.com': (s, t, token) => gate.future,
      });
      final service = SourceService(http: http);
      Object? caught;
      try {
        await service.search(_source('a.example.com'), '书',
            deadline: DateTime.now().add(const Duration(milliseconds: 50)));
      } catch (e) {
        caught = e;
      }
      expect(caught, isA<SourceException>());
      expect('$caught', contains('请求超时'));
      expect(SourceDiagnostic.errorKindOf(caught), 'timeout');
    });
  });

  group('explore diagnostics regressions (2026-12-26)', () {
    test('JS list rule: placeholder-host 404 body reaches the rule',
        () async {
      final http = _RoutingHttp({
        'https://api.example.com': (s, t, token) async => SourceResponse(
            404,
            t.url,
            '<html>not found</html>',
            Uint8List.fromList(utf8.encode('<html>not found</html>'))),
      });
      final service = SourceService(
          http: http,
          jsEngine: _FixedJsEngine(
              '[{"name":"书一","bookUrl":"/b1"}]'));
      final source = BookSource.fromJson(<String, dynamic>{
        'bookSourceUrl': 'https://api.example.com',
        'bookSourceName': '源',
        'enabledExplore': true,
        'exploreUrl': '分类::https://placeholder.example.com/category/id=1',
        'ruleExplore': {
          'bookList': '<js>java.ajax(realUrl)</js>\n\$.data.books',
          'name': '\$.name',
          'bookUrl': '\$.bookUrl',
        },
      });
      final books = await service.explore(
          source, 'https://placeholder.example.com/category/id=1');
      expect(books.map((b) => b.name), ['书一']);
      expect(service.lastDiagnostic?.outcome, 'ok');
      expect(service.lastDiagnostic?.status, 404);
    });
  });

  group('cross-source isolation (ch.12.1)', () {
    test('one source 503s, the next still returns books', () async {
      final http = _RoutingHttp({
        'https://bad.example.com': (s, t, token) async =>
            throw const SourceHttpException(
                SourceHttpErrorKind.serverError, 'HTTP 503 服务器错误',
                statusCode: 503),
      });
      final service = SourceService(http: http);
      final errors = <String>[];
      final names = <String>[];
      // Same per-source try/catch shape as the search page loop.
      for (final host in ['bad.example.com', 'good.example.com']) {
        try {
          final books = await service.search(_source(host), '书');
          names.addAll(books.map((b) => b.name));
        } catch (e) {
          errors.add('$e');
        }
      }
      expect(errors.single, contains('503'));
      expect(names, ['书一', '书二']);
    });

    test('cancelling one in-flight search does not affect another',
        () async {
      final started = Completer<void>();
      final http = _RoutingHttp({
        'https://slow.example.com': (s, t, token) async {
          if (!started.isCompleted) started.complete();
          await token!.whenCancel;
          throw SourceHttp.cancelException(t.url);
        },
      });
      final service = SourceService(http: http);
      final token = CancelToken();
      final slow = service.search(_source('slow.example.com'), '书',
          cancelToken: token);
      final slowExpectation = expectLater(slow, throwsA(_isCancel()));
      await started.future;
      final books = await service.search(_source('good.example.com'), '书');
      expect(books.map((b) => b.name), ['书一', '书二']);
      token.cancel('superseded');
      await slowExpectation;
    });

    test('explore 429 diagnostic carries status and errorKind',
        () async {
      final http = _RoutingHttp({
        'https://a.example.com': (s, t, token) async =>
            throw const SourceHttpException(
                SourceHttpErrorKind.rateLimited, 'HTTP 429 请求过于频繁',
                statusCode: 429),
      });
      final service = SourceService(http: http);
      await expectLater(
          service.explore(
              _source('a.example.com'), 'https://a.example.com/explore'),
          throwsA(predicate((e) => '$e'.contains('429'))));
      final d = service.lastDiagnostic!;
      expect(d.outcome, 'error');
      expect(d.errorKind, 'http_429');
      expect(d.status, 429);
    });

    test('empty search result is empty, not an error', () async {
      final http = _RoutingHttp({
        'https://a.example.com': (s, t, token) async =>
            _ok(t, '<html><body>没有结果</body></html>'),
      });
      final service = SourceService(http: http);
      expect(await service.search(_source('a.example.com'), '书'), isEmpty);
    });

    test('checkSource never throws: failure, no-url, success', () async {
      final http = _RoutingHttp({
        'https://bad.example.com': (s, t, token) async =>
            throw const SourceHttpException(
                SourceHttpErrorKind.serverError, 'HTTP 503 服务器错误',
                statusCode: 503),
      });
      final service = SourceService(http: http);
      final bad = await service.checkSource(_source('bad.example.com'));
      expect(bad.ok, isFalse);
      expect(bad.message, contains('503'));
      final noUrl = await service
          .checkSource(_source('good.example.com', searchUrl: ' '));
      expect(noUrl.ok, isFalse);
      expect(noUrl.message, contains('没有搜索地址'));
      expect(http.fetches['https://good.example.com'], isNull);
      final good = await service.checkSource(_source('good.example.com'));
      expect(good.ok, isTrue);
      expect(good.count, 2);
    });
  });

  group('diagnostic ring', () {
    test('capped at 50, ids monotonic, list unmodifiable', () async {
      final service = SourceService(http: _RoutingHttp({}));
      final source = _source('a.example.com');
      for (var i = 0; i < 55; i++) {
        await service.exploreCategories(source);
      }
      expect(service.diagnostics, hasLength(50));
      expect(service.diagnostics.first.requestId, 6);
      expect(service.lastDiagnostic?.requestId, 55);
      final ids = service.diagnostics.map((d) => d.requestId).toList();
      expect(ids, List.generate(50, (i) => i + 6));
      expect(() => service.diagnostics.add(service.lastDiagnostic!),
          throwsUnsupportedError);
    });

    test('a throwing diagnostic sink does not break the request',
        () async {
      final service = SourceService(
          http: _RoutingHttp({}),
          onDiagnostic: (_) => throw StateError('sink broken'));
      final books = await service.explore(
          _source('a.example.com'), 'https://a.example.com/explore');
      expect(books, hasLength(2));
      expect(service.lastDiagnostic?.outcome, 'ok');
    });
  });
}
