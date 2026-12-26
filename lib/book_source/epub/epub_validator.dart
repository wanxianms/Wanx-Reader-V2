// [book-source] V2 EPUB structural validation before library import.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:archive/archive_io.dart';

import 'chapter_content_normalizer.dart' show stripXmlInvalidChars;

class EpubValidationResult {
  final bool ok;
  final List<String> errors;
  final int chapterCount;
  const EpubValidationResult(this.ok, this.errors, this.chapterCount);
  String get message => errors.join('；');
}

class EpubValidator {
  /// Lenient structural check for user-imported EPUB files, read
  /// from disk via a file stream (the whole book is never loaded
  /// into memory; only the small mimetype/container/OPF entries are
  /// decompressed). Unlike [validate] — which gates EPUBs *we*
  /// build — this must not reject real-world EPUB 2 books: no nav,
  /// dc:language or dcterms:modified requirement. It only proves
  /// the file is a readable EPUB package: ZIP opens, mimetype
  /// entry present, container.xml declares an OPF that exists,
  /// and the OPF has a non-empty manifest and spine.
  static EpubValidationResult validateImportableFile(String path) {
    final errors = <String>[];
    Archive archive;
    InputFileStream? stream;
    try {
      final file = File(path);
      if (!file.existsSync() || file.lengthSync() < 200) {
        return const EpubValidationResult(false, ['文件过小或不存在'], 0);
      }
      stream = InputFileStream(path);
      archive = ZipDecoder().decodeBuffer(stream);
    } catch (e) {
      try {
        stream?.closeSync();
      } catch (_) {}
      return EpubValidationResult(false, ['ZIP 无法打开: $e'], 0);
    }
    try {
      final files = <String, ArchiveFile>{
        for (final f in archive.files)
          if (f.isFile) f.name: f,
      };
      // Some generators vary entry case; the reader tolerates it,
      // so validation must too.
      final byLower = <String, ArchiveFile>{
        for (final e in files.entries) e.key.toLowerCase(): e.value,
      };
      ArchiveFile? entryOf(String name) =>
          files[name] ?? byLower[name.toLowerCase()];
      String? smallTextOf(String name, {int maxBytes = 2 * 1024 * 1024}) {
        final f = entryOf(name);
        // Never decompress a huge entry just to validate structure.
        if (f == null || f.size > maxBytes) return null;
        try {
          final content = f.content;
          if (content is! List<int>) return null;
          return utf8.decode(content, allowMalformed: true);
        } catch (_) {
          return null; // corrupt entry: reported as missing/invalid
        }
      }

      final mimeEntry = entryOf('mimetype');
      if (mimeEntry == null) {
        errors.add('缺少 mimetype 条目，不是标准 EPUB');
      } else if (mimeEntry.size > 1024 ||
          smallTextOf('mimetype')?.trim() != 'application/epub+zip') {
        errors.add('mimetype 内容不正确');
      }
      final container = smallTextOf('META-INF/container.xml');
      String? opfPath;
      if (container == null) {
        errors.add('缺少 META-INF/container.xml');
      } else {
        final declared = RegExp(r'''full-path\s*=\s*(?:"([^"]+)"|'([^']+)')''')
            .firstMatch(container);
        opfPath = declared?.group(1) ?? declared?.group(2);
        if (opfPath == null) {
          errors.add('container.xml 未声明 OPF 路径');
        } else {
          opfPath = _normalizeEntryPath(opfPath);
        }
      }
      // A many-chapter OPF can exceed the generic cap; allow more
      // here so manifest/spine are actually checked instead of
      // silently passing.
      final opf =
          opfPath == null ? null : smallTextOf(opfPath, maxBytes: 16 * 1024 * 1024);
      if (opfPath != null && entryOf(opfPath) == null) {
        errors.add('OPF 文件不存在: $opfPath');
      }
      var chapterCount = 0;
      if (opf != null) {
        if (!RegExp(r'<item\b').hasMatch(opf)) {
          errors.add('OPF manifest 为空');
        }
        chapterCount =
            RegExp(r'<itemref\b').allMatches(opf).length;
        if (chapterCount == 0) errors.add('OPF spine 为空');
      }
      return EpubValidationResult(errors.isEmpty, errors, chapterCount);
    } finally {
      stream?.closeSync();
    }
  }

