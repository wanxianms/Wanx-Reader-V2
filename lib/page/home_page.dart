import 'dart:async';
import 'dart:ui';

import 'package:anx_reader/dao/database.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/page/home_page/ai_page.dart';
import 'package:anx_reader/service/initialization_check.dart';
import 'package:anx_reader/page/book_source/book_source_home_page.dart';
import 'package:anx_reader/page/book_source/download_manager.dart';
import 'package:anx_reader/page/home_page/bookshelf_page.dart';
import 'package:anx_reader/page/home_page/notes_page.dart';
import 'package:anx_reader/page/home_page/settings_page.dart';
import 'package:anx_reader/page/home_page/statistics_page.dart';
import 'package:anx_reader/service/receive_file/receive_share.dart';
import 'package:anx_reader/service/vibration_service.dart';
import 'package:anx_reader/utils/check_update.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/load_default_font.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/iap.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/widgets/ai/ai_chat_stream.dart';
import 'package:anx_reader/widgets/common/container/filled_container.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:anx_reader/widgets/settings/about.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_floating_bottom_bar/flutter_floating_bottom_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:iconsx_plus/iconsx_plus.dart';
import 'package:url_launcher/url_launcher.dart';

WebViewEnvironment? webViewEnvironment;

class HomePage extends ConsumerStatefulWidget {
  const HomePage({super.key});

  @override
  ConsumerState<ConsumerStatefulWidget> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage> {
  String _currentTab = 'bookshelf';

  bool? _expanded;

  /// Floating bottom bar auto-shrink: after 5s without touch it
  /// slides down to a sliver so it stops covering page content
  /// (e.g. the explore page's load-next-page button); any touch
  /// on the page restores it and restarts the countdown.
  bool _bottomBarShrunk = false;
  Timer? _bottomBarTimer;

  void _scheduleBottomBarShrink() {
    _bottomBarTimer?.cancel();
    _bottomBarTimer = Timer(const Duration(seconds: 5), () {
      if (mounted && !_bottomBarShrunk) {
        setState(() => _bottomBarShrunk = true);
      }
    });
  }

  void _onUserTouch() {
    if (_bottomBarShrunk) {
      setState(() => _bottomBarShrunk = false);
    }
    _scheduleBottomBarShrink();
  }

  @override
  void initState() {
    super.initState();
    Prefs().addListener(_onPrefsChanged);
    _scheduleBottomBarShrink();
    WidgetsBinding.instance.addPostFrameCallback((_) => initAnx());
  }

  void _onPrefsChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _bottomBarTimer?.cancel();
    Prefs().removeListener(_onPrefsChanged);
    super.dispose();
  }

  Future<void> _checkWindowsWebview() async {
    final availableVersion = await WebViewEnvironment.getAvailableVersion();
    AnxLog.info('WebView2 version: $availableVersion');

    if (availableVersion == null) {
      SmartDialog.show(
        builder: (context) => AlertDialog(
          title: const Icon(Icons.error),
          content: Text(L10n.of(context).webview2NotInstalled),
          actions: [
            TextButton(
              onPressed: () => {
                launchUrl(
                    Uri.parse(
                        'https://developer.microsoft.com/en-us/microsoft-edge/webview2'),
                    mode: LaunchMode.externalApplication)
              },
              child: Text(L10n.of(context).webview2Install),
            ),
          ],
        ),
      );
    } else {
      webViewEnvironment = await WebViewEnvironment.create(
        settings: WebViewEnvironmentSettings(
            userDataFolder: (await getAnxTempDir()).path),
      );
    }
  }

  void _showDbUpdatedDialog() {
    SmartDialog.show(
      clickMaskDismiss: false,
      builder: (context) => AlertDialog(
        title: Text(L10n.of(context).commonAttention),
        content: Text(L10n.of(context).dbUpdatedTip),
        actions: [
          TextButton(
            onPressed: () {
              SmartDialog.dismiss();
            },
            child: Text(L10n.of(context).commonOk),
          ),
        ],
      ),
    );
  }

  Future<void> initAnx() async {
    if (EnvVar.enableInAppPurchase) {
      ref.read(iapProvider.future);
    }
    AnxToast.init(context);
    checkUpdate(false);
    InitializationCheck.check();
    if (Prefs().webdavStatus) {
      await Sync().init();
      await Sync().syncData(SyncDirection.both, ref, trigger: SyncTrigger.auto);
    }
    loadDefaultFont();
    // V2: resume interrupted downloads at startup (WorkManager
    // recovery notification also lands here).
    unawaited(bookDownloadManager.recoverInterrupted());

    if (AnxPlatform.isWindows) {
      await _checkWindowsWebview();
    }

    if (AnxPlatform.isAndroid || AnxPlatform.isIOS || AnxPlatform.isOhos) {
      receiveShareIntent(ref);
    }

    if (DBHelper.updatedDB) {
      _showDbUpdatedDialog();
    }
  }

