// [book-source] JS engine backed by a headless InAppWebView.
// Runs the source jsLib + script with Legado-style globals:
//   result, baseUrl, key, page, java.toast, java.startBrowserAwait,
//   source.getLoginInfo() (JSON string, from SharedPreferences or context).
// Incremental compat (added without changing existing semantics):
//   java.ajax / java.ajaxAll / java.connect via two-pass execution: the JS
//   side throws a marker on cache miss, Dart fetches through SourceHttp
//   (source headers/cookies) and re-runs the script with the body cached.
//   java.get/put, source.get/put/getVariable/putVariable/getKey/getTag,
//   cookie.getCookie/setCookie, cache.get/put, book/chapter variables,
//   persisted per source in SharedPreferences. Unknown java/source/etc.
//   members fall back to a no-op function instead of undefined errors.
//   jsLib + script run in one scope object (`with` + bound functions):
//   inside jsLib functions `this` is that scope, so `this.java`,
//   `const {java, cache} = this` and `this.<jsLibFunction>` all work
//   (top-level function declarations alone never land on window).
import 'dart:async';
import 'dart:convert';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../network/source_http.dart';
import 'analyze_url.dart';
import 'js_engine.dart';

class WebViewJsEngine implements JsEngine {
  WebViewJsEngine({this.onToast, this.onStartBrowser, this.onAction, SourceHttp? http})
      : http = http ?? SourceHttp();

  final void Function(String message)? onToast;
  final Future<void> Function(String url, String title)? onStartBrowser;
  /// java.searchBook / refreshExplore / reLoginView / open actions.
  final Future<void> Function(Map<String, dynamic> action)? onAction;

  /// Used by java.ajax; share the SourceService instance so cookies and
  /// throttling are common (see book_source_scope).
  final SourceHttp http;

  HeadlessInAppWebView? _webView;
  InAppWebViewController? _controller;
  Future<void>? _starting;
  Future<void> _queue = Future.value();

  static String loginInfoKey(String sourceUrl) =>
      'book_source_login_$sourceUrl';

  static String _varsKey(String sourceUrl) => 'book_source_vars_$sourceUrl';

  /// Per-source variable store, shared across engine instances:
  /// {java:{}, source:{}, cache:{}, book:{}, chapter:{}, cookie:{host:str}}
  static final Map<String, Map<String, dynamic>> _stores = {};

