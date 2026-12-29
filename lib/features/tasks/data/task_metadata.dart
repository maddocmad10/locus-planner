import 'dart:convert';

import '../../../core/db/app_database.dart';
import '../../../core/reminders/floating_time.dart';
import '../../../core/utils/completion_slot.dart';
import '../../../core/utils/day_math.dart';
import '../../../core/utils/recurrence.dart';
import '../../../core/utils/recurrence_spec.dart';

/// Visual and ordering importance of a to-do. The stored value is stable for
/// backups and sync, so it must not depend on enum declaration order.
enum TaskPriority {
  none(0, 'None'),
  low(1, 'Low'),
  medium(2, 'Medium'),
  high(3, 'High');

  const TaskPriority(this.value, this.label);

  final int value;
  final String label;

  static TaskPriority fromValue(int? value) => values.firstWhere(
    (priority) => priority.value == value,
    orElse: () => TaskPriority.none,
  );

  static TaskPriority fromStorage(int? value) {
    if (value == null) return TaskPriority.none;
    final clamped = value.clamp(0, 3).toInt();
    return fromValue(clamped);
  }
}

/// Helpers for the free-form tag set stored in `todo_items.tags`.
///
/// The canonical form is a JSON array so names containing commas survive. A
/// plain comma-separated string is still accepted when reading, which keeps
/// hand-edited and older values usable.
class TaskTags {
  static const empty = '[]';
  static const maxTagLength = 32;
  static const maxTags = 12;

  static List<String> decode(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const [];
    final trimmed = raw.trim();
    if (trimmed.startsWith('[') || trimmed.startsWith('{')) {
      try {
        final value = jsonDecode(trimmed);
        if (value is! List) return const [];
        return normalize(value.whereType<String>());
      } catch (_) {
        return const [];
      }
    }
    return normalize(trimmed.split(','));
  }

  static String encode(Iterable<String> tags) => jsonEncode(normalize(tags));

  /// Normalises user input: trims, drops empties, removes case-insensitive
  /// duplicates and caps both the number and the length of tags.
  static List<String> normalize(Iterable<String> tags) {
    final seen = <String>{};
    final result = <String>[];
    for (final raw in tags) {
      var tag = raw.trim();
      if (tag.isEmpty) continue;
      if (tag.length > maxTagLength) {
        tag = tag.substring(0, maxTagLength).trimRight();
      }
      if (tag.isEmpty || !seen.add(tag.toLowerCase())) continue;
      result.add(tag);
      if (result.length == maxTags) break;
    }
    return result;
  }

  static List<String> fromInput(String input) => normalize(input.split(','));

  static String toInput(Iterable<String> tags) => tags.join(', ');
}

/// The successor slot produced by [advanceTaskOccurrence].
///
/// [occurrenceKey] identifies the successor occurrence, while
/// [completedOccurrenceKey] identifies the slot the completion closed. Both are
/// derived by the same pure helper so local completion and inbound
/// recomputation always agree.
class TaskOccurrenceAdvance {
  const TaskOccurrenceAdvance({
    required this.completedOccurrenceKey,
    required this.kind,
    required this.due,
    required this.dueDateKey,
    required this.generation,
    required this.occurrenceKey,
  });

  final String completedOccurrenceKey;
  final String kind;

  /// Projection of the successor due moment. For `date_only` this is local
  /// midnight and only a display/storage projection; [dueDateKey] is the
  /// authoritative civil value.
  final DateTime? due;
  final String? dueDateKey;
  final String? generation;
  final String occurrenceKey;
}

