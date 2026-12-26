import 'dart:convert';

import 'package:anx_reader/book_source/network/source_http.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('readerFullItemId', () {
    test('extracts the chapter id from a reader URL', () {
      expect(
          SourceHttp.readerFullItemId(
              'https://fanqienovel.com/reader/7426126395027243544'),
          '7426126395027243544');
    });

    test('non-reader URLs have no item id', () {
      expect(
          SourceHttp.readerFullItemId('https://example.com/book/123'),
          isNull);
      expect(SourceHttp.readerFullItemId('not a url'), isNull);
    });
  });

  group('isLockedChapterData', () {
    test('lock flag with trial-length text is locked', () {
      expect(
          SourceHttp.isLockedChapterData({
            'isChapterLock': true,
            'content': '<p>${'字' * 200}</p>',
            'chapterWordNumber': 3000,
          }),
          isTrue);
    });

    test('lock flag with full-length text is not locked', () {
      expect(
          SourceHttp.isLockedChapterData({
            'isChapterLock': true,
            'content': '<p>${'字' * 2900}</p>',
            'chapterWordNumber': 3000,
          }),
          isFalse);
    });

    test('no lock flag is never locked', () {
      expect(
          SourceHttp.isLockedChapterData({
            'isChapterLock': false,
            'content': '<p>短</p>',
            'chapterWordNumber': 3000,
          }),
          isFalse);
    });
  });

  group('readerFullBodyFromJson', () {
    test('synthesises an SSR-shaped body the content rule can parse', () {
      final body = SourceHttp.readerFullBodyFromJson(jsonEncode({
        'code': 0,
        'data': {
          'chapterData': {
            'itemId': '123',
            'isChapterLock': true,
            'chapterWordNumber': 10,
            'content': '<p>${'正文' * 20}</p>',
          },
        },
      }));
      expect(body, isNotNull);
      // Same extraction shape the source content rule uses.
      final m = RegExp(
              r'__INITIAL_STATE__\s*=\s*(\{[\s\S]*?\});\s*\}\s*\)\s*\(\s*\)')
          .firstMatch(body!);
      expect(m, isNotNull);
      final state = jsonDecode(m!.group(1)!) as Map;
      final chapterData =
          (state['reader'] as Map)['chapterData'] as Map;
      expect(chapterData['content'], contains('正文'));
      // Full-length text clears the lock flag so no
      // not-logged-in notice is appended downstream.
      expect(chapterData['isChapterLock'], isFalse);
    });

    test('error / empty responses yield null', () {
      expect(SourceHttp.readerFullBodyFromJson('{"code":-1}'), isNull);
      expect(SourceHttp.readerFullBodyFromJson('not json'), isNull);
      expect(
          SourceHttp.readerFullBodyFromJson(
              '{"code":0,"data":{"chapterData":{"content":""}}}'),
          isNull);
    });
  });
}
