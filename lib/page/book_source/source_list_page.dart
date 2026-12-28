// [book-source] Source management: import JSON file / paste, enable, delete,
// loginUi filter settings (saved for source.getLoginInfo()).
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/book_source/engine/webview_js_engine.dart';
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/page/book_source/source_edit_page.dart';
import 'package:file_picker/file_picker.dart';
import 'package:anx_reader/utils/share_file.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum _SourceFilter { all, enabled, disabled, explore, login }

extension on _SourceFilter {
  String get label => switch (this) {
        _SourceFilter.all => '全部',
        _SourceFilter.enabled => '已启用',
        _SourceFilter.disabled => '已停用',
        _SourceFilter.explore => '可发现',
        _SourceFilter.login => '需登录',
      };

  bool matches(BookSource s) => switch (this) {
        _SourceFilter.all => true,
        _SourceFilter.enabled => s.enabled,
        _SourceFilter.disabled => !s.enabled,
        _SourceFilter.explore =>
          s.enabledExplore && s.exploreUrl.trim().isNotEmpty,
        _SourceFilter.login => s.loginUrl.trim().isNotEmpty,
      };
}

class SourceListPage extends StatefulWidget {
  const SourceListPage({super.key, this.embedded = false});
  final bool embedded;

  @override
  State<SourceListPage> createState() => _SourceListPageState();
}

class _SourceListPageState extends State<SourceListPage> {
  List<BookSource> _sources = [];
  bool _loading = true;
  final _filterController = TextEditingController();
  _SourceFilter _filter = _SourceFilter.all;
  bool _selectionMode = false;
  final Set<String> _selected = {};

  @override
  void dispose() {
    _filterController.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final list = await bookSourceDao.listSources();
    if (!mounted) return;
    setState(() {
      _sources = list;
      _loading = false;
    });
  }

  Future<void> _editSource([BookSource? source]) async {
    final saved = await Navigator.push<bool>(
      context,
      MaterialPageRoute(builder: (_) => SourceEditPage(source: source)),
    );
    if (saved == true) await _reload();
  }

