// [book-source] Compat tests for analyze_rule / analyze_url / book_source:
// bare CSS steps, :contains/:eq, trailing index, @ownText/@all, prefixes,
// JSONPath extensions, ### marker, single-quote URL options, model fields.
import 'package:anx_reader/book_source/engine/analyze_rule.dart';
import 'package:anx_reader/book_source/engine/analyze_url.dart';
import 'package:anx_reader/book_source/engine/chinese_convert.dart';
import 'package:anx_reader/book_source/engine/js_engine.dart';
import 'package:anx_reader/book_source/engine/webview_js_engine.dart';
import 'package:anx_reader/book_source/models/book_source.dart';
import 'package:anx_reader/book_source/service/source_service.dart';
import 'package:flutter_test/flutter_test.dart';

const _html = '<html><body><div id="main">'
    '<div class="book"><a class="title" href="/b1">书一</a>'
    '<span class="author">作者甲</span></div>'
    '<div class="book"><a class="title" href="/b2">书二</a>'
    '<span class="author">作者乙</span></div>'
    '<p class="intro">Hello <b>bold</b> tail</p>'
    '<div class="pager"><a class="page-link" href="/p1">1</a>'
    '<a class="page-link" href="/p2">2</a>'
    '<a class="page-link" href="/next">下一页</a></div>'
    '<table><tr><td class="L"><a href="/c1">第一章</a></td></tr></table>'
    '<span class="blue">蓝一</span><span class="blue">蓝二</span>'
    '<div data-role="banner">横幅</div>'
    '</div></body></html>';

const _json = '{"data":{"books":['
    '{"name":"甲","price":5,"book-id":"x1"},'
    '{"name":"乙","price":20,"book-id":"x2"},'
    '{"name":"丙","price":30,"book-id":"x3"}],'
    '"list":[{"name":"丁"}]},"title":"总标题"}';

