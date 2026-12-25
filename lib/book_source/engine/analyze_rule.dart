// [book-source] Legado AnalyzeRule subset.
// Supported: JSONPath ($.a.b[*], $..key, $[-1], $[0,2], [?(@.f=='v')],
// ["key"], hyphen keys), default rules (class/id/tag/text + index) and bare
// CSS steps (#id, .class, [attr=v], combinators, :contains(), :eq(),
// trailing .0/.-1 index), @css:/css:, @xpath:/xpath:, @json:/json: prefixes,
// @text/@ownText/@textNodes/@html/@all/@href/@src/attr suffixes,
// || (or), && (join), %% (interleave), ##regex##replace## purification,
// {$.path}/{key}/{attr} single-brace templates in literal text,
// trailing ### list marker (stripped here; list semantics live in callers),
// @js: marker (delegated to JsEngine by callers).
import 'dart:convert';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'analyze_url.dart';
import 'js_engine.dart';

class AnalyzeRule {
  final String content;
  final String baseUrl;
  final dynamic _json;
  final dom.Document? _doc;
  final dom.Element? _element;
  final dynamic _jsonNode;

  AnalyzeRule(this.content, {this.baseUrl = ''})
      : _json = _tryJson(content),
        _doc = _tryJson(content) == null ? html_parser.parse(content) : null,
        _element = null,
        _jsonNode = null;

  AnalyzeRule._node({
    required this.content, required this.baseUrl, dynamic json,
    dom.Document? doc, dom.Element? element, dynamic jsonNode,
  })  : _json = json, _doc = doc, _element = element, _jsonNode = jsonNode;

  static dynamic _tryJson(String s) {
    final t = s.trim();
    if (!t.startsWith('{') && !t.startsWith('[')) return null;
    try {
      return jsonDecode(t);
    } catch (_) {
      return null;
    }
  }


  /// Case-insensitive rule prefix (@JSon:/@Json:/json:/@CSS:/@XPath:),
  /// returns the remainder or null.
  static String? _prefixRest(String rule, List<String> prefixes) {
    final lower = rule.toLowerCase();
    for (final pre in prefixes) {
      if (lower.startsWith(pre)) return rule.substring(pre.length).trim();
    }
    return null;
  }

  bool get isJson => _json != null || _jsonNode != null;

  /// Wrap a decoded JSON node (e.g. one element of a @js bookList result)
  /// as a rule context for child field rules.
  factory AnalyzeRule.fromJsonNode(dynamic node, {String baseUrl = ''}) {
    return AnalyzeRule._node(
      content: node is String ? node : jsonEncode(node),
      baseUrl: baseUrl,
      json: node,
      jsonNode: node,
    );
  }

  /// This node's own content as passed to @js scripts as `result` when the
  /// rule has no base part: JSON node encoded, element outer HTML, else the
  /// raw page content (root node, unchanged from before).
  String get nodeContent {
    if (_jsonNode != null) {
      return _jsonNode is String ? _jsonNode as String : jsonEncode(_jsonNode);
    }
    if (_element != null) return _element!.outerHtml;
    return content;
  }

  /// Evaluate [rule] as the `result` input for a @js script. Like
  /// [getString], except a JSONPath matching objects/arrays (or several
  /// values) yields JSON text instead of Dart's Map/List toString, so
  /// scripts can JSON.parse(result). Scalar matches are unchanged.
  String getJsResult(String rule) {
    var r = _stripListMark(rule);
    final jsonRest = _prefixRest(r, const ['@json:', 'json:']);
    if (jsonRest != null) r = _normalizeJsonPath(jsonRest);
    if (isJson && (r.startsWith('\$.') || r.startsWith('\$[') || r == '\$')) {
      final values = _jsonPath(r);
      if (values.isEmpty) return '';
      if (values.length == 1) {
        final v = values.first;
        return (v is Map || v is List) ? jsonEncode(v) : '${v ?? ''}';
      }
      return jsonEncode(values);
    }
    return getString(r);
  }

  String getString(String rule) {
    final list = getStringList(rule);
    return list.isEmpty ? '' : list.first;
  }

  /// Strip a trailing ### list marker. It only tells callers the result is
  /// a list; it must not reach purification or selector parsing.
  static String _stripListMark(String rule) {
    final r = rule.trim();
    return r.endsWith('###') ? r.substring(0, r.length - 3).trimRight() : r;
  }

