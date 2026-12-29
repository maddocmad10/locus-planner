import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show Digest;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../db/app_database.dart';
import '../services/attachments/attachment_crypto.dart';
import '../services/attachments/attachment_key_store.dart';
import '../utils/app_clock.dart';
import 'atomic_file.dart';
import 'cipher_profile.dart';
import 'database_file_inspector.dart';
import 'database_identity.dart';
import 'database_key_store.dart';
import 'database_lifecycle_lock.dart';
import 'database_metadata.dart';
import 'database_parity_verifier.dart';
import 'database_paths.dart';
import 'database_security_errors.dart';
import 'recovery_envelope.dart';
import 'recovery_package_manifest.dart';
import 'recovery_package_service.dart';
import 'restore_journal.dart';
import 'sqlite3mc.dart';

/// Stages and applies raw `.locusrecovery` packages.
///
/// Staging never touches the live database. The recovered DEK and attachment
/// key wait in OS-protected staged slots until [applyStagedLocked] runs under
/// the exclusive lifecycle lock at the next startup.
class RecoveryRestoreService {
  const RecoveryRestoreService();

  static const _stagedRollbackPrefix = 'rollback-';

  Future<RestoreJournal> stage({
    required DatabasePaths paths,
    required File package,
    required String passphrase,
    required DatabaseKeyStore keyStore,
    required AttachmentKeyStore attachmentKeyStore,
    bool allowLegacy = false,
  }) async {
    final lock = DatabaseLifecycleLock(paths.lifecycleLockFile);
    return lock.withLock(DatabaseLockMode.exclusive, () async {
      final journalStore = RestoreJournalStore(paths.restoreJournalFile);
      if (await paths.startFreshRequestFile.exists()) {
        throw const DatabaseSecurityException(
          DatabaseSecurityErrorCode.recoveryRequired,
          'Start fresh is pending. Restart Locus before staging a restore.',
        );
      }
      final existing = await journalStore.read();
      // A restore interrupted after installation may need to unwrap its keys
      // again. Only the original package may resume that journal.
      final packageHash = await AtomicFile.checksum(package);
      if (existing != null &&
          (existing.stage != RestoreStage.installed ||
              existing.packageSha256 != packageHash)) {
        throw const DatabaseSecurityException(
          DatabaseSecurityErrorCode.recoveryRequired,
          'A restore is pending. Restart Locus to finish it. To recover an '
          'interrupted installation, select the original package.',
        );
      }
      final stamp = AppClock.now().microsecondsSinceEpoch;
      final recovery = Directory(p.join(paths.dataDirectory.path, 'recovery'));
      await recovery.create(recursive: true);
      final staging = await recovery.createTemp('staged-$stamp-');
      final service = const RecoveryPackageService();
      RecoveryPackageManifest? manifest;
      OpenedRecoveryBundle? opened;
      try {
        manifest = await service.extractAndVerify(
          archive: package,
          passphrase: passphrase,
          destination: staging,
        );
        if (manifest.legacy && !allowLegacy && existing == null) {
          throw const RecoveryPackageException(
            'Confirm the older recovery package before staging it.',
          );
        }
        final storedEnvelope = File(p.join(staging.path, 'recovery.json'));
        final bundle = RecoveryBundle.decode(
          await storedEnvelope.readAsString(),
        );
        opened = await RecoveryEnvelopeService.open(bundle, passphrase);
        _requireIdentity(manifest, opened);

        if (manifest.attachmentsIncluded && opened.attachmentKey == null) {
          throw const DatabaseSecurityException(
            DatabaseSecurityErrorCode.recoveryRequired,
            'The recovery package contains attachments but no attachment key.',
          );
        }

        final previous = await DatabaseMetadataStore(paths.metadataFile).read();
        final now = AppClock.now().toUtc();
        final stagedKey = DatabaseKeyRecord(
          keyId: manifest.keyId,
          generation: manifest.keyGeneration,
          databaseId: manifest.databaseId,
          cipherProfileId: manifest.cipherProfileId,
          bytes: opened.dek,
          createdAt: now,
          active: false,
        );
        await keyStore.writeStaged(stagedKey);
        if (opened.attachmentKey != null) {
          await attachmentKeyStore.writeStaged(opened.attachmentKey!);
        } else {
          await attachmentKeyStore.clearStaged();
        }

        if (existing != null) {
          final resumed = existing.withStagedDirectory(staging.path);
          await journalStore.write(resumed);
          await _deleteDirectory(Directory(existing.stagedDirectory));
          return resumed;
        }
        final journal = RestoreJournal(
          packageSha256: packageHash,
          manifestSha256: opened.manifestDigest == null
              ? null
              : Digest(opened.manifestDigest!).toString(),
          stagedDirectory: staging.path,
          quarantineDirectory: p.join(
            paths.quarantineDirectory.path,
            'raw-restore-$stamp',
          ),
          databaseId: manifest.databaseId,
          keyId: manifest.keyId,
          keyGeneration: manifest.keyGeneration,
          cipherProfileId: manifest.cipherProfileId,
          databaseSha256: manifest.databaseSha256,
          databaseBytes: manifest.databaseBytes,
          schemaVersion: manifest.schemaVersion,
          attachmentsIncluded: manifest.attachmentsIncluded,
          attachmentCount: manifest.attachmentFileCount,
          replaceAttachmentStore: manifest.attachmentsIncluded,
          previousDatabaseId: previous?.databaseId ?? '',
          previousKeyId: previous?.activeKeyId ?? '',
          previousKeyGeneration: previous?.keyGeneration ?? 0,
          previousCipherProfileId: previous?.cipherProfileId ?? '',
          previousDatabaseFile:
              previous?.databaseFile ?? p.basename(paths.databaseFile.path),
          startedAt: now,
          updatedAt: now,
        );
        await journalStore.write(journal);
        return journal;
      } catch (error) {
        if (existing == null) {
          await keyStore.deleteStaged(manifest?.keyId ?? '');
          await attachmentKeyStore.clearStaged();
        }
        await _deleteDirectory(staging);
        if (error is DatabaseSecurityException) rethrow;
        if (error is RecoveryPackageException) {
          throw DatabaseSecurityException(
            DatabaseSecurityErrorCode.recoveryRequired,
            error.message,
            cause: error,
          );
        }
        throw DatabaseSecurityException(
          DatabaseSecurityErrorCode.recoveryRequired,
          'The recovery package could not be staged.',
          cause: error,
        );
      }
    });
  }

