// V2 remaining-plan coverage: unified local import, error
// classification / Chinese storage, recovery policy, image
// failure visibility, download storage management, and pending
// notification actions.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/service/download_notification.dart';
import 'package:anx_reader/service/download_storage.dart';
import 'package:anx_reader/service/local_import_service.dart';
import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _epubBytes() => EpubBuilder.build(
      name: '测试书',
      author: '作者',
      sourceUrl: 'https://example.com',
      bookUrl: 'https://example.com/book/1',
      chapters: const [
        DownloadedChapter(title: '第一章', content: '这是正文内容，足够长的一段文字用于校验。'),
      ],
    );

void main() {
  group('error classification (403 / storage / Chinese)', () {
    test('403 anti-bot is not login_required', () {
      expect(
          classifyDownloadError('访问被拒绝（HTTP 403），可能触发反爬或需要验证'),
          'http_forbidden');
      expect(classifyDownloadError('HTTP 403 Forbidden'), 'http_forbidden');
    });
    test('401 / login still login_required', () {
      expect(classifyDownloadError('需要登录或登录已失效（HTTP 401）'),
          'login_required');
    });
    test('Chinese storage-full is storage_full', () {
      expect(classifyDownloadError('存储空间不足：可用 10 MB，预计需要 60 MB'),
          'storage_full');
      expect(classifyDownloadError('FileSystemException: No space left'),
          'storage_full');
    });
    test('captcha / rate limit / timeout Chinese', () {
      expect(classifyDownloadError('需要完成验证码'), 'captcha_required');
      expect(classifyDownloadError('HTTP 429 请求过于频繁'),
          'http_rate_limited');
      expect(classifyDownloadError('请求超时'), 'network_timeout');
    });
    test('stored message is Chinese with raw detail', () {
      final msg = chineseDownloadErrorMessage(
          'http_forbidden', 'Bad state: HTTP 403 Forbidden');
      expect(msg, contains('访问被拒绝'));
      expect(msg, contains('403'));
      expect(
          chineseDownloadErrorMessage('storage_full', '存储空间不足，请清理'),
          '存储空间不足，请清理');
    });
    test('old English rows display with Chinese label', () {
      expect(displayDownloadError('network_timeout', 'TimeoutException'),
          contains('网络超时'));
      expect(displayDownloadError(null, '全部章节下载失败'), '全部章节下载失败');
    });
  });

  group('recovery policy by error_code / empty / importing', () {
    DownloadRecoveryAction act({
      DownloadTaskStatus status = DownloadTaskStatus.waitingRetry,
      String? errorCode,
      int chapters = 10,
      int succeeded = 5,
      int failed = 0,
      int pending = 5,
      bool library = false,
    }) =>
        downloadRecoveryAction(
          status: status,
          errorCode: errorCode,
          chapterCount: chapters,
          succeededChapters: succeeded,
          failedChapters: failed,
          pendingChapters: pending,
          hasLibraryBook: library,
        );

    test('interrupted mid-download resumes', () {
      expect(act(status: DownloadTaskStatus.downloading),
          DownloadRecoveryAction.resume);
      expect(act(status: DownloadTaskStatus.building),
          DownloadRecoveryAction.resume);
    });
    test('retryable network waitingRetry resumes', () {
      expect(act(errorCode: 'network_timeout'),
          DownloadRecoveryAction.resume);
      expect(act(errorCode: 'http_server_error'),
          DownloadRecoveryAction.resume);
      expect(act(errorCode: null), DownloadRecoveryAction.resume);
    });
    test('user-action errors stay parked', () {
      for (final code in [
        'partial_confirmation_required',
        'all_chapters_failed',
        'login_required',
        'http_forbidden',
        'captcha_required',
        'storage_full',
        'source_deleted',
      ]) {
        expect(act(errorCode: code), DownloadRecoveryAction.waitForUser,
            reason: code);
      }
    });
    test('empty chapter snapshot fails clearly', () {
      expect(act(chapters: 0, succeeded: 0, pending: 0),
          DownloadRecoveryAction.failNoChapters);
    });
    test('all chapters failed does not auto-refetch', () {
      expect(act(succeeded: 0, failed: 10, pending: 0),
          DownloadRecoveryAction.waitForUser);
    });
    test('importing with library book settles idempotently', () {
      expect(
          act(status: DownloadTaskStatus.importing, library: true),
          DownloadRecoveryAction.settleImported);
      expect(act(status: DownloadTaskStatus.importing),
          DownloadRecoveryAction.resume);
    });
  });

  group('LocalImportService', () {
    test('extension handling is case-insensitive', () {
      expect(LocalImportService.extensionOf('/a/BOOK.TXT'), 'txt');
      expect(LocalImportService.isTxtPath('/a/Book.Txt'), isTrue);
      expect(LocalImportService.isEpubPath('/a/BOOK.EPUB'), isTrue);
    });

    test('streaming fingerprint + atomic copy', () async {
      final dir = await Directory.systemTemp.createTemp('wanx_import_');
      addTearDown(() => dir.delete(recursive: true));
      final src = File('${dir.path}/src.bin');
      final bytes = List<int>.generate(200000, (i) => i % 251);
      await src.writeAsBytes(bytes);
      final prints = await LocalImportService.fingerprint(src);
      expect(prints.md5, md5.convert(bytes).toString());
      expect(prints.sha256, sha256.convert(bytes).toString());
      final target = File('${dir.path}/sub/target.bin');
      final copied =
          await LocalImportService.streamCopyAtomic(src, target);
      expect(copied.sha256, prints.sha256);
      expect(await target.readAsBytes(), bytes);
      expect(await File('${target.path}.partial').exists(), isFalse);
    });

    test('uppercase EPUB imports, returns id, deletes source',
        () async {
      final dir = await Directory.systemTemp.createTemp('wanx_import_');
      addTearDown(() => dir.delete(recursive: true));
      final src = File('${dir.path}/BOOK.EPUB');
      await src.writeAsBytes(_epubBytes());
      String? seenPath;
      String? seenMd5;
      final result = await LocalImportService.importFile(
        src,
        deleteSourceOnSuccess: true,
        importMetadata: (file, md5) async {
          seenPath = file.path;
          seenMd5 = md5;
          await file.delete(); // saveBook publishes + deletes working
          return 42;
        },
      );
      expect(result.bookId, 42);
      expect(seenPath, endsWith('.epub'));
      expect(seenMd5, result.md5);
      expect(result.sha256.length, 64);
      expect(await src.exists(), isFalse);
    });

    test('corrupt EPUB rejected, source kept for retry', () async {
      final dir = await Directory.systemTemp.createTemp('wanx_import_');
      addTearDown(() => dir.delete(recursive: true));
      final src = File('${dir.path}/bad.epub');
      await src.writeAsString('not a zip at all, definitely not an epub');
      await expectLater(
        LocalImportService.importFile(src,
            deleteSourceOnSuccess: true,
            importMetadata: (file, md5) async => 1),
        throwsA(isA<StateError>()),
      );
      expect(await src.exists(), isTrue);
    });

    test('lenient EPUB validation accepts EPUB2-style package',
        () async {
      final dir = await Directory.systemTemp.createTemp('wanx_import_');
      addTearDown(() => dir.delete(recursive: true));
      final archive = Archive()
        ..addFile(ArchiveFile(
            'mimetype', 20, utf8.encode('application/epub+zip')))
        ..addFile(ArchiveFile(
            'META-INF/container.xml',
            0,
            utf8.encode('<?xml version="1.0"?>'
                '<container><rootfiles>'
                '<rootfile full-path="OEBPS/content.opf"/>'
                '</rootfiles></container>')))
        ..addFile(ArchiveFile(
            'OEBPS/content.opf',
            0,
            utf8.encode('<package><manifest>'
                '<item id="c1" href="c1.xhtml"/>'
                '</manifest><spine><itemref idref="c1"/></spine>'
                '</package>')))
        ..addFile(ArchiveFile(
            'OEBPS/c1.xhtml', 0, utf8.encode('<html><body>x</body></html>')));
      for (final f in archive.files) {
        f.size = (f.content as List<int>).length;
      }
      final file = File('${dir.path}/old.epub');
      await file.writeAsBytes(ZipEncoder().encode(archive)!);
      final result = EpubValidator.validateImportableFile(file.path);
      expect(result.ok, isTrue, reason: result.message);
      expect(result.chapterCount, 1);
    });
  });

  group('image failure visibility', () {
    test('missing image leaves placeholder in the book', () {
      final bytes = EpubBuilder.build(
        name: '图册',
        sourceUrl: 'https://example.com',
        bookUrl: 'https://example.com/book/2',
        chapters: const [
          DownloadedChapter(
              title: '第一章',
              content:
                  '正文内容足够长用于校验通过。\n[[wanx-img:https://example.com/missing.png]]'),
        ],
      );
      final archive = ZipDecoder().decodeBytes(bytes);
      final chapter = archive.files
          .firstWhere((f) => f.name.endsWith('chapter_0001.xhtml'));
      final text = utf8.decode(chapter.content as List<int>);
      expect(text, contains('图片下载失败'));
      expect(text, isNot(contains('https://example.com/missing.png')));
    });
    test('completion text reports image failures', () {
      expect(
          DownloadNotification.completeText(
              total: 10, failed: 0, imageFailed: 3),
          contains('3 张图片下载失败'));
    });
  });

  group('download storage management', () {
    test('scan + cleanup temp/completed, active+referenced safe',
        () async {
      final dir = await Directory.systemTemp.createTemp('wanx_storage_');
      addTearDown(() => dir.delete(recursive: true));
      Future<File> make(String rel, int size) async {
        final f = File('${dir.path}/$rel');
        await f.parent.create(recursive: true);
        await f.writeAsBytes(List<int>.filled(size, 1));
        return f;
      }

      await make('book.epub.partial', 100);
      final referenced = await make('keep.epub.partial', 50);
      await make('downloads/done/chapters/000001.txt', 200);
      await make('downloads/done/x.partial', 10);
      await make('downloads/active/chapters/000001.txt', 300);
      await make('downloads/active/y.partial', 10);

      final manager = DownloadStorageManager(
        documentsPath: dir.path,
        referencedPaths: {referenced.absolute.path},
        activeTaskIds: {'active'},
        completedTaskIds: {'done'},
      );
      final info = await manager.scan();
      expect(info.tempCount, 2); // root partial + done/x.partial
      expect(info.completedCacheCount, 1);
      expect(info.downloadsBytes, 520);

      final (tempRemoved, _) = await manager.cleanupTempFiles();
      expect(tempRemoved, 2);
      expect(await referenced.exists(), isTrue);
      expect(
          await File('${dir.path}/downloads/active/y.partial').exists(),
          isTrue);

      final (cacheRemoved, _) = await manager.cleanupCompletedCache();
      expect(cacheRemoved, 1);
      expect(await Directory('${dir.path}/downloads/done').exists(),
          isFalse);
      expect(await Directory('${dir.path}/downloads/active').exists(),
          isTrue);
      expect(formatStorageBytes(1536), '1.5 KB');
    });
  });

  group('pending notification actions', () {
    test('parse + expiry + invalid rejected', () {
      final now = DateTime.now();
      final action = PendingDownloadAction.fromMap({
        'id': '1',
        'action': 'cancel',
        'key': 'src\nbook',
        'at': now.millisecondsSinceEpoch,
      });
      expect(action?.action, 'cancel');
      expect(action!.isExpired(now), isFalse);
      expect(
          action.isExpired(now.add(const Duration(days: 2))), isTrue);
      expect(
          PendingDownloadAction.fromMap(
              {'id': '2', 'action': 'explode', 'key': 'k', 'at': 0}),
          isNull);
      expect(PendingDownloadAction.fromMap('junk'), isNull);
    });
  });
}
