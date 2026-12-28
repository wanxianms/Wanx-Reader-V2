import 'package:anx_reader/book_source/models/download_task.dart';
import 'package:anx_reader/page/book_source/book_source_ui.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'dart:math' as math;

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

  group('HIG tokens', () {
    double luminance(Color c) {
      double channel(double v) =>
          v <= 0.03928 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4);
      return 0.2126 * channel(c.r) +
          0.7152 * channel(c.g) +
          0.0722 * channel(c.b);
    }

    double contrast(Color fg, Color bg) {
      final a = luminance(fg);
      final b = luminance(bg);
      final hi = math.max(a, b);
      final lo = math.min(a, b);
      return (hi + 0.05) / (lo + 0.05);
    }

    test('type scale follows Dynamic Type Large, minimum 11', () {
      expect(WanxType.largeTitle, 34);
      expect(WanxType.body, 17);
      expect(WanxType.caption2, 11);
      final theme = wanxTextTheme(Colors.black, Colors.grey);
      expect(theme.bodyLarge!.fontSize, 17);
      expect(theme.bodyMedium!.fontSize, 16);
      expect(theme.bodySmall!.fontSize, 13);
      expect(theme.labelSmall!.fontSize, greaterThanOrEqualTo(11));
      expect(theme.titleLarge!.fontSize, 20);
    });

    test('semantic text colours meet 4.5:1 in both appearances', () {
      // accessibility.md: text up to 17pt needs 4.5:1.
      expect(
          contrast(WanxSemantic.labelLight,
              WanxSemantic.groupedBackgroundLight),
          greaterThanOrEqualTo(4.5));
      expect(
          contrast(WanxSemantic.secondaryLabelLight,
              WanxSemantic.groupedBackgroundLight),
          greaterThanOrEqualTo(4.5));
      expect(
          contrast(WanxSemantic.secondaryLabelLight,
              WanxSemantic.cellBackgroundLight),
          greaterThanOrEqualTo(4.5));
      expect(
          contrast(WanxSemantic.labelDark,
              WanxSemantic.groupedBackgroundDark),
          greaterThanOrEqualTo(4.5));
      expect(
          contrast(WanxSemantic.secondaryLabelDark,
              WanxSemantic.groupedBackgroundDark),
          greaterThanOrEqualTo(4.5));
      expect(
          contrast(WanxSemantic.secondaryLabelDark,
              WanxSemantic.cellBackgroundDark),
          greaterThanOrEqualTo(4.5));
      expect(contrast(Colors.white, WanxSemantic.accentFillLight),
          greaterThanOrEqualTo(4.5));
      expect(contrast(Colors.white, WanxSemantic.destructiveFillLight),
          greaterThanOrEqualTo(4.5));
    });

    test('icon size and spacing tokens stay on scale', () {
      expect(WanxIconSize.standard, 24);
      expect(WanxIconSize.xs, greaterThanOrEqualTo(16));
      expect(kWanxMinTouchTarget, greaterThanOrEqualTo(44));
      expect(WanxType.caption2, greaterThanOrEqualTo(11));
      for (final v in [WanxSpace.xs, WanxSpace.sm, WanxSpace.md, WanxSpace.lg, WanxSpace.xl, WanxSpace.xxl]) {
        expect(v % 4, 0);
      }
    });

    testWidgets('state view survives large text scaling', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            useMaterial3: true,
            textTheme: wanxTextTheme(Colors.black, Colors.grey),
          ),
          home: const MediaQuery(
            data: MediaQueryData(textScaler: TextScaler.linear(2)),
            child: Scaffold(
              body: WanxStateView(
                icon: Icons.cloud_off,
                title: '详情加载失败',
                message: '本地书籍可以离线打开，稍后再试一次',
                primaryLabel: '重试',
              ),
            ),
          ),
        ),
      );
      expect(find.text('详情加载失败'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
