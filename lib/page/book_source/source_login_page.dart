// [book-source] In-app WebView login page. Opens a source loginUrl (or a
// java.startBrowserAwait URL) inside the app instead of an external
// browser, then syncs the WebView cookies into SourceHttp's jar (per
// host, persisted) and into the saved login info for
// source.getLoginInfo(). Pops with the final page HTML so
// java.startBrowserAwait can return the body to the script.
import 'dart:convert';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:shared_preferences/shared_preferences.dart';

class SourceLoginPage extends StatefulWidget {
  const SourceLoginPage({
    super.key,
    required this.url,
    required this.http,
    this.source,
    this.sourceUrl = '',
    this.title = '',
    this.userAgent = '',
    this.hint = '',
    this.onSaved,
  });

  final String url;
  final SourceHttp http;
  final BookSource? source;
  final String sourceUrl;
  final String title;

  /// UA the source's content requests use. The login session must
  /// be created under the same UA: sites that bind the session to
  /// the device/UA treat a cookie replayed under a different UA
  /// as logged out, so chapter fetches returned locked fragments
  /// even right after a successful login.
  final String userAgent;

  /// Guidance bar above the WebView (manual verification: what to
  /// do on the page and how to finish). Empty for plain login.
  final String hint;
  final void Function()? onSaved;

  String get effectiveUserAgent {
    if (userAgent.trim().isNotEmpty) return userAgent.trim();
    final headers = source?.headerMap ?? const <String, String>{};
    for (final e in headers.entries) {
      if (e.key.toLowerCase() == 'user-agent' && e.value.trim().isNotEmpty) {
        return e.value.trim();
      }
    }
    return SourceHttp.defaultUa;
  }

  String get effectiveSourceUrl =>
      source?.bookSourceUrl ?? sourceUrl;

  @override
  State<SourceLoginPage> createState() => _SourceLoginPageState();
}

class _SourceLoginPageState extends State<SourceLoginPage> {
  InAppWebViewController? _controller;
  String _currentUrl = '';
  double _progress = 0;
  bool _ready = false;
  Future<void>? _syncFuture;
  bool _finishing = false;
  String _seededCookie = '';

  @override
  void initState() {
    super.initState();
    _currentUrl = widget.url;
    _prepare();
  }

  /// Seed the WebView with cookies we already have for this host, so a
  /// previous login session is reused.
  Future<void> _prepare() async {
    // Load persisted jars first: right after an app restart the
    // in-memory jar is empty, and seeding from it (then syncing
    // anonymous cookies back) would erase the saved login.
    try {
      await widget.http.ensureCookiesLoaded();
    } catch (_) {}
    try {
      // Per-source isolation: WebView cookie/storage is app-global.
      // Clear it, then seed only this source's saved cookies, so
      // logging into one site never appears logged into another.
      await CookieManager.instance().deleteAllCookies();
      await WebStorageManager.instance().deleteAllData();
      await InAppWebViewController.clearAllCache();
    } catch (_) {}
    try {
      final existing = widget.http.cookieString(widget.url,
          sourceUrl: widget.effectiveSourceUrl);
      _seededCookie = existing;
      if (existing.isNotEmpty) {
        final uri = Uri.tryParse(widget.url);
        final manager = CookieManager.instance();
        for (final part in existing.split(';')) {
          final pair = part.split('=');
          if (pair.length < 2) continue;
          await manager.setCookie(
            url: WebUri(widget.url),
            name: pair[0].trim(),
            value: pair.sublist(1).join('=').trim(),
            domain: uri?.host,
            path: '/',
          );
        }
      }
    } catch (_) {}
    if (mounted) setState(() => _ready = true);
  }

  /// Copy WebView cookies for the current/initial/source hosts into
  /// SourceHttp (persisted, marked as login cookies) and merge the
  /// cookie string into the saved login info.
  Future<void> _syncCookies() {
    // A finish/back tap during an in-flight sync must wait for
    // that sync, not pop with the session half-written.
    return _syncFuture ??= _syncCookiesNow().whenComplete(() {
      _syncFuture = null;
    });
  }

