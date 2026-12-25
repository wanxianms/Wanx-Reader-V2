// [book-source] HTTP layer: dio + per-source headers/cookies, GBK decode,
// per-host rate limiting, retry with backoff.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:fast_gbk/fast_gbk.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../engine/analyze_url.dart';
import '../models/book_source.dart';

class SourceResponse {
  final int status;
  final String finalUrl, bodyText;
  final Uint8List bytes;
  const SourceResponse(this.status, this.finalUrl, this.bodyText, this.bytes);
}

/// Classified failure kinds so callers/UI can tell a TLS certificate
/// problem apart from a handshake reset, a login wall (401), an
/// anti-bot refusal (403), rate limiting (429) or a server error
/// (5xx) instead of showing one generic "request failed".
enum SourceHttpErrorKind {
  tlsCertificate,
  tlsHandshake,
  socket,
  timeout,
  budgetExhausted,
  unauthorized,
  forbidden,
  rateLimited,
  clientError,
  serverError,
  network,
  unknown,
}

class SourceHttpException implements Exception {
  final SourceHttpErrorKind kind;
  final String message;
  final int? statusCode;
  final Object? cause;
  const SourceHttpException(this.kind, this.message,
      {this.statusCode, this.cause});

  @override
  String toString() => message;
}

class SourceHttp {
  final Dio _dio;
  Dio? _fallbackDio;
  final Duration minInterval;
  final Map<String, DateTime> _lastByHost = {};
  final Map<String, Future<void>> _throttleChains = {};
  /// Cookie jars keyed by '<bookSourceUrl>\n<host>': cookies are
  /// per-source state (Legado model), never shared across sources
  /// that happen to hit the same host.
  final Map<String, Map<String, String>> _cookiesBySourceHost = {};

  static String _jarKey(String sourceUrl, String host) =>
      '$sourceUrl\n$host';

  /// Headers produced by evaluating a source's script `header`
  /// (<js>/@js), keyed by bookSourceUrl. SourceService fills this in
  /// before fetching; java.ajax fetches share the same instance.
  final Map<String, Map<String, String>> dynamicHeaders = {};

  /// Optional headless-WebView fetch (wired in book_source_scope):
  /// returns page HTML for URLs flagged webView in their options, and
  /// as a fallback when a plain request gets an anti-bot stub page.
  /// Cookies the WebView collects are synced back into the jar there.
  Future<String?> Function(
          String url, Map<String, String> headers, String sourceUrl)?
      webViewFetch;

  /// Jar keys whose cookies came from an in-app WebView login; those
  /// are sent even when that source's cookie jar toggle is off.
  final Set<String> _loginJars = {};
  Future<void>? _cookiesLoading;

  static const _cookiesPrefsKey = 'book_source_cookies';

