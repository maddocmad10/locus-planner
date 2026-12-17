import '../db/app_database.dart';
import 'day_math.dart';
import 'recurrence.dart';

/// One occurrence of an event on a particular day.
///
/// [event] is the stored row (editing it changes the whole series), while
/// [start] is the occurrence's start time, which differs from the stored start
/// for every repeat after the first one.
class AgendaEntry {
  const AgendaEntry({
    required this.event,
    required this.start,
    required this.isRecurring,
  });

  final Event event;
  final DateTime start;

  /// True when [event] repeats, even if [start] is its first occurrence.
  final bool isRecurring;
}

/// The events that happen on [day], with repeats expanded into their
/// occurrences and sorted by start time.
///
/// Uses the same local-time projection and recurrence rules as the calendar.
List<AgendaEntry> agendaForDay(Iterable<Event> events, DateTime day) {
  final from = DateTime(day.year, day.month, day.day);
  final to = DayMath.addDays(from, 1);
  final entries = <AgendaEntry>[];

  for (final event in events) {
    final recurring = Recurrence.isRecurringEvent(event);
    for (final occurrence in Recurrence.expand(event, from, to)) {
      entries.add(
        AgendaEntry(
          event: event,
          start: occurrence.startTime,
          isRecurring: recurring,
        ),
      );
    }
  }

  entries.sort((a, b) {
    final byStart = a.start.compareTo(b.start);
    return byStart != 0 ? byStart : a.event.id.compareTo(b.event.id);
  });
  return entries;
}
