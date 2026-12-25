// [book-source] Legado-compatible book source model. Novel sources only.
import 'dart:convert';

String _s(dynamic v) => v?.toString() ?? '';
int _i(dynamic v) => v is int ? v : int.tryParse(_s(v)) ?? 0;
bool _b(dynamic v, bool d) =>
    v is bool ? v : (v == null ? d : _s(v) == 'true' || _s(v) == '1');
Map<String, dynamic> _m(dynamic v) =>
    v is Map ? v.map((k, e) => MapEntry(k.toString(), e)) : {};

class SearchRule {
  String bookList, name, author, intro, kind, lastChapter, updateTime,
      bookUrl, coverUrl, wordCount, checkKeyWord;
  SearchRule.fromJson(Map<String, dynamic> j)
      : bookList = _s(j['bookList']), name = _s(j['name']),
        author = _s(j['author']), intro = _s(j['intro']),
        kind = _s(j['kind']), lastChapter = _s(j['lastChapter']),
        updateTime = _s(j['updateTime']), bookUrl = _s(j['bookUrl']),
        coverUrl = _s(j['coverUrl']), wordCount = _s(j['wordCount']),
        checkKeyWord = _s(j['checkKeyWord']);
  Map<String, dynamic> toJson() => {
        'bookList': bookList, 'name': name, 'author': author, 'intro': intro,
        'kind': kind, 'lastChapter': lastChapter, 'updateTime': updateTime,
        'bookUrl': bookUrl, 'coverUrl': coverUrl, 'wordCount': wordCount,
        'checkKeyWord': checkKeyWord,
      };
}

class BookInfoRule {
  String name, author, intro, kind, lastChapter, coverUrl, tocUrl, wordCount;
  BookInfoRule.fromJson(Map<String, dynamic> j)
      : name = _s(j['name']), author = _s(j['author']), intro = _s(j['intro']),
        kind = _s(j['kind']), lastChapter = _s(j['lastChapter']),
        coverUrl = _s(j['coverUrl']), tocUrl = _s(j['tocUrl']),
        wordCount = _s(j['wordCount']);
  Map<String, dynamic> toJson() => {
        'name': name, 'author': author, 'intro': intro, 'kind': kind,
        'lastChapter': lastChapter, 'coverUrl': coverUrl, 'tocUrl': tocUrl,
        'wordCount': wordCount,
      };
}

class TocRule {
  String chapterList, chapterName, chapterUrl, isVolume, isVip, updateTime,
      nextTocUrl;
  TocRule.fromJson(Map<String, dynamic> j)
      : chapterList = _s(j['chapterList']),
        chapterName = _s(j['chapterName']), chapterUrl = _s(j['chapterUrl']),
        isVolume = _s(j['isVolume']), isVip = _s(j['isVip']),
        updateTime = _s(j['updateTime']), nextTocUrl = _s(j['nextTocUrl']);
  Map<String, dynamic> toJson() => {
        'chapterList': chapterList, 'chapterName': chapterName,
        'chapterUrl': chapterUrl, 'isVolume': isVolume, 'isVip': isVip,
        'updateTime': updateTime, 'nextTocUrl': nextTocUrl,
      };
}

class ContentRule {
  String content, nextContentUrl, title, replaceRegex;
  ContentRule.fromJson(Map<String, dynamic> j)
      : content = _s(j['content']),
        nextContentUrl = _s(j['nextContentUrl']), title = _s(j['title']),
        replaceRegex = _s(j['replaceRegex']);
  Map<String, dynamic> toJson() => {
        'content': content, 'nextContentUrl': nextContentUrl, 'title': title,
        'replaceRegex': replaceRegex,
      };
}

class BookSource {
  String bookSourceUrl, bookSourceName, bookSourceGroup, bookSourceComment;
  int bookSourceType; // 0 = novel; other types are filtered on import.
  bool enabled, enabledExplore, enabledCookieJar, customButton;
  String searchUrl, exploreUrl, header, loginUrl, loginUi, loginCheckJs,
      jsLib, eventListener;
  int lastUpdateTime, respondTime, weight, customOrder;
  SearchRule ruleSearch, ruleExplore;
  BookInfoRule ruleBookInfo;
  TocRule ruleToc;
  ContentRule ruleContent;
  Map<String, dynamic> raw; // preserve unknown fields for round-trip

