import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/services/snapshot_reconciliation_service.dart';
import 'package:locus_planner/core/services/sync_change_applier.dart';

void main() {
  late AppDatabase db;
  late SnapshotReconciliationService service;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    service = SnapshotReconciliationService(db);
  });
  tearDown(() => db.close());

  Future<void> reviewItem({
    required String changeId,
    required String type,
    required String id,
    required String payloadJson,
    String sessionId = 's1',
    String peerId = 'desktop',
    String epoch = 'e1',
  }) async {
    await db.customStatement(
      'INSERT OR IGNORE INTO snapshot_session '
      '(snapshot_id, peer_id, epoch, phase, created_at, updated_at) '
      'VALUES (?, ?, ?, ?, 1, 1)',
      [sessionId, peerId, epoch, 'upload'],
    );
    await db.customStatement(
      'INSERT INTO snapshot_item '
      '(snapshot_id, change_id, ordinal, payload_json, disposition, reason, '
      'updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)',
      [
        sessionId,
        changeId,
        int.tryParse(changeId.replaceAll(RegExp('[^0-9]'), '')) ??
            changeId.hashCode.abs() % 100000,
        payloadJson,
        'review',
        'phone_only_after_reset',
        1,
      ],
    );
  }

  test('recovering a row allocates a fresh id and keeps references', () async {
    await db
        .into(db.projects)
        .insert(
          ProjectsCompanion.insert(
            id: 'p1',
            name: 'Project',
            createdAt: DateTime(2026, 1, 1),
          ),
        );
    await db.addTodoItem('Old task', null, id: 't1', projectId: 'p1');
    await reviewItem(
      changeId: 'phone/1',
      type: 'todo',
      id: 't1',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 't1',
        'operation': 'upsert',
        'payload': {
          'id': 't1',
          'title': 'Old task',
          'project_id': 'p1',
          'parent_id': null,
        },
      }),
    );
    expect(await service.reviewCount(), 1);

    final result = await service.resolve({'phone/1': 'recover'});
    expect(result.recovered, 1);
    expect(result.remaining, 0);
    final rows = await db.select(db.todoItems).get();
    expect(rows, hasLength(1));
    expect(rows.single.id, isNot('t1'));
    expect(rows.single.projectId, 'p1');
    final item = await db
        .customSelect(
          "SELECT * FROM snapshot_item WHERE disposition = 'approved_upload'",
        )
        .getSingle();
    final payload = jsonDecode(item.read<String>('payload_json'));
    expect(payload['entityId'], rows.single.id);
    expect(payload['payload']['id'], rows.single.id);

    final outbox = await db
        .customSelect(
          "SELECT entity_id, payload FROM sync_outbox WHERE entity_type = 'todo'",
        )
        .getSingle();
    expect(outbox.read<String>('entity_id'), rows.single.id);
    final outboxPayload = jsonDecode(outbox.read<String>('payload'));
    expect(outboxPayload['id'], rows.single.id);
    expect(outboxPayload['project_id'], 'p1');
  });

  test('recovering a parent includes referenced children', () async {
    await db.addTodoItem('Parent', null, id: 'parent');
    await db.addTodoItem('Child', null, id: 'child', parentId: 'parent');
    await reviewItem(
      changeId: 'phone/1',
      type: 'todo',
      id: 'parent',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 'parent',
        'operation': 'upsert',
        'payload': {'id': 'parent', 'title': 'Parent', 'parent_id': null},
      }),
    );
    await reviewItem(
      changeId: 'phone/2',
      type: 'todo',
      id: 'child',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 'child',
        'operation': 'upsert',
        'payload': {'id': 'child', 'title': 'Child', 'parent_id': 'parent'},
      }),
    );

    final result = await service.resolve({'phone/1': 'recover'});
    expect(result.recovered, 2);
    final rows = await db.select(db.todoItems).get();
    final parent = rows.singleWhere((row) => row.title == 'Parent');
    final child = rows.singleWhere((row) => row.title == 'Child');
    expect(parent.id, isNot('parent'));
    expect(child.id, isNot('child'));
    expect(child.parentId, parent.id);
  });

  test('keeping the desktop deletion removes the phone-only row', () async {
    await db.addTodoItem('Delete me', null, id: 't1');
    await reviewItem(
      changeId: 'phone/1',
      type: 'todo',
      id: 't1',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 't1',
        'operation': 'upsert',
        'payload': {'id': 't1', 'title': 'Delete me'},
      }),
    );
    final result = await service.resolve({'phone/1': 'keep'});
    expect(result.kept, 1);
    expect(await db.getTodoItem('t1'), isNull);
    expect(await service.reviewCount(), 0);
    final outbox = await db
        .customSelect(
          "SELECT COUNT(*) AS n FROM sync_outbox "
          "WHERE entity_type = 'todo' AND entity_id = 't1'",
        )
        .getSingle();
    expect(outbox.read<int>('n'), 0);
  });

  test('keeping a parent also keeps its undecided children', () async {
    await db.addTodoItem('Parent', null, id: 'parent');
    await db.addTodoItem('Child', null, id: 'child', parentId: 'parent');
    await reviewItem(
      changeId: 'phone/1',
      type: 'todo',
      id: 'parent',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 'parent',
        'operation': 'upsert',
        'payload': {'id': 'parent', 'title': 'Parent', 'parent_id': null},
      }),
    );
    await reviewItem(
      changeId: 'phone/2',
      type: 'todo',
      id: 'child',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 'child',
        'operation': 'upsert',
        'payload': {'id': 'child', 'title': 'Child', 'parent_id': 'parent'},
      }),
    );

    final result = await service.resolve({'phone/1': 'keep'});
    expect(result.kept, 2);
    expect(result.recovered, 0);
    expect(result.remaining, 0);
    expect(await db.select(db.todoItems).get(), isEmpty);
  });

  test('a recovered child survives a kept parent by detaching', () async {
    await db.addTodoItem('Parent', null, id: 'parent');
    await db.addTodoItem('Child', null, id: 'child', parentId: 'parent');
    await reviewItem(
      changeId: 'phone/1',
      type: 'todo',
      id: 'parent',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 'parent',
        'operation': 'upsert',
        'payload': {'id': 'parent', 'title': 'Parent', 'parent_id': null},
      }),
    );
    await reviewItem(
      changeId: 'phone/2',
      type: 'todo',
      id: 'child',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 'child',
        'operation': 'upsert',
        'payload': {'id': 'child', 'title': 'Child', 'parent_id': 'parent'},
      }),
    );

    final result = await service.resolve({
      'phone/1': 'keep',
      'phone/2': 'recover',
    });
    expect(result.kept, 1);
    expect(result.recovered, 1);
    final rows = await db.select(db.todoItems).get();
    expect(rows, hasLength(1));
    expect(rows.single.title, 'Child');
    expect(rows.single.id, isNot('child'));
    expect(rows.single.parentId, isNull);
    final item = await db
        .customSelect(
          "SELECT * FROM snapshot_item WHERE disposition = 'approved_upload'",
        )
        .getSingle();
    final payload = jsonDecode(item.read<String>('payload_json'));
    expect(payload['payload']['parent_id'], isNull);
  });

  test('a completion cannot recover without its deleted todo', () async {
    await db.addTodoItem('Todo', null, id: 'todo1');
    await db.addTodoCompletion(todoId: 'todo1', id: 'c1');
    await reviewItem(
      changeId: 'phone/1',
      type: 'todo',
      id: 'todo1',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 'todo1',
        'operation': 'upsert',
        'payload': {'id': 'todo1', 'title': 'Todo'},
      }),
    );
    await reviewItem(
      changeId: 'phone/2',
      type: 'todo_completion',
      id: 'c1',
      payloadJson: jsonEncode({
        'entityType': 'todo_completion',
        'entityId': 'c1',
        'operation': 'upsert',
        'payload': {'id': 'c1', 'todo_id': 'todo1'},
      }),
    );

    await expectLater(
      service.resolve({'phone/1': 'keep', 'phone/2': 'recover'}),
      throwsA(isA<SnapshotRecoveryRequiresOwnerException>()),
    );
    expect(await db.select(db.todoItems).get(), hasLength(1));
    expect(await db.select(db.todoCompletions).get(), hasLength(1));
    expect(await service.reviewCount(), 2);
  });

  test(
    'recovering a project remaps local history and focus sessions',
    () async {
      await db
          .into(db.projects)
          .insert(
            ProjectsCompanion.insert(
              id: 'p1',
              name: 'Project',
              createdAt: DateTime(2026, 1, 1),
            ),
          );
      await db
          .into(db.progressLogs)
          .insert(
            ProgressLogsCompanion.insert(
              id: 'pl1',
              projectId: 'p1',
              value: 40,
              timestamp: DateTime(2026, 1, 2),
            ),
          );
      await db
          .into(db.focusSessions)
          .insert(
            FocusSessionsCompanion.insert(
              id: 'f1',
              projectId: const Value('p1'),
              startTime: DateTime(2026, 1, 3),
              durationMinutes: 25,
            ),
          );
      await reviewItem(
        changeId: 'phone/1',
        type: 'project',
        id: 'p1',
        payloadJson: jsonEncode({
          'entityType': 'project',
          'entityId': 'p1',
          'operation': 'upsert',
          'payload': {'id': 'p1', 'name': 'Project'},
        }),
      );

      final result = await service.resolve({'phone/1': 'recover'});
      expect(result.recovered, 1);
      final project = await db.select(db.projects).getSingle();
      expect(project.id, isNot('p1'));
      expect(
        (await db.select(db.progressLogs).getSingle()).projectId,
        project.id,
      );
      expect(
        (await db.select(db.focusSessions).getSingle()).projectId,
        project.id,
      );
    },
  );

  test('typed recovery does not move an unrelated same-id reference', () async {
    await db.addTodoItem('Shared', null, id: 'shared');
    await db
        .into(db.projects)
        .insert(
          ProjectsCompanion.insert(
            id: 'p2',
            name: 'Project',
            createdAt: DateTime(2026, 1, 1),
          ),
        );
    await db
        .into(db.tasks)
        .insert(
          TasksCompanion.insert(
            id: 'shared',
            projectId: 'p2',
            title: 'Project task',
          ),
        );
    await db
        .into(db.tasks)
        .insert(
          TasksCompanion.insert(
            id: 'shared2',
            projectId: 'p2',
            title: 'Project task 2',
          ),
        );
    await db
        .into(db.taskDependencies)
        .insert(
          TaskDependenciesCompanion.insert(
            id: 'dep1',
            predecessorTaskId: 'shared',
            successorTaskId: 'shared2',
            createdAt: DateTime(2026, 1, 1),
            updatedAt: DateTime(2026, 1, 1),
          ),
        );
    await db.addTodoCompletion(todoId: 'shared', id: 'c1');
    await reviewItem(
      changeId: 'phone/1',
      type: 'todo',
      id: 'shared',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 'shared',
        'operation': 'upsert',
        'payload': {'id': 'shared', 'title': 'Shared'},
      }),
    );

    await service.resolve({'phone/1': 'recover'});
    final todo = await db.select(db.todoItems).getSingle();
    expect(todo.id, isNot('shared'));
    expect((await db.select(db.todoCompletions).getSingle()).todoId, todo.id);
    final dependency = await db.select(db.taskDependencies).getSingle();
    expect(dependency.predecessorTaskId, 'shared');
    expect(dependency.successorTaskId, 'shared2');
  });

  test('an attachment with no surviving owner asks for a new owner', () async {
    await db.addTodoItem('Parent', null, id: 'parent');
    await db
        .into(db.attachments)
        .insert(
          AttachmentsCompanion.insert(
            id: 'a1',
            todoId: const Value('parent'),
            kind: 'file',
            displayName: 'note.txt',
            mimeType: 'text/plain',
            sizeBytes: 4,
            sha256: 'abc',
            createdAt: DateTime(2026, 1, 1),
            updatedAt: DateTime(2026, 1, 1),
          ),
        );
    await reviewItem(
      changeId: 'phone/1',
      type: 'todo',
      id: 'parent',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 'parent',
        'operation': 'upsert',
        'payload': {'id': 'parent', 'title': 'Parent'},
      }),
    );
    await reviewItem(
      changeId: 'phone/2',
      type: 'attachment',
      id: 'a1',
      payloadJson: jsonEncode({
        'entityType': 'attachment',
        'entityId': 'a1',
        'operation': 'upsert',
        'payload': {'id': 'a1', 'todo_id': 'parent', 'event_id': null},
      }),
    );

    await expectLater(
      service.resolve({'phone/1': 'keep', 'phone/2': 'recover'}),
      throwsA(isA<SnapshotRecoveryRequiresOwnerException>()),
    );
    expect(await db.select(db.todoItems).get(), hasLength(1));
    expect(await db.select(db.attachments).get(), hasLength(1));
    expect(await service.reviewCount(), 2);
  });

  test(
    'R1 recovers a parent and rewrites a child queued after capture',
    () async {
      await db
          .into(db.projects)
          .insert(
            ProjectsCompanion.insert(
              id: 'p1',
              name: 'Project',
              createdAt: DateTime(2026, 1, 1),
            ),
          );
      final childId = await db.addTodoItem(
        'Child',
        null,
        id: 'c1',
        projectId: 'p1',
      );
      await reviewItem(
        changeId: 'phone/1',
        type: 'project',
        id: 'p1',
        payloadJson: jsonEncode({
          'entityType': 'project',
          'entityId': 'p1',
          'operation': 'upsert',
          'payload': {'id': 'p1', 'name': 'Project'},
        }),
      );
      final remote = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(remote.close);
      final receiver = SyncChangeApplier(remote);
      final before = await SyncChangeApplier.readFullState(db);
      await receiver.apply(before);
      expect((await remote.getTodoItem(childId))!.projectId, 'p1');
      final originalFields = before.singleWhere(
        (e) => e['entityId'] == childId,
      )['payload']['fv'];
      final beforeOutbox = await db
          .customSelect('SELECT COALESCE(MAX(id), 0) AS n FROM sync_outbox')
          .getSingle();
      final oldMax = beforeOutbox.read<int>('n');

      await service.resolve(
        {'phone/1': 'recover'},
        scope: const SnapshotReviewScope(
          peerId: 'desktop',
          epoch: 'e1',
          snapshotId: 's1',
        ),
      );

      final project = await db.select(db.projects).getSingle();
      expect(project.id, isNot('p1'));
      final child = await db.getTodoItem(childId);
      expect(child!.projectId, project.id);

      final queued = await db
          .customSelect(
            "SELECT id, payload FROM sync_outbox "
            "WHERE entity_type = 'todo' AND entity_id = ?",
            variables: [Variable.withString(childId)],
          )
          .getSingle();
      expect(queued.read<int>('id'), greaterThan(oldMax));
      final payload = jsonDecode(queued.read<String>('payload'));
      expect(payload['project_id'], project.id);
      expect(
        payload['fv']['project_id'][0],
        greaterThan(originalFields['project_id'][0] as int),
      );
      expect(payload['fv']['title'], originalFields['title']);
      final snapshot = await SyncChangeApplier.readFullState(db);
      final successor = {
        ...snapshot.singleWhere((e) => e['entityId'] == childId),
        'payload': payload,
      };
      for (var pass = 0; pass < 2; pass++) {
        await receiver.apply([
          snapshot.singleWhere((e) => e['entityId'] == project.id),
          successor,
        ]);
        expect((await remote.getTodoItem(childId))!.projectId, project.id);
      }
    },
  );

  test('R2 remaps only the selected peer, epoch and snapshot', () async {
    await db.addTodoItem('Shared', null, id: 't1');
    await reviewItem(
      changeId: 'a-current',
      type: 'todo',
      id: 't1',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 't1',
        'operation': 'upsert',
        'payload': {'id': 't1', 'title': 'Shared'},
      }),
      sessionId: 's-current',
      peerId: 'desktop',
      epoch: 'e-current',
    );
    await reviewItem(
      changeId: 'a-old',
      type: 'todo',
      id: 't1',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 't1',
        'operation': 'upsert',
        'payload': {'id': 't1', 'title': 'Shared'},
      }),
      sessionId: 's-old',
      peerId: 'desktop',
      epoch: 'e-old',
    );
    await reviewItem(
      changeId: 'b-current',
      type: 'todo',
      id: 't1',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 't1',
        'operation': 'upsert',
        'payload': {'id': 't1', 'title': 'Shared'},
      }),
      sessionId: 's-b',
      peerId: 'phone-b',
      epoch: 'e-b',
    );
    Future<void> repair(String peer, String epoch, String direction) =>
        db.customStatement(
          'INSERT INTO sync_rejected_changes '
          '(peer_id, epoch, direction, change_id, entity_type, entity_id, '
          'operation, payload_json, reason_code, attempts, first_seen_ms, '
          'last_seen_ms) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1, 1, 1)',
          [
            peer,
            epoch,
            direction,
            '$peer/$direction/repair',
            'todo',
            't1',
            'upsert',
            jsonEncode({
              'entityType': 'todo',
              'entityId': 't1',
              'operation': 'upsert',
              'payload': {'id': 't1', 'title': 'Shared'},
            }),
            'rejected',
          ],
        );
    await repair('desktop', 'e-old', 'push');
    await repair('phone-b', 'e-b', 'pull');

    await service.resolve(
      {'a-current': 'recover'},
      scope: const SnapshotReviewScope(
        peerId: 'desktop',
        epoch: 'e-current',
        snapshotId: 's-current',
      ),
    );

    final other = await db
        .customSelect(
          "SELECT snapshot_id, disposition FROM snapshot_item "
          "WHERE change_id IN ('a-old', 'b-current') ORDER BY change_id",
        )
        .get();
    expect(other.map((row) => row.read<String>('disposition')), [
      'review',
      'review',
    ]);
    final repairs = await db
        .customSelect(
          'SELECT peer_id, resolved_ms, payload_json FROM sync_rejected_changes '
          'ORDER BY peer_id',
        )
        .get();
    expect(repairs, hasLength(2));
    for (final row in repairs) {
      expect(row.readNullable<int>('resolved_ms'), isNull);
      final payload = jsonDecode(row.read<String>('payload_json'));
      expect(payload['payload']['id'], 't1');
    }
  });

  test(
    'R3 refreshes a selected stale review without blocking another row',
    () async {
      await db.addTodoItem('A', null, id: 'ta');
      await db.addTodoItem('B', null, id: 'tb');
      Future<void> addReview(String changeId, String id, String title) =>
          reviewItem(
            changeId: changeId,
            type: 'todo',
            id: id,
            payloadJson: jsonEncode({
              'entityType': 'todo',
              'entityId': id,
              'operation': 'upsert',
              'payload': {'id': id, 'title': title},
            }),
          );
      await addReview('row-a', 'ta', 'A');
      await addReview('row-b', 'tb', 'B');
      const scope = SnapshotReviewScope(
        peerId: 'desktop',
        epoch: 'e1',
        snapshotId: 's1',
      );
      final staged = await service.reviewItems(
        peerId: scope.peerId,
        epoch: scope.epoch,
        snapshotId: scope.snapshotId,
      );
      final tokens = {
        for (final item in staged)
          if (item.token != null) item.changeId: item.token!,
      };

      // A changed after staging. Committing B alone must still succeed.
      await db.customStatement(
        "UPDATE todo_items SET title = 'A edited' WHERE id = 'ta'",
      );
      final result = await service.resolve(
        {'row-b': 'recover'},
        scope: scope,
        tokens: tokens,
      );
      expect(result.recovered, 1);
      expect(await service.reviewCount(), 1);

      // A's old token is now stale and must produce a refreshed preview.
      await expectLater(
        service.resolve({'row-a': 'recover'}, scope: scope, tokens: tokens),
        throwsA(isA<SnapshotReviewRefreshException>()),
      );
      final refreshed = await service.reviewItems(
        peerId: scope.peerId,
        epoch: scope.epoch,
        snapshotId: scope.snapshotId,
      );
      expect(refreshed.single.reason, 'stale_review');
      expect(refreshed.single.title, 'A edited');
      await service.resolve(
        {'row-a': 'recover'},
        scope: scope,
        tokens: {'row-a': refreshed.single.token!},
      );
      final uploads = await db
          .customSelect(
            "SELECT payload_json FROM snapshot_item WHERE disposition='approved_upload'",
          )
          .get();
      expect(
        uploads.map(
          (r) => jsonDecode(r.read<String>('payload_json'))['payload']['title'],
        ),
        unorderedEquals(['A edited', 'B']),
      );
    },
  );

  test('R4 reassigns an exclusive owner and rejects a missing owner', () async {
    await db.addTodoItem('Original', null, id: 'owner-todo');
    await db
        .into(db.events)
        .insert(
          EventsCompanion.insert(
            id: 'owner-event',
            title: 'Event',
            startTime: DateTime(2026, 1, 1),
          ),
        );
    await db
        .into(db.attachments)
        .insert(
          AttachmentsCompanion.insert(
            id: 'a1',
            todoId: const Value('owner-todo'),
            kind: 'file',
            displayName: 'note.txt',
            mimeType: 'text/plain',
            sizeBytes: 4,
            sha256: 'abc',
            createdAt: DateTime(2026, 1, 1),
            updatedAt: DateTime(2026, 1, 1),
          ),
        );
    await reviewItem(
      changeId: 'owner',
      type: 'todo',
      id: 'owner-todo',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 'owner-todo',
        'operation': 'upsert',
        'payload': {'id': 'owner-todo', 'title': 'Original'},
      }),
    );
    await reviewItem(
      changeId: 'attachment',
      type: 'attachment',
      id: 'a1',
      payloadJson: jsonEncode({
        'entityType': 'attachment',
        'entityId': 'a1',
        'operation': 'upsert',
        'payload': {'id': 'a1', 'todo_id': 'owner-todo', 'event_id': null},
      }),
    );

    await service.resolve(
      {'owner': 'keep', 'attachment': 'recover'},
      owners: {'attachment': (type: 'event', id: 'owner-event')},
    );
    final attachment = await db.select(db.attachments).getSingle();
    expect(attachment.eventId, 'owner-event');
    expect(attachment.todoId, isNull);

    // Recreate the conflict with a missing replacement owner: nothing moves.
    await db.addTodoItem('Original 2', null, id: 'owner-todo-2');
    await db
        .into(db.attachments)
        .insert(
          AttachmentsCompanion.insert(
            id: 'a2',
            todoId: const Value('owner-todo-2'),
            kind: 'file',
            displayName: 'note2.txt',
            mimeType: 'text/plain',
            sizeBytes: 4,
            sha256: 'def',
            createdAt: DateTime(2026, 1, 1),
            updatedAt: DateTime(2026, 1, 1),
          ),
        );
    await reviewItem(
      changeId: 'owner2',
      type: 'todo',
      id: 'owner-todo-2',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 'owner-todo-2',
        'operation': 'upsert',
        'payload': {'id': 'owner-todo-2', 'title': 'Original 2'},
      }),
      sessionId: 's2',
      epoch: 'e2',
    );
    await reviewItem(
      changeId: 'attachment2',
      type: 'attachment',
      id: 'a2',
      payloadJson: jsonEncode({
        'entityType': 'attachment',
        'entityId': 'a2',
        'operation': 'upsert',
        'payload': {'id': 'a2', 'todo_id': 'owner-todo-2', 'event_id': null},
      }),
      sessionId: 's2',
      epoch: 'e2',
    );
    const scope2 = SnapshotReviewScope(
      peerId: 'desktop',
      epoch: 'e2',
      snapshotId: 's2',
    );
    await expectLater(
      service.resolve(
        {'owner2': 'keep', 'attachment2': 'recover'},
        scope: scope2,
        owners: {'attachment2': (type: 'event', id: 'missing-event')},
      ),
      throwsA(isA<SnapshotRecoveryRequiresOwnerException>()),
    );
    await expectLater(
      service.resolve(
        {'owner2': 'keep', 'attachment2': 'recover'},
        scope: scope2,
        owners: {'attachment2': (type: 'todo', id: 'owner-todo-2')},
      ),
      throwsA(isA<SnapshotRecoveryRequiresOwnerException>()),
    );
    expect(await db.select(db.attachments).get(), hasLength(2));
    expect(await service.reviewCount(), 2);
  });

  test(
    'bulk recovery preserves a deferred choice and refuses a changed pairing',
    () async {
      for (final id in ['a', 'b']) {
        await db.addTodoItem(id, null, id: id);
        await reviewItem(
          changeId: id,
          type: 'todo',
          id: id,
          payloadJson: jsonEncode({
            'entityType': 'todo',
            'entityId': id,
            'operation': 'upsert',
            'payload': {'id': id, 'title': id},
          }),
        );
      }
      final scope = await service.activeScope(peerId: 'desktop', epoch: 'e1');
      var checks = 0;
      await expectLater(
        service.resolve(
          {'a': 'leave'},
          scope: scope,
          explicitRestoreAll: true,
          pairingIsCurrent: () async => ++checks == 1,
        ),
        throwsA(isA<SnapshotReviewChangedException>()),
      );
      expect(await service.reviewCount(), 2);
      final result = await service.resolve(
        {'a': 'leave'},
        scope: scope,
        explicitRestoreAll: true,
      );
      expect(result.recovered, 1);
      expect((await service.reviewItems()).single.entityId, 'a');
    },
  );

  test('leaving a row keeps it staged for later', () async {
    await db.addTodoItem('Later', null, id: 't1');
    await reviewItem(
      changeId: 'phone/1',
      type: 'todo',
      id: 't1',
      payloadJson: jsonEncode({
        'entityType': 'todo',
        'entityId': 't1',
        'operation': 'upsert',
        'payload': {'id': 't1', 'title': 'Later'},
      }),
    );
    final result = await service.resolve({'phone/1': 'leave'});
    expect(result.remaining, 1);
    expect(await service.reviewCount(), 1);
    expect(await db.getTodoItem('t1'), isNotNull);
  });
}
