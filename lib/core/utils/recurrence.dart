import 'dart:convert';

import 'package:drift/drift.dart';

import '../db/app_database.dart';
import '../reminders/floating_time.dart';
import 'day_math.dart';
import 'recurrence_spec.dart';
import './app_clock.dart';

/// Lightweight recurrence support for planner events.
///
/// Supported values are intentionally human-readable and stable for backups:
/// none, daily, weekdays, weekly, biweekly, monthly, yearly.
class Recurrence {
  static const none = 'none';
  static const daily = 'daily';
  static const weekdays = 'weekdays';
  static const weekly = 'weekly';
  static const biweekly = 'biweekly';
  static const monthly = 'monthly';
  static const yearly = 'yearly';

  static const values = <String>[
    none,
    daily,
    weekdays,
    weekly,
    biweekly,
    monthly,
    yearly,
  ];

  static String label(String? rule) {
    switch (rule) {
      case daily:
        return 'Daily';
      case weekdays:
        return 'Weekdays';
      case weekly:
        return 'Weekly';
      case biweekly:
        return 'Every 2 weeks';
      case monthly:
        return 'Monthly';
      case yearly:
        return 'Yearly';
      default:
        return 'Does not repeat';
    }
  }

  static String? toRRule(String? rule) {
    switch (rule) {
      case daily:
        return 'FREQ=DAILY';
      case weekdays:
        return 'FREQ=WEEKLY;BYDAY=MO,TU,WE,TH,FR';
      case weekly:
        return 'FREQ=WEEKLY';
      case biweekly:
        return 'FREQ=WEEKLY;INTERVAL=2';
      case monthly:
        return 'FREQ=MONTHLY';
      case yearly:
        return 'FREQ=YEARLY';
      default:
        return null;
    }
  }

  static bool isValidRule(String? rule) =>
      rule == null || values.contains(rule);

  static bool isRecurring(String? rule) =>
      rule != null && rule != none && isValidRule(rule);

