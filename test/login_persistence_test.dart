// Login session persistence: cookies saved by one SourceHttp
// instance must be readable by a fresh instance (app restart)
// after ensureCookiesLoaded, including parent-domain jars.
import 'dart:convert';

import 'package:anx_reader/book_source/network/source_http.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const sourceUrl = 'https://example.com';

  test('login cookies survive a fresh instance (restart)', () async {
    SharedPreferences.setMockInitialValues({});
    final first = SourceHttp();
    await first.ensureCookiesLoaded();
    first.setCookieString('https://example.com/login', 'session=abc; uid=7',
        fromLogin: true, sourceUrl: sourceUrl);
    await first.flushCookies();

    // Fresh instance = app restart: in-memory jar starts empty.
    final second = SourceHttp();
    expect(second.cookieString('https://example.com/', sourceUrl: sourceUrl),
        isEmpty);
    await second.ensureCookiesLoaded();
    expect(second.cookieString('https://example.com/', sourceUrl: sourceUrl),
        contains('session=abc'));
    // Parent-domain login cookie reaches the API subdomain.
    expect(
        second.cookieString('https://api.example.com/', sourceUrl: sourceUrl),
        contains('session=abc'));
    // Other sources never see it.
    expect(
        second.cookieString('https://example.com/',
            sourceUrl: 'https://other.example'),
        isEmpty);
    expect(second.allCookieStrings(sourceUrl: sourceUrl)['example.com'],
        contains('uid=7'));
  });

  test('persist before load does not erase the saved session', () async {
    SharedPreferences.setMockInitialValues({
      'book_source_cookies': jsonEncode({
        'v': 2,
        'cookies': {
          '$sourceUrl\nexample.com': {'session': 'saved'},
        },
        'loginJars': ['$sourceUrl\nexample.com'],
      }),
    });
    final http = SourceHttp();
    // A write scheduled before the disk copy loaded must merge
    // with it, not overwrite it with the empty in-memory jar.
    http.setCookieString('https://cdn.example.com/', 'track=1',
        sourceUrl: sourceUrl);
    await http.flushCookies();
    await http.ensureCookiesLoaded();
    expect(http.cookieString('https://example.com/', sourceUrl: sourceUrl),
        contains('session=saved'));
  });
}