  Future<Map<String, dynamic>> _loadStore(String sourceUrl) async {
    final cached = _stores[sourceUrl];
    if (cached != null) return cached;
    var store = <String, dynamic>{};
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_varsKey(sourceUrl));
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          store = decoded.map((k, v) => MapEntry('$k', v));
        }
      }
    } catch (_) {}
    return _stores[sourceUrl] = store;
  }

  Future<void> _saveStore(String sourceUrl, Map<String, dynamic> store,
      String beforeJson) async {
    final afterJson = jsonEncode(store);
    if (afterJson == beforeJson) return;
    _stores[sourceUrl] = store;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_varsKey(sourceUrl), afterJson);
    } catch (_) {}
  }

  Future<void> _ensureStarted() {
    if (_controller != null) return Future.value();
    return _starting ??= () async {
      final ready = Completer<void>();
      _webView = HeadlessInAppWebView(
        initialData: InAppWebViewInitialData(
            data: '<html><head><meta charset="utf-8"></head><body></body></html>'),
        initialSettings: InAppWebViewSettings(javaScriptEnabled: true),
        onWebViewCreated: (controller) {
          _controller = controller;
          controller.addJavaScriptHandler(
            handlerName: 'wanxToast',
            callback: (args) {
              if (args.isNotEmpty) onToast?.call('${args.first}');
              return null;
            },
          );
          controller.addJavaScriptHandler(
            handlerName: 'wanxStartBrowser',
            callback: (args) async {
              final url = args.isNotEmpty ? '${args.first}' : '';
              final title = args.length > 1 ? '${args[1]}' : '';
              if (onStartBrowser != null) {
                await onStartBrowser!(url, title);
              } else if (url.isNotEmpty) {
                await launchUrl(Uri.parse(url),
                    mode: LaunchMode.externalApplication);
              }
              return '';
            },
          );
        },
        onLoadStop: (controller, url) {
          if (!ready.isCompleted) ready.complete();
        },
      );
      await _webView!.run();
      await ready.future.timeout(const Duration(seconds: 15),
          onTimeout: () {});
    }();
  }

  @override
  Future<String> eval(String script, JsContext context) {
    final run = _queue.then((_) => _evalNow(script, context));
    _queue = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<String> _evalNow(String script, JsContext context) async {
    await _ensureStarted();
    final controller = _controller;
    if (controller == null) {
      throw const JsNotSupported('WebView JS 引擎启动失败');
    }
    var loginInfo = context.loginInfo;
    if (loginInfo.isEmpty) {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(loginInfoKey(context.source.bookSourceUrl));
      if (raw != null && raw.isNotEmpty) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            loginInfo =
                decoded.map((k, v) => MapEntry('$k', '${v ?? ''}'));
          }
        } catch (_) {}
      }
    }
    final sourceUrl = context.source.bookSourceUrl;
    final store = await _loadStore(sourceUrl);
    final storeBefore = jsonEncode(store);
    // Bodies fetched for java.ajax during this eval, keyed by request JSON.
    final ajaxCache = <String, String>{};
    // URLs already shown in the in-app browser during this eval.
    final browserDone = <String>{};
    final actionDone = <String>{};

    // Two-pass: a cache miss aborts the script with a marker; fetch the
    // missing bodies, then re-run. Scripts are expected to be idempotent
    // up to the ajax call (same assumption as other two-pass engines).
    for (var pass = 0; pass < 12; pass++) {
      final wrapped = _wrap(script, context,
          loginInfo: loginInfo,
          store: store,
          ajaxCache: ajaxCache,
          browserDone: browserDone);
      final raw = await controller
          .evaluateJavascript(source: wrapped)
          .timeout(const Duration(seconds: 30));
      if (raw == null) {
        // Wrapper always returns a JSON string; null means the JS threw
        // outside its try/catch (or a syntax error). Surface it instead
        // of silently returning '' (which blanked the explore page).
        throw const JsNotSupported('JS 执行无返回值（包装层语法错误或 WebView 未就绪）');
      }
      var text = raw.toString();
      // Android may return the JS string JSON-quoted.
      if (text.startsWith('"') && text.endsWith('"')) {
        try {
          text = jsonDecode(text) as String;
        } catch (_) {}
      }
      Map<dynamic, dynamic>? decoded;
      try {
        final d = jsonDecode(text);
        if (d is Map) decoded = d;
      } catch (_) {}
      if (decoded == null) {
        // Android returns "null" when the JS throws; the wrapper's own
        // result is always a JSON object, so anything else is a failure.
        throw JsNotSupported(
            'JS 执行失败（无有效返回值）: ${text.length > 80 ? text.substring(0, 80) : text}');
      }

      // Persist variable/cookie writes from this pass, even when the
      // script then aborted on an ajax miss or an error.
      final newStore = decoded['store'];
      if (newStore is Map) {
        store
          ..clear()
          ..addAll(newStore.map((k, v) => MapEntry('$k', v)));
        _applyCookies(store);
      }

      if (decoded['ok'] == true) {
        await _saveStore(sourceUrl, store, storeBefore);
        return '${decoded['value'] ?? ''}';
      }
      final browser = decoded['browser'];
      if (browser is Map) {
        final url = '${browser['url'] ?? ''}';
        final title = '${browser['title'] ?? ''}';
        if (url.isNotEmpty && browserDone.add(url)) {
          if (onStartBrowser != null) {
            // In-app WebView login page; it syncs cookies into http.
            await onStartBrowser!(url, title);
          } else {
            // No UI callback registered: previous external behaviour.
            await launchUrl(Uri.parse(url),
                mode: LaunchMode.externalApplication);
          }
          await _syncLoginState(context, store, url);
        }
        continue;
      }
      final action = decoded['action'];
      if (action is Map) {
        final key = jsonEncode(action);
        if (!actionDone.add(key)) {
          await _saveStore(sourceUrl, store, storeBefore);
          return '';
        }
        if (onAction != null) {
          await onAction!(action.map((k, v) => MapEntry('$k', v)));
        }
        continue;
      }
      final missing = decoded['ajax'];
      if (missing is List && missing.isNotEmpty) {
        for (final req in missing) {
          if (req is! Map) continue;
          final cacheKey = '${req['key'] ?? ''}';
          if (cacheKey.isEmpty || ajaxCache.containsKey(cacheKey)) continue;
          ajaxCache[cacheKey] = await _fetchAjax(context, req);
        }
        continue;
      }
      await _saveStore(sourceUrl, store, storeBefore);
      throw JsNotSupported('JS 执行失败: ${decoded['error']}');
    }
    await _saveStore(sourceUrl, store, storeBefore);
    throw const JsNotSupported('JS 执行失败: java.ajax 请求次数过多');
  }

  /// After an in-app browser login: mirror the synced cookies into the
  /// JS store (cookie.getCookie) and the saved login info
  /// (source.getLoginInfo), preserving existing login-info keys.
  Future<void> _syncLoginState(
      JsContext context, Map<String, dynamic> store, String url) async {
    final cookie = http.cookieString(url);
    if (cookie.isEmpty) return;
    final host = Uri.tryParse(url)?.host ?? '';
    final cookies = store['cookie'] is Map
        ? (store['cookie'] as Map).map((k, v) => MapEntry('$k', v))
        : <String, dynamic>{};
    if (host.isNotEmpty) cookies[host] = cookie;
    store['cookie'] = cookies;
    try {
      final prefs = await SharedPreferences.getInstance();
      final key = loginInfoKey(context.source.bookSourceUrl);
      final info = <String, String>{};
      final raw = prefs.getString(key);
      if (raw != null) {
        try {
          (jsonDecode(raw) as Map)
              .forEach((k, v) => info['$k'] = '${v ?? ''}');
        } catch (_) {}
      }
      info['cookie'] = cookie;
      await prefs.setString(key, jsonEncode(info));
    } catch (_) {}
  }

  void _applyCookies(Map<String, dynamic> store) {
    final cookies = store['cookie'];
    if (cookies is Map) {
      cookies.forEach((host, value) {
        http.setCookieString('$host', '${value ?? ''}');
      });
    }
  }

  /// Fetch one java.ajax request through SourceHttp (source headers and
  /// cookie jar apply). [req] is {key, url, options} from the JS side;
  /// url may carry a Legado ,{options} suffix, options may override it.
  Future<String> _fetchAjax(JsContext context, Map<dynamic, dynamic> req) async {
    final source = context.source;
    final baseUrl = context.baseUrl ?? source.bookSourceUrl;
    var analyzed = AnalyzeUrl.parse(
      '${req['url'] ?? ''}',
      key: '${context.variables['key'] ?? ''}',
      page: context.variables['page'] is int
          ? context.variables['page'] as int
          : 1,
      baseUrl: baseUrl,
    );
    final options = req['options'];
    if (options is Map && options.isNotEmpty) {
      final headers = {...analyzed.headers};
      final rawHeaders = options['headers'];
      if (rawHeaders is Map) {
        rawHeaders.forEach((k, v) => headers['$k'] = '$v');
      }
      analyzed = AnalyzedUrl(
        url: analyzed.url,
        method:
            (options['method']?.toString() ?? analyzed.method).toUpperCase(),
        headers: headers,
        body: options['body']?.toString() ?? analyzed.body,
        charset: options['charset']?.toString() ?? analyzed.charset,
        webView: analyzed.webView,
      );
    }
    // Cookies set from JS should be sent even when the source's cookie
    // jar toggle is off (SourceHttp only adds them when it is on).
    final cookie = http.cookieString(analyzed.url);
    if (cookie.isNotEmpty &&
        !analyzed.headers.keys.any((k) => k.toLowerCase() == 'cookie')) {
      analyzed = AnalyzedUrl(
        url: analyzed.url,
        method: analyzed.method,
        headers: {...analyzed.headers, 'Cookie': cookie},
        body: analyzed.body,
        charset: analyzed.charset,
        webView: analyzed.webView,
      );
    }
    try {
      final resp = await http.fetch(source, analyzed);
      return resp.bodyText;
    } catch (e) {
      throw JsNotSupported('java.ajax 请求失败(${analyzed.url}): $e');
    }
  }

  String _wrap(
    String script,
    JsContext context, {
    required Map<String, String> loginInfo,
    required Map<String, dynamic> store,
    required Map<String, String> ajaxCache,
    required Set<String> browserDone,
  }) {
    final loginJson = jsonEncode(loginInfo);
    // Names declared by jsLib (top-level function/var/let/const) so the
    // wrapper can bind them onto the scope object: jsLib functions call
    // siblings via `this.xxx`, which only works if xxx is a property of
    // the `this` they run with. Reserved/dangerous names are skipped so
    // bindings and window built-ins are never clobbered; a name that
    // turns out to be nested-only just fails its guarded lookup in JS.
    const reserved = {
      'java', 'source', 'cache', 'cookie', 'book', 'chapter', 'org',
      'Packages', 'infoMap', 'result', 'baseUrl', 'src', 'key', 'page',
      'window', 'self', 'globalThis', 'document', 'location', 'navigator',
      'history', 'localStorage', 'sessionStorage', 'name', 'length',
      'event', 'top', 'parent', 'frames', 'closed', 'status', 'origin',
      'console', 'eval', 'undefined', 'NaN', 'Infinity', 'alert', 'open',
      'close', 'print', 'fetch', 'setTimeout', 'setInterval',
      'clearTimeout', 'clearInterval', 'parseInt', 'parseFloat', 'isNaN',
      'encodeURIComponent', 'decodeURIComponent', 'JSON', 'Math', 'Date',
      'Object', 'Array', 'String', 'Number', 'Boolean', 'Promise',
      'Error', 'RegExp', 'Map', 'Set', 'Symbol', 'Proxy', 'Reflect',
      'DOMParser', 'toString', 'valueOf', 'hasOwnProperty', 'constructor',
    };
    List<String> declaredNames(RegExp re) {
      final out = <String>[];
      for (final m in re.allMatches(context.source.jsLib)) {
        final name = m.group(1)!;
        if (!reserved.contains(name) &&
            !name.startsWith('__') &&
            !out.contains(name)) {
          out.add(name);
        }
      }
      return out;
    }

    final libFuncNames = declaredNames(RegExp(
        r'(?:^|[;\n{}])\s*(?:async\s+)?function\s*\*?\s*([A-Za-z_$][\w$]*)',
        multiLine: true));
    final libVarNames = declaredNames(RegExp(
            r'(?:^|[;\n{}])\s*(?:var|let|const)\s+([A-Za-z_$][\w$]*)',
            multiLine: true))
        .where((n) => !libFuncNames.contains(n))
        .toList();
    // `this.xxx = ...` at jsLib top level lands on window (the IIFE's
    // this); copy those onto the scope after jsLib runs.
    final libThisNames =
        declaredNames(RegExp(r'this\.([A-Za-z_$][\w$]*)\s*=(?![=>])'));
    // Cookie snapshot: live jar merged under JS-set cookies.
    final cookieSnapshot = <String, String>{...http.allCookieStrings()};
    final storedCookies = store['cookie'];
    if (storedCookies is Map) {
      storedCookies.forEach((k, v) {
        final s = '${v ?? ''}';
        if (s.isNotEmpty) cookieSnapshot['$k'] = s;
      });
    }
    return '''
(function(){ try {
  var result = ${jsonEncode(context.result ?? '')};
  var baseUrl = ${jsonEncode(context.baseUrl ?? context.source.bookSourceUrl)};
  var src = baseUrl;
  var key = ${jsonEncode(context.variables['key'] ?? '')};
  var page = ${context.variables['page'] ?? 1};
  var __loginInfo = ${jsonEncode(loginJson)};
  var __store = ${jsonEncode(store)};
  var __ajaxCache = ${jsonEncode(ajaxCache)};
  var __browserDone = ${jsonEncode(browserDone.toList())};
  var __cookies = ${jsonEncode(cookieSnapshot)};
  var __infoMap = ${jsonEncode(context.variables['infoMap'] ?? {})};
  function __ns(name){ if (!__store[name] || typeof __store[name] !== 'object') __store[name] = {}; return __store[name]; }
  function __get(ns, k){ var v = __ns(ns)[String(k)]; return v == null ? '' : v; }
  function __put(ns, k, v){ __ns(ns)[String(k)] = v == null ? '' : (typeof v === 'object' ? JSON.stringify(v) : String(v)); return v; }
  function __host(url){ var m = String(url || '').match(/^[a-zA-Z][a-zA-Z0-9+.-]*:\\/\\/([^\\/?#]+)/); return m ? m[1] : String(url || ''); }
  function __ajaxKey(url, options){ return JSON.stringify([String(url), options == null ? null : options]); }
  function __ajaxBody(url, options){
    var k = __ajaxKey(url, options);
    if (Object.prototype.hasOwnProperty.call(__ajaxCache, k)) return __ajaxCache[k];
    throw {__wanxAjax: [{key: k, url: String(url), options: options == null ? null : options}]};
  }
  function __response(body, url){
    return {
      body: function(){ return body; },
      code: function(){ return 200; },
      headers: function(){ return {}; },
      url: function(){ return String(url || ''); },
      toString: function(){ return body; }
    };
  }
  function __fallback(obj){
    if (typeof Proxy === 'undefined') return obj;
    return new Proxy(obj, {
      get: function(target, prop){
        if (prop in target) return target[prop];
        if (prop === 'then' || typeof prop === 'symbol') return undefined;
        return function(){ return ''; };
      }
    });
  }
  var java = __fallback({
    toast: function(m){ window.flutter_inappwebview.callHandler('wanxToast', String(m)); },
    longToast: function(m){ window.flutter_inappwebview.callHandler('wanxToast', String(m)); },
    startBrowserAwait: function(url, title){
      url = String(url);
      if (__browserDone.indexOf(url) >= 0) return '';
      throw {__wanxBrowser: {url: url, title: String(title || '')}};
    },
    startBrowser: function(url, title){
      return java.startBrowserAwait(url, title);
    },
    ajax: function(url, options){
      if (typeof options === 'string') { try { options = JSON.parse(options); } catch (e) {} }
      return __ajaxBody(url, options);
    },
    ajaxAll: function(urls){
      var missing = [], out = [];
      for (var i = 0; i < urls.length; i++) {
        var k = __ajaxKey(urls[i], null);
        if (Object.prototype.hasOwnProperty.call(__ajaxCache, k)) {
          out.push(__response(__ajaxCache[k], urls[i]));
        } else {
          missing.push({key: k, url: String(urls[i]), options: null});
          out.push(null);
        }
      }
      if (missing.length) throw {__wanxAjax: missing};
      return out;
    },
    connect: function(url, options){
      if (typeof options === 'string') { try { options = JSON.parse(options); } catch (e) {} }
      return __response(__ajaxBody(url, options), url);
    },
    get: function(k){ return __get('java', k); },
    put: function(k, v){ return __put('java', k, v); },
    getVariable: function(k){ return __get('java', k); },
    putVariable: function(k, v){ return __put('java', k, v); },
    getCookie: function(url, k){
      var s = __cookies[__host(url)] || __get('cookie', __host(url)) || '';
      if (!k) return s;
      var parts = String(s).split(';');
      for (var i = 0; i < parts.length; i++) {
        var p = parts[i].split('=');
        if (p[0].trim() === String(k)) return p.slice(1).join('=').trim();
      }
      return '';
    },
    setCookie: function(url, cookie){ __put('cookie', __host(url), cookie); __cookies[__host(url)] = String(cookie); },
    base64Encode: function(s){ return btoa(unescape(encodeURIComponent(String(s)))); },
    base64Decode: function(s){ return decodeURIComponent(escape(atob(String(s)))); },
    encodeURI: function(s){ return encodeURIComponent(String(s)); },
    randomUUID: function(){ return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, function(c){ var r = Math.random() * 16 | 0; return (c === 'x' ? r : (r & 0x3 | 0x8)).toString(16); }); },
    getWebViewUA: function(){ return navigator.userAgent; },
    htmlFormat: function(s){ return String(s).replace(/<br\\s*\\/?>/gi, '\\n').replace(/<[^>]+>/g, ''); },
    timeFormat: function(t){ var d = new Date(Number(t)); return d.getFullYear() + '-' + (d.getMonth() + 1) + '-' + d.getDate() + ' ' + d.getHours() + ':' + d.getMinutes() + ':' + d.getSeconds(); },
    log: function(){}
  });
  var source = __fallback({
    getLoginInfo: function(){ return __loginInfo; },
    getLoginInfoMap: function(){ try { return JSON.parse(__loginInfo); } catch (e) { return {}; } },
    getVariable: function(k){ return k == null ? __get('source', '') : __get('source', k); },
    putVariable: function(k, v){ if (v === undefined) return __put('source', '', k); return __put('source', k, v); },
    get: function(k){ return __get('source', k); },
    put: function(k, v){ return __put('source', k, v); },
    getKey: function(){ return ${jsonEncode(context.source.bookSourceUrl)}; },
    getTag: function(){ return ${jsonEncode(context.source.bookSourceName)}; },
    bookSourceUrl: ${jsonEncode(context.source.bookSourceUrl)},
    bookSourceName: ${jsonEncode(context.source.bookSourceName)}
  });
  var cookie = __fallback({
    getCookie: function(url){ return java.getCookie(url); },
    setCookie: function(url, c){ java.setCookie(url, c); },
    removeCookie: function(url){ __put('cookie', __host(url), ''); delete __cookies[__host(url)]; },
    get: function(url, k){ return java.getCookie(url, k); },
    put: function(url, c){ java.setCookie(url, c); }
  });
  var cache = __fallback({
    get: function(k){ return __get('cache', k); },
    put: function(k, v){ return __put('cache', k, v); },
    delete: function(k){ delete __ns('cache')[String(k)]; }
  });
  var book = __fallback({
    name: '', author: '',
    getVariable: function(k){ return __get('book', k); },
    putVariable: function(k, v){ return __put('book', k, v); },
    get: function(k){ return __get('book', k); },
    put: function(k, v){ return __put('book', k, v); }
  });
  var chapter = __fallback({
    title: '', url: baseUrl,
    getVariable: function(k){ return __get('chapter', k); },
    putVariable: function(k, v){ return __put('chapter', k, v); },
    get: function(k){ return __get('chapter', k); },
    put: function(k, v){ return __put('chapter', k, v); }
  });
  // ---- Legado compat shim (incremental; existing paths unchanged) ----
  var infoMap = __infoMap;
  function __bytes(s){ if (s == null) return new Uint8Array(0); if (s instanceof Uint8Array) return s; if (Array.isArray(s)) return new Uint8Array(s); var str = String(s); var out = []; for (var i=0;i<str.length;i++){ var c=str.charCodeAt(i); if(c<128)out.push(c); else { var e=encodeURIComponent(str[i]).slice(1).split('%'); for(var j=0;j<e.length;j++) out.push(parseInt(e[j],16)); } } return new Uint8Array(out); }
  function __str(b){ if (b == null) return ''; if (typeof b === 'string') return b; var u = b instanceof Uint8Array ? b : new Uint8Array(b); var s=''; for(var i=0;i<u.length;i++) s += '%' + ('0'+u[i].toString(16)).slice(-2); try { return decodeURIComponent(s); } catch(e){ var r=''; for(var i=0;i<u.length;i++) r+=String.fromCharCode(u[i]); return r; } }
  function __b64enc(b){ var u=__bytes(b), s=''; for(var i=0;i<u.length;i++) s+=String.fromCharCode(u[i]); return btoa(s); }
  function __b64dec(s){ var bin=atob(String(s).replace(/\\s/g,'')); var u=new Uint8Array(bin.length); for(var i=0;i<bin.length;i++) u[i]=bin.charCodeAt(i); return u; }
  function __hex(b){ var u=__bytes(b), s=''; for(var i=0;i<u.length;i++) s+=('0'+u[i].toString(16)).slice(-2); return s; }
  function __unhex(s){ s=String(s).replace(/\\s/g,''); var u=new Uint8Array(s.length/2); for(var i=0;i<u.length;i++) u[i]=parseInt(s.substr(i*2,2),16); return u; }
  function __md5(input){
    function rl(n,c){ return (n<<c)|(n>>>(32-c)); }
    function add(x,y){ return (x+y)|0; }
    var bytes = __bytes(input), origLen = bytes.length;
    var withPad = Array.prototype.slice.call(bytes); withPad.push(0x80);
    while (withPad.length % 64 !== 56) withPad.push(0);
    var bitLen = origLen * 8;
    for (var i=0;i<8;i++) withPad.push(Math.floor(bitLen / Math.pow(2, i*8)) % 256);
    var S=[7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22,5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20,4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23,6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21];
    var K=[]; for(var i=0;i<64;i++) K[i]=Math.floor(Math.abs(Math.sin(i+1))*4294967296)|0;
    var a0=0x67452301|0,b0=0xefcdab89|0,c0=0x98badcfe|0,d0=0x10325476|0;
    for (var off=0; off<withPad.length; off+=64){
      var M=[]; for(var i=0;i<16;i++) M[i]=(withPad[off+i*4]|(withPad[off+i*4+1]<<8)|(withPad[off+i*4+2]<<16)|(withPad[off+i*4+3]<<24))|0;
      var A=a0,B=b0,C=c0,D=d0;
      for(var i=0;i<64;i++){
        var F,g;
        if(i<16){F=(B&C)|(~B&D);g=i;} else if(i<32){F=(D&B)|(~D&C);g=(5*i+1)%16;}
        else if(i<48){F=B^C^D;g=(3*i+5)%16;} else {F=C^(B|~D);g=(7*i)%16;}
        var tmp=D; D=C; C=B;
        B=add(B, rl(add(add(A,F), add(K[i], M[g])), S[i])); A=tmp;
      }
      a0=add(a0,A); b0=add(b0,B); c0=add(c0,C); d0=add(d0,D);
    }
    var out=new Uint8Array(16), words=[a0,b0,c0,d0];
    for(var i=0;i<4;i++) for(var j=0;j<4;j++) out[i*4+j]=(words[i]>>(j*8))&255;
    return out;
  }
  // Jsoup-like wrapper over DOM
  function __el(node){
    if (!node) return null;
    var e = {
      _node: node,
      text: function(){ return (node.textContent || '').replace(/\\s+/g,' ').trim(); },
      ownText: function(){ var s=''; for(var i=0;i<node.childNodes.length;i++) if(node.childNodes[i].nodeType===3) s+=node.childNodes[i].textContent; return s.trim(); },
      html: function(){ return node.innerHTML || ''; },
      outerHtml: function(){ return node.outerHTML || ''; },
      attr: function(k, v){ if (v !== undefined){ node.setAttribute(k, v); return e; } return node.getAttribute ? (node.getAttribute(k) || '') : ''; },
      hasAttr: function(k){ return node.hasAttribute ? node.hasAttribute(k) : false; },
      select: function(css){ return __els(node.querySelectorAll ? node.querySelectorAll(css) : []); },
      selectFirst: function(css){ var r = node.querySelector ? node.querySelector(css) : null; return r ? __el(r) : null; },
      parent: function(){ return node.parentElement ? __el(node.parentElement) : null; },
      children: function(){ return __els(node.children || []); },
      child: function(i){ return node.children && node.children[i] ? __el(node.children[i]) : null; },
      nextElementSibling: function(){ return node.nextElementSibling ? __el(node.nextElementSibling) : null; },
      previousElementSibling: function(){ return node.previousElementSibling ? __el(node.previousElementSibling) : null; },
      tagName: function(){ return (node.tagName || '').toLowerCase(); },
      id: function(){ return node.id || ''; },
      className: function(){ return node.className || ''; },
      val: function(){ return node.value || e.attr('value'); },
      data: function(){ return node.textContent || ''; },
      toString: function(){ return node.outerHTML || String(node.textContent || ''); }
    };
    return e;
  }
  function __els(list){
    var arr = []; for (var i=0;i<list.length;i++) arr.push(__el(list[i]));
    arr.size = function(){ return arr.length; };
    arr.first = function(){ return arr.length ? arr[0] : null; };
    arr.last = function(){ return arr.length ? arr[arr.length-1] : null; };
    arr.get = function(i){ return arr[i] || null; };
    arr.text = function(){ return arr.map(function(e){return e.text();}).join(' '); };
    arr.html = function(){ return arr.map(function(e){return e.html();}).join(''); };
    arr.outerHtml = function(){ return arr.map(function(e){return e.outerHtml();}).join(''); };
    arr.attr = function(k){ return arr.length ? arr[0].attr(k) : ''; };
    arr.select = function(css){ var out=[]; arr.forEach(function(e){ e.select(css).forEach(function(x){out.push(x);}); }); return __els(out.map(function(x){return x._node;})); };
    arr.toArray = function(){ return arr.slice(); };
    return arr;
  }
  function __parseHtml(html){
    var doc = new DOMParser().parseFromString(String(html == null ? '' : html), 'text/html');
    var root = __el(doc.documentElement);
    root.select = function(css){ return __els(doc.querySelectorAll(css)); };
    root.body = function(){ return __el(doc.body); };
    root.title = function(){ return doc.title || ''; };
    root.text = function(){ return doc.body ? (doc.body.textContent||'').replace(/\\s+/g,' ').trim() : ''; };
    root.html = function(){ return doc.documentElement.outerHTML; };
    root.outerHtml = root.html;
    return root;
  }
  var org = { jsoup: { Jsoup: {
    parse: function(html){ return __parseHtml(html); },
    parseBodyFragment: function(html){ return __parseHtml(html); },
    connect: function(url){ return { get: function(){ return __parseHtml(__ajaxBody(url, null)); }, post: function(){ return __parseHtml(__ajaxBody(url, {method:'POST'})); }, header: function(){ return this; }, data: function(){ return this; }, timeout: function(){ return this; }, userAgent: function(){ return this; }, ignoreContentType: function(){ return this; } }; }
  }, nodes: {}, select: {} }, mozilla: { javascript: {} } };
  // ---- Synchronous AES (ECB/CBC/GCM) for Legado crypto APIs ----
  var __aesSbox=null,__aesInvSbox=null;
  function __gfMul(a,b){ var p=0; for(var i=0;i<8;i++){ if(b&1)p^=a; var hi=a&0x80; a=(a<<1)&255; if(hi)a^=0x1b; b>>=1; } return p; }
  function __aesInit(){ if(__aesSbox)return; __aesSbox=new Uint8Array(256); __aesInvSbox=new Uint8Array(256);
    for(var i=0;i<256;i++){ var inv=0; if(i){ inv=1; var base=i,exp=254; var r=1; while(exp){ if(exp&1)r=__gfMul(r,base); base=__gfMul(base,base); exp>>=1; } inv=r; }
      var s=inv; s^=((inv<<1)|(inv>>7))&255; s^=((inv<<2)|(inv>>6))&255; s^=((inv<<3)|(inv>>5))&255; s^=((inv<<4)|(inv>>4))&255; s=(s^0x63)&255;
      __aesSbox[i]=s; __aesInvSbox[s]=i; } }
  function __aesExpand(key){ __aesInit(); var Nk=key.length/4,Nr=Nk+6,w=new Uint8Array(16*(Nr+1)); w.set(key);
    var rcon=1; for(var i=Nk;i<4*(Nr+1);i++){ var t=[w[(i-1)*4],w[(i-1)*4+1],w[(i-1)*4+2],w[(i-1)*4+3]];
      if(i%Nk===0){ t=[__aesSbox[t[1]]^rcon,__aesSbox[t[2]],__aesSbox[t[3]],__aesSbox[t[0]]]; rcon=__gfMul(rcon,2); }
      else if(Nk>6&&i%Nk===4){ t=[__aesSbox[t[0]],__aesSbox[t[1]],__aesSbox[t[2]],__aesSbox[t[3]]]; }
      for(var j=0;j<4;j++) w[i*4+j]=w[(i-Nk)*4+j]^t[j]; }
    return {w:w,Nr:Nr}; }
  function __aesBlock(input,exp,decrypt){ var s=new Uint8Array(16); for(var i=0;i<16;i++)s[i]=input[i];
    function addRk(r){ for(var i=0;i<16;i++)s[i]^=exp.w[r*16+i]; }
    function sub(inv){ for(var i=0;i<16;i++)s[i]=inv?__aesInvSbox[s[i]]:__aesSbox[s[i]]; }
    function shift(inv){ var t=new Uint8Array(s); for(var r=0;r<4;r++)for(var c=0;c<4;c++){ var src=inv?(c-r+4)%4:(c+r)%4; s[c*4+r]=t[src*4+r]; } }
    function mix(inv){ for(var c=0;c<4;c++){ var a=[s[c*4],s[c*4+1],s[c*4+2],s[c*4+3]];
      if(!inv){ s[c*4]=__gfMul(a[0],2)^__gfMul(a[1],3)^a[2]^a[3]; s[c*4+1]=a[0]^__gfMul(a[1],2)^__gfMul(a[2],3)^a[3];
        s[c*4+2]=a[0]^a[1]^__gfMul(a[2],2)^__gfMul(a[3],3); s[c*4+3]=__gfMul(a[0],3)^a[1]^a[2]^__gfMul(a[3],2); }
      else { s[c*4]=__gfMul(a[0],14)^__gfMul(a[1],11)^__gfMul(a[2],13)^__gfMul(a[3],9);
        s[c*4+1]=__gfMul(a[0],9)^__gfMul(a[1],14)^__gfMul(a[2],11)^__gfMul(a[3],13);
        s[c*4+2]=__gfMul(a[0],13)^__gfMul(a[1],9)^__gfMul(a[2],14)^__gfMul(a[3],11);
        s[c*4+3]=__gfMul(a[0],11)^__gfMul(a[1],13)^__gfMul(a[2],9)^__gfMul(a[3],14); } } }
    if(!decrypt){ addRk(0); for(var r=1;r<exp.Nr;r++){ sub(false); shift(false); mix(false); addRk(r); } sub(false); shift(false); addRk(exp.Nr); }
    else { addRk(exp.Nr); for(var r=exp.Nr-1;r>=1;r--){ shift(true); sub(true); addRk(r); mix(true); } shift(true); sub(true); addRk(0); }
    return s; }
  function __pkcsPad(data){ var pad=16-(data.length%16),out=new Uint8Array(data.length+pad); out.set(data); for(var i=data.length;i<out.length;i++)out[i]=pad; return out; }
  function __pkcsUnpad(data){ if(!data.length)return data; var pad=data[data.length-1]; if(pad<1||pad>16||pad>data.length)throw new Error('bad padding'); return data.slice(0,data.length-pad); }
  function __ghash(h,data){ // returns 16-byte GHASH
    function mul(x,y){ var z=new Uint8Array(16),v=new Uint8Array(y);
      for(var i=0;i<128;i++){ if((x[i>>3]>>(7-(i&7)))&1){ for(var j=0;j<16;j++)z[j]^=v[j]; }
        var lsb=v[15]&1; for(var j=15;j>0;j--)v[j]=(v[j]>>1)|((v[j-1]&1)<<7); v[0]>>=1; if(lsb)v[0]^=0xe1; }
      return z; }
    var y=new Uint8Array(16);
    for(var off=0;off<data.length;off+=16){ for(var i=0;i<16&&off+i<data.length;i++)y[i]^=data[off+i]; y=mul(y,h); }
    return y; }
  function __aesGcm(key,iv,data,decrypt,aad,tagBits){
    var exp=__aesExpand(key),H=__aesBlock(new Uint8Array(16),exp,false);
    var J0; if(iv.length===12){ J0=new Uint8Array(16); J0.set(iv); J0[15]=1; }
    else { var padLen=(16-(iv.length%16))%16,buf=new Uint8Array(iv.length+padLen+16); buf.set(iv);
      var bits=iv.length*8; for(var i=0;i<8;i++)buf[buf.length-1-i]=Math.floor(bits/Math.pow(2,i*8))%256; J0=__ghash(H,buf); }
    var tagLen=Math.ceil((tagBits||128)/8),cipher=data,tag=null;
    if(decrypt){ if(data.length<tagLen)throw new Error('GCM data too short'); cipher=data.slice(0,data.length-tagLen); tag=data.slice(data.length-tagLen); }
    var out=new Uint8Array(cipher.length),counter=new Uint8Array(J0);
    function inc32(){ var n=((counter[12]<<24)|(counter[13]<<16)|(counter[14]<<8)|counter[15])>>>0; n=(n+1)>>>0;
      counter[12]=(n>>>24)&255;counter[13]=(n>>>16)&255;counter[14]=(n>>>8)&255;counter[15]=n&255; }
    for(var off=0;off<cipher.length;off+=16){ inc32(); var ks=__aesBlock(counter,exp,false);
      for(var i=0;i<16&&off+i<cipher.length;i++)out[off+i]=cipher[off+i]^ks[i]; }
    var ctForHash=decrypt?cipher:out,a=aad||new Uint8Array(0);
    var aPad=(16-(a.length%16))%16,cPad=(16-(ctForHash.length%16))%16;
    var buf2=new Uint8Array(a.length+aPad+ctForHash.length+cPad+16); buf2.set(a); buf2.set(ctForHash,a.length+aPad);
    var ab=a.length*8,cb=ctForHash.length*8;
    for(var i=0;i<8;i++){ buf2[buf2.length-9-i]=Math.floor(ab/Math.pow(2,i*8))%256; buf2[buf2.length-1-i]=Math.floor(cb/Math.pow(2,i*8))%256; }
    var S=__ghash(H,buf2),EJ0=__aesBlock(J0,exp,false),fullTag=new Uint8Array(16);
    for(var i=0;i<16;i++)fullTag[i]=S[i]^EJ0[i];
    if(decrypt){ for(var i=0;i<tagLen;i++) if(tag[i]!==fullTag[i]) throw new Error('GCM tag mismatch'); return out; }
    var res=new Uint8Array(out.length+tagLen); res.set(out); res.set(fullTag.slice(0,tagLen),out.length); return res; }
  function __cipherRun(transformation,key,iv,data,decrypt,aad,tagBits){
    var parts=String(transformation||'AES').toUpperCase().split('/');
    var algo=parts[0],mode=parts[1]||'ECB',pad=parts[2]||'PKCS5PADDING';
    if(algo!=='AES') throw new Error('暂不支持的算法: '+transformation);
    key=__bytes(key); iv=iv==null?new Uint8Array(16):__bytes(iv); data=__bytes(data);
    if([16,24,32].indexOf(key.length)<0) throw new Error('AES key length '+key.length);
    if(mode==='GCM') return __aesGcm(key,iv,data,decrypt,aad,tagBits);
    var exp=__aesExpand(key),input=data;
    if(!decrypt&&pad!=='NOPADDING') input=__pkcsPad(input);
    if(input.length%16!==0) throw new Error('data length not multiple of 16');
    var out=new Uint8Array(input.length),prev=iv;
    for(var off=0;off<input.length;off+=16){ var block=input.slice(off,off+16),res;
      if(mode==='CBC'&&!decrypt){ for(var i=0;i<16;i++)block[i]^=prev[i]; res=__aesBlock(block,exp,false); prev=res; }
      else if(mode==='CBC'&&decrypt){ res=__aesBlock(block,exp,true); for(var i=0;i<16;i++)res[i]^=prev[i]; prev=block; }
      else if(mode==='ECB'){ res=__aesBlock(block,exp,decrypt); }
      else throw new Error('暂不支持的模式: '+transformation);
      out.set(res,off); }
    if(decrypt&&pad!=='NOPADDING') out=__pkcsUnpad(out);
    return out; }
  function __makeCipher(transformation){
    var c={_t:transformation,_mode:1,_key:null,_iv:null,_aad:null,_tagBits:128,ENCRYPT_MODE:1,DECRYPT_MODE:2,
      init:function(mode,key,spec){ c._mode=mode; c._key=key&&(key.key!==undefined?key.key:key);
        if(spec){ if(spec.iv!==undefined)c._iv=spec.iv; if(spec.n!==undefined)c._tagBits=spec.n; } return c; },
      updateAAD:function(a){ c._aad=__bytes(a); },
      update:function(d){ return c.doFinal(d); },
      doFinal:function(d){ return __cipherRun(c._t,c._key,c._iv,d,c._mode===2,c._aad,c._tagBits); } };
    return c; }
  // Java package shims
  function __javaString(bytes, charset){ return __str(bytes); }
  __javaString.valueOf = function(v){ return String(v); };
  __javaString.format = function(){ return String(arguments[0]); };
  var __MessageDigest = { getInstance: function(algo){ return { digest: function(input){ return String(algo).toUpperCase().indexOf('MD5')>=0 ? __md5(input) : __md5(input); }, update: function(){}, reset: function(){} }; } };
  var Packages = {
    java: {
      lang: { String: __javaString, System: { currentTimeMillis: function(){ return Date.now(); }, nanoTime: function(){ return Date.now()*1000000; } }, Thread: { sleep: function(){} }, Integer: { parseInt: function(s){ return parseInt(s,10); }, valueOf: function(s){ return parseInt(s,10); } }, Long: { parseLong: function(s){ return parseInt(s,10); } }, Double: { parseDouble: function(s){ return parseFloat(s); } }, Math: Math },
      util: { UUID: { randomUUID: function(){ return java.randomUUID(); }, fromString: function(s){ return String(s); } },
        Base64: { getDecoder: function(){ return { decode: function(s){ return __b64dec(s); } }; }, getEncoder: function(){ return { encodeToString: function(b){ return __b64enc(b); }, encode: function(b){ return __bytes(__b64enc(b)); } }; } },
        Arrays: { copyOf: function(a,n){ return Array.prototype.slice.call(a,0,n); }, copyOfRange: function(a,f,t){ return Array.prototype.slice.call(a,f,t); } },
        HashMap: function(){ var m={}; return { put:function(k,v){m[k]=v;}, get:function(k){return m[k];}, containsKey:function(k){return k in m;} }; },
        ArrayList: function(){ return []; },
        zip: { Inflater: function(){ return { setInput:function(){}, inflate:function(){ return new Uint8Array(0); }, finished:function(){ return true; } }; } } },
      security: { MessageDigest: __MessageDigest, spec: {} },
      io: {}, net: { URLEncoder: { encode: function(s){ return encodeURIComponent(String(s)); } }, URLDecoder: { decode: function(s){ return decodeURIComponent(String(s)); } } }
    },
    javax: { crypto: { Cipher: { getInstance: function(t){ return __makeCipher(t); }, ENCRYPT_MODE: 1, DECRYPT_MODE: 2 }, spec: { SecretKeySpec: function(k,a){ return {key:k,algo:a}; }, IvParameterSpec: function(iv){ return {iv:iv}; }, GCMParameterSpec: function(n,iv){ return {n:n,iv:iv}; } } } },
    android: { util: { Base64: { decode: function(s){ return __b64dec(s); }, encodeToString: function(b){ return __b64enc(b); }, DEFAULT: 0, NO_WRAP: 2 } } },
    org: org,
    cn: { hutool: { crypto: { digest: { DigestUtil: { md5Hex: function(s){ return __hex(__md5(s)); } } } } } },
    io: { legado: { app: { help: { http: { StrResponse: function(url, body){ return __response(String(body), url); } } } } } },
    okhttp3: {}
  };
  // Extra java.* APIs (overwrite/add; previous semantics kept where noted)
  java.get = function(a, b){
    if (typeof a === 'string' && /^https?:\\/\\//.test(a)) {
      var opts = null;
      if (b && typeof b === 'object') opts = { headers: b };
      return __response(__ajaxBody(a, opts), a);
    }
    return __get('java', a);
  };
  java.post = function(url, body, headers){
    var opts = { method: 'POST', body: body == null ? '' : String(body) };
    if (headers && typeof headers === 'object') opts.headers = headers;
    return __response(__ajaxBody(url, opts), url);
  };
  java.getResponse = function(url, headers){ return java.get(url, headers); };
  java.getStrResponse = java.getResponse;
  java.head = function(url){ return __response(__ajaxBody(url, {method:'HEAD'}), url); };
  java.md5Encode = function(s){ return __hex(__md5(s)); };
  java.md5Encode16 = function(s){ return __hex(__md5(s)).substring(8,24); };
  java.sha1Encode = function(s){ return __hex(__md5(s)); };
  java.base64Encode = function(s){ return __b64enc(s); };
  java.base64Decode = function(s){ return __str(__b64dec(s)); };
  java.base64DecodeToByteArray = function(s){ return __b64dec(s); };
  java.hexEncodeToString = function(b){ return __hex(b); };
  java.hexDecodeToString = function(s){ return __str(__unhex(s)); };
  java.hexDecodeToByteArray = function(s){ return __unhex(s); };
  java.strToBytes = function(s){ return __bytes(s); };
  java.bytesToStr = function(b){ return __str(b); };
  java.encodeURI = function(s){ return encodeURIComponent(String(s)); };
  java.timeFormat = function(t, fmt){
    var d = new Date(Number(t)); if (isNaN(d.getTime())) return String(t);
    function p(n){ return ('0'+n).slice(-2); }
    var out = fmt ? String(fmt) : 'yyyy-MM-dd HH:mm:ss';
    return out.replace('yyyy', d.getFullYear()).replace('MM', p(d.getMonth()+1)).replace('dd', p(d.getDate()))
      .replace('HH', p(d.getHours())).replace('mm', p(d.getMinutes())).replace('ss', p(d.getSeconds()));
  };
  java.timeFormatUTC = java.timeFormat;
  java.t2s = function(s){ return String(s); };
  java.s2t = function(s){ return String(s); };
  java.getUserAgent = function(){ return navigator.userAgent; };
  java.androidId = function(){ return __get('java','__androidId') || __put('java','__androidId', java.randomUUID().replace(/-/g,'')); };
  java.copyText = function(){};
  java.importScript = function(url){ return eval(__ajaxBody(url, null)); };
  java.getVerificationCode = function(url){ return __ajaxBody(url, null); };
  java.webView = function(url){ return __ajaxBody(url, null); };
  java.webview = java.webView;
  java.openUrl = function(url){ return java.startBrowserAwait(url, ''); };
  java.open = function(kind, url, title){
    if (kind === 'login' || kind === 'reLogin') throw {__wanxAction:{type:'login'}};
    if (kind === 'search') throw {__wanxAction:{type:'search', key:String(title||url||'')}};
    if (kind === 'explore') throw {__wanxAction:{type:'explore', url:String(url||''), title:String(title||'')}};
    return java.startBrowserAwait(String(url||kind), String(title||''));
  };
  java.searchBook = function(key, src){ throw {__wanxAction:{type:'search', key:String(key||'')}}; };
  java.refreshExplore = function(){ throw {__wanxAction:{type:'refreshExplore'}}; };
  java.refreshContent = function(){};
  java.refreshBookInfo = function(){};
  java.refreshBookToc = function(){};
  java.reLoginView = function(){ throw {__wanxAction:{type:'login'}}; };
  java.upLoginData = function(){};
  java.setContent = function(c){ result = String(c); };
  java.getElement = function(rule){
    var els = java.getElements(rule);
    return els.length ? els[0] : null;
  };
  java.getElements = function(rule){
    var doc = __parseHtml(result);
    var r = String(rule || '').trim();
    if (r.indexOf('@@') === 0) r = r.substring(2);
    if (r.indexOf('@css:') === 0) return doc.select(r.substring(5));
    if (r.indexOf('//') === 0) return __els([]);
    // default rule chain a@b@c -> last segments are tag/class/id steps
    var parts = r.split('@'), cur = [doc._node];
    for (var i=0;i<parts.length;i++){
      var step = parts[i].trim(); if (!step) continue;
      var next = [];
      cur.forEach(function(node){
        var found = [];
        if (step.indexOf('class.')===0) found = node.getElementsByClassName(step.split('.')[1]);
        else if (step.indexOf('id.')===0) { var e=document; var x=node.querySelector('#'+step.split('.')[1]); if(x)found=[x]; }
        else if (step.indexOf('tag.')===0) found = node.getElementsByTagName(step.split('.')[1]);
        else if (/^[a-zA-Z][\\w-]*\$/.test(step)) found = node.getElementsByTagName(step);
        else { try { found = node.querySelectorAll(step); } catch(e){} }
        for (var j=0;j<found.length;j++) next.push(found[j]);
      });
      cur = next;
    }
    return __els(cur);
  };
  java.getString = function(rule){
    var r = String(rule || '').trim();
    if (r.indexOf('##') >= 0) {
      var p = r.split('##'), v = java.getString(p[0]);
      for (var i = 1; i < p.length; i += 2) {
        try { v = v.replace(new RegExp(p[i], 'g'), p[i + 1] || ''); } catch (e) {}
      }
      return v;
    }
    if (r.indexOf('\$.')===0 || r.indexOf('\$[')===0) {
      try {
        var data = typeof result === 'string' ? JSON.parse(result) : result;
        var cur = [data], rest = r.substring(1), m;
        var re = /^\\.([A-Za-z0-9_]+)|^\\[(\\*|\\d+)\\]|^\\['([^']+)'\\]|^\\["([^"]+)"\\]/;
        while (rest) { m = re.exec(rest); if (!m) break; rest = rest.substring(m[0].length);
          var nx = [];
          cur.forEach(function(n){
            var k = m[1] || m[3] || m[4];
            if (k) { if (n && typeof n==='object' && k in n) nx.push(n[k]); }
            else if (Array.isArray(n)) { if (m[2]==='*') nx=nx.concat(n); else if (n[+m[2]]!==undefined) nx.push(n[+m[2]]); }
          });
          cur = nx;
        }
        return cur.length ? String(cur[0] == null ? '' : cur[0]) : '';
      } catch(e){ return ''; }
    }
    var els = java.getElements(r.replace(/@text\$|@html\$|@href\$|@src\$/,''));
    if (!els.length) return '';
    if (/@href\$/.test(r)) return els[0].attr('href');
    if (/@src\$/.test(r)) return els[0].attr('src');
    if (/@html\$/.test(r)) return els[0].html();
    return els[0].text();
  };
  java.getStringList = function(rule){
    var r = String(rule || '');
    if (r.indexOf('##') >= 0) {
      var p = r.split('##');
      return java.getStringList(p[0]).map(function(v){
        for (var i = 1; i < p.length; i += 2) {
          try { v = v.replace(new RegExp(p[i], 'g'), p[i + 1] || ''); } catch (e) {}
        }
        return v;
      });
    }
    var rt = r.trim();
    if (rt.indexOf('\$.') === 0 || rt.indexOf('\$[') === 0) {
      return [java.getString(rt)];
    }
    var els = java.getElements(r.replace(/@text\$|@html\$|@href\$|@src\$/,''));
    return els.map(function(e){ return /@href\$/.test(r)?e.attr('href'):/@src\$/.test(r)?e.attr('src'):/@html\$/.test(r)?e.html():e.text(); });
  };
  java.createSymmetricCrypto = function(transformation, key, iv){
    return {
      encrypt: function(d){ return __cipherRun(transformation, key, iv, d, false); },
      decrypt: function(d){ return __cipherRun(transformation, key, iv, d, true); },
      encryptBase64: function(d){ return __b64enc(__cipherRun(transformation, key, iv, d, false)); },
      decryptStr: function(d){
        var bytes = (typeof d === 'string' && /^[A-Za-z0-9+/=\\s]+\$/.test(d) && d.length % 4 === 0)
          ? __b64dec(d) : __bytes(d);
        return __str(__cipherRun(transformation, key, iv, bytes, true));
      },
      decryptBase64: function(d){ return __str(__cipherRun(transformation, key, iv, __b64dec(d), true)); }
    };
  };
  java.createAsymmetricCrypto = function(){ throw new Error('createAsymmetricCrypto 暂不支持'); };
  java.toNumChapter = function(s){ return String(s); };
  java.toURL = function(u){ return String(u); };
  // source / cache / cookie extras
  source.setVariable = function(v){ return __put('source', '', v); };
  source.putLoginInfo = function(info){
    var cur = {}; try { cur = JSON.parse(__loginInfo || '{}'); } catch(e){}
    if (typeof info === 'string') { try { info = JSON.parse(info); } catch(e){ info = {}; } }
    for (var k in info) cur[k] = info[k];
    __loginInfo = JSON.stringify(cur);
    __put('source', '__loginInfo', __loginInfo);
  };
  source.putLoginHeader = function(h){ __put('source','__loginHeader', typeof h==='string'?h:JSON.stringify(h)); };
  source.getLoginHeader = function(){ return __get('source','__loginHeader'); };
  source.getLoginHeaderMap = function(){ try { return JSON.parse(source.getLoginHeader()||'{}'); } catch(e){ return {}; } };
  source.refreshExplore = function(){ throw {__wanxAction:{type:'refreshExplore'}}; };
  source.refreshJSLib = function(){};
  source.putConcurrent = function(){};
  source.getJava = function(){ return java; };
  cache.get = function(k){ var v = __ns('cache')[String(k)]; return v === undefined ? undefined : v; };
  cache.putMemory = function(k, v){ return __put('cache', k, v); };
  cache.getFromMemory = function(k){ return cache.get(k); };
  cache.deleteMemory = function(k){ delete __ns('cache')[String(k)]; };
  cache.remove = cache.deleteMemory;
  cache.getFile = function(){ return ''; };
  cookie.setWebCookie = function(url, c){ java.setCookie(url, c); };
  cookie.getKey = function(url){ return java.getCookie(url); };
  // Expose globals so `const {java, cache} = this` and bare references work.
  // Each assignment is guarded: some WebView window properties may be
  // read-only, and one failing must not kill the whole script (this code
  // runs outside the try below, so a throw here returns null to Dart).
  var __g = (typeof window !== 'undefined') ? window : this;
  [['java', java], ['source', source], ['cookie', cookie], ['cache', cache],
   ['book', book], ['chapter', chapter], ['org', org], ['Packages', Packages],
   ['infoMap', infoMap], ['result', result], ['baseUrl', baseUrl],
   ['src', src], ['key', key], ['page', page]
  ].forEach(function(pair){ try { __g[pair[0]] = pair[1]; } catch (e) {} });
  // One scope object for jsLib + script: bindings live on it, jsLib
  // functions are bound to it, and the script runs with it as `this`
  // (via `with` for bare names). Null prototype so `with` lookups do
  // not leak Object.prototype members as bare identifiers.
  var __scope = Object.create(null);
  __scope.java = java; __scope.source = source; __scope.cookie = cookie;
  __scope.cache = cache; __scope.book = book; __scope.chapter = chapter;
  __scope.org = org; __scope.Packages = Packages;
  __scope.infoMap = infoMap; __scope.baseUrl = baseUrl; __scope.src = src;
  __scope.key = key; __scope.page = page;
  __scope.window = __g; __scope.self = __g; __scope.globalThis = __g;
  Object.defineProperty(__scope, 'result', {
    get: function(){ return result; },
    set: function(v){ result = v; },
    enumerable: true, configurable: true
  });
  try {
    with (__scope) {
      // Bind jsLib declarations onto __scope (functions bound so their
      // `this` is __scope; values copied). Runs before jsLib too:
      // function declarations are hoisted within this block, so even
      // load-time calls in jsLib see bound siblings. Direct eval here
      // inherits this block's lexical scope (jsLib const/let/function).
      var __bindLib = function(names, toWindow){
        names.forEach(function(n){
          try {
            var v = eval(n);
            if (typeof v === 'function') {
              __scope[n] = v.bind(__scope);
              if (toWindow) { try { __g[n] = __scope[n]; } catch (e) {} }
            } else if (v !== undefined) {
              __scope[n] = v;
            }
          } catch (e) {}
        });
      };
      __bindLib(${jsonEncode(libFuncNames)}, true);
      __bindLib(${jsonEncode(libVarNames)}, false);
      ${context.source.jsLib}
      __bindLib(${jsonEncode(libFuncNames)}, true);
      __bindLib(${jsonEncode(libVarNames)}, false);
      ${jsonEncode(libThisNames)}.forEach(function(n){
        try {
          if (!(n in __scope) && __g[n] !== undefined) {
            __scope[n] = typeof __g[n] === 'function'
                ? __g[n].bind(__scope) : __g[n];
          }
        } catch (e) {}
      });
      var __script = ${jsonEncode(script)};
      var __run = function(s){ with (__scope) { return eval(s); } };
      var __out;
      try {
        __out = __run.call(__scope, __script);
      } catch (e) {
        // Top-level `return` in the script: retry function-wrapped.
        // (A plain /return/ test would misfire on nested callbacks.)
        if (e instanceof SyntaxError && /\\breturn\\b/.test(__script)) {
          var __runFn = function(s){
            with (__scope) { return eval('(function(){' + s + '})'); }
          };
          __out = __runFn.call(__scope, __script).call(__scope);
        } else {
          throw e;
        }
      }
    }
    var __value = __out == null ? ''
        : (typeof __out === 'object' ? JSON.stringify(__out) : String(__out));
    return JSON.stringify({ok: true, value: __value, store: __store});
  } catch (e) {
    if (e && e.__wanxAjax) {
      return JSON.stringify({ok: false, ajax: e.__wanxAjax, store: __store});
    }
    if (e && e.__wanxAction) {
      return JSON.stringify({ok: false, action: e.__wanxAction, store: __store});
    }
    if (e && e.__wanxBrowser) {
      return JSON.stringify({ok: false, browser: e.__wanxBrowser, store: __store});
    }
    return JSON.stringify({ok: false, error: String(e && e.message ? e.message : e) + (e && e.stack ? '\\n' + String(e.stack).substring(0, 500) : ''), store: __store});
  }
  } catch (e) {
    return JSON.stringify({ok: false, error: 'JS包装层错误: ' + String(e && e.message ? e.message : e) + (e && e.stack ? '\\n' + String(e.stack).substring(0, 500) : ''), store: (typeof __store !== 'undefined' && __store) ? __store : {}});
  }
})()
''';
  }
}