  /// Validate bytes: zip, mimetype (first + stored + content),
  /// container.xml -> OPF, manifest files exist, spine non-empty,
  /// nav present with resolvable links, XHTML chapters well-formed
  /// enough (xml decl + html/body + balanced-ish tags).
  static EpubValidationResult validate(Uint8List bytes,
      {int? expectedChapters}) {
    final errors = <String>[];
    if (bytes.length < 200) {
      return const EpubValidationResult(false, ['文件过小'], 0);
    }
    Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (e) {
      return EpubValidationResult(false, ['ZIP 无法打开: $e'], 0);
    }
    final files = <String, ArchiveFile>{};
    for (final f in archive.files) {
      if (f.isFile) files[f.name] = f;
    }
    String? textOf(String path) {
      final f = files[path];
      if (f == null) return null;
      try {
        final content = f.content;
        if (content is! List<int>) return null;
        return utf8.decode(content, allowMalformed: true);
      } catch (_) {
        return null; // corrupt entry: reported via missing checks
      }
    }

    // mimetype: first entry, stored, exact content.
    final first = archive.files.isEmpty ? null : archive.files.first;
    if (first == null || first.name != 'mimetype') {
      errors.add('mimetype 不是 ZIP 第一个条目');
    } else if (!_firstEntryStored(bytes)) {
      errors.add('mimetype 未以不压缩方式存储');
    }
    if (textOf('mimetype')?.trim() != 'application/epub+zip') {
      errors.add('mimetype 内容不正确');
    }

    // container.xml -> OPF path.
    final container = textOf('META-INF/container.xml');
    String? opfPath;
    if (container == null) {
      errors.add('缺少 META-INF/container.xml');
    } else {
      final declared = RegExp(r'''full-path\s*=\s*(?:"([^"]+)"|'([^']+)')''')
          .firstMatch(container);
      opfPath = declared?.group(1) ?? declared?.group(2);
      if (opfPath == null) {
        errors.add('container.xml 未声明 OPF 路径');
      } else {
        opfPath = _normalizeEntryPath(opfPath);
      }
    }
    final opf = opfPath == null ? null : textOf(opfPath);
    if (opfPath != null && opf == null) {
      errors.add('OPF 文件不存在: $opfPath');
    }
    if (opf == null) return EpubValidationResult(false, errors, 0);
    final opfDir = opfPath!.contains('/')
        ? opfPath.substring(0, opfPath.lastIndexOf('/') + 1)
        : '';
    String resolve(String href) {
      final clean = _safeDecode(href.split('#').first);
      // Resolve ../ and ./ against the OPF directory.
      final parts = <String>[];
      for (final seg in '$opfDir$clean'.split('/')) {
        if (seg.isEmpty || seg == '.') continue;
        if (seg == '..') {
          if (parts.isNotEmpty) parts.removeLast();
        } else {
          parts.add(seg);
        }
      }
      return parts.join('/');
    }

    // Manifest: id -> href; every referenced file must exist.
    final manifest = <String, String>{};
    final manifestMediaTypes = <String, String>{};
    String? navHref;
    for (final m in RegExp(r'<item\b[^>]*>').allMatches(opf)) {
      final tag = m.group(0)!;
      final id = RegExp(r'\bid="([^"]+)"').firstMatch(tag)?.group(1);
      final href = RegExp(r'\bhref="([^"]+)"').firstMatch(tag)?.group(1);
      if (id == null || href == null) continue;
      manifest[id] = href;
      final mediaType =
          RegExp(r'\bmedia-type="([^"]+)"').firstMatch(tag)?.group(1);
      if (mediaType != null) manifestMediaTypes[id] = mediaType;
      final properties =
          RegExp(r'''\bproperties\s*=\s*(?:"([^"]*)"|'([^']*)')''')
              .firstMatch(tag);
      final propertyTokens =
          (properties?.group(1) ?? properties?.group(2) ?? '')
              .split(RegExp(r'\s+'));
      if (propertyTokens.contains('nav')) {
        navHref = href;
      }
      if (!files.containsKey(resolve(href))) {
        errors.add('manifest 引用文件不存在: $href');
      }
    }
    if (manifest.isEmpty) errors.add('OPF manifest 为空');

    // EPUB 3 required metadata.
    if (!RegExp(r'<dc:identifier[\s>]').hasMatch(opf)) {
      errors.add('OPF 缺少 dc:identifier');
    }
    if (!RegExp(r'<dc:title[\s>]').hasMatch(opf)) {
      errors.add('OPF 缺少 dc:title');
    }
    final language =
        RegExp(r'<dc:language[^>]*>([^<]+)</dc:language>')
            .firstMatch(opf)
            ?.group(1)
            ?.trim();
    if (language == null || language.isEmpty) {
      errors.add('OPF 缺少 dc:language');
    }
    final modified = RegExp(
            r'<meta\b[^>]*property="dcterms:modified"[^>]*>([^<]+)</meta>')
        .firstMatch(opf)
        ?.group(1)
        ?.trim();
    if (modified == null || DateTime.tryParse(modified) == null) {
      errors.add('OPF 缺少有效的 dcterms:modified');
    }
    _checkXml('container.xml', container, errors);
    _checkXml(opfPath, opf, errors);

    // Manifest payloads: images must really be images of the declared
    // type; stylesheets must exist and be non-empty.
    manifest.forEach((id, href) {
      final mediaType = manifestMediaTypes[id] ?? '';
      final file = files[resolve(href)];
      if (file == null) return; // already reported above
      List<int> bytes;
      try {
        final content = file.content;
        bytes = content is List<int> ? content : const <int>[];
      } catch (_) {
        bytes = const <int>[];
      }
      if (mediaType.startsWith('image/')) {
        if (bytes.length < 12) {
          errors.add('图片文件过小: $href');
        } else if (!_imageMagicMatches(mediaType, bytes)) {
          errors.add('图片内容与声明类型不符: $href ($mediaType)');
        }
      }
      if (mediaType == 'text/css' && bytes.isEmpty) {
        errors.add('样式表为空: $href');
      }
      if (href.toLowerCase().endsWith('.ncx')) {
        _checkXml(href, textOf(resolve(href)), errors);
      }
    });

    // Spine: at least one itemref resolving to a manifest XHTML.
    final spineIds = RegExp(r'<itemref\b[^>]*\bidref="([^"]+)"')
        .allMatches(opf)
        .map((m) => m.group(1)!)
        .toList();
    if (spineIds.isEmpty) errors.add('OPF spine 为空');
    var chapterCount = 0;
    var nonEmptyChapters = 0;
    for (final id in spineIds) {
      final href = manifest[id];
      if (href == null) {
        errors.add('spine 引用不存在的 manifest id: $id');
        continue;
      }
      chapterCount++;
      final xhtml = textOf(resolve(href));
      if (xhtml == null) continue; // already reported via manifest
      if (!xhtml.contains('<html') || !xhtml.contains('</html>') ||
          !xhtml.contains('<body') || !xhtml.contains('</body>')) {
        errors.add('章节 XHTML 结构不完整: $href');
      }
      _checkXml(href, xhtml, errors);
      // Embedded references must resolve inside the package; remote
      // images would break offline reading.
      final chapterDir = resolve(href).contains('/')
          ? resolve(href).substring(0, resolve(href).lastIndexOf('/') + 1)
          : '';
      for (final m
          in RegExp(r'<(?:img|link)\b[^>]*\b(?:src|href)="([^"]+)"')
              .allMatches(xhtml)) {
        final ref = m.group(1)!;
        if (ref.startsWith('http://') || ref.startsWith('https://')) {
          errors.add('章节引用了远程资源: $href -> $ref');
          continue;
        }
        // Fragment-only and non-file schemes (data:, mailto:, …)
        // are not package files.
        if (ref.startsWith('#') ||
            RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*:').hasMatch(ref)) {
          continue;
        }
        final target = _resolveRelative(chapterDir, ref);
        if (!files.containsKey(target)) {
          errors.add('章节引用文件不存在: $href -> $ref');
        }
      }
      // Title alone does not count as content: strip <head> and
      // headings first, otherwise a long chapter title (repeated
      // in <title> and <h2>) makes an empty chapter look full.
      final bodyText = xhtml
          .replaceAll(
              RegExp(r'<head\b[^>]*>[\s\S]*?</head>', caseSensitive: false),
              '')
          .replaceAll(
              RegExp(r'<h[1-6]\b[^>]*>[\s\S]*?</h[1-6]>',
                  caseSensitive: false),
              '')
          .replaceAll(RegExp(r'<[^>]+>'), '')
          .replaceAll(RegExp(r'\s+'), '')
          .trim();
      // An image-only chapter is still content.
      if (bodyText.isNotEmpty || xhtml.contains('<img')) {
        nonEmptyChapters++;
      }
    }
    if (chapterCount > 0 && nonEmptyChapters == 0) {
      errors.add('所有章节正文均为空');
    }
    if (expectedChapters != null && chapterCount != expectedChapters) {
      errors.add('章节数不一致: spine $chapterCount / 预期 $expectedChapters');
    }

    // Nav document + link targets.
    if (navHref == null) {
      errors.add('OPF 未声明 nav 文档');
    } else {
      final nav = textOf(resolve(navHref));
      if (nav != null) _checkXml(navHref, nav, errors);
      if (nav == null) {
        errors.add('nav 文档不存在: $navHref');
      } else {
        // Nav hrefs are relative to the nav document itself, which
        // may live in a different directory than the OPF.
        final navPath = resolve(navHref);
        final navDir = navPath.contains('/')
            ? navPath.substring(0, navPath.lastIndexOf('/') + 1)
            : '';
        for (final m in RegExp(r'<a\b[^>]*\bhref="([^"]+)"').allMatches(nav)) {
          final href = m.group(1)!;
          if (href.startsWith('#') ||
              RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*:').hasMatch(href)) {
            continue;
          }
          if (!files.containsKey(_resolveRelative(navDir, href))) {
            errors.add('nav 链接目标不存在: $href');
          }
        }
      }
    }
    return EpubValidationResult(errors.isEmpty, errors, chapterCount);
  }

