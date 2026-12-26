import 'package:anx_reader/book_source/models/download_task.dart';
import 'package:anx_reader/page/book_source/book_source_ui.dart';
import 'package:flutter_test/flutter_test.dart';

DownloadTaskRecord task(String id, DownloadTaskStatus status) =>
    DownloadTaskRecord(
      id: id,
      taskKey: 'key-$id',
      sourceUrl: 'https://example.com/',
      bookUrl: 'https://example.com/book/$id',
      bookName: '书 $id',
      status: status,
    );

void main() {
  group('download section grouping', () {
    test('one active task appears in exactly one section, once', () {
      // Regression: the 全部 view rendered a single downloading
      // task five times (once per filter group) while the counts
      // said 全部 1 / 进行中 1.
      final sections = groupDownloadTasks(
        [task('a', DownloadTaskStatus.downloading)],
        (r) => r.status,
      );
      final rendered = sections.values.expand((s) => s).toList();
      expect(rendered, hasLength(1));
      expect(rendered.single.id, 'a');
      expect(sections[DownloadGroup.active], hasLength(1));
      expect(sections.containsKey(DownloadGroup.all), isFalse);
    });

    test('every record lands in exactly one section', () {
      final records = [
        task('a', DownloadTaskStatus.downloading),
        task('b', DownloadTaskStatus.queued),
        task('c', DownloadTaskStatus.paused),
        task('d', DownloadTaskStatus.completed),
        task('e', DownloadTaskStatus.completedPartial),
        task('f', DownloadTaskStatus.failed),
        task('g', DownloadTaskStatus.cancelled),
      ];
      final sections = groupDownloadTasks(records, (r) => r.status);
      final rendered = sections.values.expand((s) => s).toList();
      expect(rendered, hasLength(records.length));
      expect(rendered.map((r) => r.id).toSet(), hasLength(records.length));
      expect(sections[DownloadGroup.active]!.map((r) => r.id), ['a', 'b']);
      expect(sections[DownloadGroup.completed]!.map((r) => r.id),
          ['d', 'e']);
    });
  });
}
