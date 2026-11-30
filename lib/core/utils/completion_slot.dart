import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';

/// A time-zone-free calendar date.
///
/// Recurrence for `date_only` tasks must never be calculated from a
/// device-local `DateTime`: converting through `toLocal()` can move the civil
/// day and a device's current clock must not influence a replay. This type
/// keeps the stored `YYYY-MM-DD` fields and does all calendar arithmetic in
/// UTC fields, so it is immune to daylight-saving gaps and process time zones.
class CivilDate implements Comparable<CivilDate> {
  const CivilDate(this.year, this.month, this.day);

  factory CivilDate.fromDateTime(DateTime value) =>
      CivilDate(value.year, value.month, value.day);

  /// Parses a stored `YYYY-MM-DD` key. Anything else (including a timestamp)
  /// is rejected instead of being half-read, so a corrupt key cannot silently
  /// move a series to another day.
  static CivilDate? tryParse(String? key) {
    if (key == null) return null;
    final trimmed = key.trim();
    final match = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(trimmed);
    if (match == null) return null;
    final year = int.parse(match.group(1)!);
    final month = int.parse(match.group(2)!);
    final day = int.parse(match.group(3)!);
    final normalised = DateTime.utc(year, month, day);
    if (normalised.year != year ||
        normalised.month != month ||
        normalised.day != day) {
      return null;
    }
    return CivilDate(year, month, day);
  }

  final int year;
  final int month;
  final int day;

  String get key =>
      '${year.toString().padLeft(4, '0')}-'
      '${month.toString().padLeft(2, '0')}-'
      '${day.toString().padLeft(2, '0')}';

  /// Local midnight is only a projection of the civil date. On a day where
  /// midnight does not exist Dart returns the first valid instant instead; the
  /// persisted identity stays [key].
  DateTime get localMidnight => DateTime(year, month, day);

  int get daysInMonth => DateTime.utc(year, month + 1, 0).day;

  bool get isMonthEnd => day == daysInMonth;

  CivilDate addDays(int days) {
    final value = DateTime.utc(year, month, day).add(Duration(days: days));
    return CivilDate.fromDateTime(value);
  }

  CivilDate addMonths(int months, {bool monthEnd = false}) {
    final total = year * 12 + month - 1 + months;
    final targetYear = total ~/ 12;
    final targetMonth = total % 12 + 1;
    final lastDay = DateTime.utc(targetYear, targetMonth + 1, 0).day;
    final targetDay = monthEnd ? lastDay : day.clamp(1, lastDay).toInt();
    return CivilDate(targetYear, targetMonth, targetDay);
  }

  CivilDate addYears(int years) {
    final targetYear = year + years;
    final lastDay = DateTime.utc(targetYear, month + 1, 0).day;
    return CivilDate(targetYear, month, day.clamp(1, lastDay).toInt());
  }

  @override
  int compareTo(CivilDate other) {
    if (year != other.year) return year.compareTo(other.year);
    if (month != other.month) return month.compareTo(other.month);
    return day.compareTo(other.day);
  }

  bool isAfter(CivilDate other) => compareTo(other) > 0;

  bool isBefore(CivilDate other) => compareTo(other) < 0;

  @override
  bool operator ==(Object other) =>
      other is CivilDate &&
      other.year == year &&
      other.month == month &&
      other.day == day;

  @override
  int get hashCode => Object.hash(year, month, day);

  @override
  String toString() => key;
}

/// One completion candidate for the same occurrence. Used to pick a stable
/// winner when two devices completed the same slot concurrently.
class CompletionEvidence {
  const CompletionEvidence({
    required this.id,
    required this.completedAt,
    this.civilDateKey,
  });

  /// Stable completion id. The helper never invents one; callers pass the
  /// durable id (or the deterministic `CompletionSlot.completionIdFor` value).
  final String id;
  final DateTime completedAt;

  /// Persisted civil completion day when the caller has one. Prefer it over
  /// deriving a day from [completedAt] in the replaying process's zone.
  final String? civilDateKey;
}

/// Portable semantics for the occurrence a completion closes.
abstract final class CompletionSlot {
  static const legacyInstant = 'legacy_instant';
  static const dateOnly = 'date_only';
  static const instant = 'instant';
  static const undated = 'undated';

  static bool isKnownKind(String? kind) =>
      kind == legacyInstant ||
      kind == dateOnly ||
      kind == instant ||
      kind == undated;

