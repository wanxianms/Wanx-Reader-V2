// [book-source] V2 chapter content normalization: untrusted source HTML
// is cleaned before it reaches the EPUB (no script/iframe/form/ads,
// no event handlers, no javascript: links). Images are extracted as
// absolute URLs so the download coordinator can fetch and embed them.
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

/// Cache-text marker for an embedded image, one per line:
/// `[[wanx-img:<absolute-url>]]`. Plain-text chapters cached by older
/// versions contain no markers and keep working unchanged.
const String chapterImageMarkerPrefix = '[[wanx-img:';
const String chapterImageMarkerSuffix = ']]';

String chapterImageMarker(String url) =>
    '$chapterImageMarkerPrefix$url$chapterImageMarkerSuffix';

final RegExp chapterImageMarkerRegExp =
    RegExp(r'\[\[wanx-img:(https?://[^\]\s]+)\]\]');

/// Remove characters that are illegal in XML 1.0 (most C0 controls,
/// lone surrogates, U+FFFE/U+FFFF). Source sites occasionally embed
/// them in titles/body; one such byte makes the whole XHTML/OPF
/// document unparseable for strict EPUB readers. Tab/LF/CR and all
/// normal text (including CJK and emoji) pass through unchanged.
String stripXmlInvalidChars(String s) {
  var dirty = false;
  for (final r in s.runes) {
    if (!_isXmlChar(r)) {
      dirty = true;
      break;
    }
  }
  if (!dirty) return s;
  final buf = StringBuffer();
  for (final r in s.runes) {
    if (_isXmlChar(r)) buf.writeCharCode(r);
  }
  return buf.toString();
}

bool _isXmlChar(int r) =>
    r == 0x9 ||
    r == 0xA ||
    r == 0xD ||
    (r >= 0x20 && r <= 0xD7FF) ||
    (r >= 0xE000 && r <= 0xFFFD) ||
    (r >= 0x10000 && r <= 0x10FFFF);

class NormalizedChapter {
  const NormalizedChapter({
    required this.xhtmlBody,
    required this.imageUrls,
    required this.plainText,
    required this.warnings,
  });

  /// Sanitized XHTML fragment. Image `src` values are still the
  /// absolute source URLs; [EpubBuilder] rewrites the ones that were
  /// downloaded into the package and drops the rest.
  final String xhtmlBody;
  final List<String> imageUrls;
  final String plainText;
  final List<String> warnings;

  bool get isEmpty => plainText.trim().isEmpty && imageUrls.isEmpty;
}

class ChapterContentNormalizer {
  static const _dropTags = {
    'script', 'iframe', 'form', 'nav', 'header', 'footer', 'aside',
    'noscript', 'style', 'link', 'meta', 'object', 'embed', 'video',
    'audio', 'button', 'input', 'select', 'textarea', 'svg', 'canvas',
  };
  static const _keepTags = {
    'p', 'br', 'div', 'span', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6',
    'strong', 'b', 'em', 'i', 'u', 's', 'blockquote', 'ul', 'ol', 'li',
    'img', 'hr', 'pre', 'code', 'sup', 'sub', 'small',
  };
  static final RegExp _adPattern = RegExp(
    r'(^|[-_\s])(ad|ads|advert|banner|popup|promo|sponsor|share|social|'
    r'recommend|related|comment|toolbar|breadcrumb)([-_\s]|$)',
    caseSensitive: false,
  );
  static final RegExp _tagLike = RegExp(r'<[a-zA-Z][^>]*>');

  static bool looksLikeHtml(String s) => _tagLike.hasMatch(s);