  /// Applies a staged restore. The caller must already hold the exclusive
  /// lifecycle lock (DatabaseBootstrap calls this before classification).
  ///
  /// Returns true when a staged restore was present and applied.
  Future<bool> applyStagedLocked({
    required DatabasePaths paths,
    required DatabaseKeyStore keyStore,
    required AttachmentKeyStore attachmentKeyStore,
  }) async {
    final journalStore = RestoreJournalStore(paths.restoreJournalFile);
    final initial = await journalStore.read();
    if (initial == null) return false;
    var journal = initial;
    final staging = Directory(journal.stagedDirectory);
    final quarantine = Directory(journal.quarantineDirectory);
    final liveFiles = [
      ...paths.databaseAndSidecars,
      paths.metadataFile,
      paths.migrationJournalFile,
      paths.rotationJournalFile,
    ];
    final attachments = Directory(
      p.join(paths.dataDirectory.path, 'attachments'),
    );
    final oldAttachments = Directory(p.join(quarantine.path, 'attachments'));
    final absentAttachments = File(
      p.join(quarantine.path, 'attachments.absent'),
    );

    final inventory = File(p.join(quarantine.path, 'rollback-files.json'));

    Future<void> cleanUp(RestoreJournal finished) async {
      await keyStore.deleteStaged(finished.keyId);
      await attachmentKeyStore.clearStaged();
      await _deleteDirectory(staging);
      await journalStore.clear();
    }

    Future<void> rollback(RestoreJournal pending) async {
      // Only a completed quarantine establishes that an absent file was
      // originally absent. Each saved file stays available across retries.
      final hashes =
          jsonDecode(await inventory.readAsString()) as Map<String, dynamic>;
      for (final live in liveFiles) {
        final name = p.basename(live.path);
        if (!hashes.containsKey(name)) {
          throw StateError('Incomplete rollback inventory');
        }
        final digest = hashes[name] as String?;
        if (digest != null) {
          await AtomicFile.verifyFile(
            File(p.join(quarantine.path, name)),
            digest,
          );
        }
      }
      for (final live in liveFiles) {
        final name = p.basename(live.path);
        if (hashes[name] != null) {
          await AtomicFile.copyAndVerify(
            File(p.join(quarantine.path, name)),
            live,
          );
        } else if (await live.exists()) {
          await live.delete();
        }
      }
      if (pending.replaceAttachmentStore && await oldAttachments.exists()) {
        if (await attachments.exists()) {
          await attachments.delete(recursive: true);
        }
        await oldAttachments.rename(attachments.path);
      } else if (await absentAttachments.exists() &&
          await attachments.exists()) {
        await attachments.delete(recursive: true);
      }
      await journalStore.write(pending.advance(RestoreStage.cancelled));
      await cleanUp(pending);
    }

    if (journal.isComplete) {
      await cleanUp(journal);
      return false;
    }
    if (journal.stage == RestoreStage.rollingBack) {
      await rollback(journal);
      return false;
    }

    Sqlite3mcLoader.ensureConfigured();
    final stagedDatabase = File(p.join(staging.path, 'locus_planner.db'));
    final profile = CipherProfiles.byId(journal.cipherProfileId);
    if (profile == null) {
      throw const DatabaseSecurityException(
        DatabaseSecurityErrorCode.unsupportedEncryption,
        'This build does not support the package cipher profile.',
      );
    }
    try {
      final pendingKey = await keyStore.readStaged(journal.keyId);
      // Older builds removed the staged key immediately after promotion.
      // Verify its active replacement against the actual staged snapshot.
      final key = pendingKey ?? await keyStore.read(journal.keyId);
      if (key == null ||
          key.databaseId != journal.databaseId ||
          key.generation != journal.keyGeneration ||
          key.cipherProfileId != journal.cipherProfileId) {
        throw const DatabaseSecurityException(
          DatabaseSecurityErrorCode.recoveryRequired,
          'The recovery database key is missing or does not match the package.',
        );
      }
      if (!await stagedDatabase.exists() ||
          await stagedDatabase.length() != journal.databaseBytes ||
          await AtomicFile.checksum(stagedDatabase) != journal.databaseSha256) {
        throw const DatabaseSecurityException(
          DatabaseSecurityErrorCode.recoveryRequired,
          'The staged recovery database is missing or failed its checksum.',
        );
      }
      final identity = _readVerifiedIdentity(
        stagedDatabase,
        profile,
        key.bytes,
        journal,
      );
      Uint8List? attachmentKey;
      var entries = const <RecoveryPackageAttachment>[];
      if (journal.attachmentsIncluded) {
        attachmentKey = await attachmentKeyStore.readStaged();
        // After installation the keys may be promoted independently. The
        // authenticated attachment checks below also apply to the live key.
        if (attachmentKey == null &&
            (journal.stage == RestoreStage.installed || pendingKey == null)) {
          attachmentKey = await attachmentKeyStore.read();
        }
        if (attachmentKey == null) {
          throw const DatabaseSecurityException(
            DatabaseSecurityErrorCode.recoveryRequired,
            'The staged attachment key is missing. Stage the package again.',
          );
        }
        final sealed = File(p.join(staging.path, 'manifest.enc'));
        final digest = journal.manifestSha256;
        if (digest != null) await AtomicFile.verifyFile(sealed, digest);
        final legacy = digest == null && !await sealed.exists();
        final inventoryFile = legacy
            ? File(p.join(staging.path, 'manifest.json'))
            : sealed;
        final manifest = RecoveryPackageService.decodeManifest(
          await inventoryFile.readAsBytes(),
          key.bytes,
          legacy: legacy,
        );
        if (manifest.databaseSha256 != journal.databaseSha256) {
          throw const DatabaseSecurityException(
            DatabaseSecurityErrorCode.recoveryRequired,
            'The attachment inventory belongs to another snapshot.',
          );
        }
        entries = manifest.attachments;
        if (entries.isEmpty || entries.length != journal.attachmentCount) {
          throw const DatabaseSecurityException(
            DatabaseSecurityErrorCode.recoveryRequired,
            'The staged attachment inventory is incomplete.',
          );
        }
        final crypto = AttachmentCrypto(attachmentKey);
        for (final entry in entries) {
          final file = File(p.join(staging.path, entry.archivePath));
          await AtomicFile.verifyFile(file, entry.sealedSha256);
          final hash = await crypto.sealedFileSha256(file);
          if (!entry.thumbnail && hash != entry.sha256) {
            throw const DatabaseSecurityException(
              DatabaseSecurityErrorCode.recoveryRequired,
              'A staged attachment failed its content check.',
            );
          }
        }
      }

      if (journal.replaceAttachmentStore &&
          journal.stage != RestoreStage.installed &&
          await attachments.exists() &&
          !await oldAttachments.exists()) {
        final previous = await attachmentKeyStore.read();
        if (previous != null) {
          final slot = p.basename(quarantine.path);
          await attachmentKeyStore.preserve(slot, previous);
          final saved = await attachmentKeyStore.readPreserved(slot);
          if (saved == null || !listEquals(saved, previous)) {
            throw StateError('Could not preserve the previous attachment key.');
          }
        }
      }
      if (journal.stage == RestoreStage.staged) {
        await quarantine.create(recursive: true);
        final hashes = <String, String?>{};
        for (final live in liveFiles) {
          final name = p.basename(live.path);
          final saved = File(p.join(quarantine.path, name));
          // An older interrupted restore may already have moved the original.
          if (await live.exists() && !await saved.exists()) {
            await AtomicFile.copyAndVerify(live, saved);
          }
          hashes[name] = await saved.exists()
              ? await AtomicFile.checksum(saved)
              : null;
        }
        await AtomicFile.writeString(inventory, jsonEncode(hashes));
        if (journal.replaceAttachmentStore &&
            !await attachments.exists() &&
            !await oldAttachments.exists()) {
          await AtomicFile.writeString(absentAttachments, 'absent');
        }
        final prepared = journal.advance(RestoreStage.prepared);
        await journalStore.write(prepared);
        journal = prepared;
      }
      if (journal.stage == RestoreStage.prepared) {
        // Always install the verified bytes, even when this backup came
        // from the same installation and has the same key and identity.
        for (final file in [
          ...DatabaseFileInspector.sidecars(paths.databaseFile),
          paths.migrationJournalFile,
          paths.rotationJournalFile,
        ]) {
          if (await file.exists()) await file.delete();
        }
        await AtomicFile.copyAndVerify(stagedDatabase, paths.databaseFile);
        _readVerifiedIdentity(paths.databaseFile, profile, key.bytes, journal);
        if (journal.replaceAttachmentStore) {
          if (await attachments.exists() &&
              !await oldAttachments.exists() &&
              !await absentAttachments.exists()) {
            final temp = Directory(p.join(attachments.path, 'tmp'));
            if (await temp.exists()) await temp.delete(recursive: true);
            await attachments.rename(oldAttachments.path);
          }
          for (final entry in entries) {
            await AtomicFile.copyAndVerify(
              File(p.join(staging.path, entry.archivePath)),
              File(p.join(paths.dataDirectory.path, entry.archivePath)),
            );
          }
        }
        await DatabaseMetadataStore(paths.metadataFile).write(
          DatabaseMetadata(
            databaseId: journal.databaseId,
            activeKeyId: journal.keyId,
            keyGeneration: journal.keyGeneration,
            cipherProfileId: journal.cipherProfileId,
            encryptionEnabled: true,
            databaseFile: p.basename(paths.databaseFile.path),
            createdAt: identity.createdAt,
            lastOpenedAt: AppClock.now().toUtc(),
          ),
        );
        final installed = journal.advance(RestoreStage.installed);
        await journalStore.write(installed);
        journal = installed;
      }

      // Also runs on an installed journal resumed after an interrupted upgrade.
      _resetSync(paths.databaseFile, profile, key.bytes, journal);

      // File installation is durable. Key promotion can now be replayed
      // without writing over the quarantined originals or losing staged keys.
      final existing = await keyStore.read(journal.keyId);
      if (existing != null && existing.hex != key.hex) {
        await keyStore.writeStaged(
          DatabaseKeyRecord(
            keyId: '$_stagedRollbackPrefix${journal.previousKeyId}',
            generation: existing.generation,
            databaseId: existing.databaseId,
            cipherProfileId: existing.cipherProfileId,
            bytes: existing.bytes,
            createdAt: existing.createdAt,
          ),
        );
      }
      await keyStore.write(key.copyWith(active: true));
      await keyStore.markActive(journal.keyId);
      if (attachmentKey != null) await attachmentKeyStore.write(attachmentKey);
      final applied = journal.advance(RestoreStage.applied);
      await journalStore.write(applied);
      journal = applied;
    } catch (error) {
      if (journal.stage == RestoreStage.prepared) {
        final reverting = journal.advance(RestoreStage.rollingBack);
        await journalStore.write(reverting);
        await rollback(reverting);
      } else if (journal.stage == RestoreStage.staged) {
        // Preparation only copied files. Older versions could have moved
        // originals before updating the journal, so return missing originals.
        for (final live in liveFiles) {
          final saved = File(p.join(quarantine.path, p.basename(live.path)));
          if (!await live.exists() && await saved.exists()) {
            await AtomicFile.copyAndVerify(saved, live);
          }
        }
        if (!await attachments.exists() && await oldAttachments.exists()) {
          await oldAttachments.rename(attachments.path);
        }
        await journalStore.write(journal.advance(RestoreStage.cancelled));
        await cleanUp(journal);
      }
      if (error is DatabaseSecurityException) rethrow;
      throw DatabaseSecurityException(
        DatabaseSecurityErrorCode.recoveryRequired,
        'The recovery package could not be applied.',
        cause: error,
      );
    }
    await cleanUp(journal);
    return true;
  }

