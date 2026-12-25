// [book-source] Legado-compatible book source model. Novel sources only.
import 'dart:convert';

String _s(dynamic v) => v?.toString() ?? '';
int _i(dynamic v) => v is int ? v : int.tryParse(_s(v)) ?? 0;
bool _b(dynamic v, bool d) =>
    v is bool ? v : (v == null ? d : _s(v) == 'true' || _s(v) == '1');
Map<String, dynamic> _m(dynamic v) =>
    v is Map ? v.map((k, e) => MapEntry(k.toString(), e)) : {};

/// jsonDecode with a lenient fallback for JS-style objects (single-quoted
/// strings, unquoted keys, trailing commas), as many Legado sources write
/// headers like {'User-Agent':'...'} instead of strict JSON. Returns null
/// when neither form parses. Mirrors the options parser in analyze_url.
dynamic _decodeLooseJson(String text) {
  try {
    return jsonDecode(text);
  } catch (_) {}
  try {
    return jsonDecode(_loosenJson(text));
  } catch (_) {
    return null;
  }
}

String _loosenJson(String s) {
  final out = StringBuffer();
  var inSingle = false;
  var inDouble = false;
  var i = 0;
  bool isIdentStart(String c) => RegExp(r'[A-Za-z_$]').hasMatch(c);
  bool isIdentChar(String c) => RegExp(r'[A-Za-z0-9_$]').hasMatch(c);
  while (i < s.length) {
    final c = s[i];
    if (inSingle) {
      if (c == r'\' && i + 1 < s.length) {
        final n = s[i + 1];
        if (n == "'") {
          out.write("'");
        } else if (n == '"') {
          out.write(r'\"');
        } else {
          out.write(c);
          out.write(n);
        }
        i += 2;
      } else if (c == "'") {
        inSingle = false;
        out.write('"');
        i++;
      } else if (c == '"') {
        out.write(r'\"');
        i++;
      } else if (c == '\n') {
        out.write(r'\n');
        i++;
      } else if (c == '\r') {
        out.write(r'\r');
        i++;
      } else if (c == '\t') {
        out.write(r'\t');
        i++;
      } else {
        out.write(c);
        i++;
      }
    } else if (inDouble) {
      out.write(c);
      i++;
      if (c == r'\' && i < s.length) {
        out.write(s[i]);
        i++;
      } else if (c == '"') {
        inDouble = false;
      }
    } else if (c == "'") {
      inSingle = true;
      out.write('"');
      i++;
    } else if (c == '"') {
      inDouble = true;
      out.write(c);
      i++;
    } else if (c == ',') {
      var j = i + 1;
      while (j < s.length && ' \t\n\r'.contains(s[j])) {
        j++;
      }
      if (j >= s.length || (s[j] != '}' && s[j] != ']')) out.write(c);
      i++;
    } else if (isIdentStart(c)) {
      var j = i;
      while (j < s.length && isIdentChar(s[j])) {
        j++;
      }
      final word = s.substring(i, j);
      if (word == 'true' || word == 'false' || word == 'null') {
        out.write(word);
      } else {
        out.write('"$word"');
      }
      i = j;
    } else {
      out.write(c);
      i++;
    }
  }
  return out.toString();
}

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
  String init, canReName, downloadUrls, relatedBooks;
  BookInfoRule.fromJson(Map<String, dynamic> j)
      : name = _s(j['name']), author = _s(j['author']), intro = _s(j['intro']),
        kind = _s(j['kind']), lastChapter = _s(j['lastChapter']),
        coverUrl = _s(j['coverUrl']), tocUrl = _s(j['tocUrl']),
        wordCount = _s(j['wordCount']), init = _s(j['init']),
        canReName = _s(j['canReName']), downloadUrls = _s(j['downloadUrls']),
        relatedBooks = _s(j['relatedBooks']);
  Map<String, dynamic> toJson() => {
        'name': name, 'author': author, 'intro': intro, 'kind': kind,
        'lastChapter': lastChapter, 'coverUrl': coverUrl, 'tocUrl': tocUrl,
        'wordCount': wordCount, 'init': init, 'canReName': canReName,
        'downloadUrls': downloadUrls, 'relatedBooks': relatedBooks,
      };
}

class TocRule {
  String chapterList, chapterName, chapterUrl, isVolume, isVip, updateTime,
      nextTocUrl;
  String isPay, preUpdateJs, formatJs, chapterInfo;
  TocRule.fromJson(Map<String, dynamic> j)
      : chapterList = _s(j['chapterList']),
        chapterName = _s(j['chapterName']), chapterUrl = _s(j['chapterUrl']),
        isVolume = _s(j['isVolume']), isVip = _s(j['isVip']),
        updateTime = _s(j['updateTime']), nextTocUrl = _s(j['nextTocUrl']),
        isPay = _s(j['isPay']), preUpdateJs = _s(j['preUpdateJs']),
        formatJs = _s(j['formatJs']),
        chapterInfo = _s(j['chapterInfo'] ?? j['updateTime']);
  Map<String, dynamic> toJson() => {
        'chapterList': chapterList, 'chapterName': chapterName,
        'chapterUrl': chapterUrl, 'isVolume': isVolume, 'isVip': isVip,
        'updateTime': updateTime, 'nextTocUrl': nextTocUrl, 'isPay': isPay,
        'preUpdateJs': preUpdateJs, 'formatJs': formatJs,
        'chapterInfo': chapterInfo,
      };
}