  BookSource.fromJson(Map<String, dynamic> j)
      : raw = j,
        bookSourceUrl = _s(j['bookSourceUrl']),
        bookSourceName = _s(j['bookSourceName']),
        bookSourceGroup = _s(j['bookSourceGroup']),
        bookSourceComment = _s(j['bookSourceComment']),
        bookSourceType = _i(j['bookSourceType']),
        enabled = _b(j['enabled'], true),
        enabledExplore = _b(j['enabledExplore'], true),
        enabledCookieJar = _b(j['enabledCookieJar'], false),
        customButton = _b(j['customButton'], false),
        searchUrl = _s(j['searchUrl']), exploreUrl = _s(j['exploreUrl']),
        header = _s(j['header']), loginUrl = _s(j['loginUrl']),
        loginUi = _s(j['loginUi']), loginCheckJs = _s(j['loginCheckJs']),
        jsLib = _s(j['jsLib']), eventListener = _s(j['eventListener']),
        lastUpdateTime = _i(j['lastUpdateTime']),
        respondTime = _i(j['respondTime']), weight = _i(j['weight']),
        customOrder = _i(j['customOrder']),
        ruleSearch = SearchRule.fromJson(_m(j['ruleSearch'])),
        ruleExplore = SearchRule.fromJson(_m(j['ruleExplore'])),
        ruleBookInfo = BookInfoRule.fromJson(_m(j['ruleBookInfo'])),
        ruleToc = TocRule.fromJson(_m(j['ruleToc'])),
        ruleContent = ContentRule.fromJson(_m(j['ruleContent']));

  bool get isNovel => bookSourceType == 0;
  bool get needsJs =>
      jsLib.isNotEmpty ||
      exploreUrl.contains('@js:') ||
      searchUrl.contains('@js:') ||
      loginUrl.contains('function');

  Map<String, String> get headerMap {
    if (header.trim().isEmpty) return {};
    try {
      final d = jsonDecode(header);
      if (d is Map) return d.map((k, v) => MapEntry('$k', '$v'));
    } catch (_) {}
    return {};
  }

  Map<String, dynamic> toJson() => {
        ...raw,
        'bookSourceUrl': bookSourceUrl, 'bookSourceName': bookSourceName,
        'bookSourceGroup': bookSourceGroup,
        'bookSourceComment': bookSourceComment,
        'bookSourceType': bookSourceType, 'enabled': enabled,
        'enabledExplore': enabledExplore,
        'enabledCookieJar': enabledCookieJar, 'searchUrl': searchUrl,
        'exploreUrl': exploreUrl, 'header': header, 'loginUrl': loginUrl,
        'loginUi': loginUi, 'jsLib': jsLib,
        'lastUpdateTime': lastUpdateTime, 'weight': weight,
        'customOrder': customOrder, 'ruleSearch': ruleSearch.toJson(),
        'ruleExplore': ruleExplore.toJson(),
        'ruleBookInfo': ruleBookInfo.toJson(), 'ruleToc': ruleToc.toJson(),
        'ruleContent': ruleContent.toJson(),
      };

  /// Parse one object or an array; skips non-novel and broken entries.
  static ({List<BookSource> ok, List<String> errors}) parseMany(String text) {
    final ok = <BookSource>[];
    final errors = <String>[];
    dynamic decoded;
    try {
      decoded = jsonDecode(text);
    } catch (e) {
      return (ok: ok, errors: ['JSON 解析失败: $e']);
    }
    final list = decoded is List ? decoded : [decoded];
    for (final item in list) {
      try {
        final s = BookSource.fromJson(_m(item));
        if (s.bookSourceUrl.isEmpty) {
          errors.add('缺少 bookSourceUrl: ${s.bookSourceName}');
        } else if (!s.isNovel) {
          errors.add('非小说源已过滤: ${s.bookSourceName} (type=${s.bookSourceType})');
        } else {
          ok.add(s);
        }
      } catch (e) {
        errors.add('书源解析失败: $e');
      }
    }
    return (ok: ok, errors: errors);
  }
}
