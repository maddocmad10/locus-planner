import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/services/sync_change_applier.dart';
import 'package:locus_planner/core/services/sync_receipt_store.dart';
import 'package:locus_planner/core/utils/app_clock.dart';

void main() {
  late AppDatabase db;

  setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
  tearDown(() => db.close());

  Map<String, dynamic> change(
    String changeId, {
    String id = 't1',
    int version = 1000,
    String reason = '',
  }) => {
    'changeId': changeId,
    'entityType': 'todo',
    'entityId': id,
    'operation': 'upsert',
    'deviceId': 'phone',
    'payload': {
      'id': id,
      'title': 'Task $changeId',
      'notes': null,
      'notes_format': 'plain',
      'completed': 0,
      'created_at': 1760000000,
      'start_date': null,
      'due_date': null,
      'priority': 0,
      'tags': '[]',
      'recurrence_rule': null,
      'recurrence_spec': null,
      'parent_id': null,
      'project_id': null,
      'reminder_at': null,
      'estimated_minutes': null,
      'is_important': 0,
      'urgency_override': null,
      'updated_at': version,
      'hlc_counter': 0,
      if (reason.isNotEmpty) 'unexpected': reason,
    },
  };

  test('desktop presence survives a resumed snapshot capture', () async {
    final store = SyncReceiptStore(db);
    await store.createSnapshotSession(
      snapshotId: 'snapshot-1',
      peerId: 'desktop',
      epoch: 'e1',
    );
    await store.saveSnapshotItems('snapshot-1', [
      (
        changeId: 'phone/1',
        ordinal: 0,
        payloadJson: jsonEncode(change('phone/1')),
      ),
      (
        changeId: 'phone/2',
        ordinal: 1,
        payloadJson: jsonEncode(change('phone/2', id: 't2')),
      ),
    ]);
    await store.markSnapshotItemsOnDesktop('snapshot-1', ['todo:t1']);

    // A new store reads the durable flag, as a restarted capture would.
    final items = await SyncReceiptStore(db).snapshotItems('snapshot-1');
    final byId = {
      for (final item in items)
        item['entity_id'] as String: item['desktop_present'] as int,
    };
    expect(byId['t1'], 1);
    expect(byId['t2'], 0);
  });

  test(
    'a batch echoes one receipt per change and persists clean progress',
    () async {
      final result = await SyncChangeApplier(db).apply(
        [change('phone/1'), change('phone/2', id: 't2')],
        receiptContext: const SyncReceiptContext(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'push',
        ),
      );
      expect(result.receipts, hasLength(2));
      expect(result.receipts.map((r) => r.outcome), ['applied', 'applied']);
      expect(result.receipts.map((r) => r.changeId), ['phone/1', 'phone/2']);
      final store = SyncReceiptStore(db);
      expect(await store.openRejectionCount(), 0);
      // A per-batch apply is not a whole exchange; the caller records clean
      // only after both directions are exhausted.
      expect(await store.latestClean(), isNull);
      await store.recordExchangeOutcome(
        peerId: 'desktop',
        epoch: 'e1',
        outcome: SyncExchangeOutcome.clean,
        requested: 2,
        accounted: 2,
      );
      expect((await store.latestClean())?.lastClean, isNotNull);
    },
  );

  test('snapshot provenance and approved evidence survive recapture', () async {
    final store = SyncReceiptStore(db);
    await store.createSnapshotSession(
      snapshotId: 'old',
      peerId: 'desktop',
      epoch: 'e0',
      bootstrapReason: 'pruned_history',
      priorEpoch: 'e-prior',
    );
    await store.createSnapshotSession(
      snapshotId: 'new',
      peerId: 'desktop',
      epoch: 'e1',
      bootstrapReason: 'pruned_history',
      priorEpoch: 'e0',
    );
    await store.saveSnapshotItems('old', [
      (
        changeId: 'approved-1',
        ordinal: 0,
        payloadJson: jsonEncode(change('approved-1')),
      ),
    ]);
    await db.customStatement(
      "UPDATE snapshot_item SET disposition = 'approved_upload', "
      "upload_change_id = 'approved-1' WHERE snapshot_id = 'old'",
    );
    await store.recordRecoveryMapping(
      snapshotId: 'old',
      entityType: 'todo',
      originalId: 't1',
      recoveredId: 't1-recovered',
    );
    await store.saveSnapshotItems('new', [
      (
        changeId: 'fresh',
        ordinal: 0,
        payloadJson: jsonEncode({...change('approved-1'), 'changeId': 'fresh'}),
      ),
    ]);
    await store.carryRecoveryEvidence(
      fromSnapshotId: 'old',
      toSnapshotId: 'new',
    );
    final carried = await store.snapshotItems('new');
    expect(carried.single['change_id'], 'approved-1');
    expect(carried.single['disposition'], 'approved_upload');
    expect(
      await store.recoveredIdFor(
        snapshotId: 'new',
        entityType: 'todo',
        originalId: 't1',
      ),
      't1-recovered',
    );
    final session = await db
        .customSelect(
          "SELECT bootstrap_reason, prior_epoch FROM snapshot_session "
          "WHERE snapshot_id = 'old'",
        )
        .getSingle();
    expect(session.read<String>('bootstrap_reason'), 'pruned_history');
    expect(session.read<String>('prior_epoch'), 'e-prior');
  });

  test(
    'a rejected change keeps its original revision and resolves on retry',
    () async {
      final bad = <String, dynamic>{
        'changeId': 'phone/9',
        'entityType': 'habit_log',
        'entityId': 'log-9',
        'operation': 'upsert',
        'deviceId': 'phone',
        'payload': {
          'id': 'log-9',
          'habit_id': 'missing-habit',
          'date': 1760000000,
          'completed': 1,
          'updated_at': 1000,
          'hlc_counter': 0,
        },
      };
      final first = await SyncChangeApplier(db).apply(
        [bad],
        receiptContext: const SyncReceiptContext(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'push',
        ),
      );
      expect(first.receipts.single.outcome, 'rejected');
      final store = SyncReceiptStore(db);
      final open = await store.openRejections();
      expect(open, hasLength(1));
      expect(open.single.changeId, 'phone/9');
      expect(open.single.reasonCode, 'missing_parent');

      await db.customStatement(
        'INSERT INTO habits (id, name, created_at, target_per_week) '
        'VALUES (?, ?, ?, ?)',
        ['missing-habit', 'Habit', 1760000000, 5],
      );
      final retry = await SyncChangeApplier(db).apply(
        [bad],
        receiptContext: const SyncReceiptContext(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'push',
        ),
      );
      expect(retry.receipts.single.outcome, 'applied');
      expect(await store.openRejectionCount(), 0);
    },
  );

  test('an identical replay is reported as replay, not applied', () async {
    final applier = SyncChangeApplier(db);
    await applier.apply([change('phone/1')]);
    final second = await applier.apply([change('phone/1')]);
    expect(second.receipts.single.outcome, 'replay');
  });

  test('an older change is superseded and keeps the existing row', () async {
    final applier = SyncChangeApplier(db);
    await applier.apply([change('phone/1', version: 2000)]);
    final older = await applier.apply([change('phone/2', version: 1000)]);
    expect(older.receipts.single.outcome, 'superseded');
    final row = await db.getTodoItem('t1');
    expect(row?.title, 'Task phone/1');
  });

  test('unsupported future entities do not create repairs', () async {
    final result = await SyncChangeApplier(db).apply(
      [
        {
          'changeId': 'phone/7',
          'entityType': 'future_planning_entity',
          'entityId': 'x1',
          'operation': 'upsert',
          'deviceId': 'phone',
          'payload': {'id': 'x1'},
        },
      ],
      receiptContext: const SyncReceiptContext(
        peerId: 'desktop',
        epoch: 'e1',
        direction: 'push',
      ),
    );
    expect(result.receipts.single.outcome, 'unsupported');
    expect(await SyncReceiptStore(db).openRejectionCount(), 1);
  });

  test('snapshot staging resumes and clears only after completion', () async {
    final store = SyncReceiptStore(db);
    await store.createSnapshotSession(
      snapshotId: 'snap-1',
      peerId: 'desktop',
      epoch: 'e1',
      trustedBaselineServerMs: 123,
    );
    await store.saveSnapshotItems('snap-1', [
      (
        changeId: 'snapshot:1',
        ordinal: 0,
        payloadJson: '{"entityType":"todo","entityId":"t1"}',
      ),
      (
        changeId: 'snapshot:2',
        ordinal: 1,
        payloadJson: '{"entityType":"todo","entityId":"t2"}',
      ),
    ]);
    final session = await store.latestSnapshotSession(
      peerId: 'desktop',
      epoch: 'e1',
    );
    expect(session!['snapshot_id'], 'snap-1');
    await store.markSnapshotItem(
      snapshotId: 'snap-1',
      changeId: 'snapshot:1',
      disposition: 'applied',
    );
    await store.updateSnapshotSession(
      snapshotId: 'snap-1',
      remoteCursor: 42,
      resumeToken: 'row-b',
      phase: 'upload',
    );
    final items = await store.snapshotItems('snap-1');
    expect(items, hasLength(2));
    expect(items.first['disposition'], 'applied');
    expect(items.last['disposition'], 'pending');

    await store.completeSnapshotSession('snap-1');
    expect(await store.snapshotItems('snap-1'), isEmpty);
    expect(
      await store.latestSnapshotSession(peerId: 'desktop', epoch: 'e1'),
      isNull,
    );
  });

  group('repair scheduling', () {
    var nowMs = 1800000000000;

    setUp(() {
      nowMs = 1800000000000;
      AppClock.now = () => DateTime.fromMillisecondsSinceEpoch(nowMs);
    });

    tearDown(() => AppClock.now = DateTime.now);

    Future<void> insertRepair({
      String peerId = 'desktop',
      String epoch = 'e1',
      String direction = 'push',
      required String changeId,
      String? payloadJson,
      int? nextAttemptMs,
      int? firstSeenMs,
      int attempts = 0,
      String reason = 'rejected',
      int? capabilityVersion,
    }) => db.customStatement(
      'INSERT INTO sync_rejected_changes '
      '(peer_id, epoch, direction, change_id, entity_type, entity_id, '
      'operation, payload_json, reason_code, attempts, first_seen_ms, '
      'last_seen_ms, next_attempt_ms, capability_version) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        peerId,
        epoch,
        direction,
        changeId,
        'todo',
        't1',
        'upsert',
        payloadJson ?? jsonEncode(change(changeId)),
        reason,
        attempts,
        firstSeenMs ?? nowMs - 5000,
        firstSeenMs ?? nowMs - 5000,
        nextAttemptMs ?? nowMs - 1000,
        capabilityVersion,
      ],
    );

    Future<Map<String, Object?>> repairRow(String changeId) async {
      final rows = await db
          .customSelect(
            'SELECT * FROM sync_rejected_changes WHERE change_id = ?',
            variables: [Variable.withString(changeId)],
          )
          .get();
      return Map<String, Object?>.from(rows.single.data);
    }

    test(
      'a full first pass leaves the 101st eligible repair for pass two',
      () async {
        final store = SyncReceiptStore(db);
        for (var index = 0; index < 100; index++) {
          await insertRepair(
            changeId: 'old-${index.toString().padLeft(3, '0')}',
            nextAttemptMs: nowMs - 2000,
            firstSeenMs: nowMs - 10000 + index,
          );
        }
        await insertRepair(
          changeId: 'new-101',
          nextAttemptMs: nowMs - 1000,
          firstSeenMs: nowMs - 500,
        );

        final first = await store.claimRepairs(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'push',
        );
        expect(first, hasLength(100));
        expect(
          first.map((claim) => claim.changeId),
          isNot(contains('new-101')),
        );
        expect(first.first.changeId, 'old-000');
        for (final claim in first) {
          await store.deferRepair(
            claim,
            reasonCode: 'still_blocked',
            retryAfter: const Duration(hours: 2),
          );
        }

        nowMs += const Duration(hours: 3).inMilliseconds;
        final second = await store.claimRepairs(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'push',
        );
        expect(second.map((claim) => claim.changeId), contains('new-101'));
        final eligible = second.firstWhere(
          (claim) => claim.changeId == 'new-101',
        );
        await store.resolveRepair(eligible);
        expect((await repairRow('new-101'))['resolved_ms'], isNotNull);
      },
    );

    test(
      'tied eligibility uses first_seen and change_id deterministically',
      () async {
        final store = SyncReceiptStore(db);
        await insertRepair(
          changeId: 'b',
          nextAttemptMs: nowMs,
          firstSeenMs: nowMs,
        );
        await insertRepair(
          changeId: 'a',
          nextAttemptMs: nowMs,
          firstSeenMs: nowMs,
        );
        await insertRepair(
          changeId: 'c',
          nextAttemptMs: nowMs,
          firstSeenMs: nowMs - 1,
        );

        final claims = await store.claimRepairs(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'push',
        );

        expect(claims.map((claim) => claim.changeId), ['c', 'a', 'b']);
      },
    );

    test('push and pull are scheduled by direction', () async {
      final store = SyncReceiptStore(db);
      await insertRepair(changeId: 'push-1', direction: 'push');
      await insertRepair(changeId: 'pull-1', direction: 'pull');

      final pushed = await store.claimRepairs(
        peerId: 'desktop',
        epoch: 'e1',
        direction: 'push',
      );
      final pulled = await store.claimRepairs(
        peerId: 'desktop',
        epoch: 'e1',
        direction: 'pull',
      );

      expect(pushed.map((claim) => claim.changeId), ['push-1']);
      expect(pulled.map((claim) => claim.changeId), ['pull-1']);
      expect(pushed.single.direction, 'push');
      expect(pulled.single.direction, 'pull');
    });

    test(
      'a malformed payload gets an actionable reason and releases capacity',
      () async {
        final store = SyncReceiptStore(db);
        await insertRepair(changeId: 'broken', payloadJson: '{not-json');

        final claims = await store.claimRepairs(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'push',
        );
        expect(claims, hasLength(1));
        expect(claims.single.decodeEnvelope(), isNull);

        await store.markRepairMalformed(claims.single);
        final row = await repairRow('broken');
        expect(row['reason_code'], SyncReceiptStore.malformedPayloadReason);
        expect(row['attempts'], 1);
        expect(row['next_attempt_ms'] as int, greaterThan(nowMs));

        expect(
          await store.claimRepairs(
            peerId: 'desktop',
            epoch: 'e1',
            direction: 'push',
          ),
          isEmpty,
        );

        nowMs = row['next_attempt_ms'] as int;
        expect(
          await store.claimRepairs(
            peerId: 'desktop',
            epoch: 'e1',
            direction: 'push',
          ),
          hasLength(1),
        );
      },
    );

    test(
      'a lease survives a process death and duplicate delivery is a replay',
      () async {
        final store = SyncReceiptStore(db);
        await insertRepair(changeId: 'phone/1', direction: 'pull');

        final claimed = await store.claimRepairs(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'pull',
          lease: const Duration(minutes: 1),
        );
        expect(claimed, hasLength(1));
        // Simulate a second pass while the first process is still between claim
        // and reply: the row is not handed out twice.
        expect(
          await store.claimRepairs(
            peerId: 'desktop',
            epoch: 'e1',
            direction: 'pull',
            lease: const Duration(minutes: 1),
          ),
          isEmpty,
        );

        // The process dies. The durable lease expires and the row is retried.
        nowMs += const Duration(minutes: 2).inMilliseconds;
        final recovered = await store.claimRepairs(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'pull',
          lease: const Duration(minutes: 1),
        );
        expect(recovered, hasLength(1));
        final envelope = recovered.single.decodeEnvelope()!;

        final applier = SyncChangeApplier(db);
        const context = SyncReceiptContext(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'pull',
        );
        final first = await applier.apply([envelope], receiptContext: context);
        final second = await applier.apply([envelope], receiptContext: context);
        expect(first.receipts.single.outcome, 'applied');
        expect(second.receipts.single.outcome, 'replay');

        await store.resolveRepair(recovered.single);
        expect(
          await store.claimRepairs(
            peerId: 'desktop',
            epoch: 'e1',
            direction: 'pull',
          ),
          isEmpty,
        );
      },
    );

    test('dependency arrival, user retry and capability change requeue due '
        'work without relabeling it', () async {
      final store = SyncReceiptStore(db);
      await insertRepair(
        changeId: 'blocked',
        nextAttemptMs: nowMs + const Duration(hours: 1).inMilliseconds,
        reason: 'missing_parent',
      );
      await insertRepair(
        changeId: 'unsupported',
        nextAttemptMs: nowMs + const Duration(hours: 1).inMilliseconds,
        reason: 'unsupported',
        capabilityVersion: 0,
      );
      await insertRepair(
        changeId: 'other-peer',
        peerId: 'desktop-b',
        nextAttemptMs: nowMs + const Duration(hours: 1).inMilliseconds,
        reason: 'missing_parent',
      );

      expect(
        await store.claimRepairs(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'push',
        ),
        isEmpty,
      );

      expect(
        await store.requeueRepairs(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'push',
          reasonCode: 'missing_parent',
        ),
        1,
      );
      final afterDependency = await store.claimRepairs(
        peerId: 'desktop',
        epoch: 'e1',
        direction: 'push',
      );
      expect(afterDependency.map((claim) => claim.changeId), ['blocked']);

      await db.customStatement(
        'UPDATE sync_rejected_changes SET next_attempt_ms = ? '
        "WHERE change_id = 'unsupported'",
        [nowMs],
      );
      final unsupportedClaim = (await store.claimRepairs(
        peerId: 'desktop',
        epoch: 'e1',
        direction: 'push',
      )).firstWhere((claim) => claim.changeId == 'unsupported');
      await store.deferRepair(
        unsupportedClaim,
        reasonCode: 'unsupported',
        capabilityGated: true,
        retryAfter: const Duration(hours: 1),
      );
      expect(
        await store.requeueRepairsForCapabilityChange(
          peerId: 'desktop',
          epoch: 'e1',
        ),
        1,
      );
      expect(
        (await store.claimRepairs(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'push',
        )).map((claim) => claim.changeId),
        contains('unsupported'),
      );
      // Another peer's blocked repair was never touched.
      expect(
        (await store.claimRepairs(
          peerId: 'desktop-b',
          epoch: 'e1',
          direction: 'push',
        )),
        isEmpty,
      );
    });
  });

  group('negotiated features', () {
    test('feature evidence is scoped to the exact peer and epoch', () async {
      final store = SyncReceiptStore(db);
      await store.recordPeerFeatures(
        peerId: 'desktop-a',
        epoch: 'e1',
        features: const ['sync-hlc-v1', 'change-receipts-v1'],
      );

      final known = await store.peerCapabilities(
        peerId: 'desktop-a',
        epoch: 'e1',
      );
      expect(known.known, isTrue);
      expect(known.supports('change-receipts-v1'), isTrue);
      expect(
        await store.peerCapabilities(peerId: 'desktop-a', epoch: 'e2'),
        predicate<SyncPeerCapabilities>((caps) => !caps.known),
      );
      expect(
        await store.peerCapabilities(peerId: 'desktop-b', epoch: 'e1'),
        predicate<SyncPeerCapabilities>((caps) => !caps.known),
      );
    });

    test('a missing status route stays unknown, not featureless', () async {
      final store = SyncReceiptStore(db);
      await store.recordPeerFeaturesUnavailable(peerId: 'desktop', epoch: 'e1');
      final caps = await store.peerCapabilities(peerId: 'desktop', epoch: 'e1');
      expect(caps.known, isFalse);
      expect(caps.features, isEmpty);
      expect(caps.receiptsObserved, isFalse);
      expect(caps.checkedAt, isNotNull);
    });

    test('only a receipts-bearing response proves receipt support', () async {
      final store = SyncReceiptStore(db);
      await store.recordPeerFeaturesUnavailable(peerId: 'desktop', epoch: 'e1');
      await store.recordExchangeOutcome(
        peerId: 'desktop',
        epoch: 'e1',
        outcome: SyncExchangeOutcome.clean,
        requested: 1,
        accounted: 1,
      );
      var caps = await store.peerCapabilities(peerId: 'desktop', epoch: 'e1');
      expect(caps.receiptsObserved, isFalse);

      await store.recordObservedReceipts(peerId: 'desktop', epoch: 'e1');
      caps = await store.peerCapabilities(peerId: 'desktop', epoch: 'e1');
      expect(caps.receiptsObserved, isTrue);
      expect(caps.known, isFalse);
    });

    test('missing completion slots is separate from receipt support', () async {
      final store = SyncReceiptStore(db);
      await store.recordPeerFeatures(
        peerId: 'desktop',
        epoch: 'e1',
        features: const ['change-receipts-v1'],
      );
      await store.recordObservedReceipts(peerId: 'desktop', epoch: 'e1');
      final caps = await store.peerCapabilities(peerId: 'desktop', epoch: 'e1');
      expect(caps.supports('change-receipts-v1'), isTrue);
      expect(caps.receiptsObserved, isTrue);
      expect(caps.supports('completion-slot-v1'), isFalse);
    });

    test('a feature refresh preserves observed receipt evidence', () async {
      final store = SyncReceiptStore(db);
      await store.recordObservedReceipts(peerId: 'desktop', epoch: 'e1');
      await store.recordPeerFeatures(
        peerId: 'desktop',
        epoch: 'e1',
        features: const ['sync-hlc-v1'],
      );
      final caps = await store.peerCapabilities(peerId: 'desktop', epoch: 'e1');
      expect(caps.known, isTrue);
      expect(caps.receiptsObserved, isTrue);
      expect(caps.supports('sync-hlc-v1'), isTrue);
    });
  });

  test(
    'prior-peer history is labelled and excluded from live status',
    () async {
      final store = SyncReceiptStore(db);
      await store.recordExchangeOutcome(
        peerId: 'desktop-a',
        epoch: 'e1',
        outcome: SyncExchangeOutcome.clean,
        requested: 1,
        accounted: 1,
      );
      await store.recordExchangeOutcome(
        peerId: 'desktop-b',
        epoch: 'e2',
        outcome: SyncExchangeOutcome.partial,
        requested: 2,
        accounted: 1,
        continuationCursor: 7,
      );

      expect(await store.latestClean(peerId: 'desktop-b', epoch: 'e2'), isNull);
      expect(
        (await store.latestExchange(
          peerId: 'desktop-b',
          epoch: 'e2',
        ))?.continuationCursor,
        7,
      );
      final history = await store.peerHistory(
        excludePeerId: 'desktop-b',
        excludeEpoch: 'e2',
      );
      expect(history, hasLength(1));
      expect(history.single.peerId, 'desktop-a');
      expect(history.single.label, contains('desktop-a'));
    },
  );

  test(
    'an older unsupported receipt is retried once under the new handler',
    () async {
      final payload = change('phone/unsupported')['payload'] as Map;
      final hash = sha256.convert(utf8.encode(jsonEncode(payload))).toString();
      await db.customStatement(
        'INSERT INTO sync_change_receipts '
        '(peer_id, epoch, direction, change_id, entity_type, entity_id, '
        'payload_sha256, operation, outcome, capability_version, '
        'first_seen_ms, last_seen_ms) '
        "VALUES ('desktop', 'e1', 'push', 'phone/unsupported', 'todo', 't1', "
        "?, 'upsert', 'unsupported', NULL, 1, 1)",
        [hash],
      );
      await db.customStatement(
        'INSERT INTO sync_rejected_changes '
        '(peer_id, epoch, direction, change_id, entity_type, entity_id, '
        'operation, payload_json, reason_code, attempts, first_seen_ms, '
        'last_seen_ms, next_attempt_ms) '
        "VALUES ('desktop', 'e1', 'push', 'phone/unsupported', 'todo', 't1', "
        "'upsert', ?, 'unsupported', 1, 1, 1, 0)",
        [jsonEncode(change('phone/unsupported'))],
      );

      final result = await SyncChangeApplier(db).apply(
        [change('phone/unsupported')],
        receiptContext: const SyncReceiptContext(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'push',
        ),
      );
      expect(result.receipts.single.outcome, 'applied');
      expect(await SyncReceiptStore(db).openRejectionCount(), 0);
      final capability = await db
          .customSelect(
            'SELECT capability_version FROM sync_change_receipts '
            "WHERE change_id = 'phone/unsupported'",
          )
          .getSingle();
      expect(
        capability.read<int>('capability_version'),
        SyncReceiptStore.currentCapabilityVersion,
      );

      // A second delivery is now a replay, not another mutation.
      final replay = await SyncChangeApplier(db).apply(
        [change('phone/unsupported')],
        receiptContext: const SyncReceiptContext(
          peerId: 'desktop',
          epoch: 'e1',
          direction: 'push',
        ),
      );
      expect(replay.receipts.single.outcome, 'replay');
    },
  );
}