  Future<void> _syncCookiesNow() async {
    try {
      final manager = CookieManager.instance();
      final urls = <String>{
        if (_currentUrl.isNotEmpty) _currentUrl,
        widget.url,
        if (widget.source != null) widget.source!.bookSourceUrl,
        if (widget.effectiveSourceUrl.startsWith('http'))
          widget.effectiveSourceUrl,
      };
      final domains = <String>{};
      for (final u in urls) {
        final host = Uri.tryParse(u)?.host ?? '';
        if (host.isNotEmpty) domains.add(host);
      }
      String? sourceCookie;
      for (final u in urls) {
        List<Cookie> cookies;
        try {
          cookies = await manager.getCookies(url: WebUri(u));
        } catch (_) {
          continue;
        }
        for (final c in cookies) {
          final d = c.domain?.replaceFirst(RegExp(r'^\.'), '');
          if (d != null && d.isNotEmpty) domains.add(d);
        }
        if (cookies.isEmpty) continue;
        final host = Uri.tryParse(u)?.host ?? '';
        final str = cookies
            .where((c) => c.name.isNotEmpty && _domainMatches(host, c.domain))
            .map((c) => '${c.name}=${c.value}')
            .join('; ');
        if (str.isEmpty) continue;
        widget.http.mergeCookieString(u, str,
            fromLogin: true,
            sourceUrl: widget.effectiveSourceUrl);
        sourceCookie ??= str;
      }
      // Also query bare domains (cookies may be scoped to a parent domain
      // that the login page URL host does not match exactly).
      for (final d in domains) {
        final u = 'https://$d/';
        if (urls.contains(u)) continue;
        try {
          final cookies = await manager.getCookies(url: WebUri(u));
          if (cookies.isEmpty) continue;
          final str = cookies
              .where((c) => c.name.isNotEmpty && _domainMatches(d, c.domain))
              .map((c) => '${c.name}=${c.value}')
              .join('; ');
          if (str.isNotEmpty) {
            widget.http.mergeCookieString(u, str,
            fromLogin: true,
            sourceUrl: widget.effectiveSourceUrl);
          }
        } catch (_) {}
      }
      if (sourceCookie != null &&
          sourceCookie.isNotEmpty &&
          sourceCookie != _seededCookie) {
        widget.onSaved?.call();
      }
      final sourceUrl = widget.effectiveSourceUrl;
      if (sourceUrl.isNotEmpty && sourceCookie != null) {
        final prefs = await SharedPreferences.getInstance();
        final key = WebViewJsEngine.loginInfoKey(sourceUrl);
        final info = <String, String>{};
        final raw = prefs.getString(key);
        if (raw != null) {
          try {
            (jsonDecode(raw) as Map)
                .forEach((k, v) => info['$k'] = '${v ?? ''}');
          } catch (_) {}
        }
        info['cookie'] = sourceCookie;
        await prefs.setString(key, jsonEncode(info));
      }
      // The session must be on disk before this page returns, or
      // closing the app right after login loses it.
      await widget.http.flushCookies();
    } catch (_) {
      // Cookie sync is best-effort; the page itself must stay usable.
    }
  }

  static bool _domainMatches(String host, String? domain) {
    if (domain == null || domain.isEmpty) return true;
    final d = domain.replaceFirst(RegExp(r'^\.'), '').toLowerCase();
    final h = host.toLowerCase();
    return h == d || h.endsWith('.$d');
  }

  /// Capture the current page HTML for java.startBrowserAwait.
  /// Falls back to the body text, then '' when unavailable.
  Future<String> _pageHtml() async {
    final controller = _controller;
    if (controller == null) return '';
    for (final script in const [
      'document.documentElement.outerHTML',
      'document.body ? document.body.innerHTML : ""',
    ]) {
      try {
        final value = await controller.evaluateJavascript(source: script);
        var text = value?.toString() ?? '';
        // Android may return the JS string JSON-quoted.
        if (text.startsWith('"') && text.endsWith('"')) {
          try {
            text = jsonDecode(text) as String;
          } catch (_) {}
        }
        if (text.isNotEmpty && text != 'null') return text;
      } catch (_) {}
    }
    return '';
  }

  Future<void> _finish() async {
    if (_finishing) return;
    _finishing = true;
    final html = await _pageHtml();
    await _syncCookies();
    if (mounted) Navigator.pop(context, html);
  }

  @override
  Widget build(BuildContext context) {
    final title = widget.title.isNotEmpty
        ? widget.title
        : (widget.source?.bookSourceName ?? '登录');
    return PopScope(
      // Intercept back so it also returns the page body (and syncs
      // cookies) instead of popping with no result.
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _finish();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
          actions: [
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: '刷新',
              onPressed: () => _controller?.reload(),
            ),
            TextButton(
              onPressed: _finish,
              child: const Text('完成'),
            ),
          ],
        ),
        body: Column(
          children: [
            if (widget.hint.isNotEmpty)
              Container(
                width: double.infinity,
                color: Theme.of(context).colorScheme.secondaryContainer,
                padding:
                    const EdgeInsets.symmetric(
                        horizontal: WanxSpace.page, vertical: WanxSpace.md),
                child: Text(widget.hint,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: Theme.of(context)
                            .colorScheme
                            .onSecondaryContainer)),
              ),
            if (_progress < 1)
              Semantics(
                label: '登录页面加载进度',
                value: '${(_progress * 100).round()}%',
                child: ExcludeSemantics(
                  child: LinearProgressIndicator(
                      value: _progress == 0 ? null : _progress),
                ),
              ),
            Expanded(
              child: !_ready
                  ? const WanxStateView(
                      icon: Icons.hourglass_top_outlined,
                      title: '正在准备登录页面…',
                      message: '正在恢复该书源的登录状态，马上就好。',
                    )
                  : InAppWebView(
                      initialUrlRequest:
                          URLRequest(url: WebUri(widget.url)),
                      initialSettings: InAppWebViewSettings(
                        javaScriptEnabled: true,
                        domStorageEnabled: true,
                        thirdPartyCookiesEnabled: true,
                        javaScriptCanOpenWindowsAutomatically: true,
                        supportMultipleWindows: true,
                        userAgent: widget.effectiveUserAgent,
                      ),
                      onWebViewCreated: (controller) =>
                          _controller = controller,
                      onLoadStart: (controller, url) {
                        if (url != null) _currentUrl = url.toString();
                      },
                      onLoadStop: (controller, url) async {
                        if (url != null) _currentUrl = url.toString();
                        // Sync as we go, so backing out still keeps the
                        // session.
                        await _syncCookies();
                      },
                      onProgressChanged: (controller, progress) {
                        if (mounted) {
                          setState(() => _progress = progress / 100);
                        }
                      },
                      onCreateWindow:
                          (controller, createWindowAction) async {
                        final url = createWindowAction.request.url;
                        if (url != null) {
                          await controller.loadUrl(
                              urlRequest: URLRequest(url: url));
                        }
                        return true;
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
