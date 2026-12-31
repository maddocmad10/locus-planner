import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:pointycastle/api.dart'
    show AEADParameters, InvalidCipherTextException, KeyParameter;
import 'package:pointycastle/block/aes.dart';
import 'package:pointycastle/block/modes/gcm.dart';
import 'package:unorm_dart/unorm_dart.dart' as unorm;

import '../../db/app_database.dart';
import '../../utils/app_clock.dart';
import '../../security/atomic_file.dart';
import '../crypto/key_derivation.dart';
import '../data_export_service.dart';
import 'attachment_images.dart';
import 'attachment_service.dart';
import 'attachment_types.dart';

/// Thrown when an archive cannot be built, opened or verified.
class LocusArchiveException implements Exception {
  const LocusArchiveException(this.message);

  final String message;

  @override
  String toString() => 'LocusArchiveException: $message';
}

class ArchiveBuildResult {
  const ArchiveBuildResult({
    required this.file,
    required this.blobCount,
    required this.missingHashes,
  });

  final File file;
  final int blobCount;
  final List<String> missingHashes;
}

class ArchiveRestoreReport {
  const ArchiveRestoreReport({
    required this.restoredRows,
    required this.skippedRows,
    required this.blobsWritten,
    required this.missingHashes,
  });

  final int restoredRows;
  final int skippedRows;
  final int blobsWritten;
  final List<String> missingHashes;
}

/// A `.locusarchive` is a logical JSON backup plus the attachment bytes it
/// references, wrapped in a passphrase-encrypted, chunked container.
///
/// Plaintext layout:
///
/// ```text
/// "LOCUSARC1\n"                  magic
/// uint64 manifestLength
/// manifest JSON (UTF-8)          backup + blob list
/// uint32 blobCount
/// per blob: 64-byte sha256 + uint64 length + bytes
/// ```
///
/// The encrypted wrapper is `LOCUSARC1E\n`, the format version, the PBKDF2
/// iteration count, the salt, a random 8-byte nonce base and the plaintext
/// length, followed by 64 KiB AES-256-GCM chunks. The associated data covers
/// the whole header, the chunk counter and the final-chunk flag, so a flipped
/// byte, a truncated file or a reordered chunk fails closed.
class LocusArchiveService {
  const LocusArchiveService();

  static const format = 'locus.archive';
  static const version = 1;
  static const iterations = 600000;
  static const maxManifestBytes = 64 * 1024 * 1024;
  static const maxBlobCount = 100000;
  static const chunkSize = 64 * 1024;
  static const maxPlainBytes = 4 * 1024 * 1024 * 1024;
  static const plainMagic = <int>[
    0x4C,
    0x4F,
    0x43,
    0x55,
    0x53,
    0x41,
    0x52,
    0x43,
    0x31,
    0x0A,
  ];
  static const encryptedMagic = <int>[
    0x4C,
    0x4F,
    0x43,
    0x55,
    0x53,
    0x41,
    0x52,
    0x43,
    0x31,
    0x45,
    0x0A,
  ];
  static const _headerLength = 11 + 4 + 4 + 16 + 8 + 8;
  static const _tagLength = 16;

  static final _random = Random.secure();