  /// Civil day of [value] in the local zone of the current process.
  ///
  /// Use this only for an actual completion moment, where the user's civil day
  /// is evidence. For a stored date-only value use [civilDateKeyFromFields] or
  /// [CivilDate.tryParse] so the result does not depend on the process zone.
  static String civilDateKey(DateTime value) {
    final local = value.toLocal();
    return civilDateKeyFromFields(local);
  }

  /// Reads the calendar fields of [value] without converting zones. A stored
  /// local midnight and a UTC midnight both keep the date the caller wrote.
  static String civilDateKeyFromFields(DateTime value) =>
      '${value.year.toString().padLeft(4, '0')}-'
      '${value.month.toString().padLeft(2, '0')}-'
      '${value.day.toString().padLeft(2, '0')}';

  static CivilDate? parseDateKey(String? key) => CivilDate.tryParse(key);

  /// Drift stores seconds, so timed keys use the same precision.
  static String instantKey(DateTime value) {
    final utc = value.toUtc();
    final seconds = DateTime.fromMillisecondsSinceEpoch(
      (utc.millisecondsSinceEpoch ~/ 1000) * 1000,
      isUtc: true,
    );
    return 'due:${seconds.toIso8601String()}';
  }

  static bool isCivilMidnight(DateTime value) =>
      value.hour == 0 &&
      value.minute == 0 &&
      value.second == 0 &&
      value.millisecond == 0 &&
      value.microsecond == 0;

  /// Infers the new semantics for an explicit user edit.
  ///
  /// A local-midnight value is a date-only intent, matching the date picker.
  /// A UTC midnight is still an instant: converting it to a civil date would
  /// need the origin zone, and a timed midnight must stay timed.
  static String inferKind(DateTime? due) {
    if (due == null) return undated;
    if (due.isUtc) return instant;
    return isCivilMidnight(due) ? dateOnly : instant;
  }

  static String keyFor({
    required String taskId,
    required String kind,
    DateTime? due,
    String? dateKey,
    String? generation,
  }) {
    switch (kind) {
      case dateOnly:
        final civil =
            CivilDate.tryParse(dateKey) ??
            (due == null ? null : CivilDate.fromDateTime(due));
        return 'due:${civil?.key ?? 'undated'}';
      case instant:
        return due == null ? 'undated:$taskId' : instantKey(due);
      case undated:
        return 'undated:${generation ?? taskId}';
      case legacyInstant:
      default:
        if (due == null) return 'undated:${generation ?? taskId}';
        // Historical legacy rows used the civil key when the stored instant
        // was exactly midnight, and the full instant otherwise. Keep that
        // shape from the stored fields so replaying in another process zone
        // cannot remap an existing completion id.
        if (isCivilMidnight(due)) {
          return 'due:${civilDateKeyFromFields(due)}';
        }
        return 'due:${due.toUtc().toIso8601String()}';
    }
  }

  static String completionIdFor(String taskId, String occurrenceKey) {
    final digest = sha256
        .convert(utf8.encode('$taskId|$occurrenceKey'))
        .toString();
    return 'cmp_${digest.substring(0, 24)}';
  }

  static String newGeneration() => const Uuid().v4();

  /// Deterministic generation for the successor of [occurrenceKey].
  ///
  /// No clock and no UUID are involved, so a replayed or duplicate delivery of
  /// the same completion derives the same successor generation instead of
  /// minting a second one.
  static String successorGeneration({
    required String taskId,
    required String occurrenceKey,
  }) {
    final digest = sha256
        .convert(utf8.encode('$taskId|$occurrenceKey|successor'))
        .toString();
    return 'gen_${digest.substring(0, 24)}';
  }

  /// Stable tie-break for concurrent completions of one slot.
  ///
  /// The earliest completion instant wins; an exact tie is broken by the
  /// lexicographically smallest durable completion id. Both inputs are stored
  /// evidence, so every peer selects the same canonical completion.
  static CompletionEvidence? canonicalCompletion(
    Iterable<CompletionEvidence> candidates,
  ) {
    CompletionEvidence? best;
    for (final candidate in candidates) {
      if (best == null) {
        best = candidate;
        continue;
      }
      final order = candidate.completedAt.compareTo(best.completedAt);
      if (order < 0 || (order == 0 && candidate.id.compareTo(best.id) < 0)) {
        best = candidate;
      }
    }
    return best;
  }

  /// Normalises the stored due value without changing its instant.
  static DateTime? dueFor({
    required String kind,
    DateTime? due,
    String? dateKey,
  }) {
    if (kind == dateOnly) {
      final civil =
          CivilDate.tryParse(dateKey) ??
          (due == null ? null : CivilDate.fromDateTime(due));
      if (civil != null) return civil.localMidnight;
    }
    return due;
  }
}
