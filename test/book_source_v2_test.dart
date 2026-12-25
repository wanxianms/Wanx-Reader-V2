import 'package:anx_reader/book_source/book_source.dart';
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
}
