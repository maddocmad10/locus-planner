import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/services/undo_service.dart';
import 'package:locus_planner/core/services/sync_change_applier.dart';
import 'package:locus_planner/core/utils/app_clock.dart';
import 'package:locus_planner/core/utils/completion_slot.dart';
import 'package:locus_planner/core/utils/recurrence.dart';
import 'package:locus_planner/core/utils/recurrence_spec.dart';
import 'package:locus_planner/features/tasks/data/task_metadata.dart';
import 'package:locus_planner/features/tasks/data/task_repository.dart';

void main() {
  group('date-only civil recurrence', () {
    test('Dec 1 in Asia/Kolkata stays Dec 1 when completed before UTC', () {
      // 2026-12-01 00:30 Asia/Kolkata is 2026-11-30 19:00 UTC. The stored
      // civil completion day must still drive the series.
      final advance = advanceTaskOccurrence(
        taskId: 'kolkata',
        slotKind: CompletionSlot.dateOnly,
        slotDateKey: '2026-12-01',
        recurrenceRule: Recurrence.daily,
        completedAt: DateTime.utc(2026, 11, 30, 19),
        completedDateKey: '2026-12-01',
      )!;

      expect(advance.completedOccurrenceKey, 'due:2026-12-01');
      expect(advance.kind, CompletionSlot.dateOnly);
      expect(advance.dueDateKey, '2026-12-02');
      expect(advance.due, DateTime(2026, 12, 2));
      expect(advance.occurrenceKey, 'due:2026-12-02');
    });

    test('two process zones with the same persisted evidence agree', () {
      // Same civil completion day (Dec 2) expressed as the 00:30 instant in
      // two different offset zones. The helper only receives civil evidence,
      // so neither process can shift the successor.
      final india = advanceTaskOccurrence(
        taskId: 'zones',
        slotKind: CompletionSlot.dateOnly,
        slotDateKey: '2026-12-01',
        recurrenceRule: Recurrence.daily,
        completedAt: DateTime.utc(2026, 12, 1, 19),
        completedDateKey: '2026-12-02',
      )!;
      final newYork = advanceTaskOccurrence(
        taskId: 'zones',
        slotKind: CompletionSlot.dateOnly,
        slotDateKey: '2026-12-01',
        recurrenceRule: Recurrence.daily,
        completedAt: DateTime.utc(2026, 12, 2, 5),
        completedDateKey: '2026-12-02',
      )!;

      expect(india.dueDateKey, '2026-12-03');
      expect(newYork.dueDateKey, '2026-12-03');
      expect(india.occurrenceKey, newYork.occurrenceKey);
    });

    test('never reads AppClock.now during replay', () {
      final original = AppClock.now;
      addTearDown(() => AppClock.now = original);

      AppClock.now = () => DateTime(2035, 6, 1, 12);
      final first = advanceTaskOccurrence(
        taskId: 'clock',
        slotKind: CompletionSlot.dateOnly,
        slotDateKey: '2026-12-01',
        recurrenceRule: Recurrence.daily,
        completedAt: DateTime.utc(2026, 12, 1, 12),
        completedDateKey: '2026-12-01',
      )!;

      AppClock.now = () => DateTime(2040, 1, 1, 12);
      final second = advanceTaskOccurrence(
        taskId: 'clock',
        slotKind: CompletionSlot.dateOnly,
        slotDateKey: '2026-12-01',
        recurrenceRule: Recurrence.daily,
        completedAt: DateTime.utc(2026, 12, 1, 12),
        completedDateKey: '2026-12-01',
      )!;

      expect(second.dueDateKey, first.dueDateKey);
      expect(second.due, first.due);
    });

    test('overdue completion across local midnight advances past it', () {
      // Daily task due Dec 1, completed just after midnight on Dec 3. The
      // successor must be Dec 4, not an occurrence already in the past.
      final advance = advanceTaskOccurrence(
        taskId: 'overdue',
        slotKind: CompletionSlot.dateOnly,
        slotDateKey: '2026-12-01',
        recurrenceRule: Recurrence.daily,
        completedAt: DateTime(2026, 12, 3, 0, 15),
        completedDateKey: '2026-12-03',
      )!;

      expect(advance.dueDateKey, '2026-12-04');
    });

    test('calendar arithmetic survives daylight-saving boundaries', () {
      var advance = advanceTaskOccurrence(
        taskId: 'dst',
        slotKind: CompletionSlot.dateOnly,
        slotDateKey: '2026-03-07',
        recurrenceRule: Recurrence.daily,
        completedAt: DateTime(2026, 3, 7, 8),
        completedDateKey: '2026-03-07',
      )!;
      expect(advance.dueDateKey, '2026-03-08');

      advance = advanceTaskOccurrence(
        taskId: 'dst',
        slotKind: CompletionSlot.dateOnly,
        slotDateKey: '2026-03-08',
        recurrenceRule: Recurrence.daily,
        completedAt: DateTime(2026, 3, 8, 8),
        completedDateKey: '2026-03-08',
      )!;
      expect(advance.dueDateKey, '2026-03-09');

      advance = advanceTaskOccurrence(
        taskId: 'dst',
        slotKind: CompletionSlot.dateOnly,
        slotDateKey: '2026-10-25',
        recurrenceRule: Recurrence.weekly,
        completedAt: DateTime(2026, 10, 25, 8),
        completedDateKey: '2026-10-25',
      )!;
      expect(advance.dueDateKey, '2026-11-01');
    });

    test('monthly rules clamp and keep a month-end chain', () {
      final midMonth = advanceTaskOccurrence(
        taskId: 'monthly',
        slotKind: CompletionSlot.dateOnly,
        slotDateKey: '2026-01-15',
        recurrenceRule: Recurrence.monthly,
        completedAt: DateTime(2026, 1, 15, 9),
        completedDateKey: '2026-01-15',
      )!;
      expect(midMonth.dueDateKey, '2026-02-15');

      final janEnd = advanceTaskOccurrence(
        taskId: 'monthly',
        slotKind: CompletionSlot.dateOnly,
        slotDateKey: '2026-01-31',
        recurrenceRule: Recurrence.monthly,
        completedAt: DateTime(2026, 1, 31, 9),
        completedDateKey: '2026-01-31',
      )!;
      expect(janEnd.dueDateKey, '2026-02-28');

      final febEnd = advanceTaskOccurrence(
        taskId: 'monthly',
        slotKind: CompletionSlot.dateOnly,
        slotDateKey: '2026-02-28',
        recurrenceRule: Recurrence.monthly,
        completedAt: DateTime(2026, 2, 28, 9),
        completedDateKey: '2026-02-28',
      )!;
      expect(febEnd.dueDateKey, '2026-03-31');
    });

    test('monthly weekday rules advance from the completion pivot', () {
      final advance = advanceTaskOccurrence(
        taskId: 'last-friday',
        slotKind: CompletionSlot.dateOnly,
        slotDateKey: '2026-01-30',
        recurrenceRule: Recurrence.monthly,
        recurrenceSpec: RecurrenceSpec.encodeMonthlyWeekday(
          ordinal: -1,
          weekday: DateTime.friday,
        ),
        completedAt: DateTime(2026, 1, 30, 9),
        completedDateKey: '2026-01-30',
      )!;

      expect(advance.dueDateKey, '2026-02-27');
    });

    test('excluded civil days are skipped deterministically', () {
      final advance = advanceTaskOccurrence(
        taskId: 'excluded',
        slotKind: CompletionSlot.dateOnly,
        slotDateKey: '2026-12-01',
        recurrenceRule: Recurrence.daily,
        completedAt: DateTime(2026, 12, 1, 8),
        completedDateKey: '2026-12-01',
        excludedDateKeys: const {'2026-12-02', '2026-12-03'},
      )!;

      expect(advance.dueDateKey, '2026-12-04');
    });
  });

  group('instant semantics', () {
    test('timed midnight stays a timed instant', () {
      final advance = advanceTaskOccurrence(
        taskId: 'timed',
        slotKind: CompletionSlot.instant,
        slotDue: DateTime.utc(2026, 5, 1),
        recurrenceRule: Recurrence.daily,
        completedAt: DateTime.utc(2026, 5, 1, 0, 30),
        completedDateKey: '2026-05-01',
      )!;

      expect(advance.kind, CompletionSlot.instant);
      expect(advance.due, DateTime.utc(2026, 5, 2));
      expect(advance.dueDateKey, isNull);
      expect(advance.occurrenceKey, 'due:2026-05-02T00:00:00.000Z');
    });

    test('an instant keeps its wall-clock time across a DST boundary', () {
      final due = DateTime(2026, 3, 7, 9);
      final advance = advanceTaskOccurrence(
        taskId: 'wall-clock',
        slotKind: CompletionSlot.instant,
        slotDue: due,
        recurrenceRule: Recurrence.daily,
        completedAt: DateTime(2026, 3, 7, 10),
        completedDateKey: '2026-03-07',
      )!;

      expect(advance.kind, CompletionSlot.instant);
      expect(advance.due, DateTime(2026, 3, 8, 9));
      expect(advance.due!.hour, 9);
    });

    test('legacy instants keep their instant and historical key shape', () {
      final advance = advanceTaskOccurrence(
        taskId: 'legacy',
        slotKind: CompletionSlot.legacyInstant,
        slotDue: DateTime(2026, 5, 1),
        recurrenceRule: Recurrence.daily,
        completedAt: DateTime(2026, 5, 1, 8),
        completedDateKey: '2026-05-01',
      )!;

      final utc = DateTime(2026, 5, 1).toUtc();
      final expected = CompletionSlot.isCivilMidnight(utc)
          ? 'due:${CompletionSlot.civilDateKeyFromFields(utc)}'
          : CompletionSlot.instantKey(utc);
      expect(advance.completedOccurrenceKey, expected);
      expect(advance.kind, CompletionSlot.legacyInstant);
      expect(advance.due, DateTime(2026, 5, 2));
      expect(advance.dueDateKey, isNull);
    });

    test('persisted occurrence evidence wins over zone-derived identity', () {
      // A legacy midnight instant replayed in another zone reads back as a
      // non-midnight local value. The stored occurrence_key is the durable
      // evidence and must keep the historical id.
      final advance = advanceTaskOccurrence(
        taskId: 'legacy',
        slotKind: CompletionSlot.legacyInstant,
        slotOccurrenceKey: 'due:2026-05-01',
        slotDue: DateTime(2026, 5, 1, 5, 30),
        recurrenceRule: Recurrence.daily,
        completedAt: DateTime(2026, 5, 1, 8),
        completedDateKey: '2026-05-01',
      )!;

      expect(advance.completedOccurrenceKey, 'due:2026-05-01');
    });
  });

  group('undated series', () {
    test('a replayed completion derives one successor generation', () {
      const taskId = 'undated';
      const generation = 'gen-current';
      const occurrence = 'undated:gen-current';

      final first = advanceTaskOccurrence(
        taskId: taskId,
        slotKind: CompletionSlot.undated,
        slotGeneration: generation,
        recurrenceSpec: RecurrenceSpec.encodeAfterCompletion(10),
        completedAt: DateTime(2026, 12, 1, 10),
        completedDateKey: '2026-12-01',
      )!;
      final replay = advanceTaskOccurrence(
        taskId: taskId,
        slotKind: CompletionSlot.undated,
        slotGeneration: generation,
        recurrenceSpec: RecurrenceSpec.encodeAfterCompletion(10),
        completedAt: DateTime(2026, 12, 1, 10),
        completedDateKey: '2026-12-01',
      )!;
      // A later duplicate delivery of the same slot must not fork the series.
      final lateDuplicate = advanceTaskOccurrence(
        taskId: taskId,
        slotKind: CompletionSlot.undated,
        slotGeneration: generation,
        recurrenceSpec: RecurrenceSpec.encodeAfterCompletion(10),
        completedAt: DateTime(2026, 12, 1, 23),
        completedDateKey: '2026-12-01',
      )!;

      expect(first.completedOccurrenceKey, occurrence);
      expect(first.generation, isNot(generation));
      expect(replay.generation, first.generation);
      expect(replay.occurrenceKey, first.occurrenceKey);
      expect(lateDuplicate.generation, first.generation);
      expect(lateDuplicate.occurrenceKey, first.occurrenceKey);
      expect(first.dueDateKey, isNull);
      expect(first.due, DateTime(2026, 12, 11, 9));
    });

    test('canonical completion tie-break is stable', () {
      final first = CompletionEvidence(
        id: 'cmp_b',
        completedAt: DateTime(2026, 12, 1, 10),
      );
      final second = CompletionEvidence(
        id: 'cmp_a',
        completedAt: DateTime(2026, 12, 1, 10),
      );
      final later = CompletionEvidence(
        id: 'cmp_0',
        completedAt: DateTime(2026, 12, 1, 11),
      );

      expect(
        CompletionSlot.canonicalCompletion([later, first, second])?.id,
        'cmp_a',
      );
      expect(CompletionSlot.canonicalCompletion([later, first])?.id, 'cmp_b');
    });
  });

  group('repository integration', () {
    late AppDatabase db;
    late UndoService undo;
    late TaskRepository repository;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      undo = UndoService();
      repository = TaskRepository(db, undo);
    });

    tearDown(() async {
      undo.dispose();
      await db.close();
    });

    test('date-only advance and history commit together', () async {
      final original = AppClock.now;
      addTearDown(() => AppClock.now = original);
      AppClock.now = () => DateTime(2026, 12, 1, 0, 30);

      final id = await repository.add(
        title: 'Civil',
        dueDate: DateTime(2026, 12, 1),
        recurrenceRule: Recurrence.daily,
      );

      await repository.toggle(id, true);

      final after = await db.getTodoItem(id);
      final completion = (await db.todoCompletionsFor(id)).single;
      expect(after!.dueKind, CompletionSlot.dateOnly);
      expect(after.dueDateKey, '2026-12-02');
      expect(after.dueDate, DateTime(2026, 12, 2));
      expect(completion.slotKind, CompletionSlot.dateOnly);
      expect(completion.slotDate, '2026-12-01');
      expect(completion.occurrenceKey, 'due:2026-12-01');
    });

    test(
      'overdue history and the authored successor converge in either delivery order',
      () async {
        final id = await repository.add(
          title: 'Overdue',
          dueDate: DateTime(2026, 11, 30),
          recurrenceRule: Recurrence.daily,
        );
        final before = await SyncChangeApplier.readFullState(db);
        final original = AppClock.now;
        addTearDown(() => AppClock.now = original);
        AppClock.now = () => DateTime(2026, 12, 2, 1, 30);
        await repository.toggle(id, true);
        // SQLite stamps versions using the real clock. Receive in that clock domain.
        AppClock.now = original;
        // The author's December 2 civil date may still be December 1 on a receiver.
        final after = await SyncChangeApplier.readFullState(db);
        final task = after.singleWhere((e) => e['entityType'] == 'todo');
        final history = after.singleWhere(
          (e) => e['entityType'] == 'todo_completion',
        );
        history['payload']['completed_at'] =
            DateTime.utc(2026, 12, 1, 20).millisecondsSinceEpoch ~/ 1000;
        for (final historyFirst in [true, false]) {
          final remote = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(remote.close);
          final apply = SyncChangeApplier(remote);
          await apply.apply(before);
          if (historyFirst) {
            await apply.apply([history]);
            expect((await remote.getTodoItem(id))!.dueDateKey, '2026-11-30');
          }
          await apply.apply([task]);
          await apply.apply([history]);
          expect((await remote.getTodoItem(id))!.dueDateKey, '2026-12-03');
          expect(
            (await remote.todoCompletionsFor(id)).single.id,
            history['entityId'],
          );
        }
      },
    );

    test('undo restores the exact kind, key and generation', () async {
      final original = AppClock.now;
      addTearDown(() => AppClock.now = original);
      AppClock.now = () => DateTime(2026, 12, 1, 10);

      final id = await repository.add(
        title: 'Undated',
        recurrenceSpec: RecurrenceSpec.encodeAfterCompletion(10),
        dueKind: CompletionSlot.undated,
      );
      final before = await db.getTodoItem(id);
      final generation = before!.undatedGeneration!;

      await repository.toggle(id, true);
      final advanced = await db.getTodoItem(id);
      expect(advanced!.undatedGeneration, isNot(generation));
      expect(advanced.dueDateKey, isNull);

      expect(await undo.undo(), isTrue);
      final restored = await db.getTodoItem(id);
      expect(restored!.dueKind, CompletionSlot.undated);
      expect(restored.undatedGeneration, generation);
      expect(restored.dueDateKey, isNull);
      expect(restored.dueDate, before.dueDate);
      expect(await db.todoCompletionsFor(id), isEmpty);
    });

    test(
      'editing an advanced undated series keeps kind and generation',
      () async {
        final original = AppClock.now;
        addTearDown(() => AppClock.now = original);
        AppClock.now = () => DateTime(2026, 12, 1, 10);

        final id = await repository.add(
          title: 'Undated edit',
          recurrenceSpec: RecurrenceSpec.encodeAfterCompletion(10),
          dueKind: CompletionSlot.undated,
        );
        await repository.toggle(id, true);
        final advanced = await db.getTodoItem(id);

        await repository.update(
          id: id,
          title: 'Renamed',
          dueDate: advanced!.dueDate,
          recurrenceSpec: advanced.recurrenceSpec,
        );

        final edited = await db.getTodoItem(id);
        expect(edited!.title, 'Renamed');
        expect(edited.dueKind, CompletionSlot.undated);
        expect(edited.undatedGeneration, advanced.undatedGeneration);
        expect(edited.dueDate, advanced.dueDate);
      },
    );

    test('legacy history keeps its stored instant and id formula', () async {
      final original = AppClock.now;
      addTearDown(() => AppClock.now = original);
      AppClock.now = () => DateTime(2026, 5, 1, 8);

      final id = await repository.add(
        title: 'Legacy',
        dueDate: DateTime(2026, 5, 1),
        dueKind: CompletionSlot.legacyInstant,
        recurrenceRule: Recurrence.daily,
      );

      await repository.toggle(id, true);

      final completion = (await db.todoCompletionsFor(id)).single;
      expect(completion.slotKind, CompletionSlot.legacyInstant);
      expect(completion.occurrenceDue, DateTime(2026, 5, 1));
      final utc = completion.occurrenceDue!.toUtc();
      final key = CompletionSlot.isCivilMidnight(utc)
          ? 'due:${CompletionSlot.civilDateKeyFromFields(utc)}'
          : CompletionSlot.instantKey(utc);
      expect(completion.occurrenceKey, key);
      expect(completion.id, CompletionSlot.completionIdFor(id, key));

      final after = await db.getTodoItem(id);
      expect(after!.dueKind, CompletionSlot.legacyInstant);
      expect(after.dueDate, DateTime(2026, 5, 2));
      expect(after.dueDateKey, isNull);
    });

    test(
      'an undated replay reuses the persisted successor generation',
      () async {
        final original = AppClock.now;
        addTearDown(() => AppClock.now = original);
        final completedAt = DateTime(2026, 12, 1, 10);
        AppClock.now = () => completedAt;

        final id = await repository.add(
          title: 'Undated replay',
          recurrenceSpec: RecurrenceSpec.encodeAfterCompletion(10),
          dueKind: CompletionSlot.undated,
        );
        final before = await db.getTodoItem(id);
        final generation = before!.undatedGeneration!;

        await repository.toggle(id, true);
        final afterToggle = await db.getTodoItem(id);
        final persistedGeneration = afterToggle!.undatedGeneration!;
        expect(persistedGeneration, isNot(generation));

        // The sync applier receives the same completion later. It must derive
        // the generation the repository already persisted, not a new one.
        final replay = advanceTaskOccurrence(
          taskId: id,
          slotKind: CompletionSlot.undated,
          slotGeneration: generation,
          recurrenceSpec: RecurrenceSpec.encodeAfterCompletion(10),
          completedAt: completedAt,
          completedDateKey: '2026-12-01',
        )!;

        expect(replay.generation, persistedGeneration);
        expect(
          (await db.todoCompletionsFor(id)).single.slotGeneration,
          generation,
        );
      },
    );
  });
}
