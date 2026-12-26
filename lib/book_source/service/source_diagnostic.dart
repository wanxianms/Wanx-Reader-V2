// [book-source] Sanitized per-request diagnostics for explore
// (发现) config / fetch / parse failures.
//
// A diagnostic answers "which source, which request, what URL was
// actually fetched, what came back, which rule parsed it, and how
// many nodes matched" without ever logging credentials: URL query
// values, fragments and user-info are stripped (only query *names*
// survive), URL-option objects / JS scripts are replaced by a
// length marker, and error text has token-like assignments masked.
import 'dart:convert';

/// Mutable trace filled in by the fetch pipeline as a request
/// progresses, so a failure mid-flight still reports how far it
/// got (raw rule -> resolved URL -> final URL / status).
class SourceFetchTrace {
  String rawUrl = '';
  String resolvedUrl = '';
  String finalUrl = '';
  int? status;
  int? responseLength;

  /// Pipeline phase reached: config / headerJs / urlJs / http /
  /// loginCheckJs / bodyJs / parse / action / categories.
  /// Updated as the fetch progresses so a failure reports the
  /// JS/HTTP stage it died in, not just the explore stage.
  String phase = 'config';
}

class SourceDiagnostic {
  /// Monotonic per-service request id (1, 2, 3, ...).
  final int requestId;

  /// Stable source identity: sanitized bookSourceUrl plus a hash
  /// of the full raw value (see [sourceIdOf]). Sanitizing alone
  /// collides sources differing only in query values/user-info,
  /// which made diagnostics from different sources
  /// indistinguishable. Never the display name or a list index.
  final String sourceId;

  /// When the request finished (ISO-8601 local), '' if unknown.
  final String timestamp;
  final String sourceName;

  /// exploreCategories / explore / exploreAction.
  final String stage;

  /// Category/explore URL rule as configured, sanitized.
  final String rawUrl;

  /// URL after template/JS resolution, sanitized ('' if the
  /// request never got that far, e.g. a config error).
  final String resolvedUrl;

  /// URL after redirects, sanitized.
  final String finalUrl;

  /// HTTP status when a response arrived, else null.
  final int? status;

  /// Response body length in characters, when a response arrived.
  final int? responseLength;

  /// Which rule parsed (or would parse) the list:
  /// 'ruleExplore', 'ruleSearch(fallback:ruleExplore empty)',
  /// 'exploreUrl', or '' when not applicable.
  final String ruleOrigin;

  /// Nodes matched by the list rule (categories count for the
  /// categories stage), when parsing ran.
  final int? matchedNodeCount;

  /// Books produced by the list parse, when it ran.
  final int? bookCount;

  /// ok / empty / config_error / error / cancelled.
  final String outcome;

  /// Machine-readable failure class: '' when ok/empty, else
  /// cancelled / timeout / busy / bridge_missing / config /
  /// http_404 / http_401 / http_403 / http_429 / http_5xx /
  /// challenge / login / tls / network / js / parse / unknown.
  final String errorKind;

  /// Pipeline phase reached (see [SourceFetchTrace.phase]).
  final String phase;

  /// JS engine / bridge that served (or would serve) scripts:
  /// engine runtime type, e.g. WebViewJsEngine (Rhino first,
  /// WebView fallback) or StubJsEngine in tests.
  final String bridge;

  /// Sanitized, length-capped error text for non-ok outcomes.
  final String error;

  /// Sanitized source-config summary captured at request time
  /// (switches, rule presence, script lengths — never header /
  /// jsLib / login script text or credentials), so an exported
  /// diagnostic is reproducible without the raw source config.
  final Map<String, dynamic> config;
  final int page;
  final int elapsedMs;

  const SourceDiagnostic({
    required this.requestId,
    required this.sourceId,
    this.timestamp = '',
    required this.sourceName,
    required this.stage,
    required this.rawUrl,
    this.resolvedUrl = '',
    this.finalUrl = '',
    this.status,
    this.responseLength,
    this.ruleOrigin = '',
    this.matchedNodeCount,
    this.bookCount,
    required this.outcome,
    this.errorKind = '',
    this.phase = '',
    this.bridge = '',
    this.error = '',
    this.config = const {},
    this.page = 1,
    this.elapsedMs = 0,
  });

