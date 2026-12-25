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
  final Map<String, Map<String, String>> _cookiesByHost = {};

  /// Headers produced by evaluating a source's script `header`
  /// (<js>/@js), keyed by bookSourceUrl. SourceService fills this in
  /// before fetching; java.ajax fetches share the same instance.
  final Map<String, Map<String, String>> dynamicHeaders = {};

  /// Hosts whose cookies came from an in-app WebView login; those are
  /// sent even when a source has its cookie jar toggle off.
  final Set<String> _loginHosts = {};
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
        final cookies = decoded['cookies'];
        if (cookies is Map) {
          cookies.forEach((host, jar) {
            if (jar is Map) {
              _cookiesByHost.putIfAbsent('$host', () => {}).addAll(
                  jar.map((k, v) => MapEntry('$k', '${v ?? ''}')));
            }
          });
        }
        final loginHosts = decoded['loginHosts'];
        if (loginHosts is List) {
          _loginHosts.addAll(loginHosts.map((e) => '$e'));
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
              'cookies': _cookiesByHost,
              'loginHosts': _loginHosts.toList(),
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
    final headers = <String, String>{
      'User-Agent': defaultUa,
      'Accept': '*/*',
      'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
      'Connection': 'keep-alive',
      'Accept-Encoding': 'gzip',
      if (Uri.tryParse(target.url) != null)
        'Referer': '${Uri.parse(target.url).scheme}://${Uri.parse(target.url).host}/',
      ...source.headerMap,
      ...?dynamicHeaders[source.bookSourceUrl],
      ...target.headers,
    };
    final host = Uri.tryParse(target.url)?.host ?? '';
    if ((source.enabledCookieJar || _loginHosts.contains(host)) &&
        _cookiesByHost[host]?.isNotEmpty == true) {
      headers['Cookie'] = _cookiesByHost[host]!
          .entries
          .map((e) => '${e.key}=${e.value}')
          .join('; ');
    }
    Object? lastError;
    for (var attempt = 0; attempt <= retries; attempt++) {
      try {
        await _throttle(target.url, source);
        final useFallback = attempt >= 2;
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
        _saveCookies(host, resp.headers['set-cookie']);
        return SourceResponse(
          resp.statusCode ?? 0,
          resp.realUri.toString(),
          _decode(bytes, target.charset, resp.headers),
          bytes,
        );
      } catch (e) {
        lastError = e;
        if (e is DioException && CancelToken.isCancel(e)) rethrow;
        if (attempt < retries) {
          await Future.delayed(Duration(milliseconds: 600 * (1 << attempt)));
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

  /// Cookie header string for [url]'s host ('' when none). For the JS
  /// cookie.getCookie bridge.
  String cookieString(String url) {
    final host = Uri.tryParse(url)?.host ?? url;
    final jar = _cookiesByHost[host];
    if (jar == null || jar.isEmpty) return '';
    return jar.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// Snapshot of all jars as host -> cookie header string.
  Map<String, String> allCookieStrings() => {
        for (final host in _cookiesByHost.keys)
          if (cookieString(host).isNotEmpty) host: cookieString(host),
      };

  /// Replace [url]'s host jar from a "a=b; c=d" string (JS setCookie,
  /// or WebView login sync with [fromLogin]).
  void setCookieString(String url, String cookie, {bool fromLogin = false}) {
    final host = Uri.tryParse(url)?.host ?? url;
    if (host.isEmpty) return;
    final jar = <String, String>{};
    for (final part in cookie.split(';')) {
      final pair = part.split('=');
      if (pair.length >= 2 && pair[0].trim().isNotEmpty) {
        jar[pair[0].trim()] = pair.sublist(1).join('=').trim();
      }
    }
    if (jar.isEmpty) {
      _cookiesByHost.remove(host);
      if (fromLogin) _loginHosts.remove(host);
    } else {
      _cookiesByHost[host] = jar;
      if (fromLogin) _loginHosts.add(host);
    }
    _persistCookies();
  }

  void removeCookies(String url) {
    final host = Uri.tryParse(url)?.host ?? url;
    _cookiesByHost.remove(host);
    _loginHosts.remove(host);
    _persistCookies();
  }

  void _saveCookies(String host, List<String>? setCookies) {
    if (setCookies == null) return;
    final jar = _cookiesByHost.putIfAbsent(host, () => {});
    for (final c in setCookies) {
      final pair = c.split(';').first.split('=');
      if (pair.length >= 2) jar[pair[0].trim()] = pair.sublist(1).join('=');
    }
    _persistCookies();
  }

  String _decode(Uint8List bytes, String charset, Headers headers) {
    var cs = charset.toLowerCase();
    if (cs == 'utf-8' || cs.isEmpty) {
      final ct = headers.value('content-type') ?? '';
      final m = RegExp(r'charset=([\w-]+)').firstMatch(ct);
      if (m != null) cs = m.group(1)!.toLowerCase();
    }
    if (cs.contains('gbk') || cs.contains('gb2312') || cs.contains('gb18030')) {
      return gbk.decode(bytes);
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  Future<Uint8List> fetchBytes(String url,
      {Map<String, String>? headers}) async {
    await _throttle(url);
    final resp = await _dio.get<List<int>>(url,
        options: Options(headers: {'User-Agent': defaultUa, ...?headers}));
    return Uint8List.fromList(resp.data ?? []);
  }
}
