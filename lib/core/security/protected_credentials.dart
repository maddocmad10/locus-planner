import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'atomic_file.dart';
import 'database_paths.dart';
import 'windows_dpapi_store.dart';

/// A per-key record exists but is malformed or lost. Ordinary I/O failures
/// still propagate so callers can retry without replacing any data.
class DamagedCredential extends StateError {
  DamagedCredential() : super('The protected record is damaged or missing.');
}

/// Read the legacy Windows DPAPI map without the plugin's destructive fallback.
/// Each migrated value lives in an independent atomically replaced record.
/// A separate presence marker distinguishes missing data from first use.
class ProtectedCredentials {
  const ProtectedCredentials({this.delegate, this.directory, this.legacy});
  final FlutterSecureStorage? delegate;
  final Directory? directory;
  final File? legacy;
  static Future<void> _tail = Future.value();

  Future<T> _serial<T>(Future<T> Function() work) {
    final result = _tail.then((_) => work());
    _tail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<File> _record(String key) async {
    final dir = directory ?? await DatabasePathsResolver.secureDataDirectory();
    return File(
      p.join(
        dir.path,
        'keys',
        '${sha256.convert(utf8.encode(key))}.credential',
      ),
    );
  }

  Future<List<int>?> _bytes(File file) async {
    try {
      return await file.readAsBytes();
    } on PathNotFoundException {
      return null;
    }
  }

  Future<Map<String, dynamic>?> _decode(File file) async {
    final bytes = await _bytes(file);
    if (bytes == null) return null;
    if (bytes.isEmpty) throw const FormatException('Empty credential');
    final decoded = jsonDecode(
      WindowsDpapiStore.unprotect(Uint8List.fromList(bytes)),
    );
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Invalid credential');
    }
    return decoded;
  }

  Future<File> _legacyFile() async =>
      legacy ??
      File(
        p.join(
          (await getApplicationSupportDirectory()).path,
          'flutter_secure_storage.dat',
        ),
      );

  Future<void> _save(File file, String key, String? value) async {
    // A protected tombstone prevents an obsolete legacy copy resurfacing.
    final marker = File('${file.path}.present');
    await AtomicFile.writeBytes(
      file,
      WindowsDpapiStore.protect(jsonEncode({'key': key, 'value': value})),
    );
    if (value == null) {
      await AtomicFile.deleteIfExists(marker);
    } else {
      await _ensureMarker(file);
    }
  }

  Future<void> _ensureMarker(File file) async {
    final marker = File('${file.path}.present');
    if (await _bytes(marker) == null) await AtomicFile.writeString(marker, '1');
  }

  Future<String?> read({required String key}) {
    if (!Platform.isWindows || delegate != null) {
      return (delegate ?? const FlutterSecureStorage()).read(key: key);
    }
    return _serial(() async {
      final file = await _record(key);
      Map<String, dynamic>? record;
      try {
        record = await _decode(file);
      } on FormatException {
        throw DamagedCredential();
      } on WindowsException catch (error) {
        // Invalid or truncated ciphertext (including ERROR_INVALID_PARAMETER). Other
        // errors (including an unavailable Windows profile) are retryable.
        const malformedData = {13, 87, 0x80090005, 0x80092002};
        if (!malformedData.contains(error.errorCode)) rethrow;
        throw DamagedCredential();
      }
      if (record != null) {
        if (record['key'] != key ||
            !record.containsKey('value') ||
            (record['value'] != null && record['value'] is! String)) {
          throw DamagedCredential();
        }
        if (record['value'] != null) await _ensureMarker(file);
        return record['value'] as String?;
      }
      if (await _bytes(File('${file.path}.present')) != null) {
        throw DamagedCredential();
      }
      final previous = await _legacyFile();
      final map = await _decode(previous);
      final old = map?[key] as String?;
      if (old != null) {
        await _save(file, key, old);
        map!.remove(key);
        await AtomicFile.writeBytes(
          previous,
          WindowsDpapiStore.protect(jsonEncode(map)),
        );
      }
      return old;
    });
  }

  Future<void> write({required String key, required String value}) {
    if (!Platform.isWindows || delegate != null) {
      return (delegate ?? const FlutterSecureStorage()).write(
        key: key,
        value: value,
      );
    }
    return _serial(() async => _save(await _record(key), key, value));
  }

  Future<void> delete({required String key}) {
    if (!Platform.isWindows || delegate != null) {
      return (delegate ?? const FlutterSecureStorage()).delete(key: key);
    }
    return _serial(() async {
      await _save(await _record(key), key, null);
      final previous = await _legacyFile();
      final map = await _decode(previous);
      if (map != null && map.containsKey(key)) {
        map.remove(key);
        await AtomicFile.writeBytes(
          previous,
          WindowsDpapiStore.protect(jsonEncode(map)),
        );
      }
    });
  }
}
