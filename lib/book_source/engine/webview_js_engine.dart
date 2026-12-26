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
// Round 2 compat (same additive approach, one block before globals are
// exposed): real SHA-1/SHA-256/HMAC + MessageDigest/Mac, java.lang.String
// constructor + String.getBytes, pure-JS Inflater, richer getString /
// getStringList / getElements (JSONPath $..key/[-1]/[*], @@ chains with
// indexes/:contains/suffixes, basic XPath), source/book/chapter fields
// from context, header Map-like, cache files, CryptoJS subset,
// loginCheck result wrapping, setContent/result return fallback.
// Rhino first, WebView fallback: the same wrapper runs on the
// native Rhino channel (sync java.ajax, compiled jsLib) and
// only falls back for syntax Rhino cannot parse / missing
// browser APIs; ordinary script errors, native prelude/sealed
// errors, RHINO_CANCELLED / RHINO_TIMEOUT / RHINO_BUSY /
// RHINO_DUPLICATE_EVAL_ID surface as-is, never as a WebView
// retry that would repeat side effects. Cancel and
// deadline are a hard budget counted from enqueue (queue, slot,
// realm startup, login/action waiting, both engines, every
// fetch); work that outlives its eval is source-busy so the
// next same-source eval never runs concurrently with it.
import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../network/source_http.dart';
import 'chinese_convert.dart';
import 'analyze_url.dart';
import 'js_engine.dart';

class WebViewJsEngine implements JsEngine {
  WebViewJsEngine({this.onToast, this.onStartBrowser, this.onAction, SourceHttp? http})
      : http = http ?? SourceHttp() {
    _rhinoChannel.setMethodCallHandler((call) async {
      if (call.method == 'toast') {
        onToast?.call('${call.arguments}');
      } else if (call.method == 'httpStatus') {
        // Reverse call from Rhino sync ajax: real status of a
        // completed response, routed to that eval's observer.
        final args = call.arguments;
        if (args is Map) {
          final cb = _rhinoStatusByEvalId['${args['evalId'] ?? ''}'];
          final status = (args['status'] as num?)?.toInt() ?? 0;
          if (cb != null && status > 0) {
            try {
              cb(status, '${args['url'] ?? ''}',
                  (args['length'] as num?)?.toInt() ?? 0);
            } catch (_) {}
          }
        }
      } else if (call.method == 'cookies') {
        // Reverse call from Rhino ajax: raw Set-Cookie headers
        // (redirect hops included) for the per-source jar.
        _handleRhinoCookies(call.arguments);
      }
      return null;
    });
  }

  /// Native Rhino engine (Android): synchronous eval in a fresh
  /// scope per pass, Legado/MD3-style. The same wrapped script and
  /// JSON store/ajax-marker protocol run on both engines; WebView
  /// below is the fallback for syntax Rhino cannot parse and for
  /// platforms without the channel.
  static const MethodChannel _rhinoChannel =
      MethodChannel('com.wanx.reader.v2/rhino_js');
  bool _rhinoUnavailable = false;

  /// Resolved jsLib per source URL (JSON name->URL mappings are
  /// downloaded once and concatenated, Legado style).
  final Map<String, String> _libCache = {};

  /// Native eval sequence, for evalIds sent to Rhino.
  int _rhinoSeq = 0;

  /// Last known enabledCookieJar per bookSourceUrl, so the
  /// reverse 'cookies' call (which only carries sourceKey) can
  /// respect the source's jar toggle when merging Set-Cookie.
  final Map<String, bool> _rhinoCookieJarEnabledBySource = {};

  /// evalId -> bookSourceUrl for live/recent Rhino evals, as a
  /// fallback when a reverse 'cookies' call has no sourceKey.
  final Map<String, String> _rhinoSourceByEvalId = {};

  /// evalId -> HTTP status observer for live Rhino evals.
  final Map<String, void Function(int, String, int)>
      _rhinoStatusByEvalId = {};

  /// Set-Cookie updates already merged into the live jar from
  /// reverse calls during the current eval, kept so they can be
  /// re-applied after the wrapper store is applied (the store
  /// snapshot predates them and would otherwise clobber them).
  final Map<String, List<_RhinoCookieUpdate>> _pendingRhinoCookies = {};

  /// Cookie hosts seen per source (store keys, reverse calls,
  /// fetch write-back). Needed to snapshot the jar host by
  /// host: SourceHttp.allCookieStrings looks jars up by bare
  /// host, which parses with an empty Uri.host, so it cannot
  /// enumerate real host jars on its own.
  final Map<String, Set<String>> _knownCookieHostsBySource = {};

  /// Per-source work that outlived its eval: a Rhino eval the
  /// caller cancelled / timed out on, a wedged WebView script, an
  /// open login page or action. The eval that spawned it has
  /// already returned (cancel/timeout), but the work itself is
  /// still really running, so the next eval of the same source
  /// must wait for this future (bounded, see [_waitSourceIdle])
  /// instead of running concurrently with the zombie and racing
  /// its store/cookie writes.
  final Map<String, Future<void>> _sourceBusy = {};

  /// Queued + running evals per source, and the bounds on queue
  /// growth. Generous on purpose (batch source checking queues
  /// many sources at once); they exist so a wedged source cannot
  /// accumulate unbounded stale work, not to throttle normal use.
  final Map<String, int> _queuedPerSource = {};
  static const int _maxQueuedPerSource = 32;
  static const int _maxEvalWaiters = 256;

  /// How long a later same-source eval waits for zombie work
  /// before being rejected as busy (its own deadline / cancel
  /// usually fires first).
  static const Duration _maxBusyWait = Duration(seconds: 30);

  /// Browser-login / action waiting cap when the caller set no
  /// deadline (a caller deadline is absolute and wins). Login
  /// waiting extends the legacy budget, but not forever.
  static const Duration _maxLoginWait = Duration(minutes: 10);

  // ---- Caller cancellation / deadline (JsContext) ----------------
  // Hard budget: queue wait, slot wait, realm startup, login /
  // action waiting, Rhino + WebView execution and every fetch
  // (jsLib, two-pass java.ajax) race the cancel token and count
  // against the effective deadline (min of caller deadline and
  // the legacy 60s counted from enqueue). Cancellation always
  // surfaces as a dio cancel DioException (CancelToken.isCancel
  // recognises it), expiry as JsTimeoutException; neither is
  // ever wrapped into a plain script error or a WebView retry.

  static bool _isCancelled(JsContext context) =>
      context.cancelToken?.isCancelled ?? false;

  static DioException _cancelException(JsContext context) =>
      DioException(
        requestOptions: RequestOptions(
            path: context.baseUrl ?? context.source.bookSourceUrl),
        type: DioExceptionType.cancel,
        error: 'JS 执行已取消',
      );

  static void _throwIfCancelled(JsContext context) {
    if (_isCancelled(context)) throw _cancelException(context);
  }

  /// [deadline] is the eval's effective deadline when known;
  /// falls back to the caller's own deadline.
  static bool _isDeadlinePassed(JsContext context, [DateTime? deadline]) {
    final d = deadline ?? context.deadline;
    return d != null && !DateTime.now().isBefore(d);
  }

  /// Cancel wins over deadline: a caller that cancelled gets the
  /// recognisable cancel error even if the deadline also passed.
  static void _throwIfCancelledOrDeadline(JsContext context,
      [DateTime? deadline]) {
    _throwIfCancelled(context);
    if (_isDeadlinePassed(context, deadline)) {
      throw const JsTimeoutException(
          'JS 执行超时（已超过时限），已停止该书源脚本');
    }
  }

  /// Whether the caller bounded this eval (drives retry policy:
  /// bounded explore-style calls retry fetches once, legacy
  /// calls keep their retry count inside the hard budget).
  static bool _isBounded(JsContext context) =>
      context.cancelToken != null || context.deadline != null;

