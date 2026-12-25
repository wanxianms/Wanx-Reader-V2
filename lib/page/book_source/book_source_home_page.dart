// [book-source] Home tab: 找书 / 发现 / 书源管理.
import 'dart:async';

import 'package:anx_reader/page/book_source/download_center_page.dart';
import 'package:anx_reader/page/book_source/download_manager.dart';
import 'package:anx_reader/page/book_source/explore_page.dart';
import 'package:anx_reader/page/book_source/search_page.dart';
import 'package:anx_reader/page/book_source/source_list_page.dart';
import 'package:flutter/material.dart';

class BookSourceHomePage extends StatefulWidget {
  const BookSourceHomePage({super.key, this.controller});
  final ScrollController? controller;

  @override
  State<BookSourceHomePage> createState() => _BookSourceHomePageState();
}

class _BookSourceHomePageState extends State<BookSourceHomePage> {
  @override
  void initState() {
    super.initState();
    // V2: resume downloads interrupted by process death.
    unawaited(bookDownloadManager.recoverInterrupted());
  }

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 4,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('书源'),
          bottom: const TabBar(
            tabs: [
              Tab(icon: Icon(Icons.search), text: '找书'),
              Tab(icon: Icon(Icons.explore_outlined), text: '发现'),
              Tab(icon: Icon(Icons.rss_feed), text: '书源管理'),
              Tab(icon: Icon(Icons.download_outlined), text: '下载'),
            ],
          ),
        ),
        body: const TabBarView(
          children: [
            SourceSearchPage(),
            SourceExplorePage(),
            SourceListPage(embedded: true),
            DownloadCenterPage(),
          ],
        ),
      ),
    );
  }
}
