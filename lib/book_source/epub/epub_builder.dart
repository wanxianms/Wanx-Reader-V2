// [book-source] EPUB builder using archive. mimetype first, stored.
import 'dart:convert';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import '../models/source_book.dart';
import 'chapter_content_normalizer.dart';

/// An image downloaded for embedding: source URL -> package file.
class EpubImage {
  const EpubImage({required this.sourceUrl, required this.bytes, required this.ext});
  final String sourceUrl;
  final Uint8List bytes;
  final String ext; // jpg/png/gif/webp
}

class EpubBuilder {
  static String _unesc(String s) => s
      .replaceAll('&quot;', '"')
      .replaceAll('&gt;', '>')
      .replaceAll('&lt;', '<')
      .replaceAll('&amp;', '&');

  static String _esc(String s) => stripXmlInvalidChars(s)
      .replaceAll('&', '&amp;').replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;').replaceAll('"', '&quot;');

  static const _imageExts = {'jpg', 'png', 'gif', 'webp'};

  static String _safeImageExt(String ext) {
    // Accept '.jpg', 'jpeg', 'png?x=1' style inputs; anything else
    // falls back to jpg (callers pass a magic-byte-derived ext).
    var e = ext.trim().toLowerCase();
    if (e.startsWith('.')) e = e.substring(1);
    e = e.split(RegExp(r'[^a-z]')).first;
    if (e == 'jpeg') e = 'jpg';
    return _imageExts.contains(e) ? e : 'jpg';
  }

  static String _imageMediaType(String ext) =>
      'image/${ext == 'jpg' ? 'jpeg' : ext}';

  /// BCP-47-ish language tag; anything malformed falls back to zh-CN
  /// (the historical default) instead of emitting an invalid dc:language.
  static String _safeLanguage(String language) {
    final lang = language.trim();
    return RegExp(r'^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$').hasMatch(lang)
        ? lang
        : 'zh-CN';
  }

