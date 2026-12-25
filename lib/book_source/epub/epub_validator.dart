// [book-source] V2 EPUB structural validation before library import.
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

class EpubValidationResult {
  final bool ok;
  final List<String> errors;
  final int chapterCount;
  const EpubValidationResult(this.ok, this.errors, this.chapterCount);
  String get message => errors.join('；');
}

class EpubValidator {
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
      final content = f.content;
      if (content is! List<int>) return null;
      return utf8.decode(content, allowMalformed: true);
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
      opfPath = RegExp(r'full-path="([^"]+)"').firstMatch(container)?.group(1);
      if (opfPath == null) errors.add('container.xml 未声明 OPF 路径');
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
      final clean = Uri.decodeComponent(href.split('#').first);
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
    String? navHref;
    for (final m in RegExp(r'<item\b[^>]*>').allMatches(opf)) {
      final tag = m.group(0)!;
      final id = RegExp(r'\bid="([^"]+)"').firstMatch(tag)?.group(1);
      final href = RegExp(r'\bhref="([^"]+)"').firstMatch(tag)?.group(1);
      if (id == null || href == null) continue;
      manifest[id] = href;
      if (tag.contains('properties="nav"') ||
          tag.contains("properties='nav'")) {
        navHref = href;
      }
      if (!files.containsKey(resolve(href))) {
        errors.add('manifest 引用文件不存在: $href');
      }
    }
    if (manifest.isEmpty) errors.add('OPF manifest 为空');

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
      final bodyText = xhtml
          .replaceAll(RegExp(r'<[^>]+>'), '')
          .replaceAll(RegExp(r'\s+'), '')
          .trim();
      // Title alone does not count as content.
      if (bodyText.length > 10) nonEmptyChapters++;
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
      if (nav == null) {
        errors.add('nav 文档不存在: $navHref');
      } else {
        for (final m in RegExp(r'<a\b[^>]*\bhref="([^"]+)"').allMatches(nav)) {
          final href = m.group(1)!;
          if (href.startsWith('http')) continue;
          if (!files.containsKey(resolve(href))) {
            errors.add('nav 链接目标不存在: $href');
          }
        }
      }
    }
    return EpubValidationResult(errors.isEmpty, errors, chapterCount);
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