  /// Uri.decodeComponent throws on malformed % escapes; a broken
  /// href must produce a validation error, not crash the validator.
  static String _safeDecode(String s) {
    try {
      return Uri.decodeComponent(s);
    } catch (_) {
      return s;
    }
  }

  /// Normalize a container-declared entry path: strip a leading
  /// slash, decode % escapes, resolve ./ and ../ segments.
  static String _normalizeEntryPath(String path) =>
      _resolveRelative('', path.trim().replaceFirst(RegExp(r'^/+'), ''));

  static String _resolveRelative(String dir, String href) {
    final clean = _safeDecode(href.split('#').first);
    final parts = <String>[];
    for (final seg in '$dir$clean'.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else {
        parts.add(seg);
      }
    }
    return parts.join('/');
  }

  static bool _imageMagicMatches(String mediaType, List<int> b) {
    bool startsWith(List<int> magic) {
      if (b.length < magic.length) return false;
      for (var i = 0; i < magic.length; i++) {
        if (b[i] != magic[i]) return false;
      }
      return true;
    }

    return switch (mediaType) {
      'image/jpeg' => startsWith(const [0xFF, 0xD8]),
      'image/png' => startsWith(const [0x89, 0x50, 0x4E, 0x47]),
      'image/gif' => startsWith(const [0x47, 0x49, 0x46]),
      'image/webp' =>
        startsWith(const [0x52, 0x49, 0x46, 0x46]) &&
            b.length >= 12 &&
            b[8] == 0x57 &&
            b[9] == 0x45 &&
            b[10] == 0x42 &&
            b[11] == 0x50,
      // Unknown image types are not produced by our builder; do not
      // reject a book solely for declaring one.
      _ => true,
    };
  }

