import 'dart:async';
import 'dart:io';

import 'package:anx_reader/dao/book.dart';
import 'package:anx_reader/dao/theme.dart';
import 'package:anx_reader/enums/sync_direction.dart';
import 'package:anx_reader/enums/sync_trigger.dart';
import 'package:anx_reader/l10n/generated/L10n.dart';
import 'package:anx_reader/main.dart';
import 'package:anx_reader/models/book.dart';
import 'package:anx_reader/models/current_reading_state.dart';
import 'package:anx_reader/page/home_page.dart';
import 'package:anx_reader/page/iap_page.dart';
import 'package:anx_reader/providers/ai_chat.dart';
import 'package:anx_reader/providers/chapter_content_bridge.dart';
import 'package:anx_reader/providers/current_reading.dart';
import 'package:anx_reader/providers/sync.dart';
import 'package:anx_reader/providers/iap.dart';
import 'package:anx_reader/providers/book_list.dart';
import 'package:anx_reader/providers/toc_search.dart';
import 'package:anx_reader/service/import_format.dart';
import 'package:anx_reader/service/local_import_service.dart';
import 'package:anx_reader/service/md5_service.dart';
import 'package:anx_reader/service/storage_space.dart';
import 'package:anx_reader/utils/webView/anx_headless_webview.dart';
import 'package:anx_reader/utils/env_var.dart';
import 'package:anx_reader/utils/get_path/get_base_path.dart';
import 'package:anx_reader/page/reading_page.dart';
import 'package:anx_reader/utils/book_metadata/epub_metadata.dart';
import 'package:anx_reader/utils/import_book.dart';
import 'package:anx_reader/utils/log/common.dart';
import 'package:anx_reader/utils/toast/common.dart';
import 'package:anx_reader/utils/webView/gererate_url.dart';
import 'package:anx_reader/widgets/common/wanx_ui.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as path;

import 'book_player/book_player_server.dart';

AnxHeadlessWebView? headlessInAppWebView;
final allowBookExtensions = ["epub", "mobi", "azw3", "fb2", "txt", "pdf"];

/// import book list and **delete file**
void importBookList(List<File> fileList, BuildContext context, WidgetRef ref) {
  AnxLog.info('importBook fileList: ${fileList.toString()}');

  // V2: identify each file by extension + magic bytes so unsupported
  // or misnamed files are explained in the import dialog.
  final formatInfo = <String, ImportFormatResult>{
    for (final file in fileList) file.path: classifyImportFile(file),
  };

  List<File> supportedFiles =
      fileList.where((file) => formatInfo[file.path]!.supported).toList();

  List<File> unsupportedFiles =
      fileList.where((file) => !formatInfo[file.path]!.supported).toList();

  _checkDuplicatesAndShowDialog(
    supportedFiles,
    unsupportedFiles,
    fileList,
    context,
    ref,
    formatInfo: formatInfo,
  );
}