  @override
  Widget build(BuildContext context) {
    List<Map<String, dynamic>> navBarItems = [
      {
        'icon': EvaIcons.book_open_outline,
        'activeIcon': EvaIcons.book_open,
        'label': L10n.of(context).navBarBookshelf,
        'identifier': 'bookshelf'
      },
      {
        'icon': Icons.travel_explore,
        'activeIcon': Icons.travel_explore,
        'label': '书源',
        'identifier': 'book_source'
      },
      if (Prefs().bottomNavigatorShowStatistics)
        {
          'icon': Icons.show_chart,
          'label': L10n.of(context).navBarStatistics,
          'identifier': 'statistics'
        },
      if (Prefs().bottomNavigatorShowAI && EnvVar.enableAIFeature)
        {
          'icon': Icons.auto_awesome,
          'label': L10n.of(context).navBarAI,
          'identifier': 'ai'
        },
      if (Prefs().bottomNavigatorShowNote)
        {
          'icon': Icons.note,
          'label': L10n.of(context).navBarNotes,
          'identifier': 'notes'
        },
      {
        'icon': EvaIcons.settings_2_outline,
        'activeIcon': EvaIcons.settings_2,
        'label': L10n.of(context).navBarSettings,
        'identifier': 'settings'
      },
    ];

    int currentIndex = navBarItems
        .indexWhere((element) => element['identifier'] == _currentTab);
    if (currentIndex == -1) {
      currentIndex = 0;
      _currentTab = 'bookshelf';
    }

    Widget pages(
      int index,
      BoxConstraints constraints,
      ScrollController? controller,
    ) {
      final page = [
        BookshelfPage(controller: controller),
        const BookSourceHomePage(),
        if (Prefs().bottomNavigatorShowStatistics)
          StatisticPage(controller: controller),
        if (Prefs().bottomNavigatorShowAI && EnvVar.enableAIFeature)
          AiChatStream(),
        if (Prefs().bottomNavigatorShowNote) NotesPage(controller: controller),
        SettingsPage(controller: controller),
      ];
      return page[index];
    }

    void onBottomTap(int index, bool fromRail) {
      VibrationService.heavy();
      if (navBarItems[index]['identifier'] == 'ai' && !fromRail) {
        showCupertinoSheet(
            context: context, builder: (context) => const AiPage());
        return;
      }
      setState(() {
        _currentTab = navBarItems[index]['identifier'];
      });
    }

    List<NavigationRailDestination> railBarItems = navBarItems.map((item) {
      return NavigationRailDestination(
        icon: Icon(item['icon'] as IconData),
        selectedIcon:
            Icon((item['activeIcon'] ?? item['icon']) as IconData),
        label: Text(item['label'] as String),
      );
    }).toList();

    List<BottomNavigationBarItem> bottomBarItems = navBarItems.map((item) {
      return BottomNavigationBarItem(
        icon: Icon(item['icon'] as IconData),
        activeIcon:
            Icon((item['activeIcon'] ?? item['icon']) as IconData),
        label: item['label'] as String,
      );
    }).toList();

    return LayoutBuilder(
      builder: (context, constraints) {
        _expanded ??= constraints.maxWidth > 1000;
        if (constraints.maxWidth > 600) {
          return Scaffold(
            extendBody: true,
            body: Row(
              children: [
                SafeArea(
                  bottom: false,
                  child: FilledContainer(
                    margin: const EdgeInsets.all(WanxSpace.lg),
                    color: ElevationOverlay.applySurfaceTint(
                      Theme.of(context).colorScheme.surface,
                      Theme.of(context).colorScheme.primary,
                      3,
                    ),
                    radius: WanxRadius.xl,
                    child: SafeArea(
                      child: NavigationRail(
                        leading: Tooltip(
                          message: L10n.of(context).appAbout,
                          child: Semantics(
                            button: true,
                            label: L10n.of(context).appAbout,
                            onTap: () => openAboutDialog(),
                            child: ExcludeSemantics(
                              child: InkWell(
                                onTap: () => openAboutDialog(),
                                child: SizedBox(
                                  width: kWanxMinTouchTarget,
                                  height: kWanxMinTouchTarget,
                                  child: Center(
                                    child: Image.asset(
                                      width: WanxIconSize.xl,
                                      height: WanxIconSize.xl,
                                      'assets/icon/Anx-logo-tined.png',
                                      color: Theme.of(context)
                                          .colorScheme
                                          .secondary,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        groupAlignment: 1,
                        extended: false,
                        selectedIndex: currentIndex,
                        onDestinationSelected: (int index) =>
                            onBottomTap(index, true),
                        destinations: railBarItems,
                        labelType: NavigationRailLabelType.all,
                        backgroundColor: Theme.of(context).colorScheme.surface.withValues(alpha: 0),
                        // elevation: 0,
                      ),
                    ),
                  ),
                ),
                Expanded(child: pages(currentIndex, constraints, null)),
              ],
            ),
          );
        } else {
          if (navBarItems[currentIndex]['identifier'] == 'ai') {
            currentIndex = 0;
          }
          return Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: (_) => _onUserTouch(),
            onPointerUp: (_) => _onUserTouch(),
            onPointerCancel: (_) => _onUserTouch(),
            child: Scaffold(
            extendBody: true,
            body: BottomBar(
              // Up to 6 destinations now (书源 added); a fixed 330
              // cramps labels. ~68dp per item, capped to the screen.
              width: navBarItems.length * 68.0 > constraints.maxWidth - 24
                  ? constraints.maxWidth - 24
                  : navBarItems.length * 68.0,
              body: (_, controller) =>
                  pages(currentIndex, constraints, controller),
              hideOnScroll: Prefs().autoHideBottomBar,
              scrollOpposite: false,
              curve: Curves.easeIn,
              barColor: Theme.of(context).colorScheme.surface.withValues(alpha: 0),
              iconDecoration: BoxDecoration(
                color: Prefs().autoHideBottomBar
                    ? Theme.of(context).colorScheme.primary
                    : Theme.of(context).colorScheme.surface.withValues(alpha: 0),
                borderRadius: BorderRadius.circular(WanxRadius.pill),
              ),
              child: AnimatedSlide(
                offset: Offset(0, _bottomBarShrunk ? 0.72 : 0),
                // Respect reduce-motion (accessibility.md).
                duration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 350),
                curve: Curves.easeOutCubic,
                child: ExcludeSemantics(
                // Shrunk bar is invisible: keep it out of the
                // screen-reader order too, not just pointer events.
                excluding: _bottomBarShrunk,
                child: IgnorePointer(
                ignoring: _bottomBarShrunk,
                child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(WanxRadius.glass),
                  boxShadow: [
                    BoxShadow(
                      color: Theme.of(context).colorScheme.shadow.withValues(alpha: 0.18),
                      blurRadius: 24,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
                child: ClipRRect(
                borderRadius: BorderRadius.circular(WanxRadius.glass),
                child: BackdropFilter(
                  filter: ImageFilter.blur(sigmaX: 24.0, sigmaY: 24.0),
                  child: Container(
                    height: 64,
                    // Liquid Glass, regular variant (materials.md):
                    // glass only on this floating navigation layer,
                    // never stacked and never in content. Fill and
                    // border are the semantic glass tokens; labels
                    // stay monochrome with the accent reserved for
                    // the selected tab (liquid-glass.md).
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [
                          WanxSemantic.glassHighlight(
                              Theme.of(context).brightness),
                          WanxSemantic.glassFill(
                              Theme.of(context).brightness),
                        ],
                      ),
                      borderRadius:
                          BorderRadius.circular(WanxRadius.glass),
                      border: Border.all(
                        color: WanxSemantic.glassBorder(
                            Theme.of(context).brightness),
                        width: 1,
                      ),
                    ),
                    child: BottomNavigationBar(
                      selectedFontSize: WanxType.caption2,
                      unselectedFontSize: WanxType.caption2,
                      selectedItemColor: WanxSemantic.accentText(
                          Theme.of(context).brightness),
                      unselectedItemColor:
                          Theme.of(context).colorScheme.onSurfaceVariant,
                      enableFeedback: true,
                      type: BottomNavigationBarType.fixed,
                      landscapeLayout:
                          BottomNavigationBarLandscapeLayout.linear,
                      currentIndex: currentIndex,
                      onTap: (int index) => onBottomTap(index, false),
                      items: bottomBarItems,
                      backgroundColor: Theme.of(context).colorScheme.surface.withValues(alpha: 0),
                      elevation: 0,
                      // height: 64,
                    ),
                  ),
                ),
                ),
              ),
                ),
                ),
              ),
            ),
            ),
          );
        }
      },
    );
  }
}