  /// Parses the `recurrence_exceptions` column into local `YYYY-MM-DD` keys.
  /// Entries that are not a valid date are ignored rather than hiding the
  /// whole series, so a hand-edited backup cannot blank a calendar.
  static Set<String> exceptionDayKeys(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const <String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const <String>{};
      return {
        for (final value in decoded.whereType<String>())
          if (DateTime.tryParse(value) != null) _dayKey(DateTime.parse(value)),
      };
    } on FormatException {
      return const <String>{};
    }
  }

  static String _dayKey(DateTime value) {
    final year = value.year.toString().padLeft(4, '0');
    final month = value.month.toString().padLeft(2, '0');
    final day = value.day.toString().padLeft(2, '0');
    return '$year-$month-$day';
  }

  /// Returns a `recurrence_exceptions` JSON array with [day] skipped.
  ///
  /// Existing valid keys are preserved, duplicates are removed and the result
  /// is sorted so syncing two devices produces the same value.
  static String addException(String? raw, DateTime day) {
    final keys = <String>{...exceptionDayKeys(raw), _dayKey(day)}.toList()
      ..sort();
    return jsonEncode(keys);
  }

  /// Returns the occurrence at a zero-based index. Used to convert an iCalendar
  /// COUNT limit into a concrete last occurrence without looping.
  static DateTime? occurrenceAt(DateTime start, String? rule, int index) {
    if (index < 0 || !isRecurring(rule)) return null;
    return _occurrenceAt(start, rule!, index);
  }

  /// Returns the next occurrence strictly after [from].
  ///
  /// The occurrence is calculated from the original [start], never from a
  /// previously clamped occurrence. Thus Jan 31 -> Feb 28 -> Mar 31.
  static DateTime? next(DateTime start, String? rule, {DateTime? from}) {
    if (!isValidRule(rule) || !isRecurring(rule)) return null;
    final pivot = from ?? AppClock.now();
    var index = _firstIndexAtOrAfter(start, rule!, pivot);
    var candidate = _occurrenceAt(start, rule, index);
    if (!candidate.isAfter(pivot)) {
      index++;
      candidate = _occurrenceAt(start, rule, index);
    }
    return candidate;
  }

  static DateTime? nextRemindableStart({
    required DateTime start,
    required String? rule,
    required int reminderMinutes,
    required DateTime now,
    DateTime? recurrenceEnd,
    Set<String> recurrenceExceptions = const <String>{},
  }) {
    if (reminderMinutes < 0 || !isValidRule(rule)) return null;
    if (!isRecurring(rule)) {
      return start.isAfter(now) &&
              start.subtract(Duration(minutes: reminderMinutes)).isAfter(now)
          ? start
          : null;
    }

    var occurrence = _occurrenceAt(
      start,
      rule!,
      _firstIndexAtOrAfter(start, rule, now),
    );
    for (var iterations = 0; iterations < 100000; iterations++) {
      if (recurrenceEnd != null && occurrence.isAfter(recurrenceEnd)) {
        return null;
      }
      final reminderAt = occurrence.subtract(
        Duration(minutes: reminderMinutes),
      );
      if (reminderAt.isAfter(now) &&
          !recurrenceExceptions.contains(_dayKey(occurrence))) {
        return occurrence;
      }
      occurrence = _occurrenceAt(
        start,
        rule,
        _indexAfter(start, rule, occurrence),
      );
    }
    return null;
  }

  static bool isMonthlyWeekdayEvent(Event event) =>
      RecurrenceSpec.tryParse(event.recurrenceSpec)?.isMonthlyWeekday == true;

  static bool isRecurringEvent(Event event) =>
      isRecurring(event.recurrenceRule) || isMonthlyWeekdayEvent(event);

  static String eventLabel(Event event) => isMonthlyWeekdayEvent(event)
      ? 'Monthly by weekday'
      : label(event.recurrenceRule);

  /// A UTC-shaped value for comparing and exporting civil dates.
  static DateTime? floatingEnd(Event event, String civilStart) {
    final end = event.recurrenceEnd;
    if (end == null) return null;
    final civilEnd = FloatingTime.civilFor(end, event.floatingRecurrenceEnd);
    if (civilEnd != null) return DateTime.parse('${civilEnd}Z');

    // Older rows recorded only the instant. When the original zone is
    // unavailable, approximate its offset from the saved start.
    if (FloatingTime.civil(event.startTime.toLocal()) == civilStart) {
      return DateTime.parse('${FloatingTime.civil(end.toLocal())}Z');
    }
    final start = DateTime.parse('${civilStart}Z');
    return end.toUtc().add(start.difference(event.startTime));
  }

  static Event projectFloatingEvent(Event event) {
    final start = FloatingTime.resolve(event.startTime, event.floatingStart);
    if (start.isAtSameMomentAs(event.startTime)) return event;
    final duration = event.endTime?.difference(event.startTime);
    return event.copyWith(
      startTime: start,
      endTime: Value(duration == null ? null : start.add(duration)),
    );
  }

  static List<Event> expand(Event event, DateTime from, DateTime to) {
    final civil = FloatingTime.civilFor(event.startTime, event.floatingStart);
    if (civil != null) {
      return [
        for (final occurrence in floatingOccurrences(event, civil, from, to))
          occurrence.event,
      ];
    }
    return _expand(event, from, to);
  }

  /// Expands wall-clock slots before converting each one to the device zone.
  /// A missing DST hour affects one occurrence, not the rest of the series.
  static Iterable<({Event event, String civilStart})> floatingOccurrences(
    Event source,
    String civilStart,
    DateTime from,
    DateTime to,
  ) sync* {
    if (!from.isBefore(to)) return;
    final seed = DateTime.parse('${civilStart}Z');
    final duration = source.endTime?.difference(source.startTime);
    DateTime asCivil(DateTime local) =>
        DateTime.parse('${FloatingTime.civil(local.toLocal())}Z');
    final template = source.copyWith(
      startTime: seed,
      endTime: Value(duration == null ? null : seed.add(duration)),
      recurrenceEnd: Value(floatingEnd(source, civilStart)),
    );
    const margin = Duration(days: 1);
    for (final occurrence in _expand(
      template,
      asCivil(from).subtract(margin),
      asCivil(to).add(margin),
    )) {
      final slot = FloatingTime.civil(occurrence.startTime);
      final actual = FloatingTime.localFromCivil(slot);
      if (!actual.isBefore(from) && actual.isBefore(to)) {
        yield (
          event: source.copyWith(
            startTime: actual,
            endTime: Value(duration == null ? null : actual.add(duration)),
          ),
          civilStart: slot,
        );
      }
    }
  }

  static List<Event> _expand(Event event, DateTime from, DateTime to) {
    final spec = RecurrenceSpec.tryParse(event.recurrenceSpec);
    if (spec?.isMonthlyWeekday == true) {
      return spec!.expandEvent(event, from, to);
    }
    if (!isValidRule(event.recurrenceRule)) {
      // Unknown rules may have been introduced by a newer app version. Do not
      // silently hide the stored event when opening an older calendar.
      return event.startTime.isBefore(to) && !event.startTime.isBefore(from)
          ? [event]
          : <Event>[];
    }
    if (!isRecurring(event.recurrenceRule)) {
      return event.startTime.isBefore(to) && !event.startTime.isBefore(from)
          ? [event]
          : <Event>[];
    }
    if (!from.isBefore(to)) return const [];

    final rule = event.recurrenceRule!;
    final endLimit = event.recurrenceEnd;
    final exceptions = exceptionDayKeys(event.recurrenceExceptions);
    var index = _firstIndexAtOrAfter(event.startTime, rule, from);
    var occurrence = _occurrenceAt(event.startTime, rule, index);
    // The index calculation works on calendar fields, but the caller may pass
    // a mid-day [from]. Advance past an occurrence that is earlier that same
    // day instead of leaking it into the requested window.
    while (occurrence.isBefore(from)) {
      index++;
      occurrence = _occurrenceAt(event.startTime, rule, index);
    }
    final result = <Event>[];

    while (occurrence.isBefore(to)) {
      // recurrence_end is the last allowed start, inclusive.
      if (endLimit != null && occurrence.isAfter(endLimit)) break;
      if (exceptions.contains(_dayKey(occurrence))) {
        index++;
        occurrence = _occurrenceAt(event.startTime, rule, index);
        continue;
      }
      final dayDelta = DayMath.calendarDaysBetween(event.startTime, occurrence);
      final end = event.endTime;
      result.add(
        event.copyWith(
          startTime: occurrence,
          endTime: end == null
              ? const Value(null)
              : Value(_addDays(end, dayDelta)),
        ),
      );
      index++;
      occurrence = _occurrenceAt(event.startTime, rule, index);
    }
    return result;
  }

  static int _firstIndexAtOrAfter(DateTime start, String rule, DateTime pivot) {
    if (pivot.isBefore(start)) return 0;
    switch (rule) {
      case daily:
        return _calendarDayDistance(start, pivot);
      case weekly:
        return _calendarDayDistance(start, pivot) ~/ 7;
      case biweekly:
        return _calendarDayDistance(start, pivot) ~/ 14;
      case monthly:
        return (pivot.year - start.year) * 12 + pivot.month - start.month;
      case yearly:
        return pivot.year - start.year;
      case weekdays:
        return _weekdayIndexAtOrAfter(start, pivot);
      default:
        return 0;
    }
  }

  static int _indexAfter(DateTime start, String rule, DateTime occurrence) {
    switch (rule) {
      case daily:
        return _calendarDayDistance(start, occurrence) + 1;
      case weekly:
        return _calendarDayDistance(start, occurrence) ~/ 7 + 1;
      case biweekly:
        return _calendarDayDistance(start, occurrence) ~/ 14 + 1;
      case monthly:
        return (occurrence.year - start.year) * 12 +
            occurrence.month -
            start.month +
            1;
      case yearly:
        return occurrence.year - start.year + 1;
      case weekdays:
        return _weekdayIndexAtOrAfter(start, occurrence) + 1;
      default:
        return 1;
    }
  }

  static DateTime _occurrenceAt(DateTime start, String rule, int index) {
    if (index <= 0 && rule != weekdays) return start;
    switch (rule) {
      case daily:
        return _addDays(start, index);
      case weekly:
        return _addDays(start, index * 7);
      case biweekly:
        return _addDays(start, index * 14);
      case weekdays:
        return _weekdayOccurrenceAt(start, index);
      case monthly:
        final totalMonths = start.year * 12 + start.month - 1 + index;
        final year = totalMonths ~/ 12;
        final month = totalMonths % 12 + 1;
        final day = start.day.clamp(1, _daysInMonth(year, month)).toInt();
        return _withDate(start, year, month, day);
      case yearly:
        final year = start.year + index;
        final day = start.day.clamp(1, _daysInMonth(year, start.month)).toInt();
        return _withDate(start, year, start.month, day);
      default:
        throw ArgumentError.value(rule, 'rule', 'Unsupported recurrence rule');
    }
  }

  static DateTime _weekdayOccurrenceAt(DateTime start, int index) {
    // Weekday recurrences mean Monday-Friday. If an event starts on a
    // weekend, its first occurrence is the following Monday.
    if (start.weekday >= DateTime.saturday) {
      final daysToMonday = DateTime.monday + 7 - start.weekday;
      final firstMonday = _addDays(start, daysToMonday);
      final weeks = index ~/ 5;
      final weekdayOffset = index % 5;
      return _addDays(firstMonday, weeks * 7 + weekdayOffset);
    }

    final offset = start.weekday - DateTime.monday;
    final target = offset + index;
    final weeks = target ~/ 5;
    final weekdayOffset = target % 5;
    return _addDays(start, weeks * 7 + weekdayOffset - offset);
  }

  static int _weekdayIndexAtOrAfter(DateTime start, DateTime pivot) {
    if (pivot.isBefore(start)) return 0;
    var low = 0;
    var high = _calendarDayDistance(start, pivot) + 2;
    while (low < high) {
      final mid = (low + high) ~/ 2;
      if (_occurrenceAt(start, weekdays, mid).isBefore(pivot)) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }

  static int _calendarDayDistance(DateTime a, DateTime b) =>
      DayMath.calendarDaysBetween(a, b);

  static DateTime _addDays(DateTime source, int days) => source.isUtc
      ? source.add(Duration(days: days))
      : DayMath.addDays(source, days);

  static DateTime _withDate(DateTime source, int year, int month, int day) =>
      (source.isUtc ? DateTime.utc : DateTime.new)(
        year,
        month,
        day,
        source.hour,
        source.minute,
        source.second,
        source.millisecond,
        source.microsecond,
      );

  static int _daysInMonth(int year, int month) =>
      DateTime(year, month + 1, 0).day;
}
