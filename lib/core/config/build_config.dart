import 'package:flutter/foundation.dart';

/// Compile-time switches used by release builds.
///
/// Flutter release builds on Android cannot read arbitrary process environment
/// variables, so deployment switches must be compiled in. Pass them explicitly:
///
/// ```text
/// flutter build windows --release \
///   --dart-define=LOCUS_DB_ENCRYPTION=true \
///   --dart-define=LOCUS_DB_MIGRATION=true
/// ```
///
/// Release builds encrypt new databases by default. Plaintext conversion
/// requires a separate opt-in.
abstract final class BuildConfig {
  static const bool encryptDatabase = bool.fromEnvironment(
    'LOCUS_DB_ENCRYPTION',
    defaultValue: kReleaseMode,
  );

  /// Allows startup to convert a recognized plaintext database. This is
  /// intentionally separate from [encryptDatabase].
  static const bool allowAutomaticDatabaseMigration = bool.fromEnvironment(
    'LOCUS_DB_MIGRATION',
  );
}