  Future<void> _ensureCookiesLoaded() {
    return _cookiesLoading ??= () async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(_cookiesPrefsKey);
        if (raw == null || raw.isEmpty) return;
        final decoded = jsonDecode(raw);
        if (decoded is! Map) return;
        // Only the per-source format (v2) is loaded. The old
        // shared-by-host jars are dropped on purpose: they mixed
        // cookies across sources and could keep a poisoned cookie
        // alive across restarts. Login cookies are re-collected on
        // next login.
        if (decoded['v'] != 2) {
          await prefs.remove(_cookiesPrefsKey);
          return;
        }
        final cookies = decoded['cookies'];
        if (cookies is Map) {
          cookies.forEach((key, jar) {
            if (jar is Map) {
              _cookiesBySourceHost.putIfAbsent('$key', () => {}).addAll(
                  jar.map((k, v) => MapEntry('$k', '${v ?? ''}')));
            }
          });
        }
        final loginJars = decoded['loginJars'];
        if (loginJars is List) {
          _loginJars.addAll(loginJars.map((e) => '$e'));
        }
      } catch (_) {}
    }();
  }

  void _persistCookies() {
    () async {
      try {
        await _ensureCookiesLoaded();
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
            _cookiesPrefsKey,
            jsonEncode({
              'v': 2,
              'cookies': _cookiesBySourceHost,
              'loginJars': _loginJars.toList(),
            }));
      } catch (_) {}
    }();
  }

  SourceHttp({Dio? dio, this.minInterval = const Duration(milliseconds: 300)})
      : _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 15),
              sendTimeout: const Duration(seconds: 15),
              receiveTimeout: const Duration(seconds: 20),
              followRedirects: true,
              maxRedirects: 5,
              responseType: ResponseType.bytes,
              validateStatus: (s) => s != null && s < 500,
            ));

  static const defaultUa =
      'Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/124.0 Mobile Safari/537.36';

  /// Status-code classification: null for 1xx/2xx/3xx (not an error
  /// here; redirects are followed by dio).
  static SourceHttpErrorKind? classifyStatus(int status) {
    if (status == 401) return SourceHttpErrorKind.unauthorized;
    if (status == 403) return SourceHttpErrorKind.forbidden;
    if (status == 429) return SourceHttpErrorKind.rateLimited;
    if (status >= 500) return SourceHttpErrorKind.serverError;
    if (status >= 400) return SourceHttpErrorKind.clientError;
    return null;
  }

  /// Human-readable, status-specific message (401/403/429/5xx get
  /// distinct wording instead of a generic failure).
  static String statusMessage(int status, String sourceName) {
    final name = sourceName.isEmpty ? '' : '($sourceName)';
    return switch (classifyStatus(status)) {
      SourceHttpErrorKind.unauthorized =>
        'HTTP 401 未授权$name，可能需要登录或登录已失效',
      SourceHttpErrorKind.forbidden =>
        'HTTP 403 访问被拒绝$name，可能是反爬拦截或需要登录/验证',
      SourceHttpErrorKind.rateLimited =>
        'HTTP 429 请求过于频繁$name，已被限流，请稍后再试',
      SourceHttpErrorKind.serverError =>
        'HTTP $status 服务器错误$name，源站暂时不可用，请稍后再试',
      SourceHttpErrorKind.clientError => 'HTTP $status 请求错误$name',
      _ => 'HTTP $status$name',
    };
  }

  /// 401/403/429 will not fix themselves by resending the identical
  /// request, so they are never blindly retried. The WebView
  /// anti-bot fallback still runs first where it did before
  /// (see [_looksBlocked]); only the plain-HTTP retry is skipped.
  static bool isNonRetryableStatus(int status) =>
      status == 401 || status == 403 || status == 429;

  /// Certificate verification failure (untrusted/expired/hostname
  /// mismatch). Distinct from a handshake reset: retrying the same
  /// stack cannot fix it and verification is never bypassed.
  static bool _isCertificateError(Object e) {
    final msg = '$e'.toLowerCase();
    return msg.contains('certificate_verify_failed') ||
        msg.contains('certificate verify failed') ||
        msg.contains('bad certificate') ||
        msg.contains('certificateexception') ||
        msg.contains('unable to get local issuer certificate') ||
        msg.contains('self signed certificate') ||
        msg.contains('self-signed certificate') ||
        msg.contains('certificate has expired') ||
        msg.contains('hostname mismatch');
  }

  /// TLS handshake failure/reset (not a certificate verdict).
  static bool _isTlsHandshakeError(Object e) {
    if (_isCertificateError(e)) return false;
    final msg = '$e';
    return msg.contains('HandshakeException') ||
        msg.contains('TlsException') ||
        msg.contains('Connection terminated during handshake');
  }

  static bool _isSocketError(Object e) {
    final msg = '$e';
    return msg.contains('SocketException') ||
        msg.contains('Connection terminated') ||
        msg.contains('Connection reset') ||
        msg.contains('Connection refused') ||
        msg.contains('Failed host lookup');
  }

  /// Legado concurrentRate: "100" = one request per 100ms,
  /// "30/5000" = 30 requests per 5000ms. Returns the minimum
  /// start interval, never below the built-in [minInterval].
  Duration _intervalFor(BookSource? source) {
    final rate = source?.concurrentRate.trim() ?? '';
    if (rate.isEmpty) return minInterval;
    final parts = rate.split('/');
    final n = int.tryParse(parts.first.trim());
    if (n == null || n <= 0) return minInterval;
    final ms = parts.length > 1
        ? (int.tryParse(parts[1].trim()) ?? 0) ~/ n
        : n;
    final interval = Duration(milliseconds: ms);
    return interval > minInterval ? interval : minInterval;
  }

  /// Per-host start throttling, chained so concurrent downloads
  /// stagger request starts by [minInterval] while still overlapping.
  Future<void> _throttle(String url, [BookSource? source]) {
    final host = Uri.tryParse(url)?.host ?? '';
    final interval = _intervalFor(source);
    final prev = _throttleChains[host] ?? Future<void>.value();
    final run = prev.then((_) async {
      final last = _lastByHost[host];
      if (last != null) {
        final wait = interval - DateTime.now().difference(last);
        if (wait > Duration.zero) await Future.delayed(wait);
      }
      _lastByHost[host] = DateTime.now();
    });
    _throttleChains[host] = run.catchError((_) {});
    return run;
  }

  /// Fetch [target] for [source].
  ///
  /// [retries] keeps its legacy meaning/default (3). [maxRetries],
  /// when given, overrides it. [totalBudget], when given, is a hard
  /// wall-clock budget for the whole call: throttling, every attempt,
  /// retry backoff and the WebView fallback all have to fit inside
  /// it; when omitted the legacy unbounded behaviour is unchanged.
  /// [scene] is an optional caller label (e.g. search/detail/content)
  /// only used to make budget/status errors identifiable.
  Future<SourceResponse> fetch(
    BookSource source,
    AnalyzedUrl target, {
    CancelToken? cancelToken,
    int retries = 3,
    int? maxRetries,
    Duration? totalBudget,
    String? scene,
  }) async {
    final effectiveRetries = (maxRetries ?? retries) < 0
        ? 0
        : (maxRetries ?? retries);
    final startedAt = DateTime.now();
    final deadline =
        totalBudget == null ? null : startedAt.add(totalBudget);
    Duration? remaining() =>
        deadline?.difference(DateTime.now());
    bool budgetLeft([Duration need = Duration.zero]) {
      final left = remaining();
      return left == null || left > need;
    }

    String sceneTag() =>
        (scene == null || scene.isEmpty) ? '' : '[$scene] ';
    SourceHttpException budgetError(Object? last) =>
        SourceHttpException(
          SourceHttpErrorKind.budgetExhausted,
          '${sceneTag()}请求超时预算已耗尽(${source.bookSourceName})，'
          '总预算 ${totalBudget?.inMilliseconds}ms'
          '${last == null ? '' : '，上次错误: $last'}',
          cause: last,
        );
    if (!budgetLeft()) throw budgetError(null);
    await _ensureCookiesLoaded();
    final referer = source.bookSourceUrl.startsWith('http')
        ? source.bookSourceUrl
        : (Uri.tryParse(target.url) != null
            ? '${Uri.parse(target.url).scheme}://${Uri.parse(target.url).host}/'
            : '');
    final headers = <String, String>{
      'User-Agent': defaultUa,
      'Accept': 'text/html,application/xhtml+xml,application/json,'
          'text/plain,*/*;q=0.8',
      'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
      'Connection': 'keep-alive',
      'Accept-Encoding': 'gzip',
      'Upgrade-Insecure-Requests': '1',
      'Sec-Fetch-Dest': 'document',
      'Sec-Fetch-Mode': 'navigate',
      'Sec-Fetch-Site': 'same-origin',
      'Sec-Fetch-User': '?1',
      if (referer.isNotEmpty) 'Referer': referer,
      ...source.headerMap,
      ...?dynamicHeaders[source.bookSourceUrl],
      ...target.headers,
    };
    final host = Uri.tryParse(target.url)?.host ?? '';
    final jarKey = _jarKey(source.bookSourceUrl, host);
    // Respect the source's cookie-jar toggle: persisted cookies are
    // sent only when the jar is on or they came from that source's
    // own login. Cookies set during this fetch chain (anti-bot stub
    // -> retry) are tracked separately below and always echoed back
    // within the chain, but never persisted when the jar is off.
    final jarAllowed =
        source.enabledCookieJar || _loginJars.contains(jarKey);
    final chainCookies = <String, String>{};
    void applyCookieHeader() {
      final merged = <String, String>{
        if (jarAllowed) ...?_cookiesBySourceHost[jarKey],
        ...chainCookies,
      };
      if (merged.isNotEmpty) {
        headers['Cookie'] =
            merged.entries.map((e) => '${e.key}=${e.value}').join('; ');
      }
    }

    applyCookieHeader();
    Object? lastError;
    int? lastStatus;
    var triedWebView = false;
    var tlsFailed = false;
    var budgetHit = false;

    // WebView fallback, bounded by whatever budget remains. The
    // trigger conditions at the call sites are the legacy ones;
    // this only stops it from overrunning an explicit deadline.
    Future<String?> webViewWithinBudget() async {
      if (!budgetLeft()) return null;
      return _webViewBody(target.url, headers, source.bookSourceUrl,
          maxWait: remaining());
    }

    // Sleep for a retry only if the sleep itself fits the budget
    // with time left to actually issue the next attempt.
    Future<bool> backoffWithinBudget(Duration delay) async {
      if (!budgetLeft(delay)) return false;
      await Future.delayed(delay);
      return budgetLeft();
    }

    for (var attempt = 0; attempt <= effectiveRetries; attempt++) {
      if (!budgetLeft()) {
        budgetHit = true;
        break;
      }
      try {
        final leftBeforeThrottle = remaining();
        if (leftBeforeThrottle == null) {
          await _throttle(target.url, source);
        } else {
          await _throttle(target.url, source)
              .timeout(leftBeforeThrottle);
        }
        if (!budgetLeft()) {
          budgetHit = true;
          break;
        }
        // Handshake/socket failures switch to the fallback client
        // immediately instead of burning retries on the same stack.
        final useFallback = attempt >= 2 || tlsFailed;
        final left = remaining();
        // Cap per-attempt I/O by the remaining budget, but never
        // extend it past the client's legacy timeouts; null (no
        // budget) keeps those legacy timeouts untouched.
        Duration? capped(Duration legacy) =>
            left == null ? null : (left < legacy ? left : legacy);
        final request = (useFallback ? _getFallbackDio() : _dio)
            .request<List<int>>(
          target.url,
          data: target.body,
          cancelToken: cancelToken,
          options: Options(
              method: target.method,
              sendTimeout: capped(Duration(seconds: useFallback ? 20 : 15)),
              receiveTimeout:
                  capped(Duration(seconds: useFallback ? 30 : 20)),
              headers: useFallback
                  ? {...headers, 'Connection': 'close'}
                  : headers),
        );
        // Options cannot cap the connect phase, so bound the whole
        // in-flight request by the deadline when one is set.
        final resp = left == null ? await request : await request.timeout(left);
        final bytes = Uint8List.fromList(resp.data ?? []);
        _saveCookies(source, host, resp.headers['set-cookie'],
            chainCookies);
        final status = resp.statusCode ?? 0;
        lastStatus = status;
        final body = _decode(bytes, target.charset, resp.headers);
        if ((target.webView || _looksBlocked(status, body)) &&
            !triedWebView) {
          triedWebView = true;
          final html = await webViewWithinBudget();
          if (html != null && html.length > body.length) {
            return SourceResponse(
                200, resp.realUri.toString(), html,
                Uint8List.fromList(utf8.encode(html)));
          }
          // Anti-bot stub (e.g. a 200 verify page) that just set
          // cookies: one retry echoing them can pass, as before.
          // 401/403/429 are excluded: resending the identical
          // request does not fix auth/refusal/rate-limit, so the
          // classified response is returned to the caller instead
          // (the WebView fallback above already had its chance).
          if (!target.webView &&
              attempt < effectiveRetries &&
              !isNonRetryableStatus(status) &&
              _looksBlocked(status, body)) {
            applyCookieHeader();
            if (await backoffWithinBudget(
                Duration(milliseconds: 800 * (attempt + 1)))) {
              continue;
            }
            // No budget for the cookie retry: fall through and
            // return this response rather than throwing.
          }
        }
        return SourceResponse(status, resp.realUri.toString(), body, bytes);
      } catch (e) {
        if (e is DioException && CancelToken.isCancel(e)) rethrow;
        if (e is TimeoutException && deadline != null) {
          // Throttle wait or in-flight request ran past deadline.
          lastError = e;
          budgetHit = true;
          break;
        }
        lastError = e;
        final errStatus =
            e is DioException ? e.response?.statusCode : null;
        if (errStatus != null) lastStatus = errStatus;
        // A 5xx/anti-bot error response may still set cookies the
        // retry (or WebView) needs; keep them in the chain jar.
        if (e is DioException && e.response != null) {
          _saveCookies(source, host,
              e.response!.headers['set-cookie'], chainCookies);
          applyCookieHeader();
        }

        if (_isCertificateError(e)) {
          // Certificate verdict, not a transient reset: no plain
          // retry and no verification bypass. One WebView attempt
          // (browser trust store) as the legacy last resort, then
          // a distinctly classified TLS error.
          if (!triedWebView) {
            triedWebView = true;
            final html = await webViewWithinBudget();
            if (html != null && html.trim().isNotEmpty) {
              return SourceResponse(200, target.url, html,
                  Uint8List.fromList(utf8.encode(html)));
            }
          }
          throw SourceHttpException(
            SourceHttpErrorKind.tlsCertificate,
            '${sceneTag()}TLS证书校验失败(${source.bookSourceName})，'
            '证书不受信任、已过期或与域名不匹配，已拒绝连接',
            cause: e,
          );
        }

        if (errStatus != null && isNonRetryableStatus(errStatus)) {
          // 401/403/429 via the exception path (validateStatus):
          // same rule as the response path — WebView fallback if
          // this looks blocked / was requested, never a blind
          // identical retry, then surface the classified status.
          // errStatus only comes from a DioException response.
          final errResp = (e as DioException).response;
          final errBytes = errResp?.data is List<int>
              ? Uint8List.fromList(errResp!.data as List<int>)
              : Uint8List(0);
          final errBody = errBytes.isEmpty
              ? ''
              : _decode(errBytes, target.charset, errResp!.headers);
          if ((target.webView || _looksBlocked(errStatus, errBody)) &&
              !triedWebView) {
            triedWebView = true;
            final html = await webViewWithinBudget();
            if (html != null && html.length > errBody.length) {
              return SourceResponse(200, target.url, html,
                  Uint8List.fromList(utf8.encode(html)));
            }
          }
          if (errBytes.isNotEmpty) {
            return SourceResponse(
                errStatus, target.url, errBody, errBytes);
          }
          throw SourceHttpException(
            classifyStatus(errStatus) ?? SourceHttpErrorKind.unknown,
            '${sceneTag()}${statusMessage(errStatus, source.bookSourceName)}',
            statusCode: errStatus,
            cause: e,
          );
        }

        if (_isTlsHandshakeError(e) || _isSocketError(e)) {
          tlsFailed = true;
        }
        if (!budgetLeft()) {
          // Deadline passed during this attempt (incl. a dio
          // timeout capped by the remaining budget).
          budgetHit = true;
          break;
        }
        if (attempt < effectiveRetries) {
          if (!await backoffWithinBudget(
              Duration(milliseconds: 600 * (1 << attempt)))) {
            budgetHit = true;
            break;
          }
        } else if (!triedWebView) {
          // Plain HTTP stack cannot reach this host at all (TLS
          // reset etc.): last resort is the browser stack, which
          // often succeeds where dio cannot handshake.
          triedWebView = true;
          final html = await webViewWithinBudget();
          if (html != null && html.trim().isNotEmpty) {
            return SourceResponse(200, target.url, html,
                Uint8List.fromList(utf8.encode(html)));
          }
        }
      }
    }
    if (budgetHit) throw budgetError(lastError);
    final err = lastError;
    if (err != null && _isCertificateError(err)) {
      throw SourceHttpException(
        SourceHttpErrorKind.tlsCertificate,
        '${sceneTag()}TLS证书校验失败(${source.bookSourceName})，'
        '证书不受信任、已过期或与域名不匹配，已拒绝连接',
        cause: err,
      );
    }
    if (err != null && _isTlsHandshakeError(err)) {
      throw SourceHttpException(
        SourceHttpErrorKind.tlsHandshake,
        '${sceneTag()}TLS握手失败(${source.bookSourceName})，'
        '握手被中断或被源站重置，请重试',
        cause: err,
      );
    }
    if (err != null && _isSocketError(err)) {
      throw SourceHttpException(
        SourceHttpErrorKind.socket,
        '${sceneTag()}网络连接失败(${source.bookSourceName})，'
        '无法连接源站（DNS/连接被重置或拒绝）',
        cause: err,
      );
    }
    if (lastStatus != null && lastStatus >= 500) {
      throw SourceHttpException(
        SourceHttpErrorKind.serverError,
        '${sceneTag()}${statusMessage(lastStatus, source.bookSourceName)}',
        statusCode: lastStatus,
        cause: err,
      );
    }
    if (err is DioException &&
        (err.type == DioExceptionType.connectionTimeout ||
            err.type == DioExceptionType.sendTimeout ||
            err.type == DioExceptionType.receiveTimeout)) {
      throw SourceHttpException(
        SourceHttpErrorKind.timeout,
        '${sceneTag()}请求超时(${source.bookSourceName}): $err',
        cause: err,
      );
    }
    throw SourceHttpException(
      SourceHttpErrorKind.unknown,
      '${sceneTag()}请求失败(${source.bookSourceName}): $lastError',
      statusCode: lastStatus,
      cause: err,
    );
  }

  Dio _getFallbackDio() {
    return _fallbackDio ??= Dio(BaseOptions(
      connectTimeout: const Duration(seconds: 20),
      sendTimeout: const Duration(seconds: 20),
      receiveTimeout: const Duration(seconds: 30),
      followRedirects: true,
      maxRedirects: 5,
      responseType: ResponseType.bytes,
      validateStatus: (s) => s != null && s < 500,
    ))
      ..httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          final client = HttpClient();
          client.userAgent = defaultUa;
          client.connectionTimeout = const Duration(seconds: 20);
          // No badCertificateCallback: certificate verification is
          // never bypassed, on this fallback path either. This
          // client only differs by fresh connections
          // (Connection: close) for handshake/socket resets; a
          // certificate failure is classified and reported as-is.
          return client;
        },
      );
  }

  /// Cookie header string for [url]'s host in [sourceUrl]'s jar
  /// ('' when none). For the JS cookie.getCookie bridge.
  String cookieString(String url, {String sourceUrl = ''}) {
    final host = Uri.tryParse(url)?.host ?? url;
    final jar = _cookiesBySourceHost[_jarKey(sourceUrl, host)];
    if (jar == null || jar.isEmpty) return '';
    return jar.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// Snapshot of [sourceUrl]'s jars as host -> cookie header string.
  /// Only that source's cookies are exposed to its scripts.
  Map<String, String> allCookieStrings({String sourceUrl = ''}) {
    final prefix = '$sourceUrl\n';
    return {
      for (final key in _cookiesBySourceHost.keys)
        if (key.startsWith(prefix) &&
            cookieString(key.substring(prefix.length),
                    sourceUrl: sourceUrl)
                .isNotEmpty)
          key.substring(prefix.length): cookieString(
              key.substring(prefix.length),
              sourceUrl: sourceUrl),
    };
  }

  /// Replace [url]'s host jar in [sourceUrl]'s scope from a
  /// "a=b; c=d" string (JS setCookie, or WebView login sync with
  /// [fromLogin]).
  void setCookieString(String url, String cookie,
      {bool fromLogin = false, String sourceUrl = ''}) {
    final host = Uri.tryParse(url)?.host ?? url;
    if (host.isEmpty) return;
    final key = _jarKey(sourceUrl, host);
    final jar = <String, String>{};
    for (final part in cookie.split(';')) {
      final pair = part.split('=');
      if (pair.length >= 2 && pair[0].trim().isNotEmpty) {
        final value = pair.sublist(1).join('=').trim();
        if (value.isNotEmpty) jar[pair[0].trim()] = value;
      }
    }
    if (jar.isEmpty) {
      _cookiesBySourceHost.remove(key);
      if (fromLogin) _loginJars.remove(key);
    } else {
      _cookiesBySourceHost[key] = jar;
      if (fromLogin) _loginJars.add(key);
    }
    _persistCookies();
  }

  void removeCookies(String url, {String sourceUrl = ''}) {
    final host = Uri.tryParse(url)?.host ?? url;
    final key = _jarKey(sourceUrl, host);
    _cookiesBySourceHost.remove(key);
    _loginJars.remove(key);
    _persistCookies();
  }

  /// Merge Set-Cookie headers into the chain jar and, when the
  /// source's cookie jar is enabled (or this is a login jar), into
  /// the persisted per-source jar. Deletion semantics are honoured:
  /// empty value, Max-Age<=0 or a past Expires removes the cookie
  /// instead of keeping it forever.
  void _saveCookies(BookSource source, String host,
      List<String>? setCookies, Map<String, String> chainCookies) {
    if (setCookies == null) return;
    final key = _jarKey(source.bookSourceUrl, host);
    final persist = source.enabledCookieJar || _loginJars.contains(key);
    final jar = persist
        ? _cookiesBySourceHost.putIfAbsent(key, () => {})
        : null;
    var changed = false;
    for (final c in setCookies) {
      final parts = c.split(';');
      final pair = parts.first.split('=');
      if (pair.length < 2) continue;
      final name = pair[0].trim();
      if (name.isEmpty) continue;
      final value = pair.sublist(1).join('=').trim();
      var delete = value.isEmpty;
      for (final attr in parts.skip(1)) {
        final kv = attr.split('=');
        final attrName = kv.first.trim().toLowerCase();
        final attrValue =
            kv.length > 1 ? kv.sublist(1).join('=').trim() : '';
        if (attrName == 'max-age' &&
            (int.tryParse(attrValue) ?? 1) <= 0) {
          delete = true;
        } else if (attrName == 'expires') {
          try {
            if (HttpDate.parse(attrValue).isBefore(DateTime.now())) {
              delete = true;
            }
          } catch (_) {}
        }
      }
      if (delete) {
        chainCookies.remove(name);
        if (jar?.remove(name) != null) changed = true;
      } else {
        chainCookies[name] = value;
        if (jar != null && jar[name] != value) {
          jar[name] = value;
          changed = true;
        }
      }
    }
    if (jar != null && jar.isEmpty) {
      _cookiesBySourceHost.remove(key);
      changed = true;
    }
    if (changed) _persistCookies();
  }

  /// Anti-bot stub: tiny body, or a verify/captcha interstitial.
  static bool _looksBlocked(int status, String body) {
    if (status == 403 || status == 429 || status == 503) return true;
    final t = body.trim();
    if (t.length >= 2000) return false;
    final lower = t.toLowerCase();
    const marks = [
      'captcha', 'cloudflare', 'just a moment', 'verify you are human',
      '访问频繁', '请完成验证', '安全验证', '人机验证', '滑动验证',
      '访问被拒绝', '请求过于频繁', '403 forbidden', 'access denied',
    ];
    if (marks.any(lower.contains)) return true;
    // Very short non-JSON HTML with no book-ish markup is usually a
    // redirect/verify stub (observed 150/209-byte responses).
    return t.length < 300 &&
        !t.startsWith('{') &&
        !t.startsWith('[') &&
        !lower.contains('<a ');
  }

  Future<String?> _webViewBody(
      String url, Map<String, String> headers, String sourceUrl,
      {Duration? maxWait}) async {
    final fetch = webViewFetch;
    if (fetch == null) return null;
    // Legacy cap is 25s; an explicit total budget can only shrink it.
    var cap = const Duration(seconds: 25);
    if (maxWait != null) {
      if (maxWait <= Duration.zero) return null;
      if (maxWait < cap) cap = maxWait;
    }
    try {
      final html = await fetch(url, headers, sourceUrl).timeout(cap);
      return (html == null || html.trim().isEmpty) ? null : html;
    } catch (_) {
      return null;
    }
  }

  static bool _isGb(String cs) =>
      cs.contains('gbk') || cs.contains('gb2312') || cs.contains('gb18030');

  /// Decode by BOM -> explicit charset option -> Content-Type charset
  /// -> <meta charset> -> heuristic. Servers often omit charset or
  /// lie (GBK page labelled utf-8); strict UTF-8 failure falls back
  /// to GBK instead of producing replacement-char mojibake.
  String _decode(Uint8List bytes, String charset, Headers headers) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF) {
      return utf8.decode(bytes.sublist(3), allowMalformed: true);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      return _decodeUtf16(bytes, littleEndian: true);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      return _decodeUtf16(bytes, littleEndian: false);
    }
    var cs = charset.toLowerCase().trim();
    final explicit = cs.isNotEmpty && cs != 'utf-8' && cs != 'utf8';
    if (!explicit) {
      final ct = headers.value('content-type') ?? '';
      final m = RegExp(r'charset=["\x27]?([\w-]+)', caseSensitive: false)
          .firstMatch(ct);
      if (m != null) cs = m.group(1)!.toLowerCase();
    }
    if (_isGb(cs) && explicit) return gbk.decode(bytes);
    // Meta charset (first 4KB is ASCII-safe to scan as latin1).
    String? meta;
    final head = latin1.decode(
        bytes.sublist(0, bytes.length < 4096 ? bytes.length : 4096),
        allowInvalid: true);
    final mm = RegExp(r'charset=["\x27]?([\w-]+)', caseSensitive: false)
        .firstMatch(head);
    if (mm != null) meta = mm.group(1)!.toLowerCase();
    if (meta != null && _isGb(meta) && !_isGb(cs)) {
      // Meta says GBK but header/default says utf-8: trust strict
      // UTF-8 only when it actually parses.
      try {
        return utf8.decode(bytes);
      } catch (_) {
        return gbk.decode(bytes);
      }
    }
    if (_isGb(cs) || (meta != null && _isGb(meta))) {
      return gbk.decode(bytes);
    }
    try {
      return utf8.decode(bytes);
    } catch (_) {
      // Not valid UTF-8: GBK/GB2312 page without a usable charset.
      final asGbk = gbk.decode(bytes);
      final asUtf8 = utf8.decode(bytes, allowMalformed: true);
      return _cjkScore(asGbk) >= _cjkScore(asUtf8) ? asGbk : asUtf8;
    }
  }

  static int _cjkScore(String s) {
    var score = 0;
    for (final r in s.runes) {
      if (r >= 0x4E00 && r <= 0x9FFF) {
        score += 2;
      } else if (r == 0xFFFD) {
        score -= 10;
      } else if (r >= 0xE000 && r <= 0xF8FF) {
        score -= 3;
      }
    }
    return score;
  }

  static String _decodeUtf16(Uint8List bytes, {required bool littleEndian}) {
    final units = <int>[];
    for (var i = 2; i + 1 < bytes.length; i += 2) {
      units.add(littleEndian
          ? bytes[i] | (bytes[i + 1] << 8)
          : (bytes[i] << 8) | bytes[i + 1]);
    }
    return String.fromCharCodes(units);
  }

  Future<Uint8List> fetchBytes(String url,
      {Map<String, String>? headers}) async {
    await _throttle(url);
    final resp = await _dio.get<List<int>>(url,
        options: Options(headers: {'User-Agent': defaultUa, ...?headers}));
    return Uint8List.fromList(resp.data ?? []);
  }
}
