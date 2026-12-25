// [book-source] HTTP layer: dio + per-source headers/cookies, GBK decode,
// per-host rate limiting, retry with backoff.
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

  Future<SourceResponse> fetch(
    BookSource source,
    AnalyzedUrl target, {
    CancelToken? cancelToken,
    int retries = 3,
  }) async {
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
    var triedWebView = false;
    var tlsFailed = false;
    for (var attempt = 0; attempt <= retries; attempt++) {
      try {
        await _throttle(target.url, source);
        // Handshake/socket failures switch to the fallback client
        // immediately instead of burning retries on the same stack.
        final useFallback = attempt >= 2 || tlsFailed;
        final resp = await (useFallback ? _getFallbackDio() : _dio)
            .request<List<int>>(
          target.url,
          data: target.body,
          cancelToken: cancelToken,
          options: Options(
              method: target.method,
              headers: useFallback
                  ? {...headers, 'Connection': 'close'}
                  : headers),
        );
        final bytes = Uint8List.fromList(resp.data ?? []);
        _saveCookies(source, host, resp.headers['set-cookie'],
            chainCookies);
        final status = resp.statusCode ?? 0;
        final body = _decode(bytes, target.charset, resp.headers);
        if ((target.webView || _looksBlocked(status, body)) &&
            !triedWebView) {
          triedWebView = true;
          final html = await _webViewBody(
              target.url, headers, source.bookSourceUrl);
          if (html != null && html.length > body.length) {
            return SourceResponse(
                200, resp.realUri.toString(), html,
                Uint8List.fromList(utf8.encode(html)));
          }
          if (!target.webView && attempt < retries &&
              _looksBlocked(status, body)) {
            // Retry once with the cookies the stub just set.
            applyCookieHeader();
            await Future.delayed(
                Duration(milliseconds: 800 * (attempt + 1)));
            continue;
          }
        }
        return SourceResponse(status, resp.realUri.toString(), body, bytes);
      } catch (e) {
        lastError = e;
        if (e is DioException && CancelToken.isCancel(e)) rethrow;
        final msg = '$e';
        if (msg.contains('HandshakeException') ||
            msg.contains('Connection terminated') ||
            msg.contains('SocketException')) {
          tlsFailed = true;
        }
        if (attempt < retries) {
          await Future.delayed(Duration(milliseconds: 600 * (1 << attempt)));
        } else if (!triedWebView) {
          // Plain HTTP stack cannot reach this host at all (TLS
          // reset etc.): last resort is the browser stack, which
          // often succeeds where dio cannot handshake.
          triedWebView = true;
          final html = await _webViewBody(
              target.url, headers, source.bookSourceUrl);
          if (html != null && html.trim().isNotEmpty) {
            return SourceResponse(200, target.url, html,
                Uint8List.fromList(utf8.encode(html)));
          }
        }
      }
    }
    final msg = '$lastError';
    if (msg.contains('HandshakeException') ||
        msg.contains('Connection terminated') ||
        msg.contains('SocketException') ||
        msg.contains('connection')) {
      throw Exception('网络连接失败(${source.bookSourceName})，握手被中断，请重试');
    }
    throw Exception('请求失败(${source.bookSourceName}): $lastError');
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
          // Some source hosts reset TLS handshakes / present chains the
          // platform rejects; only this retry path relaxes verification.
          client.badCertificateCallback = (cert, host, port) => true;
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
      String url, Map<String, String> headers, String sourceUrl) async {
    final fetch = webViewFetch;
    if (fetch == null) return null;
    try {
      final html = await fetch(url, headers, sourceUrl)
          .timeout(const Duration(seconds: 25));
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
