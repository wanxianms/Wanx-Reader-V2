import 'package:anx_reader/book_source/models/download_task.dart';
import 'package:flutter_test/flutter_test.dart';

DownloadTaskRecord task(
  String id, {
  String sourceUrl = 'https://example.com/',
  String bookUrl = 'https://example.com/book/1/',
  DownloadTaskStatus status = DownloadTaskStatus.completed,
  int updatedAt = 1,
  String? finalBookId,
}) =>
    DownloadTaskRecord(
      id: id,
      taskKey: 'key-$id',
      sourceUrl: sourceUrl,
      bookUrl: bookUrl,
      bookName: '同一本书',
      status: status,
      totalChapters: 413,
      completedChapters: 413,
      updatedAt: updatedAt,
      finalBookId: finalBookId,
    );

void main() {
  group('download task dedupe', () {
    test('url variants of the same book collapse to one', () {
      final records = dedupeDownloadTasks([
        task('a', updatedAt: 1),
        task('b', bookUrl: 'https://EXAMPLE.com/book/1#toc', updatedAt: 2),
        task('c',
            sourceUrl: 'https://example.com',
            bookUrl: 'https://example.com:443/book/1',
            updatedAt: 3),
      ]);
      expect(records, hasLength(1));
      expect(records.single.id, 'c');
    });

    test('same library book collapses even with different urls', () {
      final records = dedupeDownloadTasks([
        task('a', finalBookId: '42'),
        task('b',
            bookUrl: 'https://example.com/book/1?from=search',
            finalBookId: '42',
            updatedAt: 2),
      ]);
      expect(records, hasLength(1));
    });

    test('different books are kept and completed wins over failed', () {
      final records = dedupeDownloadTasks([
        task('a', status: DownloadTaskStatus.failed, updatedAt: 9),
        task('b', updatedAt: 1),
        task('c', bookUrl: 'https://example.com/book/2'),
      ]);
      expect(records, hasLength(2));
      expect(records.first.id, 'b');
    });

    test('task key is stable across url variants', () {
      expect(
        downloadTaskKey('https://example.com/', 'https://example.com/book/1/'),
        downloadTaskKey('https://example.com', 'https://EXAMPLE.com/book/1'),
      );
    });
  });
}
