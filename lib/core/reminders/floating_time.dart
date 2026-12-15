/// Stores the wall-clock value with the original SQLite timestamp. An older
/// sync peer may update the timestamp without knowing about this field. In that
/// case the old wall-clock value no longer belongs to that timestamp.
abstract final class FloatingTime {
  static String? capture(DateTime? instant) {
    if (instant == null || instant.isUtc) return null;
    return '${instant.millisecondsSinceEpoch ~/ 1000}|${civil(instant)}';
  }

  static String civil(DateTime time) => DateTime.utc(
    time.year,
    time.month,
    time.day,
    time.hour,
    time.minute,
    time.second,
  ).toIso8601String().replaceFirst('Z', '');

  static String? civilFor(DateTime instant, String? stored) {
    final prefix = '${instant.millisecondsSinceEpoch ~/ 1000}|';
    if (stored == null || !stored.startsWith(prefix)) return null;
    final value = stored.substring(prefix.length);
    final parsed = DateTime.tryParse('${value}Z');
    return parsed != null && civil(parsed) == value ? value : null;
  }

  static bool belongsTo(Object? seconds, Object? stored) {
    if (seconds is! int || stored is! String) return false;
    if (seconds < -8640000000000 || seconds > 8640000000000) return false;
    return civilFor(
          DateTime.fromMillisecondsSinceEpoch(seconds * 1000),
          stored,
        ) !=
        null;
  }

  static DateTime? optional(DateTime? instant, String? stored) =>
      instant == null ? null : resolve(instant, stored);

  static DateTime resolve(DateTime instant, String? stored) {
    final value = civilFor(instant, stored);
    return value == null ? instant : localFromCivil(value);
  }

  /// Match java.time's policy for a repeated or skipped hour. A fold uses
  /// the earlier offset, and a gap moves forward by the transition length.
  static DateTime localFromCivil(String value) {
    final local = DateTime.parse(value);
    final normalized = civil(local);
    if (normalized.compareTo(value) < 0) {
      final gap = DateTime.parse(
        '${value}Z',
      ).difference(DateTime.parse('${normalized}Z'));
      return local.add(gap);
    }
    if (normalized == value) {
      final earlier = local.subtract(const Duration(hours: 24));
      final overlap = earlier.timeZoneOffset - local.timeZoneOffset;
      if (overlap > Duration.zero) {
        final alternative = local.subtract(overlap);
        if (civil(alternative) == value) return alternative;
      }
    }
    return local;
  }
}
