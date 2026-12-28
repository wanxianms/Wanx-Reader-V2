// [book-source] Full source editor: six tabs (basic / search /
// explore / detail / toc / content). Edits a deep copy of the raw
// source JSON so unknown fields round-trip untouched; known fields
// are bound by path. Field set mirrors the Legado source format.
import 'dart:convert';

import 'package:anx_reader/book_source/book_source.dart';
import 'package:anx_reader/page/book_source/book_source_scope.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/material.dart';

class _Field {
  const _Field(this.label, this.path, {this.multiline = false});
  final String label;
  final List<String> path;
  final bool multiline;
}

class _BoolField {
  const _BoolField(this.label, this.key, this.defaultValue);
  final String label;
  final String key;
  final bool defaultValue;
}

const _basicBools = [
  _BoolField('启用 (enabled)', 'enabled', true),
  _BoolField('发现 (enabledExplore)', 'enabledExplore', true),
  _BoolField('CookieJar (enabledCookieJar)', 'enabledCookieJar', false),
  _BoolField('自定义按钮 (customButton)', 'customButton', false),
];

const _tabs = <String, List<_Field>>{
  '基本': [
    _Field('源 URL (bookSourceUrl)', ['bookSourceUrl']),
    _Field('源名称 (bookSourceName)', ['bookSourceName']),
    _Field('源分组 (bookSourceGroup)', ['bookSourceGroup']),
    _Field('源注释 (bookSourceComment)', ['bookSourceComment'],
        multiline: true),
    _Field('登录 URL (loginUrl)', ['loginUrl'], multiline: true),
    _Field('登录 UI (loginUi)', ['loginUi'], multiline: true),
    _Field('登录检查 JS (loginCheckJs)', ['loginCheckJs'], multiline: true),
    _Field('封面解密 (coverDecodeJs)', ['coverDecodeJs'], multiline: true),
    _Field('书籍 URL 正则 (bookUrlPattern)', ['bookUrlPattern'],
        multiline: true),
    _Field('请求头 (header)', ['header'], multiline: true),
    _Field('变量说明 (variableComment)', ['variableComment'],
        multiline: true),
    _Field('并发率 (concurrentRate)', ['concurrentRate']),
    _Field('事件监听 (eventListener)', ['eventListener'], multiline: true),
    _Field('jsLib', ['jsLib'], multiline: true),
  ],
  '搜索': [
    _Field('搜索地址 (searchUrl)', ['searchUrl'], multiline: true),
    _Field('校验关键字 (checkKeyWord)', ['ruleSearch', 'checkKeyWord']),
    _Field('书籍列表规则 (bookList)', ['ruleSearch', 'bookList'],
        multiline: true),
    _Field('书名规则 (name)', ['ruleSearch', 'name']),
    _Field('作者规则 (author)', ['ruleSearch', 'author']),
    _Field('分类规则 (kind)', ['ruleSearch', 'kind']),
    _Field('字数规则 (wordCount)', ['ruleSearch', 'wordCount']),
    _Field('最新章节规则 (lastChapter)', ['ruleSearch', 'lastChapter']),
    _Field('简介规则 (intro)', ['ruleSearch', 'intro'], multiline: true),
    _Field('封面规则 (coverUrl)', ['ruleSearch', 'coverUrl']),
    _Field('详情页 URL 规则 (bookUrl)', ['ruleSearch', 'bookUrl']),
    _Field('更新时间规则 (updateTime)', ['ruleSearch', 'updateTime']),
  ],
  '发现': [
    _Field('发现地址 (exploreUrl)', ['exploreUrl'], multiline: true),
    _Field('书籍列表规则 (bookList)', ['ruleExplore', 'bookList'],
        multiline: true),
    _Field('书名规则 (name)', ['ruleExplore', 'name']),
    _Field('作者规则 (author)', ['ruleExplore', 'author']),
    _Field('分类规则 (kind)', ['ruleExplore', 'kind']),
    _Field('字数规则 (wordCount)', ['ruleExplore', 'wordCount']),
    _Field('最新章节规则 (lastChapter)', ['ruleExplore', 'lastChapter']),
    _Field('简介规则 (intro)', ['ruleExplore', 'intro'], multiline: true),
    _Field('封面规则 (coverUrl)', ['ruleExplore', 'coverUrl']),
    _Field('详情页 URL 规则 (bookUrl)', ['ruleExplore', 'bookUrl']),
    _Field('更新时间规则 (updateTime)', ['ruleExplore', 'updateTime']),
    _Field('校验关键字 (checkKeyWord)', ['ruleExplore', 'checkKeyWord']),
    _Field('首页模块 (exploreScreen)', ['exploreScreen'], multiline: true),
  ],
  '详情': [
    _Field('预处理规则 (init)', ['ruleBookInfo', 'init'], multiline: true),
    _Field('书名规则 (name)', ['ruleBookInfo', 'name']),
    _Field('作者规则 (author)', ['ruleBookInfo', 'author']),
    _Field('分类规则 (kind)', ['ruleBookInfo', 'kind']),
    _Field('字数规则 (wordCount)', ['ruleBookInfo', 'wordCount']),
    _Field('最新章节规则 (lastChapter)', ['ruleBookInfo', 'lastChapter']),
    _Field('简介规则 (intro)', ['ruleBookInfo', 'intro'], multiline: true),
    _Field('封面规则 (coverUrl)', ['ruleBookInfo', 'coverUrl']),
    _Field('目录 URL 规则 (tocUrl)', ['ruleBookInfo', 'tocUrl']),
    _Field('允许修改书名作者 (canReName)', ['ruleBookInfo', 'canReName']),
    _Field('下载 URL 规则 (downloadUrls)', ['ruleBookInfo', 'downloadUrls'],
        multiline: true),
    _Field('关联书籍 (relatedBooks)', ['ruleBookInfo', 'relatedBooks'],
        multiline: true),
  ],
  '目录': [
    _Field('更新之前 JS (preUpdateJs)', ['ruleToc', 'preUpdateJs'],
        multiline: true),
    _Field('目录列表规则 (chapterList)', ['ruleToc', 'chapterList'],
        multiline: true),
    _Field('章节名称规则 (chapterName)', ['ruleToc', 'chapterName']),
    _Field('章节 URL 规则 (chapterUrl)', ['ruleToc', 'chapterUrl']),
    _Field('格式化规则 (formatJs)', ['ruleToc', 'formatJs'], multiline: true),
    _Field('Volume 标识 (isVolume)', ['ruleToc', 'isVolume']),
    _Field('更新时间 (updateTime)', ['ruleToc', 'updateTime']),
    _Field('章节信息 (chapterInfo)', ['ruleToc', 'chapterInfo']),
    _Field('VIP 标识 (isVip)', ['ruleToc', 'isVip']),
    _Field('购买标识 (isPay)', ['ruleToc', 'isPay']),
    _Field('目录下一页规则 (nextTocUrl)', ['ruleToc', 'nextTocUrl']),
  ],
  '正文': [
    _Field('正文规则 (content)', ['ruleContent', 'content'],
        multiline: true),
    _Field('副文规则 (subContent)', ['ruleContent', 'subContent'],
        multiline: true),
    _Field('章节名称规则 (title)', ['ruleContent', 'title']),
    _Field('正文下一页 URL 规则 (nextContentUrl)',
        ['ruleContent', 'nextContentUrl']),
    _Field('WebView JS (webJs)', ['ruleContent', 'webJs'], multiline: true),
    _Field('资源正则 (sourceRegex)', ['ruleContent', 'sourceRegex'],
        multiline: true),
    _Field('替换规则 (replaceRegex)', ['ruleContent', 'replaceRegex'],
        multiline: true),
    _Field('图片样式 (imageStyle)', ['ruleContent', 'imageStyle']),
    _Field('图片解密 (imageDecode)', ['ruleContent', 'imageDecode'],
        multiline: true),
    _Field('购买操作 (payAction)', ['ruleContent', 'payAction'],
        multiline: true),
    _Field('callBackJs', ['ruleContent', 'callBackJs'], multiline: true),
  ],
};

