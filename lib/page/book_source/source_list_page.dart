// [book-source] Source management: import JSON file / paste, enable, delete,
// loginUi filter settings (saved for source.getLoginInfo()).
import 'dart:convert';
import 'dart:io';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/book_source/engine/webview_js_engine.dart';
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/page/book_source/source_edit_page.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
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
    if (result.ok.isNotEmpty) {
      await bookSourceDao.upsertSources(result.ok);
    }
    await _reload();
    if (!mounted) return;
    final msg = StringBuffer('导入 ${result.ok.length} 个书源');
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
      if (!cancelled) refresh?.call(() {});
    }
    done = true;
    if (!cancelled) refresh?.call(() {});
  }

  @override
  Widget build(BuildContext context) {
    final body = _loading
        ? const Center(child: CircularProgressIndicator())
        : _sources.isEmpty
            ? EmptySourcesHint(onManage: _importFile)
            : ListView.builder(
                itemCount: _sources.length,
                itemBuilder: (context, i) {
                  final s = _sources[i];
                  return ListTile(
                    onTap: () => _editSource(s),
                    leading: const Icon(Icons.rss_feed),
                    title: Text(s.bookSourceName),
                    subtitle: Text(
                      [
                        s.bookSourceUrl,
                        if (s.bookSourceGroup.isNotEmpty) s.bookSourceGroup,
                        if (s.needsJs) 'JS',
                      ].join(' · '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (s.loginUrl.trim().isNotEmpty)
                          IconButton(
                            icon: const Icon(Icons.login),
                            tooltip: '登录',
                            onPressed: () => _login(s),
                          ),
                        if (s.loginUi.trim().isNotEmpty)
                          IconButton(
                            icon: const Icon(Icons.tune),
                            tooltip: '筛选设置',
                            onPressed: () => _editLoginUi(s),
                          ),
                        IconButton(
                          icon: const Icon(Icons.edit_outlined),
                          tooltip: '编辑',
                          onPressed: () => _editSource(s),
                        ),
                        Switch(
                          value: s.enabled,
                          onChanged: (v) async {
                            await bookSourceDao.setEnabled(
                                s.bookSourceUrl, v);
                            // Keep the stored JSON in sync too.
                            s.enabled = v;
                            await bookSourceDao.upsertSources([s]);
                            await _reload();
                          },
                        ),
                        IconButton(
                          icon: const Icon(Icons.delete_outline),
                          tooltip: '删除',
                          onPressed: () async {
                            await bookSourceDao
                                .deleteSource(s.bookSourceUrl);
                            await _reload();
                          },
                        ),
                      ],
                    ),
                  );
                },
              );
    if (widget.embedded) {
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: Row(
              children: [
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _importFile,
                    icon: const Icon(Icons.file_open_outlined),
                    label: const Text('文件导入'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _importPaste,
                    icon: const Icon(Icons.content_paste),
                    label: const Text('粘贴导入'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: () => _editSource(),
                    icon: const Icon(Icons.add),
                    label: const Text('新建书源'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _checkSources,
                    icon: const Icon(Icons.fact_check_outlined),
                    label: const Text('校验书源'),
                  ),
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