  List<String> getStringList(String rule) {
    rule = _stripListMark(rule);
    if (rule.isEmpty) return [];
    if (ruleNeedsJs(rule)) {
      throw const JsNotSupported('规则含 @js，需 JS 引擎执行');
    }
    // Split purification ##regex##replace## (may repeat).
    var main = rule;
    final purify = <(RegExp, String)>[];
    final hashIdx = rule.indexOf('##');
    if (hashIdx >= 0) {
      main = rule.substring(0, hashIdx);
      final parts = rule.substring(hashIdx + 2).split('##');
      // Replacement may be omitted (##regex, e.g. 番茄 $.title##</?em>):
      // then it defaults to empty instead of dropping the purification.
      for (var i = 0; i < parts.length; i += 2) {
        try {
          purify.add(
              (RegExp(parts[i]), i + 1 < parts.length ? parts[i + 1] : ''));
        } catch (_) {}
      }
    }
    List<String> result;
    if (main.contains('||')) {
      result = [];
      for (final part in main.split('||')) {
        result = getStringList(part.trim());
        if (result.any((e) => e.isNotEmpty)) break;
      }
    } else if (main.contains('%%')) {
      final lists =
          main.split('%%').map((p) => getStringList(p.trim())).toList();
      result = [];
      final maxLen = lists.fold(0, (a, l) => l.length > a ? l.length : a);
      for (var i = 0; i < maxLen; i++) {
        for (final l in lists) {
          if (i < l.length) result.add(l[i]);
        }
      }
    } else if (main.contains('&&')) {
      result = [
        main.split('&&').map((p) => getString(p.trim())).join()
      ];
    } else {
      result = _evalSingle(main.trim());
    }
    for (final (re, replacement) in purify) {
      result = result
          .map((s) => s.replaceAllMapped(re, (m) {
                var out = replacement;
                for (var g = 1; g <= m.groupCount; g++) {
                  out = out.replaceAll('\$$g', m.group(g) ?? '');
                }
                return out;
              }))
          .toList();
    }
    return result;
  }

  List<String> _evalSingle(String rule) {
    if (rule.isEmpty) return [];
    // Single-brace template embedded in literal text, e.g.
    // https://example.com/book/{$.id}.html or .../{id}.html on a JSON
    // node, or {data-id} for an attribute of the current element.
    // Only placeholders that resolve against this node are replaced;
    // an unresolved {$.x} makes the whole branch empty so a || fallback
    // (or the caller's empty check) still applies instead of producing
    // a bogus URL with the placeholder stripped.
    if (!rule.contains('{{') && rule.contains('{')) {
      final templated = _fillSingleBraceTemplate(rule);
      if (templated != null) return templated;
    }
    // Template {{rule}} embedded in literal text.
    if (rule.contains('{{')) {
      return [
        rule.replaceAllMapped(RegExp(r'\{\{(.*?)\}\}', dotAll: true),
            (m) => getString(m.group(1)!.trim()))
      ];
    }
    final jsonRest = _prefixRest(rule, const ['@json:', 'json:']);
    if (jsonRest != null) {
      return _jsonPath(_normalizeJsonPath(jsonRest))
          .map((e) => e?.toString() ?? '')
          .toList();
    }
    if (_prefixRest(rule, const ['@css:', 'css:', '@xpath:', 'xpath:']) !=
        null) {
      return _htmlRule(rule);
    }
    if (rule.startsWith('\$.') || rule.startsWith('\$[') || rule == '\$') {
      return _jsonPath(rule).map((e) => e?.toString() ?? '').toList();
    }
    if (isJson &&
        !rule.contains('@') &&
        !rule.contains('/') &&
        !rule.contains(':') &&
        !rule.contains('{')) {
      // Bare key on a JSON node, e.g. name / author. Literal text such
      // as a URL template must not be treated as a key lookup.
      final node = _jsonNode ?? _json;
      if (node is Map && node.containsKey(rule)) {
        return ['${node[rule] ?? ''}'];
      }
      return _jsonPath('\$.$rule').map((e) => e?.toString() ?? '').toList();
    }
    return _htmlRule(rule);
  }