  Future<ArchiveBuildResult> create({
    required AppDatabase db,
    required AttachmentService attachments,
    required String passphrase,
    required File target,
  }) async {
    if (passphrase.isEmpty) {
      throw const LocusArchiveException('Enter a passphrase for the archive.');
    }
    final backupJson = await DataExportService(db).buildBackupJson();
    final backup = jsonDecode(backupJson);
    if (backup is! Map<String, dynamic>) {
      throw const LocusArchiveException('The logical backup is not valid.');
    }

    final rows = (backup['attachments'] as List).cast<Map<String, dynamic>>();
    // Keep only metadata here: blobs are read one at a time below so a large
    // archive does not hold every file in memory at once.
    final blobs = <({String sha256, int sizeBytes})>[];
    final missing = <String>[];
    final seen = <String>{};
    for (final row in rows) {
      final hash = row['sha256'] as String;
      if (!seen.add(hash)) continue;
      if (!await attachments.store.hasBlob(hash)) {
        missing.add(hash);
        continue;
      }
      blobs.add((sha256: hash, sizeBytes: row['sizeBytes'] as int));
    }

    final manifest = <String, dynamic>{
      'format': format,
      'version': version,
      'created_at': AppClock.now().toUtc().toIso8601String(),
      'database_schema_version': AppDatabase.currentSchemaVersion,
      'backup': backup,
      'blobs': [
        for (final entry in blobs)
          {'sha256': entry.sha256, 'size_bytes': entry.sizeBytes},
      ],
      'missing_hashes': missing,
    };
    final manifestBytes = utf8.encode(jsonEncode(manifest));

    if (manifestBytes.length > maxManifestBytes ||
        blobs.length > maxBlobCount) {
      throw const LocusArchiveException(
        'The archive exceeds the supported manifest or attachment limit.',
      );
    }
    if (missing.isNotEmpty && await target.exists()) {
      throw const LocusArchiveException(
        'Missing attachments prevent replacing the existing archive.',
      );
    }
    final plainLength =
        plainMagic.length +
        8 +
        manifestBytes.length +
        4 +
        blobs.fold<int>(0, (sum, entry) => sum + 64 + 8 + entry.sizeBytes);
    if (plainLength > maxPlainBytes) {
      throw const LocusArchiveException('The archive is too large.');
    }
    final salt = KeyDerivation.randomBytes(16, _random);
    final nonceBase = KeyDerivation.randomBytes(8, _random);
    final header = BytesBuilder(copy: false)
      ..add(encryptedMagic)
      ..add(_uint32(version))
      ..add(_uint32(iterations))
      ..add(salt)
      ..add(nonceBase)
      ..add(_uint64(plainLength));
    final headerBytes = header.takeBytes();
    final key = await KeyDerivation.derive(
      unorm.nfc(passphrase),
      salt,
      iterations,
    );

    final temp = File('${target.path}.${_random.nextInt(1 << 32)}.tmp');
    await temp.create(exclusive: true);
    try {
      final output = await temp.open(mode: FileMode.write);
      try {
        await output.writeFrom(headerBytes);
        final writer = _ChunkedSealWriter(
          output,
          key,
          nonceBase,
          headerBytes,
          expectedLength: plainLength,
        );
        await writer.add(plainMagic);
        await writer.add(_uint64(manifestBytes.length));
        await writer.add(manifestBytes);
        await writer.add(_uint32(blobs.length));
        for (final entry in blobs) {
          // One blob at a time: verify its hash, then stream it straight through
          // the chunked cipher. No plaintext container is ever written to disk.
          final bytes = await attachments.store.readBytes(entry.sha256);
          if (bytes.length != entry.sizeBytes) {
            throw const LocusArchiveException(
              'An attachment changed size while the archive was built.',
            );
          }
          await writer.add(ascii.encode(entry.sha256));
          await writer.add(_uint64(bytes.length));
          await writer.add(bytes);
        }
        await writer.close();
        await output.flush();
      } finally {
        await output.close();
      }
      await _verifyArchive(
        archive: temp,
        passphrase: passphrase,
        written: (header: headerBytes, key: key),
      );
      await AtomicFile.replace(temp, target);
    } finally {
      await AtomicFile.deleteIfExists(temp);
    }
    return ArchiveBuildResult(
      file: target,
      blobCount: blobs.length,
      missingHashes: missing,
    );
  }

  /// Reads the whole archive without writing to the database or attachment
  /// store. Used before a backup is promoted to its final name.
  Future<void> verifyArchive({
    required File archive,
    required String passphrase,
  }) => _verifyArchive(archive: archive, passphrase: passphrase);