/// Single recurrence entry point for completing a to-do occurrence.
///
/// The helper is pure: it never reads the current clock or the
/// process time zone to decide a civil result. Callers supply completion
/// evidence explicitly, so replaying the same completion on another process or
/// after the clock has moved produces the same successor.
///
/// Returns null when the task is not recurring, has no slot to advance, or the
/// kind cannot produce a successor (for example an undated series without an
/// after-completion spec).
///
/// * `date_only` parses [slotDateKey] and advances calendar fields. The pivot
///   is the later of the stored civil date and the completion's civil day
///   ([completedDateKey] when persisted, otherwise derived from [completedAt]).
/// * `instant` keeps the instant representation of [slotDue] (UTC stays UTC)
///   and preserves its wall-clock time and stored precision.
/// * `legacy_instant` keeps the stored instant and the historical key shape; it
///   is never rewritten as date-only.
/// * `undated` derives one deterministic successor generation from
///   [slotGeneration] and the occurrence key, so a duplicate delivery does not
///   mint a second generation.
///
/// [slotOccurrenceKey] is the persisted `todo_completions.occurrence_key` when
/// an inbound completion has one. Prefer it over re-deriving the key: it is the
/// durable historical evidence, including for rows written before this helper
/// existed. When it is absent the key is derived from the slot fields.
TaskOccurrenceAdvance? advanceTaskOccurrence({
  required String taskId,
  required String slotKind,
  String? slotOccurrenceKey,
  String? slotDateKey,
  DateTime? slotDue,
  String? slotGeneration,
  String? recurrenceRule,
  String? recurrenceSpec,
  required DateTime completedAt,
  String? completedDateKey,
  Set<String> excludedDateKeys = const <String>{},
}) {
  final kind = CompletionSlot.isKnownKind(slotKind)
      ? slotKind
      : CompletionSlot.legacyInstant;
  final spec = RecurrenceSpec.tryParse(recurrenceSpec);
  final completedKey =
      slotOccurrenceKey != null && slotOccurrenceKey.trim().isNotEmpty
      ? slotOccurrenceKey.trim()
      : CompletionSlot.keyFor(
          taskId: taskId,
          kind: kind,
          due: slotDue,
          dateKey: slotDateKey,
          generation: slotGeneration,
        );

  switch (kind) {
    case CompletionSlot.dateOnly:
      return _advanceDateOnly(
        taskId: taskId,
        completedOccurrenceKey: completedKey,
        slotDateKey: slotDateKey,
        slotDue: slotDue,
        recurrenceRule: recurrenceRule,
        spec: spec,
        completedAt: completedAt,
        completedDateKey: completedDateKey,
        excludedDateKeys: excludedDateKeys,
      );
    case CompletionSlot.undated:
      return _advanceUndated(
        taskId: taskId,
        completedOccurrenceKey: completedKey,
        spec: spec,
        completedAt: completedAt,
        completedDateKey: completedDateKey,
      );
    case CompletionSlot.instant:
    case CompletionSlot.legacyInstant:
      return _advanceInstantKind(
        taskId: taskId,
        kind: kind,
        completedOccurrenceKey: completedKey,
        slotDue: slotDue,
        recurrenceRule: recurrenceRule,
        spec: spec,
        completedAt: completedAt,
        completedDateKey: completedDateKey,
      );
    default:
      return null;
  }
}

/// Compatibility wrapper used by callers that only need the next due moment.
///
/// [now] is the completion moment, not an ambient device clock. The helper
/// above owns the semantics; this wrapper only infers the slot kind from the
/// due value.
DateTime? nextTodoDueDate({
  required DateTime? dueDate,
  required String? recurrenceRule,
  String? recurrenceSpec,
  required DateTime now,
}) {
  final kind = CompletionSlot.inferKind(dueDate);
  return advanceTaskOccurrence(
    taskId: '',
    slotKind: kind,
    slotDue: dueDate,
    recurrenceRule: recurrenceRule,
    recurrenceSpec: recurrenceSpec,
    completedAt: now,
    completedDateKey: CompletionSlot.civilDateKey(now),
  )?.due;
}

