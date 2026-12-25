import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/models/chapter_split_presets.dart';
import 'package:anx_reader/service/convert_to_epub/create_epub.dart';
import 'package:anx_reader/service/convert_to_epub/section.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:charset/charset.dart';
import 'package:path/path.dart' as path;

/// Decode TXT bytes with BOM first, then scored candidates.
/// Strict UTF-8 wins when valid; otherwise GBK is preferred for
/// Chinese novels, with UTF-16/32 and Latin-1 as fallbacks. Scoring
/// penalizes replacement/control chars and rewards CJK/common text,
/// so a GBK file mis-decoded as Latin-1 does not win by "succeeding".
String decodeTxtBytes(List<int> bytes) {
  if (bytes.isEmpty) return '';
  // BOMs are authoritative.
  if (bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF) {
    return utf8.decode(bytes.sublist(3), allowMalformed: true);
  }
  if (bytes.length >= 4 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xFE &&
      bytes[2] == 0 &&
      bytes[3] == 0) {
    return utf32.decode(bytes);
  }
  if (bytes.length >= 4 &&
      bytes[0] == 0 &&
      bytes[1] == 0 &&
      bytes[2] == 0xFE &&
      bytes[3] == 0xFF) {
    return utf32.decode(bytes);
  }
  if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
    return utf16.decode(bytes);
  }
  if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
    return utf16.decode(bytes);
  }
  // Heuristic UTF-16 without BOM: NULs concentrated on one parity.
  if (bytes.length >= 100) {
    var evenNul = 0;
    var oddNul = 0;
    final sample = bytes.length < 2000 ? bytes.length : 2000;
    for (var i = 0; i < sample; i++) {
      if (bytes[i] == 0) {
        if (i.isEven) {
          evenNul++;
        } else {
          oddNul++;
        }
      }
    }
    if (oddNul > sample ~/ 10 && evenNul == 0) return utf16.decode(bytes);
    if (evenNul > sample ~/ 10 && oddNul == 0) return utf16.decode(bytes);
  }

  double score(String text) {
    if (text.isEmpty) return -1e9;
    var value = 0.0;
    final sample = text.length > 4000 ? text.substring(0, 4000) : text;
    for (final unit in sample.codeUnits) {
      if (unit == 0xFFFD) {
        value -= 20;
      } else if (unit < 0x20 && unit != 0x0A && unit != 0x0D && unit != 0x09) {
        value -= 10;
      } else if (unit >= 0x4E00 && unit <= 0x9FFF) {
        value += 3;
      } else if (unit >= 0x3000 && unit <= 0x30FF) {
        value += 1;
      } else if (unit < 0x80) {
        value += 0.2;
      } else if (unit >= 0xC0 && unit <= 0xFF) {
        value -= 2;
      }
    }
    return value / sample.length;
  }

  final candidates = <String, String Function(List<int>)>{
    'utf8': (b) => utf8.decode(b),
    'gbk': gbk.decode,
    'utf16': utf16.decode,
    'latin1': latin1.decode,
  };
  String? best;
  var bestScore = -1e18;
  for (final entry in candidates.entries) {
    try {
      final text = entry.value(bytes);
      // Valid strict UTF-8 with any CJK/ASCII structure is decisive;
      // GBK bytes almost never form long valid UTF-8.
      final value = score(text) + (entry.key == 'utf8' ? 0.5 : 0);
      AnxLog.info('Convert: TXT encoding candidate ${entry.key} '
          'score ${value.toStringAsFixed(3)}');
      if (value > bestScore) {
        bestScore = value;
        best = text;
      }
    } catch (_) {
      AnxLog.info('Convert: TXT encoding ${entry.key} not applicable');
    }
  }
  if (best == null) {
    throw Exception('Convert: Failed to read file with any encoding');
  }
  return best.replaceAll('\uFEFF', '');
}

String readFileWithEncoding(File file) =>
    decodeTxtBytes(file.readAsBytesSync());

String _normalizeLineBreaks(String input) {
  return input.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
}

List<Section> _buildSectionsFromMatches({
  required String content,
  required List<RegExpMatch> matches,
  required String fallbackTitle,
}) {
  final sections = <Section>[];
  const singleLevel = 1;

  final firstMatch = matches.first;
  if (firstMatch.start > 0) {
    final intro = content.substring(0, firstMatch.start).trim();
    if (intro.isNotEmpty) {
      sections.add(Section('', intro, singleLevel));
    }
  }

  for (var i = 0; i < matches.length; i++) {
    final match = matches[i];
    final title = match.group(0)?.trim() ?? 'Chapter ${i + 1}';

    final startPos = match.end;
    final endPos =
        i < matches.length - 1 ? matches[i + 1].start : content.length;

    final rawBody = content.substring(startPos, endPos);
    final body = rawBody.trim();

    sections.add(Section(title, body, singleLevel));
  }

  if (sections.isEmpty) {
    sections.add(Section(fallbackTitle, content.trim(), singleLevel));
  }

  return sections;
}

