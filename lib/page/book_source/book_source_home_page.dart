// [book-source] Home tab: 找书 / 发现 / 书源管理 / 下载.
import 'dart:async';

import 'package:anx_reader/book_source/models/download_task.dart';
import 'package:anx_reader/page/book_source/book_source_ui.dart';
import 'package:anx_reader/page/book_source/download_center_page.dart';
import 'package:anx_reader/page/book_source/download_manager.dart';
import 'package:anx_reader/page/book_source/explore_page.dart';
import 'package:anx_reader/page/book_source/search_page.dart';
import 'package:anx_reader/page/book_source/source_list_page.dart';
import 'package:flutter/material.dart';

class BookSourceHomePage extends StatefulWidget {
  const BookSourceHomePage({super.key, this.controller, this.initialTab = 0});
  final ScrollController? controller;

  /// 0 找书 / 1 发现 / 2 书源管理 / 3 下载. Lets import entry points
  /// land directly on 书源管理 instead of always on 找书.
  final int initialTab;

  @override
  State<BookSourceHomePage> createState() => _BookSourceHomePageState();
}

class _BookSourceHomePageState extends State<BookSourceHomePage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  int _activeDownloads = 0;
  Timer? _badgeTimer;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(
      length: 4,
      vsync: this,
      initialIndex: widget.initialTab.clamp(0, 3),
    );
    // V2: resume downloads interrupted by process death.
    unawaited(bookDownloadManager.recoverInterrupted());
    unawaited(_refreshBadge());
    // The badge is a glanceable count, not live progress: a slow
    // poll keeps it truthful without waking the DAO constantly.
    _badgeTimer =
        Timer.periodic(const Duration(seconds: 5), (_) => _refreshBadge());
  }

  @override
  void dispose() {
    _badgeTimer?.cancel();
    _tabController.dispose();
    super.dispose();
  }

  Future<void> _refreshBadge() async {
    try {
      final records = await bookDownloadManager.listAllTasks();
      final active = records
          .where((r) => DownloadGroup.active.contains(r.status) ||
              r.status == DownloadTaskStatus.waitingRetry)
          .length;
      if (mounted && active != _activeDownloads) {
        setState(() => _activeDownloads = active);
      }
    } catch (_) {
      // Badge is decorative; the download tab itself reports errors.
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('书源'),
            Text(
              '找书 · 发现 · 管理 · 下载',
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ],
        ),
        bottom: TabBar(
          controller: _tabController,
          tabs: [
            const Tab(icon: Icon(Icons.search), text: '找书'),
            const Tab(icon: Icon(Icons.explore_outlined), text: '发现'),
            const Tab(icon: Icon(Icons.rss_feed), text: '书源管理'),
            Tab(
              icon: Semantics(
                label: _activeDownloads > 0
                    ? '$_activeDownloads 个下载任务进行中'
                    : null,
                child: ExcludeSemantics(
                  child: Badge(
                    isLabelVisible: _activeDownloads > 0,
                    label: Text('$_activeDownloads'),
                    child: const Icon(Icons.download_outlined),
                  ),
                ),
              ),
              text: '下载',
            ),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: const [
          _KeepAlive(child: SourceSearchPage()),
          _KeepAlive(child: SourceExplorePage()),
          _KeepAlive(child: SourceListPage(embedded: true)),
          _KeepAlive(child: DownloadCenterPage()),
        ],
      ),
    );
  }
}

/// Keeps each tab's state (search results, explore category,
/// filters, scroll position) when switching between the four tabs,
/// instead of rebuilding from scratch on every switch.
class _KeepAlive extends StatefulWidget {
  const _KeepAlive({required this.child});
  final Widget child;

  @override
  State<_KeepAlive> createState() => _KeepAliveState();
}

class _KeepAliveState extends State<_KeepAlive>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}
