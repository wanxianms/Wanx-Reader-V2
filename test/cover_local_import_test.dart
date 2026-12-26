import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/utils/book_metadata/epub_metadata.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/utils/import_book.dart';
import 'package:flutter_test/flutter_test.dart';

// Minimal JPEG magic bytes; content beyond the header is filler.
final _jpeg = Uint8List.fromList(
    [0xFF, 0xD8, 0xFF, 0xE0, ...List.filled(200, 0x11), 0xFF, 0xD9]);

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('wanx_cover_test');
    documentPath = tempDir.path;
  });

  tearDown(() async {
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  test('EPUB embedded cover is extracted as a data URI', () async {
    final bytes = EpubBuilder.build(
      name: '封面测试',
      author: '作者',
      sourceUrl: 'https://example.com',
      bookUrl: 'https://example.com/book/1',
      chapters: const [DownloadedChapter(title: '第一章', content: '正文')],
      coverBytes: _jpeg,
      coverExt: 'jpg',
    );
    final file = File('${tempDir.path}/book.epub');
    await file.writeAsBytes(bytes);

    final metadata = await readEpubMetadata(file);
    expect(metadata.cover, startsWith('data:image/jpeg;base64,'));
    expect(base64Decode(metadata.cover.split(',').last), _jpeg);
  });

  test('cover data URI is saved into the local cover directory', () async {
    final dataUri = 'data:image/jpeg;base64,${base64Encode(_jpeg)}';
    final dbPath = await saveImageToLocal(dataUri, 'cover/test-book');
    expect(dbPath, 'cover/test-book.jpg');
    final saved = File(getBasePath(dbPath));
    expect(await saved.exists(), isTrue);
    expect(await saved.readAsBytes(), _jpeg);
  });

  test('cover without MIME type is sniffed and still saved', () async {
    final dataUri = 'data:;base64,${base64Encode(_jpeg)}';
    final dbPath = await saveImageToLocal(dataUri, 'cover/no-mime');
    expect(dbPath, 'cover/no-mime.jpg');
    expect(await File(getBasePath(dbPath)).exists(), isTrue);
  });

  test('empty or invalid cover returns empty path, writes nothing',
      () async {
    expect(await saveImageToLocal('', 'cover/empty'), '');
    expect(await saveImageToLocal(null, 'cover/null'), '');
    expect(await saveImageToLocal('not-a-data-uri', 'cover/bad'), '');
    expect(await Directory('${tempDir.path}/cover').exists(), isFalse);
  });
}
