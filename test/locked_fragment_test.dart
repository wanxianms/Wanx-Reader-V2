import 'package:anx_reader/book_source/models/download_task.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('isLockedChapterFragment', () {
    test('detects the source not-logged-in notice', () {
      expect(
        isLockedChapterFragment(
            '正文片段\n\n【未登录：网页端第10章以后只返回片段。'
            '请在书源「登录」界面点「网页登录」登录自己的账号，'
            '然后刷新本章。】'),
        isTrue,
      );
    });

    test('detects a surviving raw lock flag', () {
      expect(isLockedChapterFragment('{"isChapterLock":true}'), isTrue);
      expect(isLockedChapterFragment('{"isChapterLock":"true"}'), isTrue);
    });

    test('full chapter text is not a fragment', () {
      expect(isLockedChapterFragment('他推开门，走了进去。'), isFalse);
      expect(isLockedChapterFragment('{"isChapterLock":false}'), isFalse);
    });
  });

  test('locked fragment classifies as login_required, no auto-retry', () {
    final code = classifyDownloadError(
        StateError('正文仍是未登录片段，请重新登录该书源后重试'));
    expect(code, 'login_required');
    expect(maxDownloadAttempts(code), 1);
  });
}