TaskOccurrenceAdvance? _advanceDateOnly({
  required String taskId,
  required String completedOccurrenceKey,
  required String? slotDateKey,
  required DateTime? slotDue,
  required String? recurrenceRule,
  required RecurrenceSpec? spec,
  required DateTime completedAt,
  required String? completedDateKey,
  required Set<String> excludedDateKeys,
}) {
  final current =
      CivilDate.tryParse(slotDateKey) ??
      (slotDue == null ? null : CivilDate.fromDateTime(slotDue));
  if (current == null) return null;

  final completionDay = _completionCivilDate(
    completedAt,
    completedDateKey,
    utc: false,
  );

  CivilDate? next;
  if (spec?.isAfterCompletion == true) {
    next = _skipExcludedForward(
      completionDay.addDays(spec!.days!),
      excludedDateKeys,
    );
  } else if (spec?.isMonthlyWeekday == true) {
    final pivot = completionDay.isAfter(current) ? completionDay : current;
    next = _nextMonthlyWeekday(spec!, pivot, excludedDateKeys);
  } else if (Recurrence.isRecurring(recurrenceRule)) {
    final pivot = completionDay.isAfter(current) ? completionDay : current;
    next = _nextCivilDate(current, recurrenceRule!, pivot, excludedDateKeys);
  }
  if (next == null) return null;

  final key = next.key;
  return TaskOccurrenceAdvance(
    completedOccurrenceKey: completedOccurrenceKey,
    kind: CompletionSlot.dateOnly,
    due: next.localMidnight,
    dueDateKey: key,
    generation: null,
    occurrenceKey: CompletionSlot.keyFor(
      taskId: taskId,
      kind: CompletionSlot.dateOnly,
      dateKey: key,
    ),
  );
}

TaskOccurrenceAdvance? _advanceInstantKind({
  required String taskId,
  required String kind,
  required String completedOccurrenceKey,
  required DateTime? slotDue,
  required String? recurrenceRule,
  required RecurrenceSpec? spec,
  required DateTime completedAt,
  required String? completedDateKey,
}) {
  if (slotDue == null) return null;
  final utc = slotDue.isUtc;

  DateTime? next;
  if (spec?.isAfterCompletion == true) {
    final base = _completionCivilDate(completedAt, completedDateKey, utc: utc);
    next = _projectCivilDate(base.addDays(spec!.days!), slotDue);
  } else if (spec?.isMonthlyWeekday == true) {
    final dueView = utc ? slotDue.toUtc() : slotDue.toLocal();
    final completionView = utc ? completedAt.toUtc() : completedAt.toLocal();
    final pivot = CivilDate.fromDateTime(
      completionView.isAfter(dueView) ? completionView : dueView,
    );
    final nextDate = _nextMonthlyWeekday(spec!, pivot, const <String>{});
    next = nextDate == null ? null : _projectCivilDate(nextDate, slotDue);
  } else if (Recurrence.isRecurring(recurrenceRule)) {
    next = _nextInstant(slotDue, recurrenceRule!, completedAt);
  }
  if (next == null) return null;

  return TaskOccurrenceAdvance(
    completedOccurrenceKey: completedOccurrenceKey,
    kind: kind,
    due: next,
    dueDateKey: null,
    generation: null,
    occurrenceKey: CompletionSlot.keyFor(taskId: taskId, kind: kind, due: next),
  );
}

