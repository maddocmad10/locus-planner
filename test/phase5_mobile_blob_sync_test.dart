import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/services/attachments/attachment_crypto.dart';
import 'package:locus_planner/core/services/attachments/attachment_store.dart';
import 'package:locus_planner/core/services/attachments/attachment_service.dart';
import 'package:locus_planner/core/utils/app_clock.dart';
import 'package:locus_planner/core/services/sync_receipt_store.dart';
import 'package:locus_planner/core/services/undo_service.dart';
import 'package:locus_planner/core/services/attachments/attachment_types.dart';
import 'package:locus_planner/features/tasks/data/task_metadata.dart';
import 'package:locus_planner/core/services/lan_sync_server.dart';
import 'package:locus_planner/features/mobile/data/mobile_sync_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'helpers/test_tls_identity.dart';

class _MemoryTokenStore implements SyncTokenStore {
  String? token;

  @override
  Future<String?> read() async => token;

  @override
  Future<void> write(String value) async => token = value;

  @override
  Future<void> delete() async => token = null;
}

class _PhoneStore extends AttachmentStore {
  _PhoneStore({required super.root, required super.crypto});
  bool over = false;
  @override
  Future<int> totalBlobBytes() async =>
      over ? AttachmentRules.phoneCacheCapBytes + 1 : super.totalBlobBytes();
}

