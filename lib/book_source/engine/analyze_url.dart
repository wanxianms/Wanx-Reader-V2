// [book-source] Legado AnalyzeUrl subset:
// {{key}} / {{page}} / {{(page-1)*10}} templates and ,{"method":...} options.
import 'dart:convert';

class AnalyzedUrl {
  final String url, method, charset;
  final Map<String, String> headers;
  final String? body;
  final String? bodyJs;
  final bool webView, needsJs;
  final String? jsScript;
  const AnalyzedUrl({
    required this.url, this.method = 'GET', this.headers = const {},
    this.body, this.bodyJs, this.charset = 'utf-8', this.webView = false,
    this.needsJs = false, this.jsScript,
  });
}

class AnalyzeUrl {
  static AnalyzedUrl parse(
    String rule, {
    String key = '',
    int page = 1,
    String baseUrl = '',
    Map<String, String> variables = const {},
  }) {
    var text = rule.trim();
    String? js;
    final jsIdx = text.indexOf('@js:');
    if (jsIdx >= 0) {
      js = text.substring(jsIdx + 4).trim();
      text = text.substring(0, jsIdx).trim();
    }
    // Split trailing ,{options} — the JSON object after the last comma
    // that starts an object. URLs may contain commas inside query, so only
    // treat ,{...} at the end as options.
    Map<String, dynamic> options = {};
    final optMatch = RegExp(r',\s*(\{.*\})\s*$', dotAll: true).firstMatch(text);
    if (optMatch != null) {
      try {
        final decoded = jsonDecode(optMatch.group(1)!);
        if (decoded is Map<String, dynamic> &&
            (decoded.containsKey('method') ||
                decoded.containsKey('body') ||
                decoded.containsKey('headers') ||
                decoded.containsKey('charset') ||
                decoded.containsKey('webView') ||
                decoded.containsKey('bodyJs'))) {
          options = decoded;
          text = text.substring(0, optMatch.start).trim();
        }
      } catch (_) {
        // Not an options object; leave the URL untouched.
      }
    }

    String fill(String s, {bool encodeKey = true}) {
      return s.replaceAllMapped(RegExp(r'\{\{(.*?)\}\}', dotAll: true), (m) {
        final expr = m.group(1)!.trim();
        if (expr == 'key') {
          return encodeKey ? Uri.encodeQueryComponent(key) : key;
        }
        if (expr == 'page') return '$page';
        if (variables.containsKey(expr)) return variables[expr]!;
        final value = _evalArithmetic(expr, page);
        return value?.toString() ?? m.group(0)!;
      });
    }

    var url = fill(text);
    if (baseUrl.isNotEmpty && url.isNotEmpty) {
      url = Uri.parse(baseUrl).resolve(url).toString();
    }
    final headers = <String, String>{};
    final rawHeaders = options['headers'];
    if (rawHeaders is Map) {
      rawHeaders.forEach((k, v) => headers['$k'] = fill('$v', encodeKey: false));
    }
    return AnalyzedUrl(
      url: url,
      method: (options['method']?.toString() ?? 'GET').toUpperCase(),
      headers: headers,
      body: options['body'] == null
          ? null
          : fill(options['body'].toString(), encodeKey: false),
      bodyJs: options['bodyJs']?.toString(),
      charset: options['charset']?.toString() ?? 'utf-8',
      webView: options['webView'] == true,
      needsJs: js != null,
      jsScript: js,
    );
  }

  /// Tiny arithmetic evaluator for {{(page-1)*10}} style expressions.
  static num? _evalArithmetic(String expr, int page) {
    final tokens = <String>[];
    final re = RegExp(r'\d+(?:\.\d+)?|page|[+\-*/()]');
    var pos = 0;
    for (final m in re.allMatches(expr)) {
      if (expr.substring(pos, m.start).trim().isNotEmpty) return null;
      tokens.add(m.group(0)!);
      pos = m.end;
    }
    if (expr.substring(pos).trim().isNotEmpty || tokens.isEmpty) return null;
    var i = 0;
    late num? Function() parseExpr;
    late num? Function() parseTerm;
    late num? Function() parseFactor;
    parseExpr = () {
      var v = parseTerm();
      while (v != null && i < tokens.length &&
          (tokens[i] == '+' || tokens[i] == '-')) {
        final op = tokens[i++];
        final rhs = parseTerm();
        if (rhs == null) return null;
        v = op == '+' ? v + rhs : v - rhs;
      }
      return v;
    };

    parseTerm = () {
      var v = parseFactor();
      while (v != null && i < tokens.length &&
          (tokens[i] == '*' || tokens[i] == '/')) {
        final op = tokens[i++];
        final rhs = parseFactor();
        if (rhs == null || (op == '/' && rhs == 0)) return null;
        v = op == '*' ? v * rhs : v / rhs;
      }
      return v;
    };

    parseFactor = () {
      if (i >= tokens.length) return null;
      final t = tokens[i++];
      if (t == 'page') return page;
      if (t == '(') {
        final v = parseExpr();
        if (i >= tokens.length || tokens[i++] != ')') return null;
        return v;
      }
      if (t == '-') {
        final v = parseFactor();
        return v == null ? null : -v;
      }
      return num.tryParse(t);
    };

    final result = parseExpr();
    if (result == null || i != tokens.length) return null;
    return result == result.roundToDouble() ? result.toInt() : result;
  }

  static String resolve(String base, String relative) {
    if (relative.isEmpty) return relative;
    if (base.isEmpty) return relative;
    try {
      return Uri.parse(base).resolve(relative).toString();
    } catch (_) {
      return relative;
    }
  }
}
