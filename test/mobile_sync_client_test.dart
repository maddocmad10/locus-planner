import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/services/lan_sync_server.dart';
import 'package:locus_planner/core/services/snapshot_reconciliation_service.dart';
import 'package:locus_planner/core/services/sync_discovery.dart';
import 'package:locus_planner/core/services/sync_change_applier.dart';
import 'package:locus_planner/core/services/sync_receipt_store.dart';
import 'package:locus_planner/core/utils/diary_merge.dart';
import 'package:locus_planner/core/utils/app_clock.dart';
import 'package:locus_planner/features/mobile/data/mobile_sync_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'helpers/test_tls_identity.dart';

class _MemoryTokenStore implements SyncTokenStore {
  String? token;
  bool failWrite = false;

  @override
  Future<String?> read() async => token;

  @override
  Future<void> write(String value) async {
    if (failWrite) throw PlatformException(code: 'write_failed');
    token = value;
  }

  @override
  Future<void> delete() async => token = null;
}

/// End-to-end tests: a real [MobileSyncClient] (phone database) talking over
/// loopback HTTP to a real [LanSyncServer] (desktop database).
void main() {
  late AppDatabase desktop;
  late AppDatabase phone;
  late LanSyncServer server;
  late _MemoryTokenStore tokens;
  late MobileSyncClient client;
  late String host;
  late List<String> locatorCalls;
  late List<String> advertisedFeatures;
  DiscoveredDesktop? locatorResult;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    desktop = AppDatabase.forTesting(NativeDatabase.memory());
    phone = AppDatabase.forTesting(NativeDatabase.memory());
    await desktop.ensureDeviceIdentity();
    await phone.ensureDeviceIdentity();
    advertisedFeatures = [...LanSyncServer.features];
    server = LanSyncServer(
      desktop,
      advertisedFeatures: advertisedFeatures,
      listenPort: 0,
      discoveryPort: 0,
      identityLoader: () async => testTlsIdentity,
    );
    await server.start();
    host = 'https://127.0.0.1:${server.boundPort}';
    tokens = _MemoryTokenStore();
    locatorCalls = [];
    locatorResult = null;
    client = MobileSyncClient(
      phone,
      tokenStore: tokens,
      // Never broadcast on the real network from a test.
      locator: (fingerprint) async {
        locatorCalls.add(fingerprint);
        return locatorResult;
      },
    );
  });

  tearDown(() async {
    await server.stop();
    await desktop.close();
    await phone.close();
  });

  Future<void> pair() => client.pair(
    host: host,
    code: server.pairingCode!,
    fingerprint: server.fingerprint!,
  );

  test('credential renewal retries after secure storage fails', () async {
    final originalClock = AppClock.now;
    var now = DateTime.utc(2026, 12, 14);
    AppClock.now = () => now;
    addTearDown(() => AppClock.now = originalClock);
    await pair();
    final oldToken = tokens.token;
    now = now.add(const Duration(days: 61));
    tokens.failWrite = true;
    await client.syncNow();
    expect(tokens.token, oldToken);
    expect((await client.status()).rotationWarning, contains('secure storage'));
    tokens.failWrite = false;
    await client.syncNow();
    expect(tokens.token, isNot(oldToken));
    expect((await client.status()).rotationWarning, isNull);
    expect((await client.status()).paired, isTrue);
  });

  test(
    'the phone skips renewal without the token confirmation feature',
    () async {
      advertisedFeatures.remove(LanSyncServer.featureTokenConfirm);
      final originalClock = AppClock.now;
      var now = DateTime.utc(2026, 12, 14);
      AppClock.now = () => now;
      addTearDown(() => AppClock.now = originalClock);
      await pair();
      final oldToken = tokens.token;
      now = now.add(const Duration(days: 61));
      await client.syncNow();
      expect(tokens.token, oldToken);
      expect((await client.status()).rotationWarning, isNull);
    },
  );

  test(
    'a revoked credential requests re-pairing and keeps local edits',
    () async {
      await pair();
      await client.syncNow();
      await phone.addTodoItem('Offline unsynced edit', null, id: 'retained');
      await desktop.setSetting(
        AppDatabase.syncServerPairedClientsSettingKey,
        '[]',
      );
      await expectLater(client.syncNow(), throwsA(isA<Exception>()));
      final status = await client.status();
      expect(status.paired, isFalse);
      expect(status.needsRepair, isTrue);
      expect(
        (await phone.getTodoItem('retained'))?.title,
        'Offline unsynced edit',
      );
      final pending = await (phone.select(
        phone.syncOutbox,
      )..where((row) => row.entityId.equals('retained'))).get();
      expect(pending, isNotEmpty);
    },
  );

  test('a stalled JSON response releases sync for the next attempt', () async {
    await pair();
    final stalled = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      testTlsIdentity.toSecurityContext(),
    );
    addTearDown(() => stalled.close(force: true));
    stalled.listen((request) async {
      request.response.bufferOutput = false;
      request.response.write('{');
      await request.response.flush();
    });
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      'locus.sync.host',
      'https://127.0.0.1:${stalled.port}',
    );
    await expectLater(client.syncNow(), throwsA(isA<TimeoutException>()));
    await prefs.setString('locus.sync.host', host);
    await client.syncNow();
    expect((await client.status()).paired, isTrue);
  }, timeout: const Timeout(Duration(minutes: 1)));

  Future<void> insertTodo(AppDatabase db, String id, String title) =>
      db.customStatement(
        'INSERT INTO todo_items (id, title, completed, created_at) '
        'VALUES (?, ?, 0, 1760000000)',
        [id, title],
      );

  Future<void> renameTodo(AppDatabase db, String id, String title) =>
      db.customStatement('UPDATE todo_items SET title = ? WHERE id = ?', [
        title,
        id,
      ]);

  Future<List<String>> titles(AppDatabase db) async {
    final rows = await db
        .customSelect('SELECT title FROM todo_items ORDER BY id')
        .get();
    return [for (final row in rows) row.read<String>('title')];
  }

  Future<int> todoCount(AppDatabase db) async {
    final row = await db
        .customSelect('SELECT COUNT(*) AS n FROM todo_items')
        .getSingle();
    return row.read<int>('n');
  }

  Future<int> outboxCount(AppDatabase db) async {
    final row = await db
        .customSelect('SELECT COUNT(*) AS n FROM sync_outbox')
        .getSingle();
    return row.read<int>('n');
  }

  test(
    'restored phone discards saved authorization before automatic transfers',
    () async {
      await pair();
      await phone.setSetting(AppDatabase.syncRebaseRequiredSettingKey, '1');
      expect((await client.status()).paired, isFalse);
      expect(await client.syncIfDue(), isNull);
      expect(await client.downloadAttachment('a' * 64, kind: 'file'), isFalse);
      await client.pruneOutboxIfUnpaired();
      expect(tokens.token, isNull);
      expect((await client.status()).needsRepair, isTrue);
      server.regeneratePairingCode();
      await pair();
      expect((await client.status()).paired, isTrue);
    },
  );

  test('pairing stores the token and host, and unpair clears them', () async {
    expect((await client.status()).paired, isFalse);

    await pair();
    final status = await client.status();
    expect(status.paired, isTrue);
    expect(status.host, host);
    expect(tokens.token, isNotEmpty);

    await client.unpair();
    expect((await client.status()).paired, isFalse);
    expect(tokens.token, isNull);
  });

  test(
    'held snapshot and incremental edits survive restart and peer upgrade',
    () async {
      advertisedFeatures.remove(LanSyncServer.featureRecurrenceSpec);
      Future<void> rich(String id) => phone.customStatement(
        'INSERT INTO todo_items(id,title,created_at,recurrence_spec) VALUES(?,?,1,?)',
        [id, id, '{"type":"after_completion","days":2}'],
      );
      await pair();
      await rich('snapshot-rich');
      await client.syncNow();
      expect(await desktop.getTodoItem('snapshot-rich'), isNull);
      final store = SyncReceiptStore(phone);
      expect(await store.openRejectionCount(), greaterThan(0));
      await phone.transaction(() async {
        for (var i = 0; i < 100; i++) {
          await rich('rich-$i');
        }
        await insertTodo(phone, 'plain', 'Plain');
      });
      final pairing = await client.status();
      // Simulate the cursor left behind by a build that skipped a held row.
      await store.noteExchange(
        peerId: pairing.peerId!,
        epoch: pairing.epoch!,
        direction: 'push',
        cursor: 10000,
      );
      await client.syncNow();
      expect(await desktop.getTodoItem('plain'), isNotNull);
      expect(await desktop.getTodoItem('rich-0'), isNull);
      advertisedFeatures.add(LanSyncServer.featureRecurrenceSpec);
      final restarted = MobileSyncClient(
        phone,
        tokenStore: tokens,
        locator: (_) async => null,
      );
      await restarted.syncNow();
      await restarted.syncNow();
      expect(await store.openRejectionCount(), 0);
      expect(await todoCount(desktop), 102);
      expect(
        (await desktop.getTodoItem('rich-99'))!.recurrenceSpec,
        isNotEmpty,
      );
      expect(await outboxCount(phone), 0);
    },
  );

  test(
    'a known desktop with unproven history requires a restore decision',
    () async {
      await pair();
      await client.unpair();
      server.regeneratePairingCode();
      await pair();
      await insertTodo(phone, 'private', 'Phone only');
      await expectLater(client.syncNow(), throwsA(isA<SyncBootstrapResult>()));
      expect(await desktop.getTodoItem('private'), isNull);
      expect(await SnapshotReconciliationService(phone).reviewCount(), 1);
    },
  );

  test(
    'a complete migrated session with unknown provenance requires review',
    () async {
      await pair();
      final scope = await client.status();
      await insertTodo(phone, 'migrated', 'Migrated');
      final store = SyncReceiptStore(phone);
      await store.createSnapshotSession(
        snapshotId: 'legacy31',
        peerId: scope.peerId!,
        epoch: scope.epoch!,
        phase: 'upload',
        captureComplete: true,
      );
      await store.saveSnapshotItems('legacy31', [
        (
          changeId: 'frozen',
          ordinal: 0,
          payloadJson: jsonEncode({
            'changeId': 'frozen',
            'entityType': 'todo',
            'entityId': 'migrated',
            'operation': 'upsert',
            'payload': {'id': 'migrated', 'title': 'Migrated'},
          }),
        ),
      ]);
      await expectLater(client.syncNow(), throwsA(isA<SyncBootstrapResult>()));
      expect(await desktop.getTodoItem('migrated'), isNull);
      expect(
        (await store.snapshotItems('legacy31')).single['reason'],
        'phone_only_unknown_history',
      );
    },
  );

  test('the next client exchange reaches repair 101 in both directions', () async {
    await pair();
    await client.syncNow();
    final scope = await client.status();
    await phone.transaction(() async {
      for (final direction in ['push', 'pull']) {
        for (var i = 0; i <= 100; i++) {
          final id = '$direction-${i.toString().padLeft(3, '0')}';
          final valid = i == 100;
          final type = valid ? 'todo' : 'todo_completion';
          final envelope = {
            'changeId': id,
            'entityType': type,
            'entityId': id,
            'operation': 'upsert',
            'deviceId': 'origin',
            'payload': {
              'id': id,
              'updated_at': 1000,
              if (valid) ...{
                'title': id,
                'created_at': 1,
                'completed': 0,
              } else ...{
                'todo_id': 'missing',
                'completed_at': 1,
              },
            },
          };
          await phone.customStatement(
            'INSERT INTO sync_rejected_changes(peer_id,epoch,direction,change_id,entity_type,'
            'entity_id,operation,payload_json,reason_code,first_seen_ms,last_seen_ms) '
            "VALUES(?,?,?,?,?,?,'upsert',?,'missing_parent',1,1)",
            [
              scope.peerId,
              scope.epoch,
              direction,
              id,
              type,
              id,
              jsonEncode(envelope),
            ],
          );
        }
      }
    });
    await client.syncNow();
    expect(await desktop.getTodoItem('push-100'), isNull);
    expect(await phone.getTodoItem('pull-100'), isNull);
    await client.syncNow();
    expect(await desktop.getTodoItem('push-100'), isNotNull);
    expect(await phone.getTodoItem('pull-100'), isNotNull);
  });

  test(
    'a failed legacy recapture rolls back and retries the approval once',
    () async {
      await pair();
      final scope = await client.status();
      final store = SyncReceiptStore(phone);
      await insertTodo(phone, 'saved', 'Recovered');
      await store.createSnapshotSession(
        snapshotId: 'old-inventory',
        peerId: scope.peerId!,
        epoch: scope.epoch!,
        phase: 'upload',
        bootstrapReason: 'epoch_reset',
      );
      final wire = (await SyncChangeApplier.readFullState(
        phone,
      )).singleWhere((e) => e['entityId'] == 'saved');
      await store.saveSnapshotItems('old-inventory', [
        (
          changeId: 'approved',
          ordinal: 0,
          payloadJson: jsonEncode({...wire, 'changeId': 'approved'}),
        ),
      ]);
      await phone.customStatement(
        "UPDATE snapshot_item SET disposition='approved_upload' WHERE change_id='approved'",
      );
      await phone.customStatement(
        "CREATE TRIGGER stop_recapture BEFORE UPDATE ON snapshot_item "
        "WHEN NEW.disposition='approved_upload' AND NEW.snapshot_id!='old-inventory' "
        "BEGIN SELECT RAISE(ABORT,'interrupted recapture'); END",
      );
      await expectLater(
        client.syncNow(),
        throwsA(
          predicate((e) => e.toString().contains('interrupted recapture')),
        ),
      );
      expect(
        (await store.latestSnapshotSession(
          peerId: scope.peerId!,
          epoch: scope.epoch!,
        ))!['snapshot_id'],
        'old-inventory',
      );
      expect(
        (await phone
            .customSelect('SELECT snapshot_id FROM snapshot_session')
            .get()),
        hasLength(1),
      );
      await phone.customStatement('DROP TRIGGER stop_recapture');
      await client.syncNow();
      final receipts = await desktop
          .customSelect(
            "SELECT change_id, outcome FROM sync_change_receipts WHERE change_id='approved' OR change_id LIKE 'snapshot:%:todo:saved:%'",
          )
          .get();
      expect(receipts.single.read<String>('change_id'), 'approved');
      expect(receipts.single.read<String>('outcome'), 'applied');
      expect(await titles(desktop), ['Recovered']);
    },
  );

  test('a wrong pairing code is rejected', () async {
    await expectLater(
      client.pair(host: host, code: 'WRONG1', fingerprint: server.fingerprint!),
      throwsA(isA<HttpException>()),
    );
    expect((await client.status()).paired, isFalse);
  });

  test('a desktop with another certificate gets no pairing code', () async {
    final code = server.pairingCode!;

    await expectLater(
      client.pair(host: host, code: code, fingerprint: '0' * 64),
      throwsA(isA<SyncCertificateMismatch>()),
    );

    expect((await client.status()).paired, isFalse);
    expect(tokens.token, isNull);
    // The handshake failed before anything was sent, so the code is unused.
    expect(server.pairingCode, code);
  });

  test('a malformed fingerprint is rejected before connecting', () async {
    await expectLater(
      client.pair(host: host, code: server.pairingCode!, fingerprint: 'abcd'),
      throwsFormatException,
    );
  });

  test('manual pairing can read the desktop fingerprint first', () async {
    final fingerprint = await client.fetchDesktopFingerprint(host);

    expect(fingerprint, server.fingerprint);
    expect(server.pairingCode, isNotNull);
    await client.pair(
      host: host,
      code: server.pairingCode!,
      fingerprint: fingerprint,
    );
    expect((await client.status()).paired, isTrue);
  });

  test('an http:// address is upgraded to https', () async {
    await client.pair(
      host: host.replaceFirst('https://', 'http://'),
      code: server.pairingCode!,
      fingerprint: server.fingerprint!,
    );

    expect((await client.status()).host, host);
  });

  test('a pairing from before HTTPS must pair again', () async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('locus.sync.host', 'http://192.168.1.20:43821');
    tokens.token = 'old-plain-http-token';

    final status = await client.status();

    expect(status.paired, isFalse);
    expect(status.needsRepair, isTrue);
    await expectLater(client.syncNow(), throwsStateError);
  });

  test('forgetting a pairing and pairing again works', () async {
    await pair();
    await client.unpair();
    server.regeneratePairingCode();

    await pair();
    await client.syncNow();

    expect((await client.status()).paired, isTrue);
  });

  test('sync stops if the desktop certificate changes', () async {
    await pair();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('locus.sync.pin', '0' * 64);

    await expectLater(
      client.syncNow(),
      throwsA(isA<SyncCertificateMismatch>()),
    );
  });

  test(
    'status features and observed receipts are stored for the pairing',
    () async {
      await pair();
      await insertTodo(phone, 'feature-1', 'feature');
      await client.syncNow();

      final status = await client.status();
      final caps = await SyncReceiptStore(
        phone,
      ).peerCapabilities(peerId: status.peerId!, epoch: status.epoch!);
      expect(caps.known, isTrue);
      expect(caps.features, contains(LanSyncServer.featureCompletionSlots));
      expect(caps.receiptsObserved, isTrue);
    },
  );

  test('a genuine socket failure is recorded as failed', () async {
    await pair();
    final status = await client.status();
    await server.stop();

    await expectLater(client.syncNow(), throwsA(isA<SocketException>()));

    final exchange = await SyncReceiptStore(
      phone,
    ).latestExchange(peerId: status.peerId, epoch: status.epoch);
    expect(exchange?.outcome, SyncExchangeOutcome.failed);
    expect(exchange?.errorCode, 'sync_failed');
  });

  test('syncing before pairing explains what to do', () async {
    await expectLater(client.syncNow(), throwsStateError);
  });

  test('large changes are split into byte-bounded batches', () async {
    final largeTitle = List.filled(12 * 1024, 'x').join();
    for (var i = 0; i < 110; i++) {
      await insertTodo(phone, 'large-$i', '$i-$largeTitle');
    }
    await pair();

    final message = await client.syncNow();

    expect(message, startsWith('Sync complete'));
    expect(await todoCount(phone), 110);
    expect(await todoCount(desktop), 110);
  });

  test('an interrupted legacy capture is retired and recaptured', () async {
    await insertTodo(phone, 'legacy-capture', 'Legacy capture');
    await pair();
    final prefs = await SharedPreferences.getInstance();
    final peerId = prefs.getString('locus.sync.peer_device_id');
    final epoch = prefs.getString('locus.sync.server_epoch');
    expect(peerId, isNotNull);
    expect(epoch, isNotNull);
    final store = SyncReceiptStore(phone);
    await store.createSnapshotSession(
      snapshotId: 'legacy-snapshot',
      peerId: peerId!,
      epoch: epoch!,
      phase: 'upload',
      captureComplete: false,
    );

    final message = await client.syncNow();

    expect(message, startsWith('Sync complete'));
    expect(await titles(desktop), ['Legacy capture']);
    final retired = await phone
        .customSelect(
          "SELECT phase FROM snapshot_session WHERE snapshot_id = 'legacy-snapshot'",
        )
        .getSingle();
    expect(retired.read<String>('phase'), 'retired');
    final active = await phone
        .customSelect(
          "SELECT capture_complete FROM snapshot_session "
          "WHERE peer_id = ? AND epoch = ? AND phase IN "
          "('capture', 'download', 'upload')",
          variables: [Variable.withString(peerId), Variable.withString(epoch)],
        )
        .getSingleOrNull();
    expect(active, isNull);
  });

  test('a snapshot larger than one page is transferred completely', () async {
    for (var i = 0; i < 250; i++) {
      await insertTodo(desktop, 'snapshot-$i', 'desktop $i');
    }
    await pair();

    await client.syncNow();

    expect(await todoCount(phone), 250);
    expect(await todoCount(desktop), 250);
  });

  test(
    'ambiguous bootstrap reviews only rows absent from the desktop',
    () async {
      await desktop.setSetting(
        AppDatabase.syncTombstoneHorizonSettingKey,
        '${DateTime.now().millisecondsSinceEpoch}',
      );
      await insertTodo(desktop, 'shared', 'shared');
      await insertTodo(phone, 'shared', 'shared');
      await insertTodo(phone, 'phone-only', 'phone only');
      await pair();

      await expectLater(
        client.syncNow(),
        throwsA(
          isA<SyncBootstrapResult>().having(
            (result) => result.reviewRequired,
            'reviewRequired',
            isTrue,
          ),
        ),
      );

      final status = await client.status();
      final exchange = await SyncReceiptStore(
        phone,
      ).latestExchange(peerId: status.peerId, epoch: status.epoch);
      expect(exchange?.outcome, SyncExchangeOutcome.attention);
      expect(exchange?.errorCode, 'snapshot_review');
      expect(exchange?.requested, 1);

      final rows = await phone
          .customSelect('SELECT entity_id, disposition FROM snapshot_item')
          .get();
      final dispositions = {
        for (final row in rows)
          row.read<String>('entity_id'): row.read<String>('disposition'),
      };
      expect(dispositions['shared'], isNot('review'));
      expect(dispositions['phone-only'], 'review');

      final review = await phone
          .customSelect(
            "SELECT change_id FROM snapshot_item WHERE disposition = 'review'",
          )
          .getSingle();
      await SnapshotReconciliationService(
        phone,
      ).resolve({review.read<String>('change_id'): 'keep'});

      final message = await client.syncNow();
      expect(message, startsWith('Sync complete'));
      expect(await todoCount(phone), 1);
      expect(await todoCount(desktop), 1);
    },
  );

  test('an unpaired phone clears its outbox but keeps its data', () async {
    await insertTodo(phone, 'phone-only', 'Phone only');
    expect(await outboxCount(phone), 1);

    await client.pruneOutboxIfUnpaired();

    expect(await outboxCount(phone), 0);
    expect(await todoCount(phone), 1);
    expect(await phone.outboxPrunedThrough(), 1);
  });

  test('a paired phone keeps changes the desktop has not received', () async {
    await pair();
    await insertTodo(phone, 'paired-only', 'Paired only');
    expect(await outboxCount(phone), 1);

    await client.pruneOutboxIfUnpaired();

    expect(await outboxCount(phone), 1);
  });

  test('a phone that must pair again keeps its outbox', () async {
    await pair();
    await insertTodo(phone, 'legacy', 'Legacy');
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('locus.sync.pin');
    expect((await client.status()).needsRepair, isTrue);

    await client.pruneOutboxIfUnpaired();

    expect(await outboxCount(phone), 1);
  });

  test('a single oversized change fails with an actionable error', () async {
    final oversizedTitle = List.filled(600 * 1024, 'x').join();
    await insertTodo(phone, 'oversized', oversizedTitle);
    await pair();

    await expectLater(
      client.syncNow(),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('single sync change is too large'),
        ),
      ),
    );
    expect(await todoCount(desktop), 0);
  });

  test('first sync merges existing data on both devices', () async {
    await insertTodo(desktop, 'd1', 'on desktop');
    await insertTodo(phone, 'p1', 'on phone');
    await pair();

    final message = await client.syncNow();

    expect(message, startsWith('Sync complete'));
    expect(await titles(phone), ['on desktop', 'on phone']);
    expect(await titles(desktop), ['on desktop', 'on phone']);
  });

  test('later edits and deletes flow in both directions', () async {
    await insertTodo(desktop, 'd1', 'desktop one');
    await insertTodo(desktop, 'd2', 'desktop two');
    await pair();
    await client.syncNow();

    await renameTodo(desktop, 'd1', 'desktop one (edited)');
    await insertTodo(phone, 'p1', 'phone new');
    await phone.customStatement("DELETE FROM todo_items WHERE id = 'd2'");
    await client.syncNow();

    const expected = ['desktop one (edited)', 'phone new'];
    expect(await titles(phone), expected);
    expect(await titles(desktop), expected);
  });

  test('concurrent edits converge on the later one', () async {
    await insertTodo(desktop, 'shared', 'original');
    await pair();
    await client.syncNow();

    await renameTodo(desktop, 'shared', 'from desktop');
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await renameTodo(phone, 'shared', 'from phone');
    await client.syncNow();

    expect(await titles(desktop), ['from phone']);
    expect(await titles(phone), ['from phone']);
  });

  test('the same diary day on both devices is merged, not lost', () async {
    const insert =
        'INSERT INTO diary_entries (id, date, mood, content) '
        'VALUES (?, 1760000000, 3, ?)';
    await desktop.customStatement(insert, ['z-desktop', 'desktop entry']);
    await phone.customStatement(insert, ['a-phone', 'phone entry']);
    await pair();

    await client.syncNow();
    await client.syncNow();

    final expected = mergeDiaryContent('phone entry', 'desktop entry');
    for (final db in [desktop, phone]) {
      final rows = await db
          .customSelect(
            'SELECT id, content FROM diary_entries WHERE date = 1760000000',
          )
          .get();
      expect(rows.map((row) => row.read<String>('id')), ['a-phone']);
      expect(rows.map((row) => row.read<String>('content')), [expected]);
    }
  });

  test('synced outbox rows are pruned on both devices', () async {
    await insertTodo(phone, 'p1', 'phone');
    await insertTodo(desktop, 'd1', 'desktop');
    await pair();
    await client.syncNow();
    await renameTodo(desktop, 'd1', 'desktop edited');
    await renameTodo(phone, 'p1', 'phone edited');
    await client.syncNow();

    expect(await outboxCount(phone), 0);
    expect(await outboxCount(desktop), 0);
    expect(await desktop.outboxPrunedThrough(), greaterThan(0));
    expect(await titles(phone), ['desktop edited', 'phone edited']);
  });

  test('one malformed outbox row does not wedge later syncs', () async {
    await pair();
    await client.syncNow();

    final deviceId = await phone.ensureDeviceIdentity();
    await phone.customStatement(
      'INSERT INTO sync_outbox '
      '(entity_type, entity_id, operation, payload, device_id, created_at) '
      "VALUES ('event', 'bad-phone-event', 'upsert', ?, ?, 1760000000)",
      [
        jsonEncode({'id': 'bad-phone-event', 'title': 'Missing fields'}),
        deviceId,
      ],
    );
    await insertTodo(phone, 'phone-good-todo', 'Still syncs');

    // The desktop rejects only the malformed change; the request still
    // succeeds, so the phone advances past it instead of retrying forever. The
    // exchange remains visibly in Needs attention until the repair is resolved.
    final message = await client.syncNow();
    expect(message, startsWith('Sync needs attention'));
    expect(await outboxCount(phone), 0);
    expect(await titles(desktop), ['Still syncs']);
    expect(
      await desktop
          .customSelect("SELECT id FROM events WHERE id = 'bad-phone-event'")
          .get(),
      isEmpty,
    );

    // A second sync retries the durable repair and still reports attention.
    await client.syncNow();
    expect(await outboxCount(phone), 0);
    expect(await titles(desktop), ['Still syncs']);
  });

  test('a reset desktop is repopulated from the phone', () async {
    await insertTodo(phone, 'p1', 'kept on phone');
    await pair();
    await client.syncNow();
    expect(await titles(desktop), ['kept on phone']);

    // Simulate a reinstalled desktop: empty data, outbox restarted, new epoch.
    await desktop.setSetting(AppDatabase.syncSuppressOutboxSettingKey, '1');
    await desktop.customStatement('DELETE FROM todo_items');
    await desktop.setSetting(AppDatabase.syncSuppressOutboxSettingKey, '0');
    await desktop.customStatement('DELETE FROM sync_outbox');
    await desktop.customStatement('DELETE FROM sync_row_versions');
    await desktop.customStatement(
      "DELETE FROM sqlite_sequence WHERE name = 'sync_outbox'",
    );
    await desktop.setSetting(
      AppDatabase.syncOutboxPrunedThroughSettingKey,
      '0',
    );
    await desktop.setSetting(AppDatabase.syncEpochSettingKey, 'new-epoch');
    expect(await titles(desktop), isEmpty);

    // A desktop reset with no tombstone horizon cannot prove which phone rows
    // were deleted on the old desktop, so bootstrap asks for a decision
    // instead of guessing.
    await expectLater(client.syncNow(), throwsA(isA<SyncBootstrapResult>()));
    final review = await phone
        .customSelect(
          "SELECT change_id FROM snapshot_item "
          "WHERE disposition = 'review' AND entity_id = 'p1'",
        )
        .getSingle();
    await SnapshotReconciliationService(
      phone,
    ).resolve({review.read<String>('change_id'): 'recover'});

    await client.syncNow();
    expect(await titles(desktop), ['kept on phone']);
    expect(await titles(phone), ['kept on phone']);

    // The phone adopted the new epoch, so the next sync is a normal one.
    final next = await client.syncNow();
    expect(next, isNot(contains('re-synced')));
  });

  test('a cursor ahead of the desktop triggers a resync', () async {
    await insertTodo(desktop, 'd1', 'desktop');
    await pair();
    await client.syncNow();

    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('locus.sync.remote_cursor', 9999);
    await phone.customStatement(
      "UPDATE sync_peer_progress SET cursor = 9999 WHERE direction = 'pull'",
    );
    await renameTodo(desktop, 'd1', 'edited after');

    final message = await client.syncNow();

    expect(message, contains('re-synced'));
    expect(await titles(phone), ['edited after']);
  });

  test('a revoked phone is told to pair again', () async {
    await pair();
    await client.syncNow();
    final deviceId = await phone.ensureDeviceIdentity();
    await server.revokeDevice(deviceId);

    await expectLater(
      client.syncNow(),
      throwsA(
        predicate((Object error) => '$error'.contains('Pair this phone')),
      ),
    );
    expect((await client.status()).needsRepair, isTrue);
  });

  Future<void> pointAt(String savedHost) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('locus.sync.host', savedHost);
  }

  test('a desktop that changed address is found again', () async {
    await pair();
    await insertTodo(phone, 'p1', 'written on the phone');
    // Nothing listens on port 1: the old address is dead.
    await pointAt('https://127.0.0.1:1');
    locatorResult = (host: '127.0.0.1', port: server.boundPort!);

    final message = await client.syncNow();

    expect(message, contains('Sync complete'));
    expect(message, contains('127.0.0.1:${server.boundPort}'));
    expect(locatorCalls, [server.fingerprint]);
    expect((await client.status()).host, host);
    expect(await titles(desktop), ['written on the phone']);
  });

  test('an unreachable desktop that is not found keeps its address', () async {
    await pair();
    await pointAt('https://127.0.0.1:1');

    await expectLater(client.syncNow(), throwsA(isA<SocketException>()));

    expect(locatorCalls, [server.fingerprint]);
    expect((await client.status()).host, 'https://127.0.0.1:1');
  });

  test('a desktop answering at its saved address has not moved', () async {
    await pair();
    await pointAt('https://127.0.0.1:1');
    locatorResult = (host: '127.0.0.1', port: 1);

    await expectLater(client.syncNow(), throwsA(isA<SocketException>()));
    expect((await client.status()).host, 'https://127.0.0.1:1');
  });

  test('a healthy desktop is synced without looking for it', () async {
    await pair();

    await client.syncNow();

    expect(locatorCalls, isEmpty);
  });

  test('syncIfDue does nothing before pairing', () async {
    expect(await client.syncIfDue(), isNull);
    expect(locatorCalls, isEmpty);
  });

  test('syncIfDue skips a recent sync and runs an old one', () async {
    await pair();
    await client.syncNow();

    expect(await client.syncIfDue(), isNull);
    expect(
      await client.syncIfDue(minInterval: Duration.zero),
      startsWith('Sync complete'),
    );
  });
}
