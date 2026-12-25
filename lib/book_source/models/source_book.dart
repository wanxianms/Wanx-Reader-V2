// [book-source] Plain data models for the fetch pipeline.
class SearchBook {
  final String name, author, intro, kind, lastChapter, coverUrl, bookUrl,
      wordCount, sourceUrl, sourceName;
  const SearchBook({
    required this.name, this.author = '', this.intro = '', this.kind = '',
    this.lastChapter = '', this.coverUrl = '', required this.bookUrl,
    this.wordCount = '', required this.sourceUrl, required this.sourceName,
  });
}

class SourceBookInfo {
  final String name, author, intro, kind, lastChapter, coverUrl, tocUrl,
      wordCount, bookUrl, sourceUrl;
  const SourceBookInfo({
    required this.name, this.author = '', this.intro = '', this.kind = '',
    this.lastChapter = '', this.coverUrl = '', required this.tocUrl,
    this.wordCount = '', required this.bookUrl, required this.sourceUrl,
  });
}

class SourceChapter {
  final String title, url;
  final bool isVolume, isVip;
  const SourceChapter(
      {required this.title, required this.url,
      this.isVolume = false, this.isVip = false});
}

class DownloadedChapter {
  final String title, content;
  const DownloadedChapter({required this.title, required this.content});
}

enum DownloadState { queued, running, paused, done, failed, cancelled }

class DownloadTask {
  final String sourceUrl, bookUrl, name, author;
  final int totalChapters;
  int doneChapters, failedChapters;
  DownloadState state;
  String? epubPath, error;
  DownloadTask({
    required this.sourceUrl, required this.bookUrl, required this.name,
    this.author = '', required this.totalChapters,
    this.doneChapters = 0, this.failedChapters = 0,
    this.state = DownloadState.queued,
  });
  double get progress =>
      totalChapters == 0 ? 0 : doneChapters / totalChapters;
}
