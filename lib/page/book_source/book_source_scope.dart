// [book-source] Shared singletons + small widgets for book source pages.
import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/book_source/engine/webview_js_engine.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/page/book_source/source_login_page.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

final bookSourceDao = BookSourceDao();

/// Set by the explore page to receive java.searchBook/refreshExplore/
/// reLoginView actions from source scripts.
Future<void> Function(Map<String, dynamic> action)? bookSourceActionHandler;

final _bookSourceHttp = SourceHttp()
  ..webViewFetch = _headlessWebViewFetch
  ..webViewScriptFetch = _headlessWebViewScriptFetch;

/// Headless WebViews share the app-global CookieManager and web
/// storage, and every fetch clears both before seeding its own
/// source's cookies. Running them concurrently (a download with
/// several locked chapters at once) makes them wipe each other's
/// login cookies mid-load, so every page comes back anonymous.
/// Serialise all headless fetches through one chain.
Future<void> _headlessChain = Future<void>.value();

Future<T> _serializedHeadless<T>(Future<T> Function() run) {
  final result = _headlessChain.then((_) => run());
  _headlessChain = result.then((_) {}, onError: (_) {});
  return result;
}

/// Headers that must not be replayed into a WebView navigation:
/// hop-by-hop headers (meaningless/illegal on a new connection) and
/// browser-managed ones the WebView generates itself. Everything
/// else the source configured (Authorization, custom X-* headers,
/// Referer, Cookie, Accept, ...) is inherited as-is.
const _webViewDroppedHeaders = {
  'host',
  'connection',
  'proxy-connection',
  'content-length',
  'transfer-encoding',
  'keep-alive',
  'te',
  'trailer',
  'trailers',
  'upgrade',
  'proxy-authorization',
  // Browser negotiates content encoding itself; forcing the plain
  // HTTP client's value can break decoding in the WebView.
  'accept-encoding',
};

Map<String, String> _webViewHeaders(Map<String, String> headers) {
  final out = <String, String>{};
  String? userAgent;
  for (final entry in headers.entries) {
    final name = entry.key.trim();
    final lower = name.toLowerCase();
    if (name.isEmpty || entry.value.isEmpty) continue;
    if (_webViewDroppedHeaders.contains(lower)) continue;
    // Sec-Fetch-* describe the original fetch context; the WebView
    // sends its own correct values for this navigation.
    if (lower.startsWith('sec-fetch-')) continue;
    if (lower == 'user-agent') {
      userAgent = entry.value;
      continue;
    }
    // Case-insensitive dedupe: a source header overriding a default
    // under different casing must not send both to the WebView.
    out.removeWhere((k, _) => k.toLowerCase() == lower);
    out[name] = entry.value;
  }
  // A source-customised UA wins over the default, matching what the
  // plain HTTP request sent.
  out['User-Agent'] = userAgent ?? SourceHttp.defaultUa;
  return out;
}

/// Wait briefly for the DOM to settle instead of a fixed delay:
/// poll readyState + DOM size until the size is unchanged across
/// two polls (JS-rendered lists have stopped growing), capped so a
/// page that keeps mutating (ads/timers) cannot stall the fetch.
/// Static pages finish in ~300ms rather than a flat 800ms.
Future<void> _waitDomStable(InAppWebViewController controller) async {
  const poll = Duration(milliseconds: 100);
  const maxWait = Duration(milliseconds: 1200);
  final started = DateTime.now();
  int? lastSize;
  var stablePolls = 0;
  while (DateTime.now().difference(started) < maxWait) {
    await Future.delayed(poll);
    int? size;
    var ready = false;
    try {
      final value = await controller.evaluateJavascript(
          source: "(function(){var d=document;"
              "return d.readyState+'|'+"
              "(d.documentElement?d.documentElement.outerHTML.length:0);})()");
      final text = value?.toString().replaceAll('"', '') ?? '';
      final parts = text.split('|');
      if (parts.length == 2) {
        ready = parts[0].trim() != 'loading';
        size = int.tryParse(parts[1].trim());
      }
    } catch (_) {
      return; // Page went away / JS unavailable: take what we have.
    }
    if (!ready || size == null || size == 0) {
      stablePolls = 0;
      lastSize = size;
      continue;
    }
    if (size == lastSize) {
      stablePolls++;
      if (stablePolls >= 2) return;
    } else {
      stablePolls = 0;
      lastSize = size;
    }
  }
}

