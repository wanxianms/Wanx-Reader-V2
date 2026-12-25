import 'dart:io' as io;

import 'package:anx_reader/models/remote_file.dart';
import 'package:anx_reader/service/sync/sync_client_base.dart';
import 'package:anx_reader/utils/get_path/get_temp_dir.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/platform_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:anx_reader/config/shared_preference_provider.dart';
import 'package:uuid/uuid.dart';
import 'package:webdav_client/webdav_client.dart';

/// A sync failure labelled with the step and remote path that failed, so
/// the toast/log says e.g. which directory listing conflicted instead of
/// a bare "DioException [bad response]: Conflict".
class SyncStepException implements Exception {
  final String step;
  final String path;
  final Object cause;

  const SyncStepException(this.step, this.path, this.cause);

  int? get statusCode =>
      cause is DioException ? (cause as DioException).response?.statusCode : null;

  @override
  String toString() {
    final code = statusCode;
    final detail = cause is DioException
        ? ((cause as DioException).response?.statusMessage ??
            (cause as DioException).type.name)
        : '$cause';
    return 'WebDAV $step失败${code != null ? '（HTTP $code）' : ''}：$path — $detail';
  }
}

class WebdavClient extends SyncClientBase {
  late Client _client;
  late Map<String, dynamic> _config;

  WebdavClient({
    required String url,
    required String username,
    required String password,
  }) {
    _config = {
      'url': url,
      'username': username,
      'password': password,
    };
    _initClient();
  }

