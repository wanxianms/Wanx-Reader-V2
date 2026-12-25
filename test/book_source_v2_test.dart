import 'dart:typed_data';
import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/service/download_notification.dart';
import 'package:anx_reader/service/import_format.dart';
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
}
