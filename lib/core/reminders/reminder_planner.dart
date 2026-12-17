import '../db/app_database.dart';
import '../models/reminder_kind.dart';
import '../utils/recurrence.dart';
import '../utils/recurrence_spec.dart';
import 'reminder_identity.dart';
import 'floating_time.dart';

/// A neutral reminder source the planner can schedule. [at] is already the
/// moment the notification should fire, while [occurrenceStart] identifies the
/// event occurrence (or task reminder time) it belongs to.
class PlannedSource {
  const PlannedSource({
    required this.kind,
    required this.id,
    required this.title,
    required this.at,
    required this.body,
    this.occurrenceStart,
    this.civilOccurrence,
    this.leadMinutes = 0,
  });

  final ReminderKind kind;
  final String id;
  final String title;
  final DateTime at;
  final String body;
  final DateTime? occurrenceStart;
  final String? civilOccurrence;
  final int leadMinutes;

  DateTime get occurrence => occurrenceStart ?? at;
}

/// One notification the phone should show at [fireAt].
class PlannedReminder {
  const PlannedReminder({
    required this.kind,
    required this.entityId,
    required this.id,
    required this.occurrenceStart,
    required this.fireAt,
    required this.title,
    required this.body,
    this.civilOccurrence,
    this.leadMinutes = 0,
  });

  /// Canonical occurrence key (`kind:entityId@occurrenceStartMs`). Unique per
  /// kind and occurrence, so a task and an event with the same id can never
  /// collide. The OS-visible id is [stableId].
  final String id;
  final ReminderKind kind;
  final String entityId;
  final DateTime occurrenceStart;
  final DateTime fireAt;
  final String title;
  final String body;
  final String? civilOccurrence;
  final int leadMinutes;

  String get eventId => entityId;

  ReminderOccurrence get occurrence => ReminderOccurrence(
    kind: kind,
    entityId: entityId,
    occurrenceStart: occurrenceStart,
  );

  String get stableId => occurrence.stableId;

  /// The form sent to the Android side.
  Map<String, Object> toMap() => {
    'id': civilOccurrence == null
        ? id
        : canonicalReminderKey(
            kind,
            entityId,
            DateTime.parse('${civilOccurrence}Z'),
          ),
    'kind': kind.name,
    'entityId': entityId,
    'at': fireAt.millisecondsSinceEpoch,
    'title': title,
    'body': body,
    'civilOccurrence': ?civilOccurrence,
    if (civilOccurrence != null) 'leadMinutes': leadMinutes,
  };
}

/// Works out which reminders Android has to be told about.
///
/// The phone cannot compute a recurring event's next occurrence while the app
/// is closed, so the app hands Android a rolling window of upcoming reminders
/// instead. Event occurrences and task reminders are reduced to neutral
/// [PlannedSource]s first, then planned together.
class ReminderPlanner {
  const ReminderPlanner._();

  static const horizon = Duration(days: 30);
  static const maxPerEvent = 60;
  static const maxTotal = 300;

  static List<PlannedReminder> plan(
    Iterable<PlannedSource> sources, {
    required DateTime now,
    int? totalLimit = maxTotal,
  }) {
    final planned = <PlannedReminder>[
      for (final source in sources)
        if (source.at.isAfter(now))
          PlannedReminder(
            kind: source.kind,
            entityId: source.id,
            id: canonicalReminderKey(source.kind, source.id, source.occurrence),
            occurrenceStart: source.occurrence,
            fireAt: source.at,
            title: source.title,
            body: source.body,
            civilOccurrence: source.civilOccurrence,
            leadMinutes: source.leadMinutes,
          ),
    ];
    planned.sort((a, b) {
      final byTime = a.fireAt.compareTo(b.fireAt);
      return byTime != 0 ? byTime : a.id.compareTo(b.id);
    });
    return totalLimit != null && planned.length > totalLimit
        ? planned.sublist(0, totalLimit)
        : planned;
  }

