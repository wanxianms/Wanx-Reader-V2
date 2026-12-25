// [book-source] V2 reading-progress backup validation. Progress lives
// in tb_books (last_read_position CFI text + reading_percentage 0..1)
// and travels inside the library backup ZIP; restore validates it so
// a corrupt backup cannot poison the shelf with NaN/out-of-range
// progress or non-text positions.
class ProgressIssue {
  const ProgressIssue(this.bookId, this.problem);
  final Object? bookId;
  final String problem;
  @override
  String toString() => 'book $bookId: $problem';
}

class ProgressValidation {
  const ProgressValidation(this.issues, this.repairs);
  final List<ProgressIssue> issues;

  /// bookId -> corrected reading_percentage (only when normalizing).
  final Map<Object?, double> repairs;
  bool get ok => issues.isEmpty;
}

/// Validate tb_books progress rows. With [normalize], repairable
/// values (null, out of [0,1]) are reported as repairs instead of
/// issues; non-numeric percentage or non-text position always fails.
ProgressValidation validateReadingProgressRows(
  Iterable<Map<String, Object?>> rows, {
  required bool normalize,
}) {
  final issues = <ProgressIssue>[];
  final repairs = <Object?, double>{};
  for (final row in rows) {
    final id = row['id'];
    final position = row['last_read_position'];
    if (position != null && position is! String) {
      issues.add(ProgressIssue(id, 'last_read_position is not text'));
    }
    final percent = row['reading_percentage'];
    if (percent == null) {
      if (normalize) {
        repairs[id] = 0;
      } else {
        issues.add(ProgressIssue(id, 'reading_percentage is null'));
      }
      continue;
    }
    if (percent is! num || percent.isNaN || percent.isInfinite) {
      issues.add(ProgressIssue(id, 'reading_percentage is not a finite number'));
      continue;
    }
    if (percent < 0 || percent > 1) {
      if (normalize) {
        repairs[id] = percent.clamp(0, 1).toDouble();
      } else {
        issues.add(ProgressIssue(id, 'reading_percentage out of range: $percent'));
      }
    }
  }
  return ProgressValidation(issues, repairs);
}