void _checkDuplicatesAndShowDialog(
    List<File> supportedFiles,
    List<File> unsupportedFiles,
    List<File> fileList,
    BuildContext context,
    WidgetRef ref, {
    Map<String, ImportFormatResult> formatInfo = const {},
}) async {
  showDialog(
    context: context,
    barrierDismissible: false,
    builder: (context) => AlertDialog(
      title: Text(L10n.of(context).md5Calculating),
      content: Semantics(
        liveRegion: true,
        label: L10n.of(context).md5Calculating,
        child: ExcludeSemantics(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: WanxSpace.lg),
              Text(L10n.of(context).md5Calculating),
            ],
          ),
        ),
      ),
    ),
  );

  try {
    final filePaths = supportedFiles.map((f) => f.path).toList();
    final checkResults = await MD5Service.checkImportFiles(filePaths);

    Navigator.of(context).pop();

    List<File> duplicateFiles = [];
    List<File> uniqueFiles = [];
    Map<String, Book> duplicateInfo = {};
    // V2: SHA-256 fingerprints — shown for duplicates and used to
    // catch identical files inside the same import batch.
    Map<String, String> sha256Info = {};
    Map<String, String> batchShaOwner = {};
    Map<String, String> batchDuplicateOf = {};
    for (final file in supportedFiles) {
      final sha = await MD5Service.calculateFileSha256(file.path);
      if (sha != null) sha256Info[file.path] = sha;
    }

    for (int i = 0; i < supportedFiles.length; i++) {
      final file = supportedFiles[i];
      final result = checkResults[i];
      final sha = sha256Info[file.path];

      if (result.isDuplicate && result.duplicateBook != null) {
        duplicateFiles.add(file);
        duplicateInfo[file.path] = result.duplicateBook!;
      } else if (sha != null && batchShaOwner.containsKey(sha)) {
        duplicateFiles.add(file);
        batchDuplicateOf[file.path] = batchShaOwner[sha]!;
      } else {
        uniqueFiles.add(file);
        if (sha != null) batchShaOwner[sha] = path.basename(file.path);
      }
    }

    // V2: warn before importing when free space cannot hold the files.
    var totalBytes = 0;
    for (final file in uniqueFiles) {
      try {
        totalBytes += await file.length();
      } catch (_) {}
    }
    final storageWarning = await StorageSpace.warningIfLow(totalBytes);
    if (storageWarning != null) {
      AnxToast.show(storageWarning);
    }

    _showImportDialog(
      uniqueFiles,
      duplicateFiles,
      duplicateInfo,
      unsupportedFiles,
      fileList,
      ref,
      sha256Info: sha256Info,
      batchDuplicateOf: batchDuplicateOf,
      formatInfo: formatInfo,
    );
  } catch (e) {
    Navigator.of(navigatorKey.currentContext!).pop();
    AnxLog.severe('MD5 check failed: $e');
    _showImportDialog(
      supportedFiles,
      [],
      {},
      unsupportedFiles,
      fileList,
      ref,
      formatInfo: formatInfo,
    );
  }
}

