import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/reminders/floating_time.dart';
import 'package:locus_planner/core/services/undo_service.dart';
import 'package:locus_planner/features/tasks/data/task_repository.dart';
import 'package:locus_planner/core/services/sync_change_applier.dart';

Future<AppDatabase> _db(String device) async {
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  await db.setSetting(AppDatabase.syncDeviceIdSettingKey, device);
  return db;
}

Future<Map<String, dynamic>> _lastPayload(AppDatabase db) async {
  final row = await db
      .customSelect(
        'SELECT payload, device_id FROM sync_outbox ORDER BY id DESC LIMIT 1',
      )
      .getSingle();
  return {
    'payload': jsonDecode(row.read<String>('payload')) as Map<String, dynamic>,
    'deviceId': row.readNullable<String>('device_id'),
  };
}

Future<List<Map<String, dynamic>>> _pending(AppDatabase db, String id) async {
  final rows =
      await (db.select(db.syncOutbox)
            ..where((row) => row.entityId.equals(id))
            ..orderBy([(row) => OrderingTerm.asc(row.id)]))
          .get();
  return [
    for (final row in rows)
      {
        'entityType': row.entityType,
        'entityId': row.entityId,
        'operation': row.operation,
        'deviceId': row.deviceId,
        'payload': jsonDecode(row.payload),
      },
  ];
}

Future<void> _apply(AppDatabase target, Map<String, dynamic> change) async {
  await SyncChangeApplier(target).apply([
    {
      'entityType': 'todo',
      'entityId': 't1',
      'operation': 'upsert',
      'payload': change['payload'],
      'deviceId': change['deviceId'],
    },
  ]);
}

void scheduleMergeTests() {
  Map<String, dynamic> wire(
    int version,
    int scheduleVersion,
    String device,
    String title,
    String rule, {
    String id = 't1',
  }) => {
    'entityType': 'todo',
    'entityId': id,
    'operation': 'upsert',
    'deviceId': device,
    'payload': {
      'id': id,
      'title': title,
      'completed': 0,
      'created_at': 100,
      'updated_at': version,
      'hlc_counter': 0,
      'recurrence_rule': rule,
      'recurrence_spec': null,
      'fv': {
        'title': [version, 0, device],
        'recurrence_rule': [scheduleVersion, 0, 'schedule-writer'],
        'recurrence_spec': [scheduleVersion, 0, 'schedule-writer'],
      },
    },
  };
  test('later title-only update preserves newer schedule', () async {
    final db = await _db('receiver');
    addTearDown(db.close);
    final now = DateTime.now().millisecondsSinceEpoch;
    final apply = SyncChangeApplier(db);
    await apply.apply([
      wire(now - 1000, now - 1000, 'a', 'old title', 'weekly'),
    ]);
    await apply.apply([wire(now, now - 2000, 'b', 'new title', 'daily')]);
    expect((await db.getTodoItem('t1'))!.recurrenceRule, 'weekly');
  });
  test(
    'first sync from a fast peer allows the next local edit to win',
    () async {
      final db = await _db('receiver');
      final peer = await _db('fast-peer');
      addTearDown(db.close);
      addTearDown(peer.close);
      final stamp = DateTime.now()
          .add(const Duration(minutes: 3))
          .millisecondsSinceEpoch;
      final original = wire(stamp, stamp, 'fast-peer', 'original', 'daily');
      await SyncChangeApplier(peer).apply([original]);
      final receiver = SyncChangeApplier(db);
      final older = stamp - const Duration(minutes: 2).inMilliseconds;
      await receiver.apply([
        wire(older, older, 'slow-peer', 'another task', 'daily', id: 't2'),
        original,
      ]);
      // Updating the other task after the newer arrival must also preserve
      // the shared clock used to timestamp the next local edit.
      await receiver.apply([
        wire(older + 1, older, 'slow-peer', 'another edit', 'daily', id: 't2'),
      ]);
      await (db.update(db.todoItems)..where((t) => t.id.equals('t1'))).write(
        const TodoItemsCompanion(title: Value('edited after sync')),
      );
      final snapshot = await SyncChangeApplier.readFullState(db);
      await SyncChangeApplier(peer).apply(snapshot);
      expect((await peer.getTodoItem('t1'))!.title, 'edited after sync');
    },
  );
  test(
    'older peer changing a title preserves date-only slot identity',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final tasks = TaskRepository(db, UndoService());
      final id = await tasks.add(
        title: 'new peer',
        dueDate: DateTime(2026, 12, 4),
      );
      final original = (await db.getTodoItem(id))!;
      expect(original.dueDateKey, '2026-12-04');
      final todo = (await SyncChangeApplier.readFullState(
        db,
      )).singleWhere((r) => r['entityType'] == 'todo');
      final payload = todo['payload'] as Map<String, dynamic>;
      final later = (payload['updated_at'] as int) + 100;
      payload['updated_at'] = later;
      payload['title'] = 'old peer edit';
      final fields = payload['fv'] as Map;
      fields['title'] = [later, 0, 'old'];
      for (final name in ['due_kind', 'due_date_key', 'undated_generation']) {
        payload.remove(name);
        fields.remove(name);
      }
      await SyncChangeApplier(db).apply([todo]);
      final changed = (await db.getTodoItem(id))!;
      expect(changed.title, 'old peer edit');
      expect(changed.dueDateKey, '2026-12-04');
    },
  );
}