  /// Normalize raw chapter content (HTML fragment or plain text with
  /// optional image markers) into a sanitized XHTML body.
  static NormalizedChapter normalize(String raw, {String baseUrl = ''}) {
    raw = stripXmlInvalidChars(raw);
    final warnings = <String>[];
    final imageUrls = <String>[];
    void addImage(String url) {
      if (url.isNotEmpty && !imageUrls.contains(url)) imageUrls.add(url);
    }

    if (!looksLikeHtml(raw)) {
      // Plain text path (existing cache format): paragraphs + markers.
      final body = StringBuffer();
      final text = StringBuffer();
      for (final line in raw.split(RegExp(r'\n+'))) {
        final t = line.trim();
        if (t.isEmpty) continue;
        final m = chapterImageMarkerRegExp.firstMatch(t);
        if (m != null && m.group(0) == t) {
          final url = m.group(1)!;
          addImage(url);
          body.writeln('<p><img src="${_esc(url)}" alt=""/></p>');
        } else {
          text.writeln(t);
          body.writeln('<p>${_esc(t)}</p>');
        }
      }
      return NormalizedChapter(
        xhtmlBody: body.toString(),
        imageUrls: imageUrls,
        plainText: text.toString().trim(),
        warnings: warnings,
      );
    }

    final doc = html_parser.parseFragment(raw);
    _sanitize(doc, baseUrl, addImage, warnings);
    final plain = (doc.text ?? '')
        .split(RegExp(r'\s*\n\s*'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .join('\n');
    return NormalizedChapter(
      xhtmlBody: _serializeChildren(doc),
      imageUrls: imageUrls,
      plainText: plain,
      warnings: warnings,
    );
  }

  /// Convert raw source content to the cache-text format: plain
  /// paragraphs with image markers in reading order. Used when a
  /// chapter is first fetched so images survive caching.
  static String toCacheText(String raw, {String baseUrl = ''}) {
    raw = stripXmlInvalidChars(raw);
    if (!looksLikeHtml(raw)) {
      return raw
          .split('\n')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .join('\n');
    }
    final doc = html_parser.parseFragment(raw);
    final lines = <String>[];
    void walk(dom.Node node) {
      if (node is dom.Element) {
        final tag = node.localName?.toLowerCase() ?? '';
        if (_dropTags.contains(tag) || _isAdLike(node)) return;
        if (tag == 'img') {
          final url = _imageUrl(node, baseUrl);
          if (url != null) lines.add(chapterImageMarker(url));
          return;
        }
        if (tag == 'br') return;
        final block = const {'p', 'div', 'li', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'blockquote'}
            .contains(tag);
        if (block) {
          // Emit block text once, but still descend for images.
          final imgs = node.querySelectorAll('img');
          final text = _elementText(node);
          if (text.isNotEmpty) lines.add(text);
          for (final img in imgs) {
            final url = _imageUrl(img, baseUrl);
            if (url != null) lines.add(chapterImageMarker(url));
          }
          return;
        }
      }
      for (final child in node.nodes) {
        walk(child);
      }
    }

    walk(doc);
    if (lines.isEmpty) {
      final t = (doc.text ?? '').trim();
      if (t.isNotEmpty) lines.add(t);
    }
    return lines.join('\n');
  }

  static String _elementText(dom.Element el) {
    final cloneText = StringBuffer();
    void walk(dom.Node n) {
      if (n is dom.Text) cloneText.write(n.text);
      if (n is dom.Element) {
        final tag = n.localName?.toLowerCase() ?? '';
        if (_dropTags.contains(tag) || tag == 'img') return;
        if (tag == 'br') cloneText.write('\n');
      }
      for (final c in n.nodes) {
        walk(c);
      }
    }

    walk(el);
    return cloneText
        .toString()
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .join('\n');
  }

  static bool _isAdLike(dom.Element el) {
    final idClass = '${el.id} ${el.className}';
    return idClass.trim().isNotEmpty && _adPattern.hasMatch(idClass);
  }

  static String? _imageUrl(dom.Element img, String baseUrl) {
    for (final attr in const ['src', 'data-src', 'data-original', 'data-lazy-src']) {
      final v = img.attributes[attr]?.trim() ?? '';
      if (v.isEmpty || v.startsWith('data:')) continue;
      final resolved = _resolve(baseUrl, v);
      if (resolved.startsWith('http://') || resolved.startsWith('https://')) {
        // Drop Legado ,{...} request options if present.
        final opt = resolved.indexOf(',{');
        return opt > 0 ? resolved.substring(0, opt) : resolved;
      }
    }
    return null;
  }

  static String _resolve(String base, String ref) {
    if (ref.startsWith('//')) return 'https:$ref';
    if (base.isEmpty) return ref;
    try {
      return Uri.parse(base).resolve(ref).toString();
    } catch (_) {
      return ref;
    }
  }

  static void _sanitize(dom.Node node, String baseUrl,
      void Function(String) addImage, List<String> warnings) {
    // Snapshot: we mutate the tree while walking.
    for (final child in List<dom.Node>.of(node.nodes)) {
      if (child is! dom.Element) continue;
      final tag = child.localName?.toLowerCase() ?? '';
      if (_dropTags.contains(tag) || _isAdLike(child)) {
        child.remove();
        continue;
      }
      if (!_keepTags.contains(tag)) {
        // Unwrap unknown tags, keep their children.
        _sanitize(child, baseUrl, addImage, warnings);
        final parent = child.parentNode;
        if (parent != null) {
          final idx = parent.nodes.indexOf(child);
          final kids = List<dom.Node>.of(child.nodes);
          child.remove();
          for (var i = 0; i < kids.length; i++) {
            parent.nodes.insert(idx + i, kids[i]);
          }
        }
        continue;
      }
      // Strip every attribute except a safe img src/alt.
      final keep = <String, String>{};
      if (tag == 'img') {
        final url = _imageUrl(child, baseUrl);
        if (url == null) {
          child.remove();
          warnings.add('图片地址无效，已跳过');
          continue;
        }
        addImage(url);
        keep['src'] = url;
        keep['alt'] = child.attributes['alt'] ?? '';
      }
      child.attributes
        ..clear()
        ..addAll(keep);
      _sanitize(child, baseUrl, addImage, warnings);
    }
  }

  static String _serializeChildren(dom.Node node) {
    final buf = StringBuffer();
    for (final child in node.nodes) {
      _serialize(child, buf);
    }
    return buf.toString();
  }

  static void _serialize(dom.Node node, StringBuffer buf) {
    if (node is dom.Text) {
      buf.write(_esc(node.text));
      return;
    }
    if (node is! dom.Element) return;
    final tag = node.localName?.toLowerCase() ?? 'span';
    if (tag == 'br' || tag == 'hr') {
      buf.write('<$tag/>');
      return;
    }
    if (tag == 'img') {
      buf.write(
          '<img src="${_esc(node.attributes['src'] ?? '')}" alt="${_esc(node.attributes['alt'] ?? '')}"/>');
      return;
    }
    buf.write('<$tag>');
    for (final child in node.nodes) {
      _serialize(child, buf);
    }
    buf.write('</$tag>');
  }

  static String _esc(String s) => stripXmlInvalidChars(s)
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');
}
