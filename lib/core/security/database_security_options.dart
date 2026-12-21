import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../config/build_config.dart';
import 'cipher_profile.dart';
import 'database_key_store.dart';

/// Process-wide configuration for the live-database encryption layer.
///
/// Release builds require encryption. Conversion of an existing plaintext
/// database uses a separate, explicit migration switch.
class DatabaseSecurityOptions {
  const DatabaseSecurityOptions.plaintext({this.dataDirectory})
    : encryptLiveDatabase = false,
      searchLegacyDirectories = true,
      allowAutomaticConversion = false,
      profile = CipherProfiles.active,
      keyStore = null,
      requireEncryptedAutomaticBackups = false;

  const DatabaseSecurityOptions.encrypted({
    this.profile = CipherProfiles.active,
    required this.keyStore,
    this.requireEncryptedAutomaticBackups = true,
    this.allowAutomaticConversion = false,
    this.dataDirectory,
    this.searchLegacyDirectories = true,
  }) : encryptLiveDatabase = true;

  final bool encryptLiveDatabase;

  /// Whether an existing recognized plaintext database may be converted
  /// automatically at startup.
  ///
  /// Kept separate from [encryptLiveDatabase] so enabling the cipher in a build
  /// cannot silently migrate production data before the recovery gates pass.
  final bool allowAutomaticConversion;
  final CipherProfile profile;

  /// Required when [encryptLiveDatabase] is true.
  final DatabaseKeyStore? keyStore;

  /// Keep the backup policy fail-closed even if live encryption is temporarily
  /// disabled (for example during a migration rollback).
  final bool requireEncryptedAutomaticBackups;

  /// Test/portable override for the sensitive-state directory.
  final Directory? dataDirectory;
  final bool searchLegacyDirectories;
}

abstract final class DatabaseSecurity {
  static DatabaseSecurityOptions options =
      const DatabaseSecurityOptions.plaintext();

  /// Whether the database connection that is actually open uses encryption.
  /// A build can enable encryption for new installs while still opening an
  /// existing plaintext database unchanged.
  static bool? _runtimeEncryptionEnabled;
  static bool _warnedAboutSmokePath = false;

  /// Both the profile override and the marker writer use this same check.
  /// Resolve the existing parent before checking containment so directory links
  /// cannot point the app at another profile.
  static File? smokeReadyFile(String? path) {
    if (path == null || path.isEmpty) return null;
    final file = File(path).absolute;
    try {
      if (p.extension(file.path).toLowerCase() == '.ready') {
        final temp = Directory.systemTemp.resolveSymbolicLinksSync();
        final parent = file.parent.resolveSymbolicLinksSync();
        final resolvedFile = File(p.join(parent, p.basename(file.path)));
        final kind = FileSystemEntity.typeSync(
          resolvedFile.path,
          followLinks: false,
        );
        // Use a fresh subdirectory to keep the test profile out of the temp root.
        if (p.isWithin(temp, parent) &&
            (kind == FileSystemEntityType.notFound ||
                kind == FileSystemEntityType.file)) {
          return resolvedFile;
        }
      }
    } on FileSystemException {
      // Missing or inaccessible parent. Fall back to the normal data path.
    }
    if (!_warnedAboutSmokePath) {
      _warnedAboutSmokePath = true;
      debugPrint('Ignoring an invalid Locus smoke-test marker path.');
    }
    return null;
  }

  static DatabaseSecurityOptions get current => options;

  static bool get liveEncryptionEnabled => options.encryptLiveDatabase;

  static bool get actualEncryptionEnabled =>
      _runtimeEncryptionEnabled ?? options.encryptLiveDatabase;

  static bool get backupsMustBeEncrypted {
    final runtime = _runtimeEncryptionEnabled;
    if (runtime != null) return runtime;
    return options.encryptLiveDatabase ||
        options.requireEncryptedAutomaticBackups;
  }

  static CipherProfile get profile => options.profile;

  static DatabaseKeyStore? get keyStore => options.keyStore;

  static void configure(DatabaseSecurityOptions value) {
    options = value;
    _runtimeEncryptionEnabled = null;
  }

  static void setRuntimeEncryption(bool enabled) {
    _runtimeEncryptionEnabled = enabled;
  }

  static void reset() {
    options = const DatabaseSecurityOptions.plaintext();
    _runtimeEncryptionEnabled = null;
  }

  /// Enables the layer from `LOCUS_DB_ENCRYPTION=1|true` or the compile-time
  /// `LOCUS_DB_ENCRYPTION` dart-define.
  ///
  /// `LOCUS_DB_MIGRATION=1|true` (or its dart-define) additionally permits
  /// automatic conversion of an existing plaintext database. Encryption can
  /// therefore be enabled in a build without silently migrating data.
  static void configureFromEnvironment({Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    final smokeDirectory = Platform.isWindows
        ? smokeReadyFile(env['LOCUS_SMOKE_READY_FILE'])?.parent
        : null;
    final flag = (env['LOCUS_DB_ENCRYPTION'] ?? '').toLowerCase();
    final migrationFlag = (env['LOCUS_DB_MIGRATION'] ?? '').toLowerCase();
    final enabled =
        kReleaseMode ||
        BuildConfig.encryptDatabase ||
        flag == '1' ||
        flag == 'true';
    final migrationEnabled =
        BuildConfig.allowAutomaticDatabaseMigration ||
        migrationFlag == '1' ||
        migrationFlag == 'true';
    if (enabled) {
      configure(
        DatabaseSecurityOptions.encrypted(
          keyStore: createDefaultDatabaseKeyStore(),
          allowAutomaticConversion: migrationEnabled,
          dataDirectory: smokeDirectory,
          searchLegacyDirectories: smokeDirectory == null,
        ),
      );
    } else {
      reset();
    }
  }
}