  Future<void> _verifyArchive({
    required File archive,
    required String passphrase,
    ({Uint8List header, Uint8List key})? written,
  }) async {
    if (passphrase.isEmpty) {
      throw const LocusArchiveException('Enter the archive passphrase.');
    }
    final input = await archive.open();
    try {
      final header = await _readExact(input, _headerLength);
      if (written != null && !_bytesEqual(header, written.header)) {
        throw const LocusArchiveException(
          'The archive header changed while writing.',
        );
      }
      if (!_bytesEqual(
        header.sublist(0, encryptedMagic.length),
        encryptedMagic,
      )) {
        throw const LocusArchiveException('This is not a Locus archive.');
      }
      var cursor = encryptedMagic.length;
      final fileVersion = _readUint32(header, cursor);
      cursor += 4;
      if (fileVersion != version) {
        throw const LocusArchiveException('Unsupported archive version.');
      }
      final fileIterations = _readUint32(header, cursor);
      cursor += 4;
      if (!KeyDerivation.iterationsInRange(fileIterations)) {
        throw const LocusArchiveException('Unsupported archive settings.');
      }
      final salt = header.sublist(cursor, cursor + 16);
      cursor += 16;
      final nonceBase = header.sublist(cursor, cursor + 8);
      cursor += 8;
      final length = _readUint64(header, cursor);
      if (length < 0 || length > maxPlainBytes) {
        throw const LocusArchiveException('The archive length is invalid.');
      }
      final key =
          written?.key ??
          await KeyDerivation.derive(
            unorm.nfc(passphrase),
            salt,
            fileIterations,
          );
      final reader = _ChunkedOpenReader(input, key, nonceBase, header, length);
      final magic = await reader.readExact(plainMagic.length);
      if (!_bytesEqual(magic, plainMagic)) {
        throw const LocusArchiveException('This is not a Locus archive.');
      }
      final manifestLength = _readUint64(await reader.readExact(8), 0);
      if (manifestLength < 2 || manifestLength > maxManifestBytes) {
        throw const LocusArchiveException('The archive manifest is invalid.');
      }
      final manifest = jsonDecode(
        utf8.decode(await reader.readExact(manifestLength.toInt())),
      );
      if (manifest is! Map<String, dynamic> ||
          manifest['format'] != format ||
          manifest['version'] != version ||
          manifest['backup'] is! Map<String, dynamic>) {
        throw const LocusArchiveException('Unsupported archive version.');
      }
      final blobCount = _readUint32(await reader.readExact(4), 0);
      if (blobCount < 0 || blobCount > maxBlobCount) {
        throw const LocusArchiveException('The archive blob list is invalid.');
      }
      final seen = <String>{};
      for (var index = 0; index < blobCount; index++) {
        final hash = ascii.decode(await reader.readExact(64));
        if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(hash)) {
          throw const LocusArchiveException('Invalid blob hash in archive.');
        }
        final blobLength = _readUint64(await reader.readExact(8), 0);
        if (blobLength < 0 || blobLength > AttachmentRules.maxFileBytes) {
          throw const LocusArchiveException('Blob size is out of range.');
        }
        final bytes = await reader.readExact(blobLength.toInt());
        if (sha256.convert(bytes).toString() != hash) {
          throw const LocusArchiveException(
            'An attachment failed its hash check.',
          );
        }
        seen.add(hash);
      }
      await reader.finish();
      final backup = manifest['backup'] as Map<String, dynamic>;
      final missing = {
        for (final value in (manifest['missing_hashes'] as List? ?? const []))
          if (value is String) value,
      };
      for (final row in (backup['attachments'] as List? ?? const [])) {
        if (row is! Map) continue;
        final hash = row['sha256'];
        if (hash is String && !missing.contains(hash) && !seen.contains(hash)) {
          throw const LocusArchiveException(
            'An attachment referenced by the manifest is missing.',
          );
        }
      }
    } finally {
      await input.close();
    }
  }

  Future<ArchiveRestoreReport> restore({
    required AppDatabase db,
    DataExportService? exportService,
    Future<void> Function(BackupImportPlan)? confirmImport,
    required AttachmentService attachments,
    required File archive,
    required String passphrase,
  }) async {
    if (passphrase.isEmpty) {
      throw const LocusArchiveException('Enter the archive passphrase.');
    }
    final input = await archive.open();
    try {
      final header = await _readExact(input, _headerLength);
      if (!_bytesEqual(
        header.sublist(0, encryptedMagic.length),
        encryptedMagic,
      )) {
        throw const LocusArchiveException('This is not a Locus archive.');
      }
      var cursor = encryptedMagic.length;
      final fileVersion = _readUint32(header, cursor);
      cursor += 4;
      if (fileVersion != version) {
        throw const LocusArchiveException('Unsupported archive version.');
      }
      final fileIterations = _readUint32(header, cursor);
      cursor += 4;
      if (!KeyDerivation.iterationsInRange(fileIterations)) {
        throw const LocusArchiveException('Unsupported archive settings.');
      }
      final salt = header.sublist(cursor, cursor + 16);
      cursor += 16;
      final nonceBase = header.sublist(cursor, cursor + 8);
      cursor += 8;
      final length = _readUint64(header, cursor);
      if (length < 0 || length > maxPlainBytes) {
        throw const LocusArchiveException('The archive length is invalid.');
      }
      final key = await KeyDerivation.derive(
        unorm.nfc(passphrase),
        salt,
        fileIterations,
      );
      final reader = _ChunkedOpenReader(input, key, nonceBase, header, length);

      final magic = await reader.readExact(plainMagic.length);
      if (!_bytesEqual(magic, plainMagic)) {
        throw const LocusArchiveException('This is not a Locus archive.');
      }
      final manifestLength = _readUint64(await reader.readExact(8), 0);
      if (manifestLength < 2 || manifestLength > maxManifestBytes) {
        throw const LocusArchiveException('The archive manifest is invalid.');
      }
      final manifestBytes = await reader.readExact(manifestLength.toInt());
      final manifest = jsonDecode(utf8.decode(manifestBytes));
      if (manifest is! Map<String, dynamic> ||
          manifest['format'] != format ||
          manifest['version'] != version) {
        throw const LocusArchiveException('Unsupported archive version.');
      }
      final backup = manifest['backup'];
      if (backup is! Map<String, dynamic>) {
        throw const LocusArchiveException('The archive has no backup.');
      }
      final json = jsonEncode(backup);
      final plan = BackupImportPlan.parse(json);
      if (confirmImport != null) await confirmImport(plan);
      final export = exportService ?? DataExportService(db);
      await export.createRecoveryBackup();
      // The manifest's backup rows know which hashes are images, so a restore
      // can regenerate thumbnails that were not carried in the archive.
      final imageHashes = <String>{
        for (final row in (backup['attachments'] as List? ?? const []))
          if (row is Map && row['kind'] == 'image' && row['sha256'] is String)
            row['sha256'] as String,
      };
      final blobCount = _readUint32(await reader.readExact(4), 0);
      if (blobCount < 0 || blobCount > maxBlobCount) {
        throw const LocusArchiveException('The archive blob list is invalid.');
      }
      final seen = <String>{};
      var written = 0;
      for (var index = 0; index < blobCount; index++) {
        final hashBytes = await reader.readExact(64);
        final hash = ascii.decode(hashBytes);
        if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(hash)) {
          throw const LocusArchiveException('Invalid blob hash in archive.');
        }
        final blobLength = _readUint64(await reader.readExact(8), 0);
        if (blobLength < 0 || blobLength > AttachmentRules.maxFileBytes) {
          throw const LocusArchiveException('Blob size is out of range.');
        }
        final bytes = await reader.readExact(blobLength.toInt());
        if (sha256.convert(bytes).toString() != hash) {
          throw const LocusArchiveException(
            'An attachment failed its hash check.',
          );
        }
        if (seen.add(hash)) {
          if (!await attachments.store.hasVerifiedBlob(hash)) {
            final stored = await attachments.store.putBytes(bytes);
            if (stored != hash) {
              throw const LocusArchiveException(
                'An attachment could not be stored.',
              );
            }
            written++;
          }
          var hasThumb = false;
          if (imageHashes.contains(hash)) {
            try {
              hasThumb = await attachments.store.readThumb(hash) != null;
              if (!hasThumb) {
                final processed = await processImageBytes(
                  bytes,
                  keepOriginal: true,
                );
                if (processed.isSuccess && processed.thumbnail != null) {
                  await attachments.store.putThumb(hash, processed.thumbnail!);
                  hasThumb = true;
                }
              }
            } catch (_) {
              // A missing thumbnail does not make the restored image unusable.
            }
          }
          await db
              .into(db.attachmentBlobs)
              .insertOnConflictUpdate(
                AttachmentBlobsCompanion.insert(
                  sha256: hash,
                  sizeBytes: blobLength.toInt(),
                  state: const Value('present'),
                  hasThumb: Value(hasThumb),
                  lastAccessedAt: Value(AppClock.now()),
                  orphanedAt: const Value(null),
                  failCount: const Value(0),
                ),
              );
        }
      }
      await reader.finish();
      final report = await export.restoreFromJson(json);
      final restoredRows = backup.values.whereType<List<dynamic>>().fold<int>(
        0,
        (sum, rows) => sum + rows.length,
      );
      return ArchiveRestoreReport(
        restoredRows: restoredRows,
        skippedRows: report.skippedRows,
        blobsWritten: written,
        missingHashes: [
          for (final value in (manifest['missing_hashes'] as List? ?? const []))
            if (value is String) value,
        ],
      );
    } on InvalidCipherTextException {
      throw const LocusArchiveException(
        'The passphrase is wrong, or the archive is damaged.',
      );
    } finally {
      await input.close();
    }
  }

  static Uint8List _sealChunk(
    Uint8List key,
    Uint8List plaintext,
    Uint8List nonceBase,
    int counter,
    bool finalChunk,
    Uint8List header,
  ) {
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
        true,
        AEADParameters(
          KeyParameter(key),
          128,
          _nonce(nonceBase, counter),
          _aad(header, counter, finalChunk),
        ),
      );
    return cipher.process(plaintext);
  }

  static Uint8List _openChunk(
    Uint8List key,
    Uint8List ciphertext,
    Uint8List nonceBase,
    int counter,
    bool finalChunk,
    Uint8List header,
  ) {
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
        false,
        AEADParameters(
          KeyParameter(key),
          128,
          _nonce(nonceBase, counter),
          _aad(header, counter, finalChunk),
        ),
      );
    return cipher.process(ciphertext);
  }

  static Uint8List _nonce(Uint8List base, int counter) => Uint8List(12)
    ..setRange(0, 8, base)
    ..setRange(8, 12, _uint32(counter));

  static Uint8List _aad(Uint8List header, int counter, bool finalChunk) {
    final builder = BytesBuilder(copy: false)
      ..add(header)
      ..add(_uint32(counter))
      ..addByte(finalChunk ? 1 : 0);
    return builder.takeBytes();
  }

  static Future<Uint8List> _readExact(RandomAccessFile file, int length) async {
    final result = Uint8List(length);
    var read = 0;
    while (read < length) {
      final chunk = await file.read(length - read);
      if (chunk.isEmpty) {
        throw const LocusArchiveException('The archive is truncated.');
      }
      result.setRange(read, read + chunk.length, chunk);
      read += chunk.length;
    }
    return result;
  }

  static bool _bytesEqual(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    var difference = 0;
    for (var index = 0; index < a.length; index++) {
      difference |= a[index] ^ b[index];
    }
    return difference == 0;
  }

  static Uint8List _uint32(int value) => Uint8List(4)
    ..[0] = (value >> 24) & 0xFF
    ..[1] = (value >> 16) & 0xFF
    ..[2] = (value >> 8) & 0xFF
    ..[3] = value & 0xFF;

  static Uint8List _uint64(int value) {
    final bytes = Uint8List(8);
    var remaining = value;
    for (var index = 7; index >= 0; index--) {
      bytes[index] = remaining & 0xFF;
      remaining >>= 8;
    }
    return bytes;
  }

  static int _readUint32(List<int> bytes, int offset) =>
      (bytes[offset] << 24) |
      (bytes[offset + 1] << 16) |
      (bytes[offset + 2] << 8) |
      bytes[offset + 3];

  static int _readUint64(List<int> bytes, int offset) {
    var value = 0;
    for (var index = 0; index < 8; index++) {
      value = (value << 8) | bytes[offset + index];
    }
    return value;
  }
}