/// Headless WebView fetch for webView-flagged URLs and anti-bot stub
/// fallback: loads the page like a browser (JS, cookies), waits for
/// load, syncs cookies back into the shared jar, returns outerHTML.
/// Inherits the source's custom request headers (minus hop-by-hop /
/// browser-managed ones, see [_webViewHeaders]).
/// Clear the app-global WebView cookie/storage, then seed only
/// [sourceUrl]'s saved cookies for [url]'s host.
Future<void> _seedHeadlessCookies(String url, String sourceUrl) async {
  await _bookSourceHttp.ensureCookiesLoaded();
  await CookieManager.instance().deleteAllCookies();
  await WebStorageManager.instance().deleteAllData();
  final seed = _bookSourceHttp.cookieString(url, sourceUrl: sourceUrl);
  if (seed.isEmpty) return;
  for (final part in seed.split(';')) {
    final pair = part.split('=');
    if (pair.length < 2) continue;
    await CookieManager.instance().setCookie(
      url: WebUri(url),
      name: pair[0].trim(),
      value: pair.sublist(1).join('=').trim(),
      domain: Uri.tryParse(url)?.host,
      path: '/',
    );
  }
}

/// Sync cookies the page collected back into [sourceUrl]'s jar
/// (merge, so a subset never wipes the saved login session).
Future<void> _syncHeadlessCookies(String url, String sourceUrl) async {
  try {
    final cookies =
        await CookieManager.instance().getCookies(url: WebUri(url));
    if (cookies.isEmpty) return;
    // Anti-bot fetch cookies belong to this source only and are
    // not login cookies: they must not leak into other sources
    // or bypass the source's cookie-jar toggle.
    _bookSourceHttp.mergeCookieString(
        url,
        cookies
            .where((c) => c.name.isNotEmpty)
            .map((c) => '${c.name}=${c.value}')
            .join('; '),
        sourceUrl: sourceUrl);
  } catch (_) {}
}

String? _decodeJsString(Object? value) {
  var text = value?.toString() ?? '';
  if (text.startsWith('"') && text.endsWith('"')) {
    try {
      text = jsonDecode(text) as String;
    } catch (_) {}
  }
  return (text.isEmpty || text == 'null') ? null : text;
}

Future<String?> _headlessWebViewFetch(
        String url, Map<String, String> headers, String sourceUrl) =>
    _serializedHeadless(
        () => _headlessWebViewFetchNow(url, headers, sourceUrl));

Future<String?> _headlessWebViewFetchNow(
    String url, Map<String, String> headers, String sourceUrl) async {
  final done = Completer<String?>();
  HeadlessInAppWebView? webView;
  var finishing = false;
  final webViewHeaders = _webViewHeaders(headers);
  Future<void> finish(InAppWebViewController controller) async {
    // onLoadStop and onReceivedError can both fire; run once.
    if (finishing || done.isCompleted) return;
    finishing = true;
    String? html;
    try {
      await _waitDomStable(controller);
      html = _decodeJsString(await controller.evaluateJavascript(
          source: 'document.documentElement.outerHTML'));
    } catch (_) {}
    await _syncHeadlessCookies(url, sourceUrl);
    if (!done.isCompleted) done.complete(html);
  }

  try {
    await _seedHeadlessCookies(url, sourceUrl);
  } catch (_) {}
  webView = HeadlessInAppWebView(
    initialUrlRequest: URLRequest(
      url: WebUri(url),
      headers: webViewHeaders,
    ),
    initialSettings: InAppWebViewSettings(
      javaScriptEnabled: true,
      domStorageEnabled: true,
      thirdPartyCookiesEnabled: true,
      userAgent: webViewHeaders['User-Agent'],
    ),
    onLoadStop: (controller, _) => finish(controller),
    onReceivedError: (controller, request, error) {
      if (request.isForMainFrame == true) finish(controller);
    },
  );
  try {
    await webView.run();
    return await done.future
        .timeout(const Duration(seconds: 20), onTimeout: () => null);
  } catch (_) {
    return null;
  } finally {
    try {
      await webView?.dispose();
    } catch (_) {}
  }
}

