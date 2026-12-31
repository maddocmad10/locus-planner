import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../../../core/db/app_database.dart';
import '../../../core/security/cipher_profile.dart';
import '../../../core/security/database_identity.dart';
import '../../../core/security/database_key_service.dart';
import '../../../core/security/database_key_store.dart';
import '../../../core/security/database_lifecycle_lock.dart';
import '../../../core/security/database_metadata.dart';
import '../../../core/security/database_paths.dart';
import '../../../core/security/sqlite3mc.dart';
import '../../../core/services/error_log_service.dart';
import 'mobile_reminder_service.dart';

/// The Android job reads the current database without running bootstrap,
/// migration, recovery, or writing back to the database. Pending maintenance
/// remains the responsibility of normal app startup.
Future<void> refillAndroidReminders(MethodChannel channel) async {
  try {
    final dataDirectory = await DatabasePathsResolver.secureDataDirectory();
    final paths = DatabasePaths(
      dataDirectory: dataDirectory,
      databaseFile: File(
        p.join(dataDirectory.path, DatabasePaths.databaseFileName),
      ),
    );
    final plan = await readBackgroundReminderPlan(paths);
    await channel.invokeMethod<void>('publish', {
      'enabled': plan != null,
      'eventsEnabled': plan?.eventsEnabled ?? false,
      'tasksEnabled': plan?.tasksEnabled ?? false,
      'refreshBy': plan?.refreshBy?.millisecondsSinceEpoch,
      'reminders': [
        for (final reminder in plan?.reminders ?? const []) reminder.toMap(),
      ],
    });
  } on Object catch (error, stack) {
    await ErrorLogService.log(error, stack);
    await channel.invokeMethod<void>('defer');
  }
}

Future<MobileReminderPlan?> readBackgroundReminderPlan(
  DatabasePaths paths, {
  DatabaseKeyStore? keyStore,
}) async {
  if (!await paths.databaseFile.exists()) {
    throw StateError('Planner database is absent.');
  }
  return DatabaseLifecycleLock(paths.lifecycleLockFile).withLock(
    DatabaseLockMode.shared,
    () async {
      for (final file in [
        paths.startFreshRequestFile,
        paths.migrationJournalFile,
        paths.rotationJournalFile,
        paths.restoreJournalFile,
      ]) {
        if (await file.exists()) {
          throw StateError('Planner maintenance pending.');
        }
      }
      final metadata = await DatabaseMetadataStore(paths.metadataFile).read();
      if (metadata?.encryptionEnabled == true) {
        Sqlite3mcLoader.ensureConfigured();
      }
      final connection = SqliteRuntime.open(
        paths.databaseFile.path,
        mode: sqlite.OpenMode.readOnly,
      );
      AppDatabase? drift;
      try {
        if (metadata != null && metadata.encryptionEnabled) {
          final profile = CipherProfiles.byId(metadata.cipherProfileId);
          if (profile == null) throw StateError('Unsupported cipher profile.');
          final keys = DatabaseKeyService(
            keyStore ?? createDefaultDatabaseKeyStore(),
          );
          await keys.requireSingleActiveKey();
          final key = await keys.requireValid(
            keyId: metadata.activeKeyId,
            databaseId: metadata.databaseId,
            generation: metadata.keyGeneration,
            cipherProfileId: metadata.cipherProfileId,
          );
          SqliteCipherRuntime.applyKey(connection, profile, key.bytes);
          final identity = DatabaseIdentityStore.read(connection);
          if (identity == null) throw StateError('Planner identity is absent.');
          identity.requireMatches(metadata);
        }
        if (connection.select('PRAGMA user_version').single['user_version'] !=
            AppDatabase.currentSchemaVersion) {
          throw StateError('Planner upgrade pending.');
        }
        final database = AppDatabase.forReminderRead(
          NativeDatabase.opened(connection),
        );
        drift = database;
        return await database.transaction(
          () => buildMobileReminderPlan(database),
        );
      } finally {
        if (drift == null) {
          connection.dispose();
        } else {
          await drift.close();
        }
      }
    },
  );
}
