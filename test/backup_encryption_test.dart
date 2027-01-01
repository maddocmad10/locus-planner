@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/services/attachments/attachment_crypto.dart';
import 'package:locus_planner/core/services/attachments/attachment_service.dart';
import 'package:locus_planner/core/services/attachments/attachment_store.dart';
import 'package:locus_planner/core/services/attachments/locus_archive.dart';
import 'package:locus_planner/core/services/auto_backup_service.dart';
import 'package:locus_planner/core/services/backup_encryption_service.dart';
import 'package:locus_planner/core/services/crypto/encrypted_envelope.dart';
import 'package:locus_planner/core/services/crypto/key_derivation.dart';
import 'package:locus_planner/core/services/data_export_service.dart';

Future<Uint8List> _derive(
  String secret,
  Uint8List salt,
  int iterations,
) async => KeyDerivation.deriveSync(secret, salt, iterations);

class _MemoryPassphraseStore implements BackupPassphraseStore {
  String? value;
  bool failReads = false;

  @override
  Future<String?> read() async {
    if (failReads) throw StateError('vault unavailable');
    return value;
  }

  @override
  Future<void> write(String newValue) async => value = newValue;

  @override
  Future<void> delete() async => value = null;
}

void main() {
  late AppDatabase db;
  late Directory dir;
  late _MemoryPassphraseStore store;
  late BackupEncryptionService encryption;

  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await db.customSelect('SELECT 1').get();
    await db
        .into(db.diaryEntries)
        .insert(
          DiaryEntriesCompanion.insert(
            id: 'd1',
            date: DateTime(2026, 11, 1),
            mood: 3,
            content: 'A very private diary line',
          ),
        );
    dir = await Directory.systemTemp.createTemp('locus-backup-enc-');
    store = _MemoryPassphraseStore();
    encryption = BackupEncryptionService(store: store);
  });

  tearDown(() async {
    await db.close();
    await dir.delete(recursive: true);
  });

  DataExportService service() => DataExportService(
    db,
    backupDirectory: dir,
    backupEncryption: encryption,
    derive: _derive,
  );

  for (final manual in [true, false]) {
    test(
      'pruning keeps newest recovery point after clock correction manual=$manual',
      () async {
        await encryption.setPassphrase('correct horse battery');
        for (var i = 0; i < (manual ? 10 : 7); i++) {
          final file = File(
            '${dir.path}/${manual ? "manual" : "auto"}_old_$i.locusbackup',
          );
          await file.writeAsString('synthetic older point');
          await file.setLastModified(DateTime.now().add(Duration(days: 5 + i)));
        }
        final automatic = AutoBackupService(
          db,
          service(),
          backupDirectory: dir,
        );
        String path;
        if (manual) {
          path = await service().createRecoveryBackup();
        } else {
          await db.setSetting(
            AppDatabase.lastAutoBackupSettingKey,
            DateTime.now().add(const Duration(days: 7)).toIso8601String(),
          );
          await automatic.runIfDue();
          path = (await db.getSetting(
            AppDatabase.backupHealthLastVerifiedFileKey,
          ))!;
        }
        expect(await File(path).exists(), isTrue);
      },
    );
  }
  test(
    'parent auto_ must not authorize pruning manual recovery backups',
    () async {
      await encryption.setPassphrase('correct horse battery');
      final other = await Directory(
        '${dir.path}${Platform.pathSeparator}auto_user${Platform.pathSeparator}backups',
      ).create(recursive: true);
      final manual = await File(
        '${other.path}/manual_2026-11-01.locusbackup',
      ).writeAsString('synthetic');
      await manual.setLastModified(DateTime(2020));
      for (var i = 0; i < 7; i++) {
        await File(
          '${other.path}/auto_prev_$i.locusbackup',
        ).writeAsString('synthetic');
      }
      await AutoBackupService(db, service(), backupDirectory: other).runNow();
      expect(await manual.exists(), isTrue);
    },
  );
  for (final automatic in [true, false]) {
    test(
      'equal mtimes protect current file and other categories automatic=$automatic',
      () async {
        final folder = await Directory(
          '${dir.path}${Platform.pathSeparator}manual_user${Platform.pathSeparator}pre_import_user',
        ).create(recursive: true);
        final prefix = automatic ? 'auto' : 'manual';
        final other = automatic ? 'manual' : 'auto';
        Future<File> write(String name) async {
          final file = await File(
            '${folder.path}${Platform.pathSeparator}$name.json',
          ).writeAsString('backup');
          await file.setLastModified(DateTime(2020));
          return file;
        }

        final old = await write('${prefix}_old');
        final keep = await write('${other}_keep');
        final current = await write('${prefix}_current');
        await DataExportService.retainBackups(
          folder,
          current: current.path,
          automatic: automatic,
          limit: 1,
        );
        expect(await old.exists(), isFalse);
        expect(await keep.exists(), isTrue);
        expect(await current.exists(), isTrue);
      },
    );
  }
  test('without a passphrase automatic backups stay plain JSON', () async {
    final backup = await service().buildAutomaticBackup();
    expect(backup.extension, '.json');
    expect(backup.content, contains('A very private diary line'));
  });

  test('a configured passphrase produces an encrypted backup', () async {
    await encryption.setPassphrase('correct horse battery');
    final backup = await service().buildAutomaticBackup();
    expect(backup.extension, '.locusbackup');
    expect(backup.content, isNot(contains('A very private diary line')));
    expect(EncryptedEnvelope.looksEncrypted(backup.content), isTrue);

    final opened = await EncryptedEnvelope.open(
      backup.content,
      'correct horse battery',
      derive: _derive,
    );
    expect(opened.payloadType, EncryptedEnvelope.payloadFullBackup);
    expect(opened.plaintext, contains('A very private diary line'));
  });

  test('a failing passphrase store fails closed and writes no file', () async {
    store.failReads = true;
    await expectLater(
      service().createRecoveryBackup(),
      throwsA(isA<StateError>()),
    );
    expect(await dir.list().toList(), isEmpty);
  });

  test('recovery backups follow the encryption setting', () async {
    final plain = await service().createRecoveryBackup();
    expect(plain, endsWith('.json'));

    await encryption.setPassphrase('correct horse battery');
    final encrypted = await service().createRecoveryBackup();
    expect(encrypted, endsWith('.locusbackup'));
    final content = await File(encrypted).readAsString();
    expect(content, isNot(contains('A very private diary line')));
  });

  test('deleteUnencryptedBackups removes only old plain JSON files', () async {
    final plain = File('${dir.path}${Platform.pathSeparator}auto_old.json');
    final manual = File(
      '${dir.path}${Platform.pathSeparator}pre_import_old.json',
    );
    final encrypted = File(
      '${dir.path}${Platform.pathSeparator}auto_old.locusbackup',
    );
    final unrelated = File('${dir.path}${Platform.pathSeparator}notes.json');
    for (final file in [plain, manual, encrypted, unrelated]) {
      await file.writeAsString('{}');
    }

    final deleted = await service().deleteUnencryptedBackups();
    expect(deleted, 2);
    expect(await plain.exists(), isFalse);
    expect(await manual.exists(), isFalse);
    expect(await encrypted.exists(), isTrue);
    expect(await unrelated.exists(), isTrue);
  });

  test('readBackupFile retries a wrong passphrase', () async {
    final plain = await service().buildBackupJson();
    final document = await EncryptedEnvelope.seal(
      plain,
      'correct horse battery',
      payloadType: EncryptedEnvelope.payloadFullBackup,
      derive: _derive,
    );
    final file = File('${dir.path}${Platform.pathSeparator}backup.locusbackup');
    await file.writeAsString(document);

    final answers = <String>[
      'wrong one',
      'still wrong',
      'correct horse battery',
    ];
    var index = 0;
    final text = await service().readBackupFile(
      file,
      prompt: (_) async => answers[index++],
    );
    expect(text, contains('A very private diary line'));
    expect(index, 3);
  });

  test(
    'automatic backup writes the chosen extension and prunes to seven',
    () async {
      await encryption.setPassphrase('correct horse battery');
      for (var i = 0; i < 10; i++) {
        final extension = i.isEven ? '.json' : '.locusbackup';
        await File(
          '${dir.path}${Platform.pathSeparator}auto_old_$i$extension',
        ).writeAsString('{}');
      }

      await AutoBackupService(db, service(), backupDirectory: dir).runIfDue();

      final files = await dir
          .list()
          .where((entity) => entity is File && entity.path.contains('auto_'))
          .toList();
      expect(files, hasLength(7));
      final newest = files.whereType<File>().where(
        (file) => file.path.endsWith('.locusbackup'),
      );
      expect(newest, isNotEmpty);
      final stored = await db.getSetting(AppDatabase.lastAutoBackupSettingKey);
      expect(stored, isNotNull);
    },
  );

  test('automatic backup fails closed when the store cannot be read', () async {
    store.failReads = true;
    await expectLater(
      AutoBackupService(db, service(), backupDirectory: dir).runIfDue(),
      throwsA(isA<StateError>()),
    );
    final files = await dir.list().toList();
    expect(files, isEmpty);
  });

  test('automatic backups can opt in to attachment archives', () async {
    store.value = 'correct horse battery';
    final root = await Directory.systemTemp.createTemp('locus-auto-attach-');
    addTearDown(() => root.delete(recursive: true));
    final attachments = AttachmentService(
      db,
      AttachmentStore(
        root: root,
        crypto: AttachmentCrypto(
          Uint8List.fromList(List.generate(32, (index) => index)),
        ),
      ),
    );
    await attachments.initialize();
    final todoId = await db.addTodoItem('Task', null);
    await attachments.importBytes(
      bytes: Uint8List.fromList(utf8.encode('attached bytes')),
      fileName: 'hello.txt',
      todoId: todoId,
    );
    await db.setSetting(AppDatabase.automaticBackupsIncludeAttachmentsKey, '1');

    final automatic = AutoBackupService(
      db,
      DataExportService(db, backupEncryption: encryption),
      backupDirectory: dir,
      attachments: () async => attachments,
      backupEncryption: encryption,
    );
    await automatic.runIfDue();

    final archives = await dir
        .list()
        .where((entity) => entity.path.endsWith('.locusarchive'))
        .toList();
    expect(archives, hasLength(1));
    expect(await File(archives.single.path).length(), greaterThan(0));
    await const LocusArchiveService().verifyArchive(
      archive: File(archives.single.path),
      passphrase: 'correct horse battery',
    );
  });

  test('the sealed full backup is valid JSON after opening', () async {
    await encryption.setPassphrase('correct horse battery');
    final backup = await service().buildAutomaticBackup();
    final opened = await EncryptedEnvelope.open(
      backup.content,
      'correct horse battery',
      derive: _derive,
    );
    final decoded = jsonDecode(opened.plaintext) as Map<String, dynamic>;
    expect(decoded['format_version'], 5);
    expect(decoded['backup_encryption'], contains('locus.encrypted'));
    expect(decoded['payload_sha256'], isA<String>());
    expect(decoded['tables'], isA<Map<String, dynamic>>());
  });
}