  /// Fill `{$.path}` / `{key}` / `{attr}` placeholders in [rule] from
  /// the current node. Returns null when the rule has no resolvable
  /// placeholder (leave it to the normal rule paths), and [''] when a
  /// `{$.path}` placeholder resolves to nothing.
  List<String>? _fillSingleBraceTemplate(String rule) {
    final placeholder = RegExp(r'\{\s*(\$[^{}]*|[A-Za-z_][\w-]*)\s*\}');
    if (!placeholder.hasMatch(rule)) return null;
    var resolvedAny = false;
    var unresolvedJson = false;
    final out = rule.replaceAllMapped(placeholder, (m) {
      final expr = m.group(1)!.trim();
      if (expr.startsWith('\$')) {
        resolvedAny = true;
        final value = getString(expr);
        if (value.isEmpty) unresolvedJson = true;
        return value;
      }
      final node = _jsonNode ?? _json;
      if (node is Map && node.containsKey(expr)) {
        resolvedAny = true;
        return '${node[expr] ?? ''}';
      }
      final attr = _element?.attributes[expr];
      if (attr != null) {
        resolvedAny = true;
        return attr;
      }
      return m.group(0)!;
    });
    if (!resolvedAny) return null;
    if (unresolvedJson) return [''];
    return [out];
  }

  /// Accept a bare dot path (data.books) or bracket path ([0].name) where
  /// a JSONPath is expected, e.g. after @json:/json: or as a bookList.
  static String _normalizeJsonPath(String path) {
    if (path.startsWith('\$')) return path;
    if (path.startsWith('[')) return '\$$path';
    return '\$.$path';
  }

  /// JSONPath subset: $.a.b, $.a[*].b, $.a[*][*], $.a[0], $.a[-1],
  /// $.a[0,2], $.a[?(@.field=='v')], $.a[?(@.field>1)], $..key, .*,
  /// ['key'] / ["key"], hyphenated keys ($.book-id).
  List<dynamic> _jsonPath(String path) {
    var current = <dynamic>[_jsonNode ?? _json];
    var rest = path.startsWith('\$') ? path.substring(1) : path;
    final recursiveRe = RegExp(r'^\.\.([A-Za-z0-9_-]+)');
    final wildcardRe = RegExp(r'^\.\*');
    final keyRe = RegExp(r'^\.([A-Za-z0-9_-]+)');
    final filterRe = RegExp(r'^\[\?\((.*?)\)\]');
    final bracketRe = RegExp(r'^\[([^\]]+)\]');
    while (rest.isNotEmpty) {
      final next = <dynamic>[];
      Match? m;
      if ((m = recursiveRe.firstMatch(rest)) != null) {
        // Recursive descent $..key
        final key = m!.group(1)!;
        void walk(dynamic node) {
          if (node is Map) {
            if (node.containsKey(key)) next.add(node[key]);
            node.values.forEach(walk);
          } else if (node is List) {
            node.forEach(walk);
          }
        }

        current.forEach(walk);
      } else if ((m = wildcardRe.firstMatch(rest)) != null) {
        for (final node in current) {
          if (node is List) next.addAll(node);
          if (node is Map) next.addAll(node.values);
        }
      } else if ((m = keyRe.firstMatch(rest)) != null) {
        _jsonKeyInto(current, m!.group(1)!, next);
      } else if ((m = filterRe.firstMatch(rest)) != null) {
        final expr = m!.group(1)!.trim();
        for (final node in current) {
          // [?(...)] filters array elements; on a bare object it tests
          // the object itself (e.g. after [*]).
          final candidates = node is List ? node : [node];
          for (final c in candidates) {
            if (_jsonFilterMatches(c, expr)) next.add(c);
          }
        }
      } else if ((m = bracketRe.firstMatch(rest)) != null) {
        final inner = m!.group(1)!.trim();
        if (inner == '*') {
          for (final node in current) {
            if (node is List) next.addAll(node);
            if (node is Map) next.addAll(node.values);
          }
        } else {
          // Single index/key or union: [0], [-1], [0,2], ['a'], ["a"].
          for (final node in current) {
            for (final part in inner.split(',')) {
              final p = part.trim();
              final quoted = RegExp(r"^'([^']*)'$|^\x22([^\x22]*)\x22$")
                  .firstMatch(p);
              if (quoted != null) {
                _jsonKeyInto(
                    [node], (quoted.group(1) ?? quoted.group(2))!, next);
              } else {
                final i = int.tryParse(p);
                if (i != null && node is List) {
                  final real = i < 0 ? node.length + i : i;
                  if (real >= 0 && real < node.length) next.add(node[real]);
                }
              }
            }
          }
        }
      } else {
        break;
      }
      rest = rest.substring(m!.end);
      current = next;
    }
    return current;
  }

  static void _jsonKeyInto(
      List<dynamic> current, String key, List<dynamic> next) {
    for (final node in current) {
      if (node is Map && node.containsKey(key)) next.add(node[key]);
      if (node is List) {
        for (final e in node) {
          if (e is Map && e.containsKey(key)) next.add(e[key]);
        }
      }
    }
  }