  /// Keep the recovered data identity, but never resurrect a peer grant or
  /// resume another device's pending sync session. This runs before startup.
  void _resetSync(
    File file,
    CipherProfile profile,
    Uint8List dek,
    RestoreJournal journal,
  ) {
    final db = SqliteRuntime.open(file.path);
    try {
      SqliteCipherRuntime.applyKey(db, profile, dek);
      db.execute('BEGIN IMMEDIATE');
      final identity = DatabaseIdentityStore.read(db);
      if (identity?.databaseId != journal.databaseId ||
          identity?.keyId != journal.keyId) {
        throw const DatabaseSecurityException(
          DatabaseSecurityErrorCode.identityMismatch,
          'The installed database does not match the restore journal.',
        );
      }
      final tables = db
          .select("SELECT name FROM sqlite_master WHERE type='table'")
          .map((row) => row['name'])
          .toSet();
      for (final table in const [
        'snapshot_item',
        'snapshot_session',
        'snapshot_recovery_map',
        'sync_peer_progress',
        'sync_peer_exchange',
        'sync_change_receipts',
        'sync_outbox',
      ]) {
        if (tables.contains(table)) db.execute('DELETE FROM $table');
      }
      // Backup destinations and health records are specific to this install.
      for (final setting in const [
        AppDatabase.lastAutoBackupSettingKey,
        AppDatabase.backupIndependentDirectoryKey,
        AppDatabase.backupIndependentVerifiedKey,
        AppDatabase.backupIndependentPathKey,
        AppDatabase.backupIndependentFailureKey,
        AppDatabase.backupHealthLastAttemptKey,
        AppDatabase.backupHealthLastFailureKey,
        AppDatabase.backupHealthLastVerifiedKey,
        AppDatabase.backupHealthLastVerifiedFileKey,
        AppDatabase.backupHealthFormatKey,
        AppDatabase.backupHealthAttachmentsKey,
        AppDatabase.backupHealthMissingFilesKey,
        AppDatabase.backupSetupLaterKey,
      ]) {
        db.execute('DELETE FROM app_settings WHERE key=?', [setting]);
      }
      db.execute('DELETE FROM app_settings WHERE key IN (?, ?, ?)', [
        AppDatabase.syncTlsPrivateKeySettingKey,
        AppDatabase.syncTlsCertificateSettingKey,
        AppDatabase.syncOutboxPrunedThroughSettingKey,
      ]);
      final settings = {
        AppDatabase.syncServerPairedClientsSettingKey: '[]',
        AppDatabase.syncServerEnabledSettingKey: '0',
        AppDatabase.syncRebaseRequiredSettingKey: '1',
        AppDatabase.syncEpochSettingKey: const Uuid().v4(),
        AppDatabase.syncDeviceIdSettingKey: const Uuid().v4(),
      };
      for (final setting in settings.entries) {
        db.execute(
          'INSERT OR REPLACE INTO app_settings (key, value) VALUES (?, ?)',
          [setting.key, setting.value],
        );
      }
      db.execute('COMMIT');
    } finally {
      db.dispose();
    }
  }