/// Streams plaintext into the chunked AES-GCM format. It never holds more than
/// one 64 KiB chunk plus the current caller buffer.
class _ChunkedSealWriter {
  _ChunkedSealWriter(
    this._output,
    this._key,
    this._nonceBase,
    this._header, {
    required this.expectedLength,
  });

  final RandomAccessFile _output;
  final Uint8List _key;
  final Uint8List _nonceBase;
  final Uint8List _header;
  final int expectedLength;

  final _pending = <int>[];
  int _counter = 0;
  int _written = 0;

  Future<void> add(List<int> bytes) async {
    var cursor = 0;
    while (cursor < bytes.length) {
      if (_pending.length == LocusArchiveService.chunkSize) {
        final chunk = Uint8List.fromList(_pending);
        _pending.clear();
        await _seal(chunk, finalChunk: false);
      }
      final need = LocusArchiveService.chunkSize - _pending.length;
      final take = min(need, bytes.length - cursor);
      _pending.addAll(bytes.sublist(cursor, cursor + take));
      cursor += take;
    }
  }

  Future<void> close() async {
    final remaining = Uint8List.fromList(_pending);
    _pending.clear();
    await _seal(remaining, finalChunk: true);
    if (_written != expectedLength) {
      throw const LocusArchiveException(
        'The archive size changed while it was written.',
      );
    }
  }

