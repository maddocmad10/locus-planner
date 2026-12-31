@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/services/attachments/attachment_crypto.dart';
import 'package:locus_planner/core/services/attachments/attachment_service.dart';
import 'package:locus_planner/core/services/attachments/attachment_store.dart';
import 'package:locus_planner/core/services/attachments/locus_archive.dart';
import 'package:locus_planner/core/services/data_export_service.dart';
import 'package:locus_planner/core/services/notification_service.dart';
import 'package:locus_planner/core/services/undo_service.dart';
import 'package:locus_planner/features/events/data/event_repository.dart';

void main() {
  late AppDatabase db;
  late Directory root;
  late AttachmentService service;
  late Directory archiveDir;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    root = await Directory.systemTemp.createTemp('locus-archive-store-');
    archiveDir = await Directory.systemTemp.createTemp('locus-archive-out-');
    service = AttachmentService(
      db,
      AttachmentStore(
        root: root,
        crypto: AttachmentCrypto(
          Uint8List.fromList(List.generate(32, (index) => index)),
        ),
      ),
    );
    await service.initialize();
  });

  tearDown(() async {
    await db.close();
    await root.delete(recursive: true);
    await archiveDir.delete(recursive: true);
  });

  test('event Undo restores the attached file link', () async {
    final undo = UndoService();
    addTearDown(undo.dispose);
    final repo = EventRepository(db, NotificationService(db: db), undo);
    final id = await repo.create(
      title: 'Fixture',
      startTime: DateTime(2027, 1, 1),
    );
    final attached = await service.importBytes(
      bytes: Uint8List.fromList([1, 2, 3]),
      fileName: 'test.bin',
      eventId: id,
    );
    expect(
      await db.select(db.attachments).getSingle().then((a) => a.id),
      attached.id,
    );
    await repo.deleteWithUndo(id);
    expect(await undo.undo(), isTrue);
    expect(await db.select(db.events).getSingle().then((e) => e.id), id);
    expect(
      await db
          .select(db.attachments)
          .get()
          .then((r) => r.map((a) => a.id).toList()),
      [attached.id],
    );
  });

  test('archive round-trips metadata and blob bytes', () async {
    final todoId = await db.addTodoItem('Task', null);
    final large = Uint8List.fromList(
      List.generate(100000, (index) => index % 251),
    );
    final largeAttachment = await service.importBytes(
      bytes: large,
      fileName: 'large.bin',
      todoId: todoId,
    );
    final small = await service.importBytes(
      bytes: Uint8List.fromList(utf8.encode('hello archive')),
      fileName: 'hello.txt',
      todoId: todoId,
    );
    final photo = await service.importBytes(
      bytes: Uint8List.fromList(img.encodePng(img.Image(width: 8, height: 8))),
      fileName: 'photo.png',
      todoId: todoId,
    );

    final archive = File('${archiveDir.path}/backup.locusarchive');
    final built = await LocusArchiveService().create(
      db: db,
      attachments: service,
      passphrase: 'correct horse battery',
      target: archive,
    );
    expect(built.blobCount, 3);
    expect(built.missingHashes, isEmpty);
    expect(await archive.length(), greaterThan(100000));

    final restoredDb = AppDatabase.forTesting(NativeDatabase.memory());
    final restoredRoot = await Directory.systemTemp.createTemp(
      'locus-archive-restored-',
    );
    final restoredService = AttachmentService(
      restoredDb,
      AttachmentStore(
        root: restoredRoot,
        crypto: AttachmentCrypto(
          Uint8List.fromList(List.generate(32, (index) => 255 - index)),
        ),
      ),
    );
    await restoredService.initialize();
    addTearDown(() async {
      await restoredDb.close();
      await restoredRoot.delete(recursive: true);
    });

    await restoredDb.addTodoItem('Only on this device', null);
    final blockedDestination = Directory(archive.path);
    await expectLater(
      LocusArchiveService().restore(
        exportService: DataExportService(
          restoredDb,
          backupDirectory: blockedDestination,
        ),
        db: restoredDb,
        attachments: restoredService,
        archive: archive,
        passphrase: 'correct horse battery',
      ),
      throwsStateError,
    );
    expect(
      (await restoredDb.select(restoredDb.todoItems).getSingle()).title,
      'Only on this device',
    );
    expect(
      await restoredService.store.hasBlob(largeAttachment.sha256),
      isFalse,
    );
    // An existing filename must not conceal a damaged destination blob.
    await restoredService.store.thumbFile(photo.sha256).writeAsBytes([1, 2, 3]);
    await restoredService.store.putBytes(large);
    await restoredService.store.blobFile(largeAttachment.sha256).writeAsBytes([
      1,
      2,
      3,
    ]);
    final report = await LocusArchiveService().restore(
      exportService: DataExportService(restoredDb, backupDirectory: archiveDir),
      db: restoredDb,
      attachments: restoredService,
      archive: archive,
      passphrase: 'correct horse battery',
    );

    final recovery = await archiveDir
        .list()
        .where((e) => e is File && e.path.endsWith('.json'))
        .cast<File>()
        .single;
    final backup = jsonDecode(await recovery.readAsString()) as Map;
    expect(
      (backup['todo_items'] as List).single['title'],
      'Only on this device',
    );
    expect(report.blobsWritten, 3);
    expect(report.missingHashes, isEmpty);
    expect(report.skippedRows, 0);
    final rows = await restoredDb.select(restoredDb.attachments).get();
    expect(rows, hasLength(3));
    expect(
      await restoredService.store.readBytes(largeAttachment.sha256),
      large,
    );
    expect(
      await restoredService.store.readBytes(small.sha256),
      utf8.encode('hello archive'),
    );
    expect(await restoredService.store.readThumb(photo.sha256), isNotNull);
  });

  test(
    'failed overwrite preserves the archive and trailing bytes fail verification',
    () async {
      final taskId = await db.addTodoItem('Archive task', null);
      await service.importBytes(
        bytes: Uint8List.fromList(utf8.encode('original')),
        fileName: 'note.txt',
        todoId: taskId,
      );
      final archive = File('${archiveDir.path}/original.locusarchive');
      const archives = LocusArchiveService();
      Future<ArchiveBuildResult> write() => archives.create(
        db: db,
        attachments: service,
        passphrase: 'backup passphrase',
        target: archive,
      );
      await write();
      final original = await archive.readAsBytes();
      await db.customStatement(
        'UPDATE attachments SET size_bytes = size_bytes + 1',
      );
      await expectLater(write(), throwsA(isA<LocusArchiveException>()));
      expect(await archive.readAsBytes(), original);
      await archive.writeAsBytes([0], mode: FileMode.append);
      await expectLater(
        archives.verifyArchive(
          archive: archive,
          passphrase: 'backup passphrase',
        ),
        throwsA(isA<LocusArchiveException>()),
      );
    },
  );

  test('a wrong passphrase and a flipped byte both fail closed', () async {
    final todoId = await db.addTodoItem('Task', null);
    await service.importBytes(
      bytes: Uint8List.fromList(utf8.encode('secret')),
      fileName: 'secret.txt',
      todoId: todoId,
    );
    final archive = File('${archiveDir.path}/backup.locusarchive');
    await LocusArchiveService().create(
      db: db,
      attachments: service,
      passphrase: 'correct horse battery',
      target: archive,
    );

    expect(
      () => LocusArchiveService().restore(
        db: db,
        attachments: service,
        archive: archive,
        passphrase: 'wrong passphrase',
      ),
      throwsA(isA<LocusArchiveException>()),
    );

    final bytes = await archive.readAsBytes();
    bytes[bytes.length - 10] ^= 0x01;
    final damaged = File('${archiveDir.path}/damaged.locusarchive');
    await damaged.writeAsBytes(bytes);
    expect(
      () => LocusArchiveService().restore(
        db: db,
        attachments: service,
        archive: damaged,
        passphrase: 'correct horse battery',
      ),
      throwsA(isA<LocusArchiveException>()),
    );
  });

  test('missing blobs are reported but metadata still restores', () async {
    final todoId = await db.addTodoItem('Task', null);
    final present = await service.importBytes(
      bytes: Uint8List.fromList(utf8.encode('present')),
      fileName: 'present.txt',
      todoId: todoId,
    );
    final missing = await service.importBytes(
      bytes: Uint8List.fromList(utf8.encode('missing')),
      fileName: 'missing.txt',
      todoId: todoId,
    );
    await service.store.deleteBlob(missing.sha256);

    final archive = File('${archiveDir.path}/partial.locusarchive');
    final built = await LocusArchiveService().create(
      db: db,
      attachments: service,
      passphrase: 'correct horse battery',
      target: archive,
    );
    expect(built.blobCount, 1);
    expect(built.missingHashes, contains(missing.sha256));

    final restoredDb = AppDatabase.forTesting(NativeDatabase.memory());
    final restoredRoot = await Directory.systemTemp.createTemp(
      'locus-archive-partial-',
    );
    final restoredService = AttachmentService(
      restoredDb,
      AttachmentStore(
        root: restoredRoot,
        crypto: AttachmentCrypto(
          Uint8List.fromList(List.generate(32, (index) => 42)),
        ),
      ),
    );
    await restoredService.initialize();
    addTearDown(() async {
      await restoredDb.close();
      await restoredRoot.delete(recursive: true);
    });

    final report = await LocusArchiveService().restore(
      exportService: DataExportService(restoredDb, backupDirectory: archiveDir),
      db: restoredDb,
      attachments: restoredService,
      archive: archive,
      passphrase: 'correct horse battery',
    );
    expect(report.blobsWritten, 1);
    expect(report.missingHashes, contains(missing.sha256));
    expect(await restoredDb.select(restoredDb.attachments).get(), hasLength(2));
    expect(await restoredService.store.hasBlob(present.sha256), isTrue);
    expect(await restoredService.store.hasBlob(missing.sha256), isFalse);
  });
}