  /// Basic filter form: @.field<op>'string' or @.field<op>number, with
  /// op one of ==, !=, >, <, >=, <=. Field may be dotted (@.a.b).
  static bool _jsonFilterMatches(dynamic node, String expr) {
    // Existence: [?(@.field)] / [?(!@.field)] / [?(@.a.b)]
    final exist =
        RegExp(r'^(!)?@\.([A-Za-z0-9_.-]+)$').firstMatch(expr);
    if (exist != null) {
      if (node is! Map) return false;
      dynamic value = node;
      for (final seg in exist.group(2)!.split('.')) {
        if (value is Map && value.containsKey(seg)) {
          value = value[seg];
        } else {
          return exist.group(1) != null;
        }
      }
      final present = value != null && '$value'.isNotEmpty;
      return exist.group(1) != null ? !present : present;
    }
    // Regex match: [?(@.field =~ /pattern/)] or =~ 'pattern'
    final rx = RegExp(
            r"^@\.([A-Za-z0-9_.-]+)\s*=~\s*(?:/(.+)/|'([^']*)'|\x22([^\x22]*)\x22)$")
        .firstMatch(expr);
    if (rx != null && node is Map) {
      dynamic value = node;
      for (final seg in rx.group(1)!.split('.')) {
        if (value is Map && value.containsKey(seg)) {
          value = value[seg];
        } else {
          return false;
        }
      }
      try {
        return RegExp(rx.group(2) ?? rx.group(3) ?? rx.group(4) ?? '')
            .hasMatch('${value ?? ''}');
      } catch (_) {
        return false;
      }
    }
    final m = RegExp(
            r"^@\.([A-Za-z0-9_.-]+)\s*(==|!=|>=|<=|>|<)\s*(?:'([^']*)'|\x22([^\x22]*)\x22|(-?\d+(?:\.\d+)?))$")
        .firstMatch(expr);
    if (m == null || node is! Map) return false;
    dynamic value = node;
    for (final seg in m.group(1)!.split('.')) {
      if (value is Map && value.containsKey(seg)) {
        value = value[seg];
      } else {
        return false;
      }
    }
    final op = m.group(2)!;
    final strVal = m.group(3) ?? m.group(4);
    final numVal = m.group(5) == null ? null : num.tryParse(m.group(5)!);
    if (numVal != null) {
      final v = value is num ? value : num.tryParse('${value ?? ''}');
      if (v == null) return op == '!=';
      switch (op) {
        case '==':
          return v == numVal;
        case '!=':
          return v != numVal;
        case '>':
          return v > numVal;
        case '<':
          return v < numVal;
        case '>=':
          return v >= numVal;
        case '<=':
          return v <= numVal;
      }
      return false;
    }
    final cmp = '${value ?? ''}'.compareTo(strVal ?? '');
    switch (op) {
      case '==':
        return cmp == 0;
      case '!=':
        return cmp != 0;
      case '>':
        return cmp > 0;
      case '<':
        return cmp < 0;
      case '>=':
        return cmp >= 0;
      case '<=':
        return cmp <= 0;
    }
    return false;
  }

  List<String> _htmlRule(String rule) {
    final elements = _selectElements(rule);
    if (elements == null) return [];
    final (els, attr) = elements;
    return els.map((el) {
      switch (attr) {
        case 'text':
          return el.text.trim();
        case 'textNodes':
          return el.nodes
              .whereType<dom.Text>()
              .map((t) => t.text.trim())
              .where((t) => t.isNotEmpty)
              .join('\n');
        case 'ownText':
          // Only text nodes directly under the element (Jsoup ownText).
          return el.nodes
              .whereType<dom.Text>()
              .map((t) => t.text.trim())
              .where((t) => t.isNotEmpty)
              .join(' ');
        case 'html':
          return el.innerHtml;
        case 'all':
          return el.outerHtml;
        case 'href':
        case 'src':
          final v = el.attributes[attr] ?? '';
          return AnalyzeUrl.resolve(baseUrl, v);
        default:
          return attr.isEmpty ? el.text.trim() : (el.attributes[attr] ?? '');
      }
    }).toList();
  }

