import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/service/download_notification.dart';
import 'package:anx_reader/service/import_format.dart';
import 'package:anx_reader/service/convert_to_epub/txt/convert_from_txt.dart';
import 'package:anx_reader/service/orphan_files.dart';
import 'package:anx_reader/service/reading_progress_backup.dart';
import 'package:anx_reader/service/book_batch.dart';
import 'package:anx_reader/models/book.dart';
import 'package:archive/archive.dart';
import 'package:charset/charset.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('download state machine', () {
    test('legal flow', () {
      expect(
          DownloadTaskStatus.queued
              .canTransitionTo(DownloadTaskStatus.preparing),
          isTrue);
      expect(
          DownloadTaskStatus.downloading
              .canTransitionTo(DownloadTaskStatus.building),
          isTrue);
      expect(
          DownloadTaskStatus.importing
              .canTransitionTo(DownloadTaskStatus.completed),
          isTrue);
    });
    test('illegal jumps rejected', () {
      expect(
          DownloadTaskStatus.queued
              .canTransitionTo(DownloadTaskStatus.completed),
          isFalse);
      expect(
          DownloadTaskStatus.completed
              .canTransitionTo(DownloadTaskStatus.downloading),
          isFalse);
    });
    test('db round trip', () {
      for (final s in DownloadTaskStatus.values) {
        expect(DownloadTaskStatus.fromDb(s.dbValue), s);
      }
    });
  });

  group('epub validator', () {
    test('builder output passes', () {
      final bytes = EpubBuilder.build(
        name: '测试书',
        author: '作者',
        sourceUrl: 'https://example.com',
        bookUrl: 'https://example.com/book/1',
        chapters: const [
          DownloadedChapter(title: '第一章', content: '这是正文内容，足够长的一段文字用于校验。'),
          DownloadedChapter(title: '第二章', content: '第二章的正文内容，同样足够长用于校验。'),
        ],
      );
      final result = EpubValidator.validate(bytes, expectedChapters: 2);
      expect(result.errors, isEmpty, reason: result.message);
      expect(result.ok, isTrue);
      expect(result.chapterCount, 2);
    });
    test('garbage rejected', () {
      final result = EpubValidator.validate(
          EpubBuilder.build(
            name: 'x',
            sourceUrl: 's',
            bookUrl: 'b',
            chapters: const [],
          ),
          expectedChapters: 1);
      expect(result.ok, isFalse);
    });
  });

  group('chapter content normalizer', () {
    test('strips script/iframe/ads/handlers, keeps text and images', () {
      final n = ChapterContentNormalizer.normalize(
        '<div class="ad-banner">广告</div><script>alert(1)</script>'
        '<iframe src="https://evil.example"></iframe>'
        '<p onclick="x()">正文一段</p>'
        '<p><img src="/img/1.jpg" onerror="x()"></p>',
        baseUrl: 'https://example.com/book/ch1.html',
      );
      expect(n.xhtmlBody, isNot(contains('script')));
      expect(n.xhtmlBody, isNot(contains('iframe')));
      expect(n.xhtmlBody, isNot(contains('广告')));
      expect(n.xhtmlBody, isNot(contains('onclick')));
      expect(n.plainText, contains('正文一段'));
      expect(n.imageUrls, ['https://example.com/img/1.jpg']);
    });
    test('cache text keeps image markers in order', () {
      final t = ChapterContentNormalizer.toCacheText(
        '<p>第一段</p><img data-src="a.png"><p>第二段</p>',
        baseUrl: 'https://example.com/b/',
      );
      expect(t, contains('第一段'));
      expect(t, contains('[[wanx-img:https://example.com/b/a.png]]'));
      expect(t.indexOf('第一段') < t.indexOf('wanx-img'), isTrue);
    });
    test('epub embeds downloaded images, drops remote refs', () {
      final png = Uint8List.fromList(
          [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4]);
      final bytes = EpubBuilder.build(
        name: '图册',
        sourceUrl: 'https://example.com',
        bookUrl: 'https://example.com/book/2',
        chapters: const [
          DownloadedChapter(
              title: '第一章',
              content:
                  '正文内容足够长用于校验通过。\n[[wanx-img:https://example.com/1.png]]\n[[wanx-img:https://example.com/missing.png]]'),
        ],
        images: [
          EpubImage(
              sourceUrl: 'https://example.com/1.png', bytes: png, ext: 'png'),
        ],
      );
      final result = EpubValidator.validate(bytes, expectedChapters: 1);
      expect(result.ok, isTrue, reason: result.message);
    });
  });

  group('import format detection', () {
    test('epub zip magic matches extension', () {
      final r = classifyImport(
          'book.epub', Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 1, 2]));
      expect(r.format, ImportBookFormat.epub);
      expect(r.supported, isTrue);
      expect(r.warning, isNull);
    });
    test('pdf content with epub extension warns', () {
      final r = classifyImport(
          'book.epub', Uint8List.fromList('%PDF-1.7'.codeUnits));
      expect(r.supported, isTrue);
      expect(r.warning, contains('PDF'));
    });
    test('unsupported extension explained', () {
      final r = classifyImport('book.docx', Uint8List.fromList([0x50, 0x4B]));
      expect(r.supported, isFalse);
      expect(r.warning, contains('不支持'));
    });
    test('mobi magic at offset 60, azw3 counts as matching', () {
      final head = Uint8List(128);
      head.setRange(60, 68, 'BOOKMOBI'.codeUnits);
      expect(detectFormatFromHead(head), ImportBookFormat.mobi);
      expect(classifyImport('book.azw3', head).warning, isNull);
    });
    test('fb2 xml detected, txt plain accepted', () {
      final fb2 = Uint8List.fromList(
          '<?xml version="1.0"?><FictionBook></FictionBook>'.codeUnits);
      expect(detectFormatFromHead(fb2), ImportBookFormat.fb2);
      final txt = classifyImport(
          'novel.txt', Uint8List.fromList('第一章 开始'.codeUnits));
      expect(txt.format, ImportBookFormat.txt);
      expect(txt.warning, isNull);
    });
    test('corrupt epub (no zip magic) warns', () {
      final r = classifyImport(
          'book.epub', Uint8List.fromList('not a zip at all'.codeUnits));
      expect(r.warning, contains('损坏'));
    });
  });

  group('download notification text', () {
    test('progress with failures', () {
      expect(
        DownloadNotification.progressText(
            done: 30, total: 100, failed: 2, statusLabel: '下载中'),
        '下载中 30/100 章（30%） · 2 章失败',
      );
    });
    test('zero total does not divide by zero', () {
      expect(
        DownloadNotification.progressText(
            done: 0, total: 0, failed: 0, statusLabel: '准备中'),
        contains('0%'),
      );
    });
  });

  group('chapter status db round trip', () {
    test('all values', () {
      for (final s in DownloadChapterStatus.values) {
        expect(DownloadChapterStatus.fromDb(s.name), s);
      }
    });
  });

  group('txt decode and chapter split', () {
    test('utf8 bom and plain utf8', () {
      expect(decodeTxtBytes([0xEF, 0xBB, 0xBF, ...utf8.encode('第一章')]),
          '第一章');
      expect(decodeTxtBytes(utf8.encode('正文内容')), '正文内容');
    });
    test('gbk chinese not misread as latin1', () {
      final text = '第一章 少年出山，他走进了江湖，从此风云再起。' * 20;
      expect(decodeTxtBytes(gbk.encode(text)), text);
    });
    test('utf16 bom', () {
      expect(decodeTxtBytes(utf16.encode('第二章 正文')), contains('第二章'));
    });
    test('extra headings: prologue, hui, extra', () {
      final sections = splitTxtChapters(
        filename: 'book',
        content: '序章\n引子正文\n第一回 出山\n正文一\n第二回 入江湖\n正文二\n番外\n番外正文',
      );
      expect(sections.map((e) => e.title),
          containsAll(['序章', '第一回 出山', '第二回 入江湖', '番外']));
    });
    test('no headings falls back without losing text', () {
      final sections =
          splitTxtChapters(filename: 'book', content: '只有正文没有标题。');
      expect(sections.single.content, contains('只有正文'));
    });
  });

  group('download retry policy', () {
    test('attempts by error class', () {
      expect(maxDownloadAttempts('network_timeout'), 4);
      expect(maxDownloadAttempts('http_server_error'), 3);
      expect(maxDownloadAttempts('source_rule_error'), 1);
      expect(maxDownloadAttempts('login_required'), 1);
      expect(classifyDownloadError('HTTP 503'), 'http_server_error');
      expect(classifyDownloadError('需要登录'), 'login_required');
    });
    test('backoff grows and jitter bounded', () {
      expect(downloadRetryDelay('network_timeout', 1),
          const Duration(seconds: 1));
      expect(downloadRetryDelay('network_timeout', 2),
          const Duration(seconds: 2));
      final withJitter =
          downloadRetryDelay('network_timeout', 1, jitter: 0.5);
      expect(withJitter.inMilliseconds, inInclusiveRange(1000, 1250));
      expect(downloadRetryDelay('empty_content', 1), Duration.zero);
    });
  });

  group('orphan scan', () {
    test('only old unreferenced known dirs', () async {
      final root = await Directory.systemTemp.createTemp('orphan_test');
      addTearDown(() => root.delete(recursive: true));
      final old = DateTime.now().subtract(const Duration(days: 2));
      Future<File> make(String rel, {bool aged = true}) async {
        final f = File('${root.path}/$rel');
        await f.parent.create(recursive: true);
        await f.writeAsString('x' * 10);
        if (aged) await f.setLastModified(old);
        return f;
      }

      final keep = await make('file/keep.epub');
      await make('file/orphan.epub');
      await make('file/recent.epub', aged: false);
      await make('downloads/known/chapters/000001.txt');
      await make('downloads/gone/chapters/000001.txt');
      await make('book.partial.epub');
      await make('random.bin');
      final scanner = OrphanFileScanner(
        documentsPath: root.path,
        referencedPaths: {keep.absolute.path},
        knownDownloadTaskIds: {'known'},
      );
      final report = await scanner.scan();
      final paths = report.orphans.map((o) => o.path).join('|');
      expect(paths, contains('orphan.epub'));
      expect(paths, contains('downloads/gone'));
      expect(paths, contains('book.partial.epub'));
      expect(paths, isNot(contains('keep.epub')));
      expect(paths, isNot(contains('recent.epub')));
      expect(paths, isNot(contains('downloads/known')));
      expect(paths, isNot(contains('random.bin')));
      expect(await scanner.cleanup(report), report.count);
      expect(await keep.exists(), isTrue);
    });
  });
  group('download complete text', () {
    test('complete / partial / failed wording', () {
      expect(DownloadNotification.completeText(total: 10, failed: 0),
          contains('全部 10 章'));
      expect(DownloadNotification.completeText(total: 10, failed: 2),
          contains('2 章下载失败'));
      expect(
          DownloadNotification.completeText(
              total: 10, failed: 0, error: '断网'),
          contains('下载失败'));
    });
  });

  group('reading progress backup validation', () {
    test('valid rows pass, corrupt rows rejected', () {
      final ok = validateReadingProgressRows([
        {'id': 1, 'last_read_position': 'epubcfi(/6/4)', 'reading_percentage': 0.5},
        {'id': 2, 'last_read_position': null, 'reading_percentage': 0},
      ], normalize: false);
      expect(ok.ok, isTrue);
      final bad = validateReadingProgressRows([
        {'id': 3, 'last_read_position': 42, 'reading_percentage': 'x'},
      ], normalize: true);
      expect(bad.ok, isFalse);
      expect(bad.issues.length, 2);
    });
    test('normalize repairs null and out-of-range', () {
      final r = validateReadingProgressRows([
        {'id': 1, 'last_read_position': null, 'reading_percentage': null},
        {'id': 2, 'last_read_position': null, 'reading_percentage': 1.7},
        {'id': 3, 'last_read_position': null, 'reading_percentage': -0.2},
      ], normalize: true);
      expect(r.ok, isTrue);
      expect(r.repairs, {1: 0.0, 2: 1.0, 3: 0.0});
      final strict = validateReadingProgressRows([
        {'id': 2, 'last_read_position': null, 'reading_percentage': 1.7},
      ], normalize: false);
      expect(strict.ok, isFalse);
    });
  });

  group('batch export', () {
    test('entry name sanitized, missing files reported', () async {
      final dir = await Directory.systemTemp.createTemp('wanx_batch_');
      addTearDown(() => dir.delete(recursive: true));
      Book makeBook(int id, String title, String filePath) => Book(
            id: id,
            title: title,
            coverPath: '',
            filePath: filePath,
            lastReadPosition: '',
            readingPercentage: 0,
            author: '作者',
            isDeleted: false,
            rating: 0,
            createTime: DateTime.now(),
            updateTime: DateTime.now(),
          );
      final present = File('${dir.path}/a.epub');
      await present.writeAsString('epub-bytes');
      final books = [
        makeBook(1, '书/名', present.path),
        makeBook(2, '缺失书', '${dir.path}/nope.epub'),
      ];
      expect(batchExportEntryName(books.first), '书_名 - 作者.epub');
      final result =
          await exportBooksToZip(books, '${dir.path}/out.zip');
      expect(result.exported, 1);
      expect(result.missingTitles, ['缺失书']);
      expect(await result.file.length(), greaterThan(0));
    });
  });

  group('download import decision (P0)', () {
    test('all chapters failed never imports', () {
      expect(
          evaluateDownloadImport(
              succeededChapters: 0,
              failedChapters: 10,
              userConfirmedPartial: true),
          DownloadImportDecision.allFailed);
      expect(
          evaluateDownloadImport(
              succeededChapters: 0,
              failedChapters: 0,
              userConfirmedPartial: false),
          DownloadImportDecision.allFailed);
    });
    test('partial needs user confirmation field', () {
      expect(
          evaluateDownloadImport(
              succeededChapters: 8,
              failedChapters: 2,
              userConfirmedPartial: false),
          DownloadImportDecision.needsPartialConfirmation);
      expect(
          evaluateDownloadImport(
              succeededChapters: 8,
              failedChapters: 2,
              userConfirmedPartial: true),
          DownloadImportDecision.importPartial);
      expect(
          evaluateDownloadImport(
              succeededChapters: 8,
              failedChapters: 0,
              userConfirmedPartial: false),
          DownloadImportDecision.importComplete);
    });
    test('building/validating can pause at a safe point', () {
      expect(
          DownloadTaskStatus.building
              .canTransitionTo(DownloadTaskStatus.paused),
          isTrue);
      expect(
          DownloadTaskStatus.importing
              .canTransitionTo(DownloadTaskStatus.waitingRetry),
          isTrue);
    });
  });

  group('epub P0 metadata/css/language/control chars', () {
    Uint8List buildBook({String language = 'zh-CN'}) => EpubBuilder.build(
          name: '书\x00名\x07',
          author: '作\x1b者',
          intro: '简介\x0b内容',
          sourceUrl: 'https://example.com',
          bookUrl: 'https://example.com/book/9',
          language: language,
          modifiedAt: DateTime.utc(2026, 12, 26, 5, 0, 0),
          chapters: const [
            DownloadedChapter(
                title: '第一\x02章', content: '正文\x00内容足够长，用于校验通过。\t保留制表符。'),
          ],
        );

    Map<String, String> unzipText(Uint8List bytes) {
      final archive = ZipDecoder().decodeBytes(bytes);
      return {
        for (final f in archive.files)
          if (f.isFile)
            f.name: utf8.decode(f.content as List<int>, allowMalformed: true),
      };
    }

    test('dcterms:modified, css, language present; controls stripped', () {
      final bytes = buildBook();
      final files = unzipText(bytes);
      final opf = files['OEBPS/content.opf']!;
      expect(opf, contains('property="dcterms:modified"'));
      expect(opf, contains('2026-12-26T05:00:00Z'));
      expect(opf, contains('<dc:language>zh-CN</dc:language>'));
      expect(opf, contains('href="style.css"'));
      expect(files['OEBPS/style.css'], contains('line-height'));
      final chapter = files['OEBPS/chapter_0001.xhtml']!;
      expect(chapter, contains('href="style.css"'));
      expect(chapter, contains('xml:lang="zh-CN"'));
      for (final text in files.values) {
        expect(stripXmlInvalidChars(text), text);
      }
      final result = EpubValidator.validate(bytes, expectedChapters: 1);
      expect(result.ok, isTrue, reason: result.message);
    });

    test('invalid language falls back, valid language kept', () {
      expect(unzipText(buildBook(language: 'en-US'))['OEBPS/content.opf'],
          contains('<dc:language>en-US</dc:language>'));
      expect(
          unzipText(buildBook(language: 'not a lang!'))['OEBPS/content.opf'],
          contains('<dc:language>zh-CN</dc:language>'));
    });

    test('stripXmlInvalidChars keeps normal text and emoji', () {
      expect(stripXmlInvalidChars('中文😀\t\n'), '中文😀\t\n');
      expect(stripXmlInvalidChars('a\x00b\x7fc\ufffed'), 'ab\x7fcd');
    });

    test('validator rejects image whose bytes do not match its type', () {
      final notPng = Uint8List.fromList(
          [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
      final bytes = EpubBuilder.build(
        name: '图册',
        sourceUrl: 'https://example.com',
        bookUrl: 'https://example.com/book/10',
        chapters: const [
          DownloadedChapter(
              title: '第一章',
              content:
                  '正文内容足够长用于校验。\n[[wanx-img:https://example.com/1.png]]'),
        ],
        images: [
          EpubImage(
              sourceUrl: 'https://example.com/1.png',
              bytes: notPng,
              ext: 'png'),
        ],
      );
      final result = EpubValidator.validate(bytes, expectedChapters: 1);
      expect(result.ok, isFalse);
      expect(result.message, contains('图片内容与声明类型不符'));
    });

    test('validator rejects broken XML and remote images', () {
      final good = buildBook();
      final decoded = ZipDecoder().decodeBytes(good);
      final archive = Archive();
      for (final f in decoded.files) {
        if (!f.isFile) continue;
        var content = f.content as List<int>;
        if (f.name == 'OEBPS/chapter_0001.xhtml') {
          content = utf8.encode('<?xml version="1.0" encoding="utf-8"?>'
              '<html xmlns="http://www.w3.org/1999/xhtml"><head>'
              '<title>x</title></head><body><p>正文足够长用于校验通过啊'
              '<img src="https://evil.example/x.png"/></body></html>');
        }
        final file = ArchiveFile(f.name, content.length, content);
        if (f.name == 'mimetype') file.compress = false;
        archive.addFile(file);
      }
      final bytes = Uint8List.fromList(ZipEncoder().encode(archive)!);
      final result = EpubValidator.validate(bytes, expectedChapters: 1);
      expect(result.ok, isFalse);
      expect(result.message, contains('XML 不合法'));
      expect(result.message, contains('远程资源'));
    });
  });
}
