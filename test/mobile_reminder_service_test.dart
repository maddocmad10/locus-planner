import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/utils/app_clock.dart';
import 'package:locus_planner/features/mobile/data/mobile_reminder_service.dart';

import 'helpers/fake_reminder_platform.dart';

void main() {
  late AppDatabase db;
  late FakeReminderPlatform platform;
  late MobileReminderService service;

  setUp(() {
    AppClock.now = () => DateTime(2026, 10, 28, 8);
    db = AppDatabase.forTesting(NativeDatabase.memory());
    platform = FakeReminderPlatform();
    service = MobileReminderService(db, platform);
  });

  tearDown(() async {
    AppClock.now = DateTime.now;
    await service.stop();
    await db.close();
  });

  Future<void> addEvent(
    String id, {
    required DateTime start,
    bool reminder = true,
    int minutes = 15,
  }) => db
      .into(db.events)
      .insert(
        EventsCompanion.insert(
          id: id,
          title: 'Event $id',
          startTime: start,
          hasReminder: Value(reminder),
          reminderMinutes: Value(minutes),
        ),
      );

  Future<void> until(bool Function() condition) async {
    for (var i = 0; i < 200 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(condition(), isTrue, reason: 'condition was not met in time');
  }

  test(
    'cutoff followed by another minute cannot be missed by a near-deadline refill',
    () async {
      var now = DateTime(2026, 10, 28, 8, 59, 59);
      AppClock.now = () => now;
      final cutoff = DateTime(2026, 10, 28, 9);

      await db.customStatement(
        "WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<2001) INSERT INTO todo_items(id,title,created_at,reminder_at) SELECT 't'||i,'Task',?,?+CASE WHEN i>2000 THEN 60 ELSE 0 END FROM seq",
        [
          now.millisecondsSinceEpoch ~/ 1000,
          cutoff.millisecondsSinceEpoch ~/ 1000,
        ],
      );
      final plan = (await buildMobileReminderPlan(db))!;
      final queued = plan.reminders.any((r) => r.entityId == 't2001');
      now = now.add(const Duration(seconds: 62));
      final next = (await buildMobileReminderPlan(db))!;
      expect(queued, isTrue);
      expect(next.reminders.where((r) => r.entityId == 't2001'), isEmpty);
    },
  );
  test('distant tasks cannot postpone event window refill', () async {
    final now = AppClock.now();
    await addEvent('soon', start: now.add(const Duration(days: 61)));
    await db.customStatement(
      "WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<2001) INSERT INTO todo_items(id,title,created_at,reminder_at) SELECT 't'||i,'Task',?,?+i FROM seq",
      [
        now.millisecondsSinceEpoch ~/ 1000,
        now.add(const Duration(days: 120)).millisecondsSinceEpoch ~/ 1000,
      ],
    );
    final plan = (await buildMobileReminderPlan(db))!;

    expect(plan.refreshBy!.difference(now).inDays, 53);
  });

  test('refresh sends the upcoming reminders to the phone', () async {
    await addEvent('a', start: DateTime(2026, 10, 28, 9));

    await service.refresh();

    final sent = platform.replaced.last;
    expect(sent, hasLength(1));
    expect(sent.single.title, 'Event a');
    expect(sent.single.fireAt, DateTime(2026, 10, 28, 8, 45));
    expect(sent.single.body, 'Starts in 15 min');
  });

  test('the Android queue keeps every simultaneous reminder', () async {
    final start = DateTime(2026, 10, 28, 9);
    await db.customStatement(
      'WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<501) '
      'INSERT INTO events(id,title,start_time,has_reminder,reminder_minutes) '
      "SELECT 'e'||i,'Example',?,1,0 FROM seq",
      [start.millisecondsSinceEpoch ~/ 1000],
    );
    final plan = (await buildMobileReminderPlan(db))!;
    expect(plan.reminders, hasLength(501));
    expect(plan.reminders.map((r) => r.entityId).toSet(), hasLength(501));
  });

  test('queue cut keeps all 300 reminders sharing the cutoff', () async {
    final start = DateTime(2026, 10, 28, 9);
    await db.customStatement(
      'WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<300) '
      'INSERT INTO events(id,title,start_time,has_reminder,reminder_minutes,recurrence_rule) '
      "SELECT 'daily'||i,'Daily example',?,1,0,'daily' FROM seq",
      [start.millisecondsSinceEpoch ~/ 1000],
    );
    final plan = (await buildMobileReminderPlan(db))!;
    final cutoff = start.add(const Duration(days: 6));
    expect(plan.reminders, hasLength(2100));
    expect(plan.reminders.where((r) => r.fireAt == cutoff), hasLength(300));
    expect(
      plan.refreshBy,
      cutoff.subtract(cutoff.difference(AppClock.now()) ~/ 2),
    );
    AppClock.now = () => cutoff.add(const Duration(minutes: 1));
    final refill = (await buildMobileReminderPlan(db))!;
    expect(refill.reminders.first.fireAt, start.add(const Duration(days: 7)));
    expect(refill.reminders.last.fireAt.isAfter(cutoff), isTrue);
  });

  test('an event added later is picked up by the watcher', () async {
    service.start();
    await until(() => platform.replaced.isNotEmpty);
    expect(platform.replaced.last, isEmpty);

    await addEvent('a', start: DateTime(2026, 10, 28, 9));

    await until(() => platform.replaced.last.isNotEmpty);
    expect(platform.replaced.last.single.eventId, 'a');
  });

  test('rows written by a sync are picked up like any other', () async {
    service.start();
    await until(() => platform.replaced.isNotEmpty);

    // The sync applier writes straight to the table and then announces it.
    final startSeconds =
        DateTime(2026, 10, 28, 12).millisecondsSinceEpoch ~/ 1000;
    await db.customStatement(
      'INSERT INTO events (id, title, start_time, has_reminder, '
      'reminder_minutes) VALUES (?, ?, ?, 1, 10)',
      ['from-desktop', 'From desktop', startSeconds],
    );
    db.markTablesUpdated([db.events]);

    await until(() => platform.replaced.last.isNotEmpty);
    expect(platform.replaced.last.single.eventId, 'from-desktop');
  });

  test('a deleted event loses its reminder', () async {
    await addEvent('a', start: DateTime(2026, 10, 28, 9));
    await service.refresh();
    expect(platform.replaced.last, hasLength(1));

    await (db.delete(db.events)..where((t) => t.id.equals('a'))).go();
    await service.refresh();

    expect(platform.replaced.last, isEmpty);
  });

  test('task reminders are planned alongside event reminders', () async {
    await db
        .into(db.todoItems)
        .insert(
          TodoItemsCompanion.insert(
            id: 't1',
            title: 'Pay bill',
            createdAt: DateTime(2026, 10, 1),
            reminderAt: Value(DateTime(2026, 10, 28, 9)),
          ),
        );
    await addEvent('a', start: DateTime(2026, 10, 28, 10));

    await service.refresh();

    expect(platform.replaced.last, hasLength(2));
    expect(
      platform.replaced.last.map((reminder) => reminder.entityId),
      containsAll(['t1', 'a']),
    );
  });

  test('turning reminders off cancels everything and on restores it', () async {
    await addEvent('a', start: DateTime(2026, 10, 28, 9));
    await service.refresh();
    await service.setTasksEnabled(false);
    expect(platform.lastEventsEnabled, isTrue);
    expect(platform.lastTasksEnabled, isFalse);
    final sentBefore = platform.replaced.length;

    await service.setEnabled(false);

    expect(await service.isEnabled(), isFalse);
    expect(platform.cancelled, greaterThanOrEqualTo(1));
    expect(platform.replaced.length, sentBefore);

    await service.setEnabled(true);
    await service.setTasksEnabled(true);

    expect(await service.isEnabled(), isTrue);
    expect(platform.replaced.last, hasLength(1));
  });

  test('reminders are on until the user switches them off', () async {
    expect(await service.isEnabled(), isTrue);
  });

  test('a failing phone does not break refresh or the next one', () async {
    await addEvent('a', start: DateTime(2026, 10, 28, 9));
    platform.failing = true;

    await service.refresh();
    expect(platform.replaced, isEmpty);

    platform.failing = false;
    await service.refresh();
    expect(platform.replaced.last, hasLength(1));
  });

  test('a burst of refreshes costs at most two passes', () async {
    await addEvent('a', start: DateTime(2026, 10, 28, 9));

    await Future.wait([for (var i = 0; i < 6; i++) service.refresh()]);

    expect(platform.replaced.length, lessThanOrEqualTo(2));
    expect(platform.replaced.last, hasLength(1));
  });

  test('stop ends the watcher', () async {
    service.start();
    await until(() => platform.replaced.isNotEmpty);
    await service.stop();
    final count = platform.replaced.length;

    await addEvent('a', start: DateTime(2026, 10, 28, 9));
    await Future<void>.delayed(const Duration(milliseconds: 100));

    expect(platform.replaced.length, count);
  });
}