  Future<void> _importText(String text) async {
    final result = BookSource.parseMany(text);
    // Detect overwrites before importing: same bookSourceUrl as an
    // existing source replaces it, and a repeated url inside the
    // import package replaces the earlier entry (upsert is sequential,
    // last one wins). Counts are per distinct url.
    final existingUrls = _sources.map((s) => s.bookSourceUrl).toSet();
    final seenUrls = <String>{};
    final overwriteNames = <String>[];
    final duplicateNames = <String>[];
    var newCount = 0;
    String displayName(BookSource s) =>
        s.bookSourceName.isNotEmpty ? s.bookSourceName : s.bookSourceUrl;
    for (final source in result.ok) {
      if (!seenUrls.add(source.bookSourceUrl)) {
        duplicateNames.add(displayName(source));
      } else if (existingUrls.contains(source.bookSourceUrl)) {
        overwriteNames.add(displayName(source));
      } else {
        newCount++;
      }
    }
    if (overwriteNames.isNotEmpty || duplicateNames.isNotEmpty) {
      if (!mounted) return;
      String preview(List<String> names) {
        final shown = names.take(5).join('、');
        return names.length > 5 ? '$shown 等 ${names.length} 个' : shown;
      }

      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('导入将覆盖书源'),
          content: SingleChildScrollView(
            child: Text([
              '将覆盖 ${overwriteNames.length} 个已有书源，新增 $newCount 个书源。',
              if (overwriteNames.isNotEmpty)
                '覆盖：${preview(overwriteNames)}',
              if (duplicateNames.isNotEmpty)
                '导入包内有 ${duplicateNames.length} 个重复地址'
                    '（${preview(duplicateNames)}），'
                    '后出现的将覆盖先出现的同地址书源。',
              '确认导入吗？取消则不导入任何书源。',
            ].join('\n')),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消')),
            FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: const Text('确认导入')),
          ],
        ),
      );
      if (!mounted) return;
      if (confirmed != true) {
        sourceToast('已取消导入，未导入任何书源');
        return;
      }
    }
    if (result.ok.isNotEmpty) {
      await bookSourceDao.upsertSources(result.ok);
    }
    await _reload();
    if (!mounted) return;
    final msg = StringBuffer(
        '导入完成：新增 $newCount 个，覆盖 ${overwriteNames.length} 个');
    if (duplicateNames.isNotEmpty) {
      msg.write('，包内重复 ${duplicateNames.length} 个以最后一条为准');
    }
    if (result.errors.isNotEmpty) {
      msg.write('，跳过 ${result.errors.length} 个：${result.errors.first}');
    }
    sourceToast(msg.toString());
  }

  Future<void> _importFile() async {
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['json', 'txt'],
      withData: true,
    );
    if (picked == null || picked.files.isEmpty) return;
    final file = picked.files.first;
    String text;
    if (file.bytes != null) {
      text = utf8.decode(file.bytes!, allowMalformed: true);
    } else if (file.path != null) {
      text = await File(file.path!).readAsString();
    } else {
      return;
    }
    await _importText(text);
  }

  Future<void> _importPaste() async {
    final controller = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('粘贴书源 JSON'),
        content: Semantics(
          textField: true,
          label: '书源 JSON 输入框',
          child: TextField(
            controller: controller,
            maxLines: 10,
            autofocus: true,
            decoration: const InputDecoration(
              labelText: '书源 JSON',
              hintText: '粘贴 Legado 书源 JSON（单个对象或数组）',
              helperText: '同地址书源将被覆盖，导入前会再次确认',
            ),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('导入')),
        ],
      ),
    );
    if (ok == true && controller.text.trim().isNotEmpty) {
      await _importText(controller.text);
    }
  }

  Future<void> _editLoginUi(BookSource source) async {
    List<dynamic> items = [];
    try {
      final decoded = jsonDecode(source.loginUi);
      if (decoded is List) items = decoded;
    } catch (_) {}
    if (items.isEmpty) {
      sourceToast('该书源没有筛选设置');
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    final saved = <String, String>{};
    final raw = prefs.getString(WebViewJsEngine.loginInfoKey(source.bookSourceUrl));
    if (raw != null) {
      try {
        (jsonDecode(raw) as Map)
            .forEach((k, v) => saved['$k'] = '${v ?? ''}');
      } catch (_) {}
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) => AlertDialog(
          title: Text('${source.bookSourceName} 设置'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final item in items.whereType<Map>())
                  if (item['type'] == 'text' || item['type'] == 'password')
                    Padding(
                      padding: const EdgeInsets.only(bottom: WanxSpace.md),
                      child: TextFormField(
                        initialValue: saved['${item['name']}'] ?? '',
                        obscureText: item['type'] == 'password',
                        decoration:
                            InputDecoration(labelText: '${item['name']}'),
                        onChanged: (v) => saved['${item['name']}'] = v,
                      ),
                    )
                  else if (item['type'] == 'select')
                    Padding(
                      padding: const EdgeInsets.only(bottom: WanxSpace.md),
                      child: DropdownButtonFormField<String>(
                        // initialValue (value: is deprecated/removed in
                        // current Flutter); only seed it when it is one
                        // of the options, otherwise the dropdown asserts.
                        initialValue: () {
                          final chars = <String>[
                            for (final c in (item['chars'] as List? ?? []))
                              '$c',
                          ];
                          final v = saved['${item['name']}'] ??
                              '${item['default'] ?? ''}';
                          return chars.contains(v) ? v : null;
                        }(),
                        decoration:
                            InputDecoration(labelText: '${item['name']}'),
                        items: [
                          for (final c in (item['chars'] as List? ?? []))
                            DropdownMenuItem(
                                value: '$c', child: Text('$c')),
                        ],
                        onChanged: (v) => setLocal(
                            () => saved['${item['name']}'] = v ?? ''),
                      ),
                    )
                  else if (item['type'] == 'button')
                    Padding(
                      padding: const EdgeInsets.only(bottom: WanxSpace.md),
                      child: OutlinedButton(
                        onPressed: () async {
                          final action = '${item['action'] ?? ''}';
                          final script = '${source.loginUrl}\n$action';
                          try {
                            await bookSourceJsEngine.eval(
                                script, JsContext(source: source));
                          } catch (e) {
                            sourceToast('$e');
                          }
                        },
                        child: Text('${item['name']}'),
                      ),
                    ),
              ],
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消')),
            FilledButton(
              onPressed: () async {
                // Fill defaults for untouched selects.
                for (final item in items.whereType<Map>()) {
                  if (item['type'] == 'select') {
                    saved.putIfAbsent('${item['name']}',
                        () => '${item['default'] ?? ''}');
                  }
                }
                await prefs.setString(
                    WebViewJsEngine.loginInfoKey(source.bookSourceUrl),
                    jsonEncode(saved));
                if (context.mounted) Navigator.pop(context);
                sourceToast('筛选已保存，回到发现页刷新即可生效');
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
  }

  /// Login entry: loginUrl as URL opens the in-app WebView directly;
  /// loginUrl as JS runs webLogin()/login() through the shared engine
  /// (java.startBrowserAwait opens the same in-app page and syncs
  /// cookies back).
  Future<void> _login(BookSource source) async {
    final loginUrl = source.loginUrl.trim();
    if (loginUrl.startsWith('http://') || loginUrl.startsWith('https://')) {
      final saved = await openSourceLogin(context, source);
      sourceToast(saved
          ? '${source.bookSourceName} 登录已保存'
          : '${source.bookSourceName} 未检测到新的登录状态');
      return;
    }
    final action = loginUrl.contains('webLogin')
        ? 'webLogin()'
        : loginUrl.contains('login')
            ? 'login()'
            : '';
    if (action.isEmpty) {
      sourceToast('该书源没有登录入口');
      return;
    }
    try {
      await bookSourceHttp.ensureCookiesLoaded();
      final prefs = await SharedPreferences.getInstance();
      final before = prefs.getString(
              WebViewJsEngine.loginInfoKey(source.bookSourceUrl)) ??
          '';
      final beforeCookies = bookSourceHttp
          .allCookieStrings(sourceUrl: source.bookSourceUrl)
          .toString();
      await bookSourceJsEngine.eval(
          '$loginUrl\n$action', JsContext(source: source));
      final after = prefs.getString(
              WebViewJsEngine.loginInfoKey(source.bookSourceUrl)) ??
          '';
      final afterCookies = bookSourceHttp
          .allCookieStrings(sourceUrl: source.bookSourceUrl)
          .toString();
      final saved = (after.isNotEmpty && after != before) ||
          (afterCookies != '{}' && afterCookies != beforeCookies);
      sourceToast(saved
          ? '${source.bookSourceName} 登录已保存'
          : '${source.bookSourceName} 未检测到新的登录状态');
    } catch (e) {
      sourceToast('$e');
    }
  }

  /// Check enabled sources one by one with each source's
  /// checkKeyWord; results stream into a dialog, nothing is
  /// disabled automatically.
  Future<void> _checkSources() async {
    final sources = _sources.where((s) => s.enabled).toList();
    if (sources.isEmpty) {
      sourceToast('没有启用的书源');
      return;
    }
    final results = <String>[];
    final records = <Map<String, dynamic>>[];
    final startedAt = DateTime.now();
    var cancelled = false;
    var done = false;
    void Function(void Function())? refresh;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) {
          refresh = setLocal;
          return AlertDialog(
            title: Text(done ? '校验完成' : '校验书源 ${results.length}/${sources.length}'),
            content: SizedBox(
              width: double.maxFinite,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  WanxProgressBar(
                    value: sources.isEmpty
                        ? null
                        : results.length / sources.length,
                    semanticLabel: '书源校验进度',
                  ),
                  const SizedBox(height: WanxSpace.md),
                  Flexible(
                    child: Semantics(
                      liveRegion: true,
                      label: results.isEmpty
                          ? '正在校验书源'
                          : '已校验 ${results.length}/${sources.length}，'
                              '最近结果：${results.last}',
                      child: ListView.builder(
                        shrinkWrap: true,
                        itemCount: results.length,
                        itemBuilder: (_, i) => Padding(
                          padding:
                              const EdgeInsets.symmetric(
                                  vertical: WanxSpace.xs),
                          child: Text(results[i]),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: records.isEmpty
                    ? null
                    : () => _exportCheckResults(records, startedAt),
                child: const Text('导出'),
              ),
              TextButton(
                onPressed: () {
                  cancelled = true;
                  Navigator.pop(context);
                },
                child: Text(done ? '关闭' : '停止'),
              ),
            ],
          );
        },
      ),
    );
    for (final source in sources) {
      if (cancelled) break;
      final result = await bookSourceService
          .checkSource(source)
          .timeout(const Duration(seconds: 30), onTimeout: () => (
                ok: false,
                keyword: source.ruleSearch.checkKeyWord,
                count: 0,
                message: '超时'
              ));
      results.add(
          '${result.ok ? '✓' : '✗'} ${source.bookSourceName}：${result.message}');
      records.add({
        'name': source.bookSourceName,
        'url': source.bookSourceUrl,
        'ok': result.ok,
        'keyword': result.keyword,
        'count': result.count,
        'message': result.message,
        'time': DateTime.now().toIso8601String(),
      });
      if (!cancelled) refresh?.call(() {});
    }
    done = true;
    if (!cancelled) refresh?.call(() {});
  }

  /// Export check results as a JSON file (with a readable text
  /// summary inside the share title flow): write to temp dir and
  /// hand to the system share sheet so the user can save/send it.
  Future<void> _exportCheckResults(
      List<Map<String, dynamic>> records, DateTime startedAt) async {
    try {
      final payload = {
        'startedAt': startedAt.toIso8601String(),
        'exportedAt': DateTime.now().toIso8601String(),
        'total': records.length,
        'ok': records.where((r) => r['ok'] == true).length,
        'results': records,
      };
      final dir = await getTemporaryDirectory();
      final stamp = DateTime.now()
          .toIso8601String()
          .replaceAll(RegExp(r'[:.]'), '-')
          .substring(0, 19);
      final file = File('${dir.path}/book-source-check-$stamp.json');
      await file.writeAsString(
          const JsonEncoder.withIndent('  ').convert(payload));
      await shareFile(file: file, title: '书源校验结果');
    } catch (e) {
      sourceToast('导出失败：$e');
    }
  }


  void _toggleSelected(BookSource s) {
    setState(() {
      _selectionMode = true;
      if (!_selected.remove(s.bookSourceUrl)) _selected.add(s.bookSourceUrl);
    });
  }

  void _exitSelection() => setState(() {
        _selectionMode = false;
        _selected.clear();
      });

  List<BookSource> get _selectedSources =>
      _sources.where((s) => _selected.contains(s.bookSourceUrl)).toList();

  Future<void> _batchSetEnabled(bool enabled) async {
    final targets = _selectedSources;
    if (targets.isEmpty) return;
    for (final s in targets) {
      s.enabled = enabled;
      await bookSourceDao.setEnabled(s.bookSourceUrl, enabled);
    }
    await bookSourceDao.upsertSources(targets);
    await _reload();
    if (!mounted) return;
    sourceToast('已${enabled ? '开启' : '关闭'} ${targets.length} 个书源');
    _exitSelection();
  }

  ButtonStyle _destructiveStyle(BuildContext context) =>
      FilledButton.styleFrom(
        backgroundColor: Theme.of(context).brightness == Brightness.dark
            ? WanxSemantic.destructiveFillDark
            : WanxSemantic.destructiveFillLight,
        foregroundColor: WanxSemantic.labelDark,
      );

  Future<void> _deleteSource(BookSource s) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除书源'),
        content: Text('确定删除「${s.bookSourceName}」吗？此操作不可恢复。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              style: _destructiveStyle(context),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (confirmed != true) return;
    await bookSourceDao.deleteSource(s.bookSourceUrl);
    await _reload();
  }

  Future<void> _batchDelete() async {
    final targets = _selectedSources;
    if (targets.isEmpty) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除所选书源'),
        content: Text('确定删除选中的 ${targets.length} 个书源吗？此操作不可恢复。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              style: _destructiveStyle(context),
              onPressed: () => Navigator.pop(context, true),
              child: const Text('删除')),
        ],
      ),
    );
    if (confirmed != true) return;
    for (final s in targets) {
      await bookSourceDao.deleteSource(s.bookSourceUrl);
    }
    await _reload();
    if (!mounted) return;
    sourceToast('已删除 ${targets.length} 个书源');
    _exitSelection();
  }

  Widget _selectionBar(List<BookSource> visible) {
    final allVisibleSelected = visible.isNotEmpty &&
        visible.every((s) => _selected.contains(s.bookSourceUrl));
    return Padding(
      padding: const EdgeInsets.only(
          left: WanxSpace.page,
          right: WanxSpace.page,
          bottom: WanxSpace.xs,
      ),
      child: Wrap(
        spacing: WanxSpace.sm,
        runSpacing: WanxSpace.xs,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text('已选 ${_selected.length} 个',
              style: Theme.of(context).textTheme.titleSmall),
          OutlinedButton(
            onPressed: () => setState(() {
              if (allVisibleSelected) {
                _selected.removeAll(visible.map((s) => s.bookSourceUrl));
              } else {
                _selected.addAll(visible.map((s) => s.bookSourceUrl));
              }
            }),
            child: Text(allVisibleSelected ? '取消全选' : '全选'),
          ),
          FilledButton(
            onPressed: _selected.isEmpty ? null : () => _batchSetEnabled(true),
            child: const Text('开启'),
          ),
          OutlinedButton(
            onPressed:
                _selected.isEmpty ? null : () => _batchSetEnabled(false),
            child: const Text('关闭'),
          ),
          OutlinedButton(
            onPressed: _selected.isEmpty ? null : _batchDelete,
            child: const Text('删除'),
          ),
          TextButton(onPressed: _exitSelection, child: const Text('退出多选')),
        ],
      ),
    );
  }

  Widget _sourceTile(BookSource s) {
    final theme = Theme.of(context);
    final updated = wanxRelativeEpoch(s.lastUpdateTime);
    final chips = <Widget>[
      WanxStatusChip(
        label: s.enabled ? '已启用' : '已停用',
        icon: s.enabled
            ? Icons.check_circle_outline
            : Icons.pause_circle_outline,
        tone: s.enabled ? WanxTone.success : WanxTone.neutral,
      ),
      if (s.enabledExplore && s.exploreUrl.trim().isNotEmpty)
        const WanxStatusChip(
            label: '可发现', icon: Icons.explore_outlined, tone: WanxTone.info),
      if (s.needsJs)
        const WanxStatusChip(label: 'JS', icon: Icons.code),
      if (s.loginUrl.trim().isNotEmpty)
        const WanxStatusChip(
            label: '需登录', icon: Icons.login, tone: WanxTone.warning),
    ];
    return Padding(
      padding: const EdgeInsets.only(
          left: WanxSpace.page,
          top: WanxSpace.xs,
          right: WanxSpace.page,
          bottom: WanxSpace.xs,
      ),
      child: Card(
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.only(
              left: WanxSpace.md,
              top: WanxSpace.sm,
              right: WanxSpace.xs,
              bottom: WanxSpace.sm,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_selectionMode)
                Semantics(
                  label: '选择 ${s.bookSourceName}',
                  checked: _selected.contains(s.bookSourceUrl),
                  onTap: () => _toggleSelected(s),
                  child: ExcludeSemantics(
                    child: Checkbox(
                      value: _selected.contains(s.bookSourceUrl),
                      onChanged: (_) => _toggleSelected(s),
                    ),
                  ),
                ),
              Expanded(
                child: Semantics(
                  button: true,
                  label: '书源 ${s.bookSourceName}，'
                      '${s.enabled ? '已启用' : '已停用'}'
                      '${updated == null ? '' : '，更新于 $updated'}，点按编辑',
                  onTap: () =>
                      _selectionMode ? _toggleSelected(s) : _editSource(s),
                  child: ExcludeSemantics(
                    child: InkWell(
                      onTap: () =>
                          _selectionMode ? _toggleSelected(s) : _editSource(s),
                      onLongPress: () => _toggleSelected(s),
                      borderRadius: BorderRadius.circular(WanxRadius.md),
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                            minHeight: kWanxMinTouchTarget),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.rss_feed,
                                    size: WanxIconSize.sm,
                                    color: s.enabled
                                        ? theme.colorScheme.primary
                                        : theme.colorScheme.onSurfaceVariant),
                                const SizedBox(width: WanxSpace.sm),
                                Expanded(
                                  child: Text(
                                    s.bookSourceName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: theme.textTheme.titleSmall
                                        ?.copyWith(
                                            fontWeight: FontWeight.w700,
                                            color: s.enabled
                                                ? null
                                                : theme.colorScheme
                                                    .onSurfaceVariant),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: WanxSpace.xs),
                            Text(
                              s.bookSourceUrl,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant),
                            ),
                            const SizedBox(height: WanxSpace.sm),
                            Wrap(
                              spacing: WanxSpace.sm,
                              runSpacing: WanxSpace.xs,
                              children: [
                                ...chips,
                                if (updated != null)
                                  WanxStatusChip(
                                      label: '更新 $updated',
                                      icon: Icons.update),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Semantics(
                    label: '${s.bookSourceName} 启用开关',
                    toggled: s.enabled,
                    child: Switch(
                      value: s.enabled,
                      onChanged: (v) async {
                        await bookSourceDao.setEnabled(s.bookSourceUrl, v);
                        s.enabled = v;
                        await bookSourceDao.upsertSources([s]);
                        await _reload();
                      },
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: '${s.bookSourceName} 更多操作',
                    icon: const Icon(Icons.more_vert),
                    onSelected: (action) async {
                      switch (action) {
                        case 'select':
                          _toggleSelected(s);
                        case 'edit':
                          await _editSource(s);
                        case 'login':
                          await _login(s);
                        case 'settings':
                          await _editLoginUi(s);
                        case 'delete':
                          await _deleteSource(s);
                      }
                    },
                    itemBuilder: (context) => [
                      const PopupMenuItem(
                        value: 'select',
                        child: ListTile(
                          leading: Icon(Icons.checklist),
                          title: Text('多选书源'),
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                      const PopupMenuItem(
                        value: 'edit',
                        child: ListTile(
                          leading: Icon(Icons.edit_outlined),
                          title: Text('编辑书源'),
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                      if (s.loginUrl.trim().isNotEmpty)
                        const PopupMenuItem(
                          value: 'login',
                          child: ListTile(
                            leading: Icon(Icons.login),
                            title: Text('登录'),
                            contentPadding: EdgeInsets.zero,
                          ),
                        ),
                      if (s.loginUi.trim().isNotEmpty)
                        const PopupMenuItem(
                          value: 'settings',
                          child: ListTile(
                            leading: Icon(Icons.tune),
                            title: Text('筛选设置'),
                            contentPadding: EdgeInsets.zero,
                          ),
                        ),
                      PopupMenuItem(
                        value: 'delete',
                        child: ListTile(
                          leading: Icon(Icons.delete_outline,
                              color: theme.colorScheme.error),
                          title: Text('删除书源',
                              style:
                                  TextStyle(color: theme.colorScheme.error)),
                          contentPadding: EdgeInsets.zero,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _importActions() {
    return Padding(
      padding: const EdgeInsets.only(
          left: WanxSpace.page,
          top: WanxSpace.md,
          right: WanxSpace.page,
          bottom: WanxSpace.xs,
      ),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: FilledButton.icon(
                  onPressed: _importFile,
                  icon: const Icon(Icons.file_open),
                  label: const Text('文件导入'),
                ),
              ),
              const SizedBox(width: WanxSpace.sm),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _importPaste,
                  icon: const Icon(Icons.content_paste),
                  label: const Text('粘贴导入'),
                ),
              ),
            ],
          ),
          const SizedBox(height: WanxSpace.sm),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => _editSource(),
                  icon: const Icon(Icons.add),
                  label: const Text('新建书源'),
                ),
              ),
              const SizedBox(width: WanxSpace.sm),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: _checkSources,
                  icon: const Icon(Icons.fact_check),
                  label: const Text('校验书源'),
                ),
              ),
            ],
          ),
          const SizedBox(height: WanxSpace.sm),
          SizedBox(
            width: double.infinity,
            child: OutlinedButton.icon(
              onPressed: () => setState(() => _selectionMode = true),
              icon: const Icon(Icons.checklist),
              label: const Text('多选书源（全选开启 / 关闭 / 删除）'),
            ),
          ),
        ],
      ),
    );
  }

  List<BookSource> get _visibleSources {
    final query = _filterController.text.trim().toLowerCase();
    return _sources.where((s) {
      if (!_filter.matches(s)) return false;
      if (query.isEmpty) return true;
      return s.bookSourceName.toLowerCase().contains(query) ||
          s.bookSourceUrl.toLowerCase().contains(query) ||
          s.bookSourceGroup.toLowerCase().contains(query);
    }).toList();
  }

  Widget _body() {
    if (_loading) {
      return const WanxStateView(
        icon: Icons.hourglass_top_outlined,
        title: '正在加载书源…',
      );
    }
    if (_sources.isEmpty) return EmptySourcesHint(onManage: _importFile);
    final visible = _visibleSources;
    // Group by bookSourceGroup (未分组 last) so large source packs
    // stay scannable; filter/search apply before grouping.
    final groups = <String, List<BookSource>>{};
    for (final source in visible) {
      final group =
          source.bookSourceGroup.trim().isEmpty ? '未分组' : source.bookSourceGroup.trim();
      groups.putIfAbsent(group, () => []).add(source);
    }
    final groupNames = groups.keys.toList()
      ..sort((a, b) {
        if (a == '未分组') return 1;
        if (b == '未分组') return -1;
        return a.compareTo(b);
      });
    final enabledCount = _sources.where((s) => s.enabled).length;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.only(
              left: WanxSpace.page,
              top: WanxSpace.sm,
              right: WanxSpace.page,
          ),
          child: WanxSearchField(
            controller: _filterController,
            hintText: '筛选书源名称、地址或分组',
            semanticLabel: '筛选书源',
            onChanged: (_) => setState(() {}),
          ),
        ),
        WanxFilterBar<_SourceFilter>(
          semanticLabel: '按状态筛选书源',
          selected: _filter,
          onSelected: (value) => setState(() => _filter = value),
          options: [
            for (final filter in _SourceFilter.values)
              WanxFilterOption(
                value: filter,
                label: filter.label,
                count: _sources.where(filter.matches).length,
              ),
          ],
        ),
        Semantics(
          liveRegion: true,
          child: Padding(
            padding: const EdgeInsets.only(
                left: WanxSpace.page,
                right: WanxSpace.page,
                bottom: WanxSpace.xs,
            ),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '共 ${_sources.length} 个书源 · 已启用 $enabledCount 个'
                '${visible.length == _sources.length ? '' : ' · 当前显示 ${visible.length} 个'}',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant),
              ),
            ),
          ),
        ),
        if (_selectionMode) _selectionBar(visible),
        Expanded(
          child: visible.isEmpty
              ? WanxStateView(
                  icon: Icons.filter_alt_off,
                  title: '没有符合条件的书源',
                  message: '换个筛选条件或清空搜索词再试。',
                  primaryLabel: '清除筛选',
                  onPrimary: () => setState(() {
                    _filter = _SourceFilter.all;
                    _filterController.clear();
                  }),
                )
              : ListView(
                  padding: const EdgeInsets.only(bottom: WanxSpace.xl),
                  children: [
                    for (final group in groupNames) ...[
                      if (groupNames.length > 1)
                        WanxSectionHeader(
                            title: group, count: groups[group]!.length),
                      for (final source in groups[group]!)
                        _sourceTile(source),
                    ],
                  ],
                ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.embedded) {
      return Column(
        children: [
          _importActions(),
          Expanded(child: _body()),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(
        title: const Text('书源管理'),
        actions: [
          IconButton(
              icon: const Icon(Icons.add),
              tooltip: '新建书源',
              onPressed: () => _editSource()),
          IconButton(
              icon: const Icon(Icons.fact_check),
              tooltip: '校验书源',
              onPressed: _checkSources),
          IconButton(
              icon: const Icon(Icons.content_paste),
              tooltip: '粘贴导入',
              onPressed: _importPaste),
          IconButton(
              icon: const Icon(Icons.file_open),
              tooltip: '文件导入',
              onPressed: _importFile),
        ],
      ),
      body: _body(),
    );
  }
}