/// Load [url] seeded with [sourceUrl]'s login cookies, then poll
/// [script] in page context until it returns a non-empty string
/// (the script returns '' while the page's security SDK is not
/// ready yet). Serialised with every other headless fetch.
Future<String?> _headlessWebViewScriptFetch(String url,
        Map<String, String> headers, String sourceUrl, String script) =>
    _serializedHeadless(() async {
      final done = Completer<String?>();
      HeadlessInAppWebView? webView;
      var finishing = false;
      final webViewHeaders = _webViewHeaders(headers);
      Future<void> finish(InAppWebViewController controller) async {
        if (finishing || done.isCompleted) return;
        finishing = true;
        String? result;
        try {
          await _waitDomStable(controller);
          final deadline =
              DateTime.now().add(const Duration(seconds: 12));
          while (DateTime.now().isBefore(deadline)) {
            result = _decodeJsString(
                await controller.evaluateJavascript(source: script));
            if (result != null) break;
            await Future<void>.delayed(
                const Duration(milliseconds: 500));
          }
        } catch (_) {}
        await _syncHeadlessCookies(url, sourceUrl);
        if (!done.isCompleted) done.complete(result);
      }

      try {
        await _seedHeadlessCookies(url, sourceUrl);
      } catch (_) {}
      webView = HeadlessInAppWebView(
        initialUrlRequest: URLRequest(
          url: WebUri(url),
          headers: webViewHeaders,
        ),
        initialSettings: InAppWebViewSettings(
          javaScriptEnabled: true,
          domStorageEnabled: true,
          thirdPartyCookiesEnabled: true,
          userAgent: webViewHeaders['User-Agent'],
        ),
        onLoadStop: (controller, _) => finish(controller),
        onReceivedError: (controller, request, error) {
          if (request.isForMainFrame == true) finish(controller);
        },
      );
      try {
        await webView.run();
        return await done.future
            .timeout(const Duration(seconds: 25), onTimeout: () => null);
      } catch (_) {
        return null;
      } finally {
        try {
          await webView?.dispose();
        } catch (_) {}
      }
    });

/// Shared HTTP client (same cookie jar/throttle), e.g. for cover fetch.
final bookSourceHttp = _bookSourceHttp;

/// Shared JS engine. java.startBrowserAwait/startBrowser open the
/// in-app WebView login page (cookies sync back into [_bookSourceHttp])
/// instead of an external browser.
final bookSourceJsEngine = WebViewJsEngine(
  onToast: (m) => AnxToast.show(m),
  onAction: (action) async => bookSourceActionHandler?.call(action),
  http: _bookSourceHttp,
  onStartBrowser: (url, title, sourceUrl, userAgent) async {
    final context = navigatorKey.currentContext;
    if (context == null) return null;
    // Returns the final page HTML for java.startBrowserAwait.
    return Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => SourceLoginPage(
          url: url,
          title: title,
          sourceUrl: sourceUrl,
          userAgent: userAgent,
          http: _bookSourceHttp,
        ),
      ),
    );
  },
);

final bookSourceService = SourceService(
  http: _bookSourceHttp,
  // Share one SourceHttp so java.ajax uses the same cookie jar/throttle.
  jsEngine: bookSourceJsEngine,
);

/// Open the in-app login page for [source] directly (loginUrl is a URL).
Future<bool> openSourceLogin(BuildContext context, BookSource source) async {
  var saved = false;
  await Navigator.of(context).push<String>(
    MaterialPageRoute(
      builder: (_) => SourceLoginPage(
        url: source.loginUrl.trim(),
        source: source,
        http: _bookSourceHttp,
        onSaved: () => saved = true,
      ),
    ),
  );
  return saved;
}

/// Open the manual human-verification page for [source]: the same
/// in-app WebView as login (per-source cookie isolation, source UA,
/// cookies synced back into this source's jar and persisted), but
/// opened on the address that demanded verification ([url], falling
/// back to the login page, then the source home) so the user can
/// pass the captcha by hand. Returns true when new cookies were
/// saved during the visit.
Future<bool> openManualVerify(BuildContext context, BookSource source,
    {String? url}) async {
  final target = [url, source.loginUrl.trim(), source.bookSourceUrl]
      .firstWhere((u) => u != null && u.startsWith('http'),
          orElse: () => source.bookSourceUrl)!;
  var saved = false;
  await Navigator.of(context).push<String>(
    MaterialPageRoute(
      builder: (_) => SourceLoginPage(
        url: target,
        title: '手动验证 · ${source.bookSourceName}',
        hint: '在页面里完成人机验证（滑动/点选/输入验证码），'
            '看到正常页面后点右上角「完成」，验证状态会保存到该书源。',
        source: source,
        http: _bookSourceHttp,
        onSaved: () => saved = true,
      ),
    ),
  );
  return saved;
}

