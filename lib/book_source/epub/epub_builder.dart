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

  static String _esc(String s) => s
      .replaceAll('&', '&amp;').replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;').replaceAll('"', '&quot;');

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
  }) {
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
    if (hasCover) add('OEBPS/cover.$coverExt', coverBytes);

    // Embedded chapter images: OEBPS/images/img_0001.<ext>
    final imageFileByUrl = <String, String>{};
    final imageManifest = StringBuffer();
    for (var i = 0; i < images.length; i++) {
      final img = images[i];
      if (img.bytes.isEmpty || imageFileByUrl.containsKey(img.sourceUrl)) {
        continue;
      }
      final file =
          'images/img_${(imageFileByUrl.length + 1).toString().padLeft(4, '0')}.${img.ext}';
      imageFileByUrl[img.sourceUrl] = file;
      add('OEBPS/$file', img.bytes);
      imageManifest.writeln(
          '<item id="img${imageFileByUrl.length}" href="$file" media-type="image/${img.ext == 'jpg' ? 'jpeg' : img.ext}"/>');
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
      // downloaded images at package files; undownloaded images are
      // dropped instead of leaving remote references in the EPUB.
      var body = ChapterContentNormalizer.normalize(chapters[i].content)
          .xhtmlBody;
      body = body.replaceAllMapped(
        RegExp(r'<img src="([^"]*)" alt="([^"]*)"/>'),
        (m) {
          final file = imageFileByUrl[_unesc(m.group(1)!)];
          return file == null
              ? ''
              : '<img src="$file" alt="${m.group(2)}"/>';
        },
      );
      final paragraphs = body;
      add('OEBPS/chapter_$n.xhtml', utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml"><head><title>${_esc(chapters[i].title)}</title></head>
<body><h2>${_esc(chapters[i].title)}</h2>
$paragraphs
</body></html>'''));
    }

    add('OEBPS/content.opf', utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<package xmlns="http://www.idpf.org/2007/opf" unique-identifier="BookID" version="3.0">
  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
    <dc:identifier id="BookID">urn:wanx:$id</dc:identifier>
    <dc:title>${_esc(name)}</dc:title>
    <dc:creator>${_esc(author)}</dc:creator>
    <dc:description>${_esc(intro)}</dc:description>
    <dc:language>zh-CN</dc:language>
    ${hasCover ? '<meta name="cover" content="cover-image"/>' : ''}
  </metadata>
  <manifest>
    <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
    <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
    ${hasCover ? '<item id="cover-image" href="cover.$coverExt" media-type="image/${coverExt == 'png' ? 'png' : coverExt == 'webp' ? 'webp' : coverExt == 'gif' ? 'gif' : 'jpeg'}" properties="cover-image"/>' : ''}
    $manifest    $imageManifest  </manifest>
  <spine toc="ncx">
    $spine
  </spine>
</package>'''));

    add('OEBPS/nav.xhtml', utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
<head><title>${_esc(name)}</title></head><body>
<nav epub:type="toc"><h1>目录</h1><ol>
$navItems
</ol></nav></body></html>'''));

    add('OEBPS/toc.ncx', utf8.encode('''<?xml version="1.0" encoding="utf-8"?>
<ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
<head><meta name="dtb:uid" content="urn:wanx:$id"/></head>
<docTitle><text>${_esc(name)}</text></docTitle>
<navMap>
$ncxItems
</navMap></ncx>'''));

    return Uint8List.fromList(ZipEncoder().encode(archive)!);
  }
}