  /// Event occurrences whose reminder falls inside [window].
  static List<PlannedSource> sourcesForEvents(
    Iterable<Event> events, {
    required DateTime now,
    Duration window = horizon,
    int perEventLimit = maxPerEvent,
  }) {
    final until = now.add(window);
    final sources = <PlannedSource>[];
    for (final event in events) {
      if (!event.hasReminder || event.reminderMinutes < 0) continue;
      final lead = Duration(minutes: event.reminderMinutes);
      final floating = FloatingTime.civilFor(
        event.startTime,
        event.floatingStart,
      );
      if (floating != null) {
        var count = 0;
        for (final occurrence in Recurrence.floatingOccurrences(
          event,
          floating,
          now.add(lead),
          until.add(lead).add(const Duration(seconds: 1)),
        )) {
          final start = occurrence.event.startTime;
          final at = start.subtract(lead);
          if (!at.isAfter(now) || at.isAfter(until)) continue;
          if (count++ == perEventLimit) break;
          sources.add(
            PlannedSource(
              kind: ReminderKind.event,
              id: event.id,
              title: event.title,
              at: at,
              body: bodyFor(event.reminderMinutes),
              occurrenceStart: start,
              civilOccurrence: occurrence.civilStart,
              leadMinutes: event.reminderMinutes,
            ),
          );
        }
        continue;
      }
      final spec = RecurrenceSpec.tryParse(event.recurrenceSpec);
      if (spec?.isMonthlyWeekday == true) {
        for (final occurrence in spec!.expandEvent(
          event,
          now.add(lead),
          until.add(lead).add(const Duration(seconds: 1)),
        )) {
          final fireAt = occurrence.startTime.subtract(lead);
          if (!fireAt.isAfter(now) || fireAt.isAfter(until)) continue;
          sources.add(
            PlannedSource(
              kind: ReminderKind.event,
              id: event.id,
              title: event.title,
              at: fireAt,
              body: bodyFor(event.reminderMinutes),
              occurrenceStart: occurrence.startTime,
            ),
          );
        }
        continue;
      }
      var cursor = now;
      for (var count = 0; count < perEventLimit; count++) {
        final start = Recurrence.nextRemindableStart(
          start: event.startTime,
          rule: event.recurrenceRule,
          reminderMinutes: event.reminderMinutes,
          now: cursor,
          recurrenceEnd: event.recurrenceEnd,
          recurrenceExceptions: Recurrence.exceptionDayKeys(
            event.recurrenceExceptions,
          ),
        );
        if (start == null) break;
        final fireAt = start.subtract(lead);
        if (fireAt.isAfter(until)) break;
        sources.add(
          PlannedSource(
            kind: ReminderKind.event,
            id: event.id,
            title: event.title,
            at: fireAt,
            body: bodyFor(event.reminderMinutes),
            occurrenceStart: start,
          ),
        );
        cursor = fireAt;
      }
    }
    return sources;
  }

  /// One source per open task whose reminder is in the future.
  static List<PlannedSource> sourcesForTasks(
    Iterable<TodoItem> tasks, {
    required DateTime now,
  }) {
    final result = <PlannedSource>[];
    for (final task in tasks) {
      final stored = task.reminderAt;
      if (task.completed || stored == null) continue;
      final at = FloatingTime.resolve(stored, task.floatingReminder);
      if (!at.isAfter(now)) continue;
      result.add(
        PlannedSource(
          kind: ReminderKind.task,
          id: task.id,
          title: task.title,
          at: at,
          body: 'Task reminder',
          civilOccurrence: FloatingTime.civilFor(stored, task.floatingReminder),
        ),
      );
    }
    return result;
  }

  /// The text under an event title.
  static String bodyFor(int reminderMinutes) {
    if (reminderMinutes <= 0) return 'Starting now';
    if (reminderMinutes >= 60 && reminderMinutes % 60 == 0) {
      return 'Starts in ${reminderMinutes ~/ 60} h';
    }
    return 'Starts in $reminderMinutes min';
  }
}
