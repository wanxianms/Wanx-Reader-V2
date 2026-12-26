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

  test('subdomain login jar reaches apex content host', () async {
    SharedPreferences.setMockInitialValues({});
    final http = SourceHttp();
    await http.ensureCookiesLoaded();
    // Login redirect collected the session under a subdomain jar;
    // chapters are fetched from the apex host.
    http.mergeCookieString('https://www.example.com/', 'session=abc',
        fromLogin: true, sourceUrl: sourceUrl);
    expect(http.cookieString('https://example.com/reader/1',
        sourceUrl: sourceUrl), contains('session=abc'));
    // Exact-host cookie wins over the subdomain login jar.
    http.mergeCookieString('https://example.com/', 'session=apex',
        fromLogin: true, sourceUrl: sourceUrl);
    expect(http.cookieString('https://example.com/reader/1',
        sourceUrl: sourceUrl), contains('session=apex'));
    // Non-login subdomain cookies do not widen to the apex.
    http.mergeCookieString('https://cdn.example.com/', 'track=1',
        sourceUrl: sourceUrl);
    expect(http.cookieString('https://example.com/reader/1',
        sourceUrl: sourceUrl), isNot(contains('track=1')));
  });

  test('login sync merge does not wipe earlier session cookies', () async {
    SharedPreferences.setMockInitialValues({});
    final http = SourceHttp();
    await http.ensureCookiesLoaded();
    http.mergeCookieString('https://example.com/login', 'session=abc; uid=7',
        fromLogin: true, sourceUrl: sourceUrl);
    // A later sync that only sees an anonymous subset must not
    // replace the jar and lose the session cookie.
    http.mergeCookieString('https://example.com/', 'track=1',
        fromLogin: true, sourceUrl: sourceUrl);
    final cookie =
        http.cookieString('https://example.com/reader/1', sourceUrl: sourceUrl);
    expect(cookie, contains('session=abc'));
    expect(cookie, contains('uid=7'));
  });
}