TaskOccurrenceAdvance? _advanceUndated({
  required String taskId,
  required String completedOccurrenceKey,
  required RecurrenceSpec? spec,
  required DateTime completedAt,
  required String? completedDateKey,
}) {
  if (spec?.isAfterCompletion != true) return null;

  // Generation is derived from the completed occurrence, not from the clock or
  // a fresh UUID. A duplicate delivery of the same slot therefore computes the
  // same successor generation and cannot fork the series.
  final generation = CompletionSlot.successorGeneration(
    taskId: taskId,
    occurrenceKey: completedOccurrenceKey,
  );
  final completionDay = _completionCivilDate(
    completedAt,
    completedDateKey,
    utc: false,
  );
  final target = completionDay.addDays(spec!.days!);
  // Undated series keep the historical 09:00 local projection; identity is the
  // generation, not this projected instant.
  final due = DateTime(target.year, target.month, target.day, 9);

  return TaskOccurrenceAdvance(
    completedOccurrenceKey: completedOccurrenceKey,
    kind: CompletionSlot.undated,
    due: due,
    dueDateKey: null,
    generation: generation,
    occurrenceKey: CompletionSlot.keyFor(
      taskId: taskId,
      kind: CompletionSlot.undated,
      generation: generation,
    ),
  );
}

CivilDate _completionCivilDate(
  DateTime completedAt,
  String? completedDateKey, {
  required bool utc,
}) {
  return CivilDate.tryParse(completedDateKey) ??
      CivilDate.fromDateTime(utc ? completedAt.toUtc() : completedAt.toLocal());
}

CivilDate _skipExcludedForward(CivilDate start, Set<String> excluded) {
  var candidate = start;
  for (var guard = 0; guard < 100000; guard++) {
    if (!excluded.contains(candidate.key)) return candidate;
    candidate = candidate.addDays(1);
  }
  return candidate;
}

CivilDate? _nextCivilDate(
  CivilDate current,
  String rule,
  CivilDate pivot,
  Set<String> excluded,
) {
  var cursor = current;
  var base = pivot;
  for (var guard = 0; guard < 100000; guard++) {
    final candidate = _rawNextCivilDate(cursor, rule, base);
    if (candidate == null) return null;
    if (!excluded.contains(candidate.key)) return candidate;
    cursor = candidate;
    base = candidate;
  }
  return null;
}

CivilDate? _rawNextCivilDate(CivilDate current, String rule, CivilDate pivot) {
  switch (rule) {
    case Recurrence.daily:
      return pivot.addDays(1);
    case Recurrence.weekdays:
      var candidate = pivot.addDays(1);
      while (DateTime.utc(
            candidate.year,
            candidate.month,
            candidate.day,
          ).weekday >=
          DateTime.saturday) {
        candidate = candidate.addDays(1);
      }
      return candidate;
    case Recurrence.weekly:
      return _everyNDays(current, pivot, 7);
    case Recurrence.biweekly:
      return _everyNDays(current, pivot, 14);
    case Recurrence.monthly:
      // If the current occurrence sits on the last day of its month the series
      // is anchored to month-end, so Jan 31 -> Feb 28 -> Mar 31 instead of
      // drifting to Mar 28. This is inferred from the persisted civil date,
      // never from the device clock.
      final monthEnd = current.isMonthEnd;
      var index =
          (pivot.year - current.year) * 12 + pivot.month - current.month;
      if (index < 0) index = 0;
      for (var guard = 0; guard < 2400; guard++) {
        final candidate = current.addMonths(index, monthEnd: monthEnd);
        if (candidate.isAfter(pivot)) return candidate;
        index++;
      }
      return null;
    case Recurrence.yearly:
      var index = pivot.year - current.year;
      if (index < 0) index = 0;
      for (var guard = 0; guard < 400; guard++) {
        final candidate = current.addYears(index);
        if (candidate.isAfter(pivot)) return candidate;
        index++;
      }
      return null;
    default:
      return null;
  }
}

CivilDate _everyNDays(CivilDate current, CivilDate pivot, int step) {
  final distance = _civilDaysBetween(current, pivot);
  var index = distance <= 0 ? 0 : distance ~/ step;
  var candidate = current.addDays(index * step);
  if (!candidate.isAfter(pivot)) {
    index++;
    candidate = current.addDays(index * step);
  }
  return candidate;
}

int _civilDaysBetween(CivilDate from, CivilDate to) => DateTime.utc(
  to.year,
  to.month,
  to.day,
).difference(DateTime.utc(from.year, from.month, from.day)).inDays;

