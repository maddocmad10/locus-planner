import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'atomic_file.dart';
import 'cipher_profile.dart';
import 'database_file_inspector.dart';
import 'database_lifecycle_lock.dart';
import 'database_metadata.dart';
import 'database_parity_verifier.dart';
import 'database_security_options.dart';
import 'sqlite3mc.dart';

/// Every sensitive path used by the database lifecycle.
class DatabasePaths {
  const DatabasePaths({
    required this.dataDirectory,
    required this.databaseFile,
    this.legacyDocumentsFile,
  });

  static const databaseFileName = 'locus_planner.db';
  static const startFreshRequestFileName = 'start-fresh.json';

  final Directory dataDirectory;
  final File databaseFile;

  /// The old Documents copy, when one still exists. It stays a plaintext
  /// artifact until the user chooses to remove or archive it.
  final File? legacyDocumentsFile;

  File get metadataFile => File('${databaseFile.path}.meta.json');

  File get migrationJournalFile => File('${databaseFile.path}.migration.json');

  /// Crash-safe progress of a raw or logical restore (Phase C).
  File get restoreJournalFile => File('${databaseFile.path}.restore.json');

  /// A pending "start fresh" request, applied at the next startup.
  File get startFreshRequestFile =>
      File(p.join(dataDirectory.path, startFreshRequestFileName));

  /// Managed recovery envelopes created from the Settings card.
  Directory get recoveryEnvelopesDirectory =>
      Directory(p.join(dataDirectory.path, 'recovery', 'envelopes'));

  /// Crash-safe progress of a DEK rotation.
  File get rotationJournalFile => File('${databaseFile.path}.rotation.json');

  /// Cross-process advisory lock for database lifecycle operations.
  File get lifecycleLockFile => File('${databaseFile.path}.lifecycle.lock');

  Directory get quarantineDirectory =>
      Directory(p.join(dataDirectory.path, 'quarantine'));

  Directory get backupsDirectory =>
      Directory(p.join(dataDirectory.path, 'backups'));

  /// SQLite main file, WAL, SHM and rollback journal.
  List<File> get databaseAndSidecars => <File>[
    databaseFile,
    ...DatabaseFileInspector.sidecars(databaseFile),
  ];
}

/// Resolves the non-roaming data directory and performs the one-time move from
/// the legacy roaming/Documents locations.
abstract final class DatabasePathsResolver {
  static Future<DatabasePaths> resolve({
    DatabaseSecurityOptions? options,
    Directory? legacySupportDirectory,
    Directory? legacyDocumentsDirectory,
  }) async {
    final security = options ?? DatabaseSecurity.current;
    final configured = security.dataDirectory;
    final dataDirectory = configured ?? await secureDataDirectory();
    await dataDirectory.create(recursive: true);

    final databaseFile = File(
      p.join(dataDirectory.path, DatabasePaths.databaseFileName),
    );
    if (!security.searchLegacyDirectories) {
      return DatabasePaths(
        dataDirectory: dataDirectory,
        databaseFile: databaseFile,
        legacyDocumentsFile: null,
      );
    }
    // A start-fresh request intentionally leaves the data directory without a
    // database. Never resurrect a legacy copy while that request is pending.
    final startFreshPending = await File(
      p.join(dataDirectory.path, DatabasePaths.startFreshRequestFileName),
    ).exists();
    final legacySupport =
        legacySupportDirectory ?? await _legacySupportDirectory();
    final legacySupportFile = File(
      p.join(legacySupport.path, DatabasePaths.databaseFileName),
    );
    final documentsDirectory =
        legacyDocumentsDirectory ?? await _documentsDirectory();
    final legacyDocumentsFile = File(
      p.join(documentsDirectory.path, DatabasePaths.databaseFileName),
    );

    var resolvedFile = databaseFile;
    if (!await databaseFile.exists() && !startFreshPending) {
      for (final legacy in [legacySupportFile, legacyDocumentsFile]) {
        if (!await legacy.exists() ||
            p.equals(legacy.path, databaseFile.path)) {
          continue;
        }
        final lock = DatabaseLifecycleLock(
          File('${databaseFile.path}.lifecycle.lock'),
        );
        resolvedFile = await lock.withLock(
          DatabaseLockMode.exclusive,
          () async {
            if (await databaseFile.exists()) return databaseFile;
            final sourceLock = DatabaseLifecycleLock(
              File('${legacy.path}.lifecycle.lock'),
            );
            try {
              return await sourceLock.withLock(
                DatabaseLockMode.exclusive,
                () async {
                  for (final suffix in [
                    '.migration.json',
                    '.rotation.json',
                    '.restore.json',
                  ]) {
                    if (await File('${legacy.path}$suffix').exists()) {
                      return legacy;
                    }
                  }
                  await _moveLegacyDatabase(legacy, databaseFile, security);
                  return databaseFile;
                },
              );
            } catch (_) {
              // Keep the original location usable if the key, storage or
              // a complete snapshot is unavailable.
              return legacy;
            }
          },
        );
        break;
      }
    }

    return DatabasePaths(
      // Keep every security sidecar next to the database that is actually in
      // use. When a legacy in-place fallback is selected, metadata and the
      // migration journal must be found there, not in the new directory.
      dataDirectory: resolvedFile.parent,
      databaseFile: resolvedFile,
      legacyDocumentsFile: await legacyDocumentsFile.exists()
          ? legacyDocumentsFile
          : null,
    );
  }

