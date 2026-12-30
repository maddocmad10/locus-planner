@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:drift/native.dart';
import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/services/backup_encryption_service.dart';
import 'package:locus_planner/core/services/data_export_service.dart';
import 'package:locus_planner/core/security/start_fresh_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/security/atomic_file.dart';
import 'package:locus_planner/core/security/cipher_profile.dart';
import 'package:locus_planner/core/security/database_bootstrap.dart';
import 'package:locus_planner/core/security/database_identity.dart';
import 'package:locus_planner/core/security/database_key_store.dart';
import 'package:locus_planner/core/security/database_metadata.dart';
import 'package:locus_planner/core/security/database_paths.dart';
import 'package:locus_planner/core/security/database_security_errors.dart';
import 'package:locus_planner/core/security/database_security_options.dart';
import 'package:locus_planner/core/security/recovery_envelope.dart';
import 'package:locus_planner/core/security/recovery_envelope_store.dart';
import 'package:locus_planner/core/security/protected_credentials.dart';
import 'package:locus_planner/core/services/app_lock_service.dart';
import 'helpers/memory_app_lock_store.dart';
import 'package:locus_planner/core/security/recovery_package_service.dart';
import 'package:locus_planner/core/security/recovery_restore_service.dart';
import 'package:locus_planner/core/security/restore_journal.dart';
import 'package:locus_planner/core/security/sqlite3mc.dart';
import 'package:locus_planner/core/services/attachments/attachment_crypto.dart';
import 'package:locus_planner/core/services/attachments/attachment_key_store.dart';
import 'package:locus_planner/core/services/attachments/attachment_store.dart';
import 'package:path/path.dart' as p;

class _BackupStore implements BackupPassphraseStore {
  String? value;
  @override
  Future<String?> read() async => value;
  @override
  Future<void> write(String passphrase) async => value = passphrase;
  @override
  Future<void> delete() async => value = null;
}

class _InterruptedAttachmentStore extends InMemoryAttachmentKeyStore {
  bool interruptNextWrite = false;

  @override
  Future<void> write(Uint8List key) async {
    if (interruptNextWrite) {
      interruptNextWrite = false;
      throw StateError('Simulated secure storage interruption');
    }
    await super.write(key);
  }
}

const _passphrase = 'correct horse battery staple';
const _iterations = 100000;

bool _runtimeSupported() {
  if (Platform.isAndroid) return true;
  if (!Platform.isWindows) return false;
  return File(
    p.join(
      Directory.current.path,
      'third_party',
      'sqlite3mc',
      'windows',
      Sqlite3mcLoader.windowsFileName,
    ),
  ).existsSync();
}

Future<DatabasePaths> _newEncryptedInstall(
  Directory directory,
  InMemoryDatabaseKeyStore keyStore,
) async {
  DatabaseSecurity.configure(
    DatabaseSecurityOptions.encrypted(
      dataDirectory: directory,
      keyStore: keyStore,
    ),
  );
  final executor = await DatabaseBootstrap.open();
  await executor.close();
  DatabaseRuntimeContext.current = null;
  return DatabasePathsResolver.resolve();
}

Future<void> _seedDatabase(
  DatabasePaths paths,
  DatabaseKeyRecord key,
  Uint8List attachKey,
  Uint8List attachmentPlain,
) async {
  final db = SqliteRuntime.open(paths.databaseFile.path);
  try {
    SqliteCipherRuntime.applyKey(db, CipherProfiles.active, key.bytes);
    db.execute('CREATE TABLE probe (id TEXT PRIMARY KEY, value TEXT NOT NULL)');
    db.execute("INSERT INTO probe VALUES ('p1', 'alpha')");
    db.execute(
      'CREATE TABLE app_settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    db.execute(
      "INSERT INTO app_settings VALUES ('sync.server.enabled','1'), ('sync.server.paired_clients','[1]'), ('sync.epoch','old'), ('backup.independent_directory','synthetic-old-path')",
    );
    db.execute("CREATE TABLE sync_outbox(id INTEGER PRIMARY KEY)");
    db.execute("INSERT INTO sync_outbox VALUES (1)");
    db.execute('CREATE TABLE attachments (sha256 TEXT NOT NULL)');
    db.execute(
      'CREATE TABLE attachment_blobs ('
      'sha256 TEXT NOT NULL, state TEXT NOT NULL)',
    );
    final sha = crypto.sha256.convert(attachmentPlain).toString();
    db.execute('INSERT INTO attachments VALUES (?)', <Object?>[sha]);
    db.execute('INSERT INTO attachment_blobs VALUES (?, ?)', <Object?>[
      sha,
      'present',
    ]);
    db.execute('PRAGMA user_version = $currentDatabaseSchemaVersion');
  } finally {
    db.dispose();
  }

  final api = AttachmentCrypto(attachKey);
  final fileId = api.fileId(crypto.sha256.convert(attachmentPlain).toString());
  final blob = File(
    p.join(paths.dataDirectory.path, 'attachments', 'ab', fileId),
  );
  await blob.parent.create(recursive: true);
  await blob.writeAsBytes(api.sealBytes(attachmentPlain), flush: true);
  final thumb = File(
    p.join(paths.dataDirectory.path, 'attachments', 'thumbs', '$fileId.t'),
  );
  await thumb.parent.create(recursive: true);
  await thumb.writeAsBytes(
    api.sealBytes(Uint8List.fromList(<int>[1, 2, 3, 4])),
    flush: true,
  );
}

