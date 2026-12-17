import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/db/app_database.dart';

import 'package:drift_dev/api/migrations_native.dart';

import 'generated_migrations/schema.dart';

void main() {
  final verifier = SchemaVerifier(GeneratedHelper());

  Future<void> upgradePair(int from, int to) async {
    final schema = await verifier.schemaAt(from);
    schema.rawDatabase.execute('''
      CREATE TABLE IF NOT EXISTS sync_row_versions (
        entity_type TEXT NOT NULL, entity_id TEXT NOT NULL,
        updated_at INTEGER NOT NULL, device_id TEXT,
        deleted INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (entity_type, entity_id)
      ) WITHOUT ROWID;
    ''');
    final db = AppDatabase.forTesting(
      schema.newConnection(),
      schemaVersion: to,
    );
    await verifier.migrateAndValidate(db, to);
    await db.close();
  }

  test('every released starting version upgrades to current', () async {
    for (final from in const [
      9,
      10,
      11,
      12,
      13,
      14,
      15,
      16,
      17,
      18,
      19,
      20,
      21,
      24,
      28,
      31,
      32,
    ]) {
      await upgradePair(from, AppDatabase.currentSchemaVersion);
    }
  });

  test('schema 31 reminders retain their original times when upgraded', () async {
    final schema = await verifier.schemaAt(31);
    schema.rawDatabase.execute(
      "INSERT INTO events (id, title, start_time) VALUES ('legacy', 'Legacy', 1800795600)",
    );
    final db = AppDatabase.forTesting(schema.newConnection());
    addTearDown(db.close);
    await verifier.migrateAndValidate(db, AppDatabase.currentSchemaVersion);
    final event = await db.select(db.events).getSingle();
    expect(event.startTime.millisecondsSinceEpoch, 1800795600000);
    expect(event.floatingStart, isNull);
  });

  test('schema 12 and 13 upgrade to the current version', () async {
    for (final version in const [12, 13]) {
      final connection = await verifier.startAt(version);
      final db = AppDatabase.forTesting(connection);
      await verifier.migrateAndValidate(db, AppDatabase.currentSchemaVersion);
      await db.close();
    }
  });

  test('a populated schema-9 database upgrades to the current version', () async {
    final schema = await verifier.schemaAt(9);
    final raw = schema.rawDatabase;
    // Non-Drift state that exists in a real schema-9 file. The dump cannot
    // describe it, but migrations 10+ rebuild triggers against it.
    raw.execute('''
      CREATE TABLE sync_row_versions (
        entity_type TEXT NOT NULL, entity_id TEXT NOT NULL,
        updated_at INTEGER NOT NULL, device_id TEXT,
        deleted INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (entity_type, entity_id)
      ) WITHOUT ROWID;
    ''');
    raw.execute(
      "INSERT INTO sync_row_versions "
      "(entity_type, entity_id, updated_at, device_id, deleted) "
      "VALUES ('todo', 'todo-1', 1234, 'old-device', 0)",
    );
    raw.execute(
      "INSERT INTO app_settings (key, value) VALUES ('sync.epoch', 'old-epoch')",
    );

    const seconds = 1760000000;
    raw.execute(
      "INSERT INTO projects (id, name, created_at) VALUES ('p1', 'Project', $seconds)",
    );
    raw.execute(
      "INSERT INTO tasks (id, project_id, title) VALUES ('t1', 'p1', 'Task')",
    );
    raw.execute(
      "INSERT INTO events (id, title, start_time) VALUES ('e1', 'Event', $seconds)",
    );
    raw.execute(
      "INSERT INTO todo_items (id, title, created_at) VALUES ('todo-1', 'Todo', $seconds)",
    );
    raw.execute(
      "INSERT INTO diary_entries (id, date, mood, content) "
      "VALUES ('d1', $seconds, 4, 'Diary')",
    );
    raw.execute(
      "INSERT INTO habits (id, name, created_at) VALUES ('h1', 'Habit', $seconds)",
    );
    raw.execute(
      "INSERT INTO habit_logs (id, habit_id, date) VALUES ('l1', 'h1', $seconds)",
    );

    final db = AppDatabase.forTesting(schema.newConnection());
    await verifier.migrateAndValidate(db, AppDatabase.currentSchemaVersion);

    expect((await db.select(db.projects).getSingle()).name, 'Project');
    expect((await db.select(db.tasks).getSingle()).title, 'Task');
    expect((await db.select(db.events).getSingle()).title, 'Event');
    expect((await db.select(db.todoItems).getSingle()).title, 'Todo');
    final migratedTodo = await db.select(db.todoItems).getSingle();
    expect(migratedTodo.priority, 0);
    expect(migratedTodo.tags, '[]');
    expect((await db.select(db.diaryEntries).getSingle()).content, 'Diary');
    expect((await db.select(db.habits).getSingle()).name, 'Habit');
    expect((await db.select(db.habitLogs).getSingle()).habitId, 'h1');
    expect(await db.getSetting('sync.epoch'), isNot('old-epoch'));

    // The version row written before the upgrade is untouched by migration.
    final versionRow = await db
        .customSelect(
          "SELECT updated_at FROM sync_row_versions "
          "WHERE entity_type = 'todo' AND entity_id = 'todo-1'",
        )
        .getSingle();
    expect(versionRow.read<int>('updated_at'), 1234);

    final version = await db.customSelect('PRAGMA user_version').getSingle();
    expect(version.read<int>('user_version'), AppDatabase.currentSchemaVersion);

    final triggerRows = await db
        .customSelect("SELECT name FROM sqlite_master WHERE type = 'trigger'")
        .get();
    final triggers = triggerRows.map((row) => row.read<String>('name')).toSet();
    expect(
      triggers,
      containsAll([
        'sync_outbox_events_insert',
        'sync_outbox_todo_items_update',
        'sync_outbox_daily_plans_insert',
        'sync_outbox_daily_plan_items_insert',
        'sync_outbox_todo_completions_insert',
      ]),
    );

    await db.customStatement(
      "UPDATE todo_items SET title = 'Updated' WHERE id = 'todo-1'",
    );
    final payloadRows = await db
        .customSelect(
          "SELECT payload FROM sync_outbox WHERE entity_type = 'todo' "
          "ORDER BY id DESC LIMIT 1",
        )
        .get();
    expect(payloadRows, isNotEmpty);
    final payload = payloadRows.first.read<String>('payload');
    expect(payload, contains('"priority"'));
    expect(payload, contains('"tags"'));
    expect(payload, contains('"notes"'));

    // A plan item edit carries business time and sync version separately.
    await db.customStatement(
      "INSERT INTO daily_plans (id, day_key, created_at, updated_at) "
      "VALUES ('plan-1', '2026-05-20', $seconds, $seconds)",
    );
    final planPayload =
        (await db
                .customSelect(
                  "SELECT payload FROM sync_outbox WHERE entity_type = 'daily_plan' "
                  'ORDER BY id DESC LIMIT 1',
                )
                .get())
            .first
            .read<String>('payload');
    expect(planPayload, contains('"updated_at":$seconds'));
    expect(planPayload, contains('"sync_updated_at"'));

    expect(
      await db
          .customSelect('PRAGMA integrity_check')
          .getSingle()
          .then((row) => row.data.values.first),
      'ok',
    );
    expect(await db.customSelect('PRAGMA foreign_key_check').get(), isEmpty);

    // The CHECK constraints reject rows that are not a single task reference.
    await expectLater(
      db.customStatement(
        "INSERT INTO daily_plan_items "
        "(id, plan_id, todo_item_id, project_task_id, created_at, updated_at) "
        "VALUES ('bad', 'plan-1', NULL, NULL, $seconds, $seconds)",
      ),
      throwsA(anything),
    );
    await expectLater(
      db.customStatement(
        "INSERT INTO daily_plan_items "
        "(id, plan_id, todo_item_id, planned_minutes, created_at, updated_at) "
        "VALUES ('bad-2', 'plan-1', 'todo-1', 0, $seconds, $seconds)",
      ),
      throwsA(anything),
    );
    await db.customStatement(
      "INSERT INTO daily_plan_items "
      "(id, plan_id, todo_item_id, created_at, updated_at) "
      "VALUES ('item-1', 'plan-1', 'todo-1', $seconds, $seconds)",
    );
    await expectLater(
      db.customStatement(
        "INSERT INTO daily_plan_items "
        "(id, plan_id, todo_item_id, created_at, updated_at) "
        "VALUES ('item-dup', 'plan-1', 'todo-1', $seconds, $seconds)",
      ),
      throwsA(anything),
    );

    // Foreign keys still behave after the upgrade.
    final parentId = await db.addTodoItem('Upgrade parent', null);
    final childId = await db.addTodoItem(
      'Upgrade child',
      null,
      parentId: parentId,
    );
    await db.deleteTodoItem(parentId);
    expect(await db.getTodoItem(childId), isNull);

    await db
        .into(db.projects)
        .insert(
          ProjectsCompanion.insert(
            id: 'p2',
            name: 'Linked project',
            createdAt: DateTime(2026, 5, 20),
          ),
        );
    final linkedId = await db.addTodoItem('Linked task', null, projectId: 'p2');
    await (db.delete(db.projects)..where((t) => t.id.equals('p2'))).go();
    expect((await db.getTodoItem(linkedId))?.projectId, isNull);

    await db.close();
  });

  test('a populated schema-28 database upgrades to 30 and keeps history', () async {
    final schema = await verifier.schemaAt(28);
    final raw = schema.rawDatabase;
    raw.execute(
      'INSERT INTO todo_items '
      '(id, title, completed, created_at, notes_format, priority, tags, '
      'is_important, estimated_minutes, urgency_override) '
      "VALUES ('t1', 'Existing', 0, 1760000000, 'plain', 0, '[]', 0, NULL, NULL)",
    );
    raw.execute(
      'INSERT INTO todo_completions (id, todo_id, occurrence_due, completed_at) '
      "VALUES ('c1', 't1', NULL, 1760000000)",
    );
    final db = AppDatabase.forTesting(
      schema.newConnection(),
      schemaVersion: 30,
    );
    await verifier.migrateAndValidate(db, 30);
    final columns = await db
        .customSelect("PRAGMA table_info('todo_completions')")
        .get();
    final names = columns.map((row) => row.read<String>('name')).toSet();
    expect(names, contains('occurrence_key'));
    expect(names, contains('slot_kind'));
    expect(names, contains('slot_date'));
    expect(names, contains('slot_generation'));
    final completion = await db.select(db.todoCompletions).getSingle();
    expect(completion.id, 'c1');
    expect(completion.occurrenceKey, isNull);
    expect(completion.slotKind, 'legacy_instant');
    final tables = await db
        .customSelect("SELECT name FROM sqlite_master WHERE type = 'table'")
        .get();
    final tableNames = {for (final row in tables) row.read<String>('name')};
    expect(tableNames, contains('snapshot_session'));
    expect(tableNames, contains('sync_change_receipts'));
    expect(tableNames, contains('share_intake_files'));
    expect(tableNames, contains('snapshot_recovery_map'));
    expect(tableNames, contains('todo_completion_aliases'));
    await db.close();
  });

  test('a schema-29 capture and receipt upgrade without losing evidence', () async {
    final schema = await verifier.schemaAt(29);
    final db = AppDatabase.forTesting(
      schema.newConnection(),
      schemaVersion: 30,
    );
    await verifier.migrateAndValidate(db, 30);

    // The raw sync stores are created by the migration, not the Drift dump.
    // Insert rows shaped like schema 29 and verify the new columns default
    // without rewriting the existing identity or evidence.
    await db.customStatement(
      'INSERT INTO todo_items '
      '(id, title, completed, created_at, notes_format, priority, tags, '
      'is_important, estimated_minutes, urgency_override, due_date) '
      "VALUES ('t29', 'Legacy', 0, 1760000000, 'plain', 0, '[]', 0, NULL, NULL, 1760000000)",
    );
    await db.customStatement(
      'INSERT INTO snapshot_session '
      '(snapshot_id, peer_id, epoch, phase, created_at, updated_at) '
      "VALUES ('s29', 'desktop', 'e1', 'upload', 1, 1)",
    );
    await db.customStatement(
      'INSERT INTO snapshot_item '
      '(snapshot_id, change_id, ordinal, payload_json, disposition, '
      'entity_type, entity_id, updated_at) '
      "VALUES ('s29', 'c1', 0, '{}', 'review', 'todo', 't29', 1)",
    );
    await db.customStatement(
      'INSERT INTO sync_change_receipts '
      '(peer_id, epoch, direction, change_id, payload_sha256, operation, '
      'outcome, first_seen_ms, last_seen_ms) '
      "VALUES ('desktop', 'e1', 'push', 'c1', 'abc', 'upsert', 'applied', 1, 1)",
    );

    final todo = await db.getTodoItem('t29');
    expect(todo, isNotNull);
    expect(todo!.dueKind, 'legacy_instant');
    expect(todo.dueDateKey, isNull);
    final session = await db
        .customSelect(
          "SELECT phase, capture_complete, committed_item_count "
          "FROM snapshot_session WHERE snapshot_id = 's29'",
        )
        .getSingle();
    expect(session.read<String>('phase'), 'upload');
    expect(session.read<int>('capture_complete'), 0);
    final item = await db
        .customSelect(
          "SELECT disposition, reviewed_revision FROM snapshot_item "
          "WHERE snapshot_id = 's29'",
        )
        .getSingle();
    expect(item.read<String>('disposition'), 'review');
    final receipt = await db
        .customSelect(
          "SELECT entity_type, capability_version FROM sync_change_receipts "
          "WHERE change_id = 'c1'",
        )
        .getSingle();
    expect(receipt.readNullable<String>('entity_type'), isNull);
    expect(receipt.readNullable<int>('capability_version'), isNull);
    await db.close();
  });

  test(
    'schema 30 gains scoped recovery, repair scheduling and features',
    () async {
      final schema = await verifier.schemaAt(30);
      final db = AppDatabase.forTesting(
        schema.newConnection(),
        schemaVersion: 31,
      );
      await verifier.migrateAndValidate(db, 31);

      Future<Set<String>> columnsOf(String table) async {
        final rows = await db.customSelect("PRAGMA table_info('$table')").get();
        return {for (final row in rows) row.read<String>('name')};
      }

      expect(
        await columnsOf('snapshot_session'),
        containsAll(['bootstrap_reason', 'prior_epoch']),
      );
      expect(
        await columnsOf('snapshot_item'),
        containsAll(['reviewed_counter', 'reviewed_writer']),
      );
      expect(
        await columnsOf('sync_rejected_changes'),
        containsAll(['next_attempt_ms', 'replacement_change_id']),
      );
      expect(
        await columnsOf('sync_peer_exchange'),
        containsAll(['features_json', 'features_checked_ms']),
      );
      final indexes = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type = 'index' "
            "AND name = 'idx_src_eligible'",
          )
          .get();
      expect(indexes, hasLength(1));

      await db.customStatement(
        'INSERT INTO snapshot_session '
        '(snapshot_id, peer_id, epoch, phase, created_at, updated_at, '
        'bootstrap_reason, prior_epoch) '
        "VALUES ('s31', 'desktop', 'e31', 'upload', 1, 1, "
        "'pruned_history', 'e30')",
      );
      final session = await db
          .customSelect(
            "SELECT bootstrap_reason, prior_epoch FROM snapshot_session "
            "WHERE snapshot_id = 's31'",
          )
          .getSingle();
      expect(session.read<String>('bootstrap_reason'), 'pruned_history');
      expect(session.read<String>('prior_epoch'), 'e30');
      await db.close();
    },
  );
}