List<Section> _fallbackChunking(String filename, String content) {
  final sections = <Section>[];
  const singleLevel = 1;
  if (content.length <= 20000) {
    sections.add(Section(filename, content.trim(), singleLevel));
    return sections;
  }

  var startIndex = 0;
  while (startIndex < content.length) {
    final endIndex = startIndex + 20000;
    if (endIndex >= content.length) {
      sections.add(Section('No.${sections.length + 1}',
          content.substring(startIndex).trim(), singleLevel));
      break;
    }

    final nextNewline = content.indexOf('\n', endIndex);
    final chapterEndIndex = nextNewline == -1 ? content.length : nextNewline;

    sections.add(Section('No.${sections.length + 1}',
        content.substring(startIndex, chapterEndIndex).trim(), singleLevel));
    startIndex = chapterEndIndex + 1;
  }

  return sections;
}


final RegExp _extraChapterPattern = RegExp(
  r'^\s*(?:'
  r'第[一二三四五六七八九十零〇百千万两\d]+[章节回卷部篇集](?:[ 　:：.\-—].*)?'
  r'|(?:序章|楔子|引子|前言|后记|尾声|番外(?:篇|章)?|终章)(?:[ 　:：.\-—].*)?'
  r'|chapter\s+\d+(?:[ 　:：.\-—].*)?'
  r'|(?:part|volume|book)\s+\d+(?:[ 　:：.\-—].*)?'
  r'|\d{1,4}[、.．][ 　]?\S.{0,40}'
  r')\s*$',
  multiLine: true,
  caseSensitive: false,
);

/// Split TXT into sections: configured rule first; if it finds too
/// few headings, a broader built-in pattern (序章/番外/第X回/数字标题
/// 等); finally fixed-size chunks so no text is ever lost.
List<Section> splitTxtChapters({
  required String filename,
  required String content,
  RegExp? pattern,
}) {
  final normalized = _normalizeLineBreaks(content);
  var matches =
      pattern == null ? <RegExpMatch>[] : pattern.allMatches(normalized).toList();
  // A single match in a long book usually means the rule is wrong.
  if (matches.isEmpty ||
      (matches.length < 2 && normalized.length > 20000)) {
    final extra = _extraChapterPattern.allMatches(normalized).toList();
    if (extra.length > matches.length) matches = extra;
  }
  if (matches.isEmpty) return _fallbackChunking(filename, normalized);
  return _buildSectionsFromMatches(
    content: normalized,
    matches: matches,
    fallbackTitle: filename,
  );
}

Future<File> convertFromTxt(File file) async {
  // Use path.basename to extract filename cross-platform (handles both / and \)
  var filename = path.basenameWithoutExtension(file.path);

  final titleString =
      RegExp(r'(?<=《)[^》]+').firstMatch(filename)?.group(0) ?? filename;
  final authorString =
      RegExp(r'(?<=作者：).*').firstMatch(filename)?.group(0) ?? 'Unknown';

  AnxLog.info('convert from txt. title: $titleString, author: $authorString');

  // read file
  String content = readFileWithEncoding(file);
  content = _normalizeLineBreaks(content);

  // content = content.replaceAll(RegExp(r'(\n*|^)(\s|　)+'), '\n');

  AnxLog.info('convert from txt. content: ${content.length}');

  final rule = Prefs().activeChapterSplitRule;
  RegExp patternStr;
  try {
    patternStr = rule.buildRegExp();
  } catch (error) {
    AnxLog.warning(
        'Convert: Invalid chapter split rule ${rule.name}, using default. $error');
    patternStr = getDefaultChapterSplitRule().buildRegExp();
  }

  final sections =
      splitTxtChapters(filename: filename, content: content, pattern: patternStr);
  AnxLog.info('Convert: Created ${sections.length} sections');
  AnxLog.info('Convert: Starting EPUB creation...');
  try {
    final epubFile = await createEpub(titleString, authorString, sections);
    AnxLog.info('Convert: EPUB created successfully at ${epubFile.path}');
    return epubFile;
  } catch (e) {
    AnxLog.severe('Convert: Failed to create EPUB: $e');
    rethrow;
  }
}