  /// Returns (elements, attrSuffix) or null when unsupported.
  (List<dom.Element>, String)? _selectElements(String rule) {
    var selector = rule;
    var attr = 'text';
    final cssRest = _prefixRest(selector, const ['@css:', 'css:']);
    if (cssRest != null) {
      selector = cssRest;
      final at = selector.lastIndexOf('@');
      if (at > 0 && _isAttrSuffix(selector.substring(at + 1))) {
        attr = selector.substring(at + 1);
        selector = selector.substring(0, at);
      }
      final root = _element ?? _doc?.documentElement;
      if (root == null) return ([], attr);
      return (_cssQuery([root], selector), attr);
    }
    if (selector.startsWith('//') ||
        _prefixRest(selector, const ['@xpath:', 'xpath:']) != null ||
        selector.startsWith('.//')) {
      return _xpath(selector);
    }
    // Default rule chain: class.x.0@tag.a@text / id.x@href / text.关键词
    // The last segment is an attribute suffix only when it names an
    // attribute; a trailing element step (.book-img-text@ul@li) is
    // part of the chain, with text as the default extraction.
    final parts = selector.split('@');
    final hasAttr = parts.length > 1 && _isAttrSuffix(parts.last);
    attr = hasAttr ? parts.last : 'text';
    final chain = hasAttr ? parts.sublist(0, parts.length - 1) : parts;
    List<dom.Element> current = [
      if (_element != null) _element!,
      if (_element == null && _doc?.documentElement != null)
        _doc!.documentElement!,
    ];
    for (final step in chain) {
      current = _applyStep(current, step);
      if (current.isEmpty) break;
    }
    return (current, attr);
  }

  /// Whether a trailing @segment names an attribute to extract
  /// (text/href/data-src/...) rather than an element step (li/ul/a).
  static bool _isAttrSuffix(String seg) {
    final t = seg.trim();
    if (t.isEmpty) return false;
    const attrs = {
      'text', 'ownText', 'textNodes', 'html', 'all', 'href', 'src',
      'title', 'alt', 'value', 'content', 'id', 'class', 'name',
    };
    if (attrs.contains(t)) return true;
    if (t.startsWith('data-') || t.startsWith('aria-')) return true;
    const tags = {
      'a', 'abbr', 'article', 'aside', 'b', 'blockquote', 'body', 'br',
      'button', 'dd', 'div', 'dl', 'dt', 'em', 'figcaption', 'figure',
      'footer', 'form', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'header',
      'i', 'img', 'input', 'label', 'li', 'main', 'nav', 'ol', 'option',
      'p', 'pre', 'section', 'select', 'small', 'span', 'strong',
      'table', 'tbody', 'td', 'textarea', 'th', 'thead', 'tr', 'u',
      'ul', 'video',
    };
    if (tags.contains(t.toLowerCase())) return false;
    // class.x / id.x / tag.x / text.x / .cls / #id steps are elements.
    if (t.contains('.') || t.startsWith('#') || t.startsWith('[')) {
      return false;
    }
    // Unknown bare word: attribute names contain '-' or are camelCase
    // in practice; a plain lowercase word is more likely a tag step.
    return t.contains('-') || RegExp(r'[A-Z]').hasMatch(t);
  }

  /// Quote unquoted attribute-selector values ([href^=/book/] ->
  /// [href^="/book/"]): Jsoup tolerates them, strict CSS parsers
  /// reject values containing '/' etc.
  static String _normalizeAttrSelectors(String selector) {
    return selector.replaceAllMapped(
        RegExp(r"\[([^\]=\s~|^$*]+)\s*([~|^$*]?=)\s*([^\s\]'\x22]+)(\s+[isIS])?\]"),
        (m) => '[${m.group(1)}${m.group(2)}"${m.group(3)}"${m.group(4) ?? ''}]');
  }

  static bool _isIndexSeg(String seg) =>
      RegExp(r'^-?\d+$').hasMatch(seg) ||
      RegExp(r'^!\d+$').hasMatch(seg) ||
      RegExp(r'^-?\d*:-?\d*$').hasMatch(seg);

  static List<dom.Element> _pickIndex(List<dom.Element> found, int i) {
    final real = i < 0 ? found.length + i : i;
    return (real >= 0 && real < found.length) ? [found[real]] : [];
  }

  /// Pull Legado/jQuery pseudo-classes querySelectorAll cannot run
  /// (:contains(text), :eq(n)) out of a selector.
  /// Returns (cleanSelector, containsTexts, eqIndex).
  static (String, List<String>, int?) _extractPseudos(String selector) {
    final containsTexts = <String>[];
    var sel = selector.replaceAllMapped(
        RegExp(r":contains\(\s*(?:'([^']*)'|\x22([^\x22]*)\x22|([^)]*?))\s*\)"),
        (m) {
      containsTexts.add(m.group(1) ?? m.group(2) ?? m.group(3) ?? '');
      return '';
    });
    int? eq;
    sel = sel.replaceAllMapped(RegExp(r':eq\(\s*(-?\d+)\s*\)'), (m) {
      eq = int.parse(m.group(1)!);
      return '';
    });
    return (sel.trim(), containsTexts, eq);
  }