class SourceEditPage extends StatefulWidget {
  const SourceEditPage({super.key, this.source});
  final BookSource? source;

  @override
  State<SourceEditPage> createState() => _SourceEditPageState();
}

class _SourceEditPageState extends State<SourceEditPage> {
  late final Map<String, dynamic> _raw;
  late final String _originalUrl;
  final _controllers = <String, TextEditingController>{};
  final _bools = <String, bool>{};
  int _type = 0;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final s = widget.source;
    _raw = s == null
        ? <String, dynamic>{}
        : jsonDecode(jsonEncode(s.toJson())) as Map<String, dynamic>;
    _originalUrl = s?.bookSourceUrl ?? '';
    _type = s?.bookSourceType ?? 0;
    for (final b in _basicBools) {
      final v = _raw[b.key];
      _bools[b.key] =
          v is bool ? v : (v == null ? b.defaultValue : '$v' == 'true');
    }
    for (final fields in _tabs.values) {
      for (final f in fields) {
        _controllers[f.path.join('.')] =
            TextEditingController(text: _read(f.path));
      }
    }
  }

  String _read(List<String> path) {
    dynamic cur = _raw;
    for (final k in path) {
      if (cur is! Map) return '';
      cur = cur[k];
    }
    if (cur == null) return '';
    return cur is String ? cur : jsonEncode(cur);
  }

  void _write(List<String> path, String value) {
    var cur = _raw;
    for (var i = 0; i < path.length - 1; i++) {
      final next = cur[path[i]];
      if (next is Map<String, dynamic>) {
        cur = next;
      } else {
        final created = <String, dynamic>{};
        cur[path[i]] = created;
        cur = created;
      }
    }
    cur[path.last] = value;
  }

  @override
  void dispose() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    for (final fields in _tabs.values) {
      for (final f in fields) {
        _write(f.path, _controllers[f.path.join('.')]!.text);
      }
    }
    final name = '${_raw['bookSourceName'] ?? ''}'.trim();
    final url = '${_raw['bookSourceUrl'] ?? ''}'.trim();
    if (name.isEmpty || url.isEmpty) {
      sourceToast('源名称和源 URL 不能为空');
      return;
    }
    _raw['bookSourceName'] = name;
    _raw['bookSourceUrl'] = url;
    _raw['bookSourceType'] = _type;
    for (final b in _basicBools) {
      _raw[b.key] = _bools[b.key];
    }
    _raw['lastUpdateTime'] = DateTime.now().millisecondsSinceEpoch;
    setState(() => _saving = true);
    try {
      final source = BookSource.fromJson(_raw);
      await bookSourceDao.upsertSources([source]);
      if (_originalUrl.isNotEmpty && _originalUrl != url) {
        await bookSourceDao.deleteSource(_originalUrl);
      }
      if (!mounted) return;
      sourceToast('书源已保存');
      Navigator.pop(context, true);
    } catch (e) {
      if (mounted) setState(() => _saving = false);
      sourceToast('保存失败: $e');
    }
  }

  Widget _fieldWidget(_Field f) {
    return Padding(
      padding: const EdgeInsets.only(bottom: WanxSpace.md),
      child: TextField(
        controller: _controllers[f.path.join('.')],
        minLines: 1,
        maxLines: f.multiline ? 8 : 3,
        decoration: InputDecoration(
          labelText: f.label,
          border: const OutlineInputBorder(),
          alignLabelWithHint: true,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tabNames = _tabs.keys.toList();
    return DefaultTabController(
      length: tabNames.length,
      child: Scaffold(
        appBar: AppBar(
          centerTitle: false,
          titleSpacing: 0,
          title: Text(widget.source == null ? '新建书源' : '编辑书源'),
          actions: [
            IconButton(
              icon: const Icon(Icons.save_outlined),
              tooltip: '保存',
              onPressed: _saving ? null : _save,
            ),
          ],
          bottom: TabBar(
            isScrollable: true,
            tabs: [for (final t in tabNames) Tab(text: t)],
          ),
        ),
        body: TabBarView(
          children: [
            for (final entry in _tabs.entries)
              ListView(
                padding: const EdgeInsets.all(WanxSpace.page),
                children: [
                  if (entry.key == '基本') ...[
                    DropdownButtonFormField<int>(
                      // initialValue: value: is deprecated/removed in
                      // current Flutter. Guard against imported sources
                      // with a type outside 0..4 (dropdown asserts).
                      initialValue: _type >= 0 && _type <= 4 ? _type : 0,
                      decoration: const InputDecoration(
                        labelText: '类型 (bookSourceType)',
                        border: OutlineInputBorder(),
                      ),
                      items: const [
                        DropdownMenuItem(value: 0, child: Text('文本')),
                        DropdownMenuItem(value: 1, child: Text('音频')),
                        DropdownMenuItem(value: 2, child: Text('漫画')),
                        DropdownMenuItem(value: 3, child: Text('文件')),
                        DropdownMenuItem(value: 4, child: Text('视频')),
                      ],
                      onChanged: (v) => setState(() => _type = v ?? 0),
                    ),
                    const SizedBox(height: WanxSpace.sm),
                    for (final b in _basicBools)
                      SwitchListTile(
                        title: Text(b.label),
                        value: _bools[b.key] ?? b.defaultValue,
                        onChanged: (v) =>
                            setState(() => _bools[b.key] = v),
                      ),
                    const SizedBox(height: WanxSpace.sm),
                  ],
                  for (final f in entry.value) _fieldWidget(f),
                ],
              ),
          ],
        ),
        floatingActionButton: FloatingActionButton(
          onPressed: _saving ? null : _save,
          tooltip: '保存',
          child: const Icon(Icons.save),
        ),
      ),
    );
  }
}
