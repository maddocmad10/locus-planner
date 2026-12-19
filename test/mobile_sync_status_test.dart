import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/providers/database_provider.dart';
import 'package:locus_planner/core/services/sync_receipt_store.dart';
import 'package:locus_planner/features/mobile/data/mobile_sync_client.dart';
import 'package:locus_planner/features/mobile/data/mobile_sync_status.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MemoryTokenStore implements SyncTokenStore {
  String? token;

  @override
  Future<String?> read() async => token;

  @override
  Future<void> write(String value) async => token = value;

  @override
  Future<void> delete() async => token = null;
}

void main() {
  late AppDatabase db;
  late _MemoryTokenStore tokens;
  late MobileSyncClient client;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
    tokens = _MemoryTokenStore()..token = 'bearer-token';
    client = MobileSyncClient(
      db,
      tokenStore: tokens,
      locator: (_) async => null,
    );
  });

  tearDown(() => db.close());

  Future<void> pairPrefs({
    required String peerId,
    required String epoch,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('locus.sync.host', 'https://127.0.0.1:43821');
    await prefs.setString('locus.sync.pin', 'a' * 64);
    await prefs.setString('locus.sync.peer_device_id', peerId);
    await prefs.setString('locus.sync.server_epoch', epoch);
    await prefs.setBool('locus.sync.snapshot_done', true);
  }

  Future<void> insertRepair(String peerId, String epoch) => db.customStatement(
    'INSERT INTO sync_rejected_changes '
    '(peer_id, epoch, direction, change_id, entity_type, entity_id, '
    'operation, payload_json, reason_code, attempts, first_seen_ms, '
    'last_seen_ms, next_attempt_ms) '
    'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
    [
      peerId,
      epoch,
      'push',
      '$peerId/1',
      'todo',
      't1',
      'upsert',
      jsonEncode({
        'changeId': '$peerId/1',
        'payload': {'id': 't1'},
      }),
      'rejected',
      1,
      1,
      1,
      0,
    ],
  );

  Future<void> stageReview(String peerId, String epoch) async {
    final store = SyncReceiptStore(db);
    await store.createSnapshotSession(
      snapshotId: 'snap-$peerId',
      peerId: peerId,
      epoch: epoch,
    );
    await store.saveSnapshotItems('snap-$peerId', [
      (
        changeId: 'review-$peerId',
        ordinal: 0,
        payloadJson: jsonEncode({
          'changeId': 'review-$peerId',
          'entityType': 'todo',
          'entityId': 'phone-only',
          'payload': {'id': 'phone-only', 'title': 'Phone only'},
        }),
      ),
    ]);
    await store.markSnapshotItem(
      snapshotId: 'snap-$peerId',
      changeId: 'review-$peerId',
      disposition: 'review',
    );
  }

  test(
    'a newly paired desktop starts with no prior clean, repairs or review',
    () async {
      final store = SyncReceiptStore(db);
      await store.recordExchangeOutcome(
        peerId: 'desktop-a',
        epoch: 'epoch-a',
        outcome: SyncExchangeOutcome.clean,
        requested: 2,
        accounted: 2,
      );
      await insertRepair('desktop-a', 'epoch-a');
      await stageReview('desktop-a', 'epoch-a');

      await pairPrefs(peerId: 'desktop-b', epoch: 'epoch-b');
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          mobileSyncClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);

      final snapshot = await container.read(mobileSyncStatusProvider.future);

      expect(snapshot.peerId, 'desktop-b');
      expect(snapshot.epoch, 'epoch-b');
      expect(snapshot.lastClean, isNull);
      expect(snapshot.attention, 0);
      expect(snapshot.reconciliation, 0);
      expect(snapshot.exchangeOutcome, isNull);
      // Earlier peer data is still available, but only with its label.
      expect(snapshot.previousPeers, hasLength(1));
      expect(snapshot.previousPeers.single.peerId, 'desktop-a');
      expect(snapshot.previousPeers.single.label, contains('epoch-a'));
    },
  );

  test(
    'an unsuccessful attempt preserves only its own clean checkpoint',
    () async {
      await pairPrefs(peerId: 'desktop', epoch: 'current');
      final store = SyncReceiptStore(db);
      Future<void> record(String outcome) => store.recordExchangeOutcome(
        peerId: 'desktop',
        epoch: 'current',
        outcome: outcome,
        requested: 1,
        accounted: outcome == SyncExchangeOutcome.clean ? 1 : 0,
      );
      await record(SyncExchangeOutcome.clean);
      final clean = (await store.latestClean())!.lastClean;
      expect(clean, isNotNull);
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          mobileSyncClientProvider.overrideWithValue(client),
        ],
      );
      addTearDown(container.dispose);
      for (final outcome in [
        SyncExchangeOutcome.failed,
        SyncExchangeOutcome.partial,
        SyncExchangeOutcome.attention,
      ]) {
        await record(outcome);
        container.invalidate(mobileSyncStatusProvider);
        final status = await container.read(mobileSyncStatusProvider.future);
        expect(status.exchangeOutcome, outcome);
        expect(status.lastClean, clean);
        expect((await store.latestClean())?.lastClean, clean);
        expect(status.attention, 0);
      }
      await pairPrefs(peerId: 'desktop', epoch: 'new');
      container.invalidate(mobileSyncStatusProvider);
      final next = await container.read(mobileSyncStatusProvider.future);
      expect(next.lastClean, isNull);
      expect(next.exchangeOutcome, isNull);
    },
  );

  test('review evidence for the active pairing survives a restart', () async {
    await pairPrefs(peerId: 'desktop-b', epoch: 'epoch-b');
    await stageReview('desktop-b', 'epoch-b');

    final first = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        mobileSyncClientProvider.overrideWithValue(client),
      ],
    );
    final snapshot = await first.read(mobileSyncStatusProvider.future);
    expect(snapshot.reconciliation, 1);
    first.dispose();

    final restarted = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        mobileSyncClientProvider.overrideWithValue(client),
      ],
    );
    addTearDown(restarted.dispose);
    expect(
      (await restarted.read(mobileSyncStatusProvider.future)).reconciliation,
      1,
    );
  });

  test('unpaired status does not borrow a prior pairing', () async {
    final store = SyncReceiptStore(db);
    await store.recordExchangeOutcome(
      peerId: 'desktop-a',
      epoch: 'epoch-a',
      outcome: SyncExchangeOutcome.clean,
      requested: 1,
      accounted: 1,
    );
    await insertRepair('desktop-a', 'epoch-a');
    tokens.token = null;

    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        mobileSyncClientProvider.overrideWithValue(client),
      ],
    );
    addTearDown(container.dispose);

    final snapshot = await container.read(mobileSyncStatusProvider.future);
    expect(snapshot.paired, isFalse);
    expect(snapshot.lastClean, isNull);
    expect(snapshot.attention, 0);
    expect(snapshot.reconciliation, 0);
  });

  test('receipts and completion slots are reported independently', () async {
    await pairPrefs(peerId: 'desktop-b', epoch: 'epoch-b');
    final store = SyncReceiptStore(db);
    await store.recordPeerFeatures(
      peerId: 'desktop-b',
      epoch: 'epoch-b',
      features: const ['sync-hlc-v1'],
    );

    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        mobileSyncClientProvider.overrideWithValue(client),
      ],
    );
    addTearDown(container.dispose);

    var snapshot = await container.read(mobileSyncStatusProvider.future);
    expect(snapshot.capabilitiesKnown, isTrue);
    expect(snapshot.completionSlotsMissing, isTrue);
    expect(snapshot.receiptsUnsupported, isTrue);
    expect(snapshot.receiptsSupported, isFalse);
    expect(snapshot.exchangeOutcome, isNull);
    expect(snapshot.needsAttention, isFalse);

    await store.recordObservedReceipts(peerId: 'desktop-b', epoch: 'epoch-b');
    container.invalidate(mobileSyncStatusProvider);
    snapshot = await container.read(mobileSyncStatusProvider.future);
    expect(snapshot.receiptsSupported, isTrue);
    expect(snapshot.receiptsUnsupported, isFalse);
    // A receipts-bearing response never proves completion-slot support.
    expect(snapshot.completionSlotsMissing, isTrue);
  });
}