  /// EPUB 3 requires dcterms:modified in UTC, e.g. 2026-12-26T05:00:00Z.
  static String _modifiedStamp(DateTime? at) {
    final t = (at ?? DateTime.now()).toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)}'
        'T${two(t.hour)}:${two(t.minute)}:${two(t.second)}Z';
  }

  static const String _css = '''
body { line-height: 1.7; margin: 5%; }
h1, h2 { line-height: 1.4; }
p { margin: 0 0 0.8em 0; text-indent: 2em; }
img { max-width: 100%; height: auto; }
blockquote { margin: 1em 2em; }
pre { white-space: pre-wrap; }
''';

  static Uint8List build({
    required String name,
    String author = '',
    String intro = '',
    required String sourceUrl,
    required String bookUrl,
    required List<DownloadedChapter> chapters,
    Uint8List? coverBytes,
    String coverExt = 'jpg',
    List<EpubImage> images = const [],
    String language = 'zh-CN',
    DateTime? modifiedAt,
  }) {
    final lang = _safeLanguage(language);
    final safeName = name.trim().isEmpty ? '未命名' : name;
    final safeCoverExt = _safeImageExt(coverExt);
    final id = sha1.convert(utf8.encode('$sourceUrl|$bookUrl')).toString();
    final archive = Archive();
    void add(String path, List<int> bytes, {bool store = false}) {
      final file = ArchiveFile(path, bytes.length, bytes);
      if (store) file.compress = false;
      archive.addFile(file);
    }

    add('mimetype', utf8.encode('application/epub+zip'), store: true);
    add('META-INF/container.xml', utf8.encode('''<?xml version="1.0"?>
<container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
</container>'''));

    final hasCover = coverBytes != null && coverBytes.isNotEmpty;
    if (hasCover) add('OEBPS/cover.$safeCoverExt', coverBytes);
    add('OEBPS/style.css', utf8.encode(_css));

    // Embedded chapter images: OEBPS/images/img_0001.<ext>
    final imageFileByUrl = <String, String>{};
    final imageManifest = StringBuffer();
    for (var i = 0; i < images.length; i++) {
      final img = images[i];
      if (img.bytes.isEmpty || imageFileByUrl.containsKey(img.sourceUrl)) {
        continue;
      }
      final ext = _safeImageExt(img.ext);
      final file =
          'images/img_${(imageFileByUrl.length + 1).toString().padLeft(4, '0')}.$ext';
      imageFileByUrl[img.sourceUrl] = file;
      add('OEBPS/$file', img.bytes);
      imageManifest.writeln(
          '<item id="img${imageFileByUrl.length}" href="$file" media-type="${_imageMediaType(ext)}"/>');
    }

    final manifest = StringBuffer();
    final spine = StringBuffer();
    final navItems = StringBuffer();
    final ncxItems = StringBuffer();
    for (var i = 0; i < chapters.length; i++) {
      final n = (i + 1).toString().padLeft(4, '0');
      manifest.writeln(
          '<item id="c$n" href="chapter_$n.xhtml" media-type="application/xhtml+xml"/>');
      spine.writeln('<itemref idref="c$n"/>');
      navItems.writeln(
          '<li><a href="chapter_$n.xhtml">${_esc(chapters[i].title)}</a></li>');
      ncxItems.writeln(
          '<navPoint id="n$n" playOrder="${i + 1}"><navLabel><text>${_esc(chapters[i].title)}</text></navLabel><content src="chapter_$n.xhtml"/></navPoint>');
      // V2: sanitize (script/iframe/ads/handlers stripped) and point
      // downloaded images at package files; undownloaded images
      // leave a visible placeholder instead of a remote reference
      // (broken offline) or silent disappearance.
      var body = ChapterContentNormalizer.normalize(chapters[i].content)
          .xhtmlBody;
      body = body.replaceAllMapped(
        RegExp(r'<img src="([^"]*)" alt="([^"]*)"/>'),
        (m) {
          final file = imageFileByUrl[_unesc(m.group(1)!)];
          return file == null
              ? '<p>（图片下载失败）</p>'
              : '<img src="$file" alt="${m.group(2)}"/>';
        },
      );
      final paragraphs = body;
      add('OEBPS/chapter_$n.xhtml', utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" lang="$lang" xml:lang="$lang"><head><title>${_esc(chapters[i].title)}</title><link rel="stylesheet" type="text/css" href="style.css"/></head>
<body><h2>${_esc(chapters[i].title)}</h2>
$paragraphs
</body></html>'''));
    }

    add('OEBPS/content.opf', utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="BookID" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="BookID">urn:wanx:$id</dc:identifier>
    <dc:title>${_esc(safeName)}</dc:title>
    ${author.trim().isEmpty ? '' : '<dc:creator>${_esc(author)}</dc:creator>'}
    ${intro.trim().isEmpty ? '' : '<dc:description>${_esc(intro)}</dc:description>'}
    <dc:language>$lang</dc:language>
    <meta property="dcterms:modified">${_modifiedStamp(modifiedAt)}</meta>
    ${hasCover ? '<meta name="cover" content="cover-image"/>' : ''}
  </metadata>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    <item id="style" href="style.css" media-type="text/css"/>
    ${hasCover ? '<item id="cover-image" href="cover.$safeCoverExt" media-type="${_imageMediaType(safeCoverExt)}" properties="cover-image"/>' : ''}
    $manifest    $imageManifest  </manifest>
  <spine toc="ncx">
    $spine
  </spine>
</package>'''));

    add('OEBPS/nav.xhtml', utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" lang="$lang" xml:lang="$lang">
<head><title>${_esc(safeName)}</title><link rel="stylesheet" type="text/css" href="style.css"/></head><body>
<nav epub:type="toc"><h1>目录</h1><ol>
$navItems
</ol></nav></body></html>'''));

    add('OEBPS/toc.ncx', utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
<head><meta name="dtb:uid" content="urn:wanx:$id"/></head>
<docTitle><text>${_esc(safeName)}</text></docTitle>
<navMap>
$ncxItems
</navMap></ncx>'''));

    return Uint8List.fromList(ZipEncoder().encode(archive)!);
  }
}
