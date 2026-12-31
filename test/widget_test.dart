import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/providers/database_provider.dart';
import 'package:locus_planner/core/providers/service_providers.dart';
import 'package:locus_planner/core/reminders/floating_time.dart';
import 'package:locus_planner/core/security/database_security_options.dart';
import 'package:locus_planner/core/services/attachments/attachment_service.dart';
import 'package:locus_planner/core/services/attachments/attachment_store.dart';
import 'package:locus_planner/core/services/backup_encryption_service.dart';
import 'package:locus_planner/core/services/notification_service.dart';
import 'package:locus_planner/core/services/sync_receipt_store.dart';
import 'package:locus_planner/core/utils/app_clock.dart';
import 'package:locus_planner/core/utils/recurrence_spec.dart';
import 'package:locus_planner/features/app_lock/providers/app_lock_controller.dart';
import 'package:locus_planner/features/diary/data/diary_repository.dart';
import 'package:locus_planner/features/events/presentation/events_page.dart';
import 'package:locus_planner/core/widgets/quick_add_preview.dart';
import 'package:locus_planner/features/mobile/data/mobile_reminder_service.dart';
import 'package:locus_planner/features/mobile/data/mobile_sync_client.dart';
import 'package:locus_planner/features/mobile/data/mobile_sync_status.dart';
import 'package:locus_planner/features/mobile/data/share_intake_service.dart';
import 'package:locus_planner/features/mobile/mobile_app.dart';
import 'package:locus_planner/features/onboarding/presentation/backup_setup_card.dart';

import 'helpers/fake_reminder_platform.dart';
import 'helpers/memory_app_lock_store.dart';

class _StagedShare extends Fake implements ShareIntakeService {
  int reads = 0;
  final completed = <String>[];
  @override
  Stream<List<ShareIntake>> get pendingIntakes => const Stream.empty();
  @override
  Future<List<ShareIntake>> takeIntakes() async {
    reads++;
    return completed.isEmpty
        ? const [
            ShareIntake(
              id: 'staged',
              title: 'Shared text',
              text: 'For later',
              files: [],
              rejected: [],
            ),
          ]
        : const [];
  }

  @override
  Future<void> complete(String intakeId) async {
    completed.add(intakeId);
  }
}

class _FakeAttachmentStore extends Fake implements AttachmentStore {
  @override
  Future<bool> hasBlob(String sha256Hex) async => true;

  @override
  Future<bool> readableCacheEntry(String hash) => hasBlob(hash);
}

class _FakeMobileSyncClient extends MobileSyncClient {
  _FakeMobileSyncClient(
    super.db, [
    this.pairing = const MobileSyncStatus(paired: false),
  ]);
  final MobileSyncStatus pairing;
  String? submittedCode;

  @override
  Future<String> fetchDesktopFingerprint(String host) async => 'a' * 64;

  @override
  Future<void> pair({
    required String host,
    required String code,
    required String fingerprint,
  }) async {
    submittedCode = code;
  }

  @override
  Future<String> syncNow() async => 'Sync complete';

  @override
  Future<MobileSyncStatus> status() async => pairing;
}