CivilDate? _nextMonthlyWeekday(
  RecurrenceSpec spec,
  CivilDate pivot,
  Set<String> excluded,
) {
  final ordinal = spec.ordinal;
  final weekday = spec.weekday;
  if (ordinal == null || weekday == null) return null;

  var cursor = CivilDate(pivot.year, pivot.month, 1);
  for (var guard = 0; guard < 2400; guard++) {
    final candidate = _monthlyWeekdayInMonth(
      cursor.year,
      cursor.month,
      ordinal,
      weekday,
    );
    if (candidate != null &&
        candidate.isAfter(pivot) &&
        !excluded.contains(candidate.key)) {
      return candidate;
    }
    cursor = cursor.addMonths(1);
  }
  return null;
}

CivilDate? _monthlyWeekdayInMonth(
  int year,
  int month,
  int ordinal,
  int weekday,
) {
  final daysInMonth = DateTime.utc(year, month + 1, 0).day;
  if (ordinal == -1) {
    for (var day = daysInMonth; day >= 1; day--) {
      if (DateTime.utc(year, month, day).weekday == weekday) {
        return CivilDate(year, month, day);
      }
    }
    return null;
  }
  final firstWeekday = DateTime.utc(year, month, 1).weekday;
  final offset = (weekday - firstWeekday + 7) % 7;
  final day = 1 + offset + (ordinal - 1) * 7;
  if (day > daysInMonth) return null;
  return CivilDate(year, month, day);
}

DateTime _nextInstant(DateTime due, String rule, DateTime completedAt) {
  final utc = due.isUtc;
  final pivot = due.isAfter(completedAt) ? due : completedAt;
  final startView = utc ? due.toUtc() : due.toLocal();
  final pivotView = utc ? pivot.toUtc() : pivot.toLocal();
  final next = Recurrence.next(startView, rule, from: pivotView);
  if (next == null) {
    throw StateError('Recurrence produced no successor for a recurring task.');
  }
  // Recurrence.next builds local DateTime values. Rebuild the result in the
  // stored representation so a UTC instant stays UTC and its precision is not
  // silently reinterpreted in the process zone.
  if (utc) {
    return DateTime.utc(
      next.year,
      next.month,
      next.day,
      next.hour,
      next.minute,
      next.second,
      next.millisecond,
      next.microsecond,
    );
  }
  return next;
}

DateTime _projectCivilDate(CivilDate date, DateTime template) {
  if (template.isUtc) {
    return DateTime.utc(
      date.year,
      date.month,
      date.day,
      template.hour,
      template.minute,
      template.second,
      template.millisecond,
      template.microsecond,
    );
  }
  return DateTime(
    date.year,
    date.month,
    date.day,
    template.hour,
    template.minute,
    template.second,
    template.millisecond,
    template.microsecond,
  );
}

/// Scheduling semantics shared by the Tasks screen, filters and reminders.
///
/// A task is "scheduled" as soon as it has a start date, a due date or both.
/// With neither it is explicitly unscheduled, which is what the Unscheduled
/// filter and the All view's grouping surface.
class TaskSchedule {
  const TaskSchedule._();

  static bool isScheduled(TodoItem task) =>
      task.startDate != null || task.effectiveDueDate != null;

  static bool isOverdue(TodoItem task, DateTime now) {
    final due = task.effectiveDueDate;
    if (task.completed || due == null) return false;
    return DayMath.calendarDaysBetween(now, due) < 0;
  }

  static bool isToday(TodoItem task, DateTime now) {
    if (task.completed) return false;
    final start = task.startDate;
    final due = task.effectiveDueDate;
    return (start != null && DayMath.calendarDaysBetween(start, now) == 0) ||
        (due != null && DayMath.calendarDaysBetween(due, now) == 0);
  }

