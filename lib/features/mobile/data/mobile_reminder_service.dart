import 'dart:async';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/db/app_database.dart';
import '../../../core/providers/database_provider.dart';
import '../../../core/utils/app_clock.dart';
import '../../../core/utils/recurrence.dart';
import '../../../core/reminders/reminder_planner.dart';
import '../../../core/reminders/floating_time.dart';
import '../../../core/services/error_log_service.dart';
import 'reminder_platform.dart';

final reminderPlatformProvider = Provider<ReminderPlatform>(
  (ref) => MethodChannelReminderPlatform(),
);

final mobileReminderServiceProvider = Provider<MobileReminderService>((ref) {
  final service = MobileReminderService(
    ref.watch(databaseProvider),
    ref.watch(reminderPlatformProvider),
  );
  ref.onDispose(() => unawaited(service.stop()));
  return service;
});

/// Keeps the phone's reminders in step with the events and to-do tables.
///
/// Events and tasks can change under the app at any time: the user edits one,
/// or a sync brings rows from the desktop. Watch both tables and rebuild the
/// whole window of upcoming reminders (see [ReminderPlanner]) whenever either
/// changes.
class MobileReminderService {
  MobileReminderService(this._db, this._platform);

  final AppDatabase _db;
  final ReminderPlatform _platform;
  StreamSubscription<List<Event>>? _eventSubscription;
  StreamSubscription<List<TodoItem>>? _taskSubscription;
  Timer? _refreshTimer;
  Future<void>? _inFlight;
  bool _again = false;

  /// Starts following events and tasks. Safe to call more than once.
  void start() {
    _eventSubscription ??= _db.watchAllEvents().listen(
      (_) => unawaited(refresh()),
      onError: (Object _) {
        // A broken stream must not take the app down; reminders are optional.
      },
    );
    _taskSubscription ??= _db.watchAllTodoItems().listen(
      (_) => unawaited(refresh()),
      onError: (Object _) {},
    );
    _refreshTimer ??= Timer.periodic(
      const Duration(hours: 6),
      (_) => unawaited(refresh()),
    );
  }

  Future<void> stop() async {
    final events = _eventSubscription;
    final tasks = _taskSubscription;
    _eventSubscription = null;
    _taskSubscription = null;
    _refreshTimer?.cancel();
    _refreshTimer = null;
    await events?.cancel();
    await tasks?.cancel();
  }

  /// Whether the user wants event reminders on this phone.
  Future<bool> isEnabled() async =>
      await _db.getSetting(AppDatabase.eventRemindersSettingKey) != 'false';

  Future<void> setEnabled(bool enabled) async {
    await _db.setSetting(
      AppDatabase.eventRemindersSettingKey,
      enabled.toString(),
    );
    await refresh();
  }

  /// Whether the user wants task reminders on this phone.
  Future<bool> tasksEnabled() async =>
      await _db.getSetting(AppDatabase.taskRemindersSettingKey) != 'false';

  Future<void> setTasksEnabled(bool enabled) async {
    await _db.setSetting(
      AppDatabase.taskRemindersSettingKey,
      enabled.toString(),
    );
    await refresh();
  }

  /// Rebuilds the reminders from the stored rows now. Calls that arrive while
  /// a rebuild is running are folded into one more pass.
  Future<void> refresh() {
    final running = _inFlight;
    if (running != null) {
      _again = true;
      return running;
    }
    final run = _drain();
    _inFlight = run;
    return run;
  }

  Future<void> _drain() async {
    try {
      do {
        _again = false;
        await _apply();
      } while (_again);
    } finally {
      _inFlight = null;
    }
  }

  Future<void> _apply() async {
    try {
      final plan = await buildMobileReminderPlan(_db);
      if (plan == null) {
        await _platform.cancelAll();
        return;
      }
      await _platform.replaceAll(
        plan.reminders,
        refreshBy: plan.refreshBy,
        eventsEnabled: plan.eventsEnabled,
        tasksEnabled: plan.tasksEnabled,
      );
    } on Object catch (error, stack) {
      // A failed platform call must leave the existing queue available for
      // delivery and allow the next refresh to retry.
      await ErrorLogService.log(error, stack);
    }
  }
}

typedef MobileReminderPlan = ({
  bool eventsEnabled,
  bool tasksEnabled,
  List<PlannedReminder> reminders,
  DateTime? refreshBy,
});

/// Shared by the foreground planner and the read-only Android refill engine.
Future<MobileReminderPlan?> buildMobileReminderPlan(AppDatabase db) async {
  final events =
      await db.getSetting(AppDatabase.eventRemindersSettingKey) != 'false';
  final tasks =
      await db.getSetting(AppDatabase.taskRemindersSettingKey) != 'false';
  if (!events && !tasks) return null;
  final now = AppClock.now();
  const window = Duration(days: 60);
  final horizon = now.add(window);
  final eventRows = events
      ? await (db.select(
          db.events,
        )..where((e) => e.hasReminder.equals(true))).get()
      : <Event>[];
  final sources = <PlannedSource>[
    ...ReminderPlanner.sourcesForEvents(
      eventRows,
      now: now,
      window: window,
      // A 60-day instant window can include 61 daily slots across DST.
      perEventLimit: window.inDays + 2,
    ),
    if (tasks)
      ...ReminderPlanner.sourcesForTasks(
        await (db.select(db.todoItems)..where(
              (t) => t.completed.equals(false) & t.reminderAt.isNotNull(),
            ))
            .get(),
        now: now,
      ),
  ];
  final planned = ReminderPlanner.plan(sources, now: now, totalLimit: null);
  const queueLimit = 2000;
  DateTime? cutoffRefresh;
  var queued = planned;
  if (planned.length > queueLimit) {
    final cutoff = planned[queueLimit - 1].fireAt;
    // Native refills have a one-minute minimum delay and Android can
    // defer them. Never omit a near-term alarm during a dense burst.
    final overlap = now.add(const Duration(minutes: 15));
    final through = cutoff.isAfter(overlap) ? cutoff : overlap;
    final firstOmitted = planned.indexWhere(
      (r) => r.fireAt.isAfter(through),
      queueLimit,
    );
    if (firstOmitted != -1) {
      final halfSpan = through.difference(now) ~/ 2;
      const maxLead = Duration(days: 7);
      queued = planned.sublist(0, firstOmitted);
      cutoffRefresh = through.subtract(halfSpan < maxLead ? halfSpan : maxLead);
    }
  }
  final beyondWindow = eventRows.any((event) {
    if (!event.hasReminder) return false;
    final start = FloatingTime.resolve(event.startTime, event.floatingStart);
    final civil = FloatingTime.civilFor(event.startTime, event.floatingStart);
    final end = civil == null
        ? event.recurrenceEnd
        : Recurrence.floatingEnd(event, civil);
    final endLocal = civil == null || end == null
        ? end
        : FloatingTime.localFromCivil(FloatingTime.civil(end));
    final lead = Duration(minutes: event.reminderMinutes);
    return start.subtract(lead).isAfter(horizon) ||
        (Recurrence.isRecurringEvent(event) &&
            (endLocal?.subtract(lead).isAfter(horizon) ?? true));
  });
  // Tasks are unbounded in time. Their cutoff must not advance the event window.
  final windowRefresh = horizon.subtract(const Duration(days: 7));
  return (
    eventsEnabled: events,
    tasksEnabled: tasks,
    reminders: queued,
    refreshBy:
        beyondWindow &&
            (cutoffRefresh == null || windowRefresh.isBefore(cutoffRefresh))
        ? windowRefresh
        : cutoffRefresh,
  );
}