  /// Lightweight XML well-formedness check (no external parser):
  /// balanced tags, quoted attributes, valid entities, no XML-1.0
  /// illegal characters, exactly one root element. Enough to catch
  /// the builder regressions that make strict readers refuse a book.
  static void _checkXml(String label, String? xml, List<String> errors) {
    if (xml == null) return;
    if (stripXmlInvalidChars(xml) != xml) {
      errors.add('$label 含有 XML 非法控制字符');
      return;
    }
    final stack = <String>[];
    var roots = 0;
    var i = 0;
    void fail(String why) => errors.add('$label XML 不合法: $why');
    while (i < xml.length) {
      final lt = xml.indexOf('<', i);
      final text = lt < 0 ? xml.substring(i) : xml.substring(i, lt);
      if (!_validEntities(text)) {
        fail('文本中存在未转义的 &');
        return;
      }
      if (stack.isEmpty && text.trim().isNotEmpty) {
        fail('根元素外存在文本');
        return;
      }
      if (lt < 0) break;
      if (xml.startsWith('<!--', lt)) {
        final end = xml.indexOf('-->', lt + 4);
        if (end < 0) { fail('注释未闭合'); return; }
        i = end + 3;
        continue;
      }
      if (xml.startsWith('<![CDATA[', lt)) {
        final end = xml.indexOf(']]>', lt + 9);
        if (end < 0) { fail('CDATA 未闭合'); return; }
        i = end + 3;
        continue;
      }
      if (xml.startsWith('<?', lt)) {
        final end = xml.indexOf('?>', lt + 2);
        if (end < 0) { fail('处理指令未闭合'); return; }
        i = end + 2;
        continue;
      }
      if (xml.startsWith('<!', lt)) {
        final end = xml.indexOf('>', lt + 2);
        if (end < 0) { fail('声明未闭合'); return; }
        i = end + 1;
        continue;
      }
      // Find the closing '>' respecting quoted attribute values.
      var j = lt + 1;
      String? quote;
      while (j < xml.length) {
        final c = xml[j];
        if (quote != null) {
          if (c == quote) quote = null;
        } else if (c == '"' || c == "'") {
          quote = c;
        } else if (c == '>') {
          break;
        } else if (c == '<') {
          fail('标签内出现 <');
          return;
        }
        j++;
      }
      if (j >= xml.length) { fail('标签未闭合'); return; }
      final inner = xml.substring(lt + 1, j).trim();
      i = j + 1;
      if (inner.startsWith('/')) {
        final name = inner.substring(1).trim();
        if (stack.isEmpty || stack.removeLast() != name) {
          fail('结束标签不匹配: </$name>');
          return;
        }
        continue;
      }
      final selfClosing = inner.endsWith('/');
      final body =
          selfClosing ? inner.substring(0, inner.length - 1).trim() : inner;
      final nameMatch =
          RegExp(r'^[A-Za-z_][A-Za-z0-9_.:-]*').firstMatch(body);
      if (nameMatch == null) { fail('标签名不合法: <$inner>'); return; }
      final name = nameMatch.group(0)!;
      final attrs = body.substring(name.length);
      if (!_validAttributes(attrs)) {
        fail('属性不合法: <$name$attrs>');
        return;
      }
      if (stack.isEmpty) roots++;
      if (!selfClosing) stack.add(name);
    }
    if (stack.isNotEmpty) { fail('标签未闭合: <${stack.last}>'); return; }
    if (roots != 1) fail('根元素数量为 $roots');
  }