class ContentRule {
  String content, nextContentUrl, title, replaceRegex;
  String subContent, webJs, imageStyle, imageDecode, payAction, callBackJs;
  String sourceRegex;
  ContentRule.fromJson(Map<String, dynamic> j)
      : content = _s(j['content']),
        nextContentUrl = _s(j['nextContentUrl']), title = _s(j['title']),
        replaceRegex = _s(j['replaceRegex']),
        subContent = _s(j['subContent']), webJs = _s(j['webJs']),
        imageStyle = _s(j['imageStyle']), imageDecode = _s(j['imageDecode']),
        payAction = _s(j['payAction']), callBackJs = _s(j['callBackJs']),
        sourceRegex = _s(j['sourceRegex']);
  Map<String, dynamic> toJson() => {
        'content': content, 'nextContentUrl': nextContentUrl, 'title': title,
        'replaceRegex': replaceRegex, 'subContent': subContent,
        'webJs': webJs, 'imageStyle': imageStyle,
        'imageDecode': imageDecode, 'payAction': payAction,
        'callBackJs': callBackJs,
      };
}

class BookSource {
  String bookSourceUrl, bookSourceName, bookSourceGroup, bookSourceComment;
  int bookSourceType; // 0 = novel; other types are filtered on import.
  bool enabled, enabledExplore, enabledCookieJar, customButton;
  String searchUrl, exploreUrl, header, loginUrl, loginUi, loginCheckJs,
      jsLib, eventListener;
  String concurrentRate, bookUrlPattern, variableComment, coverDecodeJs;
  String exploreScreen;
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
        concurrentRate = _s(j['concurrentRate']),
        bookUrlPattern = _s(j['bookUrlPattern']),
        variableComment = _s(j['variableComment']),
        coverDecodeJs = _s(j['coverDecodeJs']),
        exploreScreen = _s(j['exploreScreen']),
        lastUpdateTime = _i(j['lastUpdateTime']),
        respondTime = _i(j['respondTime']), weight = _i(j['weight']),
        customOrder = _i(j['customOrder']),
        ruleSearch = SearchRule.fromJson(_m(j['ruleSearch'])),
        ruleExplore = SearchRule.fromJson(_m(j['ruleExplore'])),
        ruleBookInfo = BookInfoRule.fromJson(_m(j['ruleBookInfo'])),
        ruleToc = TocRule.fromJson(_m(j['ruleToc'])),
        ruleContent = ContentRule.fromJson(_m(j['ruleContent']));

  bool get isNovel => bookSourceType == 0;

  /// Whether [url] is a book-detail URL for this source, per the
  /// Legado bookUrlPattern regex. Empty pattern never matches (it
  /// would otherwise claim every URL); an invalid pattern is treated
  /// as no match instead of throwing. Patterns written for Java/JS
  /// regex (escaped slashes, inline (?i) flags) are normalized for
  /// Dart's RegExp.
  bool matchesBookUrl(String url) {
    final pattern = bookUrlPattern.trim();
    final target = url.trim();
    if (pattern.isEmpty || target.isEmpty) return false;
    var normalized = pattern.replaceAll(r'\/', '/');
    var caseSensitive = true;
    final inlineFlags = RegExp(r'^\(\?([a-zA-Z]+)\)').firstMatch(normalized);
    if (inlineFlags != null) {
      if (inlineFlags.group(1)!.contains('i')) caseSensitive = false;
      normalized = normalized.substring(inlineFlags.end);
    }
    try {
      return RegExp(normalized, caseSensitive: caseSensitive)
          .hasMatch(target);
    } catch (_) {
      return false;
    }
  }
  bool get needsJs =>
      jsLib.isNotEmpty ||
      exploreUrl.contains('@js:') ||
      searchUrl.contains('@js:') ||
      loginUrl.contains('function');

  Map<String, String> get headerMap {
    final h = header.trim();
    if (h.isEmpty) return {};
    // Script headers are evaluated by the service layer, not parsed here.
    if (h.startsWith('<js>') || h.startsWith('@js:') || h.startsWith('@js')) {
      return {};
    }
    final d = _decodeLooseJson(h);
    if (d is Map) return d.map((k, v) => MapEntry('$k', '$v'));
    return {};
  }

  Map<String, dynamic> toJson() => {
        ...raw,
        'bookSourceUrl': bookSourceUrl, 'bookSourceName': bookSourceName,
        'bookSourceGroup': bookSourceGroup,
        'bookSourceComment': bookSourceComment,
        'bookSourceType': bookSourceType, 'enabled': enabled,
        'enabledExplore': enabledExplore,
        'enabledCookieJar': enabledCookieJar, 'customButton': customButton,
        'searchUrl': searchUrl,
        'exploreUrl': exploreUrl, 'header': header, 'loginUrl': loginUrl,
        'loginUi': loginUi, 'loginCheckJs': loginCheckJs, 'jsLib': jsLib,
        'eventListener': eventListener, 'coverDecodeJs': coverDecodeJs,
        'exploreScreen': exploreScreen,
        'concurrentRate': concurrentRate, 'bookUrlPattern': bookUrlPattern,
        'variableComment': variableComment,
        'lastUpdateTime': lastUpdateTime, 'respondTime': respondTime,
        'weight': weight,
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
