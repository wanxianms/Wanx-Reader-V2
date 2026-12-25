// [book-source] JS engine interface. Sample source (番茄) needs jsLib
// font-decoding + java.toast / java.startBrowserAwait / source.getLoginInfo,
// so JS is on the MVP critical path; concrete engine (Rhino/WebView/QuickJS)
// is plugged in later without changing callers.
import 'package:dio/dio.dart';

import '../models/book_source.dart';

class JsContext {
  final BookSource source;
  final String? result, baseUrl;
  final Map<String, dynamic> variables;
  final Map<String, String> loginInfo;

  /// Optional caller cancellation (e.g. explore page leaving /
  /// switching source). When cancelled, queued evals exit without
  /// running and in-flight java.ajax / jsLib fetches abort; the
  /// cancellation surfaces as a dio cancel [DioException], never
  /// wrapped as [JsNotSupported]. Null keeps legacy behaviour.
  ///
  /// Cancellation is a hard budget, not a hint checked between
  /// passes: queueing behind a same-source eval, waiting for a
  /// global eval slot, realm startup, browser-login / action
  /// waiting, Rhino and WebView execution, and every fetch the
  /// eval triggers (jsLib, two-pass java.ajax, WebView fetch
  /// fallback inside the HTTP layer) all race this token. Work
  /// that cannot be interrupted in place (a native Rhino eval, a
  /// wedged WebView script, an open login page) is registered as
  /// source-busy instead: the caller still exits promptly, but
  /// the next eval of the same source waits for that work to
  /// really finish (bounded) or is rejected as busy, never runs
  /// concurrently with the zombie.
  final CancelToken? cancelToken;

  /// Optional absolute wall-clock deadline for the whole eval
  /// (queue wait, slot wait, realm startup, login/action waiting,
  /// every pass, jsLib/java.ajax fetches). The effective JS
  /// budget is min(legacy 60s from enqueue, this deadline), and
  /// expiry surfaces as [JsTimeoutException]. Browser-login
  /// waiting only extends the legacy budget when this is null;
  /// a caller deadline is absolute. Null keeps the legacy 60s
  /// budget (still counted from enqueue, queue wait included).
  final DateTime? deadline;

  /// Optional observer for HTTP responses this eval triggers
  /// (java.ajax / connect, native sync or Dart two-pass):
  /// (status, finalUrl, bodyLength) of each completed response,
  /// last one wins for diagnostics. Purely observational —
  /// engines must not let a throwing observer break the eval.
  final void Function(int status, String url, int length)?
      onHttpResponse;
  const JsContext({
    required this.source, this.result, this.baseUrl,
    this.variables = const {}, this.loginInfo = const {},
    this.cancelToken, this.deadline, this.onHttpResponse,
  });

  bool get isCancelled => cancelToken?.isCancelled ?? false;

  /// Time left until [deadline], or null when the caller set no
  /// deadline (the engine's legacy budget still applies).
  Duration? get remainingBudget {
    final d = deadline;
    if (d == null) return null;
    final left = d.difference(DateTime.now());
    return left.isNegative ? Duration.zero : left;
  }
}

class JsNotSupported implements Exception {
  final String message;
  const JsNotSupported([this.message = 'JS 引擎尚未接入']);
  @override
  String toString() => 'JsNotSupported: $message';
}

/// The eval's hard budget (caller deadline, or the legacy 60s
/// counted from enqueue) ran out. Distinct from a script error
/// so callers can tell "too slow / queued too long" apart from
/// "script is broken"; still a [JsNotSupported] for existing
/// catch sites.
class JsTimeoutException extends JsNotSupported {
  const JsTimeoutException(
      [super.message = 'JS 执行超时，已停止该书源脚本']);
}

/// The same source's previous eval is still really running
/// natively (timed-out / cancelled Rhino or WebView work, or an
/// open login page) and the bounded wait for it expired, or the
/// eval queues are full. The script was not executed; retrying
/// later may succeed. Still a [JsNotSupported] for existing
/// catch sites.
class JsSourceBusyException extends JsNotSupported {
  const JsSourceBusyException(
      [super.message = '该书源上一 JS 仍在执行，已拒绝并发执行，请稍后重试']);
}

/// Host APIs exposed to source scripts as `java.*` / `source.*`.
abstract class JsHost {
  void toast(String message);
  Future<String?> startBrowserAwait(String url);
  Map<String, String> getLoginInfo();
  Future<String> ajax(String url, {Map<String, String>? headers});
}

abstract class JsEngine {
  /// Evaluate [script] with the source's jsLib preloaded.
  /// Returns the script result as string (Legado @js semantics).
  ///
  /// Throws a dio cancel [DioException] when
  /// [JsContext.cancelToken] fires, [JsTimeoutException] when
  /// the hard budget expires, [JsSourceBusyException] when a
  /// previous same-source eval is still running natively, and
  /// [JsNotSupported] for script / engine failures. A modern
  /// syntax error Rhino cannot parse falls back to WebView;
  /// ordinary script errors do not.
  Future<String> eval(String script, JsContext context);
}

class StubJsEngine implements JsEngine {
  const StubJsEngine();
  @override
  Future<String> eval(String script, JsContext context) =>
      throw const JsNotSupported();
}

/// Whether a rule/url fragment needs the JS engine.
bool ruleNeedsJs(String rule) =>
    rule.contains('@js:') || rule.contains('<js>') || rule.contains('webJs');
