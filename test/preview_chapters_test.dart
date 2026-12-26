import 'package:anx_reader/book_source/models/source_book.dart';
import 'package:anx_reader/page/book_source/preview_reader_page.dart';
import 'package:flutter_test/flutter_test.dart';

SourceChapter chapter(int i, {bool isVolume = false}) => SourceChapter(
      title: isVolume ? '第$i卷' : '第$i章',
      url: 'https://example.com/$i',
      isVolume: isVolume,
    );

void main() {
  group('previewChapterIndexes', () {
    test('first ten chapters of a long toc', () {
      final chapters = [for (var i = 1; i <= 30; i++) chapter(i)];
      expect(previewChapterIndexes(chapters),
          [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]);
    });

    test('volume rows do not consume a preview slot', () {
      final chapters = [
        chapter(1, isVolume: true),
        for (var i = 1; i <= 12; i++) chapter(i),
      ];
      expect(previewChapterIndexes(chapters),
          [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]);
    });

    test('short toc previews everything, empty toc nothing', () {
      expect(previewChapterIndexes([chapter(1), chapter(2)]), [0, 1]);
      expect(previewChapterIndexes(const []), isEmpty);
      expect(previewChapterIndexes([chapter(1, isVolume: true)]), isEmpty);
    });
  });
}