void main() {
  test('three replicas converge after concurrent edits and replay', () async {
    final replicas = [
      await _db('desktop'),
      await _db('phone-a'),
      await _db('phone-b'),
    ];
    for (final replica in replicas) {
      addTearDown(replica.close);
    }
    final appliers = replicas.map(SyncChangeApplier.new).toList();
    const seedCount = int.fromEnvironment(
      'LOCUS_SYNC_SEEDS',
      defaultValue: 200,
    );
    for (var seed = 0; seed < seedCount; seed++) {
      final random = Random(seed);
      final id = 'seed-$seed';
      await replicas.first
          .into(replicas.first.todoItems)
          .insert(
            TodoItemsCompanion.insert(
              id: id,
              title: 'initial',
              createdAt: DateTime.now(),
            ),
          );
      Future<Map<String, dynamic>> capture(AppDatabase db) async => {
        ...await _lastPayload(db),
        'entityType': 'todo',
        'entityId': id,
        'operation': 'upsert',
      };

      final initial = await capture(replicas.first);
      for (final applier in appliers.skip(1)) {
        await applier.apply([initial]);
      }
      final edits = [
        TodoItemsCompanion(title: Value('title-$seed')),
        TodoItemsCompanion(notes: Value('notes-$seed')),
        TodoItemsCompanion(priority: Value(1 + random.nextInt(3))),
      ]..shuffle(random);
      final changes = <Map<String, dynamic>>[];
      for (var i = 0; i < replicas.length; i++) {
        final db = replicas[i];
        await (db.update(
          db.todoItems,
        )..where((row) => row.id.equals(id))).write(edits[i]);
        changes.add(await capture(db));
      }
      for (var i = 0; i < replicas.length; i++) {
        final delivery = [...changes, changes[random.nextInt(changes.length)]]
          ..shuffle(random);
        for (final message in delivery) {
          await appliers[i].apply([message]);
        }
        final row = (await replicas[i].getTodoItem(id))!;
        expect(row.title, 'title-$seed', reason: 'seed $seed, replica $i');
        expect(row.notes, 'notes-$seed', reason: 'seed $seed, replica $i');
        expect(
          row.priority,
          edits.firstWhere((edit) => edit.priority.present).priority.value,
          reason: 'seed $seed, replica $i',
        );
      }
      if (random.nextBool()) {
        final writer = replicas[random.nextInt(replicas.length)];
        await (writer.delete(
          writer.todoItems,
        )..where((row) => row.id.equals(id))).go();
        final deleted = (await _pending(writer, id)).last;
        expect(deleted['operation'], 'delete');
        for (var i = 0; i < replicas.length; i++) {
          await appliers[i].apply([deleted]);
          final replay = [...changes, initial, deleted]..shuffle(random);
          for (final message in replay) {
            await appliers[i].apply([message]);
          }
          expect(
            await replicas[i].getTodoItem(id),
            isNull,
            reason: 'stale replay revived seed $seed on replica $i',
          );
        }
      }
    }
    for (final replica in replicas) {
      expect(
        await replica.customSelect('PRAGMA foreign_key_check').get(),
        isEmpty,
      );
    }
  }, timeout: const Timeout(Duration(minutes: 20)));

  test(
    'three replicas converge after floating event edits and legacy relay',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'locus-event-relay-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final desktop = await _db('desktop-event');
      final phone = await _db('phone-event');
      final file = File(
        '${directory.path}${Platform.pathSeparator}legacy.sqlite',
      );
      var legacy = AppDatabase.forTesting(NativeDatabase(file));
      await legacy.setSetting(
        AppDatabase.syncDeviceIdSettingKey,
        'legacy-event',
      );
      addTearDown(() async {
        await legacy.close();
        await phone.close();
        await desktop.close();
      });
      const seeds = int.fromEnvironment('LOCUS_SYNC_SEEDS', defaultValue: 200);
      Map<String, dynamic> legacyWire(Map<String, dynamic> message) {
        final payload = Map<String, dynamic>.of(
          message['payload'] as Map<String, dynamic>,
        );
        final versions = Map<String, dynamic>.of(
          payload['fv'] as Map<String, dynamic>,
        );
        for (final key in ['floating_start', 'floating_recurrence_end']) {
          payload.remove(key);
          versions.remove(key);
        }
        return {
          ...message,
          'payload': {...payload, 'fv': versions},
        };
      }

      for (var seed = 0; seed < seeds; seed++) {
        final random = Random(seed);
        final reason = 'event seed $seed';
        final id = 'event-$seed';
        final start = DateTime(2027, 1, 4, 9);
        final until = DateTime(2027, 2, 1, 9);
        await desktop
            .into(desktop.events)
            .insert(
              EventsCompanion.insert(
                id: id,
                title: 'Daily event',
                startTime: start,
                floatingStart: Value(FloatingTime.capture(start)),
                recurrenceRule: const Value('daily'),
                recurrenceEnd: Value(until),
                floatingRecurrenceEnd: Value(FloatingTime.capture(until)),
              ),
            );
        final baseline = (await _pending(desktop, id)).last;
        await SyncChangeApplier(phone).apply([baseline]);
        await SyncChangeApplier(legacy).apply([legacyWire(baseline)]);
        final moved = start.add(Duration(minutes: 1 + random.nextInt(120)));
        final newEnd = until.add(Duration(days: 1 + random.nextInt(20)));
        final legacyMovesStart = random.nextBool();
        final minutes = random.nextInt(120);
        final exceptions = jsonEncode(['2027-01-${10 + random.nextInt(10)}']);
        Future<void> edit(AppDatabase db, EventsCompanion change) => (db.update(
          db.events,
        )..where((row) => row.id.equals(id))).write(change);
        await edit(
          phone,
          EventsCompanion(
            startTime: legacyMovesStart ? const Value.absent() : Value(moved),
            floatingStart: legacyMovesStart
                ? const Value.absent()
                : Value(FloatingTime.capture(moved)),
            endTime: Value(moved.add(const Duration(hours: 1))),
            recurrenceEnd: legacyMovesStart
                ? Value(newEnd)
                : const Value.absent(),
            floatingRecurrenceEnd: legacyMovesStart
                ? Value(FloatingTime.capture(newEnd))
                : const Value.absent(),
          ),
        );
        await edit(
          legacy,
          legacyMovesStart
              ? EventsCompanion(startTime: Value(moved))
              : EventsCompanion(recurrenceEnd: Value(newEnd)),
        );
        await edit(
          desktop,
          EventsCompanion(
            recurrenceExceptions: Value(exceptions),
            reminderMinutes: Value(minutes),
          ),
        );
        if (seed % 25 == 0) {
          await legacy.close();
          legacy = AppDatabase.forTesting(NativeDatabase(file));
        }
        final oldEdit = legacyWire((await _pending(legacy, id)).last);
        final phoneEdit = (await _pending(phone, id)).last;
        final desktopEdit = (await _pending(desktop, id)).last;
        final relay = [oldEdit, phoneEdit, if (random.nextBool()) oldEdit]
          ..shuffle(random);
        await SyncChangeApplier(desktop).apply(relay);
        final delivery = [desktopEdit, oldEdit, phoneEdit, phoneEdit]
          ..shuffle(random);
        final delivered = seed % 25 == 0
            ? [
                (await SyncChangeApplier.readFullState(
                  desktop,
                )).singleWhere((change) => change['entityId'] == id),
              ]
            : delivery;
        await SyncChangeApplier(phone).apply(delivered);
        await SyncChangeApplier(
          legacy,
        ).apply(delivered.map(legacyWire).toList());
        for (final peer in [desktop, phone, legacy]) {
          final row = await (peer.select(
            peer.events,
          )..where((row) => row.id.equals(id))).getSingle();
          expect(row.startTime, moved, reason: reason);
          expect(
            row.floatingStart,
            identical(peer, legacy) || legacyMovesStart
                ? isNull
                : FloatingTime.capture(moved),
            reason: reason,
          );
          expect(
            row.endTime,
            moved.add(const Duration(hours: 1)),
            reason: reason,
          );
          expect(row.recurrenceEnd, newEnd, reason: reason);
          expect(
            row.floatingRecurrenceEnd,
            identical(peer, legacy) || !legacyMovesStart
                ? isNull
                : FloatingTime.capture(newEnd),
            reason: reason,
          );
          expect(row.reminderMinutes, minutes, reason: reason);
          expect(row.recurrenceExceptions, exceptions, reason: reason);
        }
        if (random.nextBool()) {
          await (desktop.delete(
            desktop.events,
          )..where((row) => row.id.equals(id))).go();
          final tombstone = (await _pending(desktop, id)).last;
          for (final replica in [desktop, phone, legacy]) {
            await SyncChangeApplier(replica).apply([tombstone, ...delivery]);
            expect(
              await (replica.select(
                replica.events,
              )..where((row) => row.id.equals(id))).getSingleOrNull(),
              isNull,
              reason: reason,
            );
          }
        }
      }
      for (final db in [desktop, phone, legacy]) {
        expect(
          await db.customSelect('PRAGMA foreign_key_check').get(),
          isEmpty,
        );
      }
    },
    timeout: const Timeout(Duration(minutes: 20)),
  );

  test(
    'three replicas converge after offline completion, relay and restart',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'locus-sync-restart-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final desktop = await _db('desktop');
      final first = await _db('phone-a');
      final file = File(
        '${directory.path}${Platform.pathSeparator}phone-b.sqlite',
      );
      var second = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(() async {
        await desktop.close();
        await first.close();
        await second.close();
      });
      await second.setSetting(AppDatabase.syncDeviceIdSettingKey, 'phone-b');
      final tasks = TaskRepository(desktop, UndoService());
      final id = await tasks.add(
        title: 'Recurring parent',
        dueDate: DateTime(2027, 1, 18),
        recurrenceRule: 'daily',
      );
      final child = await tasks.add(title: 'Child', parentId: id);
      final baseline = await SyncChangeApplier.readFullState(desktop);
      await SyncChangeApplier(first).apply(baseline);
      await SyncChangeApplier(second).apply(baseline);

      // Each phone completes the same slot while offline. Phone B dies after
      // committing its outbox but before it gets a transport acknowledgment.
      await TaskRepository(first, UndoService()).toggle(id, true);
      await TaskRepository(second, UndoService()).toggle(id, true);
      await second.close();
      second = AppDatabase.forTesting(NativeDatabase(file));
      final messages = [
        ...await SyncChangeApplier.readFullState(first),
        ...await SyncChangeApplier.readFullState(second),
      ];
      await SyncChangeApplier(desktop).apply(messages);
      final relayed = await SyncChangeApplier.readFullState(desktop);
      for (final replica in [first, second]) {
        await SyncChangeApplier(replica).apply([...relayed, ...messages]);
      }
      final expected = (await desktop.getTodoItem(id))!.dueDateKey;
      for (final replica in [desktop, first, second]) {
        expect((await replica.todoCompletionsFor(id)), hasLength(1));
        expect((await replica.getTodoItem(id))!.dueDateKey, expected);
        expect((await replica.getTodoItem(child))!.parentId, id);
      }

      await (desktop.delete(
        desktop.todoItems,
      )..where((row) => row.id.equals(id))).go();
      final tombstone = (await _pending(desktop, id)).last;
      for (final replica in [desktop, first, second]) {
        await SyncChangeApplier(
          replica,
        ).apply([tombstone, ...messages, tombstone]);
        expect(await replica.getTodoItem(id), isNull);
        expect(await replica.getTodoItem(child), isNull);
        expect(
          await replica.customSelect('PRAGMA foreign_key_check').get(),
          isEmpty,
        );
      }
    },
  );
  scheduleMergeTests();
  test(
    'an equal-clock winner remains replayable after its reply is lost',
    () async {
      final db = await _db('device-a');
      addTearDown(db.close);
      final apply = SyncChangeApplier(db);
      Map<String, dynamic> wire(String device) => {
        'entityType': 'todo',
        'entityId': 't1',
        'operation': 'upsert',
        'deviceId': device,
        'payload': {
          'id': 't1',
          'title': device,
          'completed': 0,
          'created_at': 100,
          'updated_at': 1000,
          'hlc_counter': 1,
          'fv': {
            'title': [1000, 1, device],
          },
        },
      };
      await apply.apply([wire('device-a')]);
      final winner = wire('device-z');
      expect((await apply.apply([winner])).receipts.single.outcome, 'applied');
      expect((await apply.apply([winner])).receipts.single.outcome, 'replay');
      // Simulate an affected database created before the row-writer fix.
      await db.customStatement(
        "UPDATE sync_row_versions SET device_id='device-a' WHERE entity_type='todo' AND entity_id='t1'",
      );
      expect((await apply.apply([winner])).receipts.single.outcome, 'replay');
      expect((await db.getTodoItem('t1'))!.title, 'device-z');
    },
  );

  test('different fields edited on two devices both survive', () async {
    final a = await _db('device-a');
    final b = await _db('device-b');
    addTearDown(a.close);
    addTearDown(b.close);

    // Both edits must descend from the same field versions. Two independent
    // inserts can share a clock tick with the edit and win a writer-ID tie.
    await a
        .into(a.todoItems)
        .insert(
          TodoItemsCompanion.insert(
            id: 't1',
            title: 'Original',
            createdAt: DateTime.utc(2026, 11, 19),
            dueDate: Value(DateTime.utc(2026, 11, 20)),
          ),
        );
    await _apply(b, await _lastPayload(a));
    expect((await b.getTodoItem('t1'))!.title, 'Original');
    await a.customStatement('DELETE FROM sync_outbox');

    await (a.update(a.todoItems)..where((t) => t.id.equals('t1'))).write(
      const TodoItemsCompanion(title: Value('Title from A')),
    );
    final fromA = await _lastPayload(a);

    await (b.update(b.todoItems)..where((t) => t.id.equals('t1'))).write(
      TodoItemsCompanion(dueDate: Value(DateTime.utc(2026, 12, 1))),
    );
    final fromB = await _lastPayload(b);

    final payloadA = fromA['payload'] as Map<String, dynamic>;
    expect(payloadA['fv'], isA<Map>());
    expect((payloadA['fv'] as Map).containsKey('title'), isTrue);

    await _apply(b, fromA);
    await _apply(a, fromB);

    final rowA = await (a.select(
      a.todoItems,
    )..where((t) => t.id.equals('t1'))).getSingle();
    final rowB = await (b.select(
      b.todoItems,
    )..where((t) => t.id.equals('t1'))).getSingle();
    expect(rowA.title, 'Title from A');
    expect(rowB.title, 'Title from A');
    expect(rowA.dueDate?.toUtc(), DateTime.utc(2026, 12, 1));
    expect(rowB.dueDate?.toUtc(), DateTime.utc(2026, 12, 1));
  });

  test('a far-future incoming version is clamped', () async {
    final db = await _db('device-a');
    addTearDown(db.close);
    await db
        .into(db.todoItems)
        .insert(
          TodoItemsCompanion.insert(
            id: 't1',
            title: 'Original',
            createdAt: DateTime.utc(2026, 11, 19),
          ),
        );
    await db.customStatement('DELETE FROM sync_outbox');

    final now = DateTime.now().millisecondsSinceEpoch;
    await SyncChangeApplier(db).apply([
      {
        'entityType': 'todo',
        'entityId': 't1',
        'operation': 'upsert',
        'payload': <String, dynamic>{
          'id': 't1',
          'title': 'From 2030',
          'notes': null,
          'notes_format': 'plain',
          'completed': 0,
          'created_at': DateTime.utc(2026, 11, 19).millisecondsSinceEpoch,
          'start_date': null,
          'due_date': null,
          'priority': 0,
          'tags': '[]',
          'recurrence_rule': null,
          'parent_id': null,
          'project_id': null,
          'reminder_at': null,
          'estimated_minutes': null,
          'is_important': 0,
          'urgency_override': null,
          'updated_at': DateTime.utc(2030, 1, 1).millisecondsSinceEpoch,
          'hlc_counter': 0,
        },
        'deviceId': 'future',
      },
    ]);

    final version = await db
        .customSelect(
          'SELECT updated_at FROM sync_row_versions '
          "WHERE entity_type = 'todo' AND entity_id = 't1'",
        )
        .getSingle();
    expect(
      version.read<int>('updated_at'),
      lessThanOrEqualTo(now + 11 * 60 * 1000),
    );
  });
}