  /// Later this week, not counting today and never for an overdue task.
  static bool isUpcoming(TodoItem task, DateTime now) {
    if (task.completed) return false;
    final due = task.effectiveDueDate;
    if (due != null) {
      final days = DayMath.calendarDaysBetween(now, due);
      return days >= 1 && days <= 7;
    }
    final start = task.startDate;
    if (start == null) return false;
    final days = DayMath.calendarDaysBetween(now, start);
    return days >= 1 && days <= 7;
  }

  /// A moment to show a reminder, or null when it is in the past or absent.
  static DateTime? pendingReminder(TodoItem task, DateTime now) {
    final reminder = reminderTime(task);
    if (task.completed || reminder == null || !reminder.isAfter(now)) {
      return null;
    }
    return reminder;
  }

  static DateTime? reminderTime(TodoItem task) =>
      FloatingTime.optional(task.reminderAt, task.floatingReminder);
}

/// The filter strip above the task list.
enum TaskFilter {
  all('All'),
  today('Today'),
  overdue('Overdue'),
  upcoming('Upcoming'),
  highPriority('High Priority'),
  completed('Completed'),
  unscheduled('Unscheduled');

  const TaskFilter(this.label);

  final String label;

  bool matches(TodoItem task, DateTime now) {
    switch (this) {
      case TaskFilter.all:
        return true;
      case TaskFilter.completed:
        return task.completed;
      case TaskFilter.highPriority:
        return !task.completed &&
            TaskPriority.fromStorage(task.priority) == TaskPriority.high;
      case TaskFilter.unscheduled:
        return !TaskSchedule.isScheduled(task);
      case TaskFilter.today:
        return TaskSchedule.isToday(task, now);
      case TaskFilter.overdue:
        return TaskSchedule.isOverdue(task, now);
      case TaskFilter.upcoming:
        return TaskSchedule.isUpcoming(task, now);
    }
  }
}

/// A task plus its nested subtasks, ready for indented rendering.
class TaskNode {
  const TaskNode({required this.task, required this.children});

  final TodoItem task;
  final List<TaskNode> children;

  bool get hasChildren => children.isNotEmpty;
}

/// Builds the parent/child tree in the order [tasks] arrived (the database
/// already orders by completion, priority and age).
///
/// Tasks whose parent is missing become roots instead of disappearing, and a
/// malformed cycle is broken by promoting the first revisited task to a root.
/// When [include] is supplied, a node is kept only if it or one of its
/// descendants matches, so filtered views still show the path to a match.
List<TaskNode> buildTaskTree(
  List<TodoItem> tasks, {
  bool Function(TodoItem task)? include,
}) {
  final byId = <String, TodoItem>{for (final task in tasks) task.id: task};
  final children = <String, List<TodoItem>>{};
  final rootIds = <String>[];

  for (final task in tasks) {
    final parentId = task.parentId;
    if (parentId == null || !byId.containsKey(parentId)) {
      rootIds.add(task.id);
    } else {
      children.putIfAbsent(parentId, () => []).add(task);
    }
  }

  final visited = <String>{};
  TaskNode? visit(TodoItem task) {
    if (!visited.add(task.id)) return null;
    final nested = <TaskNode>[];
    for (final child in children[task.id] ?? const <TodoItem>[]) {
      final node = visit(child);
      if (node != null) nested.add(node);
    }
    if (include != null && !include(task) && nested.isEmpty) {
      return null;
    }
    return TaskNode(task: task, children: nested);
  }

  final roots = <TaskNode>[];
  for (final id in rootIds) {
    final node = visit(byId[id]!);
    if (node != null) roots.add(node);
  }

  // Any task not reached from a declared root sits inside a cycle. Promote it
  // so the user can still see and fix it.
  for (final task in tasks) {
    if (visited.contains(task.id)) continue;
    final node = visit(task);
    if (node != null) roots.add(node);
  }
  return roots;
}
