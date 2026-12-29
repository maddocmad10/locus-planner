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

void main() {
  late AppDatabase desktop;
  late AppDatabase phone;
  late AttachmentStore desktopStore;
  late AttachmentStore phoneStore;
  late Directory desktopRoot;
  late Directory phoneRoot;
  late LanSyncServer server;
  late MobileSyncClient client;

  setUp(() async {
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
    phoneStore = AttachmentStore(
      root: phoneRoot,
      crypto: AttachmentCrypto(
        Uint8List.fromList(List.generate(32, (index) => 255 - index)),
      ),
    );
    await desktopStore.ensureLayout();
    await phoneStore.ensureLayout();

    server = LanSyncServer(
      desktop,
      listenPort: 0,
      discoveryPort: null,
      identityLoader: () async => testTlsIdentity,
      blobStoreLoader: () async => desktopStore,
    );
    await server.start();

    client = MobileSyncClient(
      phone,
      tokenStore: _MemoryTokenStore(),
      storeLoader: () async => phoneStore,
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
}