  DatabaseIdentity _readVerifiedIdentity(
    File file,
    CipherProfile profile,
    Uint8List dek,
    RestoreJournal journal,
  ) {
    final db = SqliteRuntime.open(file.path);
    try {
      SqliteCipherRuntime.applyKey(db, profile, dek);
      DatabaseParityVerifier.requireIntegrity(db);
      final identity = DatabaseIdentityStore.read(db);
      if (identity == null) {
        throw const DatabaseSecurityException(
          DatabaseSecurityErrorCode.identityMismatch,
          'The staged database has no identity anchor.',
        );
      }
      if (identity.databaseId != journal.databaseId ||
          identity.keyId != journal.keyId ||
          identity.keyGeneration != journal.keyGeneration ||
          identity.cipherProfileId != journal.cipherProfileId) {
        throw const DatabaseSecurityException(
          DatabaseSecurityErrorCode.identityMismatch,
          'The staged database identity does not match the restore journal.',
        );
      }
      return identity;
    } finally {
      db.dispose();
    }
  }

  static void _requireIdentity(
    RecoveryPackageManifest manifest,
    OpenedRecoveryBundle opened,
  ) {
    if (manifest.databaseId != opened.databaseId ||
        manifest.keyId != opened.keyId ||
        manifest.keyGeneration != opened.keyGeneration ||
        manifest.cipherProfileId != opened.cipherProfileId) {
      throw const DatabaseSecurityException(
        DatabaseSecurityErrorCode.identityMismatch,
        'The recovery envelope identity does not match the manifest.',
      );
    }
  }

  static Future<void> _deleteDirectory(Directory directory) async {
    try {
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    } on FileSystemException {
      // Best effort.
    }
  }
}
