import 'package:anx_reader/book_source/models/download_task.dart';
import 'package:anx_reader/page/book_source/book_source_ui.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('wanxRelativeTime', () {
    final now = DateTime(2026, 12, 26, 13, 0);
    test('buckets recent times', () {
      expect(wanxRelativeTime(now, now: now), '刚刚');
      expect(
          wanxRelativeTime(now.subtract(const Duration(minutes: 5)),
              now: now),
          '5 分钟前');
      expect(
          wanxRelativeTime(now.subtract(const Duration(hours: 3)), now: now),
          '3 小时前');
      expect(
          wanxRelativeTime(now.subtract(const Duration(days: 2)), now: now),
          '2 天前');
      expect(
          wanxRelativeTime(DateTime(2026, 1, 2), now: now), '2026-01-02');
    });

    test('epoch accepts seconds and milliseconds, rejects unset', () {
      expect(wanxRelativeEpoch(0), isNull);
      expect(wanxRelativeEpoch(-1), isNull);
      final ms = DateTime.now().millisecondsSinceEpoch;
      expect(wanxRelativeEpoch(ms), '刚刚');
      expect(wanxRelativeEpoch(ms ~/ 1000), '刚刚');
    });
  });

  group('download grouping', () {
    test('every status belongs to exactly one non-all group', () {
      for (final status in DownloadTaskStatus.values) {
        final groups = DownloadGroup.values
            .where((g) => g != DownloadGroup.all && g.contains(status))
            .toList();
        expect(groups, hasLength(1), reason: '$status');
        expect(downloadGroupOf(status), groups.single);
        expect(downloadStatusLabel(status), isNotEmpty);
      }
    });

    test('completed and partial share the completed group', () {
      expect(downloadGroupOf(DownloadTaskStatus.completed),
          DownloadGroup.completed);
      expect(downloadGroupOf(DownloadTaskStatus.completedPartial),
          DownloadGroup.completed);
      expect(downloadGroupOf(DownloadTaskStatus.paused),
          DownloadGroup.paused);
      expect(
          downloadGroupOf(DownloadTaskStatus.failed), DownloadGroup.failed);
    });
  });

  testWidgets('state view announces and exposes actions in dark mode',
      (tester) async {
    final semantics = tester.ensureSemantics();
    var tapped = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: WanxStateView(
            icon: Icons.cloud_off,
            title: '详情加载失败',
            message: '本地书籍可以离线打开',
            tone: WanxTone.danger,
            primaryLabel: '重试',
            onPrimary: () => tapped = true,
          ),
        ),
      ),
    );
    expect(find.text('详情加载失败'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('详情加载失败')), findsWidgets);
    await tester.tap(find.text('重试'));
    expect(tapped, isTrue);
    semantics.dispose();
  });

  testWidgets('filter bar reports selected state and count', (tester) async {
    final semantics = tester.ensureSemantics();
    String? picked;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WanxFilterBar<String>(
            semanticLabel: '按状态筛选',
            selected: 'all',
            onSelected: (value) => picked = value,
            options: const [
              WanxFilterOption(value: 'all', label: '全部', count: 3),
              WanxFilterOption(value: 'done', label: '已完成', count: 1),
            ],
          ),
        ),
      ),
    );
    expect(find.text('全部 3'), findsOneWidget);
    await tester.tap(find.text('已完成 1'));
    expect(picked, 'done');
    semantics.dispose();
  });

  testWidgets('cover placeholder renders without a network image',
      (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: WanxCover(title: '三体')),
      ),
    );
    expect(find.byType(Image), findsNothing);
    expect(find.text('三'), findsOneWidget);
  });
}