  static List<dom.Element> _applyPseudos(
      List<dom.Element> found, List<String> containsTexts, int? eq) {
    var result = found;
    for (final text in containsTexts) {
      result = result.where((e) => e.text.contains(text)).toList();
    }
    if (eq != null) result = _pickIndex(result, eq);
    return result;
  }

  /// CSS query with Legado extras: trailing index (.page-link.-1,
  /// .blue.0 — stripped before querying, applied after), :contains()
  /// text filter and :eq(n). Invalid selectors yield no matches instead
  /// of throwing, matching the old @css: behaviour.
  List<dom.Element> _cssQuery(List<dom.Element> roots, String selector) {
    var sel = selector.trim();
    int? index;
    final idxMatch = RegExp(r'\.(-?\d+)$').firstMatch(sel);
    if (idxMatch != null && idxMatch.start > 0) {
      index = int.parse(idxMatch.group(1)!);
      sel = sel.substring(0, idxMatch.start);
    }
    final (clean, containsTexts, eq) = _extractPseudos(sel);
    sel = _normalizeAttrSelectors(clean);
    if (sel.isEmpty) sel = '*';
    if (RegExp(r'[>+~]$').hasMatch(sel)) sel = '$sel *';
    var found = <dom.Element>[];
    for (final root in roots) {
      // Jsoup/Legado element.select() includes the element itself when
      // it matches (e.g. bookList matched the <a> itself and the field
      // rule is a.0@text / a.0@href); querySelectorAll only searches
      // descendants, so add a self match for compound selectors.
      if (_selfMatches(root, sel) && !found.contains(root)) {
        found.add(root);
      }
      try {
        found.addAll(root.querySelectorAll(sel));
      } catch (_) {}
    }
    found = _applyPseudos(found, containsTexts, eq);
    if (index != null) found = _pickIndex(found, index);
    return found;
  }

  /// Whether [el] itself matches a compound selector without
  /// combinators (tag, .class, #id, tag.class, [attr], [attr=v] and
  /// combinations). Combinator selectors never self-match here; their
  /// descendant results are unchanged.
  static bool _selfMatches(dom.Element el, String selector) {
    final sel = selector.trim();
    if (sel.isEmpty ||
        sel.contains(' ') ||
        sel.contains('>') ||
        sel.contains('+') ||
        sel.contains('~') ||
        sel.contains(':') ||
        sel.contains(',')) {
      return false;
    }
    var rest = sel;
    final tagMatch = RegExp(r'^([A-Za-z][\w-]*|\*)').firstMatch(rest);
    if (tagMatch != null) {
      final tag = tagMatch.group(1)!.toLowerCase();
      if (tag != '*' && el.localName != tag) return false;
      rest = rest.substring(tagMatch.end);
    }
    while (rest.isNotEmpty) {
      if (rest.startsWith('.')) {
        final m = RegExp(r'^\.([\w-]+)').firstMatch(rest);
        if (m == null || !el.classes.contains(m.group(1))) return false;
        rest = rest.substring(m.end);
      } else if (rest.startsWith('#')) {
        final m = RegExp(r'^#([\w-]+)').firstMatch(rest);
        if (m == null || el.id != m.group(1)) return false;
        rest = rest.substring(m.end);
      } else if (rest.startsWith('[')) {
        final m = RegExp(
                r'^\[([\w-]+)(?:\s*([~|^$*]?=)\s*(?:\x22([^\x22]*)\x22|\x27([^\x27]*)\x27|([^\]]*)))?\]')
            .firstMatch(rest);
        if (m == null) return false;
        final actual = el.attributes[m.group(1)];
        if (actual == null) return false;
        final op = m.group(2);
        if (op != null) {
          final expected =
              (m.group(3) ?? m.group(4) ?? m.group(5) ?? '').trim();
          final ok = switch (op) {
            '=' => actual == expected,
            '~=' => actual.split(RegExp(r'\s+')).contains(expected),
            '|=' => actual == expected || actual.startsWith('$expected-'),
            '^=' => actual.startsWith(expected),
            '\$=' => actual.endsWith(expected),
            '*=' => actual.contains(expected),
            _ => false,
          };
          if (!ok) return false;
        }
        rest = rest.substring(m.end);
      } else {
        return false;
      }
    }
    return true;
  }