  /// Windows uses `%LOCALAPPDATA%` so the database and its key do not roam.
  /// Android's application-support directory is already app-private.
  static Future<Directory> secureDataDirectory() async {
    if (Platform.isWindows) {
      final localAppData = Platform.environment['LOCALAPPDATA'];
      if (localAppData != null && localAppData.isNotEmpty) {
        return Directory(p.join(localAppData, 'LocusPlanner'));
      }
    }
    return getApplicationSupportDirectory();
  }

  static Future<Directory> _legacySupportDirectory() async {
    try {
      return await getApplicationSupportDirectory();
    } catch (_) {
      // Some hosts have no support-directory plugin. Use the portable fallback.
      return Directory.current;
    }
  }

  static Future<Directory> _documentsDirectory() async {
    try {
      return await getApplicationDocumentsDirectory();
    } catch (_) {
      // Some hosts have no documents-directory plugin. Use the portable fallback.
      return Directory.current;
    }
  }

  /// Publish the database last so a restart can never select a partial move.
  static Future<void> _moveLegacyDatabase(
    File source,
    File target,
    DatabaseSecurityOptions security,
  ) async {
    final work = await target.parent.createTemp('.move-');
    final snapshot = File(p.join(work.path, 'snapshot.db'));
    try {
      final kind = await DatabaseFileInspector.classify(source);
      final metadata = File('${source.path}.meta.json');
      CipherProfile? profile;
      Uint8List? dek;
      if (kind != DatabaseFileKind.plaintext) {
        final identity = await DatabaseMetadataStore(metadata).read();
        if (identity != null) {
          profile = CipherProfiles.byId(identity.cipherProfileId);
          dek = (await security.keyStore?.read(identity.activeKeyId))?.bytes;
        }
        if (profile == null || dek == null) {
          throw StateError(
            'Legacy database needs its encryption key for relocation.',
          );
        }
      }
      final db = SqliteRuntime.open(source.path);
      try {
        if (profile != null) SqliteCipherRuntime.applyKey(db, profile, dek!);
        final escaped = snapshot.path.replaceAll("'", "''");
        db.execute("VACUUM INTO '$escaped'");
      } finally {
        db.dispose();
      }
      final copy = SqliteRuntime.open(snapshot.path);
      try {
        if (profile != null) SqliteCipherRuntime.applyKey(copy, profile, dek!);
        DatabaseParityVerifier.requireIntegrity(copy);
      } finally {
        copy.dispose();
      }
      for (final name in ['ab', 'thumbs']) {
        final blobs = Directory(
          p.join(source.parent.path, 'attachments', name),
        );
        if (!await blobs.exists()) continue;
        await for (final entry in blobs.list(followLinks: false)) {
          if (entry is! File) {
            throw FileSystemException(
              'Unexpected attachment entry',
              entry.path,
            );
          }
          final dest = File(
            p.join(
              target.parent.path,
              'attachments',
              name,
              p.basename(entry.path),
            ),
          );
          await AtomicFile.copyAndVerify(entry, dest);
        }
      }
      if (await metadata.exists()) {
        await AtomicFile.copyAndVerify(
          metadata,
          File('${target.path}.meta.json'),
        );
      }
      await AtomicFile.flushFile(snapshot);
      await AtomicFile.replaceAtomically(snapshot, target);
    } finally {
      try {
        await work.delete(recursive: true);
      } on FileSystemException {
        // Cleanup must not switch a successfully published database back to the old path.
      }
    }
  }
}