void _showImportDialog(
  List<File> uniqueFiles,
  List<File> duplicateFiles,
  Map<String, Book> duplicateInfo,
  List<File> unsupportedFiles,
  List<File> fileList,
  WidgetRef ref, {
  Map<String, String> sha256Info = const {},
  Map<String, String> batchDuplicateOf = const {},
  Map<String, ImportFormatResult> formatInfo = const {},
}) {
  // delete unsupported files
  for (var file in unsupportedFiles) {
    file.deleteSync();
  }

  BuildContext context = navigatorKey.currentContext!;

  Widget bookItem(
    String filePath,
    Widget icon, {
    bool isDuplicate = false,
    String? duplicateTitle,
    String? errorMessage,
    String? sha256,
  }) {
    final format = formatInfo[filePath];
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    // Meta lines align under the filename: icon slot + gap.
    const metaIndent = WanxIconSize.standard + WanxSpace.xs;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            SizedBox(
              width: WanxIconSize.standard,
              height: WanxIconSize.standard,
              child: icon,
            ),
            Expanded(
              child: Text(
                path.basename(filePath),
                // No light weight for small text (typography.md).
                style: theme.textTheme.bodyMedium
                    ?.copyWith(overflow: TextOverflow.ellipsis),
              ),
            ),
            if (errorMessage != null)
              IconButton(
                tooltip: L10n.of(context).commonError,
                icon: const Icon(Icons.info_outline, size: WanxIconSize.xs),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(
                  minWidth: kWanxMinTouchTarget,
                  minHeight: kWanxMinTouchTarget,
                ),
                onPressed: () {
                  showDialog(
                    context: context,
                    builder: (context) => AlertDialog(
                      title: Text(L10n.of(context).commonError),
                      content: SelectableText(errorMessage),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: Text(L10n.of(context).commonOk),
                        ),
                      ],
                    ),
                  );
                },
              ),
          ],
        ),
        if (format != null)
          Padding(
            padding: const EdgeInsets.only(
                left: metaIndent, top: WanxSpace.xs / 2),
            child: Text(
              '识别格式：${format.label}'
              '${format.warning != null ? ' · ${format.warning}' : ''}',
              style: theme.textTheme.labelMedium?.copyWith(
                color: format.warning != null
                    ? WanxTone.warning.foreground(scheme)
                    : scheme.onSurfaceVariant,
              ),
            ),
          ),
        if (isDuplicate && duplicateTitle != null)
          Padding(
            padding: const EdgeInsets.only(
                left: metaIndent, top: WanxSpace.xs / 2),
            child: Text(
              L10n.of(context).duplicateOf(duplicateTitle),
              style: theme.textTheme.labelMedium
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
        if (isDuplicate && sha256 != null)
          Padding(
            padding: const EdgeInsets.only(
                left: metaIndent, top: WanxSpace.xs / 2),
            child: Text(
              'SHA256: ${sha256.substring(0, 16)}…（文件内容相同）',
              style: theme.textTheme.labelMedium
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
        if (errorMessage != null)
          Padding(
            padding: const EdgeInsets.only(
                left: metaIndent, top: WanxSpace.xs / 2),
            child: Text(
              'Error: ${errorMessage.length > 50 ? "${errorMessage.substring(0, 50)}..." : errorMessage}',
              style: theme.textTheme.labelMedium
                  ?.copyWith(color: scheme.error),
            ),
          ),
      ],
    );
  }

  final supportedFiles = [...uniqueFiles, ...duplicateFiles];
  bool skipDuplicates = true;

  showDialog(
      context: context,
      builder: (BuildContext context) {
        String currentHandlingFile = '';
        List<String> errorFiles = [];
        bool finished = false;
        Map<String, String> errorMessages = {};

        return StatefulBuilder(builder: (context, setState) {
          return AlertDialog(
            title: Text(L10n.of(context).importNBooksSelected(fileList.length)),
            contentPadding: const EdgeInsets.all(WanxSpace.lg),
            content: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(L10n.of(context)
                      .importSupportTypes(allowBookExtensions.join(' / '))),

                  const SizedBox(height: WanxSpace.md),

                  // show unique files
                  for (var file in uniqueFiles)
                    file.path == currentHandlingFile
                        ? bookItem(
                            file.path,
                            Semantics(
                              liveRegion: true,
                              label: 'Importing',
                              child: ExcludeSemantics(
                                child: SizedBox(
                                  width: WanxIconSize.md,
                                  height: WanxIconSize.md,
                                  child: CircularProgressIndicator(),
                                ),
                              ),
                            ))
                        : bookItem(
                            file.path,
                            errorFiles.contains(file.path)
                                ? Icon(Icons.error,
                                    size: WanxIconSize.standard,
                                    color: Theme.of(context).colorScheme.error,
                                    semanticLabel: L10n.of(context).commonError)
                                : Icon(Icons.done,
                                    size: WanxIconSize.standard,
                                    color: WanxTone.success
                                        .foreground(Theme.of(context).colorScheme),
                                    semanticLabel: L10n.of(context).commonSuccess),
                            errorMessage: errorFiles.contains(file.path)
                                ? errorMessages[file.path]
                                : null,
                          ),

                  // show unsupported files
                  if (unsupportedFiles.isNotEmpty) ...[
                    Divider(),
                    const SizedBox(height: WanxSpace.md),
                    Text(
                        L10n.of(context).importNBooksNotSupport(
                            unsupportedFiles.length),
                        style: Theme.of(context).textTheme.titleSmall)
                  ],
                  for (var file in unsupportedFiles)
                    bookItem(
                        file.path,
                        Icon(Icons.error,
                            size: WanxIconSize.standard,
                            color: Theme.of(context).colorScheme.error,
                            semanticLabel: L10n.of(context).commonError)),

                  // show duplicate files
                  if (duplicateFiles.isNotEmpty) ...[
                    Divider(),
                    const SizedBox(height: WanxSpace.md),
                    Text(L10n.of(context).duplicateFile,
                        style: Theme.of(context).textTheme.titleSmall),
                  ],
                  for (var file in duplicateFiles)
                    if (skipDuplicates)
                      bookItem(
                        file.path,
                        Icon(Icons.double_arrow_rounded,
                            size: WanxIconSize.standard,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant,
                            semanticLabel: L10n.of(context).duplicateFile),
                        isDuplicate: true,
                        duplicateTitle: duplicateInfo[file.path]?.title ?? batchDuplicateOf[file.path],
                            sha256: sha256Info[file.path],
                      )
                    else
                      file.path == currentHandlingFile
                          ? bookItem(
                              file.path,
                              Semantics(
                                liveRegion: true,
                                label: 'Importing',
                                child: ExcludeSemantics(
                                  child: SizedBox(
                                    width: WanxIconSize.md,
                                    height: WanxIconSize.md,
                                    child: CircularProgressIndicator(),
                                  ),
                                ),
                              ),
                              isDuplicate: true,
                              duplicateTitle: duplicateInfo[file.path]?.title ?? batchDuplicateOf[file.path],
                            sha256: sha256Info[file.path],
                            )
                          : bookItem(
                              file.path,
                              errorFiles.contains(file.path)
                                  ? Icon(Icons.error,
                                      size: WanxIconSize.standard,
                                      color: Theme.of(context).colorScheme.error,
                                      semanticLabel: L10n.of(context).commonError)
                                  : Icon(Icons.done,
                                      size: WanxIconSize.standard,
                                      color: WanxTone.success
                                          .foreground(Theme.of(context).colorScheme),
                                      semanticLabel: L10n.of(context).commonSuccess),
                              isDuplicate: true,
                              duplicateTitle: duplicateInfo[file.path]?.title ?? batchDuplicateOf[file.path],
                            sha256: sha256Info[file.path],
                              errorMessage: errorFiles.contains(file.path)
                                  ? errorMessages[file.path]
                                  : null,
                            ),

                  // select skip duplicates
                  if (duplicateFiles.isNotEmpty) ...[
                    const SizedBox(height: WanxSpace.md),
                    InkWell(
                      onTap: () {
                        setState(() {
                          skipDuplicates = !skipDuplicates;
                        });
                      },
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(
                            minHeight: kWanxMinTouchTarget),
                        child: Row(
                          children: [
                            Checkbox(
                              value: skipDuplicates,
                              onChanged: (value) {
                                setState(() {
                                  skipDuplicates = value ?? true;
                                });
                              },
                            ),
                            Expanded(
                              child:
                                  Text(L10n.of(context).skipDuplicateFiles),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () {
                  Navigator.pop(context);
                  for (var file in supportedFiles) {
                    file.deleteSync();
                  }
                },
                child: Text(L10n.of(context).commonCancel),
              ),
              if (uniqueFiles.isNotEmpty ||
                  (duplicateFiles.isNotEmpty && !skipDuplicates))
                TextButton(
                    onPressed: () async {
                      if (finished) {
                        Navigator.of(context).pop('dialog');
                        return;
                      }

                      List<File> filesToImport = [...uniqueFiles];
                      if (!skipDuplicates) {
                        filesToImport.addAll(duplicateFiles);
                      }

                      for (var file in filesToImport) {
                        AnxToast.show(path.basename(file.path));
                        setState(() {
                          currentHandlingFile = file.path;
                        });
                        try {
                          await importBook(file, ref);
                          setState(() {
                            currentHandlingFile = '';
                          });
                        } catch (e, stackTrace) {
                          AnxLog.severe('Failed to import ${file.path}: $e');
                          AnxLog.severe('Stack trace: $stackTrace');
                          setState(() {
                            errorFiles.add(file.path);
                            errorMessages[file.path] = e.toString();
                          });
                        }
                      }

                      // dumplicateFiles will be deleted if skipDuplicates is true
                      // if skipDuplicates is false, they will be imported
                      // and then deleted in the importBook function
                      if (skipDuplicates) {
                        for (var file in duplicateFiles) {
                          file.deleteSync();
                        }
                      }

                      setState(() {
                        finished = true;
                      });
                      ref.read(syncProvider.notifier).syncData(
                          SyncDirection.upload, ref,
                          trigger: SyncTrigger.auto);
                    },
                    child: Text(finished
                        ? L10n.of(context).commonOk
                        : L10n.of(context).importImportNBooks(
                            uniqueFiles.length +
                                (skipDuplicates ? 0 : duplicateFiles.length) -
                                errorFiles.length))),
            ],
          );
        });
      });
}

/// Import one local file through the unified pipeline
/// (LocalImportService: streaming fingerprint, any-case TXT/EPUB,
/// EPUB validation, source deleted only after success) and return
/// the bookshelf id.
Future<int> importBook(File file, WidgetRef ref) async {
  final result = await LocalImportService.importFile(
    file,
    deleteSourceOnSuccess: true,
    importMetadata: (prepared, md5) =>
        getBookMetadata(prepared, md5: md5, ref: ref),
  );
  ref.read(bookListProvider.notifier).refresh();
  return result.bookId;
}

Future<void> pushToReadingPage(
  WidgetRef ref,
  BuildContext context,
  Book book, {
  String? cfi,
  String? heroTag,
}) async {
  if (book.isDeleted) {
    AnxToast.show(L10n.of(context).bookDeleted);
    return;
  }

  if (!File(book.fileFullPath).existsSync()) {
    AnxToast.show('本地书籍文件不存在，正在尝试同步下载；'
        '如未开启同步，请重新导入或重新下载');
    ref.read(syncProvider.notifier).downloadBook(book);
    return;
  }
  try {
    if (File(book.fileFullPath).lengthSync() == 0) {
      AnxToast.show('本地书籍文件为空，可能下载或同步未完成，请重新下载或重新导入');
      return;
    }
  } catch (_) {}

  if (EnvVar.enableInAppPurchase) {
    final iapAsync = ref.read(iapProvider);
    final isFeatureAvailable = iapAsync.maybeWhen(
      data: (state) => state.isFeatureAvailable,
      orElse: () => ref.read(iapProvider.notifier).cachedFeatureAvailable(),
    );

    if (!isFeatureAvailable) {
      Navigator.of(context).push(
        CupertinoPageRoute(
          builder: (context) => const IAPPage(),
        ),
      );
      return;
    }
  }
  ref.read(aiChatProvider.notifier).clear();
  final initialThemes = await themeDao.selectThemes();
  ref.read(currentReadingProvider.notifier).start(
        CurrentReadingState(
          book: book,
          cfi: cfi,
        ),
      );

  final currentReading = ref.read(currentReadingProvider.notifier);
  final chapterContentBridge = ref.read(chapterContentBridgeProvider.notifier);
  final tocSearch = ref.read(tocSearchProvider.notifier);

  await Navigator.push(
    navigatorKey.currentContext!,
    CupertinoPageRoute(
      builder: (c) => ReadingPage(
        key: readingPageKey,
        book: book,
        cfi: cfi,
        initialThemes: initialThemes,
        heroTag: heroTag,
      ),
    ),
  ).then((_) {
    AnxLog.info('ReadingPage: poped: ${book.title}');
    currentReading.finish();
    chapterContentBridge.state = null;
    tocSearch.clear();
    AnxLog.info('Pop successfully ReadingPage: ${book.title}');
  });
}

void updateBookRating(Book book, double rating) {
  book.rating = rating;
  bookDao.updateBook(book);
}

Future<void> resetBookCover(Book book) async {
  // Pull the cover straight out of the local EPUB and save it to
  // the cover directory. The old version re-ran the whole import
  // metadata flow on the library file, which could duplicate the
  // book (and delete its file) instead of just fixing the cover.
  unawaited(extractLocalCover(book).then((_) {}, onError: (Object e) {
    AnxLog.severe('resetBookCover failed: $e');
  }));
}

Future<int> saveBook(
  File file,
  String title,
  String author,
  String description,
  String? md5,
  String cover, {
  Book? provideBook,
}) async {
  // Extract original filename (without extension)
  final fileNameWithoutExt = path.basenameWithoutExtension(file.path);

  // Use original filename if title is invalid
  final effectiveTitle =
      (title == 'Unknown' || title.trim().isEmpty) ? fileNameWithoutExt : title;

  // Take by runes so a surrogate pair (emoji) is never split into
  // an invalid filename; fall back when stripping leaves nothing.
  final titlePrefix = String.fromCharCodes(effectiveTitle.runes.take(20));
  var newBookName =
      '$titlePrefix-${DateTime.now().millisecondsSinceEpoch}'
          // Strip characters that some WebDAV servers (e.g. Jianguoyun) reject (#989)
          .replaceAll(RegExp(r'[<>:"/\\|?*#%&@$^+=\[\]{}`~;!]'), '_')
          .replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '')
          .trim();
  if (newBookName.replaceAll(RegExp(r'[-_\s]'), '').isEmpty) {
    newBookName = 'book-${DateTime.now().millisecondsSinceEpoch}';
  }

  final extension = LocalImportService.extensionOf(file.path);

  final dbFilePath = 'file/$newBookName.$extension';
  final filePath = getBasePath(dbFilePath);
  String? dbCoverPath = 'cover/$newBookName';

  // Rollback contract (V2 plan 1.3.9): the source file is only
  // deleted after the book row is safely inserted. Any failure
  // removes the copied book/cover files and rethrows with the
  // user's original file untouched, so import can be retried.
  final targetFile = File(filePath);
  final partialFile = File('$filePath.partial');
  // A pre-existing file at the target path is not ours to roll
  // back (name collision must not destroy a valid book).
  final targetPreExisted = await targetFile.exists();
  String? savedCoverPath;
  var savedBookId = -1;
  try {
    // Atomic publish: streaming copy to .partial in the same
    // directory, then rename, so a killed process never leaves a
    // truncated book file at its final path.
    await LocalImportService.streamCopyAtomic(file, targetFile);

    dbCoverPath = await saveImageToLocal(cover, dbCoverPath);
    if (dbCoverPath.isEmpty && extension == 'epub') {
      // The reader-JS metadata path can return no cover even when
      // the EPUB embeds one (downloaded books especially). Extract
      // the embedded cover directly so it lands in local storage
      // and the bookshelf can display it offline.
      final metadata = await readEpubMetadata(targetFile);
      if (metadata.cover.isNotEmpty) {
        dbCoverPath =
            await saveImageToLocal(metadata.cover, 'cover/$newBookName');
      }
    }
    savedCoverPath = dbCoverPath.isEmpty ? null : dbCoverPath;

    if (md5 != null) {
      provideBook ??= await bookDao.getBookByMd5(md5);
    }
    if (dbCoverPath.isEmpty &&
        provideBook != null &&
        provideBook.coverPath.trim().isNotEmpty &&
        File(provideBook.coverFullPath).existsSync()) {
      // Re-download/re-import without a cover must not wipe the
      // cover already saved locally for this book.
      dbCoverPath = provideBook.coverPath;
    }

    Book book = Book(
        id: provideBook != null ? provideBook.id : -1,
        title: provideBook?.title ?? effectiveTitle,
        coverPath: dbCoverPath,
        filePath: dbFilePath,
        lastReadPosition: provideBook?.lastReadPosition ?? '',
        readingPercentage: provideBook?.readingPercentage ?? 0,
        author: provideBook?.author ?? author,
        isDeleted: false,
        description: provideBook?.description ??
            (description.trim().isEmpty ? null : description),
        rating: provideBook?.rating ?? 0.0,
        groupId: provideBook?.groupId ?? 0,
        md5: md5,
        createTime: provideBook?.createTime ?? DateTime.now(),
        updateTime: DateTime.now());

    book.id = await bookDao.insertBook(book);
    savedBookId = book.id;
  } catch (e) {
    // Roll back copied files; never touch the source file here.
    for (final f in [partialFile, if (!targetPreExisted) targetFile]) {
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    if (savedCoverPath != null) {
      try {
        final coverFile = File(getBasePath(savedCoverPath));
        if (await coverFile.exists()) await coverFile.delete();
      } catch (_) {}
    }
    await headlessInAppWebView?.dispose();
    headlessInAppWebView = null;
    rethrow;
  }
  // Import committed: now the cached/source file can go (unless it
  // is the very file we just published).
  try {
    if (path.absolute(file.path) != path.absolute(filePath) &&
        await file.exists()) {
      await file.delete();
    }
  } catch (_) {}
  // After commit: a missing UI context must not turn a successful
  // import into a reported failure (which would invite a duplicate
  // retry).
  final toastContext = navigatorKey.currentContext;
  if (toastContext != null) {
    AnxToast.show(L10n.of(toastContext).serviceImportSuccess);
  }
  await headlessInAppWebView?.dispose();
  headlessInAppWebView = null;
  return savedBookId;
}

/// Serializes metadata extraction: the headless WebView is a
/// single global, so concurrent imports (e.g. two download tasks
/// finishing together) must not interleave on it.
Future<void> _metadataChain = Future<void>.value();

/// Extract metadata via the headless reader, publish the book to
/// the library, and return its bookshelf id. Throws (keeping the
/// source file) when extraction or publishing fails, instead of
/// the old poll-until-disposed behaviour that could report success
/// for a book that never landed.
Future<int> getBookMetadata(
  File file, {
  Book? book,
  String? md5,
  WidgetRef? ref,
}) {
  final run = _metadataChain
      .then((_) => _getBookMetadata(file, book: book, md5: md5, ref: ref));
  _metadataChain = run.then((_) {}, onError: (Object _) {});
  return run;
}

Future<int> _getBookMetadata(
  File file, {
  Book? book,
  String? md5,
  WidgetRef? ref,
}) async {
  String serverFileName = Server().setTempFile(file);

  String cfi = '';

  String bookUrl = "http://127.0.0.1:${Server().port}/$serverFileName";
  AnxLog.info("import start: book url: $bookUrl");

  final importUrl = generateUrl(
    bookUrl,
    cfi,
    importing: true,
  );

  final completer = Completer<int>();
  String? lastConsoleError;
  var metadataHandled = false;
  Future<int>? saveInFlight;
  void completeError(Object e) {
    if (!completer.isCompleted) completer.completeError(e);
  }

  AnxHeadlessWebView webview = AnxHeadlessWebView(
    webViewEnvironment: webViewEnvironment,
    initialUrl: importUrl,
    onLoadStop: (controller, url) async {
      controller.addJavaScriptHandler(
          handlerName: 'onMetadata',
          callback: (args) async {
            // onLoadStop / the JS bridge can fire more than once;
            // importing twice would duplicate the book.
            if (metadataHandled) return;
            metadataHandled = true;
            try {
              final rawMetadata =
                  args.isNotEmpty && args[0] is Map ? args[0] as Map : const {};
              String textOf(Object? v) => v is String ? v : '';
              final title = textOf(rawMetadata['title']).isEmpty
                  ? 'Unknown'
                  : textOf(rawMetadata['title']);
              final authorData = rawMetadata['author'];
              String author;
              if (authorData is String) {
                author = authorData;
              } else if (authorData is Iterable) {
                author = authorData
                    .map((a) => a is String
                        ? a
                        : (a is Map ? textOf(a['name']) : ''))
                    .where((a) => a.isNotEmpty)
                    .join(', ');
              } else {
                author = '';
              }
              if (author.isEmpty) author = 'Unknown';

              // base64 cover
              final cover = textOf(rawMetadata['cover']);
              final description = textOf(rawMetadata['description']);
              final saveFuture = saveBook(
                file,
                title,
                author,
                description,
                md5,
                cover,
                provideBook: book,
              );
              saveInFlight = saveFuture;
              final bookId = await saveFuture;
              if (!completer.isCompleted) completer.complete(bookId);
            } catch (e) {
              // saveBook already rolled back its copies and kept the
              // source file; surface the failure to the caller so
              // the import can be retried instead of vanishing.
              AnxLog.severe('saveBook failed, source kept: $e');
              AnxToast.show('导入失败，已保留源文件：$e');
              completeError(e);
            }
            ref?.read(bookListProvider.notifier).refresh();
          });
    },
    onConsoleMessage: (controller, message, {required isError}) {
      if (isError) {
        // Non-fatal: the reader may log JS errors (e.g. a broken
        // cover) and still deliver metadata. Only the timeout
        // below turns a silent failure into an import error.
        lastConsoleError = '$message';
        AnxLog.severe('Webview import console error: $message');
        return;
      }
      AnxLog.info('Webview: $message');
    },
  );

  headlessInAppWebView = webview;
  await webview.run();
  try {
    return await completer.future.timeout(
      const Duration(seconds: 30),
      onTimeout: () {
        // Metadata arrived and saveBook is already publishing:
        // timing out here would report failure while the book
        // lands (and the source file is deleted) behind the
        // caller's back. Wait for the publish to settle instead.
        final inFlight = saveInFlight;
        if (inFlight != null) return inFlight;
        throw StateError('导入失败：读取书籍信息超时，已保留源文件'
            '${lastConsoleError == null ? '' : '（$lastConsoleError）'}');
      },
    );
  } finally {
    await headlessInAppWebView?.dispose();
    headlessInAppWebView = null;
  }
}