  List<dom.Element> _applyStep(List<dom.Element> roots, String step) {
    step = step.trim();
    if (step.startsWith('@@')) step = step.substring(2);
    if (step.isEmpty) return roots;
    final segs = step.split('.');
    final kind = segs[0];
    const kinds = {'class', 'id', 'tag', 'text'};
    if (segs.length < 2 || !kinds.contains(kind)) {
      // Bare CSS step (#id, .class, [attr=v], div.a div.b, td.L a,
      // div > a, a:contains(x), .page-link.-1) or a bare tag step
      // (.book-img-text@ul@li). Tag names contain none of the CSS marks.
      final isCss = step.startsWith('#') ||
          step.startsWith('.') ||
          step.startsWith('[') ||
          step.contains('#') ||
          step.contains('[') ||
          step.contains('>') ||
          step.contains(' ') ||
          step.contains(':contains(') ||
          step.contains(':eq(') ||
          segs.length >= 2;
      if (isCss) return _cssQuery(roots, step);
      final found = <dom.Element>[];
      for (final root in roots) {
        if (root.localName == step.toLowerCase() && !found.contains(root)) {
          found.add(root);
        }
        found.addAll(root.getElementsByTagName(step));
      }
      return found;
    }
    // Default rule step: class.x / id.x / tag.x / text.关键词 (+ index).
    // text keyword may itself contain dots; trailing index segments
    // (.0 / .-1 / .!0 / .0:3) are peeled off first.
    var name = segs[1];
    var indexSegs = segs.skip(2).toList();
    if (kind == 'text') {
      final rest = segs.sublist(1);
      var cut = rest.length;
      while (cut > 1 && _isIndexSeg(rest[cut - 1])) {
        cut--;
      }
      name = rest.sublist(0, cut).join('.');
      indexSegs = rest.sublist(cut);
    }
    var found = <dom.Element>[];
    for (final root in roots) {
      switch (kind) {
        case 'class':
          if (root.classes.contains(name) && !found.contains(root)) {
            found.add(root);
          }
          found.addAll(root.getElementsByClassName(name));
        case 'id':
          if (root.id == name && !found.contains(root)) found.add(root);
          final el = root.querySelector('#$name');
          if (el != null && !found.contains(el)) found.add(el);
        case 'tag':
          {
            // tag.a:contains(x) / tag.a:eq(0) style pseudo-classes.
            final (tagName, containsTexts, eq) = _extractPseudos(name);
            final pool = <dom.Element>[
              if (root.localName == tagName.toLowerCase()) root,
              ...root.getElementsByTagName(tagName),
            ];
            found.addAll(_applyPseudos(pool, containsTexts, eq));
          }
        case 'text':
          found.addAll(root
              .querySelectorAll('*')
              .where((e) => e.text.contains(name)));
      }
    }
    // Index selectors: .0 / .-1 / .0:3 / .!0
    for (final idx in indexSegs) {
      if (idx.startsWith('!')) {
        final drop = int.tryParse(idx.substring(1));
        if (drop != null && drop >= 0 && drop < found.length) {
          found = [...found]..removeAt(drop);
        }
      } else if (idx.contains(':')) {
        final p = idx.split(':');
        final start = int.tryParse(p[0]) ?? 0;
        final end = p.length > 1 ? int.tryParse(p[1]) : null;
        found = found.sublist(
            start.clamp(0, found.length),
            (end ?? found.length).clamp(0, found.length));
      } else {
        final i = int.tryParse(idx);
        if (i != null) {
          final real = i < 0 ? found.length + i : i;
          found = (real >= 0 && real < found.length) ? [found[real]] : [];
        }
      }
    }
    return found;
  }