  Map<String, dynamic> toJson() => {
        'requestId': requestId,
        'timestamp': timestamp,
        'sourceId': sourceId,
        'sourceName': sourceName,
        'stage': stage,
        'rawUrl': rawUrl,
        'resolvedUrl': resolvedUrl,
        'finalUrl': finalUrl,
        'status': status,
        'responseLength': responseLength,
        'ruleOrigin': ruleOrigin,
        'matchedNodeCount': matchedNodeCount,
        'bookCount': bookCount,
        'outcome': outcome,
        'errorKind': errorKind,
        'phase': phase,
        'bridge': bridge,
        'error': error,
        'config': config,
        'page': page,
        'elapsedMs': elapsedMs,
      };

  /// One structured log line: `book_source_diagnostic {json}`.
  String toLogLine() => 'book_source_diagnostic ${jsonEncode(toJson())}';

  /// Diagnostic identity for a source: readable sanitized URL
  /// plus an FNV-1a hash of the complete raw bookSourceUrl, so
  /// two sources that sanitize to the same text (differing only
  /// in stripped query values / user-info) stay distinct, while
  /// no credential-shaped part is ever emitted.
  static String sourceIdOf(String bookSourceUrl) {
    final raw = bookSourceUrl.trim();
    var hash = 0x811c9dc5;
    for (final unit in raw.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    final readable = sanitizeUrl(raw);
    final base = readable.isEmpty ? '<empty>' : readable;
    return '$base#${hash.toRadixString(16).padLeft(8, '0')}';
  }

  /// Display name for diagnostics: control characters stripped,
  /// credential-shaped assignments masked, length capped. Names
  /// are user-imported text and must not smuggle secrets into
  /// exported diagnostics.
  static String sanitizeName(String name) {
    final cleaned =
        name.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').trim();
    final masked = sanitizeError(cleaned);
    return masked.length > 80 ? '${masked.substring(0, 80)}…' : masked;
  }

  /// Strip everything credential-shaped from a URL or URL rule:
  /// query values (names kept), fragment, user-info, trailing
  /// `,{options}` objects (headers/body may carry secrets) and
  /// `@js:` / `<js>` scripts. A bare script or a multi-line
  /// `name::url` category list collapses to a length marker —
  /// logging the script text itself helps nobody and may embed
  /// tokens. Plain paths (including {{page}} templates) survive
  /// verbatim so the fetched address stays recognisable.
  static String sanitizeUrl(String raw) {
    var text = raw.trim();
    if (text.isEmpty) return '';
    if (text.contains('\n')) {
      final lines =
          text.split('\n').where((l) => l.trim().isNotEmpty).length;
      return '<multiline len=${text.length} lines=$lines>';
    }
    for (final marker in ['<js>', '@js:', ',{']) {
      final idx = text.indexOf(marker);
      if (idx >= 0) {
        final head = text.substring(0, idx).trim();
        final kind = marker == ',{' ? 'options' : 'script';
        return head.isEmpty
            ? '<$kind len=${text.length}>'
            : '${sanitizeUrl(head)} <$kind omitted>';
      }
    }
    final looksLikeScript = !text.contains('://') &&
        !text.startsWith('/') &&
        (text.contains('java.') ||
            text.contains('source.') ||
            text.contains('JSON.stringify') ||
            RegExp(r'^(var|let|const|function|return)\b').hasMatch(text));
    if (looksLikeScript) return '<script len=${text.length}>';
    // Fragment may carry tokens; drop it wholesale.
    final hash = text.indexOf('#');
    if (hash >= 0) text = text.substring(0, hash);
    // User-info: scheme://user:pass@host -> scheme://host.
    text = text.replaceFirstMapped(
        RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*://)[^/@]*@'),
        (m) => m.group(1)!);
    final q = text.indexOf('?');
    if (q >= 0) {
      final base = text.substring(0, q);
      final names = text
          .substring(q + 1)
          .split('&')
          .map((pair) => pair.split('=').first.trim())
          .where((n) => n.isNotEmpty)
          .toList();
      text = names.isEmpty ? base : '$base?${names.join('&')}';
    }
    return text.length > 300 ? '${text.substring(0, 300)}…' : text;
  }

  /// Mask credential-shaped text in error messages and cap the
  /// length. Covers the shapes errors actually carry: Bearer
  /// tokens, Authorization/Cookie/Set-Cookie header dumps (whole
  /// value, semicolons included), JSON-quoted secret fields,
  /// key=value / key: value assignments (quoted or bare), JWTs,
  /// and URLs (query values / user-info stripped).
  static String sanitizeError(Object error) {
    var text = '$error';
    // Header dumps first: their values run to end-of-line and
    // contain ';' / spaces a \S+ mask would leave behind.
    text = text.replaceAllMapped(
        RegExp(r'\b(authorization|cookie|set-cookie)\b\s*[:=]\s*[^\n\r]+',
            caseSensitive: false),
        (m) => '${m.group(1)}: ***');
    text = text.replaceAllMapped(
        RegExp(r'\bBearer\s+[A-Za-z0-9._~+/=-]+', caseSensitive: false),
        (_) => 'Bearer ***');
    // JSON-quoted secret fields: "token":"..." / 'cookie': '...'
    text = text.replaceAllMapped(
        RegExp(
            r'''["'](token|cookie|authorization|password|passwd|secret|api[_-]?key|access[_-]?key|session[_-]?id)["']\s*:\s*("[^"]*"|'[^']*')''',
            caseSensitive: false),
        (m) => '"${m.group(1)}":"***"');
    // Bare assignments, quoted or unquoted values.
    text = text.replaceAllMapped(
        RegExp(
            r'''\b(token|cookie|authorization|password|passwd|secret|api[_-]?key|access[_-]?key|session[_-]?id)\b\s*[:=]\s*("[^"]*"|'[^']*'|[^\s,;]+)''',
            caseSensitive: false),
        (m) => '${m.group(1)}=***');
    // JWTs anywhere else.
    text = text.replaceAll(
        RegExp(r'eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+'),
        '***');
    // Any URL embedded in the message gets the same treatment.
    text = text.replaceAllMapped(RegExp(r'https?://[^\s)\]]+'),
        (m) => sanitizeUrl(m.group(0)!));
    return text.length > 300 ? '${text.substring(0, 300)}…' : text;
  }

  /// Machine-readable failure class for [error] ('' when null).
  /// Matched on the explicit markers our layers emit (RHINO_*
  /// codes, HTTP statuses, classified Chinese verdicts), never
  /// on free-form source text.
  static String errorKindOf(Object? error) {
    if (error == null) return '';
    final msg = '$error';
    final lower = msg.toLowerCase();
    if (lower.contains('rhino_bridge_missing')) return 'bridge_missing';
    if (lower.contains('rhino_cancelled') ||
        lower.contains('superseded') ||
        lower.contains('request cancelled') ||
        lower.contains('manually cancelled') ||
        msg.contains('请求已取消') ||
        msg.contains('执行已取消') ||
        msg.contains('已取消')) {
      return 'cancelled';
    }
    if (lower.contains('rhino_timeout') ||
        msg.contains('执行超时') ||
        msg.contains('请求超时') ||
        msg.contains('预算已耗尽')) {
      return 'timeout';
    }
    if (lower.contains('rhino_busy') ||
        lower.contains('rhino_duplicate_eval_id') ||
        msg.contains('上一 JS 仍在执行')) {
      return 'busy';
    }
    if (msg.contains('配置错误')) return 'config';
    final status = RegExp(r'HTTP[/ ](\d{3})\b').firstMatch(msg);
    if (status != null) {
      final code = int.parse(status.group(1)!);
      if (code >= 500) return 'http_5xx';
      return 'http_$code';
    }
    if (msg.contains('验证码') || msg.contains('人机验证')) {
      return 'challenge';
    }
    if (msg.contains('需要登录') || msg.contains('登录已失效')) {
      return 'login';
    }
    if (msg.contains('TLS') || msg.contains('证书')) return 'tls';
    if (msg.contains('JsNotSupported') || msg.contains('JS 执行')) {
      return 'js';
    }
    if (msg.contains('解析失败') || msg.contains('未匹配到')) {
      return 'parse';
    }
    if (msg.contains('请求失败') ||
        msg.contains('连接') ||
        lower.contains('socket')) {
      return 'network';
    }
    return 'unknown';
  }
}
