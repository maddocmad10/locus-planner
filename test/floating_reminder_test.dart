import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/reminders/floating_time.dart';
import 'package:locus_planner/core/reminders/reminder_planner.dart';
import 'package:locus_planner/core/security/database_paths.dart';
import 'package:locus_planner/core/services/data_export_service.dart';
import 'package:locus_planner/core/services/ics_export_service.dart';
import 'package:locus_planner/core/services/ics_import.dart';
import 'package:locus_planner/core/services/sync_change_applier.dart';
import 'package:locus_planner/core/utils/app_clock.dart';
import 'package:locus_planner/features/mobile/data/reminder_background.dart';

void main() {
  test(
    'background refill opens an existing database read-only and rolls the horizon',
    () async {
      final directory = await Directory.systemTemp.createTemp('locus-refill-');
      addTearDown(() => directory.delete(recursive: true));
      final database = File(
        '${directory.path}${Platform.pathSeparator}locus_planner.db',
      );
      final paths = DatabasePaths(
        dataDirectory: directory,
        databaseFile: database,
      );
      final originalClock = AppClock.now;
      addTearDown(() => AppClock.now = originalClock);
      final start = DateTime(2027, 1, 12, 9);
      var now = start.subtract(const Duration(hours: 1));
      AppClock.now = () => now;
      final writer = AppDatabase.forTesting(NativeDatabase(database));
      try {
        await writer
            .into(writer.events)
            .insert(
              EventsCompanion.insert(
                id: 'series',
                title: 'Daily',
                startTime: start,
                floatingStart: Value(FloatingTime.capture(start)),
                hasReminder: const Value(true),
                recurrenceRule: const Value('daily'),
              ),
            );
      } finally {
        await writer.close();
      }
      final before = await database.readAsBytes();
      final first = (await readBackgroundReminderPlan(paths))!;
      expect(first.reminders.first.occurrenceStart, start);
      now = now.add(const Duration(days: 54));
      final second = (await readBackgroundReminderPlan(paths))!;
      expect(
        second.reminders.last.fireAt.isAfter(first.reminders.last.fireAt),
        isTrue,
      );
      expect(second.refreshBy!.isAfter(first.refreshBy!), isTrue);
      expect(await database.readAsBytes(), before);

      await paths.restoreJournalFile.writeAsString('{}');
      await expectLater(readBackgroundReminderPlan(paths), throwsStateError);
      expect(await database.readAsBytes(), before);
    },
  );

  test(
    'wall-clock reminders survive sync and backup with fixed peers unchanged',
    () async {
      final source = AppDatabase.forTesting(NativeDatabase.memory());
      final peer = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(source.close);
      addTearDown(peer.close);
      final original = DateTime.utc(2027, 1, 12, 15);
      final civil =
          '${original.millisecondsSinceEpoch ~/ 1000}|2027-01-12T09:00:00.000';
      await source
          .into(source.events)
          .insert(
            EventsCompanion.insert(
              id: 'event',
              title: 'Local calendar event',
              startTime: original,
              hasReminder: const Value(true),
              floatingStart: Value(civil),
              recurrenceRule: const Value('daily'),
            ),
          );
      await source
          .into(source.events)
          .insert(
            EventsCompanion.insert(
              id: 'fixed',
              title: 'Imported meeting',
              startTime: original,
              hasReminder: const Value(true),
            ),
          );
      await source
          .into(source.todoItems)
          .insert(
            TodoItemsCompanion.insert(
              id: 'task',
              title: 'Local task',
              createdAt: original,
              reminderAt: Value(original),
              floatingReminder: Value(civil),
            ),
          );
      await SyncChangeApplier(
        peer,
      ).apply(await SyncChangeApplier.readFullState(source));
      final events = await peer.select(peer.events).get();
      final tasks = await peer.select(peer.todoItems).get();
      final now = DateTime(2027, 1, 11);
      final plan = ReminderPlanner.plan([
        ...ReminderPlanner.sourcesForEvents(events, now: now),
        ...ReminderPlanner.sourcesForTasks(tasks, now: now),
      ], now: now);
      expect(
        plan.firstWhere((r) => r.entityId == 'event').fireAt,
        DateTime(2027, 1, 12, 8, 50),
      );
      expect(
        plan
            .firstWhere((r) => r.entityId == 'fixed')
            .fireAt
            .millisecondsSinceEpoch,
        original.subtract(const Duration(minutes: 10)).millisecondsSinceEpoch,
      );
      expect(
        plan.firstWhere((r) => r.entityId == 'task').fireAt,
        DateTime(2027, 1, 12, 9),
      );
      expect(
        plan
            .firstWhere((r) => r.entityId == 'event')
            .toMap()['civilOccurrence'],
        '2027-01-12T09:00:00.000',
      );

      final backupText = await DataExportService(peer).buildBackupJson();
      final backup = jsonDecode(backupText) as Map;
      expect(
        (backup['events'] as List).any((row) => row['floatingStart'] == civil),
        isTrue,
      );
      expect((backup['todo_items'] as List).single['floatingReminder'], civil);
      final restored = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(restored.close);
      await DataExportService(restored).restoreFromJson(backupText);
      expect(
        (await restored.select(restored.todoItems).getSingle())
            .floatingReminder,
        civil,
      );
      final restoredEvent = (await restored.select(restored.events).get())
          .singleWhere((event) => event.id == 'event');
      expect(restoredEvent.floatingStart, civil);
      final exported = IcsExportService.buildIcsCalendar([
        restoredEvent.copyWith(recurrenceRule: const Value(null)),
      ]);
      expect(exported, contains('DTSTART:20270112T090000\r\n'));

      final snapshot = await SyncChangeApplier.readFullState(peer);
      final row = snapshot.singleWhere((row) => row['entityId'] == 'event');
      final before = (row['payload'] as Map)['updated_at'] as int;
      final legacy = Map<String, dynamic>.from(row['payload'] as Map)
        ..remove('floating_start')
        ..remove('fv')
        ..['updated_at'] = before + 1000
        ..['start_time'] = original.millisecondsSinceEpoch ~/ 1000 + 3600;
      await SyncChangeApplier(peer).apply([
        {
          ...row,
          'deviceId': 'legacy',
          'originDeviceId': 'legacy',
          'payload': legacy,
        },
      ]);
      final changed = (await peer.select(peer.events).get()).singleWhere(
        (event) => event.id == 'event',
      );
      expect(changed.floatingStart, isNull);
      expect(
        changed.startTime.millisecondsSinceEpoch,
        original.add(const Duration(hours: 1)).millisecondsSinceEpoch,
      );
    },
  );

  test(
    'sync validates recurrence end on insert and after a legacy edit',
    () async {
      final source = AppDatabase.forTesting(NativeDatabase.memory());
      final target = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(source.close);
      addTearDown(target.close);
      final start = DateTime(2027, 1, 12, 9);
      final end = DateTime(2027, 2, 12, 9);
      for (final id in ['matching', 'stale']) {
        await source
            .into(source.events)
            .insert(
              EventsCompanion.insert(
                id: id,
                title: id,
                startTime: start,
                recurrenceRule: const Value('daily'),
                recurrenceEnd: Value(end),
                floatingRecurrenceEnd: Value(
                  FloatingTime.capture(id == 'matching' ? end : start),
                ),
              ),
            );
      }
      final snapshot = await SyncChangeApplier.readFullState(source);
      final applier = SyncChangeApplier(target);
      await applier.apply(snapshot);
      Future<Event> event(String id) => (target.select(
        target.events,
      )..where((row) => row.id.equals(id))).getSingle();
      expect((await event('stale')).floatingRecurrenceEnd, isNull);
      expect(
        (await event('matching')).floatingRecurrenceEnd,
        FloatingTime.capture(end),
      );

      final message = snapshot.singleWhere(
        (row) => row['entityId'] == 'matching',
      );
      final payload = Map<String, dynamic>.from(message['payload'] as Map)
        ..remove('floating_recurrence_end')
        ..remove('fv');
      final newer = (payload['updated_at'] as int) + 1000;
      payload['updated_at'] = newer;
      payload['recurrence_end'] = end.millisecondsSinceEpoch ~/ 1000 + 3600;
      await applier.apply([
        {
          ...message,
          'deviceId': 'legacy',
          'originDeviceId': 'legacy',
          'payload': payload,
        },
      ]);
      expect((await event('matching')).floatingRecurrenceEnd, isNull);
      final version = await target
          .customSelect(
            "SELECT * FROM sync_field_versions WHERE entity_type='event' AND entity_id='matching' AND field='floating_recurrence_end'",
          )
          .getSingle();
      expect(version.read<String>('device_id'), 'legacy');
    },
  );

  test('a legacy edit of the instant invalidates an earlier local value', () {
    final before = DateTime(2027, 1, 12, 9);
    final after = before.add(const Duration(hours: 1));
    expect(FloatingTime.resolve(after, FloatingTime.capture(before)), after);
    expect(FloatingTime.capture(DateTime.utc(2027, 1, 12, 9)), isNull);
  });

  test('iCalendar distinguishes local, UTC and explicitly zoned starts', () {
    final parsed = IcsParser.parse('''
BEGIN:VCALENDAR
BEGIN:VEVENT
UID:local
SUMMARY:Local
DTSTART:20270112T090000
END:VEVENT
BEGIN:VEVENT
UID:utc
SUMMARY:UTC
DTSTART:20270112T090000Z
END:VEVENT
BEGIN:VEVENT
UID:zoned
SUMMARY:Zoned
DTSTART;TZID=Asia/Kolkata:20270112T090000
END:VEVENT
END:VCALENDAR
''');
    expect(
      {for (final event in parsed.events) event.uid: event.floatingStart},
      {'local': true, 'utc': false, 'zoned': false},
    );
  });
}
