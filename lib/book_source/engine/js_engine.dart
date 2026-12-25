// [book-source] JS engine interface. Sample source (番茄) needs jsLib
// font-decoding + java.toast / java.startBrowserAwait / source.getLoginInfo,
// so JS is on the MVP critical path; concrete engine (Rhino/WebView/QuickJS)
// is plugged in later without changing callers.
import '../models/book_source.dart';

class JsContext {
  final BookSource source;
  final String? result, baseUrl;
  final Map<String, dynamic> variables;
  final Map<String, String> loginInfo;
  const JsContext({
    required this.source, this.result, this.baseUrl,
    this.variables = const {}, this.loginInfo = const {},
  });
}

class JsNotSupported implements Exception {
  final String message;
  const JsNotSupported([this.message = 'JS 引擎尚未接入']);
  @override
  String toString() => 'JsNotSupported: $message';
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