  static bool _validEntities(String text) {
    var i = 0;
    while (true) {
      i = text.indexOf('&', i);
      if (i < 0) return true;
      final semi = text.indexOf(';', i);
      if (semi < 0 || semi - i > 12) return false;
      final entity = text.substring(i + 1, semi);
      if (!RegExp(r'^(amp|lt|gt|quot|apos|#[0-9]+|#x[0-9A-Fa-f]+)$')
          .hasMatch(entity)) {
        return false;
      }
      i = semi + 1;
    }
  }

  static bool _validAttributes(String attrs) {
    var rest = attrs.trim();
    final attrRe = RegExp(
        r'''^([A-Za-z_][A-Za-z0-9_.:-]*)\s*=\s*("[^"<]*"|'[^'<]*')\s*''');
    while (rest.isNotEmpty) {
      final m = attrRe.firstMatch(rest);
      if (m == null) return false;
      if (!_validEntities(m.group(2)!)) return false;
      rest = rest.substring(m.end).trim();
    }
    return true;
  }

  /// ZIP local file header of the first entry: compression method at
  /// offset 8 (0 = stored). Avoids depending on archive internals.
  static bool _firstEntryStored(Uint8List b) {
    if (b.length < 30) return false;
    if (b[0] != 0x50 || b[1] != 0x4B || b[2] != 0x03 || b[3] != 0x04) {
      return false;
    }
    final method = b[8] | (b[9] << 8);
    return method == 0;
  }
}