  Future<void> _seal(Uint8List chunk, {required bool finalChunk}) async {
    final sealed = LocusArchiveService._sealChunk(
      _key,
      chunk,
      _nonceBase,
      _counter,
      finalChunk,
      _header,
    );
    await _output.writeFrom(sealed);
    _counter++;
    _written += chunk.length;
  }
}

/// Decrypts a chunked archive on demand, keeping at most a few chunks in
/// memory. The caller parses the plaintext container sequentially.
class _ChunkedOpenReader {
  _ChunkedOpenReader(
    this._input,
    this._key,
    this._nonceBase,
    this._header,
    this._length,
  );

  final RandomAccessFile _input;
  final Uint8List _key;
  final Uint8List _nonceBase;
  final Uint8List _header;
  final int _length;

  final _buffer = <int>[];
  int _bufferOffset = 0;
  int _read = 0;
  int _counter = 0;
  bool _emptyFinalConsumed = false;

  Future<Uint8List> readExact(int amount) async {
    if (amount == 0) return Uint8List(0);
    while (_buffer.length - _bufferOffset < amount) {
      await _readNextChunk();
    }
    final result = Uint8List.fromList(
      _buffer.sublist(_bufferOffset, _bufferOffset + amount),
    );
    _bufferOffset += amount;
    if (_bufferOffset >= LocusArchiveService.chunkSize * 4) {
      _buffer.removeRange(0, _bufferOffset);
      _bufferOffset = 0;
    }
    return result;
  }

