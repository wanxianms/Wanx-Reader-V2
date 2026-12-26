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
  notFound,
  rateLimited,
  challenge,
  loginRequired,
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

  /// Address that produced this verdict, when known. For a
  /// challenge/login verdict this is where the manual-verification
  /// WebView opens, so the user can pass the captcha on the exact
  /// page that demanded it instead of hunting for an entry point.
  final String? url;
  const SourceHttpException(this.kind, this.message,
      {this.statusCode, this.cause, this.url});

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

  /// Headless-WebView script fetch (wired in book_source_scope):
  /// loads [url] seeded with this source's cookies, then evaluates
  /// the script in page context (polling until it returns a
  /// non-empty string) and returns that string. Used for locked
  /// chapters whose full text only exists behind the site's own
  /// signed in-page API call: the page's security SDK signs the
  /// request, which a plain HTTP client cannot reproduce.
  Future<String?> Function(String url, Map<String, String> headers,
      String sourceUrl, String script)? webViewScriptFetch;

  /// Per-source negative cache for the locked-chapter full-text
  /// probe: when the signed in-page call still returns the locked
  /// fragment (logged in but no web-reading entitlement) or the
  /// page SDK never becomes ready, do not repeat the slow WebView
  /// probe for every remaining chapter of the book. Cleared when
  /// the user refreshes login state.
  final Map<String, DateTime> _readerFullNegativeUntil = {};

  void clearReaderFullNegativeCache(String sourceUrl) {
    _readerFullNegativeUntil.remove(sourceUrl);
  }

  /// Jar keys whose cookies came from an in-app WebView login; those
  /// are sent even when that source's cookie jar toggle is off.
  final Set<String> _loginJars = {};
  Future<void>? _cookiesLoading;
  bool _cookiesLoaded = false;
  Future<void> _persistChain = Future<void>.value();

  static const _cookiesPrefsKey = 'book_source_cookies';

  /// Load persisted per-source cookie jars from disk. Every path
  /// that reads or seeds cookies (login page, headless WebView,
  /// JS cookie bridge) must await this first: the synchronous
  /// readers below only see the in-memory jars, which are empty
  /// right after an app restart. Seeding a login page from the
  /// empty in-memory jar and then syncing the site's anonymous
  /// cookies back used to overwrite the saved login session.
  Future<void> ensureCookiesLoaded() {
    return _cookiesLoading ??= () async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(_cookiesPrefsKey);
        if (raw == null || raw.isEmpty) {
          _cookiesLoaded = true;
          return;
        }
        final decoded = jsonDecode(raw);
        if (decoded is! Map) {
          _cookiesLoaded = true;
          return;
        }
        // Only the per-source format (v2) is loaded. The old
        // shared-by-host jars are dropped on purpose: they mixed
        // cookies across sources and could keep a poisoned cookie
        // alive across restarts. Login cookies are re-collected on
        // next login.
        if (decoded['v'] != 2) {
          await prefs.remove(_cookiesPrefsKey);
          _cookiesLoaded = true;
          return;
        }
        final cookies = decoded['cookies'];
        if (cookies is Map) {
          cookies.forEach((key, jar) {
            if ('$key'.startsWith('\n')) return;
            if (jar is Map) {
              // In-memory values win: a cookie set before the load
              // finished is newer than the disk copy.
              final target =
                  _cookiesBySourceHost.putIfAbsent('$key', () => {});
              jar.forEach((k, v) {
                target.putIfAbsent('$k', () => '${v ?? ''}');
              });
            }
          });
        }
        final loginJars = decoded['loginJars'];
        if (loginJars is List) {
          _loginJars.addAll(loginJars.map((e) => '$e'));
        }
        _cookiesLoaded = true;
      } catch (_) {
        // Allow the next caller to retry instead of caching the
        // failure (and an empty jar) for the whole session.
        _cookiesLoading = null;
      }
    }();
  }

  Future<void> _ensureCookiesLoaded() => ensureCookiesLoaded();

  /// Persist jars, serialised so overlapping writes cannot land
  /// out of order. Never writes before the disk copy has loaded:
  /// writing the still-empty in-memory jar would erase the saved
  /// login session. Await [flushCookies] when the caller needs
  /// the session on disk before returning (login sync).
  Future<void> _persistCookies() {
    _persistChain = _persistChain.then((_) async {
      try {
        await ensureCookiesLoaded();
        if (!_cookiesLoaded) return;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
            _cookiesPrefsKey,
            jsonEncode({
              'v': 2,
              'cookies': {
                for (final e in _cookiesBySourceHost.entries)
                  e.key: Map<String, String>.of(e.value),
              },
              'loginJars': _loginJars.toList(),
            }));
      } catch (_) {}
    });
    return _persistChain;
  }

  /// Wait until every cookie write scheduled so far is on disk.
  Future<void> flushCookies() => _persistChain;

  SourceHttp({Dio? dio, this.minInterval = const Duration(milliseconds: 300)})
      : _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 8),
              sendTimeout: const Duration(seconds: 8),
              receiveTimeout: const Duration(seconds: 12),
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
    if (status == 404) return SourceHttpErrorKind.notFound;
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
      SourceHttpErrorKind.notFound =>
        'HTTP 404 页面不存在$name，链接可能已失效或源站已下线该内容',
      SourceHttpErrorKind.rateLimited =>
        'HTTP 429 请求过于频繁$name，已被限流，请稍后再试',
      SourceHttpErrorKind.serverError =>
        'HTTP $status 服务器错误$name，源站暂时不可用，请稍后再试',
      SourceHttpErrorKind.clientError => 'HTTP $status 请求错误$name',
      _ => 'HTTP $status$name',
    };
  }

  /// Whether a JSON body plausibly carries usable data (a non-empty
  /// list somewhere, or a success code), as opposed to an error
  /// envelope. Protects odd APIs that answer 4xx with real payloads.
  static bool jsonLooksUsable(String body) {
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

  /// Visible-text length: script/style blocks and tags removed, so
  /// a script-heavy interstitial padded to tens of KB still counts
  /// as the stub it is, while a real chapter/list page counts its
  /// actual text.
  static int _visibleTextLength(String lowerBody) {
    final noScript = lowerBody
        .replaceAll(
            RegExp(r'<script\b[^>]*>.*?</script>', dotAll: true), ' ')
        .replaceAll(
            RegExp(r'<style\b[^>]*>.*?</style>', dotAll: true), ' ');
    return noScript
        .replaceAll(RegExp(r'<[^>]+>'), ' ')
        .replaceAll(RegExp(r'&[a-z#0-9]+;'), ' ')
        .replaceAll(RegExp(r'\s+'), '')
        .length;
  }

  /// Classify a response body/status into an explicit failure, or
  /// null when the body may be handed to rule/JS parsing.
  ///
  /// This is wired into every [fetch] return path, so a 4xx/5xx
  /// error page, a captcha/challenge interstitial (however large)
  /// or a login page is never fed to scripts (java.ajax, bodyJs,
  /// list rules) as if it were content. Two deliberate escapes so
  /// working sources are not killed (404 excepted, see below):
  /// usable JSON passes at any other status, and a long,
  /// content-rich body (real chapter text or a
  /// real link list) passes despite an error status or a stray
  /// captcha/login word inside the text. A challenge/login verdict
  /// additionally requires interstitial signals (title, hard
  /// phrases, password form) beyond a bare keyword.
  static SourceHttpException? classifyResponse(
      int status, String body, String sourceName, {String? url}) {
    final t = body.trim();
    final name = sourceName.isEmpty ? '' : '($sourceName)';
    // 404 is final and unambiguous: no usable-JSON / content-rich
    // escape. A missing page must surface as an error on every
    // path (Dart fetch, java.ajax two-pass, bodyJs, list rules),
    // never as content that parses to an empty list. The explicit
    // webView-flagged probe is handled before classification in
    // fetch(), so this does not block that intended fetch.
    if (status == 404) {
      return SourceHttpException(
        SourceHttpErrorKind.notFound,
        statusMessage(404, sourceName),
        statusCode: 404,
      );
    }
    if (jsonLooksUsable(t)) return null;
    final lower = t.toLowerCase();
    // Anti-bot JS-probe stub: a near-empty page whose only job is
    // to run a probe script and set cookies (observed: 790-byte
    // body, no visible text, /probe.js + var buid). It is not
    // content; classifying it as challenge makes fetch() try the
    // WebView stack (which can run the probe) instead of handing
    // the stub to list rules that then match zero nodes.
    if (status < 400 &&
        t.length < 3000 &&
        (lower.contains('probe.js') || lower.contains('var buid')) &&
        _visibleTextLength(lower) < 20) {
      return SourceHttpException(
        SourceHttpErrorKind.challenge,
        '触发验证码/人机验证$name，请点「手动验证」完成验证后重试',
        url: url,
      );
    }
    bool has(List<String> marks) => marks.any(lower.contains);
    final title = RegExp(r'<title[^>]*>(.*?)</title>', dotAll: true)
            .firstMatch(lower)
            ?.group(1)
            ?.trim() ??
        '';
    const hardChallenge = [
      'just a moment', 'verify you are human', 'cf-chl',
      'challenge-platform', 'attention required', '请完成验证',
      '滑动验证', '人机验证', '请输入验证码', '验证码校验',
      'please complete the security check',
    ];
    const weakChallenge = [
      'captcha', '验证码', '安全验证', 'cloudflare', 'recaptcha',
      'hcaptcha', 'turnstile',
    ];
    final titleChallenge = hardChallenge.any(title.contains) ||
        title.contains('验证码') ||
        title.contains('安全验证') ||
        title.contains('captcha');
    final hasPassword = lower.contains('type="password"') ||
        lower.contains("type='password'") ||
        lower.contains('type=password');
    final titleLogin = title.contains('登录') ||
        title.contains('login') ||
        title.contains('sign in');
    const loginPhrases = [
      '请先登录', '请登录', '未登录', '登录已失效', 'login required',
      'please log in', 'please login',
    ];
    // Fast path: a success status with no interstitial signal at
    // all never pays for the visible-text scan (large chapters).
    if (status < 400 &&
        !titleChallenge &&
        !has(hardChallenge) &&
        !(hasPassword && titleLogin) &&
        !has(loginPhrases)) {
      return null;
    }
    final linkCount = '<a '.allMatches(lower).length;
    final visible = _visibleTextLength(lower);
    final contentRich =
        visible >= 2500 || (linkCount >= 10 && visible >= 800);
    if (titleChallenge && !contentRich ||
        has(hardChallenge) && (status >= 400 || !contentRich) ||
        status >= 400 && has(weakChallenge) && !contentRich) {
      return SourceHttpException(
        SourceHttpErrorKind.challenge,
        '触发验证码/人机验证$name'
        '${status >= 400 ? '（HTTP $status）' : ''}，'
        '请点「手动验证」完成验证后重试',
        statusCode: status >= 400 ? status : null,
        url: url,
      );
    }

    if (!contentRich &&
        ((hasPassword && titleLogin) ||
            (has(loginPhrases) && (status >= 400 || visible < 1500)))) {
      return SourceHttpException(
        SourceHttpErrorKind.loginRequired,
        '需要登录或登录已失效$name'
        '${status >= 400 ? '（HTTP $status）' : ''}，请先登录该书源后重试',
        statusCode: status >= 400 ? status : null,
        url: url,
      );
    }

    if (status < 400) return null;
    // Error status with a genuinely long/content-rich body (odd
    // gateways that label real pages 403): let parsing try it.
    if (contentRich) return null;
    final kind = status == 401
        ? SourceHttpErrorKind.loginRequired
        : classifyStatus(status) ?? SourceHttpErrorKind.clientError;
    return SourceHttpException(
      kind,
      status == 401
          ? '需要登录或登录已失效$name（HTTP 401），请先登录该书源后重试'
          : statusMessage(status, sourceName),
      statusCode: status,
    );
  }

  /// 401/403/404/429 will not fix themselves by resending the
  /// identical request, so they are never blindly retried (this
  /// covers both the response-path cookie retry and the
  /// exception path). The WebView anti-bot fallback still runs
  /// first where it did before (see [_looksBlocked]) — except
  /// for 404, which is final and is not re-fetched through a
  /// WebView either (explicit webView-flagged URLs excepted);
  /// the classified exception from [classifyResponse] reaches
  /// the caller instead of the body, so a 404 surfaces as an
  /// error, never as an empty result.
  static bool isNonRetryableStatus(int status) =>
      status == 401 || status == 403 || status == 404 || status == 429;

  /// Recognisable cancellation, matching what dio itself throws
  /// for a cancelled request (CancelToken.isCancel recognises it).
  static DioException cancelException(String url) => DioException(
        requestOptions: RequestOptions(path: url),
        type: DioExceptionType.cancel,
        error: '请求已取消',
      );

  /// Await [future], but exit promptly with a cancel
  /// [DioException] if [cancelToken] fires first. The underlying
  /// future is not aborted (a delayed timer / throttle chain
  /// simply finishes in the background); callers that must keep
  /// ordering for later work chain off the original future, not
  /// off this raced one (see [_throttle]).
  static Future<void> _awaitCancellable(
      Future<void> future, CancelToken? cancelToken, String url) async {
    if (cancelToken == null) {
      await future;
      return;
    }
    if (cancelToken.isCancelled) throw cancelException(url);
    final completed = await Future.any<bool>([
      future.then((_) => true),
      cancelToken.whenCancel.then((_) => false),
    ]);
    if (!completed || cancelToken.isCancelled) {
      throw cancelException(url);
    }
  }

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
  /// Waiting (for the chain or the interval) is cancellable: a
  /// cancelled waiter exits promptly and does not consume a slot
  /// ([_lastByHost] is only stamped when the request may start),
  /// while the chain tail still waits for [prev] so a cancelled
  /// waiter cannot let later same-host requests burst ahead of
  /// the request that was ahead of it.
  Future<void> _throttle(String url,
      [BookSource? source, CancelToken? cancelToken]) {
    final host = Uri.tryParse(url)?.host ?? '';
    final interval = _intervalFor(source);
    final prev = _throttleChains[host] ?? Future<void>.value();
    final run = () async {
      await _awaitCancellable(prev, cancelToken, url);
      final last = _lastByHost[host];
      if (last != null) {
        final wait = interval - DateTime.now().difference(last);
        if (wait > Duration.zero) {
          await _awaitCancellable(
              Future<void>.delayed(wait), cancelToken, url);
        }
      }
      if (cancelToken?.isCancelled ?? false) {
        throw cancelException(url);
      }
      _lastByHost[host] = DateTime.now();
    }();
    // Tail settles only after prev AND this waiter, so cancelling
    // this waiter (which settles [run] early) does not release
    // later same-host requests before prev has had its slot.
    _throttleChains[host] =
        prev.then((_) => run.catchError((_) {}));
    return run;
  }

  /// Fetch [target] for [source].
  ///
  /// [retries] / [maxRetries] explicitly set the retry count
  /// ([maxRetries] wins). When neither is given the legacy
  /// default of 3 is kept for plain calls (search/detail/download
  /// paths rely on it), except budgeted / explore calls
  /// ([totalBudget] given, or [scene] containing 'explore'),
  /// which default to 1 so retries cannot eat the whole budget.
  /// [totalBudget], when given, is a hard wall-clock budget for
  /// the whole call: throttling, every attempt, retry backoff
  /// and the WebView fallback all have to fit inside it; when
  /// omitted the legacy unbounded behaviour is unchanged.
  /// [allowErrorStatus] returns the response (even 404) instead
  /// of throwing the classified error, for JS list rules that
  /// ignore the fetched body and issue their own request from
  /// the category URL parameters (placeholder-host categories).
  /// [scene] is an optional caller label (e.g. search/detail/
  /// content/explore) used in budget/status errors and for the
  /// explore retry default above.
  Future<SourceResponse> fetch(
    BookSource source,
    AnalyzedUrl target, {
    CancelToken? cancelToken,
    int? retries,
    int? maxRetries,
    Duration? totalBudget,
    String? scene,
    bool allowErrorStatus = false,
  }) async {
    final budgetedOrExplore =
        totalBudget != null || (scene?.contains('explore') ?? false);
    final requestedRetries =
        maxRetries ?? retries ?? (budgetedOrExplore ? 1 : 3);
    final effectiveRetries = requestedRetries < 0 ? 0 : requestedRetries;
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
    // Cookie loading is inside the budget too: a stuck prefs read
    // must not eat the caller's whole deadline before attempt one.
    final cookieBudget = remaining();
    if (cookieBudget == null) {
      await _ensureCookiesLoaded();
    } else {
      try {
        await _ensureCookiesLoaded().timeout(cookieBudget);
      } on TimeoutException {
        throw budgetError(null);
      }
    }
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
    // Respect the source's cookie-jar toggle: persisted cookies are
    // sent only when the jar is on or they came from that source's
    // own login. Cookies set during this fetch chain (anti-bot stub
    // -> retry) are tracked separately below and always echoed back
    // within the chain, but never persisted when the jar is off.
    // Cookies saved for a parent domain (login on example.com,
    // API on api.example.com) are sent to subdomains too; when
    // the jar toggle is off only login jars contribute.
    final jarCookies = _jarLookup(source.bookSourceUrl, host,
        includeAll: source.enabledCookieJar);
    final chainCookies = <String, String>{};
    void applyCookieHeader() {
      final merged = <String, String>{
        ...jarCookies,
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
      if (cancelToken?.isCancelled ?? false) {
        throw cancelException(target.url);
      }
      if (!budgetLeft()) return null;
      final html = await _webViewBody(target.url, headers,
          source.bookSourceUrl,
          maxWait: remaining());
      // The WebView fetch itself takes no token; do not hand back
      // a rescued body for a call the caller already cancelled.
      if (cancelToken?.isCancelled ?? false) {
        throw cancelException(target.url);
      }
      return html;
    }

    // Sleep for a retry only if the sleep itself fits the budget
    // with time left to actually issue the next attempt. The
    // sleep is cancellable: cancelling throws a cancel
    // DioException instead of waiting out the backoff.
    Future<bool> backoffWithinBudget(Duration delay) async {
      if (cancelToken?.isCancelled ?? false) {
        throw cancelException(target.url);
      }
      if (!budgetLeft(delay)) return false;
      await _awaitCancellable(
          Future<void>.delayed(delay), cancelToken, target.url);
      return budgetLeft();
    }

    for (var attempt = 0; attempt <= effectiveRetries; attempt++) {
      if (cancelToken?.isCancelled ?? false) {
        throw cancelException(target.url);
      }
      if (!budgetLeft()) {
        budgetHit = true;
        break;
      }
      try {
        final leftBeforeThrottle = remaining();
        if (leftBeforeThrottle == null) {
          await _throttle(target.url, source, cancelToken);
        } else {
          await _throttle(target.url, source, cancelToken)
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
              sendTimeout: capped(const Duration(seconds: 8)),
              receiveTimeout: capped(const Duration(seconds: 12)),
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
        // 404 is final: no cookie retry (below), no plain retry
        // (the classified throw), and no WebView re-fetch either —
        // re-requesting a missing page through a browser only
        // disguises it. The one exception is a URL the source
        // explicitly flagged webView, where the plain request is
        // just a probe and the WebView is the intended fetch.
        if (!allowErrorStatus &&
            (target.webView ||
                (status != 404 && _looksBlocked(status, body))) &&
            !triedWebView) {
          triedWebView = true;
          final html = await webViewWithinBudget();
          // A rescued body that is itself a challenge/login page
          // is not a rescue; fall through to the classified error.
          if (html != null &&
              (target.webView || html.length > body.length) &&
              classifyResponse(200, html, source.bookSourceName) == null) {
            return SourceResponse(
                200, resp.realUri.toString(), html,
                Uint8List.fromList(utf8.encode(html)));
          }
          // Anti-bot stub (e.g. a 200 verify page) that just set
          // cookies: one retry echoing them can pass, as before.
          // 401/403/404/429 are excluded: resending the identical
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
            // No budget for the cookie retry: fall through to the
            // classified verdict below rather than returning a stub.
          }
        }
        // Status/challenge/login classification on the return
        // path: an error page is an explicit classified failure,
        // never content for the rule/JS parsers. Usable JSON and
        // long content-rich bodies pass (see classifyResponse).
        final classified = allowErrorStatus
            ? null
            : classifyResponse(status, body, source.bookSourceName,
                url: resp.realUri.toString());
        if (classified != null) throw classified;
        return SourceResponse(status, resp.realUri.toString(), body, bytes);
      } catch (e) {
        if (e is SourceHttpException) rethrow;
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
            if (html != null &&
                html.trim().isNotEmpty &&
                classifyResponse(200, html, source.bookSourceName) ==
                    null) {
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
          // 401/403/404/429 via the exception path (validateStatus):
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
          if (allowErrorStatus) {
            return SourceResponse(
                errStatus, target.url, errBody, errBytes);
          }
          // Same 404 rule as the response path: no WebView
          // re-fetch of a missing page (explicit webView flag
          // excepted), no identical retry — classified throw.
          if ((target.webView ||
                  (errStatus != 404 &&
                      _looksBlocked(errStatus, errBody))) &&
              !triedWebView) {
            triedWebView = true;
            final html = await webViewWithinBudget();
            if (html != null &&
                html.length > errBody.length &&
                classifyResponse(200, html, source.bookSourceName) ==
                    null) {
              return SourceResponse(200, target.url, html,
                  Uint8List.fromList(utf8.encode(html)));
            }
          }
          // Usable JSON / long content-rich bodies pass even on an
          // error status; anything else is the classified failure,
          // not content for scripts.
          final classifiedErr = classifyResponse(
              errStatus, errBody, source.bookSourceName,
              url: target.url);
          if (classifiedErr == null && errBytes.isNotEmpty) {
            return SourceResponse(
                errStatus, target.url, errBody, errBytes);
          }
          if (classifiedErr != null) throw classifiedErr;
          throw SourceHttpException(
            classifyStatus(errStatus) ?? SourceHttpErrorKind.unknown,
            '${sceneTag()}${statusMessage(errStatus, source.bookSourceName)}',
            statusCode: errStatus,
            cause: e,
            url: target.url,
          );
        }

        if (errStatus != null && errStatus >= 500 && e is DioException) {
          // validateStatus rejects 5xx into this exception path.
          // A usable-JSON / long content-rich 5xx body is still
          // real content (odd gateways); a classified error page
          // keeps the retry-then-serverError behaviour below.
          final errResp = e.response;
          final errBytes = errResp?.data is List<int>
              ? Uint8List.fromList(errResp!.data as List<int>)
              : Uint8List(0);
          if (errBytes.isNotEmpty) {
            final errBody =
                _decode(errBytes, target.charset, errResp!.headers);
            if (classifyResponse(
                    errStatus, errBody, source.bookSourceName) ==
                null) {
              return SourceResponse(
                  errStatus, target.url, errBody, errBytes);
            }
          }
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
          if (html != null &&
              html.trim().isNotEmpty &&
              classifyResponse(200, html, source.bookSourceName) ==
                  null) {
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
      connectTimeout: const Duration(seconds: 8),
      sendTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 12),
      followRedirects: true,
      maxRedirects: 5,
      responseType: ResponseType.bytes,
      validateStatus: (s) => s != null && s < 500,
    ))
      ..httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          final client = HttpClient();
          client.userAgent = defaultUa;
          client.connectionTimeout = const Duration(seconds: 8);
          // No badCertificateCallback: certificate verification is
          // never bypassed, on this fallback path either. This
          // client only differs by fresh connections
          // (Connection: close) for handshake/socket resets; a
          // certificate failure is classified and reported as-is.
          return client;
        },
      );
  }

  /// Host of a URL or bare host string, lower-cased, no port.
  static String _hostOf(String urlOrHost) {
    final raw = urlOrHost.trim();
    if (raw.contains('://')) {
      return Uri.tryParse(raw)?.host.toLowerCase() ?? '';
    }
    var host = raw.split('/').first.toLowerCase();
    if (host.startsWith('[')) {
      final end = host.indexOf(']');
      if (end > 0) host = host.substring(1, end);
    } else if (host.contains(':')) {
      host = host.split(':').first;
    }
    return host;
  }

  /// [host] plus its parent domains (api.example.com ->
  /// example.com), never a public suffix.
  static List<String> _hostAndParents(String host) {
    final out = <String>[host];
    var rest = host;
    while (rest.split('.').length > 2) {
      rest = rest.substring(rest.indexOf('.') + 1);
      if (_publicSuffixes.contains(rest)) break;
      out.add(rest);
    }
    return out;
  }

  /// Merged cookies for [host] in [sourceUrl]'s scope: parent
  /// domain jars first, exact host wins per cookie name. With
  /// [includeAll] false only login jars contribute (jar toggle
  /// off must not resurrect ordinary persisted cookies).
  Map<String, String> _jarLookup(String sourceUrl, String host,
      {required bool includeAll}) {
    final merged = <String, String>{};
    // Login cookies are often collected under a sibling/sub host
    // (login redirects to www./author. while chapters live on the
    // apex). A browser would not send a host-only cookie across,
    // but the login sync keys jars by the host it queried, so a
    // login jar for a subdomain of the request host must still
    // contribute or the session never reaches the content fetch.
    // Subdomain login jars go first so exact-host cookies win.
    final prefix = '$sourceUrl\n';
    for (final e in _cookiesBySourceHost.entries) {
      if (!e.key.startsWith(prefix)) continue;
      final jarHost = e.key.substring(prefix.length);
      if (jarHost == host || !jarHost.endsWith('.$host')) continue;
      if (!_loginJars.contains(e.key)) continue;
      merged.addAll(e.value);
    }
    for (final h in _hostAndParents(host).reversed) {
      final key = _jarKey(sourceUrl, h);
      if (!includeAll && !_loginJars.contains(key)) continue;
      final jar = _cookiesBySourceHost[key];
      if (jar != null) merged.addAll(jar);
    }
    return merged;
  }

  bool _hasLoginJar(String sourceUrl, String host) =>
      _hostAndParents(host)
          .any((h) => _loginJars.contains(_jarKey(sourceUrl, h)));

  /// Cookie header string for [url]'s host in [sourceUrl]'s jar
  /// ('' when none), parent-domain jars included. For the JS
  /// cookie.getCookie bridge. Callers must have awaited
  /// [ensureCookiesLoaded] after an app restart.
  String cookieString(String url, {String sourceUrl = ''}) {
    if (sourceUrl.isEmpty) return '';
    final host = _hostOf(url);
    if (host.isEmpty) return '';
    final jar = _jarLookup(sourceUrl, host, includeAll: true);
    if (jar.isEmpty) return '';
    return jar.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// Snapshot of [sourceUrl]'s jars as host -> cookie header string.
  /// Only that source's cookies are exposed to its scripts.
  Map<String, String> allCookieStrings({String sourceUrl = ''}) {
    if (sourceUrl.isEmpty) return {};
    final prefix = '$sourceUrl\n';
    return {
      for (final e in _cookiesBySourceHost.entries)
        if (e.key.startsWith(prefix) && e.value.isNotEmpty)
          e.key.substring(prefix.length):
              e.value.entries.map((c) => '${c.key}=${c.value}').join('; '),
    };
  }

  /// Replace [url]'s host jar in [sourceUrl]'s scope from a
  /// "a=b; c=d" string (JS setCookie, or WebView login sync with
  /// [fromLogin]).
  void setCookieString(String url, String cookie,
      {bool fromLogin = false, String sourceUrl = ''}) {
    if (sourceUrl.isEmpty) return;
    final host = _hostOf(url);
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

  /// Merge a "a=b; c=d" string into [url]'s host jar instead of
  /// replacing it. Login/headless sync only ever sees the cookies
  /// for the hosts it queried; replacing the jar with that subset
  /// wiped session cookies collected from another host/path of
  /// the same login, so content requests went out anonymous.
  void mergeCookieString(String url, String cookie,
      {bool fromLogin = false, String sourceUrl = ''}) {
    if (sourceUrl.isEmpty) return;
    final host = _hostOf(url);
    if (host.isEmpty) return;
    final key = _jarKey(sourceUrl, host);
    final jar = _cookiesBySourceHost.putIfAbsent(key, () => {});
    var changed = false;
    for (final part in cookie.split(';')) {
      final pair = part.split('=');
      if (pair.length >= 2 && pair[0].trim().isNotEmpty) {
        final value = pair.sublist(1).join('=').trim();
        if (value.isNotEmpty && jar[pair[0].trim()] != value) {
          jar[pair[0].trim()] = value;
          changed = true;
        }
      }
    }
    if (jar.isEmpty) {
      _cookiesBySourceHost.remove(key);
      return;
    }
    if (fromLogin) _loginJars.add(key);
    if (changed || fromLogin) _persistCookies();
  }

  void removeCookies(String url, {String sourceUrl = ''}) {
    if (sourceUrl.isEmpty) return;
    final host = _hostOf(url);
    if (host.isEmpty) return;
    final key = _jarKey(sourceUrl, host);
    _cookiesBySourceHost.remove(key);
    _loginJars.remove(key);
    _persistCookies();
  }

  /// Public suffixes a Set-Cookie Domain attribute must never
  /// claim: accepting Domain=com / Domain=co.uk would send the
  /// cookie to every site under that suffix. Small built-in list
  /// (common TLDs are covered by the no-dot rule; these are the
  /// multi-label public/private suffixes sources plausibly hit).
  static const _publicSuffixes = {
    'co.uk', 'org.uk', 'ac.uk', 'gov.uk', 'me.uk', 'net.uk',
    'com.cn', 'net.cn', 'org.cn', 'gov.cn', 'edu.cn', 'ac.cn',
    'com.tw', 'org.tw', 'net.tw', 'com.hk', 'org.hk', 'net.hk',
    'co.jp', 'or.jp', 'ne.jp', 'ac.jp', 'co.kr', 'or.kr',
    'com.au', 'net.au', 'org.au', 'co.nz', 'org.nz',
    'com.br', 'com.mx', 'com.ar', 'com.co', 'com.pe', 'com.ve',
    'co.in', 'com.in', 'net.in', 'org.in', 'co.id', 'co.th',
    'com.vn', 'com.ph', 'com.my', 'com.sg', 'com.pk', 'com.bd',
    'com.ng', 'com.eg', 'com.tr', 'com.pl', 'com.ru', 'com.ua',
    'github.io', 'gitlab.io', 'herokuapp.com', 'appspot.com',
    'blogspot.com', 'wordpress.com', 'vercel.app', 'netlify.app',
    'pages.dev', 'workers.dev', 'firebaseapp.com', 'web.app',
    's3.amazonaws.com', 'cloudfront.net', 'azurewebsites.net',
  };

  /// Whether a Set-Cookie `Domain=[domain]` received from [host]
  /// may be stored: the domain must be the host itself or a parent
  /// of it, must contain a dot (never a bare TLD), and must not be
  /// a public suffix. Mirrors the native Rhino cookie jar.
  static bool cookieDomainAllowed(String host, String domain) {
    final h = host.toLowerCase().trim();
    var d = domain.toLowerCase().trim();
    if (d.startsWith('.')) d = d.substring(1);
    if (h.isEmpty || d.isEmpty) return false;
    if (!d.contains('.')) return false;
    if (_publicSuffixes.contains(d)) return false;
    return h == d || h.endsWith('.$d');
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
    final persist =
        source.enabledCookieJar || _hasLoginJar(source.bookSourceUrl, host);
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
      var domainRejected = false;
      for (final attr in parts.skip(1)) {
        final kv = attr.split('=');
        final attrName = kv.first.trim().toLowerCase();
        final attrValue =
            kv.length > 1 ? kv.sublist(1).join('=').trim() : '';
        if (attrName == 'domain' &&
            !cookieDomainAllowed(host, attrValue)) {
          // Public-suffix or unrelated Domain: never store the
          // cookie (not even under the request host, where a later
          // snapshot could widen it again).
          domainRejected = true;
        } else if (attrName == 'max-age' &&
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
      if (domainRejected) {
        continue;
      } else if (delete) {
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

  /// Anti-bot stub worth a WebView attempt / cookie retry before
  /// the classified error is surfaced: any body [classifyResponse]
  /// rejects (including a large, script-padded captcha page that
  /// a length cap would miss), plus tiny redirect/verify stubs.
  /// Usable JSON and long content-rich bodies are never blocked.
  static bool _looksBlocked(int status, String body) {
    if (classifyResponse(status, body, '') != null) return true;
    final t = body.trim();
    // Very short non-JSON HTML with no book-ish markup is usually a
    // redirect/verify stub (observed 150/209-byte responses).
    return t.length < 300 &&
        !t.startsWith('{') &&
        !t.startsWith('[') &&
        !t.toLowerCase().contains('<a ');
  }

  /// Chapter id from a `.../reader/<id>` chapter URL, or null.
  static String? readerFullItemId(String chapterUrl) {
    final uri = Uri.tryParse(chapterUrl);
    if (uri == null) return null;
    final segments = uri.pathSegments;
    for (var i = 0; i + 1 < segments.length; i++) {
      if (segments[i] == 'reader' &&
          RegExp(r'^\d+$').hasMatch(segments[i + 1])) {
        return segments[i + 1];
      }
    }
    return null;
  }

  /// Whether a chapterData map is still the locked trial fragment:
  /// lock flag set and the returned text far shorter than the
  /// chapter's declared word count.
  static bool isLockedChapterData(Map<dynamic, dynamic> chapterData) {
    final lock = chapterData['isChapterLock'];
    if (lock != true && '$lock' != 'true') return false;
    final content = '${chapterData['content'] ?? ''}';
    final textLength = content
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll(RegExp(r'\s+'), '')
        .length;
    final words = (chapterData['chapterWordNumber'] as num?)?.toInt() ?? 0;
    if (words > 0) return textLength < words * 0.6;
    return textLength <= 300;
  }

  /// Turn a `/api/reader/full` JSON response into a page body the
  /// source's content rule can parse exactly like the SSR page
  /// (same `__INITIAL_STATE__.reader.chapterData` shape), or null
  /// when the response carries no usable chapterData.
  static String? readerFullBodyFromJson(String jsonText) {
    try {
      final decoded = jsonDecode(jsonText);
      if (decoded is! Map) return null;
      final code = decoded['code'];
      if (code != null && code != 0 && '$code' != '0') return null;
      final data = decoded['data'];
      if (data is! Map) return null;
      final chapterData = data['chapterData'];
      if (chapterData is! Map) return null;
      if ('${chapterData['content'] ?? ''}'.trim().isEmpty) return null;
      // A full-length chapter may still carry the lock flag; the
      // content rule appends its not-logged-in notice based on
      // flag + short text, so clear the flag when the text is
      // actually complete.
      final normalized = Map<dynamic, dynamic>.from(chapterData);
      if (!isLockedChapterData(normalized)) {
        normalized['isChapterLock'] = false;
      }
      final state = jsonEncode({
        'reader': {'chapterData': normalized}
      }).replaceAll('</', r'<\/');
      return '<html><body><script>(function(){'
          'window.__INITIAL_STATE__ = $state;'
          '})()</script></body></html>';
    } catch (_) {
      return null;
    }
  }

  /// Locked-chapter full text via the site's own signed in-page
  /// API. The SSR chapter page always carries only the trial
  /// fragment past the free chapters — even for a logged-in
  /// entitled account — because the web client fetches the full
  /// chapter afterwards through `/api/reader/full`, signed by the
  /// page's security SDK (a_bogus/msToken) and authenticated by
  /// the login cookies. Replaying the SSR request with cookies,
  /// or re-loading the page in a WebView and reading its HTML,
  /// therefore still yields the fragment; the call has to happen
  /// inside the loaded page. Returns a body in SSR shape (see
  /// [readerFullBodyFromJson]) or null when there is no login
  /// session, the account is not entitled, or the probe fails.
  Future<String?> fetchReaderFull(
    BookSource source,
    String chapterUrl, {
    Map<String, String> extraHeaders = const {},
    CancelToken? cancelToken,
  }) async {
    final scriptFetch = webViewScriptFetch;
    if (scriptFetch == null) return null;
    final itemId = readerFullItemId(chapterUrl);
    if (itemId == null) return null;
    final negativeUntil = _readerFullNegativeUntil[source.bookSourceUrl];
    if (negativeUntil != null && DateTime.now().isBefore(negativeUntil)) {
      return null;
    }
    await ensureCookiesLoaded();
    final host = Uri.tryParse(chapterUrl)?.host ?? '';
    if (host.isEmpty) return null;
    final jar = _jarLookup(source.bookSourceUrl, host,
        includeAll: source.enabledCookieJar);
    final hasSession = jar.keys.any((k) =>
        k == 'sessionid' || k == 'sessionid_ss' || k == 'sid_tt') ||
        _hasLoginJar(source.bookSourceUrl, host);
    if (!hasSession) return null;
    if (cancelToken?.isCancelled ?? false) {
      throw cancelException(chapterUrl);
    }
    final headers = <String, String>{
      'User-Agent': defaultUa,
      'Referer': source.bookSourceUrl.startsWith('http')
          ? source.bookSourceUrl
          : 'https://$host/',
      ...source.headerMap,
      ...?dynamicHeaders[source.bookSourceUrl],
      ...extraHeaders,
      if (jar.isNotEmpty)
        'Cookie': jar.entries.map((e) => '${e.key}=${e.value}').join('; '),
    };
    // Synchronous XHR inside the page: the site's security SDK
    // hooks XMLHttpRequest and adds its signature automatically.
    // Returns '' while the SDK is not ready yet (caller polls).
    final script = '(function(){'
        'if(window.__wanxFullRes!==undefined)return window.__wanxFullRes;'
        'if(window.__wanxFullBusy)return "";'
        'if(!window.bdms&&!window.secsdk)return "";'
        'window.__wanxFullBusy=true;'
        'try{var x=new XMLHttpRequest();'
        "x.open('GET','/api/reader/full?itemId=$itemId',false);x.send();"
        "window.__wanxFullRes=(x.status===200)?String(x.responseText||''):'';"
        "}catch(e){window.__wanxFullRes='';}"
        "return window.__wanxFullRes||'';})()";
    String? responseText;
    try {
      responseText = await scriptFetch(
              chapterUrl, headers, source.bookSourceUrl, script)
          .timeout(const Duration(seconds: 30), onTimeout: () => null);
    } catch (_) {
      responseText = null;
    }
    if (cancelToken?.isCancelled ?? false) {
      throw cancelException(chapterUrl);
    }
    if (responseText == null || responseText.trim().isEmpty) {
      _readerFullNegativeUntil[source.bookSourceUrl] =
          DateTime.now().add(const Duration(minutes: 2));
      return null;
    }
    // Still locked (no entitlement): remember briefly so the
    // remaining chapters fail fast instead of probing each one.
    try {
      final decoded = jsonDecode(responseText);
      final chapterData =
          decoded is Map ? ((decoded['data'] as Map?)?['chapterData']) : null;
      if (chapterData is Map && isLockedChapterData(chapterData)) {
        _readerFullNegativeUntil[source.bookSourceUrl] =
            DateTime.now().add(const Duration(minutes: 5));
        return null;
      }
    } catch (_) {}
    return readerFullBodyFromJson(responseText);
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

  /// Binary image fetch for covers / chapter images.
  ///
  /// Deliberately NOT [fetch]: that path sends document-navigation
  /// headers (Accept: text/html, Sec-Fetch-Dest: document, ...)
  /// and runs anti-bot body classification on the decoded text.
  /// Image CDNs routinely 403 that shape (or the garbage-decoded
  /// binary trips classification), the failure was swallowed by
  /// the caller, and books landed with no cover at all even
  /// though the same URL displayed fine in the UI. Here: image
  /// Accept, no Sec-Fetch, and referer variants (book page ->
  /// none -> source origin) because CDNs differ on which they
  /// accept. Returns null only when every variant fails.
  Future<Uint8List?> fetchImageBytes(
    String url, {
    Map<String, String> headers = const {},
    String? referer,
    String? sourceOrigin,
    CancelToken? cancelToken,
  }) async {
    final referers = <String?>{
      if (referer != null && referer.isNotEmpty) referer,
      null,
      if (sourceOrigin != null && sourceOrigin.isNotEmpty) sourceOrigin,
    };
    for (final ref in referers) {
      if (cancelToken?.isCancelled ?? false) return null;
      try {
        await _throttle(url, null, cancelToken);
        final resp = await _dio.get<List<int>>(
          url,
          cancelToken: cancelToken,
          options: Options(
            responseType: ResponseType.bytes,
            receiveTimeout: const Duration(seconds: 20),
            validateStatus: (s) => s != null && s < 500,
            headers: {
              'User-Agent': defaultUa,
              'Accept': 'image/avif,image/webp,image/png,image/jpeg,'
                  'image/*,*/*;q=0.8',
              if (ref != null) 'Referer': ref,
              ...headers,
            },
          ),
        );
        final status = resp.statusCode ?? 0;
        final bytes = Uint8List.fromList(resp.data ?? []);
        if (status >= 200 && status < 300 && bytes.length > 100) {
          return bytes;
        }
      } catch (_) {
        if (cancelToken?.isCancelled ?? false) return null;
        // Try the next referer variant.
      }
    }
    return null;
  }
}