  /// XPath subset: //tag, //tag[@a='v'], //tag[contains(@class,'x')],
  /// /child, [n], [last()], trailing /text() or /@attr.
  (List<dom.Element>, String)? _xpath(String rule) {
    var expr = rule.trim();
    expr = _prefixRest(expr, const ['@xpath:', 'xpath:']) ?? expr;
    var attr = 'text';
    final attrMatch = RegExp(r'/@([A-Za-z_][\w-]*)$').firstMatch(expr);
    if (attrMatch != null) {
      attr = attrMatch.group(1)!;
      expr = expr.substring(0, attrMatch.start);
    } else if (expr.endsWith('/text()')) {
      expr = expr.substring(0, expr.length - 7);
    }
    final root = _element ?? _doc?.documentElement;
    if (root == null) return ([], attr);
    var current = <dom.Element>[root];
    // Split keeping // descendant markers.
    final steps = <(bool, String)>[];
    var rest = expr;
    while (rest.isNotEmpty) {
      final descendant = rest.startsWith('//');
      rest = rest.substring(descendant ? 2 : 1);
      final slash = rest.indexOf('/');
      final step = slash < 0 ? rest : rest.substring(0, slash);
      rest = slash < 0 ? '' : rest.substring(slash);
      if (step.isNotEmpty && step != '.') steps.add((descendant, step));
    }
    for (final (descendant, step) in steps) {
      final m = RegExp(r'^([A-Za-z_][\w-]*|\*)(.*)$').firstMatch(step);
      if (m == null) return ([], attr);
      final tag = m.group(1)!.toLowerCase();
      var preds = m.group(2) ?? '';
      var found = <dom.Element>[];
      for (final node in current) {
        final pool = descendant
            ? node.querySelectorAll('*')
            : node.children;
        for (final el in pool) {
          if (tag == '*' || el.localName == tag) found.add(el);
        }
      }
      // Predicates [@a='v'] [contains(@a,'v')] [n] [last()]
      while (preds.isNotEmpty) {
        final pm = RegExp(r"^\[([^\]]+)\]").firstMatch(preds);
        if (pm == null) break;
        final pred = pm.group(1)!.trim();
        preds = preds.substring(pm.end);
        final eq = RegExp(r"^@([\w-]+)\s*=\s*['\x22]([^'\x22]*)['\x22]$")
            .firstMatch(pred);
        final contains =
            RegExp(r"^contains\(@([\w-]+),\s*['\x22]([^'\x22]*)['\x22]\)$")
                .firstMatch(pred);
        final pos = int.tryParse(pred);
        if (eq != null) {
          found = found
              .where((e) => (e.attributes[eq.group(1)] ?? '') == eq.group(2))
              .toList();
        } else if (contains != null) {
          found = found
              .where((e) =>
                  (e.attributes[contains.group(1)] ?? '')
                      .contains(contains.group(2)!))
              .toList();
        } else if (pred == 'last()') {
          found = found.isEmpty ? [] : [found.last];
        } else if (pos != null) {
          found = (pos >= 1 && pos <= found.length) ? [found[pos - 1]] : [];
        }
      }
      current = found;
      if (current.isEmpty) break;
    }
    return (current, attr);
  }

  /// List mode: bookList / chapterList -> sub-contexts for child rules.
  List<AnalyzeRule> getElements(String rule) {
    rule = _stripListMark(rule);
    if (rule.isEmpty) return [];
    if (ruleNeedsJs(rule)) {
      throw const JsNotSupported('规则含 @js，需 JS 引擎执行');
    }
    final main = rule.split('##').first.trim();
    if (main.contains('||')) {
      for (final part in main.split('||')) {
        final r = getElements(part.trim());
        if (r.isNotEmpty) return r;
      }
      return [];
    }
    if (main.contains('&&')) {
      // Union of both sides (e.g. @JSon:$.*[?(@.a)]&&$.*[?(@.b)]),
      // de-duplicated by node content.
      final out = <AnalyzeRule>[];
      final seen = <String>{};
      for (final part in main.split('&&')) {
        for (final el in getElements(part.trim())) {
          if (seen.add(el.nodeContent)) out.add(el);
        }
      }
      return out;
    }
    String? jsonPath;
    final jsonRest = _prefixRest(main, const ['@json:', 'json:']);
    if (jsonRest != null) {
      jsonPath = _normalizeJsonPath(jsonRest);
    } else if (main.startsWith('\$.') ||
        main.startsWith('\$[') ||
        main == '\$') {
      jsonPath = main;
    } else if (isJson &&
        RegExp(r'^[A-Za-z_][A-Za-z0-9_-]*'
                r'(\.[A-Za-z_][A-Za-z0-9_-]*|\[-?\d+\]|\[\*\])*$')
            .hasMatch(main)) {
      // Bare dot path on JSON content, e.g. bookList: data.books
      jsonPath = _normalizeJsonPath(main);
    }
    if (jsonPath != null) {
      var nodes = _jsonPath(jsonPath);
      // $.data.list matching one array means that array's elements.
      if (nodes.length == 1 && nodes.first is List) {
        nodes = List<dynamic>.from(nodes.first as List);
      }
      return nodes
          .map((node) => AnalyzeRule._node(
              content: content, baseUrl: baseUrl, json: _json, jsonNode: node))
          .toList();
    }
    final selected = _selectElements(main);
    if (selected == null) return [];
    return selected.$1
        .map((el) => AnalyzeRule._node(
            content: content, baseUrl: baseUrl, doc: _doc, element: el))
        .toList();
  }
}