void main() {
  late List<String> features;
  late bool unavailable;
  late bool desktopUnavailable;
  late AppDatabase desktop;
  late AppDatabase phone;
  late AttachmentStore desktopStore;
  late _PhoneStore phoneStore;
  late Directory desktopRoot;
  late Directory phoneRoot;
  late LanSyncServer server;
  late MobileSyncClient client;

  setUp(() async {
    unavailable = false;
    desktopUnavailable = false;
    SharedPreferences.setMockInitialValues({});
    desktop = AppDatabase.forTesting(NativeDatabase.memory());
    phone = AppDatabase.forTesting(NativeDatabase.memory());
    await desktop.ensureDeviceIdentity();
    await phone.ensureDeviceIdentity();

    desktopRoot = await Directory.systemTemp.createTemp('locus-desktop-blobs-');
    phoneRoot = await Directory.systemTemp.createTemp('locus-phone-blobs-');
    desktopStore = AttachmentStore(
      root: desktopRoot,
      crypto: AttachmentCrypto(
        Uint8List.fromList(List.generate(32, (index) => index)),
      ),
    );
    phoneStore = _PhoneStore(
      root: phoneRoot,
      crypto: AttachmentCrypto(
        Uint8List.fromList(List.generate(32, (index) => 255 - index)),
      ),
    );
    await desktopStore.ensureLayout();
    await phoneStore.ensureLayout();

    features = [...LanSyncServer.features];
    server = LanSyncServer(
      desktop,
      advertisedFeatures: features,
      listenPort: 0,
      discoveryPort: null,
      identityLoader: () async => testTlsIdentity,
      blobStoreLoader: () async {
        if (desktopUnavailable) throw StateError('desktop storage unavailable');
        return desktopStore;
      },
    );
    await server.start();

    client = MobileSyncClient(
      phone,
      tokenStore: _MemoryTokenStore(),
      storeLoader: () async {
        if (unavailable) throw StateError('local store unavailable');
        return phoneStore;
      },
    );
    await client.pair(
      host: '127.0.0.1:${server.boundPort}',
      code: server.pairingCode!,
      fingerprint: testTlsFingerprint,
    );
  });

  tearDown(() async {
    await server.stop();
    await desktop.close();
    await phone.close();
    await desktopRoot.delete(recursive: true);
    await phoneRoot.delete(recursive: true);
  });

  Future<String> attach(
    AppDatabase db,
    AttachmentStore store,
    String todoId,
    String name,
    String text,
  ) async {
    final bytes = Uint8List.fromList(utf8.encode(text));
    final hash = await store.putBytes(bytes);
    final now = DateTime(2026, 11, 7);
    await db
        .into(db.attachments)
        .insert(
          AttachmentsCompanion.insert(
            id: 'attachment-$name',
            todoId: Value(todoId),
            kind: 'file',
            displayName: name,
            mimeType: 'text/plain',
            sizeBytes: bytes.length,
            sha256: hash,
            createdAt: now,
            updatedAt: now,
          ),
        );
    return hash;
  }

  test('explicit download failure must not erase missing upload', () async {
    await phone.setSetting('attachments.download_policy', 'manual');
    await client.syncNow();
    final id = await phone.addTodoItem('phone', null);
    final h = await attach(phone, phoneStore, id, 'missing.txt', 'body');
    await phone.customStatement(
      "INSERT INTO attachment_blobs (sha256,size_bytes,state) VALUES (?,4,'present')",
      [h],
    );
    await phoneStore.blobFile(h).delete();
    expect(await client.syncNow(), contains('attention'));
    expect(await client.downloadAttachment(h, kind: 'file'), isFalse);
    final unrelated = await phone.addTodoItem('still syncing', null);
    final message = await client.syncNow();
    expect(message, contains('attention'));
    expect(await desktopStore.hasBlob(h), isFalse);
    expect(await desktop.getTodoItem(unrelated), isNotNull);
    await phoneStore.putBytes(utf8.encode('body'));
    await client.syncNow();
    expect(await desktopStore.hasVerifiedBlob(h), isTrue);
  });
  test('manual policy repairs a damaged pinned download', () async {
    await phone.setSetting('attachments.download_policy', 'manual');
    final id = await desktop.addTodoItem('desktop', null);
    final h = await attach(desktop, desktopStore, id, 'missing.txt', 'body');
    await client.syncNow();
    await client.pinAttachment(h, true);
    await client.syncNow();
    await phoneStore.blobFile(h).writeAsBytes([1, 2]);
    final message = await client.syncNow();
    expect(await phoneStore.hasVerifiedBlob(h), isTrue, reason: message);
  });
  test('rollback does not suspend automatic sync with pending edits', () async {
    final clock = AppClock.now;
    addTearDown(() => AppClock.now = clock);
    await client.syncNow();
    final last = (await client.status()).lastSync!;
    AppClock.now = () => last.subtract(const Duration(days: 5));
    final id = await phone.addTodoItem('pending', null);
    final message = await client.syncIfDue();
    expect(message, isNotNull);
    expect(await desktop.getTodoItem(id), isNotNull);
    expect(await client.syncIfDue(), isNull);
  });
  test(
    'manual downloads do not suppress missing phone upload reporting',
    () async {
      await phone.setSetting('attachments.download_policy', 'manual');
      await client.syncNow();
      final id = await phone.addTodoItem('phone', null);
      final hash = await attach(phone, phoneStore, id, 'missing.txt', 'body');
      await phone.customStatement(
        "INSERT INTO attachment_blobs (sha256,size_bytes,state) VALUES (?,4,'present')",
        [hash],
      );
      await phoneStore.blobFile(hash).delete();
      final result = await client.syncNow();

      expect(result, contains('attention'));
      expect(await desktopStore.hasBlob(hash), isFalse);
      await phoneStore.putBytes(utf8.encode('body'));
      expect(await client.syncNow(), startsWith('Sync complete'));
      expect(await desktopStore.hasVerifiedBlob(hash), isTrue);
    },
  );
  test('healthy phone repairs a corrupted desktop under cap', () async {
    final id = await phone.addTodoItem('phone', null);
    final hash = await attach(phone, phoneStore, id, 'recover.txt', 'body');
    await client.syncNow();
    await desktopStore.blobFile(hash).writeAsBytes([1, 2, 3]);
    expect(await client.syncNow(), contains('1 files uploaded'));
    expect(await desktopStore.hasVerifiedBlob(hash), isTrue);
  });
  test('explicitly pinned files download even under manual policy', () async {
    await phone.setSetting('attachments.download_policy', 'manual');
    final id = await desktop.addTodoItem('desktop', null);
    final hash = await attach(desktop, desktopStore, id, 'keep.txt', 'body');
    await client.syncNow();
    expect(await phoneStore.hasBlob(hash), isFalse);
    await client.pinAttachment(hash, true);
    expect(await client.syncNow(), contains('1 downloaded'));
    expect(await phoneStore.hasVerifiedBlob(hash), isTrue);
    expect(
      (await phone.select(phone.attachmentBlobs).getSingle()).pinned,
      isTrue,
    );
    await client.pinAttachment(hash, false);
    expect(
      (await phone.select(phone.attachmentBlobs).getSingle()).pinned,
      isFalse,
    );
  });

  test('phone and desktop exchange metadata and blobs', () async {
    final desktopTodo = await desktop.addTodoItem('Desktop task', null);
    final phoneTodo = await phone.addTodoItem('Phone task', null);
    final desktopHash = await attach(
      desktop,
      desktopStore,
      desktopTodo,
      'desktop.txt',
      'desktop file',
    );
    final phoneHash = await attach(
      phone,
      phoneStore,
      phoneTodo,
      'phone.txt',
      'phone file',
    );

    final message = await client.syncNow();

    expect(message, startsWith('Sync complete'));
    expect(message, contains('1 files uploaded'));
    expect(message, contains('1 downloaded'));
    expect(await phoneStore.hasBlob(desktopHash), isTrue);
    expect(await desktopStore.hasBlob(phoneHash), isTrue);
    expect(
      await phoneStore.readBytes(desktopHash),
      utf8.encode('desktop file'),
    );
    expect(await desktopStore.readBytes(phoneHash), utf8.encode('phone file'));

    final phoneAttachments = await phone.select(phone.attachments).get();
    expect(
      phoneAttachments.map((row) => row.displayName),
      containsAll(['desktop.txt', 'phone.txt']),
    );
  });

  test('automatic and explicit downloads repair damaged phone bytes', () async {
    final id = await desktop.addTodoItem('desktop', null);
    final hash = await attach(desktop, desktopStore, id, 'ok.txt', 'good');
    await client.syncNow();
    await phoneStore.blobFile(hash).writeAsBytes([1, 2, 3]);
    expect(await client.syncNow(), contains('1 downloaded'));
    expect(await phoneStore.readBytes(hash), utf8.encode('good'));
    await phone.setSetting(AttachmentRules.downloadPolicySettingKey, 'manual');
    await phoneStore.blobFile(hash).writeAsBytes([4, 5, 6]);
    expect(await client.downloadAttachment(hash, kind: 'file'), isTrue);
    expect(await phoneStore.readBytes(hash), utf8.encode('good'));
  });

  test(
    'a broken upload stays pending without blocking unrelated changes',
    () async {
      await client.syncNow();
      final id = await phone.addTodoItem('phone', null);
      final hash = await attach(
        phone,
        phoneStore,
        id,
        'broken.txt',
        'original',
      );
      await phoneStore.blobFile(hash).writeAsBytes([1, 2, 3]);
      final other = await phone.addTodoItem('unrelated', null);
      final healthy = await attach(
        phone,
        phoneStore,
        other,
        'healthy.txt',
        'healthy',
      );
      for (var i = 0; i < 2; i++) {
        expect(await client.syncNow(), startsWith('Sync needs attention'));
        expect(await desktop.getTodoItem(other), isNotNull);
        expect(await desktopStore.readBytes(healthy), utf8.encode('healthy'));
        expect(await desktopStore.hasBlob(hash), isFalse);
      }
      final status = await client.status();
      final last = await SyncReceiptStore(
        phone,
      ).latestExchange(peerId: status.peerId!, epoch: status.epoch!);
      expect(last!.errorCode, 'attachment_upload_failed');
      await phoneStore.putBytes(utf8.encode('original'));
      expect(await client.syncNow(), startsWith('Sync complete'));
      expect(await desktopStore.readBytes(hash), utf8.encode('original'));
    },
  );

  test(
    'unchanged sync does not re-download evicted files, pinning does',
    () async {
      final id = await desktop.addTodoItem('desktop', null);
      final a = await attach(desktop, desktopStore, id, 'a.txt', 'aaaa');
      final b = await attach(desktop, desktopStore, id, 'b.txt', 'bbbb');
      phoneStore.over = true;
      await client.syncNow();
      await client.syncNow();
      final evicted = await phoneStore.hasBlob(a) ? b : a;
      expect(await phoneStore.hasBlob(evicted), isFalse);
      for (var i = 0; i < 3; i++) {
        expect(await client.syncNow(), isNot(contains('downloaded')));
        expect(await phoneStore.hasBlob(evicted), isFalse);
      }
      await client.pinAttachment(evicted, true);
      expect(await client.syncNow(), contains('1 downloaded'));
      expect(await phoneStore.hasVerifiedBlob(evicted), isTrue);
    },
  );

  test('manual policy leaves blobs for an explicit download', () async {
    await phone.setSetting('attachments.download_policy', 'manual');
    final desktopTodo = await desktop.addTodoItem('Desktop task', null);
    final desktopHash = await attach(
      desktop,
      desktopStore,
      desktopTodo,
      'manual.txt',
      'do not download yet',
    );

    expect(await client.syncNow(), startsWith('Sync complete'));

    expect(await phoneStore.hasBlob(desktopHash), isFalse);
    expect(
      (await phone.select(phone.attachments).get()).single.displayName,
      'manual.txt',
    );
  });
  test(
    'desktop still reads a synced phone file after next initialization',
    () async {
      final id = await phone.addTodoItem('phone task', null);
      final file = await AttachmentService(phone, phoneStore).importBytes(
        todoId: id,
        fileName: 'fromphone.txt',
        bytes: Uint8List.fromList(utf8.encode('from the phone')),
      );
      final summary = await client.syncNow();
      expect(summary, contains('1 files uploaded'));
      final linked = await desktop.select(desktop.attachments).getSingle();
      expect(
        (await desktop.select(desktop.attachmentBlobs).getSingle()).sha256,
        linked.sha256,
      );
      // Simulate an upgrade from a version that never indexed this upload.
      await desktop.delete(desktop.attachmentBlobs).go();
      expect(linked.sha256, file.sha256);
      expect(
        utf8.decode(await desktopStore.readBytes(linked.sha256)),
        'from the phone',
      );
      final realNow = AppClock.now;
      addTearDown(() => AppClock.now = realNow);
      AppClock.now = () => realNow().add(const Duration(hours: 2));
      final desktopService = AttachmentService(desktop, desktopStore);
      await desktopService.initialize();
      final repaired = await desktop
          .select(desktop.attachmentBlobs)
          .getSingle();
      expect(repaired.sha256, linked.sha256);
      expect(repaired.orphanedAt, isNull);
      expect(
        await desktopStore.readBytes(linked.sha256),
        utf8.encode('from the phone'),
      );
      expect(
        (await desktop.select(desktop.attachments).getSingle()).sha256,
        linked.sha256,
      );
      expect(
        await desktopStore.hasBlob(linked.sha256),
        isTrue,
        reason: 'the linked phone file must survive startup cleanup',
      );
    },
  );
  test(
    'a restored reference protects an attachment from the orphan sweep',
    () async {
      final id = await desktop.addTodoItem('desktop task', null);
      final service = AttachmentService(desktop, desktopStore);
      final file = await service.importBytes(
        todoId: id,
        fileName: 'red.txt',
        bytes: Uint8List.fromList(utf8.encode('red')),
      );
      await service.remove(file.id);
      expect(await desktopStore.hasBlob(file.sha256), isTrue);
      final other = await phone.addTodoItem('other task', null);
      await AttachmentService(phone, phoneStore).importBytes(
        todoId: other,
        fileName: 'red.txt',
        bytes: Uint8List.fromList(utf8.encode('red')),
      );
      await client.syncNow();
      expect(
        (await desktop.select(desktop.attachments).getSingle()).sha256,
        file.sha256,
      );
      final realNow = AppClock.now;
      addTearDown(() => AppClock.now = realNow);
      AppClock.now = () => realNow().add(const Duration(days: 8));
      await service.initialize();
      expect(
        await desktopStore.hasBlob(file.sha256),
        isTrue,
        reason: 'live reference should supersede the old orphan mark',
      );
    },
  );
  test(
    'a failed automatic file download should be visible in the result',
    () async {
      final id = await desktop.addTodoItem('Desktop task', null);
      final hash = await attach(
        desktop,
        desktopStore,
        id,
        'file.txt',
        'test content',
      );
      await desktopStore.deleteBlob(hash);
      final summary = await client.syncNow();
      final state = await phone.select(phone.attachmentBlobs).getSingle();
      expect(state.state, 'failed');
      expect(await phoneStore.hasBlob(hash), isFalse);
      expect(
        summary.toLowerCase(),
        anyOf(
          contains('failed'),
          contains('partial'),
          contains('needs attention'),
          contains('missing'),
        ),
      );
    },
  );
  test('synced date-only task uses civil day in filters', () async {
    final id = await desktop.addTodoItem(
      'Desktop task',
      DateTime(2027, 1, 3, 19),
      dueKind: 'date_only',
      dueDateKey: '2027-01-04',
    );
    await client.syncNow();
    final received = (await phone.getTodoItem(id))!;
    expect(received.dueDateKey, '2027-01-04');
    final day = DateTime(2027, 1, 4, 9);
    expect(
      [
        TaskSchedule.isToday(received, day),
        TaskSchedule.isOverdue(received, day),
      ],
      [true, false],
    );
  });

  test(
    'normalize legacy access timestamps and preserve real access on sync',
    () async {
      final task = await phone.addTodoItem('phone', null);
      final service = AttachmentService(phone, phoneStore);
      final item = await service.importBytes(
        bytes: utf8.encode('legacy'),
        fileName: 'legacy.txt',
        todoId: task,
      );
      final access = DateTime(2024, 1, 1, 9);
      await phone.customStatement(
        'UPDATE attachment_blobs SET last_accessed_at=?',
        [access.millisecondsSinceEpoch],
      );
      await service.initialize();
      await service.initialize();
      phoneStore.over = true;
      await client.syncNow();
      final row = await phone.select(phone.attachmentBlobs).getSingle();
      expect(row.lastAccessedAt, access);
      expect(
        await phoneStore.hasBlob(item.sha256),
        isTrue,
        reason: 'new uploads remain protected',
      );
      await client.pinAttachment(item.sha256, true);
      await client.syncNow();
      expect(await phoneStore.hasBlob(item.sha256), isTrue);
    },
  );
  test('local store failure must not report clean sync', () async {
    unavailable = true;
    final task = await desktop.addTodoItem('desktop', null);
    final hash = await attach(
      desktop,
      desktopStore,
      task,
      'required.txt',
      'private',
    );
    final summary = await client.syncNow();
    expect((await phone.select(phone.attachments).getSingle()).sha256, hash);
    expect(await phoneStore.hasBlob(hash), false);
    expect(summary, startsWith('Sync needs attention'));
    final status = await client.status();
    final exchange = await SyncReceiptStore(
      phone,
    ).latestExchange(peerId: status.peerId!, epoch: status.epoch!);
    expect(exchange!.errorCode, 'attachment_storage_unavailable');
    expect(exchange.lastClean, isNull);
    unavailable = false;
    expect(await client.syncNow(), startsWith('Sync complete'));
    expect(await phoneStore.readBytes(hash), utf8.encode('private'));
  });
  test('desktop storage can recover on the next exchange', () async {
    desktopUnavailable = true;
    final task = await desktop.addTodoItem('desktop', null);
    final hash = await attach(
      desktop,
      desktopStore,
      task,
      'retry.txt',
      'retry',
    );
    expect(await client.syncNow(), startsWith('Sync needs attention'));
    expect(await phoneStore.hasBlob(hash), isFalse);
    desktopUnavailable = false;
    expect(await client.syncNow(), startsWith('Sync complete'));
    expect(await phoneStore.readBytes(hash), utf8.encode('retry'));
  });

  test(
    'an older peer cannot authorize eviction with an inventory hint',
    () async {
      features.remove(LanSyncServer.featureBlobVerification);
      final task = await desktop.addTodoItem('Desktop', null);
      final hash = await attach(
        desktop,
        desktopStore,
        task,
        'legacy.txt',
        'keep',
      );
      await client.syncNow();
      phoneStore.over = true;
      await client.syncNow();
      expect(await phoneStore.readBytes(hash), utf8.encode('keep'));
    },
  );
  test('cached files should not outrank freshly downloaded bytes', () async {
    final task = await desktop.addTodoItem('desktop', null);
    final old = await attach(desktop, desktopStore, task, 'old.txt', 'past');
    await client.syncNow();
    expect(await phoneStore.hasBlob(old), true);
    final fresh = await attach(
      desktop,
      desktopStore,
      task,
      'new.txt',
      'present',
    );
    phoneStore.over = true;
    final summary = await client.syncNow();
    expect(summary, contains('1 downloaded'));
    expect(await phoneStore.hasBlob(old), isFalse);
    expect(await phoneStore.hasBlob(fresh), true);
  });
  test('eviction cannot remove the only undo copy', () async {
    final undo = UndoService();
    final service = AttachmentService(phone, phoneStore, undo: undo);
    final task = await phone.addTodoItem('phone', null);
    final a = await service.importBytes(
      bytes: utf8.encode('only local'),
      fileName: 'only.txt',
      todoId: task,
    );
    await service.remove(a.id);
    phoneStore.over = true;
    await client.syncNow();
    await undo.undo();
    expect(
      (await phone.select(phone.attachments).getSingle()).sha256,
      a.sha256,
    );
    expect(await desktopStore.hasBlob(a.sha256), false);
    expect(await phoneStore.hasBlob(a.sha256), true);
  });

  test(
    'a remote corrupt copy cannot justify deleting healthy phone bytes',
    () async {
      final task = await desktop.addTodoItem('desktop', null);
      final hash = await attach(
        desktop,
        desktopStore,
        task,
        'only.txt',
        'good',
      );
      await client.syncNow();
      expect(await phoneStore.readBytes(hash), utf8.encode('good'));
      await desktopStore.blobFile(hash).writeAsBytes([1, 2, 3]);
      await expectLater(desktopStore.readBytes(hash), throwsA(anything));
      phoneStore.over = true;
      expect(await client.syncNow(), contains('1 files uploaded'));
      expect(await phoneStore.readBytes(hash), utf8.encode('good'));
      expect(await desktopStore.readBytes(hash), utf8.encode('good'));
      await client.syncNow();
      expect(await phoneStore.hasBlob(hash), isFalse);
    },
  );

  test('repeat import repairs unreadable bytes', () async {
    final svc = AttachmentService(phone, phoneStore);
    final task = await phone.addTodoItem('task', null);
    final original = await svc.importBytes(
      bytes: utf8.encode('hello'),
      fileName: 'hello.txt',
      todoId: task,
    );
    await phoneStore.blobFile(original.sha256).writeAsBytes([1, 2, 3]);
    final task2 = await phone.addTodoItem('task 2', null);
    final copy = await svc.importBytes(
      bytes: utf8.encode('hello'),
      fileName: 'recovered.txt',
      todoId: task2,
    );
    expect(await phoneStore.readBytes(copy.sha256), utf8.encode('hello'));
  });
}