  /// Remaining budget for an HTTP fetch until the effective
  /// [deadline] (or the caller's deadline). Throws (cancel /
  /// timeout) instead of returning a non-positive budget, so a
  /// fetch is never started with no time to finish it.
  static Duration _fetchBudget(JsContext context, [DateTime? deadline]) {
    _throwIfCancelledOrDeadline(context, deadline);
    final d = deadline ?? context.deadline;
    if (d == null) {
      // No effective deadline known yet (should not happen on
      // the eval path): fall back to the legacy total budget.
      return const Duration(seconds: 60);
    }
    final remaining = d.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      throw const JsTimeoutException(
          'JS 执行超时（已超过时限），已停止该书源脚本');
    }
    return remaining;
  }

  /// Race [future] against the cancel token and [deadline]
  /// (effective deadline; the caller's when omitted). The
  /// underlying work is not aborted — [onAbort] receives it so
  /// the caller can register it as source-busy / ask the native
  /// side to cancel — but this eval exits promptly with the
  /// cancel / timeout error instead of waiting it out.
  Future<T> _raceAbort<T>(Future<T> future, JsContext context,
      {DateTime? deadline,
      void Function(Future<T> future)? onAbort}) async {
    final d = deadline ?? context.deadline;
    if (context.cancelToken == null && d == null) return future;
    try {
      _throwIfCancelledOrDeadline(context, d);
    } catch (_) {
      // Already aborted before the race started: the work is
      // nevertheless running, so register it exactly like a
      // mid-race abort and swallow its eventual error.
      unawaited(future.then((_) {}, onError: (_) {}));
      try {
        onAbort?.call(future);
      } catch (_) {}
      rethrow;
    }
    final done = Completer<T>();
    Timer? timer;
    var aborted = false;
    void abort() {
      if (done.isCompleted || aborted) return;
      aborted = true;
      try {
        onAbort?.call(future);
      } catch (_) {}
      if (_isCancelled(context)) {
        done.completeError(_cancelException(context));
      } else {
        done.completeError(const JsTimeoutException(
            'JS 执行超时（已超过时限），已停止该书源脚本'));
      }
    }

    future.then((v) {
      if (!done.isCompleted) done.complete(v);
    }, onError: (Object e, StackTrace s) {
      if (!done.isCompleted) done.completeError(e, s);
    });
    context.cancelToken?.whenCancel.then((_) => abort());
    if (d != null) {
      final remaining = d.difference(DateTime.now());
      timer = Timer(
          remaining.isNegative ? Duration.zero : remaining, abort);
    }
    try {
      return await done.future;
    } finally {
      timer?.cancel();
    }
  }

  /// Register [work] as still-running for [sourceUrl]; see
  /// [_sourceBusy]. Errors of the zombie are swallowed here —
  /// its own eval already reported cancel/timeout.
  void _registerSourceBusy(String sourceUrl, Future<dynamic> work) {
    final settled = work.then((_) {}, onError: (_) {});
    final existing = _sourceBusy[sourceUrl];
    final combined = existing == null
        ? settled
        : Future.wait([existing, settled]).then((_) {});
    _sourceBusy[sourceUrl] = combined;
    unawaited(combined.then((_) {
      if (identical(_sourceBusy[sourceUrl], combined)) {
        _sourceBusy.remove(sourceUrl);
      }
    }));
  }

  /// Wait (bounded by cancel / effective [deadline] /
  /// [_maxBusyWait]) for zombie work of this source to really
  /// finish. On expiry the eval is rejected as busy rather
  /// than running concurrently with the zombie.
  Future<void> _waitSourceIdle(
      String sourceUrl, JsContext context, DateTime deadline) async {
    var busy = _sourceBusy[sourceUrl];
    while (busy != null) {
      final cap = DateTime.now().add(_maxBusyWait);
      final waitUntil = cap.isBefore(deadline) ? cap : deadline;
      final settled = await _waitOrAbort(busy, context,
          deadline: waitUntil);
      if (!settled) {
        _throwIfCancelledOrDeadline(context, deadline);
        throw const JsSourceBusyException();
      }
      final next = _sourceBusy[sourceUrl];
      if (identical(next, busy)) {
        // Settled future still registered (removal callback not
        // run yet): treat as idle instead of looping on it. A
        // different future is new zombie work: wait for it too.
        _sourceBusy.remove(sourceUrl);
        busy = null;
      } else {
        busy = next;
      }
    }
  }

  // ---- Shared snapshots for Rhino bindings / ajax headers -------

  static int _pageValue(JsContext context) {
    final p = context.variables['page'];
    if (p is int) return p;
    if (p is num) return p.toInt();
    return int.tryParse('${p ?? ''}') ?? 1;
  }

  static String _stringVar(JsContext context, String name) {
    final v = context.variables[name];
    return v == null ? '' : '$v';
  }

  /// JSON / method-channel safe copy of arbitrary context data:
  /// maps get string keys, non-JSON leaves become strings, so a
  /// stray object in variables can never break _wrap's
  /// jsonEncode or the Rhino channel codec.
  static dynamic _jsonSafe(dynamic v) {
    if (v == null || v is num || v is bool || v is String) return v;
    if (v is Map) {
      return v.map((k, value) => MapEntry('$k', _jsonSafe(value)));
    }
    if (v is Iterable) return v.map(_jsonSafe).toList();
    return '$v';
  }

  /// Host key for cookie maps: lower-case, no port, no brackets
  /// (the Rhino protocol keys its cookie seed by bare host).
  static String _normalizeCookieHost(String raw) {
    var h = raw.trim().toLowerCase();
    if (h.contains('://')) {
      h = Uri.tryParse(h)?.host.toLowerCase() ?? h;
    }
    if (h.startsWith('[')) {
      final end = h.indexOf(']');
      if (end > 0) h = h.substring(1, end);
    } else if (h.contains(':')) {
      h = h.split(':').first;
    }
    return h;
  }

  /// URL form of a bare cookie host for SourceHttp's
  /// cookieString/setCookieString, which parse a URL (a bare
  /// host would parse with an empty Uri.host and key the jar
  /// by ''). IPv6 hosts need brackets.
  static String _cookieHostUrl(String host) =>
      host.contains(':') ? 'https://[$host]/' : 'https://$host/';

  static String _hostOfUrl(String? url) {
    if (url == null || url.trim().isEmpty) return '';
    final host = Uri.tryParse(url.trim())?.host ?? '';
    return host.isNotEmpty
        ? host.toLowerCase()
        : _normalizeCookieHost(url);
  }

  static Map<String, String> _parseCookiePairs(String header) {
    final out = <String, String>{};
    for (final part in header.split(';')) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      final name = part.substring(0, eq).trim();
      final value = part.substring(eq + 1).trim();
      if (name.isNotEmpty && value.isNotEmpty) out[name] = value;
    }
    return out;
  }

  static String _cookiePairsToString(Map<String, String> pairs) =>
      pairs.entries.map((e) => '${e.key}=${e.value}').join('; ');

  void _rememberCookieHost(String sourceKey, String host) {
    final h = _normalizeCookieHost(host);
    if (sourceKey.isEmpty || h.isEmpty) return;
    final hosts = _knownCookieHostsBySource.putIfAbsent(sourceKey, () => {});
    hosts.add(h);
    while (hosts.length > 512) {
      hosts.remove(hosts.first);
    }
  }

  /// Candidate cookie hosts for [context]: store cookie keys,
  /// source/baseUrl hosts, plus hosts remembered from reverse
  /// calls and fetch write-back.
  Set<String> _cookieHostsFor(
      JsContext context, Map<String, dynamic> store) {
    final hosts = <String>{
      ...?_knownCookieHostsBySource[context.source.bookSourceUrl],
    };
    final stored = store['cookie'];
    if (stored is Map) {
      for (final k in stored.keys) {
        final h = _normalizeCookieHost('$k');
        if (h.isNotEmpty) hosts.add(h);
      }
    }
    for (final url in [
      context.source.bookSourceUrl,
      context.baseUrl ?? '',
    ]) {
      final h = _hostOfUrl(url);
      if (h.isNotEmpty) hosts.add(h);
    }
    return hosts;
  }

  /// This source's live cookie jars as host (no port) -> cookie
  /// string, the Rhino eval 'cookies' seed. Only this source's
  /// jars are exposed; duplicate hosts (host / host:port keys)
  /// merge with the later jar winning per cookie name. Hosts
  /// are read individually by URL form (see
  /// [_knownCookieHostsBySource]); allCookieStrings is still
  /// consulted so a fixed enumeration there is picked up.
  Map<String, String> _rhinoCookieSnapshot(String sourceUrl,
      {Iterable<String> knownHosts = const []}) {
    final byHost = <String, Map<String, String>>{};
    void add(String host, String value) {
      final h = _normalizeCookieHost(host);
      if (h.isEmpty || value.isEmpty) return;
      byHost.putIfAbsent(h, () => {}).addAll(_parseCookiePairs(value));
      _rememberCookieHost(sourceUrl, h);
    }

    http.allCookieStrings(sourceUrl: sourceUrl).forEach(add);
    final candidates = <String>{
      ...?_knownCookieHostsBySource[sourceUrl],
      for (final h in knownHosts) _normalizeCookieHost(h),
    };
    for (final h in candidates) {
      if (h.isEmpty) continue;
      add(h, http.cookieString(_cookieHostUrl(h), sourceUrl: sourceUrl));
    }
    return {
      for (final e in byHost.entries)
        if (e.value.isNotEmpty) e.key: _cookiePairsToString(e.value),
    };
  }

  /// Cookie snapshot for scripts: JS-set cookies from the store
  /// under the live jar, so cookies a Dart java.ajax fetch just
  /// saved (Set-Cookie write-back) win over the store copy the
  /// previous pass returned. Hosts only in the store (jar off /
  /// not yet applied) are still exposed. Keys are bare hosts.
  Map<String, String> _cookieSnapshot(
      JsContext context, Map<String, dynamic> store) {
    final snapshot = <String, String>{};
    final stored = store['cookie'];
    if (stored is Map) {
      stored.forEach((k, v) {
        final s = '${v ?? ''}';
        final h = _normalizeCookieHost('$k');
        if (s.isNotEmpty && h.isNotEmpty) snapshot[h] = s;
      });
    }
    snapshot.addAll(_rhinoCookieSnapshot(context.source.bookSourceUrl,
        knownHosts: _cookieHostsFor(context, store)));
    return snapshot;
  }

  /// Mirror the live jar into the store's cookie namespace (jar
  /// wins per host) before a pass, so a stale store copy cannot
  /// clobber fresher jar cookies (reverse-call merges, Dart
  /// fetch write-back) when the returned store is applied.
  /// Store-only hosts (JS-set, jar off) are kept as-is.
  void _syncStoreCookiesFromJar(
      JsContext context, Map<String, dynamic> store,
      {Iterable<String> extraHosts = const []}) {
    final snapshot = _rhinoCookieSnapshot(context.source.bookSourceUrl,
        knownHosts: [..._cookieHostsFor(context, store), ...extraHosts]);
    if (snapshot.isEmpty) return;
    final cookies = store['cookie'] is Map
        ? (store['cookie'] as Map).map((k, v) => MapEntry('$k', v))
        : <String, dynamic>{};
    cookies.addAll(snapshot);
    store['cookie'] = cookies;
  }

  /// Per-host minimum ajax start interval for Rhino, mirroring
  /// SourceHttp._intervalFor: concurrentRate "100" = one request
  /// per 100ms, "30/5000" = 30 per 5000ms, never below the HTTP
  /// layer's minInterval (300ms by default, also the fallback
  /// when the rate is missing/unparseable). Capped at the
  /// native channel's 60s maximum.
  int _ajaxMinIntervalMs(JsContext context) {
    var base = http.minInterval.inMilliseconds;
    if (base <= 0) base = 300;
    int cap(int ms) => ms > 60000 ? 60000 : ms;
    final rate = context.source.concurrentRate.trim();
    if (rate.isEmpty) return cap(base);
    final parts = rate.split('/');
    final n = int.tryParse(parts.first.trim());
    if (n == null || n <= 0) return cap(base);
    final ms = parts.length > 1
        ? (int.tryParse(parts[1].trim()) ?? 0) ~/ n
        : n;
    return cap(ms > base ? ms : base);
  }

  /// Rhino abort/busy error code embedded in [text], if any.
  /// These verdicts must never fall back to WebView (the script
  /// was cancelled / timed out / never ran; a retry would repeat
  /// side effects or burn the budget again).
  static String? _rhinoErrorCodeIn(String text) {
    for (final code in const [
      'RHINO_CANCELLED',
      'RHINO_TIMEOUT',
      'RHINO_BUSY',
      'RHINO_DUPLICATE_EVAL_ID',
    ]) {
      if (text.contains(code)) return code;
    }
    return null;
  }

  static bool _isPastCookieExpires(String value) {
    final v = value.trim();
    try {
      return DateTime.parse(v).isBefore(DateTime.now());
    } catch (_) {}
    const months = {
      'jan': 1, 'feb': 2, 'mar': 3, 'apr': 4, 'may': 5, 'jun': 6,
      'jul': 7, 'aug': 8, 'sep': 9, 'oct': 10, 'nov': 11, 'dec': 12,
    };
    // RFC 1123 / RFC 850: Wed, 21 Oct 2015 07:28:00 GMT
    var m = RegExp(
            r'(\d{1,2})[ -](Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[ -](\d{2,4})[^\d]*(\d{2}):(\d{2}):(\d{2})',
            caseSensitive: false)
        .firstMatch(v);
    int day = 0, year = 0, hh = 0, mm = 0, ss = 0;
    int? month;
    if (m != null) {
      day = int.parse(m.group(1)!);
      month = months[m.group(2)!.toLowerCase()];
      year = int.parse(m.group(3)!);
      hh = int.parse(m.group(4)!);
      mm = int.parse(m.group(5)!);
      ss = int.parse(m.group(6)!);
    } else {
      // asctime: Wed Oct 21 07:28:00 2015
      m = RegExp(
              r'(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\s+(\d{1,2})\s+(\d{2}):(\d{2}):(\d{2})\s+(\d{4})',
              caseSensitive: false)
          .firstMatch(v);
      if (m == null) return false;
      month = months[m.group(1)!.toLowerCase()];
      day = int.parse(m.group(2)!);
      hh = int.parse(m.group(3)!);
      mm = int.parse(m.group(4)!);
      ss = int.parse(m.group(5)!);
      year = int.parse(m.group(6)!);
    }
    if (month == null) return false;
    if (year < 100) year += year < 70 ? 2000 : 1900;
    return DateTime.utc(year, month, day, hh, mm, ss)
        .isBefore(DateTime.now().toUtc());
  }

  /// Merge raw Set-Cookie headers into [sourceKey]'s jar for
  /// [host], honouring deletion (empty value, Max-Age<=0, past
  /// Expires) like SourceHttp._saveCookies. Respects the
  /// source's enabledCookieJar toggle: with the jar off nothing
  /// is persisted here (the native per-eval jar still applies
  /// the cookies to later ajax calls in the same eval).
  bool _mergeRhinoSetCookies(
      String sourceKey, String host, List<String> setCookies,
      {bool recordPending = false}) {
    if (_rhinoCookieJarEnabledBySource[sourceKey] != true) return false;
    final h = _normalizeCookieHost(host);
    if (h.isEmpty || setCookies.isEmpty) return false;
    final jar = _parseCookiePairs(
        http.cookieString(_cookieHostUrl(h), sourceUrl: sourceKey));
    for (final raw in setCookies) {
      final parts = raw.split(';');
      final eq = parts.first.indexOf('=');
      if (eq <= 0) continue;
      final name = parts.first.substring(0, eq).trim();
      if (name.isEmpty) continue;
      final value = parts.first.substring(eq + 1).trim();
      var delete = value.isEmpty;
      var domainRejected = false;
      for (final attr in parts.skip(1)) {
        final kv = attr.split('=');
        final attrName = kv.first.trim().toLowerCase();
        final attrValue =
            kv.length > 1 ? kv.sublist(1).join('=').trim() : '';
        if (attrName == 'domain' &&
            !SourceHttp.cookieDomainAllowed(h, attrValue)) {
          // Public-suffix / unrelated Domain: drop the cookie
          // entirely, same rule as SourceHttp and the native jar.
          domainRejected = true;
        } else if (attrName == 'max-age' &&
            (int.tryParse(attrValue) ?? 1) <= 0) {
          delete = true;
        } else if (attrName == 'expires' &&
            _isPastCookieExpires(attrValue)) {
          delete = true;
        }
      }
      if (domainRejected) {
        continue;
      } else if (delete) {
        jar.remove(name);
      } else {
        jar[name] = value;
      }
    }
    http.setCookieString(_cookieHostUrl(h), _cookiePairsToString(jar),
        sourceUrl: sourceKey);
    if (recordPending) {
      _pendingRhinoCookies
          .putIfAbsent(sourceKey, () => [])
          .add(_RhinoCookieUpdate(h, List.of(setCookies)));
    }
    return true;
  }

  /// Reverse 'cookies' call: {evalId, sourceKey, url, host,
  /// setCookies}. Merges into the per-source jar immediately
  /// (so a later pass/eval sees it even if this eval is already
  /// finishing) and records the update for re-application after
  /// the wrapper store is applied.
  void _handleRhinoCookies(dynamic arguments) {
    if (arguments is! Map) return;
    final evalId = '${arguments['evalId'] ?? ''}';
    var sourceKey = '${arguments['sourceKey'] ?? ''}';
    if (sourceKey.isEmpty) {
      sourceKey = _rhinoSourceByEvalId[evalId] ?? '';
    }
    if (sourceKey.isEmpty) return;
    final url = '${arguments['url'] ?? ''}';
    var host = _normalizeCookieHost('${arguments['host'] ?? ''}');
    if (host.isEmpty) host = _hostOfUrl(url);
    final raw = arguments['setCookies'];
    final setCookies = <String>[];
    if (raw is List) {
      for (final c in raw) {
        if (c != null) setCookies.add('$c');
      }
    } else if (raw != null && '$raw'.isNotEmpty) {
      setCookies.add('$raw');
    }
    if (host.isEmpty || setCookies.isEmpty) return;
    _rememberCookieHost(sourceKey, host);
    _mergeRhinoSetCookies(sourceKey, host, setCookies,
        recordPending: true);
  }

  /// Re-apply reverse-call cookie updates that arrived during
  /// this pass after the wrapper store was applied to the jar,
  /// then mirror the live jar back into the store.
  void _drainRhinoCookieUpdates(
      JsContext context, Map<String, dynamic> store) {
    final updates =
        _pendingRhinoCookies.remove(context.source.bookSourceUrl);
    if (updates != null) {
      for (final u in updates) {
        _mergeRhinoSetCookies(
            context.source.bookSourceUrl, u.host, u.setCookies);
      }
    }
    _syncStoreCookiesFromJar(context, store,
        extraHosts: [for (final u in updates ?? const []) u.host]);
  }

  /// UA this source's requests carry (static header wins, then
  /// dynamic header-JS), so a browser login creates its session
  /// under the same UA the content fetch replays it with.
  String _sourceUserAgent(JsContext context) {
    for (final headers in [
      http.dynamicHeaders[context.source.bookSourceUrl] ??
          const <String, String>{},
      context.source.headerMap,
    ]) {
      for (final e in headers.entries) {
        if (e.key.toLowerCase() == 'user-agent' &&
            e.value.trim().isNotEmpty) {
          return e.value.trim();
        }
      }
    }
    return '';
  }

  /// Headers from source.putLoginHeader, persisted in the store.
  static Map<String, String> _loginHeaders(Map<String, dynamic> store) {
    final ns = store['source'];
    final raw = ns is Map ? ns['__loginHeader'] : null;
    if (raw == null) return const {};
    try {
      final decoded = raw is String ? jsonDecode(raw) : raw;
      if (decoded is Map) {
        return decoded.map((k, v) => MapEntry('$k', '${v ?? ''}'));
      }
    } catch (_) {}
    return const {};
  }

  /// Base headers for a java.ajax fetch, in winning order:
  /// static source header < dynamic header-JS headers
  /// (http.dynamicHeaders) < login header. Per-request options
  /// headers and the per-host Cookie (added in the wrapper /
  /// _fetchAjax) win over these. A Cookie present in the
  /// static/dynamic/login headers stays here as the legacy
  /// cookie; Rhino scopes it to cookieScopeHost (source host)
  /// and the two-pass fetch's per-host Cookie wins over it, so
  /// it never leaks to other ajax hosts.
  Map<String, String> _ajaxBaseHeaders(
      JsContext context, Map<String, dynamic> store) {
    return {
      ...context.source.headerMap,
      ...?http.dynamicHeaders[context.source.bookSourceUrl],
      ..._loginHeaders(store),
    };
  }

  /// Mirror the live jar for [url]'s host back into the store
  /// after a Dart fetch, so the next pass's cookie snapshot
  /// (and cookie.getCookie) sees Set-Cookie write-back and
  /// deletions instead of the previous pass's stale copy. With
  /// the cookie jar off, only a non-empty live jar (JS-set /
  /// login cookies) is mirrored, never an empty one that would
  /// wipe JS-set cookies the fetch was not allowed to persist.
  void _syncStoreCookie(
      JsContext context, Map<String, dynamic> store, String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    if (host.isEmpty) return;
    _rememberCookieHost(context.source.bookSourceUrl, host);
    final live = http.cookieString(url,
        sourceUrl: context.source.bookSourceUrl);
    if (live.isEmpty && !context.source.enabledCookieJar) return;
    final cookies = store['cookie'] is Map
        ? (store['cookie'] as Map).map((k, v) => MapEntry('$k', v))
        : <String, dynamic>{};
    cookies[host] = live;
    store['cookie'] = cookies;
  }

  /// Resolve jsLib (downloading a JSON name->URL mapping once).
  /// The download counts against the effective [deadline] and
  /// races the cancel token like every other fetch; cancel /
  /// budget exhaustion throw instead of falling back to the raw
  /// mapping text, ordinary fetch failures keep the legacy
  /// raw-lib fallback.
  Future<String> _resolveJsLib(JsContext context, DateTime deadline,
      {Map<String, dynamic>? store}) async {
    _throwIfCancelledOrDeadline(context, deadline);
    final raw = context.source.jsLib;
    final cached = _libCache[context.source.bookSourceUrl];
    if (cached != null) return cached;
    var lib = raw;
    final trimmed = raw.trim();
    if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map &&
            decoded.values.every((v) => '$v'.startsWith('http'))) {
          final parts = <String>[];
          for (final url in decoded.values) {
            // Every lib fetch is inside the remaining hard
            // budget with the caller's cancel token (the HTTP
            // layer's WebView fallback included). Bounded
            // explore-style calls retry once; legacy calls keep
            // their retry count, still inside the budget.
            final resp = await http.fetch(
              context.source,
              AnalyzeUrl.parse('$url',
                  baseUrl: context.source.bookSourceUrl),
              cancelToken: context.cancelToken,
              totalBudget: _fetchBudget(context, deadline),
              maxRetries: _isBounded(context) ? 1 : 3,
              scene: _isBounded(context) ? 'explore-js' : null,
            );
            _throwIfCancelledOrDeadline(context, deadline);
            if (store != null) {
              _syncStoreCookie(context, store, resp.finalUrl);
            }
            parts.add(resp.bodyText);
          }
          lib = parts.join('\n');
        }
      } on DioException catch (e) {
        // Cancellation / budget exhaustion are never swallowed
        // into the raw-lib fallback; other fetch failures keep
        // the legacy fallback.
        if (CancelToken.isCancel(e) || _isCancelled(context)) {
          throw _cancelException(context);
        }
        _throwIfCancelledOrDeadline(context, deadline);
        lib = raw;
      } on SourceHttpException catch (e) {
        if (e.kind == SourceHttpErrorKind.budgetExhausted) {
          _throwIfCancelled(context);
          throw const JsTimeoutException(
              'JS 执行超时（公共库下载耗尽时限），已停止该书源脚本');
        }
        _throwIfCancelledOrDeadline(context, deadline);
        lib = raw;
      } on JsNotSupported {
        rethrow;
      } catch (_) {
        _throwIfCancelledOrDeadline(context, deadline);
        lib = raw;
      }
    }
    _libCache[context.source.bookSourceUrl] = lib;
    _throwIfCancelledOrDeadline(context, deadline);
    return lib;
  }

  /// Rhino syntax-error message shapes (EvaluatorException /
  /// SyntaxError from eval). Modern syntax Rhino cannot parse
  /// (optional chaining, ??, class fields, BigInt, logical
  /// assignment, ...) lands here and must fall back to WebView;
  /// ordinary runtime errors must not.
  static bool _isRhinoSyntaxError(String errorName, String error) {
    if (errorName == 'SyntaxError') return true;
    final e = error.toLowerCase();
    const marks = [
      'syntaxerror', 'syntax error', 'unexpected token',
      'unexpected end of', 'missing ;', 'missing )', 'missing }',
      'missing ]', 'missing :', 'missing (', 'missing {',
      'missing name after', 'missing variable name',
      'missing operand', 'missing argument', 'missing while',
      'invalid property id', 'invalid assignment',
      'invalid increment', 'invalid decrement', 'invalid label',
      'illegal character', 'unterminated string',
      'unterminated comment', 'unterminated regular expression',
      'trailing comma is not legal', 'return not in function',
      'break must be inside', 'continue must be inside',
      'duplicate label', 'undefined label',
      'is not a valid identifier', 'missing formal parameter',
      'missing function name', 'generator function',
      'invalid return', 'missing ] in index',
      'expected identifier', 'expected expression',
    ];
    return marks.any(e.contains);
  }

  /// Wrapper-caught error that may succeed in a real WebView:
  /// syntax Rhino cannot parse, a browser/modern API Rhino's
  /// prelude does not provide, or a script writing to the
  /// sealed shared `window`. Everything else (ReferenceError
  /// for the script's own names, TypeError from script logic,
  /// thrown Errors, ...) is an ordinary script error and is
  /// surfaced as-is, never retried in WebView where it would
  /// just fail again after repeating side effects.
  static bool _rhinoJsonErrorFallsBack(
      String errorName, String error, bool syntax) {
    // Cancel/timeout/busy/duplicate verdicts embedded in a
    // wrapper-caught error (e.g. java.ajax aborted natively)
    // surface as-is, never as a WebView retry.
    if (_rhinoErrorCodeIn(error) != null ||
        _rhinoErrorCodeIn(errorName) != null) {
      return false;
    }
    if (syntax || errorName == 'SyntaxError') return true;
    // Message-shape heuristic only when the wrapper could not
    // name the error; a known non-syntax name (Error/TypeError/
    // ReferenceError from script logic) must not fall back just
    // because its message happens to contain a syntax phrase.
    if (errorName.isEmpty && _isRhinoSyntaxError(errorName, error)) {
      return true;
    }
    final e = error.toLowerCase();
    if (e.contains('sealed object')) return true;
    // Rhino localises ReferenceError by device locale: the same
    // missing browser global arrives as 'DOMParser is not defined'
    // or as '“DOMParser” 未定义。' (observed on device, where the
    // English-only check below never matched and the wrapper's
    // own __parseHtml died instead of falling back to WebView).
    if (errorName == 'ReferenceError' ||
        e.contains('is not defined') ||
        e.contains('not defined') ||
        error.contains('未定义')) {
      const browserGlobals = [
        'document', 'window', 'navigator', 'localstorage',
        'sessionstorage', 'location', 'history', 'domparser',
        'xmlhttprequest', 'fetch', 'alert', 'confirm', 'prompt',
        'textencoder', 'textdecoder', 'urlsearchparams',
        'structuredclone', 'queuemicrotask', 'crypto',
        'mutationobserver', 'intersectionobserver', 'eventsource',
        'websocket', 'indexeddb', 'performance',
      ];
      final bare = e.replaceAll(RegExp(r'["“”\x27`]'), '');
      for (final name in browserGlobals) {
        if (RegExp('(^|[^a-z0-9_\$])$name([^a-z0-9_\$]|\$)')
            .hasMatch(bare)) {
          return true;
        }
      }
    }
    if (errorName == 'TypeError' || e.contains('is not a function')) {
      const modernApis = [
        'replaceall', '.at', 'hasown', 'structuredclone',
        'textencoder', 'textdecoder', 'queuemicrotask',
        'allsettled', 'fromcharcode', 'padstart', 'padend',
        'flatmap', 'matchall', 'trimstart', 'trimend',
      ];
      for (final name in modernApis) {
        if (e.contains(name) && e.contains('is not a function')) {
          return true;
        }
      }
    }
    return false;
  }

  /// Test hook for the Rhino -> WebView fallback verdict.
  static bool debugRhinoErrorFallsBack(String errorName, String error) =>
      _rhinoJsonErrorFallsBack(errorName, error, false);

  /// Returns the wrapped script's JSON result, or null only
  /// when WebView fallback is the right verdict: Rhino channel
  /// absent, syntax Rhino cannot parse (wrapper, jsLib or
  /// script), a missing browser/modern API, or Java access the
  /// class shutter blocks (the wrapper's Packages shim may
  /// cover it in WebView).
  ///
  /// Everything else surfaces instead of being swallowed into
  /// null: ordinary script errors (returned as JSON), native
  /// prelude / sealed-scope / bad-args engine errors, native
  /// timeout and cancellation. Swallowing those into a WebView
  /// retry masked engine bugs and re-ran scripts that had
  /// already failed for a real reason.
  ///
  /// Channel protocol (RhinoJsChannel KDoc): eval params carry
  /// script/jsLib/ajaxHeaders/timeoutMs plus evalId (unique; a
  /// later 'cancel' call with {evalId} asks native to abort),
  /// sourceKey (bookSourceUrl; same-source evals never run
  /// concurrently natively), deadlineEpochMs (effective
  /// deadline, queue wait included), cookies (this source's jar
  /// snapshot, host without port -> cookie string),
  /// cookieScopeHost (host the ajaxHeaders Cookie belongs to),
  /// baseUrl (location shims) and ajaxMinIntervalMs
  /// (concurrentRate-derived per-host ajax interval). Bindings
  /// are not sent: the wrapper passes its scope object to
  /// __wanxEvalLib(__scope) and native injects live bindings.
  /// Reverse calls: 'toast' and 'cookies' (see
  /// [_handleRhinoCookies]). Native error codes
  /// RHINO_CANCELLED / RHINO_TIMEOUT / RHINO_BUSY /
  /// RHINO_DUPLICATE_EVAL_ID / RHINO_BAD_ARGS / RHINO_ERROR:
  /// the first four surface as cancel/timeout/busy and never
  /// fall back to WebView; RHINO_ERROR is classified by
  /// message heuristics (syntax / class shutter fall back,
  /// ordinary script errors surface).
  ///
  /// Cancel / deadline race the channel future: this eval
  /// exits promptly, native is asked to cancel, and the still
  /// running native eval is registered source-busy so the next
  /// same-source eval cannot run concurrently with it.
  Future<String?> _tryRhino(String wrapped,
      {String jsLib = '',
      Map<String, String> ajaxHeaders = const {},
      Map<String, String>? cookies,
      required JsContext context,
      required DateTime deadline}) async {
    _throwIfCancelledOrDeadline(context, deadline);
    if (_rhinoUnavailable) return null;
    final remaining = deadline.difference(DateTime.now());
    if (remaining <= Duration.zero) {
      _throwIfCancelled(context);
      throw const JsTimeoutException(
          'JS 执行超时（已超过时限），已停止该书源脚本');
    }
    // Native timeout: legacy 20s cap, tightened to the
    // remaining budget (small grace so the native verdict
    // normally arrives before the Dart-side race fires).
    var timeoutMs = 20000;
    if (remaining.inMilliseconds < timeoutMs) {
      timeoutMs = remaining.inMilliseconds > 1000
          ? remaining.inMilliseconds - 500
          : remaining.inMilliseconds;
    }
    // Dart-side race: the effective deadline, but at most the
    // legacy 25s grace past the native cap, so a wedged native
    // eval (blocking socket, instruction observer starved)
    // cannot hold this eval past its budget.
    final graceEnd = DateTime.now().add(const Duration(seconds: 25));
    final raceDeadline = graceEnd.isBefore(deadline) ? graceEnd : deadline;
    final evalId =
        'wanx-rhino-${++_rhinoSeq}-${DateTime.now().microsecondsSinceEpoch}';
    final sourceKey = context.source.bookSourceUrl;
    final baseUrl = context.baseUrl ?? sourceKey;
    // The legacy ajaxHeaders Cookie (source/dynamic/login
    // headers) belongs to the source host; scope it there so
    // native never sends it to other ajax hosts. Fall back to
    // the baseUrl host when the source URL has none.
    var cookieScopeHost = _hostOfUrl(sourceKey);
    if (cookieScopeHost.isEmpty) cookieScopeHost = _hostOfUrl(baseUrl);
    // Register before invoking so a reverse 'cookies' call
    // arriving mid-eval can respect enabledCookieJar.
    _rhinoCookieJarEnabledBySource[sourceKey] =
        context.source.enabledCookieJar;
    _rhinoSourceByEvalId[evalId] = sourceKey;
    if (context.onHttpResponse != null) {
      _rhinoStatusByEvalId[evalId] = context.onHttpResponse!;
      unawaited(Future<void>.delayed(const Duration(minutes: 2), () {
        _rhinoStatusByEvalId.remove(evalId);
      }));
    }
    unawaited(Future<void>.delayed(const Duration(minutes: 2), () {
      _rhinoSourceByEvalId.remove(evalId);
    }));
    final Future<String?> channelFuture;
    try {
      channelFuture = _rhinoChannel.invokeMethod<String>('eval', {
        'script': wrapped,
        'jsLib': jsLib,
        'ajaxHeaders': ajaxHeaders,
        'timeoutMs': timeoutMs,
        'evalId': evalId,
        'sourceKey': sourceKey,
        'deadlineEpochMs': deadline.millisecondsSinceEpoch,
        'cookies': cookies ??
            _rhinoCookieSnapshot(sourceKey,
                knownHosts: [_hostOfUrl(sourceKey), _hostOfUrl(baseUrl)]),
        if (cookieScopeHost.isNotEmpty)
          'cookieScopeHost': cookieScopeHost,
        'baseUrl': baseUrl,
        'ajaxMinIntervalMs': _ajaxMinIntervalMs(context),
      });
    } catch (e) {
      _throwIfCancelled(context);
      throw JsNotSupported('Rhino JS 通道调用失败: $e');
    }
    final String? text;
    try {
      text = await _raceAbort(channelFuture, context,
          deadline: raceDeadline, onAbort: (future) {
        _registerSourceBusy(context.source.bookSourceUrl, future);
        unawaited(_rhinoChannel
            .invokeMethod<bool>('cancel', {'evalId': evalId})
            .then((_) {}, onError: (_) {}));
      });
    } on MissingPluginException {
      _throwIfCancelled(context);
      _rhinoUnavailable = true;
      return null;
    } on PlatformException catch (e) {
      _throwIfCancelled(context);
      final code = e.code.toUpperCase();
      final message = e.message ?? '';
      final details = '${e.details ?? ''}';
      final combined = '$code $message $details'.toLowerCase();
      // Exact native verdicts first: none of these may fall
      // back to WebView. BUSY/DUPLICATE mean this script never
      // ran natively (queue full / evalId already live), so
      // surfacing busy is safe; a WebView retry would run it
      // concurrently with the live same-source work and repeat
      // side effects. Cancel/timeout already consumed the
      // budget; a retry only burns it again.
      if (code == 'RHINO_CANCELLED') {
        throw _cancelException(context);
      }
      if (code == 'RHINO_TIMEOUT') {
        throw JsTimeoutException(
            'JS 执行超时（Rhino ${timeoutMs}ms），已停止该书源脚本');
      }
      if (code == 'RHINO_BUSY') {
        throw JsSourceBusyException(
            'Rhino JS 队列已满，已拒绝执行，请稍后重试: '
            '${message.isEmpty ? e.code : message}');
      }
      if (code == 'RHINO_DUPLICATE_EVAL_ID') {
        throw JsSourceBusyException(
            'Rhino JS evalId 已在执行，已拒绝并发执行: '
            '${message.isEmpty ? e.code : message}');
      }
      final prelude = code.contains('PRELUDE') ||
          combined.contains('wanx-prelude') ||
          combined.contains('wanx-per-eval');
      final sealed = code.contains('SEALED') ||
          combined.contains('sealed object');
      if (prelude || sealed || code == 'RHINO_BAD_ARGS' ||
          code.contains('BAD_ARGS')) {
        // Engine bug, not a script problem: surface it instead
        // of silently falling back to WebView forever.
        throw JsNotSupported(
            'Rhino JS 引擎错误（${prelude ? 'prelude' : sealed ? 'sealed scope' : 'bad args'}）: '
            '${message.isEmpty ? e.code : message}');
      }
      if (code.contains('SYNTAX') ||
          code.contains('PARSE') ||
          _isRhinoSyntaxError('', '$message $details')) {
        return null;
      }
      if (combined.contains('class shutter') ||
          combined.contains('access to java class') ||
          combined.contains('is prohibited')) {
        return null;
      }
      // Ordinary script error escaping the wrapper, or an
      // unclassified native failure: surface, do not retry.
      // (No message-text cancel/timeout heuristics here: a
      // script error mentioning "cancelled"/"timed out" is a
      // script error, not a native verdict.)
      throw JsNotSupported(
          'Rhino JS 执行失败: ${message.isEmpty ? e.code : message}');
    }
    _throwIfCancelledOrDeadline(context, deadline);
    if (text == null) {
      // Wrapper always returns a JSON string; a null success
      // is a native protocol bug, not a fallback signal.
      throw const JsNotSupported('Rhino JS 引擎无返回值');
    }
    // Wrapper-caught error verdict, decided outside the decode
    // try so cancel/timeout/busy throws are not swallowed.
    String? rhinoCode;
    var fallsBack = false;
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map &&
          decoded['ok'] != true &&
          decoded['ajax'] == null &&
          decoded['browser'] == null &&
          decoded['action'] == null) {
        final error = '${decoded['error'] ?? ''}';
        final errorName = '${decoded['errorName'] ?? ''}';
        rhinoCode =
            _rhinoErrorCodeIn(error) ?? _rhinoErrorCodeIn(errorName);
        fallsBack = rhinoCode == null &&
            _rhinoJsonErrorFallsBack(
                errorName, error, decoded['syntax'] == true);
      }
    } catch (_) {}
    if (rhinoCode == 'RHINO_CANCELLED') {
      throw _cancelException(context);
    }
    if (rhinoCode == 'RHINO_TIMEOUT') {
      throw const JsTimeoutException(
          'JS 执行超时（Rhino），已停止该书源脚本');
    }
    if (rhinoCode == 'RHINO_BUSY' ||
        rhinoCode == 'RHINO_DUPLICATE_EVAL_ID') {
      throw const JsSourceBusyException(
          'Rhino JS 繁忙，已拒绝执行，请稍后重试');
    }
    if (fallsBack) return null;
    return text;
  }

  final void Function(String message)? onToast;
  /// Opens the in-app browser; returns the final page HTML (or null
  /// when cancelled) so java.startBrowserAwait can hand the body
  /// back to the script like Legado does.
  final Future<String?> Function(
      String url, String title, String sourceUrl, String userAgent)? onStartBrowser;
  /// java.searchBook / refreshExplore / reLoginView / open actions.
  final Future<void> Function(Map<String, dynamic> action)? onAction;

  /// Used by java.ajax; share the SourceService instance so cookies and
  /// throttling are common (see book_source_scope).
  final SourceHttp http;

  /// Per-source JS realms, keyed by bookSourceUrl. Eval stays serial
  /// (see [_queue]), so at most one realm is executing at a time and
  /// LRU eviction only ever disposes idle realms.
  final Map<String, _JsRealm> _realms = {};

  /// Cap on live headless WebViews: enough for search/explore hopping
  /// between a few sources without recreating realms, bounded so
  /// memory stays flat when many sources are tried in a row.
  static const int _maxRealms = 6;

  /// Per-source serial queues + global concurrency cap (GPT plan 3.2):
  /// same source stays serial (realm/store safety), different sources
  /// run in parallel up to [_maxConcurrentEvals] so one slow source
  /// cannot block every other source behind a global queue.
  final Map<String, Future<void>> _sourceQueues = {};
  static const int _maxConcurrentEvals = 2;
  int _runningEvals = 0;
  final List<_EvalWaiter> _evalWaiters = [];

  /// Sources with an eval currently inside [_evalNow], so LRU
  /// realm eviction never disposes a realm mid-eval.
  final Set<String> _realmInUse = {};

  /// Wait for [future] (queue predecessor or slot grant), exiting
  /// promptly on caller cancel / deadline. Returns true when
  /// [future] settled first; false when cancel/deadline won (the
  /// caller then throws via [_throwIfCancelledOrDeadline], so a
  /// cancelled waiter never executes its script).
  Future<bool> _waitOrAbort(Future<void> future, JsContext context,
      {DateTime? deadline}) async {
    final d = deadline ?? context.deadline;
    if (context.cancelToken == null && d == null) {
      await future;
      return true;
    }
    if (_isCancelled(context) || _isDeadlinePassed(context, d)) {
      return false;
    }
    final done = Completer<bool>();
    Timer? timer;
    void finish(bool value) {
      if (!done.isCompleted) done.complete(value);
    }

    future.then((_) => finish(true), onError: (_) => finish(true));
    context.cancelToken?.whenCancel.then((_) => finish(false));
    if (d != null) {
      final remaining = d.difference(DateTime.now());
      timer = Timer(
          remaining.isNegative ? Duration.zero : remaining,
          () => finish(false));
    }
    try {
      return await done.future;
    } finally {
      timer?.cancel();
    }
  }

  /// Acquire a global eval slot. Slot ownership transfers
  /// directly from releaser to waiter ([_runningEvals] already
  /// counts a granted waiter), so a grant racing a new arrival
  /// can never overshoot [_maxConcurrentEvals]. A waiter that is
  /// cancelled / past deadline while waiting removes itself and
  /// never runs; one granted at the same moment hands the slot
  /// straight back via [_releaseEvalSlot].
  Future<void> _acquireEvalSlot(
      JsContext context, DateTime deadline) async {
    _throwIfCancelledOrDeadline(context, deadline);
    if (_runningEvals < _maxConcurrentEvals && _evalWaiters.isEmpty) {
      _runningEvals++;
      return;
    }
    if (_evalWaiters.length >= _maxEvalWaiters) {
      throw const JsSourceBusyException(
          'JS 执行队列已满，已拒绝排队，请稍后重试');
    }
    final waiter = _EvalWaiter();
    _evalWaiters.add(waiter);
    final granted = await _waitOrAbort(waiter.completer.future, context,
        deadline: deadline);
    if (!granted ||
        _isCancelled(context) ||
        _isDeadlinePassed(context, deadline)) {
      if (waiter.granted) {
        // Slot was transferred to us as cancel/deadline landed:
        // pass it on instead of leaking or double-counting it.
        _releaseEvalSlot();
      } else {
        _evalWaiters.remove(waiter);
      }
      _throwIfCancelledOrDeadline(context, deadline);
      // Unreachable in practice (abort implies cancel/deadline),
      // but never fall through holding no slot.
      throw const JsNotSupported('JS 执行已取消');
    }
  }

  void _releaseEvalSlot() {
    while (_evalWaiters.isNotEmpty) {
      final waiter = _evalWaiters.removeAt(0);
      waiter.granted = true;
      // Ownership transfers: _runningEvals stays as-is. If that
      // waiter was cancelled in the same instant it releases
      // again from _acquireEvalSlot, handing the slot onwards.
      waiter.completer.complete();
      return;
    }
    _runningEvals--;
  }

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
      // Bounded: a stuck prefs read must not eat the eval's
      // whole deadline before the script even runs. On timeout
      // the empty store is not cached, so the next eval retries
      // the load instead of running on a permanently empty one.
      final prefs = await SharedPreferences.getInstance()
          .timeout(const Duration(seconds: 5));
      final raw = prefs.getString(_varsKey(sourceUrl));
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          store = decoded.map((k, v) => MapEntry('$k', v));
        }
      }
    } on TimeoutException {
      return store;
    } catch (_) {}
    return _stores[sourceUrl] = store;
  }

  Future<void> _saveStore(String sourceUrl, Map<String, dynamic> store,
      String beforeJson) async {
    final afterJson = jsonEncode(store);
    if (afterJson == beforeJson) return;
    _stores[sourceUrl] = store;
    try {
      // Best-effort persistence with a short cap: saving runs
      // on error/cancel paths too and must never hold the eval
      // (or its queue slot) hostage. The in-memory store above
      // is already updated; the prefs write continues in the
      // background if it outlives the cap.
      final prefs = await SharedPreferences.getInstance()
          .timeout(const Duration(seconds: 2));
      await prefs
          .setString(_varsKey(sourceUrl), afterJson)
          .timeout(const Duration(seconds: 2));
      // Mirror putLoginInfo into the login-info prefs key that
      // getLoginInfo and the login UI read, merging over what
      // browser-login sync saved there (cookie etc.).
      final storedLogin = (store['source'] is Map)
          ? (store['source'] as Map)['__loginInfo']
          : null;
      if (storedLogin is String && storedLogin.isNotEmpty) {
        try {
          final decoded = jsonDecode(storedLogin);
          if (decoded is Map && decoded.isNotEmpty) {
            final key = loginInfoKey(sourceUrl);
            final info = <String, String>{};
            final raw = prefs.getString(key);
            if (raw != null) {
              try {
                (jsonDecode(raw) as Map)
                    .forEach((k, v) => info['$k'] = '${v ?? ''}');
              } catch (_) {}
            }
            decoded.forEach((k, v) => info['$k'] = '${v ?? ''}');
            await prefs
                .setString(key, jsonEncode(info))
                .timeout(const Duration(seconds: 2));
          }
        } catch (_) {}
      }
    } catch (_) {}
  }

  /// Return the realm for [sourceUrl], creating it (and evicting the
  /// least recently used idle realm past the cap) when needed.
  /// Start (or touch) a source's realm ahead of its first eval so
  /// batch checking does not pay WebView startup + readiness probe
  /// inside the check timeout. Fire-and-forget; failures surface
  /// again on the real eval.
  void prewarm(String sourceUrl) {
    unawaited(_realmFor(sourceUrl).then((_) {}, onError: (_) {}));
  }

  /// Realm for [sourceUrl], started if needed. Startup races
  /// the caller's cancel token and the earlier of [budget] /
  /// effective [deadline]: a caller that gives up does not
  /// cancel the shared startup (the next eval awaits the same
  /// starting future instead of spawning a second WebView),
  /// it just stops waiting for it inside its own budget.
  Future<_JsRealm> _realmFor(String sourceUrl,
      {Duration? budget, JsContext? context, DateTime? deadline}) async {
    var realm = _realms.remove(sourceUrl);
    if (realm == null) {
      while (_realms.length >= _maxRealms) {
        // Evict the least recently used idle realm; never one
        // mid-eval or still starting. If none is idle, exceed
        // the cap temporarily rather than dispose live work.
        String? victim;
        for (final key in _realms.keys) {
          final candidate = _realms[key]!;
          final starting = candidate.controller == null &&
              candidate.starting != null;
          if (!_realmInUse.contains(key) && !starting) {
            victim = key;
            break;
          }
        }
        if (victim == null) break;
        _disposeRealm(_realms.remove(victim)!);
      }
      realm = _JsRealm();
    }
    // Re-insert at the end: map order doubles as LRU order.
    _realms[sourceUrl] = realm;
    final starting = _ensureStarted(realm, budget: budget, sourceUrl: sourceUrl);
    if (context != null) {
      final cap = budget == null
          ? deadline
          : DateTime.now().add(budget);
      final waitUntil = (cap != null &&
              deadline != null &&
              deadline.isBefore(cap))
          ? deadline
          : cap;
      await _raceAbort(starting, context, deadline: waitUntil);
    } else {
      await starting;
    }
    return realm;
  }

  Future<void> _ensureStarted(_JsRealm realm, {Duration? budget, String sourceUrl = ''}) {
    if (realm.controller != null) return Future.value();
    return realm.starting ??= () async {
      final ready = Completer<void>();
      realm.webView = HeadlessInAppWebView(
        initialData: InAppWebViewInitialData(
            data: '<html><head><meta charset="utf-8"></head><body></body></html>'),
        initialSettings: InAppWebViewSettings(javaScriptEnabled: true),
        onWebViewCreated: (controller) {
          if (realm.disposed) return;
          realm.controller = controller;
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
                return await onStartBrowser!(url, title, sourceUrl, '') ?? '';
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
      // run() itself is bounded too: a wedged WebView creation
      // must settle this starting future (as a failure the next
      // eval retries) instead of hanging every later eval of
      // the source on the same never-completing future.
      try {
        await realm.webView!
            .run()
            .timeout(const Duration(seconds: 6));
      } catch (_) {}
      // Bounded startup: load-stop wait and readiness probe share
      // the caller's budget (probe at most 1.5s, 100ms interval,
      // each probe capped at 300ms) so a fresh realm can never
      // eat the whole check timeout before the script even runs.
      final startDeadline = DateTime.now().add(budget ?? const Duration(seconds: 6));
      var remain = startDeadline.difference(DateTime.now());
      if (remain > const Duration(seconds: 4)) {
        remain = const Duration(seconds: 4);
      }
      if (remain.isNegative) remain = Duration.zero;
      await ready.future.timeout(remain, onTimeout: () {});
      // onLoadStop can fire before the JS context actually answers
      // evaluateJavascript (fresh headless realm): the first eval
      // then returns null even though the wrapper is fine. Probe
      // briefly until the context responds.
      final controller = realm.controller;
      if (controller != null) {
        var probeDeadline =
            DateTime.now().add(const Duration(milliseconds: 1500));
        if (probeDeadline.isAfter(startDeadline)) {
          probeDeadline = startDeadline;
        }
        while (DateTime.now().isBefore(probeDeadline)) {
          try {
            final left = probeDeadline.difference(DateTime.now());
            final probe = await controller
                .evaluateJavascript(source: '1')
                .timeout(left < const Duration(milliseconds: 300)
                    ? left
                    : const Duration(milliseconds: 300));
            if (probe != null && '$probe' != 'null') break;
          } catch (_) {}
          final left = probeDeadline.difference(DateTime.now());
          if (left <= Duration.zero) break;
          await Future<void>.delayed(
              left < const Duration(milliseconds: 100)
                  ? left
                  : const Duration(milliseconds: 100));
        }
      }
      if (realm.controller == null && !realm.disposed) {
        // Startup timed out without a controller: dispose the
        // half-started view and do not cache the failed attempt
        // forever, the next eval must retry fresh. A late
        // onWebViewCreated is ignored via realm.disposed, so
        // it cannot resurrect this realm behind the retry.
        final view = realm.webView;
        realm.disposed = true;
        realm.starting = null;
        realm.webView = null;
        if (view != null) {
          unawaited(view.dispose().catchError((_) {}));
        }
        // Remove from the registry if still registered, so the
        // next _realmFor builds a fresh realm object.
        _realms.removeWhere((_, r) => identical(r, realm));
      }
    }().catchError((Object e) {
      realm.starting = null;
      realm.controller = null;
      realm.webView = null;
      throw e;
    });
  }

  void _disposeRealm(_JsRealm realm) {
    final view = realm.webView;
    realm.disposed = true;
    realm.webView = null;
    realm.controller = null;
    realm.starting = null;
    if (view != null) {
      unawaited(view.dispose().catchError((_) {}));
    }
  }

  /// Dispose one source's realm so its next eval starts from a clean
  /// JS realm. Used when a script hangs (evaluateJavascript timed
  /// out but the JS thread is still busy) or returns nothing: only
  /// that source is reset, other sources keep their realms.
  void _resetRealm(String sourceUrl) {
    final realm = _realms.remove(sourceUrl);
    if (realm != null) _disposeRealm(realm);
  }

  @override
  Future<String> eval(String script, JsContext context) {
    final key = context.source.bookSourceUrl;
    // Hard budget counted from enqueue: queue wait and slot
    // wait consume the same 60s legacy budget (tightened to
    // the caller's deadline), they do not get a fresh budget
    // when the eval finally reaches the front.
    final legacyDeadline =
        DateTime.now().add(const Duration(seconds: 60));
    final callerDeadline = context.deadline;
    final deadline =
        (callerDeadline != null && callerDeadline.isBefore(legacyDeadline))
            ? callerDeadline
            : legacyDeadline;
    final queued = _queuedPerSource[key] ?? 0;
    if (queued >= _maxQueuedPerSource) {
      return Future.error(const JsSourceBusyException(
          '该书源 JS 队列已满，已拒绝排队，请稍后重试'));
    }
    _queuedPerSource[key] = queued + 1;
    final previous = _sourceQueues[key] ?? Future.value();
    final run = _evalQueued(previous, script, context, deadline);
    unawaited(run.then((_) {}, onError: (_) {}).then((_) {
      final left = (_queuedPerSource[key] ?? 1) - 1;
      if (left <= 0) {
        _queuedPerSource.remove(key);
      } else {
        _queuedPerSource[key] = left;
      }
    }));
    // The queue tail settles only after the predecessor AND this
    // run: a run cancelled while still queued settles early for
    // its caller, but the next same-source eval must still wait
    // for the eval that was ahead of the cancelled one.
    _sourceQueues[key] =
        previous.then((_) => run.then((_) {}, onError: (_) {}));
    return run;
  }

  Future<String> _evalQueued(Future<void> previous, String script,
      JsContext context, DateTime deadline) async {
    // Queued behind a same-source eval: cancel/deadline exits
    // promptly without executing (the predecessor keeps running
    // and still gates later same-source evals via the tail).
    final reachedFront =
        await _waitOrAbort(previous, context, deadline: deadline);
    if (!reachedFront) {
      _throwIfCancelledOrDeadline(context, deadline);
      throw const JsTimeoutException('JS 执行超时（排队等待），已停止该书源脚本');
    }
    // A previous eval that timed out / was cancelled may still
    // be really running natively: wait for it (bounded) or be
    // rejected busy, never run concurrently with the zombie.
    // This wait happens before taking a global slot, so a
    // zombie source does not starve other sources' slots.
    await _waitSourceIdle(context.source.bookSourceUrl, context, deadline);
    await _acquireEvalSlot(context, deadline);
    _realmInUse.add(context.source.bookSourceUrl);
    try {
      _throwIfCancelledOrDeadline(context, deadline);
      return await _evalNow(script, context, deadline);
    } finally {
      _realmInUse.remove(context.source.bookSourceUrl);
      _releaseEvalSlot();
    }
  }

  /// Strip Legado rule wrappers some callers pass through raw
  /// (loginUrl / action / formatJs / preUpdateJs may carry them):
  /// `<js>...</js>`, a leading `@js:` and a BOM. Plain scripts are
  /// returned unchanged.
  static String stripScriptWrapper(String script) {
    var s = script.trim();
    if (s.startsWith('\uFEFF')) s = s.substring(1).trimLeft();
    if (s.startsWith('<js>')) {
      final end = s.indexOf('</js>');
      s = (end < 0 ? s.substring(4) : s.substring(4, end)).trim();
    } else if (s.startsWith('@js:')) {
      s = s.substring(4).trim();
    }
    return s;
  }

  Future<String> _evalNow(
      String rawScript, JsContext context, DateTime effectiveDeadline) async {
    _throwIfCancelledOrDeadline(context, effectiveDeadline);
    final script = stripScriptWrapper(rawScript);
    // Total JS budget: min(legacy 60s from enqueue, caller
    // deadline), computed in eval() so queue/slot waiting
    // already consumed part of it. Browser-login waiting
    // extends it only in the legacy unbounded case, see below.
    var deadline = effectiveDeadline;
    final callerDeadline = context.deadline;
    // Per-pass budget: realm startup, readiness probe and all
    // null-return retries of one pass share 8/15 seconds, so a
    // check (30-45s) is never consumed by retry machinery alone
    // and the serial queue cannot cascade timeouts into later
    // sources. A pass never budgets past the total deadline.
    DateTime passEnd(Duration budget) {
      final end = DateTime.now().add(budget);
      return end.isAfter(deadline) ? deadline : end;
    }

    var passDeadline = passEnd(const Duration(seconds: 8));
    _JsRealm? realm;
    dynamic controller;
    // Persisted cookie jars must be in memory before any script
    // reads cookie.getCookie / java.ajax headers; after an app
    // restart they are otherwise empty until the first fetch.
    try {
      await _raceAbort(http.ensureCookiesLoaded(), context,
          deadline: deadline);
    } on DioException {
      rethrow;
    } on JsNotSupported {
      rethrow;
    } catch (_) {}
    var loginInfo = context.loginInfo;
    if (loginInfo.isEmpty) {
      try {
        final prefs = await _raceAbort(
            SharedPreferences.getInstance(), context,
            deadline: deadline);
        final raw =
            prefs.getString(loginInfoKey(context.source.bookSourceUrl));
        if (raw != null && raw.isNotEmpty) {
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            loginInfo =
                decoded.map((k, v) => MapEntry('$k', '${v ?? ''}'));
          }
        }
      } on DioException {
        rethrow;
      } on JsNotSupported {
        rethrow;
      } catch (_) {}
    }
    final sourceUrl = context.source.bookSourceUrl;
    final store = await _raceAbort(_loadStore(sourceUrl), context,
        deadline: deadline);
    _throwIfCancelledOrDeadline(context, deadline);
    // source.putLoginInfo writes into the store; merge it over
    // the prefs copy so a script login survives restarts even
    // when no browser login ever wrote the prefs key.
    final storedLogin = (store['source'] is Map)
        ? (store['source'] as Map)['__loginInfo']
        : null;
    if (storedLogin is String && storedLogin.isNotEmpty) {
      try {
        final decoded = jsonDecode(storedLogin);
        if (decoded is Map) {
          loginInfo = {
            ...loginInfo,
            ...decoded.map((k, v) => MapEntry('$k', '${v ?? ''}')),
          };
        }
      } catch (_) {}
    }
    final storeBefore = jsonEncode(store);
    // Reverse-call cookie updates from a previous eval were
    // already merged into the live jar on receipt; drop their
    // re-apply records so they cannot resurrect a cookie this
    // eval deletes. The jar is mirrored into the store below.
    _pendingRhinoCookies.remove(sourceUrl);
    // Bodies fetched for java.ajax during this eval, keyed by request JSON.
    final ajaxCache = <String, String>{};
    // Response meta (code/headers/url) for cached bodies, so
    // java.connect/ajaxAll report the real status on later
    // passes instead of a default.
    final ajaxMetaCache = <String, dynamic>{};
    // Pages already shown in the in-app browser during this eval,
    // mapped to their final HTML for java.startBrowserAwait.
    final browserResults = <String, String>{};
    final actionDone = <String>{};

    // Two-pass: a cache miss aborts the script with a marker; fetch the
    // missing bodies, then re-run. Scripts are expected to be idempotent
    // up to the ajax call (same assumption as other two-pass engines).
    // Sequential java.ajax in a loop (e.g. paging through a bookcase)
    // needs one pass per request, so allow many passes but bound the
    // total time (browser-login waiting does not count, unless the
    // caller set a deadline) so one source cannot occupy the serial
    // queue indefinitely. Cancel/deadline are checked every pass.
    for (var pass = 0; pass < 80; pass++) {
      if (_isCancelled(context)) {
        await _saveStore(sourceUrl, store, storeBefore);
        throw _cancelException(context);
      }
      if (DateTime.now().isAfter(deadline)) {
        await _saveStore(sourceUrl, store, storeBefore);
        throw const JsTimeoutException(
            'JS 执行超时（请求过多或脚本过慢），已停止该书源脚本');
      }
      // A null return means the wrapper never produced its JSON:
      // either the fresh realm was not answering yet, or the raw
      // jsLib interpolated into the wrapper broke parsing of the
      // whole script (outer try never runs). Retry inside the
      // 8-second pass budget, switching channel immediately:
      //   0: evaluateJavascript as-is
      //   1: callAsyncJavaScript, jsLib via eval string (its
      //      syntax errors are caught and reported, not blanked)
      //   2: rebuild this source's realm, evaluateJavascript
      //   3: callAsyncJavaScript again
      // No sleeps between attempts; each attempt is capped by the
      // remaining budget. Only reset the realm after all attempts
      // fail: resetting on first null makes the next source start
      // from another fresh realm and hit the same race.
      if (pass > 0) {
        passDeadline = passEnd(const Duration(seconds: 15));
      }
      Object? raw;
      var attempts = 0;
      final resolvedLib =
          await _resolveJsLib(context, deadline, store: store);
      _throwIfCancelledOrDeadline(context, deadline);
      // Base ajax headers for the native sync fetch: static +
      // dynamic header-JS + login headers (see _ajaxBaseHeaders).
      // Cookie is added per-host inside the wrapper from the
      // current cookie snapshot, so JS setCookie earlier in the
      // same pass is sent and cookies never leak to other hosts.
      final ajaxHeaders = _ajaxBaseHeaders(context, store);
      // Live jar wins over the store cookie copy for this pass
      // (reverse-call merges / fetch write-back since the store
      // snapshot), in both the wrapper and the Rhino seed.
      _syncStoreCookiesFromJar(context, store);
      try {
        raw = await _tryRhino(
            _wrap(script, context,
                loginInfo: loginInfo,
                store: store,
                ajaxCache: ajaxCache,
                ajaxMetaCache: ajaxMetaCache,
                browserResults: browserResults,
                jsLibOverride: resolvedLib,
                libExternal: true),
            jsLib: resolvedLib,
            ajaxHeaders: ajaxHeaders,
            cookies: _rhinoCookieSnapshot(sourceUrl,
                knownHosts: _cookieHostsFor(context, store)),
            context: context,
            deadline: deadline);
      } catch (_) {
        // Cancel/timeout/busy/script verdict: persist writes
        // from earlier passes before surfacing, never fall
        // through to WebView.
        await _saveStore(sourceUrl, store, storeBefore);
        rethrow;
      }
      // Rhino returning null (fallback) must not resurrect a
      // cancelled / past-deadline eval into the WebView path.
      _throwIfCancelledOrDeadline(context, deadline);
      if (raw == null || '$raw' == 'null') {
        // Rhino verdict was WebView fallback: realm created only
        // now (creating it before Rhino ate the budget and caused
        // 8s timeouts). Realm startup counts against the same
        // hard deadline and races cancellation; it does not get
        // a fresh budget beyond the total remaining time.
        passDeadline = passEnd(const Duration(seconds: 15));
        var realmBudget = const Duration(seconds: 6);
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) {
          _throwIfCancelledOrDeadline(context, deadline);
        }
        if (remaining < realmBudget) realmBudget = remaining;
        realm = await _realmFor(context.source.bookSourceUrl,
            budget: realmBudget, context: context, deadline: deadline);
        _throwIfCancelledOrDeadline(context, deadline);
        controller = realm.controller;
        if (controller == null) {
          throw const JsNotSupported('WebView JS 引擎启动失败');
        }
      }
      while (raw == null || '$raw' == 'null') {
        if (_isCancelled(context)) {
          await _saveStore(sourceUrl, store, storeBefore);
          throw _cancelException(context);
        }
        final remaining = passDeadline.difference(DateTime.now());
        if (remaining <= Duration.zero || attempts > 3) {
          _resetRealm(sourceUrl);
          await _saveStore(sourceUrl, store, storeBefore);
          if (_isDeadlinePassed(context, deadline)) {
            throw const JsTimeoutException(
                'JS 执行超时（已超过时限），已停止该书源脚本');
          }
          throw JsNotSupported(
              'JS 执行无返回值（预算内重试$attempts次仍无响应，'
              '脚本${script.length}字，公共库${context.source.jsLib.length}字）');
        }
        if (attempts == 2) {
          _resetRealm(sourceUrl);
          realm = await _realmFor(sourceUrl,
              budget: passDeadline.difference(DateTime.now()),
              context: context,
              deadline: deadline);
          controller = realm.controller;
          if (controller == null) {
            throw const JsNotSupported('WebView JS 引擎启动失败（重建后）');
          }
        }
        _throwIfCancelledOrDeadline(context, deadline);
        final wrapped = _wrap(script, context,
            loginInfo: loginInfo,
            store: store,
            ajaxCache: ajaxCache,
            ajaxMetaCache: ajaxMetaCache,
            browserResults: browserResults,
            libViaEval: attempts >= 1);
        // Attempt races cancel + the earlier of pass budget and
        // total deadline. On abort the realm is disposed (its JS
        // thread may still be wedged) and the evaluate future is
        // registered source-busy, so the next same-source eval
        // does not run concurrently with the zombie script even
        // though it gets a fresh realm.
        final attemptDeadline =
            passDeadline.isBefore(deadline) ? passDeadline : deadline;
        try {
          if (attempts.isOdd) {
            final future = controller!
                .callAsyncJavaScript(functionBody: 'return ($wrapped);');
            final r = await _raceAbort<dynamic>(future, context,
                deadline: attemptDeadline, onAbort: (f) {
              _registerSourceBusy(sourceUrl, f);
              _resetRealm(sourceUrl);
            });
            if (r?.error != null && '${r!.error}'.isNotEmpty) {
              throw JsNotSupported('JS 执行失败: ${r.error}');
            }
            raw = r?.value;
          } else {
            final future =
                controller!.evaluateJavascript(source: wrapped);
            raw = await _raceAbort(future, context,
                deadline: attemptDeadline, onAbort: (f) {
              _registerSourceBusy(sourceUrl, f);
              _resetRealm(sourceUrl);
            });
          }
        } on JsTimeoutException {
          await _saveStore(sourceUrl, store, storeBefore);
          if (_isCancelled(context)) throw _cancelException(context);
          throw const JsTimeoutException(
              'JS 执行超时（WebView 预算），引擎已重置，请重试');
        } on JsNotSupported {
          rethrow;
        } on DioException catch (e) {
          if (CancelToken.isCancel(e) || _isCancelled(context)) {
            _resetRealm(sourceUrl);
            await _saveStore(sourceUrl, store, storeBefore);
            throw _cancelException(context);
          }
          _resetRealm(sourceUrl);
          await _saveStore(sourceUrl, store, storeBefore);
          throw JsNotSupported('JS 执行失败，引擎已重置，请重试: $e');
        } catch (e) {
          _resetRealm(sourceUrl);
          await _saveStore(sourceUrl, store, storeBefore);
          if (_isCancelled(context)) throw _cancelException(context);
          throw JsNotSupported('JS 执行失败，引擎已重置，请重试: $e');
        }
        attempts++;
        if (raw != null && '$raw' != 'null') break;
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
        _resetRealm(sourceUrl);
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
        _applyCookies(store, sourceUrl);
        // Reverse-call Set-Cookie merges that landed during
        // this pass postdate the store snapshot just applied;
        // re-apply them so they are not clobbered.
        _drainRhinoCookieUpdates(context, store);
      }

      if (decoded['ok'] == true) {
        await _saveStore(sourceUrl, store, storeBefore);
        _throwIfCancelledOrDeadline(context, deadline);
        return '${decoded['value'] ?? ''}';
      }
      final browser = decoded['browser'];
      if (browser is Map) {
        final url = '${browser['url'] ?? ''}';
        final title = '${browser['title'] ?? ''}';
        if (url.isNotEmpty && !browserResults.containsKey(url)) {
          _throwIfCancelledOrDeadline(context, deadline);
          final waitStart = DateTime.now();
          // Login waiting counts against a caller deadline and
          // races cancellation; with no caller deadline it is
          // capped at _maxLoginWait and extends the legacy
          // budget by the time actually waited (below). If the
          // caller gives up first, the open login page is
          // registered source-busy (its cookie sync still runs
          // when it eventually completes) so the next eval of
          // this source cannot race the login.
          final waitDeadline =
              callerDeadline == null ? waitStart.add(_maxLoginWait) : deadline;
          final browserFuture = () async {
            String? body;
            if (onStartBrowser != null) {
              // In-app WebView page; it syncs cookies into http
              // and returns the final page HTML for the script.
              body = await onStartBrowser!(url, title,
                  context.source.bookSourceUrl, _sourceUserAgent(context));
            } else {
              // No UI callback registered: previous external
              // behaviour, no page body available.
              await launchUrl(Uri.parse(url),
                  mode: LaunchMode.externalApplication);
            }
            await _syncLoginState(context, store, url);
            return body;
          }();
          final body = await _raceAbort(browserFuture, context,
              deadline: waitDeadline, onAbort: (f) {
            _registerSourceBusy(sourceUrl, f);
          });
          browserResults[url] = body ?? '';
          if (callerDeadline == null) {
            deadline =
                deadline.add(DateTime.now().difference(waitStart));
          }
          _throwIfCancelledOrDeadline(context, deadline);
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
        _throwIfCancelledOrDeadline(context, deadline);
        if (onAction != null) {
          // Action waiting (re-login view, open, ...) races
          // cancel and counts against the deadline like login
          // waiting; an abandoned action is source-busy until
          // it really finishes.
          final waitStart = DateTime.now();
          final actionFuture =
              onAction!(action.map((k, v) => MapEntry('$k', v)));
          await _raceAbort(actionFuture, context,
              deadline: callerDeadline == null
                  ? waitStart.add(_maxLoginWait)
                  : deadline,
              onAbort: (f) {
            _registerSourceBusy(sourceUrl, f);
          });
          if (callerDeadline == null) {
            // Legacy budget: user-action waiting extends it by
            // the time waited, mirroring login waiting. The
            // wait itself was still capped above, and a caller
            // deadline would have stayed absolute.
            deadline =
                deadline.add(DateTime.now().difference(waitStart));
          }
          _throwIfCancelledOrDeadline(context, deadline);
        }
        continue;
      }
      final missing = decoded['ajax'];
      if (missing is List && missing.isNotEmpty) {
        for (final req in missing) {
          if (req is! Map) continue;
          final cacheKey = '${req['key'] ?? ''}';
          if (cacheKey.isEmpty || ajaxCache.containsKey(cacheKey)) continue;
          if (req.containsKey('cachedBody')) {
            // ajaxAll partial success seed: body already fetched
            // natively, cache it (with meta) without refetching,
            // so only the failed entries go through Dart below.
            ajaxCache[cacheKey] = '${req['cachedBody'] ?? ''}';
            final meta = req['cachedMeta'];
            if (meta is Map) {
              ajaxMetaCache[cacheKey] =
                  meta.map((k, v) => MapEntry('$k', v));
              final code = (meta['code'] as num?)?.toInt() ?? 0;
              if (code > 0) {
                try {
                  context.onHttpResponse?.call(code,
                      '${meta['url'] ?? ''}',
                      '${req['cachedBody'] ?? ''}'.length);
                } catch (_) {}
              }
            }
            continue;
          }
          _throwIfCancelledOrDeadline(context, deadline);
          ajaxCache[cacheKey] = await _fetchAjax(context, req, deadline,
              store: store, ajaxMetaCache: ajaxMetaCache);
          _throwIfCancelledOrDeadline(context, deadline);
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
    final cookie = http.cookieString(url,
        sourceUrl: context.source.bookSourceUrl);
    if (cookie.isEmpty) return;
    final host = Uri.tryParse(url)?.host ?? '';
    final cookies = store['cookie'] is Map
        ? (store['cookie'] as Map).map((k, v) => MapEntry('$k', v))
        : <String, dynamic>{};
    if (host.isNotEmpty) cookies[host] = cookie;
    store['cookie'] = cookies;
    try {
      final prefs = await SharedPreferences.getInstance()
          .timeout(const Duration(seconds: 2));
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
      await prefs
          .setString(key, jsonEncode(info))
          .timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await http.flushCookies().timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  void _applyCookies(Map<String, dynamic> store, String sourceUrl) {
    final cookies = store['cookie'];
    if (cookies is Map) {
      cookies.forEach((host, value) {
        // Store keys are hosts, occasionally host:port from JS
        // setCookie; setCookieString parses a URL, so strip a
        // bare port or it would key the jar by the wrong host.
        var h = '$host';
        if (!h.contains('://') && !h.startsWith('[') && h.contains(':')) {
          h = h.split(':').first;
        }
        if (h.isEmpty) return;
        _rememberCookieHost(sourceUrl, h);
        // setCookieString parses a URL: a bare host would key
        // the jar by '' (empty Uri.host), losing the cookie's
        // host scope and breaking deletion of the real jar.
        http.setCookieString(
            h.contains('://') ? h : _cookieHostUrl(_normalizeCookieHost(h)),
            '${value ?? ''}',
            sourceUrl: sourceUrl);
      });
    }
  }

  /// Fetch one java.ajax request through SourceHttp (two-pass
  /// path). [req] is {key, url, options} from the JS side; url
  /// may carry a Legado ,{options} suffix, options may override
  /// it, and options.headers already carries the wrapper's
  /// current dynamic headers (changed headerMap entries, login
  /// header, per-host Cookie).
  ///
  /// Governance, same as the sync Rhino path: the fetch races
  /// the cancel token and counts against the effective
  /// [deadline] (throttling, retries and the HTTP layer's
  /// WebView fallback included, via totalBudget); dynamic
  /// header-JS headers and the login header are merged under
  /// per-request headers; Set-Cookie write-back is mirrored
  /// into [store] so the next pass sees it.
  Future<String> _fetchAjax(JsContext context, Map<dynamic, dynamic> req,
      DateTime deadline,
      {Map<String, dynamic>? store,
      Map<String, dynamic>? ajaxMetaCache}) async {
    _throwIfCancelledOrDeadline(context, deadline);
    final source = context.source;
    final baseUrl = context.baseUrl ?? source.bookSourceUrl;
    final parsed = AnalyzeUrl.parse(
      '${req['url'] ?? ''}',
      key: _stringVar(context, 'key'),
      page: _pageValue(context),
      baseUrl: baseUrl,
    );
    if (parsed.url.isEmpty) {
      throw const JsNotSupported('java.ajax 请求失败: url 为空');
    }
    final options = req['options'];
    // Header winning order: dynamic header-JS + login header
    // (base) < url ,{options} headers < java.ajax options
    // headers. Static source headers and dynamic headers are
    // also applied inside SourceHttp.fetch; merging the base
    // here makes the login header (which fetch does not know)
    // and the current dynamic values explicit per request.
    final headers = <String, String>{
      if (store != null) ..._ajaxBaseHeaders(context, store),
      ...parsed.headers,
    };
    var method = parsed.method;
    var body = parsed.body;
    var charset = parsed.charset;
    var webView = parsed.webView;
    if (options is Map && options.isNotEmpty) {
      final rawHeaders = options['headers'];
      if (rawHeaders is Map) {
        rawHeaders.forEach((k, v) {
          if (v != null) headers['$k'] = '$v';
        });
      }
      method =
          (options['method']?.toString() ?? method).toUpperCase();
      body = options['body']?.toString() ?? body;
      charset = options['charset']?.toString() ?? charset;
      if (options['webView'] == true) webView = true;
    }
    // Cookies set from JS should be sent even when the source's
    // cookie jar toggle is off (SourceHttp only adds jar
    // cookies when it is on). A Cookie the script set itself
    // (wrapper effective headers / options) wins.
    final cookie =
        http.cookieString(parsed.url, sourceUrl: source.bookSourceUrl);
    if (cookie.isNotEmpty &&
        !headers.keys.any((k) => k.toLowerCase() == 'cookie')) {
      headers['Cookie'] = cookie;
    }
    final analyzed = AnalyzedUrl(
      url: parsed.url,
      method: method,
      headers: headers,
      body: body,
      bodyJs: parsed.bodyJs,
      charset: charset,
      webView: webView,
      needsJs: parsed.needsJs,
      jsScript: parsed.jsScript,
      jsOption: parsed.jsOption,
    );
    try {
      // Bounded explore-style calls retry once; legacy calls
      // keep their retry count, still inside the hard budget.
      final resp = await http.fetch(
        source,
        analyzed,
        cancelToken: context.cancelToken,
        totalBudget: _fetchBudget(context, deadline),
        maxRetries: _isBounded(context) ? 1 : 3,
        scene: _isBounded(context) ? 'explore-js' : null,
      );
      if (store != null) {
        _syncStoreCookie(context, store, resp.finalUrl);
        if (resp.finalUrl != analyzed.url) {
          _syncStoreCookie(context, store, analyzed.url);
        }
      }
      // Real status for java.connect/ajaxAll on the next pass
      // (SourceResponse carries no headers/message).
      final cacheKey = '${req['key'] ?? ''}';
      if (ajaxMetaCache != null && cacheKey.isNotEmpty && resp.status > 0) {
        ajaxMetaCache[cacheKey] = {
          'code': resp.status,
          'message': '',
          'headers': <String, String>{},
          'url': resp.finalUrl,
        };
      }
      try {
        context.onHttpResponse
            ?.call(resp.status, resp.finalUrl, resp.bodyText.length);
      } catch (_) {}
      _throwIfCancelledOrDeadline(context, deadline);
      return resp.bodyText;
    } on DioException catch (e) {
      // Cancellation is never wrapped into JsNotSupported.
      if (CancelToken.isCancel(e) || _isCancelled(context)) {
        throw _cancelException(context);
      }
      if (_isDeadlinePassed(context, deadline)) {
        throw const JsTimeoutException(
            'JS 执行超时（java.ajax 耗尽时限），已停止该书源脚本');
      }
      throw JsNotSupported('java.ajax 请求失败(${analyzed.url}): $e');
    } on SourceHttpException catch (e) {
      if (e.statusCode != null) {
        try {
          context.onHttpResponse?.call(e.statusCode!, analyzed.url, 0);
        } catch (_) {}
      }
      if (_isCancelled(context)) throw _cancelException(context);
      if (e.kind == SourceHttpErrorKind.budgetExhausted ||
          _isDeadlinePassed(context, deadline)) {
        throw const JsTimeoutException(
            'JS 执行超时（java.ajax 耗尽时限），已停止该书源脚本');
      }
      throw JsNotSupported('java.ajax 请求失败(${analyzed.url}): $e');
    } catch (e) {
      if (_isCancelled(context)) throw _cancelException(context);
      if (e is JsNotSupported) rethrow;
      throw JsNotSupported('java.ajax 请求失败(${analyzed.url}): $e');
    }
  }

  String _wrap(
    String script,
    JsContext context, {
    required Map<String, String> loginInfo,
    required Map<String, dynamic> store,
    required Map<String, String> ajaxCache,
    Map<String, dynamic> ajaxMetaCache = const {},
    required Map<String, String> browserResults,
    bool libViaEval = false,
    String? jsLibOverride,
    bool libExternal = false,
  }) {
    final effectiveLib = jsLibOverride ?? context.source.jsLib;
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
      'nextChapterUrl',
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
      for (final m in re.allMatches(effectiveLib)) {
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
    // `this.xxx = ...` at jsLib top level lands on libScope in
    // Rhino (the jsLib exec scope) or window in WebView;
    // window/globalThis/self assignments land on window. Collect
    // all spellings (dot/bracket, plain/logical/compound assign)
    // and copy those onto the scope after jsLib runs, with an
    // eval fallback for the libScope case (see below).
    final libThisNames = <String>[];
    for (final re in [
      RegExp(
          r'(?:this|window|globalThis|self)\s*\.([A-Za-z_$][\w$]*)\s*(?:\|\|=|&&=|\?\?=|\+=|=(?![=>]))'),
      RegExp(
          r'''(?:this|window|globalThis|self)\s*\[\s*['"]([A-Za-z_$][\w$]*)['"]\s*\]\s*(?:\|\|=|&&=|\?\?=|\+=|=(?![=>]))'''),
    ]) {
      for (final name in declaredNames(re)) {
        if (!libThisNames.contains(name)) libThisNames.add(name);
      }
    }
    // Cookie snapshot: JS-set store cookies under the live jar
    // (see _cookieSnapshot; fresh Set-Cookie write-back wins).
    final cookieSnapshot = _cookieSnapshot(context, store);
    // Headers the script sees as source.headerMap: static +
    // dynamic header-JS + login headers, so getHeaderMap()
    // reflects what java.ajax will actually send. The wrapper
    // snapshots these as the initial set; only entries the
    // script changes afterwards are merged into ajax options.
    final initialHeaders = _ajaxBaseHeaders(context, store);
    return '''
(function(){ var __globalRef = this; try {
  // ---- Cross-source isolation -------------------------------------
  // Each source runs in its own WebView realm (see _JsRealm), so
  // this snapshot/restore is within-source hygiene: anything a
  // jsLib/script leaves on window, document, built-in prototypes,
  // web storage or timers is rolled back before the next eval of
  // the same source. Snapshot before running, restore on return.
  var __snap = (function(){
    var targets = [window];
    try { targets.push(document); } catch (e) {}
    [String, Array, Object, Number, Boolean, RegExp, Function, Date,
     Promise, Error].forEach(function(C){
      if (C && C.prototype) targets.push(C.prototype);
    });
    var saved = targets.map(function(t){
      var keys = {};
      try {
        Object.getOwnPropertyNames(t).forEach(function(k){
          try { keys[k] = Object.getOwnPropertyDescriptor(t, k); }
          catch (e) {}
        });
      } catch (e) {}
      return {t: t, keys: keys};
    });
    var storage = {};
    ['localStorage', 'sessionStorage'].forEach(function(n){
      try {
        var s = window[n], o = {};
        for (var i = 0; i < s.length; i++) {
          var k = s.key(i); o[k] = s.getItem(k);
        }
        storage[n] = o;
      } catch (e) {}
    });
    var bodyHtml = null;
    try { bodyHtml = document.body ? document.body.innerHTML : null; }
    catch (e) {}
    return {saved: saved, storage: storage, bodyHtml: bodyHtml};
  })();
  var __timers = [], __listeners = [];
  var __origSetTimeout = window.setTimeout;
  var __origSetInterval = window.setInterval;
  var __origClearTimeout = window.clearTimeout;
  var __origClearInterval = window.clearInterval;
  try {
    window.setTimeout = function(){
      var id = __origSetTimeout.apply(window, arguments);
      __timers.push(id); return id;
    };
    window.setInterval = function(){
      var id = __origSetInterval.apply(window, arguments);
      __timers.push(id); return id;
    };
  } catch (e) {}
  function __patchListeners(target){
    if (!target || !target.addEventListener) return;
    var orig = target.addEventListener;
    try {
      target.addEventListener = function(type, fn, opts){
        __listeners.push([target, type, fn, opts]);
        return orig.call(target, type, fn, opts);
      };
    } catch (e) {}
  }
  __patchListeners(window);
  try { __patchListeners(document); } catch (e) {}
  function __cleanup(){
    __timers.forEach(function(id){
      try { __origClearTimeout(id); } catch (e) {}
      try { __origClearInterval(id); } catch (e) {}
    });
    __listeners.forEach(function(l){
      try { l[0].removeEventListener(l[1], l[2], l[3]); } catch (e) {}
    });
    __snap.saved.forEach(function(entry){
      var t = entry.t, keys = entry.keys;
      try {
        Object.getOwnPropertyNames(t).forEach(function(k){
          if (!(k in keys)) { try { delete t[k]; } catch (e) {} }
        });
      } catch (e) {}
      Object.keys(keys).forEach(function(k){
        try {
          var cur = Object.getOwnPropertyDescriptor(t, k);
          if (!cur || cur.value !== keys[k].value ||
              cur.get !== keys[k].get || cur.set !== keys[k].set) {
            Object.defineProperty(t, k, keys[k]);
          }
        } catch (e) {}
      });
    });
    Object.keys(__snap.storage).forEach(function(n){
      try {
        var s = window[n], o = __snap.storage[n], cur = [];
        for (var i = 0; i < s.length; i++) cur.push(s.key(i));
        cur.forEach(function(k){ if (!(k in o)) s.removeItem(k); });
        Object.keys(o).forEach(function(k){
          if (s.getItem(k) !== o[k]) s.setItem(k, o[k]);
        });
      } catch (e) {}
    });
    try {
      if (__snap.bodyHtml !== null && document.body &&
          document.body.innerHTML !== __snap.bodyHtml) {
        document.body.innerHTML = __snap.bodyHtml;
      }
    } catch (e) {}
  }
  var result = ${jsonEncode(context.result ?? '')};
  var baseUrl = ${jsonEncode(context.baseUrl ?? context.source.bookSourceUrl)};
  var src = baseUrl;
  var nextChapterUrl = ${jsonEncode(_stringVar(context, 'nextChapterUrl'))};
  var key = ${jsonEncode(_stringVar(context, 'key'))};
  var page = ${_pageValue(context)};
  var __loginInfo = ${jsonEncode(loginJson)};
  var __store = ${jsonEncode(_jsonSafe(store))};
  var __ajaxCache = ${jsonEncode(ajaxCache)};
  var __browserResults = ${jsonEncode(browserResults)};
  var __cookies = ${jsonEncode(cookieSnapshot)};
  var __initialHeaders = ${jsonEncode(initialHeaders)};
  var __infoMap = ${jsonEncode(_jsonSafe(context.variables['infoMap'] ?? {}))};
  function __ns(name){ if (!__store[name] || typeof __store[name] !== 'object') __store[name] = {}; return __store[name]; }
  function __get(ns, k){ var v = __ns(ns)[String(k)]; return v == null ? '' : v; }
  function __put(ns, k, v){ __ns(ns)[String(k)] = v == null ? '' : (typeof v === 'object' ? JSON.stringify(v) : String(v)); return v; }
  function __host(url){ var m = String(url || '').match(/^[a-zA-Z][a-zA-Z0-9+.-]*:\\/\\/([^\\/?#]+)/); return m ? m[1] : String(url || ''); }
  // Cookie host key: bare host, no port (matches the Dart
  // jar snapshot keys; cookies ignore ports).
  function __cookieHost(url){
    var h = __host(url);
    return h.charAt(0) === '[' ? h : h.split(':')[0];
  }
  function __ajaxKey(url, options){ return JSON.stringify([String(url), options == null ? null : options]); }
  var __ajaxMeta = ${jsonEncode(_jsonSafe(ajaxMetaCache))};
  function __resolveAjaxUrl(url){
    var u = String(url || '');
    if (/^https?:\\/\\//i.test(u)) return u;
    var m = String(baseUrl || '').match(/^([a-zA-Z][a-zA-Z0-9+.-]*):\\/\\/([^/?#]+)([^?#]*)/);
    if (!m) return u;
    if (u.indexOf('//') === 0) return m[1] + ':' + u;
    if (u.charAt(0) === '/') return m[1] + '://' + m[2] + u;
    var dir = m[3] || '/';
    var slash = dir.lastIndexOf('/');
    dir = slash >= 0 ? dir.substring(0, slash + 1) : '/';
    return m[1] + '://' + m[2] + dir + u;
  }
  // Headers the script changed during this pass: headerMap
  // entries differing from the initial snapshot, plus the
  // current login header. Unchanged static/dynamic headers are
  // already sent by Dart (ajaxHeaders / SourceHttp), so they
  // are not repeated here where they would clobber fresher
  // dynamic values in the two-pass fetch.
  function __dynamicJsHeaders(){
    var headers = {};
    try {
      if (typeof __headerMap !== 'undefined' && __headerMap) {
        for (var k in __headerMap) {
          var v = __headerMap[k];
          if (typeof v === 'function') continue;
          if (typeof __headerMapInitial === 'undefined' ||
              __headerMapInitial[k] !== v) {
            headers[k] = String(v);
          }
        }
      }
    } catch (e) {}
    try {
      var login = __get('source', '__loginHeader');
      var obj = null;
      if (login && typeof login === 'object') obj = login;
      else if (login) { try { obj = JSON.parse(login); } catch (e2) {} }
      if (obj && typeof obj === 'object') {
        for (var k2 in obj) headers[k2] = String(obj[k2]);
      }
    } catch (e) {}
    return headers;
  }
  // Effective request options for both ajax paths: dynamic JS
  // headers and the current per-host cookie (JS setCookie
  // earlier in this pass included) under the script's own
  // options headers, which always win. The cache key stays on
  // the original url+options, so a regenerated token header
  // next pass still hits the cached body instead of refetching.
  function __effectiveAjaxOptions(url, options){
    var out = {};
    if (options && typeof options === 'object') {
      for (var k in options) out[k] = options[k];
    }
    if (out.body != null && typeof out.body === 'object') {
      out.body = JSON.stringify(out.body);
    }
    var headers = __dynamicJsHeaders();
    var host = __host(__resolveAjaxUrl(url));
    var hostNoPort = host.charAt(0) === '[' ? host : host.split(':')[0];
    var cookieStr = __cookies[host] || __cookies[hostNoPort] ||
        __get('cookie', host) || __get('cookie', hostNoPort) || '';
    var hasCookie = false;
    if (out.headers && typeof out.headers === 'object') {
      for (var h in out.headers) {
        if (String(h).toLowerCase() === 'cookie') hasCookie = true;
      }
    }
    if (cookieStr && !hasCookie) headers['Cookie'] = String(cookieStr);
    if (out.headers && typeof out.headers === 'object') {
      for (var h2 in out.headers) {
        if (out.headers[h2] != null) headers[h2] = String(out.headers[h2]);
      }
    } else if (typeof out.headers === 'string') {
      try {
        var parsed = JSON.parse(out.headers);
        if (parsed) {
          for (var h3 in parsed) headers[h3] = String(parsed[h3]);
        }
      } catch (e) {}
    }
    if (Object.keys(headers).length) out.headers = headers;
    else delete out.headers;
    return Object.keys(out).length ? out : null;
  }
  // Merge Set-Cookie from a sync ajax response into the cookie
  // snapshot and the store; Dart applies the store to the live
  // jar after the pass (_applyCookies), so the next pass/eval
  // sends the new cookies. Deletion (empty value, Max-Age<=0,
  // past Expires) is honoured.
  function __mergeSetCookie(host, raw){
    if (!host || raw == null || raw === '') return;
    if (host.charAt(0) !== '[') host = host.split(':')[0];
    var list = Array.isArray(raw) ? raw : [raw];
    var jar = {};
    var existing = __cookies[host] || __get('cookie', host) || '';
    String(existing).split(';').forEach(function(part){
      var pair = part.split('=');
      if (pair.length >= 2 && pair[0].trim()) {
        jar[pair[0].trim()] = pair.slice(1).join('=').trim();
      }
    });
    list.forEach(function(item){
      // Native may join several Set-Cookie headers with commas;
      // split only where a new cookie name= follows, so an
      // Expires date (which contains a comma) stays intact.
      String(item).split(/,(?=\\s*[A-Za-z0-9_.-]+=)/).forEach(function(cookie){
        var segs = cookie.split(';');
        var pair = segs[0].split('=');
        if (pair.length < 2) return;
        var name = pair[0].trim();
        if (!name) return;
        var value = pair.slice(1).join('=').trim();
        var del = !value;
        for (var i = 1; i < segs.length; i++) {
          var kv = segs[i].split('=');
          var an = kv[0].trim().toLowerCase();
          var av = kv.length > 1 ? kv.slice(1).join('=').trim() : '';
          if (an === 'max-age' && Number(av) <= 0) del = true;
          if (an === 'expires') {
            var t = Date.parse(av);
            if (!isNaN(t) && t <= Date.now()) del = true;
          }
        }
        if (del) delete jar[name]; else jar[name] = value;
      });
    });
    var merged = Object.keys(jar).map(function(k){
      return k + '=' + jar[k];
    }).join('; ');
    __cookies[host] = merged;
    __put('cookie', host, merged);
  }
  function __recordAjaxResponse(key, url, full){
    if (!full || typeof full !== 'object') {
      return full == null ? '' : String(full);
    }
    var body = full.body == null ? '' : String(full.body);
    var codeNum = Number(full.code);
    __ajaxMeta[key] = {
      // Real status from __wanxAjaxFullSync/__wanxAjaxAllSync;
      // 200 only when the native side reported no code at all.
      code: codeNum > 0 ? codeNum : 200,
      headers: full.headers || {},
      url: full.url || String(url || ''),
      message: full.message || ''
    };
    var headers = full.headers || {};
    var setCookie = full.setCookies || full.setCookie ||
        full.cookies || null;
    if (!setCookie) {
      for (var h in headers) {
        if (String(h).toLowerCase() === 'set-cookie') {
          setCookie = headers[h];
          break;
        }
      }
    }
    if (setCookie) {
      __mergeSetCookie(__host(full.url || __resolveAjaxUrl(url)), setCookie);
    }
    return body;
  }
  function __isAjaxCancelOrTimeout(e){
    // Exact native codes only: a generic 'cancel'/'timeout'
    // substring would false-positive on URLs containing those
    // words and block the two-pass fetch for ordinary errors.
    var msg = String(e && e.message ? e.message : e).toLowerCase();
    return msg.indexOf('rhino_cancelled') >= 0 ||
        msg.indexOf('rhino_timeout') >= 0;
  }
  function __isAjaxAbort(e){
    // Native verdicts that must never downgrade to a two-pass
    // Dart fetch: cancel/timeout already consumed the budget,
    // busy/duplicate mean the work is live elsewhere and a
    // retry would repeat side effects.
    var msg = String(e && e.message ? e.message : e).toLowerCase();
    return __isAjaxCancelOrTimeout(e) ||
        msg.indexOf('rhino_busy') >= 0 ||
        msg.indexOf('rhino_duplicate_eval_id') >= 0;
  }
  function __throwIfAjax404(k, url, allowErrorStatus){
    // java.ajax on a 404 is an explicit error on every path
    // (native sync fetch here, Dart two-pass via SourceHttp
    // classification, native fetch() bridge): the 404 body is
    // never handed to scripts as content that parses to an
    // empty list. java.connect/get/post/ajaxAll pass
    // allowErrorStatus and inspect the real code themselves.
    if (allowErrorStatus) return;
    var meta = __ajaxMeta[k];
    if (meta && Number(meta.code) === 404) {
      throw new Error('java.ajax 请求失败(' + (meta.url || String(url)) +
        '): HTTP 404 页面不存在，链接可能已失效或源站已下线该内容');
    }
  }
  function __ajaxBody(url, options, allowErrorStatus){
    var k = __ajaxKey(url, options);
    if (Object.prototype.hasOwnProperty.call(__ajaxCache, k)) {
      __throwIfAjax404(k, url, allowErrorStatus);
      return __ajaxCache[k];
    }
    var effective = __effectiveAjaxOptions(url, options);
    var resolved = __resolveAjaxUrl(url);
    // Rhino: blocking synchronous fetch (Legado java.ajax),
    // preferring the full response so status/headers/Set-Cookie
    // are recorded instead of discarded. The native side
    // enforces the eval deadline/cancel passed with the
    // channel call; an abort verdict (RHINO_CANCELLED /
    // RHINO_TIMEOUT / RHINO_BUSY) is rethrown, never
    // downgraded to a two-pass Dart fetch that would run past
    // the deadline. Ordinary network failures fall through to
    // the two-pass marker so Dart's HTTP layer (headers/
    // cookies/charset/WebView fallback) gets its chance.
    if (typeof __wanxAjaxFullSync === 'function') {
      try {
        var full = JSON.parse(__wanxAjaxFullSync(resolved, JSON.stringify(effective)));
        var body = __recordAjaxResponse(k, url, full);
        __ajaxCache[k] = body;
        __throwIfAjax404(k, url, allowErrorStatus);
        return body;
      } catch (e) {
        if (__isAjaxAbort(e)) throw e;
        // Our own 404 verdict above must not downgrade to a
        // two-pass Dart fetch of the same missing page.
        if (String(e && e.message ? e.message : e)
            .indexOf('HTTP 404') >= 0) throw e;
      }
    } else if (typeof __wanxAjaxSync === 'function') {
      try {
        var body2 = __wanxAjaxSync(resolved, JSON.stringify(effective));
        __ajaxCache[k] = body2;
        return body2;
      } catch (e) {
        if (__isAjaxAbort(e)) throw e;
        // Native fetch() throws on 404 with the same wording.
        if (String(e && e.message ? e.message : e)
            .indexOf('HTTP 404') >= 0) throw e;
      }
    }
    throw {__wanxAjax: [{key: k, url: String(url), options: effective}]};
  }
  function __response(body, url, meta){
    var m = meta || {};
    var codeNum = Number(m.code);
    var code = codeNum > 0 ? codeNum : 200;
    return {
      body: function(){ return body; },
      code: function(){ return code; },
      message: function(){ return m.message || 'OK'; },
      headers: function(){ return m.headers || {}; },
      url: function(){ return m.url || String(url || ''); },
      isSuccessful: function(){ return code >= 200 && code < 300; },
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
      if (Object.prototype.hasOwnProperty.call(__browserResults, url)) {
        return __browserResults[url];
      }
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
      // __ajaxBody goes through __wanxAjaxFullSync on Rhino
      // (real status/headers/Set-Cookie recorded in __ajaxMeta)
      // with effective headers/cookie and resolved url; abort
      // verdicts propagate instead of being swallowed into a
      // second fetch.
      var body = __ajaxBody(url, options, true);
      return __response(body, url, __ajaxMeta[__ajaxKey(url, options)]);
    },
    get: function(k){ return __get('java', k); },
    put: function(k, v){ return __put('java', k, v); },
    getVariable: function(k){ return __get('java', k); },
    putVariable: function(k, v){ return __put('java', k, v); },
    getCookie: function(url, k){
      var s = __cookies[__cookieHost(url)] || __cookies[__host(url)] ||
          __get('cookie', __cookieHost(url)) ||
          __get('cookie', __host(url)) || '';
      if (!k) return s;
      var parts = String(s).split(';');
      for (var i = 0; i < parts.length; i++) {
        var p = parts[i].split('=');
        if (p[0].trim() === String(k)) return p.slice(1).join('=').trim();
      }
      return '';
    },
    setCookie: function(url, cookie){
      var h = __cookieHost(url);
      __put('cookie', h, cookie);
      __cookies[h] = String(cookie);
      if (__host(url) !== h) {
        delete __cookies[__host(url)];
        try { delete __ns('cookie')[__host(url)]; } catch (e) {}
      }
    },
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
    removeCookie: function(url){
      var h = __cookieHost(url);
      __put('cookie', h, '');
      delete __cookies[h];
      if (__host(url) !== h) {
        delete __cookies[__host(url)];
        try { delete __ns('cookie')[__host(url)]; } catch (e) {}
      }
    },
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
  // Legado: java is the source object; source and java are the
  // same object. Source methods win for variable access so
  // getVariable/putVariable keep source-namespace semantics.
  try {
    ['getLoginInfo', 'getLoginInfoMap', 'getVariable', 'putVariable',
     'get', 'put', 'getKey', 'getTag'].forEach(function(k){
      if (source[k] !== undefined) java[k] = source[k];
    });
    java.bookSourceUrl = source.bookSourceUrl;
    java.bookSourceName = source.bookSourceName;
    source = java;
  } catch (e) {}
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
  // Quote unquoted attribute-selector values ([href^=/book/] ->
  // [href^="/book/"]): Jsoup tolerates them, the browser CSS parser
  // rejects values containing '/' etc.
  function __normCss(css){
    try {
      return String(css).replace(/\\[([^\\]=\\s~|^\$*]+)\\s*([~|^\$*]?=)\\s*([^\\s\\]'"]+)(\\s+[isIS])?\\]/g, '[\$1\$2\\"\$3\\"\$4]');
    } catch (e) { return css; }
  }
  function __qsa(node, css){
    return node.querySelectorAll ? node.querySelectorAll(__normCss(css)) : [];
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
      select: function(css){ return __els(__qsa(node, css)); },
      selectFirst: function(css){ var r = null; try { r = node.querySelector ? node.querySelector(__normCss(css)) : null; } catch (e) {} return r ? __el(r) : __emptyEl(); },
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
      toArray: function(){ return [e]; },
      toString: function(){ return node.outerHTML || String(node.textContent || ''); }
    };
    return e;
  }
  // Empty element stand-in: scripts chaining .select/.toArray/.text
  // on a missing element degrade to empty results instead of
  // throwing "Cannot read properties of null".
  function __emptyEl(){
    var e = __el(document.createElement('div'));
    e.toArray = function(){ return []; };
    return e;
  }
  function __els(list){
    var arr = []; for (var i=0;i<list.length;i++) arr.push(__el(list[i]));
    arr.size = function(){ return arr.length; };
    arr.first = function(){ return arr.length ? arr[0] : __emptyEl(); };
    arr.last = function(){ return arr.length ? arr[arr.length-1] : null; };
    arr.get = function(i){ return arr[i] || __emptyEl(); };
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
    root.select = function(css){ return __els(__qsa(doc, css)); };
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
    connect: function(url){ return { get: function(){ return __parseHtml(__ajaxBody(url, null, true)); }, post: function(){ return __parseHtml(__ajaxBody(url, {method:'POST'}, true)); }, header: function(){ return this; }, data: function(){ return this; }, timeout: function(){ return this; }, userAgent: function(){ return this; }, ignoreContentType: function(){ return this; } }; }
  }, nodes: {}, select: {} }, mozilla: { javascript: {} } };
  // Legado passes `result` as a Jsoup element / response object in
  // some rules, so scripts call result.select(...) / result.body()
  // on what is a plain string here. Add those as temporary
  // String/Array prototype methods (typeof result stays 'string',
  // which other scripts check); __cleanup removes them after eval.
  function __defProto(proto, name, fn){
    try {
      if (!(name in proto)) {
        Object.defineProperty(proto, name, {
          value: fn, writable: true, configurable: true,
          enumerable: false
        });
      }
    } catch (e) {}
  }
  ['select', 'selectFirst', 'text', 'html', 'outerHtml', 'attr']
      .forEach(function(name){
    __defProto(String.prototype, name, function(){
      var doc = __parseHtml(String(this));
      return doc[name].apply(doc, arguments);
    });
  });
  __defProto(String.prototype, 'body', function(){ return String(this); });
  __defProto(String.prototype, 'code', function(){ return 200; });
  __defProto(String.prototype, 'get', function(k){
    try {
      var o = JSON.parse(String(this));
      var v = o == null ? null : o[k];
      return v == null ? '' : v;
    } catch (e) { return ''; }
  });
  ['select', 'text', 'html', 'outerHtml', 'attr'].forEach(function(name){
    __defProto(Array.prototype, name, function(){
      var nodes = [];
      for (var i = 0; i < this.length; i++) {
        if (this[i] && this[i]._node) nodes.push(this[i]._node);
      }
      var els = nodes.length ? __els(nodes)
          : __parseHtml(this.join('')).select('body > *');
      return els[name].apply(els, arguments);
    });
  });
  __defProto(Array.prototype, 'first', function(){
    return this.length ? this[0] : null;
  });
  __defProto(Array.prototype, 'last', function(){
    return this.length ? this[this.length - 1] : null;
  });
  __defProto(Array.prototype, 'size', function(){ return this.length; });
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
  function __pkcsPad(data, blockSize){ blockSize=blockSize||16; var pad=blockSize-(data.length%blockSize),out=new Uint8Array(data.length+pad); out.set(data); for(var i=data.length;i<out.length;i++)out[i]=pad; return out; }
  function __pkcsUnpad(data, blockSize){ blockSize=blockSize||16; if(!data.length)return data; var pad=data[data.length-1]; if(pad<1||pad>blockSize||pad>data.length)throw new Error('bad padding'); return data.slice(0,data.length-pad); }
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
    key=__bytes(key); data=__bytes(data);
    var blockSize, encryptBlock, decryptBlock;
    if(algo==='AES'){
      if([16,24,32].indexOf(key.length)<0) throw new Error('AES key length '+key.length);
      iv=iv==null?new Uint8Array(16):__bytes(iv);
      if(mode==='GCM') return __aesGcm(key,iv,data,decrypt,aad,tagBits);
      var exp=__aesExpand(key);
      blockSize=16;
      encryptBlock=function(b){ return __aesBlock(b,exp,false); };
      decryptBlock=function(b){ return __aesBlock(b,exp,true); };
    } else if(algo==='DES'||algo==='DESEDE'||algo==='DES3'||algo==='TRIPLEDES'||algo==='3DES'){
      if([8,16,24].indexOf(key.length)<0) throw new Error('DES key length '+key.length);
      iv=iv==null?new Uint8Array(8):__bytes(iv);
      blockSize=8;
      encryptBlock=function(b){ return __desEdeBlock(b,key,false); };
      decryptBlock=function(b){ return __desEdeBlock(b,key,true); };
    } else throw new Error('暂不支持的算法: '+transformation);
    if(mode==='CFB'||mode==='OFB'||mode==='CTR'){
      // Full-block feedback modes; padding does not apply.
      var streamOut=new Uint8Array(data.length),feedback=iv.slice(0,blockSize);
      if(feedback.length<blockSize){ var fb=new Uint8Array(blockSize); fb.set(feedback); feedback=fb; }
      for(var soff=0;soff<data.length;soff+=blockSize){
        var keyStream=encryptBlock(feedback);
        var chunk=Math.min(blockSize,data.length-soff);
        for(var si=0;si<chunk;si++) streamOut[soff+si]=data[soff+si]^keyStream[si];
        if(mode==='CFB') feedback=(decrypt?data:streamOut).slice(soff,soff+blockSize);
        else if(mode==='OFB') feedback=keyStream;
        else { // CTR: increment big-endian counter
          feedback=feedback.slice();
          for(var ci=blockSize-1;ci>=0;ci--){ feedback[ci]=(feedback[ci]+1)&255; if(feedback[ci])break; }
        }
        if(feedback.length<blockSize){ var fb2=new Uint8Array(blockSize); fb2.set(feedback); feedback=fb2; }
      }
      return streamOut;
    }
    var input=data;
    if(!decrypt&&pad!=='NOPADDING') input=__pkcsPad(input,blockSize);
    if(input.length%blockSize!==0) throw new Error('data length not multiple of '+blockSize);
    var out=new Uint8Array(input.length),prev=iv;
    for(var off=0;off<input.length;off+=blockSize){ var block=input.slice(off,off+blockSize),res;
      if(mode==='CBC'&&!decrypt){ for(var i=0;i<blockSize;i++)block[i]^=prev[i]; res=encryptBlock(block); prev=res; }
      else if(mode==='CBC'&&decrypt){ res=decryptBlock(block); for(var i=0;i<blockSize;i++)res[i]^=prev[i]; prev=block; }
      else if(mode==='ECB'){ res=decrypt?decryptBlock(block):encryptBlock(block); }
      else throw new Error('暂不支持的模式: '+transformation);
      out.set(res,off); }
    if(decrypt&&pad!=='NOPADDING') out=__pkcsUnpad(out,blockSize);
    return out; }
  // ---- Synchronous DES / TripleDES (ECB/CBC/CFB/OFB/CTR) ----
  var __desIP = [58,50,42,34,26,18,10,2,60,52,44,36,28,20,12,4,62,54,46,38,30,22,14,6,64,56,48,40,32,24,16,8,57,49,41,33,25,17,9,1,59,51,43,35,27,19,11,3,61,53,45,37,29,21,13,5,63,55,47,39,31,23,15,7];
  var __desFP = [40,8,48,16,56,24,64,32,39,7,47,15,55,23,63,31,38,6,46,14,54,22,62,30,37,5,45,13,53,21,61,29,36,4,44,12,52,20,60,28,35,3,43,11,51,19,59,27,34,2,42,10,50,18,58,26,33,1,41,9,49,17,57,25];
  var __desE = [32,1,2,3,4,5,4,5,6,7,8,9,8,9,10,11,12,13,12,13,14,15,16,17,16,17,18,19,20,21,20,21,22,23,24,25,24,25,26,27,28,29,28,29,30,31,32,1];
  var __desP = [16,7,20,21,29,12,28,17,1,15,23,26,5,18,31,10,2,8,24,14,32,27,3,9,19,13,30,6,22,11,4,25];
  var __desPC1 = [57,49,41,33,25,17,9,1,58,50,42,34,26,18,10,2,59,51,43,35,27,19,11,3,60,52,44,36,63,55,47,39,31,23,15,7,62,54,46,38,30,22,14,6,61,53,45,37,29,21,13,5,28,20,12,4];
  var __desPC2 = [14,17,11,24,1,5,3,28,15,6,21,10,23,19,12,4,26,8,16,7,27,20,13,2,41,52,31,37,47,55,30,40,51,45,33,48,44,49,39,56,34,53,46,42,50,36,29,32];
  var __desRot = [1,1,2,2,2,2,2,2,1,2,2,2,2,2,2,1];
  var __desS = [
    [[14,4,13,1,2,15,11,8,3,10,6,12,5,9,0,7],[0,15,7,4,14,2,13,1,10,6,12,11,9,5,3,8],[4,1,14,8,13,6,2,11,15,12,9,7,3,10,5,0],[15,12,8,2,4,9,1,7,5,11,3,14,10,0,6,13]],
    [[15,1,8,14,6,11,3,4,9,7,2,13,12,0,5,10],[3,13,4,7,15,2,8,14,12,0,1,10,6,9,11,5],[0,14,7,11,10,4,13,1,5,8,12,6,9,3,2,15],[13,8,10,1,3,15,4,2,11,6,7,12,0,5,14,9]],
    [[10,0,9,14,6,3,15,5,1,13,12,7,11,4,2,8],[13,7,0,9,3,4,6,10,2,8,5,14,12,11,15,1],[13,6,4,9,8,15,3,0,11,1,2,12,5,10,14,7],[1,10,13,0,6,9,8,7,4,15,14,3,11,5,2,12]],
    [[7,13,14,3,0,6,9,10,1,2,8,5,11,12,4,15],[13,8,11,5,6,15,0,3,4,7,2,12,1,10,14,9],[10,6,9,0,12,11,7,13,15,1,3,14,5,2,8,4],[3,15,0,6,10,1,13,8,9,4,5,11,12,7,2,14]],
    [[2,12,4,1,7,10,11,6,8,5,3,15,13,0,14,9],[14,11,2,12,4,7,13,1,5,0,15,10,3,9,8,6],[4,2,1,11,10,13,7,8,15,9,12,5,6,3,0,14],[11,8,12,7,1,14,2,13,6,15,0,9,10,4,5,3]],
    [[12,1,10,15,9,2,6,8,0,13,3,4,14,7,5,11],[10,15,4,2,7,12,9,5,6,1,13,14,0,11,3,8],[9,14,15,5,2,8,12,3,7,0,4,10,1,13,11,6],[4,3,2,12,9,5,15,10,11,14,1,7,6,0,8,13]],
    [[4,11,2,14,15,0,8,13,3,12,9,7,5,10,6,1],[13,0,11,7,4,9,1,10,14,3,5,12,2,15,8,6],[1,4,11,13,12,3,7,14,10,15,6,8,0,5,9,2],[6,11,13,8,1,4,10,7,9,5,0,15,14,2,3,12]],
    [[13,2,8,4,6,15,11,1,10,9,3,14,5,0,12,7],[1,15,13,8,10,3,7,4,12,5,6,11,0,14,9,2],[7,11,4,1,9,12,14,2,0,6,10,13,15,3,5,8],[2,1,14,7,4,10,8,13,15,12,9,0,3,5,6,11]]];
  function __desPermute(input, table){
    var out = new Uint8Array(Math.ceil(table.length / 8));
    for (var i = 0; i < table.length; i++) {
      var bit = (input[(table[i] - 1) >> 3] >> (7 - ((table[i] - 1) & 7))) & 1;
      if (bit) out[i >> 3] |= 1 << (7 - (i & 7));
    }
    return out;
  }
  function __desSubkeys(key){
    var cd = __desPermute(key, __desPC1);
    var c = [], d = [], i;
    for (i = 0; i < 28; i++) {
      c.push((cd[i >> 3] >> (7 - (i & 7))) & 1);
      d.push((cd[(i + 28) >> 3] >> (7 - ((i + 28) & 7))) & 1);
    }
    var subs = [];
    for (var round = 0; round < 16; round++) {
      var rot = __desRot[round];
      c = c.slice(rot).concat(c.slice(0, rot));
      d = d.slice(rot).concat(d.slice(0, rot));
      var both = c.concat(d), sub = new Uint8Array(6);
      for (i = 0; i < 48; i++) if (both[__desPC2[i] - 1]) sub[i >> 3] |= 1 << (7 - (i & 7));
      subs.push(sub);
    }
    return subs;
  }
  function __desBlock(input, key, decrypt){
    var subs = __desSubkeys(key);
    var block = __desPermute(input, __desIP);
    var l = block.slice(0, 4), r = block.slice(4, 8);
    for (var round = 0; round < 16; round++) {
      var sub = subs[decrypt ? 15 - round : round];
      var expanded = __desPermute(r, __desE);
      for (var i = 0; i < 6; i++) expanded[i] ^= sub[i];
      var sOut = new Uint8Array(4);
      for (var box = 0; box < 8; box++) {
        var bits = [];
        for (var b = 0; b < 6; b++) {
          var pos = box * 6 + b;
          bits.push((expanded[pos >> 3] >> (7 - (pos & 7))) & 1);
        }
        var row = (bits[0] << 1) | bits[5];
        var col = (bits[1] << 3) | (bits[2] << 2) | (bits[3] << 1) | bits[4];
        var value = __desS[box][row][col];
        if (box % 2 === 0) sOut[box >> 1] |= value << 4;
        else sOut[box >> 1] |= value;
      }
      var f = __desPermute(sOut, __desP);
      var next = new Uint8Array(4);
      for (var j = 0; j < 4; j++) next[j] = l[j] ^ f[j];
      l = r; r = next;
    }
    var pre = new Uint8Array(8);
    pre.set(r, 0); pre.set(l, 4);
    return __desPermute(pre, __desFP);
  }
  function __desEdeBlock(input, key, decrypt){
    // 8-byte key: single DES; 16-byte: K1 K2 K1; 24-byte: K1 K2 K3.
    if (key.length === 8) return __desBlock(input, key, decrypt);
    var k1 = key.slice(0, 8), k2 = key.slice(8, 16);
    var k3 = key.length >= 24 ? key.slice(16, 24) : k1;
    if (!decrypt) {
      return __desBlock(__desBlock(__desBlock(input, k1, false), k2, true), k3, false);
    }
    return __desBlock(__desBlock(__desBlock(input, k3, true), k2, false), k1, true);
  }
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
  // Unknown Packages.* classes degrade to a callable no-op object
  // instead of throwing TypeError and blanking the whole eval.
  function __pkgFallback(obj){
    if (typeof Proxy === 'undefined' || !obj || typeof obj !== 'object') return obj;
    return new Proxy(obj, {
      get: function(target, prop){
        if (prop in target) {
          var v = target[prop];
          return (v && typeof v === 'object') ? __pkgFallback(v) : v;
        }
        if (typeof prop === 'symbol' || prop === 'then') return undefined;
        var f = function(){ return ''; };
        return __pkgFallback(f);
      },
      apply: function(target, thisArg, args){
        try { return target.apply(thisArg, args); } catch (e) { return ''; }
      }
    });
  }
  Packages = __pkgFallback(Packages);
  // Extra java.* APIs (overwrite/add; previous semantics kept where noted)
  java.get = function(a, b){
    if (typeof a === 'string' && /^https?:\\/\\//.test(a)) {
      var opts = null;
      if (b && typeof b === 'object') opts = { headers: b };
      return __response(__ajaxBody(a, opts, true), a, __ajaxMeta[__ajaxKey(a, opts)]);
    }
    return __get('java', a);
  };
  java.post = function(url, body, headers){
    var opts = { method: 'POST', body: body == null ? '' : String(body) };
    if (headers && typeof headers === 'object') opts.headers = headers;
    return __response(__ajaxBody(url, opts, true), url, __ajaxMeta[__ajaxKey(url, opts)]);
  };
  java.getResponse = function(url, headers){ return java.get(url, headers); };
  java.getStrResponse = java.getResponse;
  java.head = function(url){ return __response(__ajaxBody(url, {method:'HEAD'}, true), url, __ajaxMeta[__ajaxKey(url, {method:'HEAD'})]); };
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
  ${chineseConvertJs}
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
    return els.length ? els[0] : __emptyEl();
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
        else { try { found = __qsa(node, step); } catch(e){} }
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
  // ---- Incremental compat round 2 (additive; existing paths kept) ----
  // Pure-JS SHA-1 / SHA-256 / HMAC, Inflater, CryptoJS subset, richer
  // rule parsing, book/chapter/source fields, Map-like headers, etc.
  function __decodeBytes(b, charset){
    var u = b instanceof Uint8Array ? b : new Uint8Array(b || []);
    var cs = String(charset || 'utf-8').toLowerCase().replace('_', '-');
    if (cs === 'utf8') cs = 'utf-8';
    if (cs === 'gb2312' || cs === 'gb-2312') cs = 'gbk';
    if (cs !== 'utf-8' && typeof TextDecoder !== 'undefined') {
      try { return new TextDecoder(cs).decode(u); } catch (e) {}
    }
    return __str(u);
  }
  function __encodeString(s, charset){
    // TextEncoder only does UTF-8; GBK etc. degrade to UTF-8 bytes.
    return __bytes(String(s == null ? '' : s));
  }
  function __sha1(input){
    var bytes = __bytes(input), origLen = bytes.length;
    var msg = Array.prototype.slice.call(bytes); msg.push(0x80);
    while (msg.length % 64 !== 56) msg.push(0);
    var bitLen = origLen * 8;
    for (var i = 7; i >= 0; i--) msg.push(Math.floor(bitLen / Math.pow(2, i * 8)) % 256);
    var h0 = 0x67452301, h1 = 0xEFCDAB89, h2 = 0x98BADCFE, h3 = 0x10325476, h4 = 0xC3D2E1F0;
    var w = new Array(80);
    for (var off = 0; off < msg.length; off += 64) {
      for (var t = 0; t < 16; t++)
        w[t] = (msg[off + t * 4] << 24) | (msg[off + t * 4 + 1] << 16) | (msg[off + t * 4 + 2] << 8) | msg[off + t * 4 + 3];
      for (var t2 = 16; t2 < 80; t2++) {
        var x = w[t2 - 3] ^ w[t2 - 8] ^ w[t2 - 14] ^ w[t2 - 16];
        w[t2] = (x << 1) | (x >>> 31);
      }
      var a = h0, b = h1, c = h2, d = h3, e = h4;
      for (var t3 = 0; t3 < 80; t3++) {
        var f, k;
        if (t3 < 20) { f = (b & c) | (~b & d); k = 0x5A827999; }
        else if (t3 < 40) { f = b ^ c ^ d; k = 0x6ED9EBA1; }
        else if (t3 < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC; }
        else { f = b ^ c ^ d; k = 0xCA62C1D6; }
        var tmp = (((a << 5) | (a >>> 27)) + f + e + k + w[t3]) | 0;
        e = d; d = c; c = (b << 30) | (b >>> 2); b = a; a = tmp;
      }
      h0 = (h0 + a) | 0; h1 = (h1 + b) | 0; h2 = (h2 + c) | 0; h3 = (h3 + d) | 0; h4 = (h4 + e) | 0;
    }
    var out = new Uint8Array(20), hs = [h0, h1, h2, h3, h4];
    for (var i2 = 0; i2 < 5; i2++) for (var j = 0; j < 4; j++) out[i2 * 4 + j] = (hs[i2] >>> (24 - j * 8)) & 255;
    return out;
  }
  function __sha256(input){
    var K = [0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
      0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
      0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
      0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
      0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
      0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
      0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
      0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2];
    var bytes = __bytes(input), origLen = bytes.length;
    var msg = Array.prototype.slice.call(bytes); msg.push(0x80);
    while (msg.length % 64 !== 56) msg.push(0);
    var bitLen = origLen * 8;
    for (var i = 7; i >= 0; i--) msg.push(Math.floor(bitLen / Math.pow(2, i * 8)) % 256);
    var H = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19];
    var w = new Array(64);
    function rr(x, n){ return (x >>> n) | (x << (32 - n)); }
    for (var off = 0; off < msg.length; off += 64) {
      for (var t = 0; t < 16; t++)
        w[t] = (msg[off + t * 4] << 24) | (msg[off + t * 4 + 1] << 16) | (msg[off + t * 4 + 2] << 8) | msg[off + t * 4 + 3];
      for (var t2 = 16; t2 < 64; t2++) {
        var s0 = rr(w[t2 - 15], 7) ^ rr(w[t2 - 15], 18) ^ (w[t2 - 15] >>> 3);
        var s1 = rr(w[t2 - 2], 17) ^ rr(w[t2 - 2], 19) ^ (w[t2 - 2] >>> 10);
        w[t2] = (w[t2 - 16] + s0 + w[t2 - 7] + s1) | 0;
      }
      var a = H[0], b = H[1], c = H[2], d = H[3], e = H[4], f = H[5], g = H[6], h = H[7];
      for (var t3 = 0; t3 < 64; t3++) {
        var S1 = rr(e, 6) ^ rr(e, 11) ^ rr(e, 25);
        var ch = (e & f) ^ (~e & g);
        var t1 = (h + S1 + ch + K[t3] + w[t3]) | 0;
        var S0 = rr(a, 2) ^ rr(a, 13) ^ rr(a, 22);
        var maj = (a & b) ^ (a & c) ^ (b & c);
        var t2v = (S0 + maj) | 0;
        h = g; g = f; f = e; e = (d + t1) | 0; d = c; c = b; b = a; a = (t1 + t2v) | 0;
      }
      H[0] = (H[0] + a) | 0; H[1] = (H[1] + b) | 0; H[2] = (H[2] + c) | 0; H[3] = (H[3] + d) | 0;
      H[4] = (H[4] + e) | 0; H[5] = (H[5] + f) | 0; H[6] = (H[6] + g) | 0; H[7] = (H[7] + h) | 0;
    }
    var out = new Uint8Array(32);
    for (var i2 = 0; i2 < 8; i2++) for (var j = 0; j < 4; j++) out[i2 * 4 + j] = (H[i2] >>> (24 - j * 8)) & 255;
    return out;
  }
  function __digestBytes(algo, data){
    var a = String(algo || '').toUpperCase().replace(/[-_ ]/g, '');
    if (a === 'MD5') return __md5(data);
    if (a === 'SHA1') return __sha1(data);
    if (a === 'SHA256') return __sha256(data);
    throw new Error('暂不支持的摘要算法: ' + algo);
  }
  function __hmacBytes(algo, key, data){
    var a = String(algo || '').toUpperCase().replace(/[-_ ]/g, '');
    var hash = a === 'HMACMD5' || a === 'MD5' ? __md5
      : a === 'HMACSHA1' || a === 'SHA1' ? __sha1
      : a === 'HMACSHA256' || a === 'SHA256' ? __sha256 : null;
    if (!hash) throw new Error('暂不支持的 Mac 算法: ' + algo);
    var k = __bytes(key);
    if (k.length > 64) k = hash(k);
    var ipad = new Uint8Array(64), opad = new Uint8Array(64);
    for (var i = 0; i < 64; i++) {
      var kb = i < k.length ? k[i] : 0;
      ipad[i] = kb ^ 0x36; opad[i] = kb ^ 0x5c;
    }
    var inner = new Uint8Array(64 + __bytes(data).length);
    inner.set(ipad); inner.set(__bytes(data), 64);
    var innerHash = hash(inner);
    var outer = new Uint8Array(64 + innerHash.length);
    outer.set(opad); outer.set(innerHash, 64);
    return hash(outer);
  }
  function __mapLike(obj){
    var target = {};
    if (obj) for (var k in obj) target[k] = obj[k];
    var methods = {
      get: function(k){ return Object.prototype.hasOwnProperty.call(target, k) ? target[k] : null; },
      put: function(k, v){ var old = Object.prototype.hasOwnProperty.call(target, k) ? target[k] : null; target[k] = v; return old; },
      containsKey: function(k){ return Object.prototype.hasOwnProperty.call(target, k); },
      remove: function(k){ var old = Object.prototype.hasOwnProperty.call(target, k) ? target[k] : null; delete target[k]; return old; },
      size: function(){ return Object.keys(target).length; },
      isEmpty: function(){ return Object.keys(target).length === 0; },
      keySet: function(){ return Object.keys(target); },
      values: function(){ return Object.keys(target).map(function(k){ return target[k]; }); },
      clear: function(){ for (var k2 in target) delete target[k2]; },
      putAll: function(m){ if (m) for (var k3 in m) target[k3] = m[k3]; }
    };
    if (typeof Proxy === 'undefined') {
      for (var m in methods) Object.defineProperty(target, m, { value: methods[m], enumerable: false });
      return target;
    }
    return new Proxy(target, {
      get: function(t, p){ if (p in methods) return methods[p]; return t[p]; },
      set: function(t, p, v){ t[p] = v; return true; },
      has: function(t, p){ return (p in t) || (p in methods); }
    });
  }
  // ---- java.util.zip.Inflater: pure-JS inflate (RFC 1951) ----
  function __inflateBytes(input, nowrap){
    var data = input instanceof Uint8Array ? input : new Uint8Array(input || []);
    var pos = 0;
    if (!nowrap) {
      if (data.length < 2) throw new Error('Inflater: zlib 数据太短');
      pos = 2; // zlib header; adler32 trailer is ignored
    }
    var bitBuf = 0, bitCnt = 0;
    function bits(n){
      while (bitCnt < n) {
        if (pos >= data.length) throw new Error('Inflater: 数据不完整');
        bitBuf |= data[pos++] << bitCnt; bitCnt += 8;
      }
      var v = bitBuf & ((1 << n) - 1);
      bitBuf >>= n; bitCnt -= n;
      return v;
    }
    function buildHuff(lengths){
      var counts = [], i;
      for (i = 0; i <= 15; i++) counts[i] = 0;
      for (i = 0; i < lengths.length; i++) counts[lengths[i]]++;
      counts[0] = 0;
      var next = [], code = 0;
      for (i = 1; i <= 15; i++) { code = (code + counts[i - 1]) << 1; next[i] = code; }
      var table = {};
      for (i = 0; i < lengths.length; i++) {
        if (lengths[i]) { table[(lengths[i] << 16) | next[lengths[i]]++] = i; }
      }
      return table;
    }
    function decode(table){
      var code = 0;
      for (var len = 1; len <= 15; len++) {
        code = (code << 1) | bits(1);
        var sym = table[(len << 16) | code];
        if (sym !== undefined) return sym;
      }
      throw new Error('Inflater: 无效的 Huffman 编码');
    }
    var LEN_BASE = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258];
    var LEN_EXTRA = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0];
    var DIST_BASE = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577];
    var DIST_EXTRA = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13];
    var out = [];
    var finalBlock = false;
    while (!finalBlock) {
      finalBlock = bits(1) === 1;
      var type = bits(2);
      if (type === 0) {
        bitBuf = 0; bitCnt = 0;
        if (pos + 4 > data.length) throw new Error('Inflater: 数据不完整');
        var slen = data[pos] | (data[pos + 1] << 8); pos += 4;
        for (var i = 0; i < slen; i++) {
          if (pos >= data.length) throw new Error('Inflater: 数据不完整');
          out.push(data[pos++]);
        }
      } else if (type === 1 || type === 2) {
        var litLens, distLens;
        if (type === 1) {
          litLens = []; distLens = [];
          for (var i2 = 0; i2 < 288; i2++) litLens.push(i2 < 144 ? 8 : i2 < 256 ? 9 : i2 < 280 ? 7 : 8);
          for (var i3 = 0; i3 < 30; i3++) distLens.push(5);
        } else {
          var hlit = bits(5) + 257, hdist = bits(5) + 1, hclen = bits(4) + 4;
          var order = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15];
          var clLens = [];
          for (var i4 = 0; i4 < 19; i4++) clLens.push(0);
          for (var i5 = 0; i5 < hclen; i5++) clLens[order[i5]] = bits(3);
          var clTable = buildHuff(clLens);
          var lens = [];
          while (lens.length < hlit + hdist) {
            var sym = decode(clTable);
            if (sym < 16) lens.push(sym);
            else if (sym === 16) {
              if (!lens.length) throw new Error('Inflater: 无效的重复长度');
              var prev = lens[lens.length - 1], rep = 3 + bits(2);
              for (var r = 0; r < rep; r++) lens.push(prev);
            } else if (sym === 17) {
              var rep2 = 3 + bits(3);
              for (var r2 = 0; r2 < rep2; r2++) lens.push(0);
            } else {
              var rep3 = 11 + bits(7);
              for (var r3 = 0; r3 < rep3; r3++) lens.push(0);
            }
          }
          litLens = lens.slice(0, hlit);
          distLens = lens.slice(hlit, hlit + hdist);
        }
        var litTable = buildHuff(litLens), distTable = buildHuff(distLens);
        for (;;) {
          var s = decode(litTable);
          if (s < 256) { out.push(s); continue; }
          if (s === 256) break;
          var li = s - 257;
          if (li >= LEN_BASE.length) throw new Error('Inflater: 无效的长度码');
          var length = LEN_BASE[li] + (LEN_EXTRA[li] ? bits(LEN_EXTRA[li]) : 0);
          var ds = decode(distTable);
          if (ds >= DIST_BASE.length) throw new Error('Inflater: 无效的距离码');
          var dist = DIST_BASE[ds] + (DIST_EXTRA[ds] ? bits(DIST_EXTRA[ds]) : 0);
          if (dist > out.length) throw new Error('Inflater: 距离超出已解压数据');
          var start = out.length - dist;
          for (var k = 0; k < length; k++) out.push(out[start + k]);
        }
      } else {
        throw new Error('Inflater: 无效的块类型');
      }
    }
    return new Uint8Array(out);
  }
  function __Inflater(nowrap){
    var self = {
      _nowrap: !!nowrap, _input: null, _out: null, _pos: 0, _finished: false,
      setInput: function(bytes, off, len){
        var u = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes || []);
        var o = off || 0;
        self._input = u.slice(o, len == null ? u.length : o + len);
        self._out = null; self._pos = 0; self._finished = false;
      },
      setDictionary: function(){ /* preset dictionaries unsupported */ },
      inflate: function(outArr, off, len){
        if (!outArr || outArr.length === 0) return 0;
        if (self._out === null) {
          if (self._input === null) return 0;
          self._out = __inflateBytes(self._input, self._nowrap);
        }
        var o = off || 0;
        var cap = len == null ? outArr.length - o : len;
        var n = Math.min(cap, self._out.length - self._pos);
        for (var i = 0; i < n; i++) outArr[o + i] = self._out[self._pos + i];
        self._pos += n;
        if (self._pos >= self._out.length) self._finished = true;
        return n;
      },
      finished: function(){ return self._finished; },
      needsInput: function(){
        if (self._input === null) return true;
        if (self._out === null) return false;
        return self._pos >= self._out.length;
      },
      needsDictionary: function(){ return false; },
      getTotalOut: function(){ return self._pos; },
      getTotalIn: function(){ return self._finished && self._input ? self._input.length : 0; },
      reset: function(){ self._input = null; self._out = null; self._pos = 0; self._finished = false; },
      end: function(){}
    };
    return self;
  }
  // ---- java.lang.String constructor + String.prototype.getBytes ----
  function __JavaString(){
    var args = arguments, str = '';
    if (args.length === 0) str = '';
    else if (typeof args[0] === 'string' || args[0] instanceof String) str = String(args[0]);
    else if (args[0] instanceof Uint8Array || Array.isArray(args[0])) {
      var arr = args[0];
      if (Array.isArray(arr) && arr.length && typeof arr[0] === 'string') {
        str = arr.join('');
      } else {
        var u = arr instanceof Uint8Array ? arr : new Uint8Array(arr);
        var charset = 'utf-8';
        if (typeof args[1] === 'number') {
          var off = args[1], len = typeof args[2] === 'number' ? args[2] : u.length - off;
          u = u.slice(off, off + len);
          if (args[3]) charset = args[3];
        } else if (args[1]) charset = args[1];
        str = __decodeBytes(u, charset);
      }
    } else str = String(args[0]);
    var obj = new String(str);
    Object.defineProperty(obj, 'getBytes', {
      value: function(charset){ return __encodeString(String(obj), charset); },
      enumerable: false, writable: true, configurable: true
    });
    return obj;
  }
  __JavaString.valueOf = function(v){ return String(v == null ? '' : v); };
  __JavaString.format = function(){ return String(arguments[0]); };
  __JavaString.copyValueOf = function(a){ return Array.isArray(a) ? a.join('') : String(a); };
  try {
    if (!String.prototype.getBytes) {
      Object.defineProperty(String.prototype, 'getBytes', {
        value: function(charset){ return __encodeString(String(this), charset); },
        enumerable: false, writable: true, configurable: true
      });
    }
  } catch (e) {}
  Packages.java.lang.String = __JavaString;
  // ---- MessageDigest / Mac with correct algorithms ----
  Packages.java.security.MessageDigest = {
    getInstance: function(algo){
      var norm = String(algo || '').toUpperCase().replace(/[-_ ]/g, '');
      if (norm !== 'MD5' && norm !== 'SHA1' && norm !== 'SHA256')
        throw new Error('暂不支持的摘要算法: ' + algo);
      var buf = [];
      var md = {
        update: function(input, off, len){
          var u = __bytes(input);
          if (typeof off === 'number') u = u.slice(off, len == null ? u.length : off + len);
          for (var i = 0; i < u.length; i++) buf.push(u[i]);
        },
        digest: function(input){
          if (input !== undefined) md.update(input);
          var out = __digestBytes(algo, new Uint8Array(buf));
          buf = [];
          return out;
        },
        reset: function(){ buf = []; },
        getAlgorithm: function(){ return String(algo); },
        clone: function(){ return Packages.java.security.MessageDigest.getInstance(algo); }
      };
      return md;
    },
    isEqual: function(a, b){
      var x = __bytes(a), y = __bytes(b);
      if (x.length !== y.length) return false;
      for (var i = 0; i < x.length; i++) if (x[i] !== y[i]) return false;
      return true;
    }
  };
  Packages.javax.crypto.Mac = {
    getInstance: function(algo){
      var key = null, buf = [];
      var mac = {
        init: function(keySpec){
          key = keySpec && keySpec.key !== undefined ? keySpec.key : keySpec;
          buf = [];
          return mac;
        },
        update: function(input){
          var u = __bytes(input);
          for (var i = 0; i < u.length; i++) buf.push(u[i]);
        },
        doFinal: function(input){
          if (input !== undefined) mac.update(input);
          var out = __hmacBytes(algo, key, new Uint8Array(buf));
          buf = [];
          return out;
        },
        reset: function(){ buf = []; },
        getAlgorithm: function(){ return String(algo); },
        getMacLength: function(){ return __hmacBytes(algo, key || '', '').length; }
      };
      return mac;
    }
  };
  Packages.java.util.zip.Inflater = __Inflater;
  // ---- java.* crypto / misc extras ----
  java.sha1Encode = function(s){ return __hex(__sha1(s)); };
  java.sha256Encode = function(s){ return __hex(__sha256(s)); };
  java.digestHex = function(data, algo){ return __hex(__digestBytes(algo || 'MD5', data)); };
  java.aesBase64DecodeToString = function(data, key, transformation, iv){
    return __str(__cipherRun(transformation || 'AES/CBC/PKCS5Padding', key, iv, __b64dec(data), true));
  };
  java.aesBase64EncodeToString = function(data, key, transformation, iv){
    return __b64enc(__cipherRun(transformation || 'AES/CBC/PKCS5Padding', key, iv, data, false));
  };
  java.toNumChapter = function(s){
    var digits = {'零':0,'一':1,'二':2,'两':2,'三':3,'四':4,'五':5,'六':6,'七':7,'八':8,'九':9};
    var small = {'十':10,'百':100,'千':1000};
    var big = {'万':10000,'亿':100000000};
    return String(s == null ? '' : s).replace(/[零一二两三四五六七八九十百千万亿]+/g, function(seq){
      if (seq === '万' || seq === '亿') return seq;
      var total = 0, section = 0, num = 0, hasNum = false;
      for (var i = 0; i < seq.length; i++) {
        var ch = seq[i];
        if (ch in digits) { num = digits[ch]; hasNum = true; }
        else if (ch in small) {
          if (!hasNum) num = 1;
          section += num * small[ch]; num = 0; hasNum = false;
        } else {
          section += num;
          if (section === 0) section = 1;
          total += section * big[ch]; section = 0; num = 0; hasNum = false;
        }
      }
      return String(total + section + num);
    });
  };
  // ---- Rule parsing: JSONPath / default chain / XPath ----
  function __contentStr(content){
    var c = content === undefined ? result : content;
    if (c == null) return '';
    if (typeof c === 'string') return c;
    if (c instanceof String) return String(c);
    if (typeof c === 'object' && typeof c.body === 'function') return String(c.body());
    return String(c);
  }
  function __jsonValueStr(v){
    if (v == null) return '';
    if (typeof v === 'object') return JSON.stringify(v);
    return String(v);
  }
  function __jsonPathAll(data, rule){
    var cur = [data], rest = String(rule).substring(1), m;
    function recursive(node, key, out){
      if (Array.isArray(node)) {
        for (var i = 0; i < node.length; i++) recursive(node[i], key, out);
      } else if (node && typeof node === 'object') {
        if (key === '*') { for (var k in node) out.push(node[k]); }
        else if (key in node) out.push(node[key]);
        for (var k2 in node) recursive(node[k2], key, out);
      }
    }
    while (rest) {
      if (rest.indexOf('..') === 0) {
        rest = rest.substring(2);
        m = /^([A-Za-z0-9_]+|\\*)|^\\['([^']+)'\\]|^\\["([^"]+)"\\]/.exec(rest);
        if (!m) break;
        rest = rest.substring(m[0].length);
        var key = m[1] || m[2] || m[3], out = [];
        cur.forEach(function(n){ recursive(n, key, out); });
        cur = out;
      } else if ((m = /^\\.([A-Za-z0-9_]+|\\*)/.exec(rest))) {
        rest = rest.substring(m[0].length);
        var nx = [], k3 = m[1];
        cur.forEach(function(n){
          if (k3 === '*') {
            if (Array.isArray(n)) nx = nx.concat(n);
            else if (n && typeof n === 'object') for (var kk in n) nx.push(n[kk]);
          } else if (n && typeof n === 'object' && k3 in n) nx.push(n[k3]);
        });
        cur = nx;
      } else if ((m = /^\\[\\?\\((.*?)\\)\\]/.exec(rest))) {
        rest = rest.substring(m[0].length);
        var expr = m[1].trim(), nx3 = [];
        var fm = /^(!)?@\\.([A-Za-z0-9_.-]+)(?:\\s*(==|!=|>=|<=|>|<|=~)\\s*(?:'([^']*)'|"([^"]*)"|(-?[0-9.]+)))?\$/.exec(expr);
        cur.forEach(function(n){
          var cands = Array.isArray(n) ? n : [n];
          cands.forEach(function(c){
            if (!fm || !c || typeof c !== 'object') return;
            var v = c, segs = fm[2].split('.');
            for (var si = 0; si < segs.length; si++) {
              if (v && typeof v === 'object' && segs[si] in v) v = v[segs[si]];
              else { v = undefined; break; }
            }
            var present = v !== undefined && v !== null && String(v) !== '';
            if (!fm[3]) { if (fm[1] ? !present : present) nx3.push(c); return; }
            if (!present) { if (fm[3] === '!=') nx3.push(c); return; }
            var rhs = fm[4] !== undefined ? fm[4] : (fm[5] !== undefined ? fm[5] : fm[6]);
            var ok = false;
            if (fm[3] === '=~') { try { ok = new RegExp(rhs).test(String(v)); } catch (e) {} }
            else if (fm[6] !== undefined) {
              var nv = parseFloat(v), nr = parseFloat(rhs);
              ok = fm[3] === '==' ? nv === nr : fm[3] === '!=' ? nv !== nr :
                   fm[3] === '>' ? nv > nr : fm[3] === '<' ? nv < nr :
                   fm[3] === '>=' ? nv >= nr : nv <= nr;
            } else {
              ok = fm[3] === '==' ? String(v) === rhs : fm[3] === '!=' ? String(v) !== rhs :
                   fm[3] === '>' ? String(v) > rhs : fm[3] === '<' ? String(v) < rhs :
                   fm[3] === '>=' ? String(v) >= rhs : String(v) <= rhs;
            }
            if (ok) nx3.push(c);
          });
        });
        cur = nx3;
      } else if ((m = /^\\[\\s*([^\\]]+)\\]/.exec(rest))) {
        rest = rest.substring(m[0].length);
        var inner = m[1].trim(), nx2 = [];
        var q = /^'([^']+)'\$/.exec(inner) || /^"([^"]+)"\$/.exec(inner);
        if (inner === '*') {
          cur.forEach(function(n){
            if (Array.isArray(n)) nx2 = nx2.concat(n);
            else if (n && typeof n === 'object') for (var kk2 in n) nx2.push(n[kk2]);
          });
        } else if (q) {
          cur.forEach(function(n){ if (n && typeof n === 'object' && q[1] in n) nx2.push(n[q[1]]); });
        } else if (inner.indexOf(':') >= 0) {
          var sp = inner.split(':'), from = sp[0].trim(), to = sp[1].trim();
          cur.forEach(function(n){
            if (!Array.isArray(n)) return;
            var a = from === '' ? 0 : (+from < 0 ? n.length + (+from) : +from);
            var b = to === '' ? n.length : (+to < 0 ? n.length + (+to) : +to);
            nx2 = nx2.concat(n.slice(a, b));
          });
        } else {
          inner.split(',').forEach(function(part){
            var idx = parseInt(part.trim(), 10);
            if (isNaN(idx)) return;
            cur.forEach(function(n){
              if (Array.isArray(n)) {
                var j = idx < 0 ? n.length + idx : idx;
                if (j >= 0 && j < n.length) nx2.push(n[j]);
              }
            });
          });
        }
        cur = nx2;
      } else break;
    }
    return cur;
  }
  var __tagNames = {};
  ('html head body title meta link script style div span p a img ul ol li table thead tbody tr td th ' +
   'form input button select option textarea label h1 h2 h3 h4 h5 h6 br hr em strong i b u s small ' +
   'section article header footer nav main aside figure figcaption video audio source canvas svg ' +
   'path iframe dl dt dd pre code blockquote').split(' ').forEach(function(t){ __tagNames[t] = 1; });
  function __splitSuffix(r){
    var m = /@(ownText|textNodes|all|html|text|href|src)\$/.exec(r);
    if (m && r.length > m[0].length) return { chain: r.substring(0, r.length - m[0].length), suffix: m[1] };
    var idx = r.lastIndexOf('@');
    if (idx > 1) {
      var seg = r.substring(idx + 1);
      if (/^[A-Za-z][\\w-]*\$/.test(seg) && !__tagNames[seg.toLowerCase()] &&
          seg !== 'class' && seg !== 'id' && seg !== 'tag' && seg !== 'children' && seg !== 'css') {
        return { chain: r.substring(0, idx), suffix: seg };
      }
    }
    return { chain: r, suffix: null };
  }
  function __extractSuffix(el, suffix){
    if (!el) return '';
    if (!suffix || suffix === 'text') return el.text();
    if (suffix === 'ownText') return el.ownText();
    if (suffix === 'html') return el.html();
    if (suffix === 'all') return el.outerHtml();
    if (suffix === 'textNodes') {
      var parts = [], node = el._node;
      for (var i = 0; i < node.childNodes.length; i++) {
        if (node.childNodes[i].nodeType === 3) {
          var t = String(node.childNodes[i].textContent || '').trim();
          if (t) parts.push(t);
        }
      }
      return parts.join('\\n');
    }
    return el.attr(suffix);
  }
  function __applyIndex(nodes, index){
    if (index === null || index === undefined) return nodes;
    var j = index < 0 ? nodes.length + index : index;
    return (j >= 0 && j < nodes.length) ? [nodes[j]] : [];
  }
  function __resolveStep(cur, step){
    var containsText = null, containsOwn = false;
    var cm = /:contains(Own)?\\(([^)]*)\\)/.exec(step);
    if (cm) {
      containsOwn = !!cm[1];
      containsText = cm[2].replace(/^['"]|['"]\$/g, '');
      step = (step.substring(0, cm.index) + step.substring(cm.index + cm[0].length)).trim();
    }
    var index = null, nodes = [];
    function collect(fn){
      cur.forEach(function(node){
        var found = fn(node) || [];
        for (var i = 0; i < found.length; i++) nodes.push(found[i]);
      });
    }
    var pm = /^(class|id|tag)\\.(.+)\$/.exec(step);
    if (pm) {
      var kind = pm[1], rest = pm[2], segs = rest.split('.');
      if (segs.length > 1 && /^-?\\d+\$/.test(segs[segs.length - 1])) {
        index = parseInt(segs[segs.length - 1], 10);
        segs = segs.slice(0, segs.length - 1);
      }
      var name = kind === 'class' ? segs.join(' ') : segs.join('.');
      collect(function(node){
        if (kind === 'class') return node.getElementsByClassName ? node.getElementsByClassName(name) : [];
        if (kind === 'tag') return node.getElementsByTagName ? node.getElementsByTagName(name) : [];
        var all = node.querySelectorAll ? node.querySelectorAll('[id="' + name.replace(/"/g, '') + '"]') : [];
        return all;
      });
    } else if (step === 'children' || /^children\\.-?\\d+\$/.test(step)) {
      if (step !== 'children') index = parseInt(step.split('.')[1], 10);
      collect(function(node){ return node.children || []; });
    } else if (/^([.#][\\w-]+)\\.(-?\\d+)\$/.test(step)) {
      var bm = /^([.#][\\w-]+)\\.(-?\\d+)\$/.exec(step);
      index = parseInt(bm[2], 10);
      collect(function(node){
        try { return __qsa(node, bm[1]); } catch (e) { return []; }
      });
    } else if (step === '') {
      collect(function(node){
        try { return node.querySelectorAll ? node.querySelectorAll('*') : []; } catch (e) { return []; }
      });
    } else if (/^[a-zA-Z][\\w-]*\$/.test(step)) {
      collect(function(node){ return node.getElementsByTagName ? node.getElementsByTagName(step) : []; });
    } else {
      collect(function(node){
        try { return __qsa(node, step); } catch (e) { return []; }
      });
    }
    if (containsText !== null) {
      nodes = nodes.filter(function(node){
        var t;
        if (containsOwn) {
          t = '';
          for (var i = 0; i < node.childNodes.length; i++)
            if (node.childNodes[i].nodeType === 3) t += node.childNodes[i].textContent;
        } else t = node.textContent || '';
        return String(t).indexOf(containsText) >= 0;
      });
    }
    return __applyIndex(nodes, index);
  }
  function __xpathNodes(rootNode, rule){
    var r = rule, suffix = null;
    var sm0 = /@(ownText|textNodes|all|html|text|href|src)\$/.exec(r);
    if (sm0 && r.length > sm0[0].length && /[\\w\\])]/.test(r[r.length - sm0[0].length - 1])) {
      suffix = sm0[1]; r = r.substring(0, r.length - sm0[0].length);
    }
    var tm = /\\/text\\(\\)\$/.exec(r);
    if (tm) { suffix = 'text'; r = r.substring(0, r.length - tm[0].length); }
    else {
      var am = /\\/@([\\w-]+)\$/.exec(r);
      if (am) { suffix = am[1]; r = r.substring(0, r.length - am[0].length); }
    }
    var steps = [], i = 0;
    while (i < r.length) {
      var axis;
      if (r.substring(i, i + 3) === './/') { axis = 'desc'; i += 3; }
      else if (r.substring(i, i + 2) === '//') { axis = 'desc'; i += 2; }
      else if (r[i] === '/') { axis = 'child'; i += 1; }
      else if (r.substring(i, i + 2) === './') { axis = 'child'; i += 2; }
      else axis = steps.length ? 'child' : 'desc';
      var depth = 0, start = i, quote = null;
      while (i < r.length) {
        var ch = r[i];
        if (quote) { if (ch === quote) quote = null; }
        else if (ch === "'" || ch === '"') quote = ch;
        else if (ch === '[') depth++;
        else if (ch === ']') depth--;
        else if (ch === '/' && depth === 0) break;
        i++;
      }
      var stepText = r.substring(start, i).trim();
      if (stepText) steps.push({ axis: axis, text: stepText });
    }
    var cur = [rootNode];
    steps.forEach(function(step, stepIdx){
      var sm = /^([\\w*-]+)((?:\\[[^\\]]*\\])*)\$/.exec(step.text);
      if (!sm) { cur = []; return; }
      var tag = sm[1].toLowerCase(), preds = [];
      var pre = /\\[([^\\]]*)\\]/g, pm2;
      while ((pm2 = pre.exec(sm[2]))) preds.push(pm2[1].trim());
      var next = [];
      cur.forEach(function(node){
        var cands = [];
        if (step.axis === 'desc') {
          if (stepIdx === 0 && (tag === '*' || (node.tagName || '').toLowerCase() === tag)) cands.push(node);
          var found = node.getElementsByTagName ? node.getElementsByTagName(tag) : [];
          for (var j = 0; j < found.length; j++) cands.push(found[j]);
        } else {
          var kids = node.children || [];
          for (var j2 = 0; j2 < kids.length; j2++)
            if (tag === '*' || (kids[j2].tagName || '').toLowerCase() === tag) cands.push(kids[j2]);
        }
        preds.forEach(function(pred){
          var m1 = /^@([\\w-]+)\\s*=\\s*'([^']*)'\$/.exec(pred) || /^@([\\w-]+)\\s*=\\s*"([^"]*)"\$/.exec(pred);
          var m2 = /^@([\\w-]+)\$/.exec(pred);
          var m3 = /^contains\\(\\s*@([\\w-]+)\\s*,\\s*'([^']*)'\\)\$/.exec(pred) || /^contains\\(\\s*@([\\w-]+)\\s*,\\s*"([^"]*)"\\)\$/.exec(pred);
          var m4 = /^contains\\(\\s*text\\(\\)\\s*,\\s*'([^']*)'\\)\$/.exec(pred) || /^contains\\(\\s*text\\(\\)\\s*,\\s*"([^"]*)"\\)\$/.exec(pred);
          if (m1) cands = cands.filter(function(n){ return n.getAttribute && n.getAttribute(m1[1]) === m1[2]; });
          else if (m3) cands = cands.filter(function(n){ return n.getAttribute && String(n.getAttribute(m3[1]) || '').indexOf(m3[2]) >= 0; });
          else if (m4) cands = cands.filter(function(n){ return String(n.textContent || '').indexOf(m4[1]) >= 0; });
          else if (m2) cands = cands.filter(function(n){ return n.hasAttribute && n.hasAttribute(m2[1]); });
          else if (/^\\d+\$/.test(pred) && step.axis === 'child') {
            var idx = parseInt(pred, 10) - 1;
            cands = (idx >= 0 && idx < cands.length) ? [cands[idx]] : [];
          }
        });
        next = next.concat(cands);
      });
      var numPred = null;
      preds.forEach(function(p){ if (/^\\d+\$/.test(p)) numPred = parseInt(p, 10); });
      if (numPred !== null && step.axis === 'desc') {
        next = (numPred >= 1 && numPred <= next.length) ? [next[numPred - 1]] : [];
      }
      cur = next;
    });
    return { nodes: cur, suffix: suffix };
  }
  function __ruleElements(rule, content){
    var r = String(rule || '').trim();
    var doc = __parseHtml(__contentStr(content));
    if (r.indexOf('@css:') === 0) {
      var sp = __splitSuffix(r.substring(5));
      try { return { els: doc.select(sp.chain), suffix: sp.suffix }; }
      catch (e) { return { els: __els([]), suffix: sp.suffix }; }
    }
    if (/^@xpath:/i.test(r)) {
      var xp = __xpathNodes(doc._node, r.substring(7));
      return { els: __els(xp.nodes), suffix: xp.suffix };
    }
    if (r.indexOf('//') === 0 || r.indexOf('/') === 0 || r.indexOf('.//') === 0) {
      var xp2 = __xpathNodes(doc._node, r);
      return { els: __els(xp2.nodes), suffix: xp2.suffix };
    }
    if (r.indexOf('@@') === 0) r = r.substring(2);
    var sp2 = __splitSuffix(r);
    var parts = sp2.chain.split('@'), cur = [doc._node];
    for (var i = 0; i < parts.length; i++) {
      var step = parts[i].trim();
      if (!step) continue;
      cur = __resolveStep(cur, step);
      if (!cur.length) break;
    }
    return { els: __els(cur), suffix: sp2.suffix };
  }
  function __applyReplace(v, parts){
    for (var i = 1; i < parts.length; i += 2) {
      try { v = v.replace(new RegExp(parts[i], 'g'), parts[i + 1] || ''); } catch (e) {}
    }
    return v;
  }
  java.getElements = function(rule, content){ return __ruleElements(rule, content).els; };
  java.getElement = function(rule, content){
    var els = java.getElements(rule, content);
    return els.length ? els[0] : null;
  };
  java.getString = function(rule, content){
    var r = String(rule || '').trim();
    if (r.indexOf('##') >= 0) {
      var p = r.split('##');
      return __applyReplace(java.getString(p[0], content), p);
    }
    var jr = /^@?json:/i.test(r) ? r.replace(/^@?json:/i, '') : r;
    if (jr.charAt(0) === '\$') {
      try {
        var raw = __contentStr(content);
        var data = raw ? JSON.parse(raw) : null;
        var vals = __jsonPathAll(data, jr);
        return vals.length ? __jsonValueStr(vals[0]) : '';
      } catch (e) { return ''; }
    }
    var res = __ruleElements(r, content);
    if (!res.els.length) return '';
    return __extractSuffix(res.els[0], res.suffix);
  };
  java.getStringList = function(rule, content){
    var r = String(rule || '').trim();
    if (r.indexOf('##') >= 0) {
      var p = r.split('##');
      return java.getStringList(p[0], content).map(function(v){ return __applyReplace(v, p); });
    }
    var jr = /^@?json:/i.test(r) ? r.replace(/^@?json:/i, '') : r;
    if (jr.charAt(0) === '\$') {
      try {
        var raw = __contentStr(content);
        var data = raw ? JSON.parse(raw) : null;
        return __jsonPathAll(data, jr).map(__jsonValueStr);
      } catch (e) { return []; }
    }
    var res = __ruleElements(r, content);
    return res.els.map(function(e){ return __extractSuffix(e, res.suffix); });
  };
  // ---- CryptoJS minimal subset (only if not already defined) ----
  function __wordArray(bytes){
    var u = bytes instanceof Uint8Array ? bytes : __bytes(bytes);
    var words = [];
    for (var i = 0; i < u.length; i++) {
      var wi = i >> 2;
      if (words[wi] === undefined) words[wi] = 0;
      words[wi] |= u[i] << (24 - (i % 4) * 8);
    }
    var wa = { words: words, sigBytes: u.length };
    Object.defineProperty(wa, '__wanxWordArray', { value: true, enumerable: false });
    wa.toString = function(enc){
      if (enc && typeof enc.stringify === 'function') return enc.stringify(wa);
      return __hex(__waBytes(wa));
    };
    wa.concat = function(other){
      var merged = new Uint8Array(wa.sigBytes + other.sigBytes);
      merged.set(__waBytes(wa)); merged.set(__waBytes(other), wa.sigBytes);
      var nw = __wordArray(merged);
      wa.words = nw.words; wa.sigBytes = nw.sigBytes;
      return wa;
    };
    wa.clone = function(){ return __wordArray(__waBytes(wa)); };
    return wa;
  }
  function __waBytes(wa){
    if (wa == null) return new Uint8Array(0);
    if (wa instanceof Uint8Array) return wa;
    if (typeof wa === 'string') return __bytes(wa);
    if (wa.__wanxWordArray || (wa.words && typeof wa.sigBytes === 'number')) {
      var out = new Uint8Array(wa.sigBytes);
      for (var i = 0; i < wa.sigBytes; i++)
        out[i] = (wa.words[i >> 2] >>> (24 - (i % 4) * 8)) & 255;
      return out;
    }
    return __bytes(wa);
  }
  var __CryptoJS = (function(){
    var enc = {
      Utf8: {
        parse: function(s){ return __wordArray(__bytes(String(s))); },
        stringify: function(wa){ return __str(__waBytes(wa)); }
      },
      Hex: {
        parse: function(s){ return __wordArray(__unhex(s)); },
        stringify: function(wa){ return __hex(__waBytes(wa)); }
      },
      Base64: {
        parse: function(s){ return __wordArray(__b64dec(s)); },
        stringify: function(wa){ return __b64enc(__waBytes(wa)); }
      },
      Latin1: {
        parse: function(s){
          var u = new Uint8Array(String(s).length);
          for (var i = 0; i < u.length; i++) u[i] = String(s).charCodeAt(i) & 255;
          return __wordArray(u);
        },
        stringify: function(wa){
          var u = __waBytes(wa), s = '';
          for (var i = 0; i < u.length; i++) s += String.fromCharCode(u[i]);
          return s;
        }
      }
    };
    function evpBytes(password, salt, keyLen, ivLen){
      var out = [], prev = new Uint8Array(0);
      while (out.length < keyLen + ivLen) {
        var buf = new Uint8Array(prev.length + password.length + salt.length);
        buf.set(prev); buf.set(password, prev.length); buf.set(salt, prev.length + password.length);
        prev = __md5(buf);
        for (var i = 0; i < prev.length; i++) out.push(prev[i]);
      }
      return new Uint8Array(out);
    }
    function cipherParams(ciphertextBytes, ivBytes, keyBytes){
      var cp = {
        ciphertext: __wordArray(ciphertextBytes),
        iv: ivBytes ? __wordArray(ivBytes) : undefined,
        key: keyBytes ? __wordArray(keyBytes) : undefined
      };
      Object.defineProperty(cp, '__wanxCipherParams', { value: true, enumerable: false });
      cp.toString = function(enc2){
        if (enc2 && typeof enc2.stringify === 'function') return enc2.stringify(cp.ciphertext);
        return __b64enc(ciphertextBytes);
      };
      return cp;
    }
    function runCipher(algo, dataBytes, keyBytes, ivBytes, cfg, decrypt){
      var mode = 'CBC';
      if (cfg && cfg.mode) mode = typeof cfg.mode === 'string' ? cfg.mode.toUpperCase() : (cfg.mode.__mode || 'CBC');
      var padName = 'PKCS5Padding', zeroPad = false;
      if (cfg && cfg.padding) {
        var pn = typeof cfg.padding === 'string' ? cfg.padding : (cfg.padding.__pad || '');
        if (/nopadding/i.test(pn)) padName = 'NoPadding';
        else if (/zero/i.test(pn)) { padName = 'NoPadding'; zeroPad = true; }
      }
      var blockSize = algo === 'AES' ? 16 : 8;
      var input = dataBytes;
      if (!decrypt && zeroPad) {
        var rem = input.length % blockSize;
        if (rem) { var padded = new Uint8Array(input.length + blockSize - rem); padded.set(input); input = padded; }
      }
      var out = __cipherRun(algo + '/' + mode + '/' + padName, keyBytes, ivBytes, input, decrypt);
      if (decrypt && zeroPad) {
        var end = out.length;
        while (end > 0 && out[end - 1] === 0) end--;
        out = out.slice(0, end);
      }
      return out;
    }
    function makeCipher(algo, keyLen, ivLen){
      return {
        encrypt: function(message, key, cfg){
          cfg = cfg || {};
          var data = __waBytes(message);
          if (typeof key === 'string' && !cfg.iv) {
            var salt = new Uint8Array(8);
            for (var i = 0; i < 8; i++) salt[i] = Math.floor(Math.random() * 256);
            var derived = evpBytes(__bytes(key), salt, keyLen, ivLen);
            var ct = runCipher(algo, data, derived.slice(0, keyLen), derived.slice(keyLen, keyLen + ivLen), cfg, false);
            var full = new Uint8Array(16 + ct.length);
            full.set(__bytes('Salted__')); full.set(salt, 8); full.set(ct, 16);
            return cipherParams(full, derived.slice(keyLen, keyLen + ivLen), derived.slice(0, keyLen));
          }
          var keyBytes = __waBytes(key);
          var ivBytes = cfg.iv ? __waBytes(cfg.iv) : new Uint8Array(ivLen);
          return cipherParams(runCipher(algo, data, keyBytes, ivBytes, cfg, false), ivBytes, keyBytes);
        },
        decrypt: function(cipher, key, cfg){
          cfg = cfg || {};
          var ctBytes;
          if (cipher && cipher.__wanxCipherParams) ctBytes = __waBytes(cipher.ciphertext);
          else if (typeof cipher === 'string') ctBytes = __b64dec(cipher);
          else ctBytes = __waBytes(cipher);
          var isSalted = ctBytes.length > 16 && __str(ctBytes.slice(0, 8)) === 'Salted__';
          if (typeof key === 'string' && isSalted) {
            var salt = ctBytes.slice(8, 16);
            var derived = evpBytes(__bytes(key), salt, keyLen, ivLen);
            return __wordArray(runCipher(algo, ctBytes.slice(16), derived.slice(0, keyLen), derived.slice(keyLen, keyLen + ivLen), cfg, true));
          }
          var keyBytes = __waBytes(key);
          var ivBytes = cfg.iv ? __waBytes(cfg.iv) : new Uint8Array(ivLen);
          return __wordArray(runCipher(algo, ctBytes, keyBytes, ivBytes, cfg, true));
        }
      };
    }
    var AES = makeCipher('AES', 32, 16);
    var DES = makeCipher('DES', 8, 8);
    var TripleDES = makeCipher('DESede', 24, 8);
    return {
      enc: enc,
      mode: { CBC: { __mode: 'CBC' }, ECB: { __mode: 'ECB' }, CFB: { __mode: 'CFB' }, OFB: { __mode: 'OFB' }, CTR: { __mode: 'CTR' } },
      pad: { Pkcs7: { __pad: 'Pkcs7' }, NoPadding: { __pad: 'NoPadding' }, ZeroPadding: { __pad: 'ZeroPadding' } },
      lib: { WordArray: { create: function(b){ return __wordArray(__waBytes(b)); } } },
      AES: AES,
      DES: DES,
      TripleDES: TripleDES,
      MD5: function(m){ return __wordArray(__md5(__waBytes(m))); },
      SHA1: function(m){ return __wordArray(__sha1(__waBytes(m))); },
      SHA256: function(m){ return __wordArray(__sha256(__waBytes(m))); }
    };
  })();
  try {
    var __g0 = (typeof window !== 'undefined') ? window : this;
    if (!__g0.CryptoJS) __g0.CryptoJS = __CryptoJS;
  } catch (e) {}
  // ---- Response object + ajax options normalization ----
  __response = function(body, url, meta){
    var text = body == null ? '' : String(body);
    var m = meta || {};
    var urlStr = m.url || String(url || '');
    var codeNum = Number(m.code);
    var code = codeNum > 0 ? codeNum : 200;
    var r = {
      body: function(){ return text; },
      code: function(){ return code; },
      message: function(){ return m.message || 'OK'; },
      headers: function(){ return __mapLike(m.headers || {}); },
      url: function(){ return urlStr; },
      isSuccessful: function(){ return code >= 200 && code < 300; },
      raw: function(){
        return {
          request: function(){
            return {
              url: function(){ return urlStr; },
              method: function(){ return 'GET'; }
            };
          },
          code: function(){ return code; },
          message: function(){ return m.message || 'OK'; },
          headers: function(){ return __mapLike(m.headers || {}); }
        };
      },
      toString: function(){ return text; }
    };
    Object.defineProperty(r, '__wanxResponse', { value: true, enumerable: false });
    return r;
  };
  function __normOptions(options){
    if (options == null) return null;
    if (typeof options === 'string') {
      var s = options.trim();
      if (!s) return null;
      try { options = JSON.parse(s); } catch (e) { return null; }
    }
    if (options && typeof options === 'object' && !Array.isArray(options)) {
      var hasOpt = ('method' in options) || ('body' in options) ||
        ('headers' in options) || ('charset' in options) || ('webView' in options);
      if (!hasOpt) return { headers: options };
      var out = {};
      for (var k in options) out[k] = options[k];
      if (out.body != null && typeof out.body === 'object') out.body = JSON.stringify(out.body);
      if (typeof out.headers === 'string') {
        try { out.headers = JSON.parse(out.headers); } catch (e) {}
      }
      return out;
    }
    return null;
  }
  java.ajax = function(url, options){ return __ajaxBody(url, __normOptions(options)); };
  java.connect = function(url, options){
    var opts = __normOptions(options);
    // __ajaxBody prefers __wanxAjaxFullSync on Rhino, so the
    // meta carries the real status code (never a hardcoded
    // 200 when native answered); on the two-pass path Dart
    // seeds the real status into __ajaxMeta for the next pass.
    var body = __ajaxBody(url, opts, true);
    return __response(body, url, __ajaxMeta[__ajaxKey(url, opts)]);
  };
  java.get = function(a, b){
    if (typeof a === 'string' && /^https?:\\/\\//.test(a)) {
      var opts = __normOptions(b);
      var body = __ajaxBody(a, opts, true);
      return __response(body, a, __ajaxMeta[__ajaxKey(a, opts)]);
    }
    return __get('java', a);
  };
  java.post = function(url, body, headers){
    var opts = {
      method: 'POST',
      body: body == null ? '' : (typeof body === 'object' ? JSON.stringify(body) : String(body))
    };
    var h = __normOptions(headers);
    if (h) opts.headers = h.headers ? h.headers : h;
    var text = __ajaxBody(url, opts, true);
    return __response(text, url, __ajaxMeta[__ajaxKey(url, opts)]);
  };
  java.ajaxAll = function(urls){
    var missing = [], out = [];
    for (var i = 0; i < urls.length; i++) {
      var item = urls[i], u, opts = null;
      if (item && typeof item === 'object') {
        u = String(item.url || '');
        opts = __normOptions(item.options);
      } else u = String(item);
      var k = __ajaxKey(u, opts);
      if (Object.prototype.hasOwnProperty.call(__ajaxCache, k)) {
        out.push(__response(__ajaxCache[k], u, __ajaxMeta[k]));
      } else {
        // Effective options (dynamic headers + per-host cookie)
        // and a resolved url, same governance as __ajaxBody;
        // the cache key stays on the original url+options.
        missing.push({
          key: k,
          url: __resolveAjaxUrl(u),
          options: __effectiveAjaxOptions(u, opts)
        });
        out.push(null);
      }
    }
    if (missing.length && typeof __wanxAjaxAllSync === 'function') {
      var entries = null;
      try {
        entries = JSON.parse(__wanxAjaxAllSync(JSON.stringify(missing)));
      } catch (e) {
        // Cancel/timeout/busy verdicts surface; they never
        // downgrade to a two-pass fetch past the deadline or
        // alongside live work. Ordinary native failures fall
        // through to the two-pass marker for all missing.
        if (__isAjaxAbort(e)) throw e;
        entries = null;
      }
      if (Array.isArray(entries)) {
        // Native protocol: aligned array of
        // {ok:true, body, code, message, headers, url,
        // setCookies} or {ok:false, error, url}. Legacy plain
        // body strings (and body objects without ok) still
        // count as success. Failures are never cached as
        // empty bodies.
        var retry = [], seeds = [];
        for (var j = 0; j < missing.length; j++) {
          var entry = entries[j];
          var failed = entry == null ||
            (typeof entry === 'object' && (entry.ok === false ||
              (entry.ok === undefined && entry.error != null &&
               entry.body === undefined)));
          if (!failed) {
            var body = __recordAjaxResponse(
                missing[j].key, missing[j].url, entry);
            __ajaxCache[missing[j].key] = body;
            seeds.push({
              key: missing[j].key,
              url: missing[j].url,
              options: missing[j].options,
              cachedBody: body,
              cachedMeta: __ajaxMeta[missing[j].key] || null
            });
          } else {
            var errText = entry && entry.error != null
                ? String(entry.error) : 'java.ajaxAll 请求失败';
            if (__isAjaxCancelOrTimeout(errText)) {
              throw new Error(errText);
            }
            var method = missing[j].options &&
                missing[j].options.method
                ? String(missing[j].options.method).toUpperCase()
                : 'GET';
            if (method !== 'GET' && method !== 'HEAD') {
              // Already executed natively and failed: surface
              // instead of repeating a non-idempotent request
              // through the two-pass path.
              throw new Error('java.ajaxAll 请求失败(' +
                (entry && entry.url ? entry.url : missing[j].url) +
                '): ' + errText);
            }
            // GET/HEAD failure (incl. RHINO_BUSY / over-limit
            // entries, which never executed): two-pass through
            // Dart. Successes ride along as seeds so Dart
            // caches them without refetching.
            retry.push(missing[j]);
          }
        }
        if (!retry.length) return java.ajaxAll(urls);
        throw { __wanxAjax: seeds.concat(retry) };
      }
    }
    if (missing.length) throw { __wanxAjax: missing };
    return out;
  };
  // ---- Context variables: book / chapter / source fields / header ----
  var __vars = ${jsonEncode(_jsonSafe(context.variables))};
  var __sourceHeader = ${jsonEncode(context.source.header)};
  function __asObj(v){
    if (v && typeof v === 'object') return v;
    if (typeof v === 'string' && v) { try { var o = JSON.parse(v); if (o && typeof o === 'object') return o; } catch (e) {} }
    return null;
  }
  function __pickStr(obj, keys, def){
    for (var i = 0; i < keys.length; i++) {
      var v = obj ? obj[keys[i]] : null;
      if (v != null && v !== '') return String(v);
    }
    return def || '';
  }
  function __pickNum(obj, keys, def){
    for (var i = 0; i < keys.length; i++) {
      var v = obj ? obj[keys[i]] : null;
      if (v != null && v !== '' && !isNaN(Number(v))) return Number(v);
    }
    return def || 0;
  }
  var __bookVars = __asObj(__vars && __vars.book) || __vars || {};
  var __chapterVars = __asObj(__vars && __vars.chapter) || __vars || {};
  book.bookUrl = __pickStr(__bookVars, ['bookUrl']);
  book.name = __pickStr(__bookVars, ['name', 'bookName']);
  book.author = __pickStr(__bookVars, ['author']);
  book.tocUrl = __pickStr(__bookVars, ['tocUrl']);
  book.intro = __pickStr(__bookVars, ['intro']);
  book.kind = __pickStr(__bookVars, ['kind']);
  book.coverUrl = __pickStr(__bookVars, ['coverUrl']);
  book.lastChapter = __pickStr(__bookVars, ['lastChapter']);
  book.durChapterIndex = __pickNum(__bookVars, ['durChapterIndex'], 0);
  book.durChapterTitle = __pickStr(__bookVars, ['durChapterTitle']);
  chapter.title = __pickStr(__chapterVars, ['title', 'chapterTitle']);
  chapter.url = __pickStr(__chapterVars, ['url', 'chapterUrl'], baseUrl);
  chapter.index = __pickNum(__chapterVars, ['index', 'chapterIndex'], 0);
  chapter.baseUrl = __pickStr(__chapterVars, ['baseUrl'], baseUrl);
  function __customVar(ns){
    return {
      put: function(k, v){
        if (v === undefined) return __put(ns, '__custom', k);
        return __put(ns, k, v);
      },
      get: function(k){
        if (k === undefined) return __get(ns, '__custom');
        return __get(ns, k);
      }
    };
  }
  var __bookCustom = __customVar('bookCustom');
  book.putCustomVariable = __bookCustom.put;
  book.getCustomVariable = __bookCustom.get;
  var __chapterCustom = __customVar('chapterCustom');
  chapter.putCustomVariable = __chapterCustom.put;
  chapter.getCustomVariable = __chapterCustom.get;
  source.key = ${jsonEncode(context.source.bookSourceUrl)};
  source.bookSourceComment = ${jsonEncode(context.source.bookSourceComment)};
  source.loginUrl = ${jsonEncode(context.source.loginUrl)};
  source.loginUi = ${jsonEncode(context.source.loginUi)};
  source.header = __sourceHeader;
  source.lastUpdateTime = ${jsonEncode(context.source.lastUpdateTime)};
  source.removeLoginHeader = function(){ delete __ns('source')['__loginHeader']; };
  var __headerMap = (function(){
    // Dart already merged static (loose-JSON aware) + dynamic
    // header-JS + login headers into __initialHeaders; fall
    // back to parsing the raw header only when that is empty.
    if (__initialHeaders && Object.keys(__initialHeaders).length) {
      return __mapLike(__initialHeaders);
    }
    try {
      var s = String(__sourceHeader || '').trim();
      if (s.charAt(0) !== '{') return __mapLike({});
      var o = JSON.parse(s);
      if (!o || typeof o !== 'object' || Array.isArray(o)) return __mapLike({});
      var out = {};
      for (var k in o) out[k] = String(o[k]);
      return __mapLike(out);
    } catch (e) { return __mapLike({}); }
  })();
  // Snapshot for __dynamicJsHeaders: only entries the script
  // changes from here on are merged into ajax options.
  var __headerMapInitial = {};
  try {
    for (var __hk in __headerMap) {
      if (typeof __headerMap[__hk] !== 'function') {
        __headerMapInitial[__hk] = __headerMap[__hk];
      }
    }
  } catch (e) {}
  source.headerMap = __headerMap;
  source.getHeaderMap = function(){ return __headerMap; };
  java.getHeaderMap = function(){ return __headerMap; };
  java.getMap = function(){ return __headerMap; };
  // ---- infoMap Map-like methods (non-enumerable) ----
  if (infoMap && typeof infoMap === 'object' && !Array.isArray(infoMap)) {
    var __infoMethods = {
      get: function(k){ return Object.prototype.hasOwnProperty.call(infoMap, k) ? infoMap[k] : null; },
      put: function(k, v){
        var old = Object.prototype.hasOwnProperty.call(infoMap, k) ? infoMap[k] : null;
        infoMap[k] = v; return old;
      },
      remove: function(k){
        var old = Object.prototype.hasOwnProperty.call(infoMap, k) ? infoMap[k] : null;
        delete infoMap[k]; return old;
      },
      containsKey: function(k){ return Object.prototype.hasOwnProperty.call(infoMap, k); },
      size: function(){ return Object.keys(infoMap).length; },
      saveNow: function(){ return infoMap; }
    };
    for (var __im in __infoMethods) {
      if (!Object.prototype.hasOwnProperty.call(infoMap, __im)) {
        try {
          Object.defineProperty(infoMap, __im, {
            value: __infoMethods[__im], enumerable: false, writable: true, configurable: true
          });
        } catch (e) {}
      }
    }
  }
  // ---- cache files / cookie extras ----
  cache.putFile = function(k, content){
    var v = content == null ? ''
      : content instanceof Uint8Array ? __str(content)
      : typeof content === 'object' ? JSON.stringify(content) : String(content);
    __put('cacheFile', k, v);
    return content;
  };
  cache.getFile = function(k){
    var v = __ns('cacheFile')[String(k)];
    return v === undefined ? '' : v;
  };
  cache.deleteFile = function(k){ delete __ns('cacheFile')[String(k)]; };
  cookie.getCookie = function(url, k){ return java.getCookie(url, k); };
  java.clearCookie = function(url){
    var h = __cookieHost(url);
    __put('cookie', h, '');
    delete __cookies[h];
    if (__host(url) !== h) {
      delete __cookies[__host(url)];
      try { delete __ns('cookie')[__host(url)]; } catch (e) {}
    }
  };
  java.removeCookie = java.clearCookie;
  cookie.clearCookie = function(url){ java.clearCookie(url); };
  // ---- java.* misc properties / safe degradations ----
  java.ruleUrl = baseUrl;
  java.ajaxTestAll = java.ajaxAll;
  java.startBrowserAwaitAwait = java.startBrowserAwait;
  java.refreshToc = function(){};
  java.refreshTocUrl = function(){};
  java.reUiView = function(){};
  java.showBrowser = function(url, title){ return java.startBrowserAwait(url, title || ''); };
  java.showPhoto = function(){};
  java.openVideoPlayer = function(){};
  java.startBrowserDp = function(url, title){ return java.startBrowserAwait(url, title || ''); };
  java.getThemeConfig = function(){ return '{}'; };
  java.getThemeConfigMap = function(){ return __mapLike({}); };
  java.getReadBookConfigMap = function(){ return __mapLike({}); };
  java.getReadBookConfig = function(){ return {}; };
  java.readBookConfig = {};
  // ---- loginCheck result wrapping + setContent/result fallback ----
  var __loginCheck = !!(__vars && (__vars.loginCheck === true ||
    __vars.loginCheck === 'true' || __vars.loginCheck === 1));
  function __wrapLoginResult(text){
    var r = new String(String(text == null ? '' : text));
    var methods = {
      body: function(){ return String(r); },
      code: function(){ return 200; },
      message: function(){ return 'OK'; },
      url: function(){ return baseUrl; },
      headers: function(){ return __mapLike({}); },
      raw: function(){
        return {
          request: function(){ return { url: function(){ return baseUrl; } }; },
          code: function(){ return 200; },
          headers: function(){ return __mapLike({}); }
        };
      }
    };
    for (var m in methods) {
      Object.defineProperty(r, m, {
        value: methods[m], enumerable: false, writable: true, configurable: true
      });
    }
    return r;
  }
  if (__loginCheck) result = __wrapLoginResult(result);
  var __resultInitial = result;
  var __setContentSet = false;
  var __setContentValue = '';
  java.setContent = function(c){
    __setContentValue = c == null ? '' : String(c);
    __setContentSet = true;
    result = __loginCheck ? __wrapLoginResult(__setContentValue) : __setContentValue;
  };
  function __outToString(v){
    if (v == null) return '';
    if (typeof v === 'string') return v;
    if (v instanceof String) return String(v);
    if (v instanceof Uint8Array) return __str(v);
    if (typeof v === 'object') {
      if (v.__wanxWordArray || v.__wanxCipherParams || v.__wanxResponse) return String(v);
      return JSON.stringify(v);
    }
    return String(v);
  }
  var __g = (typeof window !== 'undefined') ? window : __globalRef;
  // One scope object for jsLib + script: bindings live on it, jsLib
  // functions are bound to it, and the script runs with it as `this`
  // (via `with` for bare names). Null prototype so `with` lookups do
  // not leak Object.prototype members as bare identifiers.
  // The full Legado binding set lives here: java, source, result,
  // cache, baseUrl, cookie, book, chapter, src, nextChapterUrl
  // (plus key/page/infoMap/org/Packages).
  var __scope = Object.create(null);
  __scope.java = java; __scope.source = source; __scope.cookie = cookie;
  __scope.cache = cache; __scope.book = book; __scope.chapter = chapter;
  __scope.org = org; __scope.Packages = Packages;
  __scope.infoMap = infoMap; __scope.baseUrl = baseUrl; __scope.src = src;
  __scope.key = key; __scope.page = page;
  __scope.nextChapterUrl = nextChapterUrl;
  __scope.window = __g; __scope.self = __g; __scope.globalThis = __g;
  Object.defineProperty(__scope, 'result', {
    get: function(){ return result; },
    set: function(v){ result = v; __setContentSet = false; },
    enumerable: true, configurable: true
  });
  // Expose the same bindings as globals. This matters most for
  // Rhino: jsLib is compiled/executed by the native side in the
  // eval's child scope, so jsLib functions resolve free names
  // (java, cache, result, ...) against that scope, not against
  // __scope or the wrapper's locals. Installing the real bridge
  // objects on every global we can reach — window, the IIFE's
  // `this` (the Rhino child scope), and the optional native
  // __wanxSetBinding/__wanxScope hooks — before
  // __wanxEvalLib(__scope) runs (native injects live bindings
  // delegating to __scope) is what makes those free references
  // work. Each assignment is guarded: window may be
  // sealed/read-only, and one failing target must not kill
  // the whole script.
  function __exposeBinding(name, value){
    try { __g[name] = value; } catch (e) {}
    try {
      if (__globalRef && __globalRef !== __g) __globalRef[name] = value;
    } catch (e) {}
    try {
      if (typeof __wanxSetBinding === 'function') {
        __wanxSetBinding(name, value);
      }
    } catch (e) {}
    try {
      if (typeof __wanxScope !== 'undefined' && __wanxScope) {
        __wanxScope[name] = value;
      }
    } catch (e) {}
  }
  [['java', java], ['source', source], ['cookie', cookie], ['cache', cache],
   ['book', book], ['chapter', chapter], ['org', org], ['Packages', Packages],
   ['infoMap', infoMap], ['baseUrl', baseUrl],
   ['src', src], ['key', key], ['page', page],
   ['nextChapterUrl', nextChapterUrl]
  ].forEach(function(pair){ __exposeBinding(pair[0], pair[1]); });
  // result is an accessor, not a snapshot: jsLib reading or
  // assigning free `result` must see/write the wrapper local
  // that the return-value fallback reads.
  [__g, __globalRef].forEach(function(target){
    if (!target) return;
    try {
      Object.defineProperty(target, 'result', {
        get: function(){ return result; },
        set: function(v){ result = v; __setContentSet = false; },
        enumerable: true, configurable: true
      });
    } catch (e) {
      try { target.result = result; } catch (e2) {}
    }
  });
  try {
    if (typeof __wanxDefineBinding === 'function') {
      __wanxDefineBinding('result',
        function(){ return result; },
        function(v){ result = v; __setContentSet = false; });
    } else if (typeof __wanxSetBinding === 'function') {
      __wanxSetBinding('result', result);
    }
  } catch (e) {}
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
              if (toWindow) __exposeBinding(n, __scope[n]);
            } else if (v !== undefined) {
              __scope[n] = v;
            }
          } catch (e) {}
        });
      };
      __bindLib(${jsonEncode(libFuncNames)}, true);
      __bindLib(${jsonEncode(libVarNames)}, false);
      ${libExternal ? '__wanxEvalLib(__scope);' : libViaEval ? 'eval(${jsonEncode(effectiveLib)});' : effectiveLib}
      __bindLib(${jsonEncode(libFuncNames)}, true);
      __bindLib(${jsonEncode(libVarNames)}, false);
      ${jsonEncode(libThisNames)}.forEach(function(n){
        try {
          if (n in __scope) return;
          var v = __g[n] !== undefined ? __g[n]
              : (__globalRef ? __globalRef[n] : undefined);
          if (v === undefined) {
            // Rhino: jsLib top-level `this` is libScope, so
            // this.xxx lands there, not on window/child. The
            // wrapper scope chain inherits libScope, so a bare
            // eval lookup finds it; nested-only or
            // never-assigned names just throw and are skipped.
            try { v = eval(n); } catch (e2) {}
          }
          if (v !== undefined) {
            __scope[n] = typeof v === 'function' ? v.bind(__scope) : v;
            __exposeBinding(n, __scope[n]);
          }
        } catch (e) {}
      });
      var __script = ${jsonEncode(script)};
      var __run = function(s){ with (__scope) { return eval(s); } };
      var __out;
      try {
        __out = __run.call(__scope, __script);
      } catch (e) {
        if (!(e instanceof SyntaxError)) throw e;
        // Syntax-only fallbacks, in order:
        // 1. Object-literal / JSON scripts ("{...}") parse as a block
        //    in statement position ("Unexpected token '{'"); retry
        //    parenthesised as an expression.
        // 2. Top-level `return`: retry function-wrapped.
        var __done = false;
        // Dart-template escapes below are deliberate: the JS
        // regex whitespace class and the JS newline string
        // escape are double-escaped in this Dart file, the JS
        // end anchor is single-escaped. Getting any of them
        // wrong either loses the regex escape or puts a raw
        // newline inside a JS single-quoted string, breaking
        // parsing of the whole wrapper.
        var __trimmed = __script.trim().replace(/;+\\s*\$/, '');
        var __attempts = [
          '(' + __script + ')',
          '(' + __trimmed + ')',
          '(function(){ return (' + __trimmed + '); })()',
          '(function(){' + __script + '\\n})()'
        ];
        var __lastSyntax = e;
        for (var __ai = 0; __ai < __attempts.length && !__done; __ai++) {
          try {
            __out = __run.call(__scope, __attempts[__ai]);
            __done = true;
          } catch (e2) {
            if (!(e2 instanceof SyntaxError)) throw e2;
            __lastSyntax = e2;
          }
        }
        if (!__done) throw __lastSyntax;
      }
    }
    var __value;
    if (__out == null) {
      if (__setContentSet) __value = __setContentValue;
      else if (result !== __resultInitial) __value = __outToString(result);
      else __value = '';
    } else {
      __value = __outToString(__out);
    }
    __cleanup();
    return JSON.stringify({ok: true, value: __value, store: __store});
  } catch (e) {
    __cleanup();
    if (e && e.__wanxAjax) {
      return JSON.stringify({ok: false, ajax: e.__wanxAjax, store: __store});
    }
    if (e && e.__wanxAction) {
      return JSON.stringify({ok: false, action: e.__wanxAction, store: __store});
    }
    if (e && e.__wanxBrowser) {
      return JSON.stringify({ok: false, browser: e.__wanxBrowser, store: __store});
    }
    // errorName/syntax let the Dart side tell a modern-syntax
    // error (WebView fallback) from an ordinary script error
    // (surface as-is) without guessing from message text alone.
    return JSON.stringify({ok: false, error: String(e && e.message ? e.message : e) + (e && e.stack ? '\\n' + String(e.stack).substring(0, 500) : ''), errorName: String(e && e.name ? e.name : ''), syntax: !!(typeof SyntaxError !== 'undefined' && e instanceof SyntaxError), store: __store});
  }
  } catch (e) {
    try { __cleanup(); } catch (ignored) {}
    return JSON.stringify({ok: false, error: 'JS包装层错误: ' + String(e && e.message ? e.message : e) + (e && e.stack ? '\\n' + String(e.stack).substring(0, 500) : ''), errorName: String(e && e.name ? e.name : ''), syntax: !!(typeof SyntaxError !== 'undefined' && e instanceof SyntaxError), store: (typeof __store !== 'undefined' && __store) ? __store : {}});
  }
})()
''';
  }
}

/// One reverse-call Set-Cookie update merged into the live jar
/// during an eval, kept for re-application after the wrapper
/// store is applied (see [_pendingRhinoCookies]).
class _RhinoCookieUpdate {
  final String host;
  final List<String> setCookies;
  const _RhinoCookieUpdate(this.host, this.setCookies);
}

/// One waiter for a global eval slot. [granted] is set by the
/// releaser at transfer time so a waiter cancelled in the same
/// instant knows it owns (and must hand back) the slot.
class _EvalWaiter {
  final Completer<void> completer = Completer<void>();
  bool granted = false;
}

/// One book source's isolated JS realm: its own headless WebView,
/// so globals, prototypes, timers and storage a source's scripts
/// touch are never shared with another source.
class _JsRealm {
  HeadlessInAppWebView? webView;
  InAppWebViewController? controller;
  Future<void>? starting;

  /// Set on dispose / failed startup so late WebView callbacks
  /// cannot resurrect a realm that was already replaced.
  bool disposed = false;
}
