// [book-source] Shared singletons + small widgets for book source pages.
import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/book_source/engine/webview_js_engine.dart';
import 'package:anx_reader/main.dart' show navigatorKey;
import 'package:anx_reader/page/book_source/source_login_page.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

final bookSourceDao = BookSourceDao();

/// Set by the explore page to receive java.searchBook/refreshExplore/
/// reLoginView actions from source scripts.
Future<void> Function(Map<String, dynamic> action)? bookSourceActionHandler;

final _bookSourceHttp = SourceHttp()
  ..webViewFetch = _headlessWebViewFetch;

/// Headless WebView fetch for webView-flagged URLs and anti-bot stub
/// fallback: loads the page like a browser (JS, cookies), waits for
/// load, syncs cookies back into the shared jar, returns outerHTML.
Future<String?> _headlessWebViewFetch(
    String url, Map<String, String> headers, String sourceUrl) async {
  final done = Completer<String?>();
  HeadlessInAppWebView? webView;
  Future<void> finish(InAppWebViewController controller) async {
    if (done.isCompleted) return;
    String? html;
    try {
      // Give JS-rendered lists a moment after load stop.
      await Future.delayed(const Duration(milliseconds: 800));
      final value = await controller.evaluateJavascript(
          source: 'document.documentElement.outerHTML');
      var text = value?.toString() ?? '';
      if (text.startsWith('"') && text.endsWith('"')) {
        try {
          text = jsonDecode(text) as String;
        } catch (_) {}
      }
      if (text.isNotEmpty && text != 'null') html = text;
    } catch (_) {}
    try {
      final cookies =
          await CookieManager.instance().getCookies(url: WebUri(url));
      if (cookies.isNotEmpty) {
        // Anti-bot fetch cookies belong to this source only and are
        // not login cookies: they must not leak into other sources
        // or bypass the source's cookie-jar toggle.
        _bookSourceHttp.setCookieString(
            url,
            cookies
                .where((c) => c.name.isNotEmpty)
                .map((c) => '${c.name}=${c.value}')
                .join('; '),
            sourceUrl: sourceUrl);
      }
    } catch (_) {}
    if (!done.isCompleted) done.complete(html);
  }

  webView = HeadlessInAppWebView(
    initialUrlRequest: URLRequest(
      url: WebUri(url),
      headers: {
        'User-Agent': SourceHttp.defaultUa,
        if (headers['Referer'] != null) 'Referer': headers['Referer']!,
        if (headers['Cookie'] != null) 'Cookie': headers['Cookie']!,
      },
    ),
    initialSettings: InAppWebViewSettings(
      javaScriptEnabled: true,
      userAgent: SourceHttp.defaultUa,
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
      await webView.dispose();
    } catch (_) {}
  }
}

/// Shared HTTP client (same cookie jar/throttle), e.g. for cover fetch.
final bookSourceHttp = _bookSourceHttp;

/// Shared JS engine. java.startBrowserAwait/startBrowser open the
/// in-app WebView login page (cookies sync back into [_bookSourceHttp])
/// instead of an external browser.
final bookSourceJsEngine = WebViewJsEngine(
  onToast: (m) => AnxToast.show(m),
  onAction: (action) async => bookSourceActionHandler?.call(action),
  http: _bookSourceHttp,
  onStartBrowser: (url, title) async {
    final context = navigatorKey.currentContext;
    if (context == null) return null;
    // Returns the final page HTML for java.startBrowserAwait.
    return Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => SourceLoginPage(
          url: url,
          title: title,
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
Future<void> openSourceLogin(BuildContext context, BookSource source) async {
  await Navigator.of(context).push<String>(
    MaterialPageRoute(
      builder: (_) => SourceLoginPage(
        url: source.loginUrl.trim(),
        source: source,
        http: _bookSourceHttp,
      ),
    ),
  );
}

void sourceToast(String message) => AnxToast.show(message);

class SearchBookTile extends StatelessWidget {
  const SearchBookTile({super.key, required this.book, required this.onTap});
  final SearchBook book;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final subtitle = [
      if (book.author.isNotEmpty) book.author,
      if (book.kind.isNotEmpty) book.kind,
      if (book.wordCount.isNotEmpty) book.wordCount,
      book.sourceName,
    ].join(' · ');
    return ListTile(
      leading: book.coverUrl.isEmpty
          ? const SizedBox(
              width: 40, height: 56, child: Icon(Icons.menu_book_outlined))
          : Image.network(
              book.coverUrl,
              width: 40,
              height: 56,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const SizedBox(
                  width: 40,
                  height: 56,
                  child: Icon(Icons.menu_book_outlined)),
            ),
      title: Text(book.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        book.intro.isEmpty ? subtitle : '$subtitle\n${book.intro}',
        maxLines: 3,
        overflow: TextOverflow.ellipsis,
      ),
      isThreeLine: book.intro.isNotEmpty,
      onTap: onTap,
    );
  }
}

class EmptySourcesHint extends StatelessWidget {
  const EmptySourcesHint({super.key, required this.onManage});
  final VoidCallback onManage;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.travel_explore, size: 56),
          const SizedBox(height: 12),
          const Text('还没有书源，先导入 Legado 小说书源 JSON'),
          const SizedBox(height: 12),
          FilledButton(onPressed: onManage, child: const Text('去导入书源')),
        ],
      ),
    );
  }
}
