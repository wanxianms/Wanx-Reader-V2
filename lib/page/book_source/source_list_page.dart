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
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class SourceListPage extends StatefulWidget {
  const SourceListPage({super.key, this.embedded = false});
  final bool embedded;

  @override
  State<SourceListPage> createState() => _SourceListPageState();
}

class _SourceListPageState extends State<SourceListPage> {
  List<BookSource> _sources = [];
  bool _loading = true;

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
        content: TextField(
          controller: controller,
          maxLines: 10,
          decoration: const InputDecoration(
              hintText: '粘贴 Legado 书源 JSON（单个对象或数组）',
              border: OutlineInputBorder()),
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
                      padding: const EdgeInsets.only(bottom: 12),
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
                      padding: const EdgeInsets.only(bottom: 12),
                      child: DropdownButtonFormField<String>(
                        value: saved['${item['name']}'] ??
                            '${item['default'] ?? ''}',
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
                      padding: const EdgeInsets.only(bottom: 12),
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
      await openSourceLogin(context, source);
      sourceToast('登录状态已同步');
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
      await bookSourceJsEngine.eval(
          '$loginUrl\n$action', JsContext(source: source));
      sourceToast('登录状态已同步');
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
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: results.length,
                itemBuilder: (_, i) => Text(results[i]),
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

  Widget _compactIcon(IconData icon, String tooltip, VoidCallback onPressed) {
    return IconButton(
      icon: Icon(icon, size: 20),
      tooltip: tooltip,
      onPressed: onPressed,
      visualDensity: VisualDensity.compact,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 36, height: 40),
    );
  }

  Widget _sourceTile(BookSource s) {
    final subtitle = [
      s.bookSourceUrl,
      if (s.bookSourceGroup.isNotEmpty) s.bookSourceGroup,
      if (s.needsJs) 'JS',
    ].join(' · ');
    return InkWell(
      onTap: () => _editSource(s),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            const Icon(Icons.rss_feed, size: 22),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    s.bookSourceName,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
            const SizedBox(width: 4),
            if (s.loginUrl.trim().isNotEmpty)
              _compactIcon(Icons.login, '登录', () => _login(s)),
            if (s.loginUi.trim().isNotEmpty)
              _compactIcon(Icons.tune, '筛选设置', () => _editLoginUi(s)),
            _compactIcon(
                Icons.edit_outlined, '编辑', () => _editSource(s)),
            Switch(
              value: s.enabled,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onChanged: (v) async {
                await bookSourceDao.setEnabled(s.bookSourceUrl, v);
                s.enabled = v;
                await bookSourceDao.upsertSources([s]);
                await _reload();
              },
            ),
            _compactIcon(Icons.delete_outline, '删除', () async {
              await bookSourceDao.deleteSource(s.bookSourceUrl);
              await _reload();
            }),
          ],
        ),
      ),
    );
  }

  Widget _topButton({
    required IconData icon,
    required String label,
    required VoidCallback onPressed,
    bool filled = false,
  }) {
    final style = ButtonStyle(
      padding: const WidgetStatePropertyAll(
          EdgeInsets.symmetric(horizontal: 8)),
      minimumSize: const WidgetStatePropertyAll(Size(0, 40)),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
    );
    final text = Text(label, maxLines: 1, softWrap: false);
    return SizedBox(
      height: 40,
      child: filled
          ? FilledButton.icon(
              onPressed: onPressed,
              icon: Icon(icon, size: 18),
              label: text,
              style: style,
            )
          : OutlinedButton.icon(
              onPressed: onPressed,
              icon: Icon(icon, size: 18),
              label: text,
              style: style,
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final body = _loading
        ? const Center(child: CircularProgressIndicator())
        : _sources.isEmpty
            ? EmptySourcesHint(onManage: _importFile)
            : ListView.separated(
                itemCount: _sources.length,
                separatorBuilder: (_, __) => const Divider(height: 1),
                itemBuilder: (context, i) => _sourceTile(_sources[i]),
              );
    if (widget.embedded) {
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: _topButton(
                        icon: Icons.file_open_outlined,
                        label: '文件导入',
                        onPressed: _importFile,
                        filled: true,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _topButton(
                        icon: Icons.content_paste,
                        label: '粘贴导入',
                        onPressed: _importPaste,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: _topButton(
                        icon: Icons.add,
                        label: '新建书源',
                        onPressed: () => _editSource(),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: _topButton(
                        icon: Icons.fact_check_outlined,
                        label: '校验书源',
                        onPressed: _checkSources,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Expanded(child: body),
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
              icon: const Icon(Icons.fact_check_outlined),
              tooltip: '校验书源',
              onPressed: _checkSources),
          IconButton(
              icon: const Icon(Icons.content_paste),
              tooltip: '粘贴导入',
              onPressed: _importPaste),
          IconButton(
              icon: const Icon(Icons.file_open_outlined),
              tooltip: '文件导入',
              onPressed: _importFile),
        ],
      ),
      body: body,
    );
  }
}