  Future<void> _readNextChunk() async {
    if (_length == 0) {
      if (_emptyFinalConsumed) {
        throw const LocusArchiveException('The archive is truncated.');
      }
      final cipher = await LocusArchiveService._readExact(
        _input,
        LocusArchiveService._tagLength,
      );
      final plain = LocusArchiveService._openChunk(
        _key,
        cipher,
        _nonceBase,
        _counter,
        true,
        _header,
      );
      _emptyFinalConsumed = true;
      _buffer.addAll(plain);
      return;
    }
    if (_read >= _length) {
      throw const LocusArchiveException('The archive is truncated.');
    }
    final size = min(LocusArchiveService.chunkSize, _length - _read);
    final cipher = await LocusArchiveService._readExact(
      _input,
      size + LocusArchiveService._tagLength,
    );
    final plain = LocusArchiveService._openChunk(
      _key,
      cipher,
      _nonceBase,
      _counter,
      _read + size == _length,
      _header,
    );
    _buffer.addAll(plain);
    _read += size;
    _counter++;
  }

  Future<void> finish() async {
    if (_length == 0 && !_emptyFinalConsumed) {
      await _readNextChunk();
    }
    if (_read != _length || _buffer.length != _bufferOffset) {
      throw const LocusArchiveException('The archive is incomplete.');
    }
    if (await _input.length() != await _input.position()) {
      throw const LocusArchiveException(
        'The archive has unexpected trailing data.',
      );
    }
  }
}