void main() {
  final html = AnalyzeRule(_html, baseUrl: 'https://example.com/list/');
  final json = AnalyzeRule(_json, baseUrl: 'https://example.com/');

  group('attr suffixes', () {
    test('@ownText only direct text nodes', () {
      expect(html.getString('class.intro@ownText'), 'Hello tail');
    });
    test('@all is outerHtml', () {
      expect(html.getString('class.intro@all'), contains('class="intro"'));
      expect(html.getString('id.main@all'), contains('id="main"'));
    });
    test('@textNodes unchanged', () {
      expect(html.getString('class.intro@textNodes'), 'Hello\ntail');
    });
  });

  group('bare CSS steps in default chain', () {
    test('#id and .class', () {
      expect(html.getString('#main@text'), contains('书一'));
      expect(html.getStringList('#main .title@text'), ['书一', '书二']);
      expect(html.getString('.title@text'), '书一');
    });
    test('[attr=value] and [attr]', () {
      expect(html.getString('[data-role="banner"]@text'), '横幅');
      expect(html.getString('[data-role]@text'), '横幅');
    });
    test('descendant combinators', () {
      expect(html.getStringList('div.book a.title@text'), ['书一', '书二']);
      expect(html.getString('td.L a@text'), '第一章');
      expect(html.getString('td.L a@href'), 'https://example.com/c1');
    });
    test('child combinator', () {
      expect(html.getString('div.pager > a@text'), '1');
      expect(html.getString('#main > .pager@text'), contains('下一页'));
    });
    test('trailing index stripped before CSS query', () {
      expect(html.getString('.page-link.-1@href'),
          'https://example.com/next');
      expect(html.getString('.page-link.0@text'), '1');
      expect(html.getString('.blue.0@text'), '蓝一');
      expect(html.getString('.blue.-1@text'), '蓝二');
    });
    test(':contains pseudo-class', () {
      expect(html.getString('a:contains(下一页)@href'),
          'https://example.com/next');
      expect(html.getString("a:contains('下一页')@text"), '下一页');
      expect(html.getString('.pager a:contains(2)@href'),
          'https://example.com/p2');
    });
    test(':eq pseudo-class', () {
      expect(html.getString('.page-link:eq(1)@text'), '2');
      expect(html.getString('.page-link:eq(-1)@text'), '下一页');
    });
    test('@css: with index and :contains', () {
      expect(html.getString('@css:.page-link.-1@href'),
          'https://example.com/next');
      expect(html.getString('@css:a:contains(下一页)@text'), '下一页');
    });
  });

  group('default rule paths unchanged', () {
    test('class/id/tag + index', () {
      expect(html.getString('class.title.1@text'), '书二');
      expect(html.getString('tag.a.0@text'), '书一');
      expect(html.getString('id.main@text'), contains('书一'));
    });
    test('text keyword with index', () {
      expect(html.getString('text.下一页.-1@href'),
          'https://example.com/next');
    });
    test('|| and purification unchanged', () {
      expect(html.getString('class.nope@text||class.title@text'), '书一');
      expect(html.getString('class.title@text##书##册'), '册一');
    });
  });

  group('rule prefixes', () {
    test('css: / xpath: without @', () {
      expect(html.getString('css:.author@text'), '作者甲');
      expect(html.getString("xpath://a[@class='title']/@href"),
          'https://example.com/b1');
      expect(html.getElements('css:.book'), hasLength(2));
      expect(html.getElements("xpath://div[@class='book']"), hasLength(2));
    });
    test('@xpath: unchanged', () {
      expect(html.getString(r"@xpath://span[@class='blue'][2]/text()"),
          '蓝二');
    });
    test('@json: / json:', () {
      expect(json.getString(r'@json:$.title'), '总标题');
      expect(json.getString(r'json:$.title'), '总标题');
      expect(json.getString('json:title'), '总标题');
      expect(json.getElements(r'@json:$.data.books'), hasLength(3));
      expect(json.getElements('json:data.books'), hasLength(3));
    });
  });

  group('getElements JSON', () {
    test('bare dot path on JSON content', () {
      final books = json.getElements('data.books');
      expect(books, hasLength(3));
      expect(books[0].getString('name'), '甲');
      expect(books[2].getString(r'$.name'), '丙');
    });
    test('single List node expands to elements', () {
      final list = json.getElements(r'$.data.list');
      expect(list, hasLength(1));
      expect(list.first.getString('name'), '丁');
      expect(json.getElements(r'$.data.books'), hasLength(3));
    });
    test('[*] unchanged', () {
      expect(json.getElements(r'$.data.books[*]'), hasLength(3));
    });
    test('HTML list sub-contexts', () {
      final books = html.getElements('class.book');
      expect(books, hasLength(2));
      expect(books.first.getString('class.title@text'), '书一');
      expect(html.getElements('.book'), hasLength(2));
    });
  });

  group('JSONPath extensions', () {
    test('negative index', () {
      expect(json.getString(r'$.data.books[-1].name'), '丙');
    });
    test('union index', () {
      expect(json.getStringList(r'$.data.books[0,2].name'), ['甲', '丙']);
    });
    test('filter by string and number', () {
      expect(json.getString(r"$.data.books[?(@.name=='乙')].price"), '20');
      expect(json.getStringList(r'$.data.books[?(@.price>10)].name'),
          ['乙', '丙']);
      expect(json.getStringList(r'$.data.books[?(@.price<=5)].name'),
          ['甲']);
    });
    test('double-quoted and hyphenated keys', () {
      expect(json.getString(r'$.data.books[0]["book-id"]'), 'x1');
      expect(json.getString(r'$.data.books[0].book-id'), 'x1');
      expect(json.getString(r"$.data.books[1]['name']"), '乙');
    });
    test('recursive descent unchanged', () {
      final names = json.getStringList(r'$..name');
      expect(names, hasLength(4));
      expect(names, containsAll(['甲', '乙', '丙', '丁']));
    });
    test('bare path in getString', () {
      expect(json.getString('data.books[1].name'), '乙');
    });
  });

  group('trailing ### list marker', () {
    test('stripped in getString/getStringList/getElements', () {
      expect(html.getString('class.title@text###'), '书一');
      expect(json.getStringList(r'$.data.books[*].name###'),
          ['甲', '乙', '丙']);
      expect(html.getElements('class.book###'), hasLength(2));
      expect(json.getElements(r'$.data.books###'), hasLength(3));
    });
    test('purification before ### still applies', () {
      expect(json.getString(r'$.title##总##大###'), '大标题');
    });
  });

  group('AnalyzeUrl options', () {
    test('single-quoted JSON options', () {
      final u = AnalyzeUrl.parse(
        "https://example.com/search,{'method':'POST',"
        "'body':'key={{key}}&page={{page}}'}",
        key: '斗破',
        page: 2,
      );
      expect(u.url, 'https://example.com/search');
      expect(u.method, 'POST');
      expect(u.body, 'key=斗破&page=2');
    });
    test('single-quoted headers and unquoted keys', () {
      final u = AnalyzeUrl.parse(
          "https://example.com/,{'headers':{'User-Agent':'UA1'}}");
      expect(u.headers['User-Agent'], 'UA1');
      expect(
          AnalyzeUrl.parse("https://example.com/x,{method:'POST'}").method,
          'POST');
    });
    test('escaped quote inside single-quoted body', () {
      final u =
          AnalyzeUrl.parse(r"https://example.com/x,{'body':'it\'s'}");
      expect(u.body, "it's");
    });
    test('js option stored in jsOption', () {
      expect(
          AnalyzeUrl.parse('https://example.com/x,{"js":"return 1;"}')
              .jsOption,
          'return 1;');
      final u = AnalyzeUrl.parse("https://example.com/x,{'js':'var a=1;'}");
      expect(u.jsOption, 'var a=1;');
      expect(u.url, 'https://example.com/x');
      expect(AnalyzeUrl.parse('https://example.com/').jsOption, isNull);
    });
    test('type option recognized and stripped from url', () {
      expect(AnalyzeUrl.parse("https://example.com/x,{'type':'image'}").url,
          'https://example.com/x');
    });
    test('strict JSON options and arithmetic unchanged', () {
      final u = AnalyzeUrl.parse(
          'https://example.com/x,{"method":"POST","body":"a=1"}');
      expect(u.method, 'POST');
      expect(u.body, 'a=1');
      expect(
          AnalyzeUrl.parse('https://example.com/list/{{page-1}}.html',
                  page: 3)
              .url,
          'https://example.com/list/2.html');
    });
  });

  group('BookSource model fields', () {
    final source = BookSource.fromJson(<String, dynamic>{
      'bookSourceUrl': 'https://example.com',
      'bookSourceName': '测试源',
      'concurrentRate': '1000',
      'bookUrlPattern': r'https://example\.com/book/\d+',
      'variableComment': '变量说明',
      'header': "{'User-Agent':'UA','Referer':'https://example.com'}",
      'ruleBookInfo': {
        'init': 'initJs',
        'canReName': true,
        'downloadUrls': 'dlRule',
      },
      'ruleToc': {
        'isPay': 'payRule',
        'preUpdateJs': 'preJs',
        'formatJs': 'fmtJs',
      },
      'ruleContent': {
        'subContent': 'sub',
        'webJs': 'webJsCode',
        'imageStyle': 'FULL',
        'imageDecode': 'decodeJs',
        'payAction': 'pay',
        'callBackJs': 'cbJs',
      },
    });

    test('new fields parsed', () {
      expect(source.concurrentRate, '1000');
      expect(source.bookUrlPattern, r'https://example\.com/book/\d+');
      expect(source.variableComment, '变量说明');
      expect(source.ruleBookInfo.init, 'initJs');
      expect(source.ruleBookInfo.canReName, 'true');
      expect(source.ruleBookInfo.downloadUrls, 'dlRule');
      expect(source.ruleToc.isPay, 'payRule');
      expect(source.ruleToc.preUpdateJs, 'preJs');
      expect(source.ruleToc.formatJs, 'fmtJs');
      expect(source.ruleContent.subContent, 'sub');
      expect(source.ruleContent.webJs, 'webJsCode');
      expect(source.ruleContent.imageStyle, 'FULL');
      expect(source.ruleContent.imageDecode, 'decodeJs');
      expect(source.ruleContent.payAction, 'pay');
      expect(source.ruleContent.callBackJs, 'cbJs');
    });

    test('new fields survive toJson round trip', () {
      final j = source.toJson();
      expect(j['concurrentRate'], '1000');
      expect(j['bookUrlPattern'], r'https://example\.com/book/\d+');
      expect(j['variableComment'], '变量说明');
      expect((j['ruleBookInfo'] as Map)['init'], 'initJs');
      expect((j['ruleBookInfo'] as Map)['canReName'], 'true');
      expect((j['ruleBookInfo'] as Map)['downloadUrls'], 'dlRule');
      expect((j['ruleToc'] as Map)['isPay'], 'payRule');
      expect((j['ruleToc'] as Map)['preUpdateJs'], 'preJs');
      expect((j['ruleToc'] as Map)['formatJs'], 'fmtJs');
      expect((j['ruleContent'] as Map)['subContent'], 'sub');
      expect((j['ruleContent'] as Map)['webJs'], 'webJsCode');
      expect((j['ruleContent'] as Map)['imageStyle'], 'FULL');
      expect((j['ruleContent'] as Map)['imageDecode'], 'decodeJs');
      expect((j['ruleContent'] as Map)['payAction'], 'pay');
      expect((j['ruleContent'] as Map)['callBackJs'], 'cbJs');
      final again = BookSource.fromJson(j);
      expect(again.ruleContent.callBackJs, 'cbJs');
      expect(again.ruleToc.formatJs, 'fmtJs');
      expect(again.concurrentRate, '1000');
    });

    test('headerMap single-quoted JSON', () {
      expect(source.headerMap['User-Agent'], 'UA');
      expect(source.headerMap['Referer'], 'https://example.com');
    });

    test('headerMap script header and strict JSON', () {
      BookSource withHeader(String h) => BookSource.fromJson(
          <String, dynamic>{'bookSourceUrl': 'x', 'header': h});
      expect(withHeader('<js>return "{}"</js>').headerMap, isEmpty);
      expect(withHeader('@js:return {}').headerMap, isEmpty);
      expect(withHeader('{"User-Agent":"UA2"}').headerMap['User-Agent'],
          'UA2');
      expect(withHeader('').headerMap, isEmpty);
    });
  });

  group('chinese t2s/s2t', () {
    test('traditional to simplified', () {
      expect(chineseT2S('這是一個測試，學習國語漢字'), '这是一个测试，学习国语汉字');
      expect(chineseT2S('閱讀下載章節內容'), '阅读下载章节内容');
      expect(chineseT2S('帳號密碼驗證碼'), '账号密码验证码');
    });
    test('simplified to traditional', () {
      expect(chineseS2T('这是一个测试，学习国语汉字'), '這是一個測試，學習國語漢字');
      expect(chineseS2T('阅读下载章节内容'), '閱讀下載章節內容');
      expect(chineseS2T('账号密码验证码'), '帳號密碼驗證碼');
    });
    test('ambiguous phrases and passthrough', () {
      expect(chineseS2T('头发和发现'), '頭髮和發現');
      expect(chineseT2S('頭髮和發現'), '头发和发现');
      expect(chineseS2T('干杯干净干活'), '乾杯乾淨幹活');
      expect(chineseS2T('皇后在里面'), '皇后在裡面');
      expect(chineseT2S('abc123'), 'abc123');
      expect(chineseS2T(''), '');
    });
  });

  group('bookUrlPattern matching', () {
    BookSource src(String url, String pattern) => BookSource.fromJson(
        <String, dynamic>{
          'bookSourceUrl': url,
          'bookSourceName': url,
          'bookUrlPattern': pattern,
        });
    test('regex match and non-match', () {
      final s = src('https://example.com', r'https://example\.com/book/\d+');
      expect(s.matchesBookUrl('https://example.com/book/123'), isTrue);
      expect(s.matchesBookUrl('https://example.com/list/123'), isFalse);
    });
    test('escaped slashes and inline flags normalized', () {
      final s = src('https://example.com',
          r'(?i)https?:\/\/example\.com\/book\/\d+.*');
      expect(s.matchesBookUrl('HTTPS://EXAMPLE.COM/book/9'), isTrue);
    });
    test('empty or invalid pattern never matches', () {
      expect(src('https://a.com', '').matchesBookUrl('https://a.com/b/1'),
          isFalse);
      expect(src('https://a.com', '([').matchesBookUrl('https://a.com/b/1'),
          isFalse);
    });
    test('matchingSourcesForUrl pattern first, host fallback', () {
      final service = SourceService();
      final a = src('https://a.com', r'a\.com/book/\d+');
      final b = src('https://b.com', '');
      expect(service.matchingSourcesForUrl([a, b], 'https://a.com/book/1'),
          [a]);
      expect(service.matchingSourcesForUrl([a, b], 'https://b.com/x/1'), [b]);
      expect(service.matchingSourcesForUrl([a, b], 'https://c.com/x/1'),
          isEmpty);
    });
  });

  group('cross-source isolation helpers', () {
    test('stripScriptWrapper removes rule wrappers only', () {
      expect(WebViewJsEngine.stripScriptWrapper('<js>result</js>'), 'result');
      expect(WebViewJsEngine.stripScriptWrapper(' @js: result '), 'result');
      expect(WebViewJsEngine.stripScriptWrapper('result'), 'result');
      expect(WebViewJsEngine.stripScriptWrapper('{a:1}'), '{a:1}');
    });

    test('chained rule after </js> applies to script output', () async {
      final service = SourceService(jsEngine: _FixedJsEngine());
      final source = BookSource.fromJson(<String, dynamic>{
        'bookSourceUrl': 'https://example.com',
        'bookSourceName': 'x',
      });
      final value = await service.getValue(
          source, html, '<js>fetchBooks()</js>\$.data.books');
      expect(value, contains('"name":"甲"'));
      expect(value, contains('"name":"乙"'));
      final scalar = await service.getValue(
          source, html, '<js>fetchTitle()</js>\$.title');
      expect(scalar, '总标题');
    });
  });

  group('mixed html/json explore rules', () {
    test('JSON node: a.0 falls back to name and {id} template', () {
      final rule = AnalyzeRule(
          '{"data":{"books":[{"id":123,"name":"甲书"}]}}',
          baseUrl: 'https://example.com/');
      final nodes = rule.getElements(r'.rank-book||$.data.books[*]');
      expect(nodes.length, 1);
      expect(nodes.first.getString('a.0@text||name'), '甲书');
      expect(
          nodes.first.getString(
              r'a.0@href||https://example.com/book/{$.id}.html'),
          'https://example.com/book/123.html');
      expect(nodes.first.getString(r'https://example.com/book/{id}.html'),
          'https://example.com/book/123.html');
    });

    test('HTML node that is itself the link: a.0 self-matches', () {
      final rule = AnalyzeRule(
          '<html><body><a class="rank-book" href="/book/9.html">乙书</a>'
          '</body></html>',
          baseUrl: 'https://example.com/list/');
      final nodes = rule.getElements(r'.rank-book||$.data.books[*]');
      expect(nodes.length, 1);
      expect(nodes.first.getString('a.0@text||name'), '乙书');
      expect(
          nodes.first.getString(
              r'a.0@href||https://example.com/book/{$.id}.html'),
          'https://example.com/book/9.html');
    });
  });

  group('json prefix and filter', () {
    final rule = AnalyzeRule(
        '{"data":[{"novelName":"甲"},{"novelname":"乙"},{"other":1}]}');
    test('@JSon case-insensitive with existence filter union', () {
      final els =
          rule.getElements(r'@JSon:$.*[?(@.novelName)]&&$.*[?(@.novelname)]');
      expect(els.length, 2);
      expect(rule.getString(r'@Json:$.data[0].novelName'), '甲');
    });
  });
}