/// Captcha detected: ask first (a dialog, not a surprise WebView),
/// then open the manual-verification page. Returns true when the
/// user went through verification, so the caller can retry the
/// request that hit the wall.
Future<bool> promptManualVerify(BuildContext context, BookSource source,
    {String? url}) async {
  final go = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: const Text('需要人机验证'),
      content: Text('「${source.bookSourceName}」触发了验证码/人机验证。'
          '打开验证页面手动完成验证后，会自动重试刚才的请求。'),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialogContext, true),
          child: const Text('手动验证'),
        ),
      ],
    ),
  );
  if (go != true || !context.mounted) return false;
  await openManualVerify(context, source, url: url);
  return true;
}

void sourceToast(String message) => AnxToast.show(message);

/// Book result card shared by 找书 and 发现: cover, title, author /
/// kind / word count, source name, latest chapter and intro. The
/// whole card is one button for screen readers.
class SearchBookTile extends StatelessWidget {
  const SearchBookTile({super.key, required this.book, required this.onTap});
  final SearchBook book;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final meta = [
      if (book.author.isNotEmpty) book.author,
      if (book.kind.isNotEmpty) book.kind,
      if (book.wordCount.isNotEmpty) book.wordCount,
    ].join(' · ');
    final semanticLabel = [
      '《${book.name}》',
      if (book.author.isNotEmpty) '作者 ${book.author}',
      if (book.kind.isNotEmpty) book.kind,
      '来源 ${book.sourceName}',
      if (book.lastChapter.isNotEmpty) '最新 ${book.lastChapter}',
      '打开详情',
    ].join('，');
    return Padding(
      padding: const EdgeInsets.fromLTRB(
          WanxSpace.page, WanxSpace.xs, WanxSpace.page, WanxSpace.xs),
      child: Card(
        clipBehavior: Clip.antiAlias,
        child: Semantics(
          button: true,
          label: semanticLabel,
          onTap: onTap,
          child: ExcludeSemantics(
            child: InkWell(
              onTap: onTap,
              child: ConstrainedBox(
                constraints:
                    const BoxConstraints(minHeight: kWanxMinTouchTarget),
                child: Padding(
                  padding: const EdgeInsets.all(WanxSpace.md),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      WanxCover(
                        title: book.name,
                        imageUrl: book.coverUrl,
                        width: 52,
                        height: 72,
                      ),
                      const SizedBox(width: WanxSpace.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              book.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleMedium
                                  ?.copyWith(fontWeight: FontWeight.w700),
                            ),
                            if (meta.isNotEmpty) ...[
                              const SizedBox(height: 2),
                              Text(
                                meta,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant),
                              ),
                            ],
                            const SizedBox(height: WanxSpace.sm),
                            Wrap(
                              spacing: WanxSpace.sm,
                              runSpacing: WanxSpace.xs,
                              children: [
                                WanxStatusChip(
                                  label: book.sourceName,
                                  icon: Icons.rss_feed,
                                  tone: WanxTone.info,
                                ),
                                if (book.lastChapter.isNotEmpty)
                                  WanxStatusChip(
                                    label: '最新：${book.lastChapter}',
                                    icon: Icons.update,
                                  ),
                              ],
                            ),
                            if (book.intro.isNotEmpty) ...[
                              const SizedBox(height: WanxSpace.sm),
                              Text(
                                book.intro,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.bodySmall?.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                    height: 1.4),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: WanxSpace.xs),
                      Icon(Icons.chevron_right,
                          color: theme.colorScheme.onSurfaceVariant),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class EmptySourcesHint extends StatelessWidget {
  const EmptySourcesHint({super.key, required this.onManage});
  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    return WanxStateView(
      icon: Icons.travel_explore,
      title: '还没有书源',
      message: '导入 Legado 小说书源 JSON 后，就可以在这里找书、发现和下载到书架离线阅读。',
      primaryLabel: '去导入书源',
      onPrimary: onManage,
    );
  }
}