void main() {
  final supported = _runtimeSupported();
  if (supported) Sqlite3mcLoader.ensureConfigured();

  group('C1 raw recovery packages', () {
    late Directory directory;
    late InMemoryDatabaseKeyStore keyStore;
    late _InterruptedAttachmentStore attachmentStore;
    late DatabasePaths paths;
    late DatabaseMetadata metadata;
    late DatabaseKeyRecord activeKey;
    late Uint8List attachKey;
    late Uint8List attachmentPlain;

    setUp(() async {
      if (!supported) return;
      directory = await Directory.systemTemp.createTemp('locus-recovery-');
      keyStore = InMemoryDatabaseKeyStore();
      attachmentStore = _InterruptedAttachmentStore();
      attachKey = Uint8List.fromList(
        List<int>.generate(32, (index) => index + 1),
      );
      attachmentStore.value = attachKey;
      attachmentPlain = Uint8List.fromList(utf8.encode('attachment payload'));
      paths = await _newEncryptedInstall(directory, keyStore);
      metadata = (await DatabaseMetadataStore(paths.metadataFile).read())!;
      activeKey = (await keyStore.listVersions()).single;
      await _seedDatabase(paths, activeKey, attachKey, attachmentPlain);
    });

    tearDown(() async {
      DatabaseRuntimeContext.current = null;
      DatabaseSecurity.reset();
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    });

    Future<RecoveryPackageCreateResult> createPackage({
      bool includeAttachments = true,
    }) => const RecoveryPackageService().create(
      paths: paths,
      metadata: metadata,
      dek: activeKey.bytes,
      passphrase: _passphrase,
      target: File(p.join(directory.path, 'package.locusrecovery')),
      attachmentKeyStore: attachmentStore,
      includeAttachments: includeAttachments,
      iterations: _iterations,
    );

    test(
      'creates and verifies a package with the database and attachments',
      () async {
        if (!supported) return;
        // Keep a second keyed connection open while the package is created;
        // this mirrors the Settings flow where the planner database is live.
        final live = SqliteRuntime.open(paths.databaseFile.path);
        SqliteCipherRuntime.applyKey(
          live,
          CipherProfiles.active,
          activeKey.bytes,
        );
        live.select('SELECT 1');
        final RecoveryPackageCreateResult result;
        try {
          result = await createPackage();
        } finally {
          live.dispose();
        }
        expect(result.manifest.databaseId, metadata.databaseId);
        expect(result.manifest.keyId, metadata.activeKeyId);
        expect(result.manifest.schemaVersion, currentDatabaseSchemaVersion);
        expect(result.manifest.attachmentsIncluded, isTrue);
        expect(result.manifest.attachmentFileCount, 2);
        expect(result.manifest.skippedAttachmentCount, 0);
        expect(result.archiveBytes, greaterThan(0));

        final verified = await const RecoveryPackageService().verify(
          archive: result.file,
          passphrase: _passphrase,
        );
        expect(verified.databaseSha256, result.manifest.databaseSha256);
      },
    );

    test(
      'a damaged PIN can only be reset with the current managed credential',
      () async {
        final store = MemoryAppLockStore('damaged');
        final lock = testAppLockService(store);
        DatabaseRuntimeContext.current = DatabaseRuntimeContext(
          paths: paths,
          encryptionEnabled: true,
          metadata: metadata,
        );
        final bundle = await RecoveryEnvelopeService.seal(
          dek: activeKey.bytes,
          databaseId: metadata.databaseId,
          keyId: metadata.activeKeyId,
          keyGeneration: metadata.keyGeneration,
          cipherProfileId: metadata.cipherProfileId,
          passphrase: _passphrase,
          iterations: _iterations,
        );
        await RecoveryEnvelopeStore(
          paths.recoveryEnvelopesDirectory,
        ).write(bundle);
        await expectLater(
          lock.recoverDamagedPin('wrong', '1245'),
          throwsA(isA<DatabaseSecurityException>()),
        );
        expect(store.value, 'damaged');
        await lock.recoverDamagedPin(_passphrase, '1245');
        expect((await lock.settings()).damaged, isFalse);
        expect(await lock.isEnabled(), isTrue);
      },
    );

    test(
      'a corrupted Windows PIN file stays locked until managed recovery',
      () async {
        final root = await directory.createTemp('pin-');
        final credentials = ProtectedCredentials(
          directory: root,
          legacy: File(p.join(root.path, 'legacy.dat')),
        );
        final lock = AppLockService(
          store: SecureAppLockStore(credentials),
          iterations: 1000,
        );
        await lock.enable('2345');
        final file =
            await root
                    .list(recursive: true)
                    .where((f) => f.path.endsWith('.credential'))
                    .single
                as File;
        await file.writeAsBytes([1, 2, 3]);
        final state = await lock.settings();
        expect(state.enabled, isTrue);
        expect(state.damaged, isTrue);
        DatabaseRuntimeContext.current = DatabaseRuntimeContext(
          paths: paths,
          encryptionEnabled: true,
          metadata: metadata,
        );
        final bundle = await RecoveryEnvelopeService.seal(
          dek: activeKey.bytes,
          databaseId: metadata.databaseId,
          keyId: metadata.activeKeyId,
          keyGeneration: metadata.keyGeneration,
          cipherProfileId: metadata.cipherProfileId,
          passphrase: _passphrase,
          iterations: _iterations,
        );
        await RecoveryEnvelopeStore(
          paths.recoveryEnvelopesDirectory,
        ).write(bundle);
        await expectLater(
          lock.recoverDamagedPin('wrong', '1245'),
          throwsA(isA<DatabaseSecurityException>()),
        );
        expect(await file.readAsBytes(), [1, 2, 3]);
        await lock.recoverDamagedPin(_passphrase, '1245');
        expect((await lock.settings()).damaged, isFalse);
        expect(await lock.verify("1245"), isA<PinAccepted>());
      },
      skip: !Platform.isWindows,
    );

    test(
      'new package hides content hashes and requires the sealed inventory',
      () async {
        final result = await createPackage();
        final archive = ZipDecoder().decodeBytes(
          await result.file.readAsBytes(),
        );
        expect(archive.findFile('manifest.json'), isNull);
        final sealed = archive.findFile('manifest.enc')!.readBytes()!;
        expect(
          utf8.decode(sealed, allowMalformed: true),
          isNot(contains(crypto.sha256.convert(attachmentPlain).toString())),
        );
        final changed = Archive();
        for (final file in archive.files) {
          final data = file.readBytes()!;
          if (file.name == 'manifest.enc') data[0] ^= 1;
          changed.addFile(ArchiveFile(file.name, data.length, data));
        }
        await result.file.writeAsBytes(ZipEncoder().encode(changed));
        await expectLater(
          const RecoveryPackageService().verify(
            archive: result.file,
            passphrase: _passphrase,
          ),
          throwsA(
            isA<RecoveryPackageException>().having(
              (e) => e.message,
              'message',
              contains('authentication'),
            ),
          ),
        );
      },
    );

    test('legacy restore requires explicit inventory confirmation', () async {
      final result = await createPackage();
      final bundle = await RecoveryEnvelopeService.seal(
        dek: activeKey.bytes,
        databaseId: metadata.databaseId,
        keyId: metadata.activeKeyId,
        keyGeneration: metadata.keyGeneration,
        cipherProfileId: metadata.cipherProfileId,
        passphrase: _passphrase,
        attachmentKey: attachKey,
        iterations: _iterations,
      );
      final archive = ZipDecoder().decodeBytes(await result.file.readAsBytes());
      final legacy = Archive();
      for (final file in archive.files) {
        if (file.name == 'manifest.enc' || file.name == 'recovery.json') {
          continue;
        }
        final data = file.readBytes()!;
        legacy.addFile(ArchiveFile(file.name, data.length, data));
      }
      legacy.addFile(
        ArchiveFile.string('manifest.json', result.manifest.encode()),
      );
      legacy.addFile(ArchiveFile.string('recovery.json', bundle.encode()));
      await result.file.writeAsBytes(ZipEncoder().encode(legacy));
      Future<RestoreJournal> stage(bool consent) =>
          const RecoveryRestoreService().stage(
            paths: paths,
            package: result.file,
            passphrase: _passphrase,
            keyStore: keyStore,
            attachmentKeyStore: attachmentStore,
            allowLegacy: consent,
          );
      await expectLater(
        stage(false),
        throwsA(isA<DatabaseSecurityException>()),
      );
      expect((await stage(true)).attachmentCount, 2);
    });

    test('rejects a wrong passphrase without writing anything', () async {
      if (!supported) return;
      final result = await createPackage();
      await expectLater(
        const RecoveryPackageService().verify(
          archive: result.file,
          passphrase: 'wrong passphrase',
        ),
        throwsA(isA<RecoveryPackageException>()),
      );
    });

    test('rejects a truncated package', () async {
      if (!supported) return;
      final result = await createPackage();
      final bytes = await result.file.readAsBytes();
      await result.file.writeAsBytes(
        bytes.sublist(0, bytes.length ~/ 2),
        flush: true,
      );
      await expectLater(
        const RecoveryPackageService().verify(
          archive: result.file,
          passphrase: _passphrase,
        ),
        throwsA(isA<RecoveryPackageException>()),
      );
    });

    test('foreign recovery key is harmless', () async {
      final other = await RecoveryEnvelopeService.seal(
        dek: Uint8List.fromList(List.filled(32, 17)),
        databaseId: 'foreign-install',
        attachmentKey: Uint8List(32),
        backupPassphrase: 'foreign backup password',
        keyId: activeKey.keyId,
        keyGeneration: activeKey.generation,
        cipherProfileId: activeKey.cipherProfileId,
        passphrase: _passphrase,
        iterations: _iterations,
      );
      final opened = await RecoveryEnvelopeService.open(other, _passphrase);
      final backup = BackupEncryptionService(store: _BackupStore());
      await backup.setPassphrase('original backup password');
      await expectLater(
        DatabaseBootstrap.importRecoveryKey(
          bundle: other,
          dek: opened.dek,
          attachmentKey: opened.attachmentKey,
          backupPassphrase: opened.backupPassphrase,
          backupEncryption: backup,
          attachmentKeyStore: attachmentStore,
        ),
        throwsA(isA<DatabaseSecurityException>()),
      );
      expect(await backup.read(), 'original backup password');
      expect(await attachmentStore.read(), attachKey);
      bool canRead(DatabaseKeyRecord key) {
        final db = SqliteRuntime.open(paths.databaseFile.path);
        try {
          SqliteCipherRuntime.applyKey(db, CipherProfiles.active, key.bytes);
          return db.select("SELECT value FROM probe").single['value'] ==
              'alpha';
        } catch (_) {
          return false;
        } finally {
          db.dispose();
        }
      }

      expect(canRead(activeKey), isTrue);
      final remaining = (await keyStore.read(activeKey.keyId))!;
      final after = (await DatabaseMetadataStore(paths.metadataFile).read())!;
      expect(
        [
          remaining.databaseId == activeKey.databaseId,
          after.databaseId == metadata.databaseId,
          canRead(remaining),
        ],
        [true, true, true],
      );
    });
    test('rejects a raw restore while a reset is pending', () async {
      final package = await createPackage(includeAttachments: false);
      await const StartFreshService().request(paths: paths);
      await expectLater(
        const RecoveryRestoreService().stage(
          paths: paths,
          package: package.file,
          passphrase: _passphrase,
          keyStore: keyStore,
          attachmentKeyStore: attachmentStore,
        ),
        throwsA(isA<DatabaseSecurityException>()),
      );
      expect(await paths.restoreJournalFile.exists(), isFalse);
      expect(await paths.startFreshRequestFile.exists(), isTrue);
    });

    test('honors a restore accepted after a reset by an older build', () async {
      final package = await createPackage(includeAttachments: false);
      final request = await const StartFreshService().request(paths: paths);
      final store = StartFreshRequestStore(paths.startFreshRequestFile);
      await store.clear();
      await const RecoveryRestoreService().stage(
        paths: paths,
        package: package.file,
        passphrase: _passphrase,
        keyStore: keyStore,
        attachmentKeyStore: attachmentStore,
      );
      await store.write(request);
      DatabaseBootstrap.attachmentKeyStoreOverrideForTesting = attachmentStore;
      addTearDown(
        () => DatabaseBootstrap.attachmentKeyStoreOverrideForTesting = null,
      );
      final database = await DatabaseBootstrap.open();
      await database.close();
      expect(
        (await DatabaseMetadataStore(paths.metadataFile).read())!.databaseId,
        metadata.databaseId,
      );
      expect(await store.exists, isFalse);
    });

    test(
      'restores wrapped credentials before rotation and the next automatic backup',
      () async {
        final backup = BackupEncryptionService(store: _BackupStore());
        final envelope = await RecoveryEnvelopeService.seal(
          dek: activeKey.bytes,
          databaseId: activeKey.databaseId,
          keyId: activeKey.keyId,
          keyGeneration: activeKey.generation,
          cipherProfileId: activeKey.cipherProfileId,
          passphrase: _passphrase,
          backupPassphrase: 'prior backup password',
          attachmentKey: attachKey,
          iterations: _iterations,
        );
        final opened = await RecoveryEnvelopeService.open(
          envelope,
          _passphrase,
        );
        await keyStore.delete(activeKey.keyId);
        attachmentStore.value = null;
        await DatabaseBootstrap.importRecoveryKey(
          bundle: envelope,
          dek: opened.dek,
          backupPassphrase: opened.backupPassphrase,
          attachmentKey: opened.attachmentKey,
          backupEncryption: backup,
          attachmentKeyStore: attachmentStore,
        );
        expect(
          (await DatabaseMetadataStore(
            paths.metadataFile,
          ).read())!.keyGeneration,
          activeKey.generation + 1,
        );
        expect(await attachmentStore.read(), attachKey);
        expect(await backup.read(), 'prior backup password');
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        try {
          final automatic = await DataExportService(
            db,
            backupEncryption: backup,
          ).buildAutomaticBackup();
          expect(automatic.extension, '.locusbackup');
        } finally {
          await db.close();
        }
      },
    );
    test('interrupted quarantine preserves committed WAL', () async {
      final db = SqliteRuntime.open(paths.databaseFile.path);
      SqliteCipherRuntime.applyKey(db, CipherProfiles.active, activeKey.bytes);
      late List<int> mainPages, walPages;
      try {
        expect(db.select('PRAGMA journal_mode=WAL').single.values.first, 'wal');
        db.execute('PRAGMA wal_autocheckpoint=0');
        db.execute("UPDATE probe SET value='latest'");
        mainPages = await paths.databaseFile.readAsBytes();
        walPages = await File('${paths.databaseFile.path}-wal').readAsBytes();
      } finally {
        db.dispose();
      }
      await paths.databaseFile.writeAsBytes(mainPages, flush: true);
      await File(
        '${paths.databaseFile.path}-wal',
      ).writeAsBytes(walPages, flush: true);
      final request = await const StartFreshService().request(paths: paths);
      final q = Directory(request.quarantineDirectory);
      await q.create(recursive: true);
      final archived = File(
        p.join(q.path, p.basename(paths.databaseFile.path)),
      );
      await paths.databaseFile.rename(archived.path);
      await const StartFreshService().applyIfRequestedLocked(paths: paths);
      final reopened = SqliteRuntime.open(archived.path);
      SqliteCipherRuntime.applyKey(
        reopened,
        CipherProfiles.active,
        activeKey.bytes,
      );
      try {
        expect(
          reopened.select('SELECT value FROM probe').single['value'],
          'latest',
        );
      } finally {
        reopened.dispose();
      }
    });
    test('installed restore resumes with live attachment key', () async {
      final package = await createPackage();
      const service = RecoveryRestoreService();
      await service.stage(
        paths: paths,
        package: package.file,
        passphrase: _passphrase,
        keyStore: keyStore,
        attachmentKeyStore: attachmentStore,
      );
      Future<bool> apply() => service.applyStagedLocked(
        paths: paths,
        keyStore: keyStore,
        attachmentKeyStore: attachmentStore,
      );
      attachmentStore.interruptNextWrite = true;
      await expectLater(apply(), throwsA(isA<DatabaseSecurityException>()));
      expect(
        (await RestoreJournalStore(paths.restoreJournalFile).read())!.stage,
        RestoreStage.installed,
      );
      await attachmentStore.clearStaged();
      expect(await attachmentStore.read(), attachKey);
      expect(await apply(), isTrue);
    });
    test(
      'restaging the original package repairs lost installed-restore keys',
      () async {
        final package = await createPackage();
        const restore = RecoveryRestoreService();
        Future<RestoreJournal> stage(String password) => restore.stage(
          paths: paths,
          package: package.file,
          passphrase: password,
          keyStore: keyStore,
          attachmentKeyStore: attachmentStore,
        );
        Future<bool> apply() => restore.applyStagedLocked(
          paths: paths,
          keyStore: keyStore,
          attachmentKeyStore: attachmentStore,
        );
        final original = await stage(_passphrase);
        attachmentStore.interruptNextWrite = true;
        await expectLater(apply(), throwsA(isA<DatabaseSecurityException>()));
        await attachmentStore.clearStaged();
        attachmentStore.value = null;
        await expectLater(apply(), throwsA(isA<DatabaseSecurityException>()));
        await expectLater(
          stage('incorrect passphrase'),
          throwsA(isA<DatabaseSecurityException>()),
        );
        final resumed = await stage(_passphrase);
        expect(resumed.stage, RestoreStage.installed);
        expect(resumed.quarantineDirectory, original.quarantineDirectory);
        expect(await apply(), isTrue);
        expect(await attachmentStore.read(), attachKey);
      },
    );

    test('same-install restore returns snapshot data', () async {
      final package = await createPackage(includeAttachments: false);
      final live = SqliteRuntime.open(paths.databaseFile.path);
      SqliteCipherRuntime.applyKey(
        live,
        CipherProfiles.active,
        activeKey.bytes,
      );
      live.execute("UPDATE probe SET value='later'");
      live.dispose();
      const restore = RecoveryRestoreService();
      await restore.stage(
        paths: paths,
        package: package.file,
        passphrase: _passphrase,
        keyStore: keyStore,
        attachmentKeyStore: attachmentStore,
      );
      expect(
        await restore.applyStagedLocked(
          paths: paths,
          keyStore: keyStore,
          attachmentKeyStore: attachmentStore,
        ),
        isTrue,
      );
      final db = SqliteRuntime.open(paths.databaseFile.path);
      SqliteCipherRuntime.applyKey(db, CipherProfiles.active, activeKey.bytes);
      try {
        expect(db.select('SELECT value FROM probe').single['value'], 'alpha');
        final settings = {
          for (final row in db.select('SELECT key, value FROM app_settings'))
            row['key']: row['value'],
        };
        expect(settings['sync.server.enabled'], '0');
        expect(settings['sync.rebase_required'], '1');
        expect(settings['sync.server.paired_clients'], '[]');
        expect(settings['sync.epoch'], isNot('old'));
        expect(db.select('SELECT * FROM sync_outbox'), isEmpty);
      } finally {
        db.dispose();
      }
    });

    test('failed export preserves prior recovery package', () async {
      final package = await createPackage();
      await attachmentStore.delete();
      await expectLater(
        createPackage(),
        throwsA(isA<RecoveryPackageException>()),
      );
      expect(await AtomicFile.checksum(package.file), package.archiveSha256);
    });

    test(
      'restart rejects a missing sealed inventory even with legacy metadata present',
      () async {
        final package = await createPackage();
        const service = RecoveryRestoreService();
        final journal = await service.stage(
          paths: paths,
          package: package.file,
          passphrase: _passphrase,
          keyStore: keyStore,
          attachmentKeyStore: attachmentStore,
        );
        expect(journal.manifestSha256, isNotNull);
        await File(p.join(journal.stagedDirectory, 'manifest.enc')).delete();
        await File(
          p.join(journal.stagedDirectory, 'manifest.json'),
        ).writeAsString(package.manifest.encode());
        await expectLater(
          service.applyStagedLocked(
            paths: paths,
            keyStore: keyStore,
            attachmentKeyStore: attachmentStore,
          ),
          throwsA(isA<DatabaseSecurityException>()),
        );
        expect(await paths.databaseFile.exists(), isTrue);
      },
    );

    test('failed same-install restore preserves live database', () async {
      final package = await createPackage();
      const restore = RecoveryRestoreService();
      await restore.stage(
        paths: paths,
        package: package.file,
        passphrase: _passphrase,
        keyStore: keyStore,
        attachmentKeyStore: attachmentStore,
      );
      final original = await AtomicFile.checksum(paths.databaseFile);
      await attachmentStore.clearStaged();
      await expectLater(
        restore.applyStagedLocked(
          paths: paths,
          keyStore: keyStore,
          attachmentKeyStore: attachmentStore,
        ),
        throwsA(isA<DatabaseSecurityException>()),
      );
      expect(await AtomicFile.checksum(paths.databaseFile), original);
      expect(await paths.restoreJournalFile.exists(), isFalse);
    });

    test('a failed final key promotion resumes with its staged keys', () async {
      final package = await createPackage();
      const service = RecoveryRestoreService();
      final journal = await service.stage(
        paths: paths,
        package: package.file,
        passphrase: _passphrase,
        keyStore: keyStore,
        attachmentKeyStore: attachmentStore,
      );
      final store = RestoreJournalStore(paths.restoreJournalFile);
      Future<bool> apply() => service.applyStagedLocked(
        paths: paths,
        keyStore: keyStore,
        attachmentKeyStore: attachmentStore,
      );
      attachmentStore.interruptNextWrite = true;
      await expectLater(apply(), throwsA(isA<DatabaseSecurityException>()));
      expect((await store.read())?.stage, RestoreStage.installed);
      expect(await keyStore.readStaged(journal.keyId), isNotNull);
      expect(await attachmentStore.readStaged(), attachKey);
      expect(await apply(), isTrue);
      expect(await store.exists, isFalse);
      expect(await keyStore.readStaged(journal.keyId), isNull);
      expect(await attachmentStore.readStaged(), isNull);
    });

    test(
      'rollback verifies its original before changing the live file',
      () async {
        final package = await createPackage(includeAttachments: false);
        const service = RecoveryRestoreService();
        final journal = await service.stage(
          paths: paths,
          package: package.file,
          passphrase: _passphrase,
          keyStore: keyStore,
          attachmentKeyStore: attachmentStore,
        );
        final digest = await AtomicFile.checksum(paths.databaseFile);
        final quarantine = Directory(journal.quarantineDirectory);
        await quarantine.create(recursive: true);
        await AtomicFile.writeString(
          File(p.join(quarantine.path, 'rollback-files.json')),
          jsonEncode({p.basename(paths.databaseFile.path): digest}),
        );
        final store = RestoreJournalStore(paths.restoreJournalFile);
        await store.write(journal.advance(RestoreStage.rollingBack));
        await expectLater(
          service.applyStagedLocked(
            paths: paths,
            keyStore: keyStore,
            attachmentKeyStore: attachmentStore,
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(await AtomicFile.checksum(paths.databaseFile), digest);
        expect((await store.read())?.stage, RestoreStage.rollingBack);
      },
    );

    test('retry after an interrupted restore can finish', () async {
      final package = await createPackage(includeAttachments: false);
      const restore = RecoveryRestoreService();
      final journal = await restore.stage(
        paths: paths,
        package: package.file,
        passphrase: _passphrase,
        keyStore: keyStore,
        attachmentKeyStore: attachmentStore,
      );
      // Simulate process exit immediately after the active key was promoted
      // and its staged copy removed, before the journal was marked applied.
      final staged = (await keyStore.readStaged(journal.keyId))!;
      await keyStore.write(staged.copyWith(active: true));
      await keyStore.markActive(journal.keyId);
      await keyStore.deleteStaged(journal.keyId);
      expect(await paths.restoreJournalFile.exists(), isTrue);
      expect(
        await restore.applyStagedLocked(
          paths: paths,
          keyStore: keyStore,
          attachmentKeyStore: attachmentStore,
        ),
        isTrue,
      );
    });

    test('moving encrypted legacy data preserves committed WAL', () async {
      final writer = SqliteRuntime.open(paths.databaseFile.path);
      SqliteCipherRuntime.applyKey(
        writer,
        CipherProfiles.active,
        activeKey.bytes,
      );
      try {
        expect(
          writer.select('PRAGMA journal_mode=WAL').single.values.first,
          'wal',
        );
        writer.execute('PRAGMA wal_autocheckpoint=0');
        writer.execute("UPDATE probe SET value='committed-to-wal'");
        final moved = await DatabasePathsResolver.resolve(
          options: DatabaseSecurityOptions.encrypted(
            keyStore: keyStore,
            dataDirectory: Directory(p.join(directory.path, 'new-location')),
          ),
          legacySupportDirectory: directory,
          legacyDocumentsDirectory: Directory(p.join(directory.path, 'unused')),
        );
        expect(moved.databaseFile.path, isNot(paths.databaseFile.path));
        final copy = SqliteRuntime.open(moved.databaseFile.path);
        SqliteCipherRuntime.applyKey(
          copy,
          CipherProfiles.active,
          activeKey.bytes,
        );
        try {
          expect(
            copy.select('SELECT value FROM probe').single['value'],
            'committed-to-wal',
          );
        } finally {
          copy.dispose();
        }
      } finally {
        writer.dispose();
      }
    });

    test('legacy migration preserves access to linked attachments', () async {
      final moved = await DatabasePathsResolver.resolve(
        options: DatabaseSecurityOptions.encrypted(
          keyStore: keyStore,
          dataDirectory: Directory(p.join(directory.path, 'relocated')),
        ),
        legacySupportDirectory: directory,
        legacyDocumentsDirectory: Directory(p.join(directory.path, 'unused')),
      );
      expect(moved.databaseFile.path, isNot(paths.databaseFile.path));
      final store = AttachmentStore(
        root: moved.dataDirectory,
        crypto: AttachmentCrypto(attachKey),
      );
      final hash = crypto.sha256.convert(attachmentPlain).toString();
      expect(await store.readBytes(hash), attachmentPlain);
    });

    test('can omit attachments', () async {
      if (!supported) return;
      final result = await createPackage(includeAttachments: false);
      expect(result.manifest.attachmentsIncluded, isFalse);
      expect(result.manifest.attachmentFileCount, 0);
      await const RecoveryPackageService().verify(
        archive: result.file,
        passphrase: _passphrase,
      );
    });

    test('the envelope carries the attachment key', () async {
      if (!supported) return;
      final result = await createPackage();
      final extracted = await Directory.systemTemp.createTemp(
        'locus-recovery-extract-',
      );
      addTearDown(() => extracted.delete(recursive: true));
      await const RecoveryPackageService().extractAndVerify(
        archive: result.file,
        passphrase: _passphrase,
        destination: extracted,
      );
      final bundle = RecoveryBundle.decode(
        await File(p.join(extracted.path, 'recovery.json')).readAsString(),
      );
      final opened = await RecoveryEnvelopeService.open(bundle, _passphrase);
      expect(opened.attachmentKey, attachKey);
    });

    test('a package excludes unreferenced blobs retained for undo', () async {
      if (!supported) return;
      final db = SqliteRuntime.open(paths.databaseFile.path);
      try {
        SqliteCipherRuntime.applyKey(
          db,
          CipherProfiles.active,
          activeKey.bytes,
        );
        db.execute('DELETE FROM attachments');
      } finally {
        db.dispose();
      }
      final result = await createPackage();
      expect(result.manifest.attachmentFileCount, 0);
    });

    test(
      'cross-install restore protects the previous attachment key and excludes temp files',
      () async {
        if (!supported) return;
        final result = await createPackage();
        final clean = await Directory.systemTemp.createTemp('locus-existing-');
        addTearDown(() async {
          DatabaseRuntimeContext.current = null;
          DatabaseSecurity.reset();
          if (await clean.exists()) await clean.delete(recursive: true);
        });
        final cleanKeys = InMemoryDatabaseKeyStore();
        final cleanAttachments = InMemoryAttachmentKeyStore();
        final cleanPaths = await _newEncryptedInstall(clean, cleanKeys);
        final oldKey = Uint8List.fromList(List.filled(32, 99));
        await cleanAttachments.write(oldKey);
        await _seedDatabase(
          cleanPaths,
          (await cleanKeys.listVersions()).single,
          oldKey,
          Uint8List.fromList(utf8.encode('previous')),
        );
        final temp = File(
          p.join(
            cleanPaths.dataDirectory.path,
            'attachments',
            'tmp',
            'view.txt',
          ),
        );
        await temp.create(recursive: true);
        final journal = await const RecoveryRestoreService().stage(
          paths: cleanPaths,
          package: result.file,
          passphrase: _passphrase,
          keyStore: cleanKeys,
          attachmentKeyStore: cleanAttachments,
        );
        await const RecoveryRestoreService().applyStagedLocked(
          paths: cleanPaths,
          keyStore: cleanKeys,
          attachmentKeyStore: cleanAttachments,
        );
        expect(
          await cleanAttachments.readPreserved(
            p.basename(journal.quarantineDirectory),
          ),
          oldKey,
        );
        expect(await cleanAttachments.read(), attachKey);
        expect(
          await Directory(
            journal.quarantineDirectory,
          ).list(recursive: true).any((f) => p.basename(f.path) == 'view.txt'),
          isFalse,
        );
      },
    );

    test(
      'a clean install applies the staged package and reads the blobs',
      () async {
        if (!supported) return;
        final result = await createPackage();

        final clean = await Directory.systemTemp.createTemp('locus-clean-');
        addTearDown(() async {
          DatabaseRuntimeContext.current = null;
          DatabaseSecurity.reset();
          if (await clean.exists()) await clean.delete(recursive: true);
        });
        final cleanKeys = InMemoryDatabaseKeyStore();
        final cleanAttachments = InMemoryAttachmentKeyStore();
        final cleanPaths = await _newEncryptedInstall(clean, cleanKeys);

        await const RecoveryRestoreService().stage(
          paths: cleanPaths,
          package: result.file,
          passphrase: _passphrase,
          keyStore: cleanKeys,
          attachmentKeyStore: cleanAttachments,
        );
        final applied = await const RecoveryRestoreService().applyStagedLocked(
          paths: cleanPaths,
          keyStore: cleanKeys,
          attachmentKeyStore: cleanAttachments,
        );
        expect(applied, isTrue);

        final restoredMetadata = await DatabaseMetadataStore(
          cleanPaths.metadataFile,
        ).read();
        expect(restoredMetadata!.databaseId, metadata.databaseId);
        expect(restoredMetadata.activeKeyId, metadata.activeKeyId);
        expect(await cleanAttachments.read(), attachKey);

        final restoredKey = await cleanKeys.read(metadata.activeKeyId);
        expect(restoredKey, isNotNull);
        final db = SqliteRuntime.open(cleanPaths.databaseFile.path);
        try {
          SqliteCipherRuntime.applyKey(
            db,
            CipherProfiles.active,
            restoredKey!.bytes,
          );
          expect(db.select('SELECT value FROM probe').single['value'], 'alpha');
          final identity = DatabaseIdentityStore.read(db);
          expect(identity!.databaseId, metadata.databaseId);
          expect(
            db.select(
              "SELECT value FROM app_settings WHERE key='backup.independent_directory'",
            ),
            isEmpty,
          );
        } finally {
          db.dispose();
        }

        final api = AttachmentCrypto(attachKey);
        final fileId = api.fileId(
          crypto.sha256.convert(attachmentPlain).toString(),
        );
        final restoredBlob = File(
          p.join(cleanPaths.dataDirectory.path, 'attachments', 'ab', fileId),
        );
        expect(await restoredBlob.exists(), isTrue);
        expect(
          api.openBytes(await restoredBlob.readAsBytes()),
          attachmentPlain,
        );

        DatabaseRuntimeContext.current = null;
        final reopened = await DatabaseBootstrap.open();
        expect(DatabaseSecurity.actualEncryptionEnabled, isTrue);
        await reopened.close();
      },
    );

    test('sealed file verification detects a flipped byte', () async {
      if (!supported) return;
      final api = AttachmentCrypto(attachKey);
      final sealed = api.sealBytes(attachmentPlain);
      sealed[sealed.length - 1] ^= 0xFF;
      final file = File(p.join(directory.path, 'tampered.bin'));
      await file.writeAsBytes(sealed, flush: true);
      await expectLater(
        api.sealedFileSha256(file),
        throwsA(isA<AttachmentBlobCorruptException>()),
      );
    });
  }, skip: supported ? null : 'SQLite3MC binary is not available here.');
}