class _UnconfiguredBackup extends Fake implements BackupEncryptionService {
  @override
  Future<bool> get isEnabled async => false;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
    // Initialize the in-memory database before the widget subscribes to streams.
    await db.customSelect('SELECT 1').get();
  });

  testWidgets(
    'a locked app leaves shares staged until unlock and imports once',
    (tester) async {
      final lock = testAppLockService();
      await lock.enable('2468');
      final shares = _StagedShare();
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              appLockServiceProvider.overrideWithValue(lock),
              shareIntakeServiceProvider.overrideWithValue(shares),
              attachmentServiceProvider.overrideWith(
                (ref) async => AttachmentService(db, _FakeAttachmentStore()),
              ),
              mobileSyncClientProvider.overrideWith(
                (ref) => _FakeMobileSyncClient(db),
              ),
            ],
            child: const LocusMobileApp(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        final container = ProviderScope.containerOf(
          tester.element(find.byType(LocusMobileApp)),
          listen: false,
        );
        expect(
          container.read(appLockControllerProvider).requireValue.locked,
          isTrue,
        );
        expect(shares.reads, 0);
        expect(await db.getTodoItem('staged'), isNull);
        await container.read(appLockControllerProvider.notifier).unlock('2468');
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(shares.completed, ['staged']);
        expect((await db.select(db.todoItems).get()).single.id, 'staged');
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 1));
        await db.close();
      }
    },
  );

  testWidgets('mobile app renders its shell and navigation', (tester) async {
    try {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            appLockServiceProvider.overrideWithValue(testAppLockService()),
            mobileSyncClientProvider.overrideWith(
              (ref) => _FakeMobileSyncClient(db),
            ),
          ],
          child: const LocusMobileApp(),
        ),
      );

      // Avoid pumpAndSettle: Material widgets can keep scheduling frames while
      // an async stream is loading (e.g. an indeterminate progress indicator).
      // A bounded pump lets the database-backed providers emit their first data.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(find.text('Locus'), findsOneWidget);
      expect(find.text('Today'), findsWidgets);
      expect(find.text('Tasks'), findsWidgets);
      expect(find.text('Diary'), findsWidgets);
      expect(find.text('Sync'), findsWidgets);
    } finally {
      // Dispose Riverpod stream subscriptions while the test can still pump
      // Drift's zero-duration close timers, then close the backing database.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1));
      await db.close();
    }
  });

  testWidgets(
    'a failed sync with no rejected rows offers retry and keeps the clean time',
    (tester) async {
      try {
        final store = SyncReceiptStore(db);
        for (final outcome in [
          SyncExchangeOutcome.clean,
          SyncExchangeOutcome.failed,
        ]) {
          await store.recordExchangeOutcome(
            peerId: 'desktop',
            epoch: 'e',
            outcome: outcome,
            requested: 0,
            accounted: 0,
          );
        }
        tester.view.physicalSize = const Size(412, 914);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              appLockServiceProvider.overrideWithValue(testAppLockService()),
              reminderPlatformProvider.overrideWithValue(
                FakeReminderPlatform(),
              ),
              mobileSyncClientProvider.overrideWithValue(
                _FakeMobileSyncClient(
                  db,
                  const MobileSyncStatus(
                    paired: true,
                    peerId: 'desktop',
                    epoch: 'e',
                  ),
                ),
              ),
            ],
            child: const LocusMobileApp(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Last sync failed'), findsOneWidget);
        expect(find.textContaining('Last clean sync'), findsOneWidget);
        expect(find.textContaining('0 changes need attention'), findsNothing);
        expect(find.textContaining('no sync yet'), findsNothing);
        expect(find.text('Review'), findsNothing);
        await tester.tap(find.text('Retry'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Sync complete'), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 1));
        await db.close();
      }
    },
  );

  Future<void> closeMobile(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 1));
    await db.close();
  }

  Future<void> openMobile(
    WidgetTester tester, {
    _FakeMobileSyncClient? client,
    MobileSyncStatusSnapshot? snapshot,
  }) async {
    tester.view.physicalSize = const Size(460, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          appLockServiceProvider.overrideWithValue(testAppLockService()),
          reminderPlatformProvider.overrideWithValue(FakeReminderPlatform()),
          attachmentServiceProvider.overrideWith(
            (_) async => AttachmentService(db, _FakeAttachmentStore()),
          ),
          mobileSyncClientProvider.overrideWithValue(
            client ?? _FakeMobileSyncClient(db),
          ),
          if (snapshot != null)
            mobileSyncStatusProvider.overrideWith((_) async => snapshot),
        ],
        child: const LocusMobileApp(),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  for (final scenario in [
    (SyncExchangeOutcome.clean, 0, false, 'Saved on this device', null),
    (
      SyncExchangeOutcome.partial,
      0,
      false,
      'Sync partial — more to transfer',
      'Sync',
    ),
    (
      SyncExchangeOutcome.attention,
      1,
      false,
      '1 change needs attention',
      'Review',
    ),
    (SyncExchangeOutcome.failed, 0, false, 'Last sync failed', 'Retry'),
    (null, 0, true, 'Pairing needs repair', null),
  ]) {
    testWidgets('Today shows ${scenario.$4}', (tester) async {
      try {
        await openMobile(
          tester,
          snapshot: MobileSyncStatusSnapshot(
            paired: !scenario.$3,
            host: 'desktop',
            pendingEdits: 2,
            attention: scenario.$2,
            lastClean: scenario.$3 ? null : DateTime(2027, 1, 1, 9),
            lastAttempt: null,
            errorCode: null,
            exchangeOutcome: scenario.$1,
            continuationCursor: null,
            needsRepair: scenario.$3,
            peerUpdateNeeded: false,
            reconciliation: 0,
          ),
        );
        expect(find.textContaining(scenario.$4), findsOneWidget);
        if (scenario.$5 != null) {
          expect(find.widgetWithText(TextButton, scenario.$5!), findsOneWidget);
        }
      } finally {
        await closeMobile(tester);
      }
    });
  }

  testWidgets(
    'manual pairing waits for confirmation before submitting the code',
    (tester) async {
      final client = _FakeMobileSyncClient(db);
      try {
        await openMobile(tester, client: client);
        await tester.tap(find.text('Sync'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        final fields = find.byType(TextField);
        await tester.enterText(fields.at(0), 'desktop.local');
        await tester.enterText(fields.at(1), '1234567890');
        final submit = find.text('Pair with entered details');
        await tester.ensureVisible(submit);
        await tester.tap(submit);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(client.submittedCode, isNull);
        expect(find.text('Is this your desktop?'), findsOneWidget);
        await tester.tap(find.text('They match'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(client.submittedCode, '1234567890');
      } finally {
        await closeMobile(tester);
      }
    },
  );

  testWidgets('deferring first-run backups leaves a setup action', (
    tester,
  ) async {
    DatabaseSecurity.setRuntimeEncryption(true);
    addTearDown(DatabaseSecurity.reset);
    try {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            backupEncryptionServiceProvider.overrideWithValue(
              _UnconfiguredBackup(),
            ),
          ],
          child: const MaterialApp(home: Scaffold(body: BackupSetupCard())),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Set up backups'), findsWidgets);
      await tester.tap(find.text('Later'));
      await tester.pumpAndSettle();
      expect(find.text('Backup setup needed'), findsOneWidget);
      expect(await db.getSetting(AppDatabase.backupSetupLaterKey), '1');
    } finally {
      await closeMobile(tester);
    }
  });

  final eventDay = DateTime(2027, 1, 4, 8);
  final storedStart = DateTime(2027, 1, 3, 23);
  final storedEnd = storedStart.add(const Duration(hours: 1));

  void pinEventDay() {
    final originalClock = AppClock.now;
    AppClock.now = () => eventDay;
    addTearDown(() => AppClock.now = originalClock);
  }

  Future<String> insertFloatingCall(DateTime displayedStart) async {
    final floating =
        '${storedStart.millisecondsSinceEpoch ~/ 1000}|'
        '${FloatingTime.civil(displayedStart)}';
    await db
        .into(db.events)
        .insert(
          EventsCompanion.insert(
            id: 'call',
            title: 'Call',
            startTime: storedStart,
            endTime: Value(storedEnd),
            floatingStart: Value(floating),
          ),
        );
    return floating;
  }

  Future<void> openEventEditor(WidgetTester tester, String title) async {
    await tester.tap(find.text(title));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(AlertDialog), findsOneWidget);
  }

  for (final floating in [true, false]) {
    testWidgets('the event editor describes time zones (floating=$floating)', (
      tester,
    ) async {
      pinEventDay();
      try {
        if (floating) {
          await insertFloatingCall(DateTime(2027, 1, 4, 9));
        } else {
          await db
              .into(db.events)
              .insert(
                EventsCompanion.insert(
                  id: 'call',
                  title: 'Call',
                  startTime: DateTime(2027, 1, 4, 9),
                ),
              );
        }
        await openMobile(tester);
        await openEventEditor(tester, 'Call');
        final localNote = find.textContaining('keeps its local time');
        final fixedNote = find.textContaining('fixed instant');
        void expectTimedNote() {
          expect(localNote, floating ? findsOneWidget : findsNothing);
          expect(fixedNote, floating ? findsNothing : findsOneWidget);
        }

        expectTimedNote();
        await tester.tap(find.text('All day'));
        await tester.pump();
        expect(localNote, findsNothing);
        expect(fixedNote, findsNothing);
        await tester.tap(find.text('All day'));
        await tester.pump();
        expectTimedNote();
      } finally {
        await closeMobile(tester);
      }
    });
  }

  Future<void> expectStoredCallTimes(String floating) async {
    final row = await db.select(db.events).getSingle();
    expect(row.title, 'Call Sam');
    expect(row.startTime, storedStart);
    expect(row.endTime, storedEnd);
    expect(row.floatingStart, floating);
  }

  testWidgets('renaming a projected mobile event preserves stored times', (
    tester,
  ) async {
    pinEventDay();
    try {
      final floating = await insertFloatingCall(DateTime(2027, 1, 4, 9));
      await openMobile(tester);
      await openEventEditor(tester, 'Call');
      final dialog = find.byType(AlertDialog);
      final displayedTime = find.descendant(
        of: dialog,
        matching: find.textContaining('9:00 AM'),
      );
      expect(displayedTime, findsOneWidget);
      final titleField = find.widgetWithText(TextField, 'Title');
      await tester.enterText(titleField, 'Call Sam');
      await tester.tap(find.widgetWithText(FilledButton, 'Save'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await expectStoredCallTimes(floating);
      await openEventEditor(tester, 'Call Sam');
      expect(displayedTime, findsOneWidget);
    } finally {
      await closeMobile(tester);
    }
  });

  testWidgets('renaming a projected desktop event preserves subminute times', (
    tester,
  ) async {
    pinEventDay();
    tester.view.physicalSize = const Size(1000, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    try {
      final floating = await insertFloatingCall(DateTime(2027, 1, 4, 9, 0, 25));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            attachmentServiceProvider.overrideWith(
              (_) async => AttachmentService(db, _FakeAttachmentStore()),
            ),
          ],
          child: const MaterialApp(home: EventsPage()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Edit event'));
      await tester.pumpAndSettle();
      expect(find.text('Edit Event'), findsOneWidget);
      final titleField = find.widgetWithText(TextField, 'Event Title*');
      await tester.enterText(titleField, 'Call Sam');
      await tester.tap(find.widgetWithText(FilledButton, 'Update Event'));
      await tester.pumpAndSettle();
      expect(find.text('Edit Event'), findsNothing);
      await expectStoredCallTimes(floating);
    } finally {
      await closeMobile(tester);
    }
  });

  MobileSyncStatusSnapshot pairedSnapshot({
    bool capabilitiesKnown = false,
    bool olderDesktop = false,
    int attention = 0,
  }) => MobileSyncStatusSnapshot(
    paired: true,
    host: 'desktop',
    peerId: 'desktop',
    epoch: 'current',
    pendingEdits: 0,
    attention: attention,
    lastClean: null,
    lastAttempt: null,
    errorCode: null,
    exchangeOutcome: attention > 0 ? SyncExchangeOutcome.attention : null,
    continuationCursor: null,
    needsRepair: false,
    peerUpdateNeeded: olderDesktop,
    reconciliation: 0,
    capabilitiesKnown: capabilitiesKnown,
    receiptsUnsupported: olderDesktop,
    completionSlotsSupported: capabilitiesKnown ? !olderDesktop : null,
    recurrenceSpecMissing: olderDesktop,
  );

  for (final (label, known, older) in [
    ('older desktop', true, true),
    ('unknown capabilities', false, false),
    ('fully supported desktop', true, false),
  ]) {
    testWidgets('Today shows the correct warnings for $label', (tester) async {
      try {
        await openMobile(
          tester,
          snapshot: pairedSnapshot(
            capabilitiesKnown: known,
            olderDesktop: older,
          ),
        );
        for (final warning in [
          'does not confirm individual changes',
          'does not support completion slots',
          'Rich recurrence edits will stay on this device',
        ]) {
          expect(
            find.textContaining(warning),
            older ? findsOneWidget : findsNothing,
          );
        }
        expect(
          find.textContaining('Desktop capabilities unavailable'),
          known ? findsNothing : findsOneWidget,
        );
      } finally {
        await closeMobile(tester);
      }
    });
  }

  testWidgets(
    'Review discards only the selected rejection in the current pairing',
    (tester) async {
      final store = SyncReceiptStore(db);
      try {
        await db
            .into(db.todoItems)
            .insert(
              TodoItemsCompanion.insert(
                id: 't1',
                title: 'Keep this task',
                createdAt: eventDay,
              ),
            );
        for (final (epoch, entityId) in [
          ('current', 't1'),
          ('previous', 't2'),
        ]) {
          await store.holdForPeerUpgrade('desktop', epoch, {
            'changeId': 'c1',
            'entityType': 'todo',
            'entityId': entityId,
            'operation': 'upsert',
          });
        }
        await openMobile(
          tester,
          client: _FakeMobileSyncClient(
            db,
            const MobileSyncStatus(
              paired: true,
              peerId: 'desktop',
              epoch: 'current',
            ),
          ),
          snapshot: pairedSnapshot(attention: 1),
        );
        await tester.tap(find.widgetWithText(TextButton, 'Review'));
        await tester.pump();
        await tester.pumpAndSettle();
        expect(find.text('Changes needing attention'), findsOneWidget);
        expect(find.text('todo t1'), findsOneWidget);
        expect(find.text('todo t2'), findsNothing);
        expect(find.textContaining('peer_upgrade'), findsOneWidget);
        await tester.tap(find.widgetWithText(TextButton, 'Discard'));
        await tester.pumpAndSettle();
        expect(find.text('Nothing is waiting for review.'), findsOneWidget);
        expect(
          await store.openRejections(peerId: 'desktop', epoch: 'current'),
          isEmpty,
        );
        expect(
          (await store.openRejections(
            peerId: 'desktop',
            epoch: 'previous',
          )).single.entityId,
          't2',
        );
        final discarded = await db
            .customSelect(
              "SELECT resolution_kind FROM sync_rejected_changes "
              "WHERE peer_id = 'desktop' AND epoch = 'current' AND change_id = 'c1'",
            )
            .getSingle();
        expect(discarded.read<String>('resolution_kind'), 'discarded');
        expect(
          (await db.select(db.todoItems).getSingle()).title,
          'Keep this task',
        );
      } finally {
        await closeMobile(tester);
      }
    },
  );

  testWidgets('the event editor keeps an imported monthly weekday rule', (
    tester,
  ) async {
    final originalClock = AppClock.now;
    AppClock.now = () => DateTime(2027, 1, 4, 8);
    addTearDown(() => AppClock.now = originalClock);
    final spec = RecurrenceSpec.encodeMonthlyWeekday(
      ordinal: 1,
      weekday: DateTime.monday,
    );
    try {
      await db
          .into(db.events)
          .insert(
            EventsCompanion.insert(
              id: 'monthly',
              title: 'First Monday',
              startTime: DateTime(2027, 1, 4, 9),
              recurrenceRule: const Value('monthly'),
              recurrenceSpec: Value(spec),
            ),
          );
      await openMobile(tester);
      await tester.tap(find.text('First Monday'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('Save'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect((await db.select(db.events).getSingle()).recurrenceSpec, spec);
    } finally {
      await closeMobile(tester);
    }
  });

  testWidgets(
    'Today follows the saved civil day when an instant maps to yesterday',
    (tester) async {
      final originalClock = AppClock.now;
      AppClock.now = () => DateTime(2027, 1, 4, 8);
      addTearDown(() => AppClock.now = originalClock);
      final stored = DateTime(2027, 1, 3, 23);
      try {
        await db
            .into(db.events)
            .insert(
              EventsCompanion.insert(
                id: 'floating',
                title: 'Morning call',
                startTime: stored,
                floatingStart: Value(
                  '${stored.millisecondsSinceEpoch ~/ 1000}|${FloatingTime.civil(DateTime(2027, 1, 4, 9))}',
                ),
              ),
            );
        await openMobile(tester);
        expect(find.text('Morning call'), findsOneWidget);
        expect(find.textContaining('9:00'), findsWidgets);
      } finally {
        await closeMobile(tester);
      }
    },
  );

  testWidgets('Review recovers untouched items only for the current pairing', (
    tester,
  ) async {
    try {
      for (final peer in ['current', 'other']) {
        final stamp = peer == 'other' ? 2 : 1;
        await db.addTodoItem('Task $peer', null, id: peer);
        await db.customStatement(
          "INSERT INTO snapshot_session(snapshot_id,peer_id,epoch,phase,created_at,updated_at) VALUES(?,?,'e','upload',?,?)",
          [peer, peer, stamp, stamp],
        );
        await db.customStatement(
          "INSERT INTO snapshot_item(snapshot_id,change_id,ordinal,payload_json,disposition,entity_type,entity_id,updated_at) VALUES(?,?,0,?,'review','todo',?,1)",
          [
            peer,
            peer,
            jsonEncode({
              'entityType': 'todo',
              'entityId': peer,
              'operation': 'upsert',
              'payload': {'id': peer, 'title': 'Task $peer'},
            }),
            peer,
          ],
        );
      }
      tester.view.physicalSize = const Size(900, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            appLockServiceProvider.overrideWithValue(testAppLockService()),
            reminderPlatformProvider.overrideWithValue(FakeReminderPlatform()),
            mobileSyncClientProvider.overrideWith(
              (ref) => _FakeMobileSyncClient(
                db,
                const MobileSyncStatus(
                  paired: true,
                  peerId: 'current',
                  epoch: 'e',
                ),
              ),
            ),
          ],
          child: const LocusMobileApp(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.widgetWithText(TextButton, 'Review').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final dialog = find.byType(AlertDialog);
      expect(
        find.descendant(of: dialog, matching: find.text('Task current')),
        findsOneWidget,
      );
      expect(
        find.descendant(of: dialog, matching: find.text('Task other')),
        findsNothing,
      );
      await tester.tap(find.text('Recover all undecided'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      final approved = await db
          .customSelect(
            "SELECT snapshot_id FROM snapshot_item WHERE disposition='approved_upload'",
          )
          .get();
      expect(approved.map((r) => r.read<String>('snapshot_id')), ['current']);
      expect(await db.getTodoItem('other'), isNotNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1));
      await db.close();
    }
  });

  group('event reminders on the phone', () {
    late FakeReminderPlatform platform;

    setUp(() => platform = FakeReminderPlatform());
    tearDown(() => AppClock.now = DateTime.now);

    Future<void> pumpApp(WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            appLockServiceProvider.overrideWithValue(testAppLockService()),
            reminderPlatformProvider.overrideWithValue(platform),
            mobileSyncClientProvider.overrideWith(
              (ref) => _FakeMobileSyncClient(db),
            ),
          ],
          child: const LocusMobileApp(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    Future<void> closeApp(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1));
      await db.close();
    }

    Future<void> openCapture(WidgetTester tester, String title) async {
      await tester.tap(find.byTooltip('Quick capture'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.enterText(
        find.descendant(
          of: find.byType(BottomSheet),
          matching: find.byType(TextField),
        ),
        title,
      );
    }

    testWidgets('capture refuses a reminder time that has passed', (
      tester,
    ) async {
      try {
        await pumpApp(tester);
        await openCapture(tester, 'Call mum');

        // The event starts now, so a reminder 5 minutes before it is gone.
        await tester.tap(find.text('5 min before'));
        await tester.pump();
        await tester.tap(find.text('Save locally'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.textContaining('already passed'), findsOneWidget);
        expect(await db.select(db.events).get(), isEmpty);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('capture without a reminder saves a plain event', (
      tester,
    ) async {
      try {
        await pumpApp(tester);
        await openCapture(tester, 'Call mum');

        await tester.tap(find.text('Save locally'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        final events = await db.select(db.events).get();
        expect(events, hasLength(1));
        expect(events.single.title, 'Call mum');
        expect(events.single.hasReminder, isFalse);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('Today marks an event that has a reminder', (tester) async {
      AppClock.now = () => DateTime(2026, 10, 28, 8);
      try {
        await db
            .into(db.events)
            .insert(
              EventsCompanion.insert(
                id: 'e1',
                title: 'Dentist',
                startTime: DateTime(2026, 10, 28, 9),
                hasReminder: const Value(true),
              ),
            );
        await pumpApp(tester);
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('Dentist'), findsOneWidget);
        expect(
          find.byIcon(Icons.notifications_active_outlined),
          findsOneWidget,
        );
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('exact reminder timing can be turned off', (tester) async {
      try {
        await pumpApp(tester);
        await tester.tap(find.text('Sync'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('Exact reminder timing'), findsOneWidget);
        await tester.tap(find.text('Exact reminder timing'));
        await tester.pump();

        expect(platform.exactAlarmsEnabledRequests, <bool>[false]);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 1));
        await db.close();
      }
    });

    testWidgets('opening the app plans the stored reminders', (tester) async {
      AppClock.now = () => DateTime(2026, 10, 28, 8);
      try {
        await db
            .into(db.events)
            .insert(
              EventsCompanion.insert(
                id: 'e1',
                title: 'Dentist',
                startTime: DateTime(2026, 10, 28, 9),
                hasReminder: const Value(true),
              ),
            );
        await pumpApp(tester);
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );

        expect(platform.replaced, isNotEmpty);
        expect(platform.replaced.last.single.title, 'Dentist');
      } finally {
        await closeApp(tester);
      }
    });
  });

  group('Android MVP gaps', () {
    tearDown(() => AppClock.now = DateTime.now);

    Future<void> pumpApp(WidgetTester tester) async {
      tester.view.physicalSize = const Size(800, 1600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            appLockServiceProvider.overrideWithValue(testAppLockService()),
            mobileSyncClientProvider.overrideWith(
              (ref) => _FakeMobileSyncClient(db),
            ),
            attachmentServiceProvider.overrideWith(
              (ref) async => AttachmentService(db, _FakeAttachmentStore()),
            ),
            notificationServiceProvider.overrideWithValue(
              NotificationService(
                showOverride: ({required title, required body}) async {},
              ),
            ),
          ],
          child: const LocusMobileApp(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }

    Future<void> closeApp(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1));
      await db.close();
    }

    testWidgets('Today shows the current occurrence of a recurring event', (
      tester,
    ) async {
      AppClock.now = () => DateTime(2026, 10, 28, 8);
      try {
        await db
            .into(db.events)
            .insert(
              EventsCompanion.insert(
                id: 'standup',
                title: 'Standup',
                startTime: DateTime(2026, 10, 26, 9),
                recurrenceRule: const Value('daily'),
              ),
            );
        await pumpApp(tester);

        expect(find.text('Standup'), findsOneWidget);
        expect(find.textContaining('Daily'), findsOneWidget);
        expect(find.byIcon(Icons.repeat), findsOneWidget);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('event actions stay clear of the form with the keyboard open', (
      tester,
    ) async {
      AppClock.now = () => DateTime(2026, 10, 28, 8);
      try {
        await db
            .into(db.events)
            .insert(
              EventsCompanion.insert(
                id: 'daily',
                title: 'Standup',
                startTime: DateTime(2026, 10, 26, 9),
                recurrenceRule: const Value('daily'),
              ),
            );
        await db
            .into(db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                id: 'file',
                eventId: const Value('daily'),
                kind: 'file',
                displayName: 'agenda.txt',
                mimeType: 'text/plain',
                sizeBytes: 54,
                sha256: 'a' * 64,
                createdAt: AppClock.now(),
                updatedAt: AppClock.now(),
              ),
            );
        await pumpApp(tester);
        tester.view.physicalSize = const Size(412, 914);
        await tester.pump();
        await tester.tap(find.text('Standup'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.byType(TextField).last);
        tester.view.viewInsets = const FakeViewPadding(bottom: 336);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Attachments (1)'), findsOneWidget);
        final skip = find.text('Skip this occurrence');
        await tester.ensureVisible(skip);
        await tester.pump();
        expect(skip.hitTestable(), findsOneWidget);
        for (final label in ['Delete', 'Cancel', 'Save']) {
          final action = find.text(label);
          expect(action.hitTestable(), findsOneWidget);
          expect(
            tester.getBottomLeft(skip).dy,
            lessThan(tester.getTopLeft(action).dy),
          );
          expect(tester.getBottomLeft(action).dy, lessThan(914 - 336));
        }
        await tester.tap(find.text('Save'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Edit event'), findsNothing);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('skipping a later event occurrence keeps the first', (
      tester,
    ) async {
      AppClock.now = () => DateTime(2026, 10, 28, 8);
      try {
        await db
            .into(db.events)
            .insert(
              EventsCompanion.insert(
                id: 'standup',
                title: 'Standup',
                startTime: DateTime(2026, 10, 26, 9),
                recurrenceRule: const Value('daily'),
              ),
            );
        await pumpApp(tester);
        await tester.tap(find.text('Standup'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('Skip this occurrence'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));

        final event = await db.select(db.events).getSingle();
        expect(event.recurrenceExceptions, '["2026-10-28"]');
        expect(event.startTime, DateTime(2026, 10, 26, 9));
        expect(find.text('Standup'), findsNothing);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('upcoming days can be browsed and habits toggled', (
      tester,
    ) async {
      AppClock.now = () => DateTime(2026, 10, 28, 8);
      try {
        await db
            .into(db.habits)
            .insert(
              HabitsCompanion.insert(
                id: 'h1',
                name: 'Read',
                createdAt: DateTime(2026, 10, 1),
              ),
            );
        await db
            .into(db.events)
            .insert(
              EventsCompanion.insert(
                id: 'e2',
                title: 'Planning',
                startTime: DateTime(2026, 10, 29, 9),
              ),
            );
        await pumpApp(tester);

        // Tomorrow is not on the agenda until its chip is selected.
        expect(find.text('Planning'), findsNothing);

        await tester.tap(find.byKey(const ValueKey('agenda-day-1')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Planning'), findsOneWidget);
        expect(find.text('Habits on Thu 29 Oct'), findsOneWidget);

        await tester.ensureVisible(find.byKey(const ValueKey('habit-h1')));
        await tester.tap(find.byKey(const ValueKey('habit-h1')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        // A future day cannot be ticked.
        expect(await db.select(db.habitLogs).get(), isEmpty);

        // Return to today and tick it there.
        await tester.tap(find.byKey(const ValueKey('agenda-day-0')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        await tester.ensureVisible(find.byKey(const ValueKey('habit-h1')));
        await tester.tap(find.byKey(const ValueKey('habit-h1')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        final logs = await db.select(db.habitLogs).get();
        expect(logs, hasLength(1));
        expect(logs.single.habitId, 'h1');
        expect(logs.single.date, DateTime(2026, 10, 28));
        expect(logs.single.completed, isTrue);

        // Tapping the same day again clears the log.
        await tester.tap(find.byKey(const ValueKey('habit-h1')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(await db.select(db.habitLogs).get(), isEmpty);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('day navigation moves to yesterday and back to today', (
      tester,
    ) async {
      try {
        AppClock.now = () => DateTime(2026, 10, 28, 8);
        await pumpApp(tester);

        await tester.tap(find.byTooltip('Previous day'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Yesterday'), findsOneWidget);
        expect(find.text('Agenda for Tue 27 Oct'), findsOneWidget);

        await tester.tap(find.widgetWithText(TextButton, 'Today'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Your agenda'), findsOneWidget);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('quick capture starts on the viewed day', (tester) async {
      try {
        AppClock.now = () => DateTime(2026, 10, 28, 8);
        await pumpApp(tester);

        await tester.tap(find.byTooltip('Previous day'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tap(find.byTooltip('Quick capture'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.textContaining('Tue 27 Oct, 9:00'), findsOneWidget);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('quick capture previews and saves a natural-language event', (
      tester,
    ) async {
      try {
        AppClock.now = () => DateTime(2026, 10, 28, 8);
        await pumpApp(tester);
        await tester.tap(find.byTooltip('Quick capture'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.enterText(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.byType(TextField),
          ),
          'Team standup tomorrow 9am',
        );
        await tester.pump();

        expect(find.byType(QuickAddPreview), findsOneWidget);
        expect(find.textContaining('Thu 29 Oct, 9:00'), findsWidgets);

        await tester.tap(find.text('Save locally'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        final events = await db.select(db.events).get();
        expect(events.single.title, 'Team standup');
        expect(events.single.startTime, DateTime(2026, 10, 29, 9));
        expect(events.single.allDay, isFalse);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('quick capture saves a recurring task with priority', (
      tester,
    ) async {
      try {
        AppClock.now = () => DateTime(2026, 10, 28, 8);
        await pumpApp(tester);
        await tester.tap(find.byTooltip('Quick capture'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.text('Task'),
          ),
        );
        await tester.pump();
        await tester.enterText(
          find.descendant(
            of: find.byType(BottomSheet),
            matching: find.byType(TextField),
          ),
          'Review draft every Monday !',
        );
        await tester.pump();

        expect(find.text('Weekly'), findsOneWidget);
        expect(find.text('Low priority'), findsOneWidget);

        await tester.tap(find.text('Save locally'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        final tasks = await db.select(db.todoItems).get();
        expect(tasks.single.title, 'Review draft');
        expect(tasks.single.dueDate, DateTime(2026, 11, 2));
        expect(tasks.single.recurrenceRule, 'weekly');
        expect(tasks.single.priority, 1);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('swiping changes the viewed day', (tester) async {
      try {
        AppClock.now = () => DateTime(2026, 10, 28, 8);
        await pumpApp(tester);

        await tester.fling(
          find.text('Your agenda'),
          const Offset(-300, 0),
          1000,
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Tomorrow'), findsWidgets);
        expect(find.text('Agenda for Thu 29 Oct'), findsOneWidget);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('a habit can be edited and deleted with Undo', (tester) async {
      try {
        await db
            .into(db.habits)
            .insert(
              HabitsCompanion.insert(
                id: 'h1',
                name: 'Read',
                createdAt: DateTime(2026, 10, 1),
              ),
            );
        AppClock.now = () => DateTime(2026, 10, 28, 8);
        await pumpApp(tester);
        await tester.ensureVisible(find.byKey(const ValueKey('habit-h1')));

        await tester.tap(find.byTooltip('Habit actions'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('Edit'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.enterText(
          find.byKey(const ValueKey('habit-name')),
          'Read more',
        );
        await tester.tap(find.text('Save'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect((await db.select(db.habits).get()).single.name, 'Read more');

        await tester.ensureVisible(find.byKey(const ValueKey('habit-h1')));
        await tester.tap(find.byTooltip('Habit actions'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('Delete'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(await db.select(db.habits).get(), isEmpty);

        await tester.tap(find.text('Undo'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect((await db.select(db.habits).get()).single.name, 'Read more');
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('the phone can create a habit locally', (tester) async {
      try {
        await pumpApp(tester);

        await tester.ensureVisible(find.text('New habit'));
        await tester.tap(find.text('New habit'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.enterText(
          find.byKey(const ValueKey('habit-name')),
          'Stretch',
        );
        await tester.tap(find.text('Create'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        final habits = await db.select(db.habits).get();
        expect(habits, hasLength(1));
        expect(habits.single.name, 'Stretch');
        expect(find.text('Stretch'), findsOneWidget);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('a task can be deleted and restored', (tester) async {
      try {
        await db.addTodoItem('Buy milk', null);
        await pumpApp(tester);

        await tester.tap(find.text('Tasks'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Buy milk'), findsOneWidget);

        await tester.tap(find.byIcon(Icons.more_vert));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.tap(find.text('Delete'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(await db.select(db.todoItems).get(), isEmpty);
        expect(find.text('Undo'), findsOneWidget);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('editing a task keeps its notes, dates and metadata', (
      tester,
    ) async {
      AppClock.now = () => DateTime(2026, 11, 1, 8);
      try {
        // A past reminder is preserved by the edit but arms no timer, so the
        // widget test does not end with a scheduled callback still pending.
        final reminderAt = DateTime(2026, 10, 31, 9);
        await db.addTodoItem(
          'Prepare report',
          DateTime(2026, 11, 3, 17),
          notes: 'Collect numbers',
          startDate: DateTime(2026, 11, 1, 9),
          priority: 3,
          tags: '["work"]',
          reminderAt: reminderAt,
        );
        await pumpApp(tester);

        await tester.tap(find.text('Tasks'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        await tester.tap(find.text('Prepare report'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        await tester.enterText(
          find.byType(TextField).first,
          'Prepare final report',
        );
        await tester.tap(find.text('Save'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        final task = await db.select(db.todoItems).getSingle();
        expect(task.title, 'Prepare final report');
        expect(task.notes, 'Collect numbers');
        expect(task.startDate, DateTime(2026, 11, 1, 9));
        expect(task.dueDate, DateTime(2026, 11, 3, 17));
        expect(task.priority, 3);
        expect(task.tags, '["work"]');
        expect(task.reminderAt, reminderAt);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('subtasks and unscheduled tasks are shown distinctly', (
      tester,
    ) async {
      try {
        final parentId = await db.addTodoItem(
          'Plan week',
          DateTime(2026, 11, 2),
        );
        await db.addTodoItem('Pick goals', null, parentId: parentId);
        await pumpApp(tester);

        await tester.tap(find.text('Tasks'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(find.text('Plan week'), findsOneWidget);
        expect(find.text('Pick goals'), findsOneWidget);
        expect(find.byIcon(Icons.subdirectory_arrow_right), findsOneWidget);
        expect(find.textContaining('Unscheduled'), findsOneWidget);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('diary keeps the draft date over midnight', (tester) async {
      final first = DateTime(2026, 10, 28);
      final second = DateTime(2026, 10, 29);
      AppClock.now = () => DateTime(2026, 10, 28, 23, 59, 59);
      try {
        await DiaryRepository(
          db,
        ).save(date: second, mood: 3, content: 'already synced to Thursday');
        await pumpApp(tester);
        await tester.tap(find.text('Diary'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.enterText(find.byType(TextField), 'Wednesday draft');
        AppClock.now = () => DateTime(2026, 10, 29, 0, 0);
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        final wednesday = await db.entryForDate(first);
        final thursday = await db.entryForDate(second);
        expect(
          [wednesday?.content, thursday?.content],
          ['Wednesday draft', 'already synced to Thursday'],
        );
      } finally {
        await closeApp(tester);
      }
    });
    testWidgets('a diary entry is saved without tapping Save', (tester) async {
      AppClock.now = () => DateTime(2026, 10, 28, 8);
      try {
        await pumpApp(tester);

        await tester.tap(find.text('Diary'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.enterText(find.byType(TextField), 'A quiet day');

        // Longer than the autosave debounce, plus time for the database write.
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        final entries = await db.select(db.diaryEntries).get();
        await tester.pump();
        expect(entries, hasLength(1));
        expect(entries.single.content, 'A quiet day');
        expect(find.textContaining('Saved at'), findsOneWidget);
      } finally {
        await closeApp(tester);
      }
    });

    testWidgets('an event can be moved to another day', (tester) async {
      AppClock.now = () => DateTime(2026, 10, 28, 8);
      try {
        await db
            .into(db.events)
            .insert(
              EventsCompanion.insert(
                id: 'e1',
                title: 'Dentist',
                startTime: DateTime(2026, 10, 28, 9),
              ),
            );
        await pumpApp(tester);

        await tester.tap(find.text('Dentist'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text('Edit event'), findsOneWidget);

        await tester.tap(find.byIcon(Icons.schedule));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('15'));
        await tester.pump();
        await tester.tap(find.text('OK'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('OK'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await tester.tap(find.text('Save'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        final events = await db.select(db.events).get();
        expect(events.single.startTime.day, 15);
        expect(events.single.title, 'Dentist');
      } finally {
        await closeApp(tester);
      }
    });
  });
}