  void _initClient() {
    _client = newClient(
      _config['url'],
      user: _config['username'],
      password: _config['password'],
      debug: false,
    )
      ..setHeaders({
        'accept-charset': 'utf-8',
        'Content-Type': 'application/octet-stream'
      })
      ..setConnectTimeout(8000);

    // Apply opt-in custom CA / self-signed trust to the WebDAV Dio client.
    // HttpOverrides covers most HttpClient usage; set adapter explicitly too.
    if (Prefs().trustUserCertificates) {
      _client.c.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          final client = io.HttpClient();
          client.badCertificateCallback =
              (io.X509Certificate cert, String host, int port) => true;
          return client;
        },
      );
    }
  }

  // Some hosted WebDAV services (e.g. Nutstore/Jianguoyun) do not support
  // LOCK, conditional MOVE or If-None-Match, answer 409 instead of 404
  // for paths whose parent collection is missing, and require the parent
  // folder to exist before PUT. For those, use the simple path: create
  // collections segment by segment, then direct PUT + read-back verify.
  bool get _simpleMode {
    final host = Uri.tryParse(_config['url'] as String? ?? '')?.host ?? '';
    return host == 'dav.jianguoyun.com' || host.endsWith('.jianguoyun.com');
  }

  /// Run one sync step, logging it and labelling any failure with the
  /// step name and remote path. Already-labelled failures pass through.
  Future<T> _step<T>(
    String step,
    String path,
    Future<T> Function() run,
  ) async {
    AnxLog.info('WebDAV $step: $path');
    try {
      return await run();
    } catch (e) {
      if (e is SyncStepException) rethrow;
      AnxLog.severe('WebDAV $step failed: $path -> $e');
      throw SyncStepException(step, path, e);
    }
  }

  @override
  Future<void> ping() => _step('连接测试', '/', () async {
        int count = 0;
        while (true) {
          try {
            await _client.ping();
            return;
          } catch (e) {
            // Some servers answer OPTIONS on the root with 404/405/409
            // even though PROPFIND works; that still proves connectivity.
            final code =
                e is DioException ? e.response?.statusCode : null;
            if (code == 404 || code == 405 || code == 409) {
              await _client.readProps('/');
              AnxLog.warning(
                  'WebDAV OPTIONS / returned $code; PROPFIND / ok');
              return;
            }
            count++;
            if (count >= 3) rethrow;
            AnxLog.warning('WebDAV ping failed, retrying... ($count)');
          }
        }
      });

  @override
  Future<void> testFullCapabilities() async {
    // Some servers ignore hidden paths. A random name makes this a separate
    // visible probe even when multiple clients test at the same time.
    final testDir = 'anx/connection-test-${const Uuid().v4()}';
    final testFile = '$testDir/test.txt';
    io.Directory? localProbe;
    var ownsRemoteProbe = false;
    var uploadAttempted = false;

    try {
      AnxLog.info('WebDAV full test: Starting comprehensive test');
      localProbe = await (await getAnxTempDir()).createTemp('webdav-test-');
      final localTestFile = io.File('${localProbe.path}/upload.txt');
      final downloadTestFile = io.File('${localProbe.path}/download.txt');
      final testContent = 'Wanx Reader WebDAV Test\n'
          'Test Time: ${DateTime.now()}\n'
          'Platform: ${AnxPlatform.type.name}\n'
          'Probe: $testDir\n';
      await localTestFile.writeAsString(testContent);

      try {
        await mkdirAll('anx');
        // Only a 201 response proves this call created the probe
        // collection. Servers disagree on the trailing slash; try both.
        var response = await _client.c
            .wdMkcol(_client, _simpleMode ? '/$testDir/' : '/$testDir');
        if (response.statusCode == 409) {
          response = await _client.c
              .wdMkcol(_client, _simpleMode ? '/$testDir' : '/$testDir/');
        }
        if (response.statusCode != io.HttpStatus.created) {
          throw StateError(
              'MKCOL /$testDir returned ${response.statusCode}');
        }
        ownsRemoteProbe = true;
      } catch (e) {
        AnxLog.severe('WebDAV full test: Failed to create directory: $e');
        throw Exception('创建测试目录失败：$testDir — $e');
      }

      try {
        uploadAttempted = true;
        await uploadFile(localTestFile.path, testFile, replace: false);
      } catch (e) {
        AnxLog.severe('WebDAV full test: Failed to upload file: $e');
        throw Exception('上传测试文件失败：$testFile — $e');
      }

      final String downloadedContent;
      try {
        await downloadFile(testFile, downloadTestFile.path);
        downloadedContent = await downloadTestFile.readAsString();
      } catch (e) {
        AnxLog.severe('WebDAV full test: Failed to download file: $e');
        throw Exception('下载测试文件失败：$testFile — $e');
      }
      if (downloadedContent != testContent) {
        AnxLog.severe(
            'WebDAV full test: Downloaded test content did not match');
        throw Exception('Test file content mismatch, data integrity issue');
      }

      AnxLog.info('WebDAV full test: All tests passed successfully');
    } finally {
      if (ownsRemoteProbe) {
        if (uploadAttempted) {
          try {
            await remove(testFile);
          } catch (e) {
            AnxLog.warning(
                'WebDAV full test: Could not clean up test file: $e');
          }
        }
        try {
          // WebDAV DELETE can be recursive. Never delete an unverified or
          // non-empty collection, even though this probe has a random name.
          if ((await readDir(testDir)).isEmpty) await remove(testDir);
        } catch (e) {
          AnxLog.warning(
              'WebDAV full test: Could not clean up test directory: $e');
        }
      }
      try {
        if (localProbe != null) await localProbe.delete(recursive: true);
      } catch (e) {
        AnxLog.warning('WebDAV full test: Could not clean up local files: $e');
      }
    }
  }

  static bool _isConflict(Object e) =>
      e is DioException && e.response?.statusCode == 409;

  static int? _statusOf(Object e) =>
      e is DioException ? e.response?.statusCode : null;

  /// Raw existence check (no step labelling): 404 and 409 both mean
  /// "not there" for some servers when a parent collection is missing.
  Future<bool> _existsRaw(String path) async {
    try {
      await _client.readProps(_safeEncodePath(path));
      return true;
    } on DioException catch (e) {
      if (e.response?.statusCode == 404 || _isConflict(e)) return false;
      rethrow;
    }
  }

  /// MKCOL one collection, trying with and without a trailing slash
  /// (servers disagree). True when created or already present.
  Future<bool> _mkcol(String path) async {
    for (final variant in [path, '$path/']) {
      final response =
          await _client.c.wdMkcol(_client, _safeEncodePath(variant));
      final code = response.statusCode;
      if (code == 201 || code == 405) return true;
      AnxLog.warning('WebDAV MKCOL $variant -> HTTP $code');
      if (code != 409) return false;
    }
    return false;
  }

  @override
  Future<void> mkdirAll(String path) => _step('创建目录', path, () async {
        // Create segment by segment from the root: a single MKCOL of the
        // full path fails with 409 when any parent (including a missing
        // directory inside the configured WebDAV root URL) is absent.
        final segments =
            path.split('/').where((segment) => segment.isNotEmpty).toList();
        var current = '';
        for (final segment in segments) {
          current = current.isEmpty ? segment : '$current/$segment';
          if (await _mkcol(current)) continue;
          if (await _existsRaw(current)) continue;
          throw StateError(
              '无法创建目录 $current（父目录不存在或服务器拒绝，请检查 WebDAV 地址的根路径）');
        }
      });

  @override
  Future<bool> isExist(String path) async {
    return (await readProps(path)) != null;
  }

  @override
  Future<List<RemoteFile>> readDir(String path) =>
      _step('列目录', path, () async {
        for (var attempt = 0;; attempt++) {
          try {
            final files =
                await _client.readDir(_safeEncodePath(path));
            AnxLog.info(
                'WebDAV 列目录 $path: ${files.length} 个条目');
            return files.map((file) => file.toRemoteFile()).toList();
          } on DioException catch (e) {
            // A leftover lock/probe can make PROPFIND briefly conflict.
            if (_isConflict(e) && attempt == 0) {
              await Future<void>.delayed(const Duration(seconds: 1));
              continue;
            }
            rethrow;
          }
        }
      });

  @override
  Future<RemoteFile?> readProps(String path) =>
      _step('查询文件', path, () async {
        for (var attempt = 0;; attempt++) {
          try {
            return (await _client.readProps(_safeEncodePath(path)))
                .toRemoteFile();
          } on DioException catch (error) {
            if (error.response?.statusCode == 404) return null;
            if (_isConflict(error) && attempt == 0) {
              await Future<void>.delayed(const Duration(seconds: 1));
              continue;
            }
            if (_isConflict(error)) {
              // Some servers answer 409 instead of 404 when the file or
              // its parent collection does not exist. Only report
              // "missing" after confirming via the parent listing, so a
              // real conflict on an existing file is never masked.
              if (await _confirmedMissing(path)) return null;
            }
            rethrow;
          }
        }
      });

  /// True only when the parent listing proves [path] is absent, or the
  /// parent itself is absent.
  Future<bool> _confirmedMissing(String path) async {
    final clean = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    final split = clean.lastIndexOf('/');
    if (split < 0) return false;
    final parent = split == 0 ? '/' : clean.substring(0, split);
    var name = clean.substring(split + 1);
    try {
      name = Uri.decodeComponent(name);
    } catch (_) {}
    try {
      final entries = await _client.readDir(_safeEncodePath(parent));
      return !entries.any((entry) => entry.name == name);
    } on DioException catch (e) {
      if (e.response?.statusCode == 404 || _isConflict(e)) return true;
      rethrow;
    }
  }

  @override
  Future<void> remove(String path) => _step('删除', path, () async {
        final encoded = _safeEncodePath(path);
        try {
          await _client.remove(encoded);
          return;
        } catch (e) {
          if (!_isConflict(e)) rethrow;
        }
        // Collection deletes sometimes need a trailing slash; a leftover
        // lock can also conflict briefly.
        await Future<void>.delayed(const Duration(seconds: 1));
        for (final variant in ['$encoded/', encoded]) {
          try {
            await _client.remove(variant);
            return;
          } catch (e) {
            if (!_isConflict(e)) rethrow;
          }
        }
        // Stale/locked remote entry: do not fail the whole sync over
        // cleanup; the next sync retries removing it.
        AnxLog.warning('WebDAV DELETE conflict for $path; leaving it');
      });

  /// Direct PUT with no OPTIONS pre-check and no parent creation.
  /// Returns the HTTP status code.
  Future<int?> _directPut(
    String localPath,
    String encodedRemotePath, {
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final file = io.File(localPath);
    final response = await _client.c.req<void>(
      _client,
      'PUT',
      encodedRemotePath,
      data: file.openRead(),
      onSendProgress: onProgress,
      cancelToken: cancelToken,
      optionsHandler: (options) =>
          options.headers!['content-length'] = file.lengthSync(),
    );
    return response.statusCode;
  }

  @override
  Future<void> uploadFile(
    String localPath,
    String remotePath, {
    bool replace = true,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) =>
      _step('上传文件', remotePath, () async {
        if (replace) {
          try {
            await remove(remotePath);
          } catch (e) {
            AnxLog.warning('WebDAV 删除旧文件失败 $remotePath: $e');
          }
        }

        final encoded = _safeEncodePath(remotePath);
        try {
          await _client.writeFromFile(
            localPath,
            encoded,
            onProgress: onProgress,
            cancelToken: cancelToken,
          );
          return;
        } on DioException catch (e) {
          final code = e.response?.statusCode;
          if (code != 409 && code != 404) rethrow;
          // The library first sends OPTIONS on the target file and
          // creates the parent; servers answer 404/409 there for a new
          // file or a missing parent even though PUT would work.
          AnxLog.warning(
              'WebDAV 上传预检冲突 $remotePath (HTTP $code); 改直接 PUT');
        }

        final split = remotePath.lastIndexOf('/');
        if (split > 0) await mkdirAll(remotePath.substring(0, split));
        if (!replace && await _existsRaw(remotePath)) {
          throw StateError('远程文件已存在，不覆盖：$remotePath');
        }
        var code = await _directPut(localPath, encoded,
            onProgress: onProgress, cancelToken: cancelToken);
        if (code == 409 && split > 0) {
          await mkdirAll(remotePath.substring(0, split));
          await Future<void>.delayed(const Duration(seconds: 1));
          code = await _directPut(localPath, encoded,
              onProgress: onProgress, cancelToken: cancelToken);
        }
        if (code != 200 && code != 201 && code != 204) {
          throw StateError('上传失败 $remotePath（HTTP $code）');
        }
      });

  // Some WebDAV servers only provide a weak ETag (W/"..."), an unquoted
  // tag, or no ETag at all. Those still work as a revision hint when both
  // sides report the same value; otherwise fall back to size + mTime under
  // the parent lock instead of refusing to sync.
  static String? _normalizeETag(String? tag) {
    if (tag == null) return null;
    var value = tag.trim();
    if (value.isEmpty) return null;
    if (value.startsWith('W/') || value.startsWith('w/')) {
      value = value.substring(2).trim();
    }
    if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
      value = value.substring(1, value.length - 1);
    }
    return value.isEmpty ? null : value;
  }

  static bool _sameRevision(RemoteFile current, RemoteFile expected) {
    final currentTag = _normalizeETag(current.eTag);
    final expectedTag = _normalizeETag(expected.eTag);
    if (currentTag != null && expectedTag != null) {
      if (currentTag != expectedTag) return false;
    }
    if (current.size != null &&
        expected.size != null &&
        current.size != expected.size) {
      return false;
    }
    if (current.mTime != null &&
        expected.mTime != null &&
        current.mTime != expected.mTime) {
      return false;
    }
    return true;
  }
  static final _lockToken = RegExp(
    r'^<(?:[A-Za-z][A-Za-z0-9+.-]*:[A-Za-z0-9._~:/+%=-]+|[0-9]+)>$',
  );

  @override
  Future<RemoteFile> uploadDatabase(
    String localPath,
    String remotePath, {
    required RemoteFile? expected,
    void Function(int sent, int total)? onProgress,
  }) =>
      _step(
        '上传数据库',
        remotePath,
        () => _uploadDatabaseInner(localPath, remotePath,
            expected: expected, onProgress: onProgress),
      );

  Future<RemoteFile> _uploadDatabaseInner(
    String localPath,
    String remotePath, {
    required RemoteFile? expected,
    void Function(int sent, int total)? onProgress,
  }) async {
    final client = _client;
    final file = io.File(localPath);
    final length = await file.length();
    if (length == 0) throw StateError('Empty database snapshot');

    final path = _safeEncodePath(remotePath);
    if (expected != null && _normalizeETag(expected.eTag) == null) {
      AnxLog.warning(
        'WebDAV provided no database ETag; '
        'falling back to size/mTime revision check under lock',
      );
    }

    final split = path.lastIndexOf('/');
    if (split <= 0) throw ArgumentError('Database path needs a collection');
    final parent = path.substring(0, split);
    final stage = '$parent/database-upload-${const Uuid().v4()}';
    final stagedFile = '$stage/snapshot.db';
    final occupied = '$stage/occupied';
    final probe = '$stage/probe';
    final root = client.uri.replaceFirst(RegExp(r'/+$'), '');
    String destination(String value) =>
        Uri.parse('$root/$value').replace(userInfo: '').toString();

    Future<int?> put(
      String name,
      Stream<List<int>> bytes,
      int size, {
      bool sendProgress = false,
    }) async {
      final response = await client.c.req<void>(
        client,
        'PUT',
        name,
        data: bytes,
        onSendProgress: sendProgress ? onProgress : null,
        optionsHandler: (options) {
          options.headers!['content-length'] = size;
          options.headers!['if-none-match'] = '*';
        },
      );
      return response.statusCode;
    }

    Future<int?> move(
      String source,
      String target, {
      required bool overwrite,
      String? lockToken,
    }) async {
      final url = destination(target);
      return (await client.c.req<void>(
        client,
        'MOVE',
        source,
        optionsHandler: (options) {
          options.headers!['destination'] = url;
          options.headers!['overwrite'] = overwrite ? 'T' : 'F';
          if (lockToken != null) {
            options.headers!['if'] =
                '<${destination(source)}> ($lockToken) <$url> ($lockToken)';
          }
        },
      )).statusCode;
    }

    Future<void> unlock(String name, String token) async {
      try {
        final response = await client.c.req<void>(
          client,
          'UNLOCK',
          name,
          optionsHandler: (options) => options.headers!['lock-token'] = token,
        );
        if (response.statusCode != 204) {
          AnxLog.warning('WebDAV database lock could not be released');
        }
      } catch (_) {
        AnxLog.warning('WebDAV database lock could not be released');
      }
    }

    Future<String> lock(String name) async {
      final response = await client.c.req<String>(
        client,
        'LOCK',
        name,
        data:
            '<D:lockinfo xmlns:D="DAV:"><D:lockscope><D:exclusive/>'
            '</D:lockscope><D:locktype><D:write/></D:locktype></D:lockinfo>',
        optionsHandler: (options) {
          options.contentType = 'application/xml; charset=utf-8';
          options.headers!['depth'] = 'infinity';
          options.headers!['timeout'] = 'Second-300';
        },
      );
      final token = response.headers.value('lock-token');
      if (token == null || !_lockToken.hasMatch(token)) {
        throw StateError(
          'WebDAV could not lock the database for safe replacement '
          '(HTTP ${response.statusCode}); kept the remote database',
        );
      }
      final body = response.data ?? '';
      final timeout = response.headers.value('timeout') ??
          RegExp(r'<(?:[\w.-]+:)?timeout>\s*(Second-[0-9]+)\s*</',
                  caseSensitive: false)
              .firstMatch(body)
              ?.group(1);
      final bounded = timeout == null
          ? null
          : int.tryParse(RegExp(r'^Second-([0-9]+)$', caseSensitive: false)
                                      .firstMatch(timeout)
                  ?.group(1) ??
              '');
      if (response.statusCode != 200 ||
          bounded == null ||
          bounded < 1 ||
          bounded > 300) {
        await unlock(name, token);
        throw StateError(
          'WebDAV did not grant a short database lock; kept the remote database',
        );
      }
      // The actual MOVE must require the token even when the lease has
      // expired. That behavior is checked on a disposable collection.
      return token;
    }

    // Fallback for servers that ignore MOVE Overwrite/If conditions (or
    // cannot lock): upload straight to the live path, then verify by
    // reading it back and comparing size + SHA256. Still refuse when the
    // remote database no longer matches the expected revision.
    Future<RemoteFile> publishDirect(String reason) async {
      AnxLog.warning(
        'WebDAV does not enforce conditional MOVE ($reason); '
        'falling back to direct upload with read-back verification',
      );
      final current = await readProps(remotePath);
      if (expected == null) {
        if (current != null) {
          throw StateError('Remote database changed; retry after syncing');
        }
      } else if (current == null || !_sameRevision(current, expected)) {
        throw StateError('Remote database changed; retry after syncing');
      }
      Future<int?> putDirect() async {
        final response = await client.c.req<void>(
          client,
          'PUT',
          path,
          data: file.openRead(),
          onSendProgress: onProgress,
          optionsHandler: (options) {
            options.headers!['content-length'] = length;
          },
        );
        return response.statusCode;
      }

      var code = await putDirect();
      if (code == 409) {
        // Parent collection missing on servers that conflict instead of
        // creating it implicitly.
        await mkdirAll(parent);
        code = await putDirect();
      }
      if (code != 200 && code != 201 && code != 204) {
        throw StateError(
            'WebDAV database upload failed $remotePath (HTTP $code)');
      }
      final result = await client.readProps(path);
      if (result.size != length) {
        throw StateError('WebDAV database upload could not be verified');
      }
      final downloaded = await client.c.req<ResponseBody>(
        client,
        'GET',
        path,
        optionsHandler: (options) => options.responseType = ResponseType.stream,
      );
      final body = downloaded.data;
      if (downloaded.statusCode != 200 || body == null) {
        await body?.stream.drain<void>();
        throw StateError('Could not read back the uploaded WebDAV database');
      }
      final remoteDigest = await sha256.bind(body.stream).first;
      if (remoteDigest != await sha256.bind(file.openRead()).first) {
        throw StateError('Uploaded WebDAV database did not match the snapshot');
      }
      return result.toRemoteFile();
    }

    if (_simpleMode) {
      // No staging collection, probes, LOCK or conditional MOVE: make
      // sure the parent folder exists, then direct PUT + read-back.
      await mkdirAll(parent);
      return publishDirect('simple-mode server');
    }

    // Clean up staging collections left by interrupted uploads (older
    // than an hour, so a concurrent upload is not disturbed); leftovers
    // can make later requests conflict on strict servers.
    try {
      final cutoff = DateTime.now().subtract(const Duration(hours: 1));
      for (final entry in await readDir(parent)) {
        final name = entry.name ?? '';
        if (entry.isDir == true &&
            name.startsWith('database-upload-') &&
            entry.mTime != null &&
            entry.mTime!.isBefore(cutoff)) {
          try {
            await client.remove('$parent/$name');
          } catch (_) {}
        }
      }
    } catch (_) {}

    var collection = await client.c.wdMkcol(client, stage);
    if (collection.statusCode == 409) {
      await mkdirAll(parent);
      collection = await client.c.wdMkcol(client, stage);
      if (collection.statusCode == 409) {
        collection = await client.c.wdMkcol(client, '$stage/');
      }
    }
    if (collection.statusCode != io.HttpStatus.created) {
      return publishDirect(
          'staging collection unavailable (HTTP ${collection.statusCode})');
    }

    try {
      final status = await put(
        stagedFile,
        file.openRead(),
        length,
        sendProgress: true,
      );
      if (status == 409) {
        return publishDirect('staged upload conflict');
      }
      if (status != io.HttpStatus.created) {
        throw StateError('WebDAV snapshot upload failed (HTTP $status)');
      }
      if ((await client.readProps(stagedFile)).size != length) {
        throw StateError('Incomplete WebDAV database snapshot');
      }
      final downloaded = await client.c.req<ResponseBody>(
        client,
        'GET',
        stagedFile,
        optionsHandler: (options) => options.responseType = ResponseType.stream,
      );
      final body = downloaded.data;
      if (downloaded.statusCode != 200 || body == null) {
        await body?.stream.drain<void>();
        throw StateError('Could not read back the staged WebDAV database');
      }
      final remoteDigest = await sha256.bind(body.stream).first;
      if (remoteDigest != await sha256.bind(file.openRead()).first) {
        throw StateError('Staged WebDAV database did not match the snapshot');
      }

      // Check destination preconditions using only this upload's files, before
      // sending any MOVE to the live database. Some WebDAV implementations
      // accept MOVE syntax but ignore destination conditions.
      if (await put(occupied, Stream.value([0]), 1) != 201 ||
          await put(probe, Stream.value([1, 2]), 2) != 201) {
        return publishDirect('probe upload failed');
      }
      if (await move(probe, occupied, overwrite: false) != 412 ||
          (await client.readProps(occupied)).size != 1) {
        return publishDirect('no-overwrite condition not enforced');
      }

      if (expected != null) {
        final String probeToken;
        try {
          probeToken = await lock(stage);
        } on StateError {
          return publishDirect('database lock not granted');
        }
        var lockEnforced = true;
        try {
          if (await move(probe, occupied, overwrite: true) != 423 ||
              (await client.readProps(occupied)).size != 1) {
            lockEnforced = false;
          } else if (await move(
                probe,
                occupied,
                overwrite: true,
                lockToken: probeToken,
              ) !=
              204) {
            lockEnforced = false;
          }
        } finally {
          await unlock(stage, probeToken);
        }
        if (!lockEnforced) {
          return publishDirect('destination lock not enforced');
        }
        if (await put(probe, Stream.value([3, 4, 5]), 3) != 201 ||
            await move(
                  probe,
                  occupied,
                  overwrite: true,
                  lockToken: probeToken,
                ) !=
                412 ||
            (await client.readProps(occupied)).size != 2) {
          return publishDirect('released lock still accepted');
        }

        // Lock the parent, not the live file: some servers turn LOCK on a
        // missing file into a zero-byte resource. Hold this lock only during
        // the final revision check and MOVE, after sending the large file.
        final String token;
        try {
          token = await lock(parent);
        } on StateError {
          return publishDirect('parent lock not granted');
        }
        try {
          final locked = await readProps(remotePath);
          if (locked == null || !_sameRevision(locked, expected)) {
            throw StateError('Remote database changed; retry after syncing');
          }
          final status = await move(
            stagedFile,
            path,
            overwrite: true,
            lockToken: token,
          );
          if (status == 409) {
            await unlock(parent, token);
            return publishDirect('database MOVE conflict');
          }
          if (status != 204) {
            throw StateError(
              'WebDAV database replacement failed $remotePath (HTTP $status)',
            );
          }
          final result = await client.readProps(path);
          if (result.size != length) {
            throw StateError(
              'WebDAV database replacement could not be verified',
            );
          }
          return result.toRemoteFile();
        } finally {
          await unlock(parent, token);
        }
      }

      final published = await move(stagedFile, path, overwrite: false);
      if (published == 409) {
        return publishDirect('database creation MOVE conflict');
      }
      if (published != 201 && published != 204) {
        throw StateError(
            'WebDAV database creation failed $remotePath (HTTP $published)');
      }
      final result = await client.readProps(path);
      if (result.size != length) {
        throw StateError('WebDAV database creation could not be verified');
      }
      return result.toRemoteFile();
    } finally {
      for (final entry in [stagedFile, occupied, probe]) {
        try {
          await client.remove(entry);
        } catch (_) {
          // An accepted MOVE already removed a staged object.
        }
      }
      try {
        if ((await readDir(stage)).isEmpty) await client.remove(stage);
      } catch (_) {
        AnxLog.warning('Failed to clean up a staged WebDAV snapshot');
      }
    }
  }

  @override
  Future<void> downloadFile(
    String remotePath,
    String localPath, {
    void Function(int received, int total)? onProgress,
  }) =>
      _step('下载文件', remotePath, () async {
        if (!_simpleMode) {
          try {
            await _client.read2File(
              _safeEncodePath(remotePath),
              localPath,
              onProgress: onProgress,
            );
            return;
          } on DioException catch (e) {
            if (!_isConflict(e)) rethrow;
            // The library's OPTIONS probe conflicts on some servers;
            // fall through to a direct GET.
            AnxLog.warning(
                'WebDAV 下载预检冲突 $remotePath; 改直接 GET');
          }
        }
        final response = await _client.c.req<ResponseBody>(
          _client,
          'GET',
          _safeEncodePath(remotePath),
          onReceiveProgress: onProgress,
          optionsHandler: (options) =>
              options.responseType = ResponseType.stream,
        );
        final body = response.data;
        if (response.statusCode != 200 || body == null) {
          await body?.stream.drain<void>();
          throw StateError(
              '下载失败 $remotePath（HTTP ${response.statusCode}）');
        }
        final out = io.File(localPath);
        await out.parent.create(recursive: true);
        final sink = out.openWrite();
        await for (final chunk in body.stream) {
          sink.add(chunk);
        }
        await sink.close();
      });

  @override
  Future<List<RemoteFile>> safeReadDir(String path) async {
    try {
      return await readDir(path);
    } catch (e) {
      final code = e is SyncStepException ? e.statusCode : _statusOf(e);
      if (code == 404 || code == 409) {
        // First sync: remote folder does not exist yet (404, or 409 on
        // servers that conflict on a missing parent). Create the whole
        // chain, then list again instead of assuming it is empty.
        AnxLog.warning(
            'WebDAV 目录不存在 $path (HTTP $code); 创建后重新列目录');
        await mkdirAll(path);
        return readDir(path);
      }
      rethrow;
    }
  }

  @override
  String get protocolName => 'WebDAV';

  @override
  Map<String, dynamic> get config => Map.from(_config);

  @override
  void updateConfig(Map<String, dynamic> newConfig) {
    _config.addAll(newConfig);
    _initClient();
  }

  @override
  bool get isConfigured {
    return _config.containsKey('url') &&
        _config.containsKey('username') &&
        _config.containsKey('password') &&
        _config['url']?.isNotEmpty == true &&
        _config['username']?.isNotEmpty == true &&
        _config['password']?.isNotEmpty == true;
  }

  /// Percent-encode each path segment (Chinese names, spaces, '#', '?'
  /// in book file names) while preserving '/' separators and any
  /// leading/trailing slash. Already-encoded segments are normalised
  /// first so nothing gets double-encoded.
  String _safeEncodePath(String path) {
    return path.split('/').map((segment) {
      if (segment.isEmpty) return segment;
      var decoded = segment;
      try {
        decoded = Uri.decodeComponent(segment);
      } catch (_) {}
      return Uri.encodeComponent(decoded);
    }).join('/');
  }
}
