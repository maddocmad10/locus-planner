import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:ffi/ffi.dart';

import '../db/app_database.dart';
import '../utils/app_clock.dart';
import 'attachments/attachment_crypto.dart';
import 'attachments/attachment_store.dart';
import 'attachments/attachment_types.dart';
import 'error_log_service.dart';
import 'network_guard.dart';
import 'sync_change_applier.dart';
import 'sync_receipt_store.dart';
import 'sync_activity_service.dart';
import 'sync_discovery.dart';
import 'sync_outbox_pruner.dart';
import 'sync_tls.dart';
import 'sync_tombstone_gc.dart';

/// Versioned LAN sync host, served over HTTPS with a self-signed certificate
/// that phones pin when they pair (see [SyncTlsIdentity]). Pairing codes are
/// short-lived and exchanged once for a random bearer token; only its SHA-256
/// digest is persisted.
class LanSyncServer {
  /// [listenPort] exists so tests can bind an ephemeral port (0) instead of
  /// competing for the fixed one; the app always uses [port].
  /// [identityLoader] lets tests supply a fixed certificate; the app loads (or
  /// creates) the one stored with its database.
  ///
  /// [discoveryPort] is the UDP port that answers a phone asking where the
  /// desktop is (see [SyncDiscoveryResponder]); pass 0 to pick a free one, or
  /// null to turn discovery off.
  ///
  /// [requestReadTimeout] bounds how long a client may take to finish sending
  /// a request body, so an unauthenticated device cannot hold sockets open.
  LanSyncServer(
    this._db, {
    this._listenPort = port,
    this._identityLoader,
    this._discoveryPort = syncDiscoveryPort,
    this.requestReadTimeout = const Duration(seconds: 15),
    this.blobStoreLoader,
    this.maxConcurrentBlobUploads = 2,
    this.maxConcurrentBlobDownloads = 2,
    this.maxConcurrentUnauthenticatedRequests = 16,
    this.maxConcurrentUnauthenticatedPerAddress = 4,
    this.remoteAddressForTesting,
    this.requestLimitForTesting,
    this.advertisedFeatures = features,
  });

  static const port = 43821;
  static const _pairingKey = AppDatabase.syncServerPairedClientsSettingKey;
  static const _maxBodyBytes = 1024 * 1024;
  static const _maxChanges = 200;
  static const _snapshotPageSize = 100;
  static const _idleTimeout = Duration(seconds: 30);
  static const _snapshotCacheTtl = Duration(minutes: 10);
  static const _maxSnapshotCaches = 4;
  static const tokenLifetime = Duration(days: 90);
  static const tokenRotationGrace = Duration(minutes: 5);

  /// Advertised to peers through `/api/v1/status` and `/api/v1/health`.
  static const featureAttachments = 'attachments-v1';
  static const featureBlobVerification = 'blob-eviction-proof-v1';
  static const featureHlc = 'sync-hlc-v1';
  static const featureFields = 'sync-fields-v1';
  static const featureFieldOrigins = 'field-origins-v2';
  static const featureReceipts = 'change-receipts-v1';
  static const featureRecurrenceSpec = 'recurrence-spec-v1';
  static const featureCompletionSlots = 'completion-slot-v1';
  static const featureSkew = 'sync-skew-v1';
  static const featureTokenConfirm = 'token-confirm-v1';
  static const features = <String>[
    featureAttachments,
    featureBlobVerification,
    featureHlc,
    featureFields,
    featureFieldOrigins,
    featureReceipts,
    featureRecurrenceSpec,
    featureCompletionSlots,
    featureSkew,
    featureTokenConfirm,
  ];
  final List<String> advertisedFeatures;

  static const maxBlobBytes = AttachmentRules.maxFileBytes;
  static const _maxMissingHashes = 200;

  /// Header a newer phone may send to announce optional capabilities.
  static const featuresHeader = 'x-locus-features';

  /// Header a paired phone sends with the desktop's epoch (see
  /// [AppDatabase.ensureSyncEpoch]) so a reset desktop is noticed immediately.
  static const epochHeader = 'x-locus-epoch';

  /// Outbox rows older than this are dropped even if a paired phone never
  /// acknowledged them, so a lost phone cannot make the outbox grow forever.
  /// That phone is told to re-sync from a snapshot the next time it connects.
  static const outboxRetention = SyncOutboxPruner.retention;

  final AppDatabase _db;
  final int _listenPort;
  final Future<SyncTlsIdentity> Function()? _identityLoader;
  final int? _discoveryPort;

  /// Optional encrypted store used by the attachment blob routes. When null
  /// those routes answer 503 and metadata-only sync keeps working.
  final Future<AttachmentStore> Function()? blobStoreLoader;
  final int maxConcurrentBlobUploads;
  final int maxConcurrentBlobDownloads;
  final int maxConcurrentUnauthenticatedRequests;
  final int maxConcurrentUnauthenticatedPerAddress;
  final InternetAddress? Function(HttpRequest)? remoteAddressForTesting;
  final UnauthenticatedRequestLimit? requestLimitForTesting;
  Future<AttachmentStore?>? _blobStoreFuture;
  int _activeBlobUploads = 0;
  int _activeBlobDownloads = 0;
  late final _unauthenticatedLimit =
      requestLimitForTesting ??
      UnauthenticatedRequestLimit(
        total: maxConcurrentUnauthenticatedRequests,
        perAddress: maxConcurrentUnauthenticatedPerAddress,
      );

  /// How long a client may take to finish sending a request body.
  final Duration requestReadTimeout;
  SyncTlsIdentity? _identity;
  SyncDiscoveryResponder? _discovery;

  /// Snapshot pages are sliced from one materialisation per outbox cursor, so
  /// paging does not re-scan every table for every page.
  final _snapshots = <int, _SnapshotMaterialization>{};
  final _snapshotMaterializing = <int, Future<_SnapshotMaterialization>>{};
  int _snapshotMaterializations = 0;
  int _snapshotGeneration = 0;

  /// Fingerprint of the certificate being served, or null while stopped. It
  /// goes into the pairing QR code.
  String? get fingerprint => _identity?.fingerprint;

  /// The port actually bound, or null while stopped.
  int? get boundPort => _server?.port;

  /// The UDP discovery port actually bound, or null if discovery is off, could
  /// not start, or the server is stopped.
  int? get boundDiscoveryPort => _discovery?.boundPort;

  /// Called after a phone's changes are committed, so the app can react to data
  /// that bypassed its repositories (for example by re-arming event reminders).
  /// A failure here is logged and never fails the sync request.
  Future<void> Function(SyncApplyResult result)? onChangesApplied;
  HttpServer? _server;
  String? _pairingCode;
  DateTime? _pairingExpiresAt;
  final _pairingBudget = PairingAttemptBudget();
  Timer? _pairingCleanup;
  bool _pairingInProgress = false;

  /// Tail of the queue that serialises every read-modify-write of the paired
  /// clients list (see [_withClientsLock]).
  Future<void> _clientsQueue = Future<void>.value();

  bool get isRunning => _server != null;
  String? get pairingCode =>
      _pairingExpiresAt != null &&
          AppClock.now().isBefore(_pairingExpiresAt!) &&
          _server != null
      ? _pairingCode
      : null;

  /// When the current pairing code stops working, or null when no code is
  /// active. The settings page uses it for a live countdown.
  DateTime? get pairingExpiresAt =>
      pairingCode == null ? null : _pairingExpiresAt;

  /// Number of full snapshots built since start. Exposed for tests to assert
  /// that paging reuses one materialisation instead of re-reading every row.
  int get debugSnapshotMaterializations => _snapshotMaterializations;

  /// Whether the user left LAN sync switched on for this machine. It is a
  /// machine setting, not user data, so it is excluded from backups.
  Future<bool> enabledPreference() async =>
      await _db.getSetting(AppDatabase.syncServerEnabledSettingKey) == '1';

  Future<void> saveEnabledPreference(bool enabled) => _db.setSetting(
    AppDatabase.syncServerEnabledSettingKey,
    enabled ? '1' : '0',
  );

  /// Starts hosting when the user enabled it on a previous launch. Returns
  /// false when it was not enabled. A bind failure is left to the caller to
  /// report, and the preference is kept so the next launch tries again.
  Future<bool> startFromSavedPreference() async {
    if (await _db.getSetting(AppDatabase.syncRebaseRequiredSettingKey) == '1') {
      // A restored database must be explicitly re-enabled after the user has
      // had a chance to re-pair devices.
      return false;
    }
    if (!await enabledPreference()) return false;
    await start();
    return true;
  }

  Future<void> start() async {
    if (_server != null) return;
    if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) {
      throw UnsupportedError('LAN sync hosting is available on desktop only.');
    }
    final identity =
        await (_identityLoader?.call() ?? SyncTlsIdentity.loadOrCreate(_db));
    final server = await HttpServer.bindSecure(
      InternetAddress.anyIPv4,
      _listenPort,
      identity.toSecurityContext(),
      shared: false,
    );
    _identity = identity;
    _server = server;
    // Do not let an idle client hold a connection (or half a request body)
    // open indefinitely.
    server.idleTimeout = _idleTimeout;
    regeneratePairingCode();
    await _startDiscovery(identity, server.port);
    await _pruneQuietly();
    server.listen(
      (request) => unawaited(_handle(request)),
      onError: (Object error) {
        // A client that rejects the certificate, or speaks plain HTTP to this
        // port, fails its TLS handshake. That is expected and must not stop
        // the server or surface as an unhandled error.
      },
    );
  }

  /// Issues a fresh five-minute pairing code and clears the failed-attempt
  /// count, so a burst of wrong guesses on the network cannot lock pairing
  /// until the next restart. Does nothing while the server is stopped.
  void regeneratePairingCode() {
    if (_server == null) return;
    _pairingCode = _newPairingCode();
    _pairingExpiresAt = AppClock.now().add(const Duration(minutes: 5));
    _pairingBudget.reset();
    _pairingCleanup?.cancel();
    // Keep each address's count until the code expires so waiting out one
    // backoff does not reset the next backoff.
    _pairingCleanup = Timer(const Duration(minutes: 5), () {
      // Expire the code together with its budget, even if the clock moved back.
      _pairingCode = null;
      _pairingExpiresAt = null;
      _pairingBudget.reset();
    });
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    _pairingCode = null;
    _pairingExpiresAt = null;
    _pairingCleanup?.cancel();
    _pairingCleanup = null;
    _pairingBudget.reset();
    _identity = null;
    _discovery?.stop();
    _discovery = null;
    _snapshotGeneration++;
    _snapshots.clear();
    _snapshotMaterializing.clear();
    await server?.close(force: true);
  }

  /// Starts answering phones that ask where this desktop is. This is a
  /// convenience: if it cannot start, sync still works by address.
  Future<void> _startDiscovery(SyncTlsIdentity identity, int httpsPort) async {
    final discoveryPort = _discoveryPort;
    if (discoveryPort == null) return;
    final responder = SyncDiscoveryResponder(
      fingerprint: identity.fingerprint,
      syncPort: httpsPort,
      port: discoveryPort,
    );
    if (await responder.start()) _discovery = responder;
  }

  Future<List<Map<String, dynamic>>> pairedDevices() async {
    return (await _readClients())
        .map(
          (entry) => {
            'deviceId': entry['deviceId'],
            'name': entry['name'],
            'pairedAt': entry['pairedAt'],
            'lastSeenAt': entry['lastSeenAt'],
            'tokenExpiresAt': entry['tokenExpiresAt'],
          },
        )
        .toList(growable: false);
  }

  Future<void> revokeDevice(String deviceId) async {
    await _withClientsLock(() async {
      final clients = await _readClients();
      clients.removeWhere((client) => client['deviceId'] == deviceId);
      await _saveClients(clients);
    });
    await _pruneQuietly();
  }

  /// The paired clients live in one JSON setting, so every change reads the
  /// whole list, edits it and writes it back across awaits. Two overlapping
  /// changes (a phone acknowledging while another pairs, or the user revoking
  /// a device) would each start from the same old list, and the later write
  /// would silently undo the earlier one: a revoked phone could reappear, or a
  /// new pairing could vanish. Running those changes one at a time prevents
  /// that. [action] must not call [_withClientsLock] itself.
  Future<T> _withClientsLock<T>(Future<T> Function() action) {
    final result = Completer<T>();
    final previous = _clientsQueue;
    _clientsQueue = result.future.then<void>((_) {}, onError: (Object _) {});
    unawaited(
      previous.then((_) async {
        try {
          result.complete(await action());
        } catch (error, stackTrace) {
          result.completeError(error, stackTrace);
        }
      }),
    );
    return result.future;
  }

  /// Deletes outbox rows that every paired phone has already received. A phone
  /// that has not acknowledged anything holds everything back until
  /// [outboxRetention] passes. With no paired phones nothing needs to be kept,
  /// because a newly paired phone starts from a snapshot.
  Future<void> pruneOutbox() async {
    await SyncOutboxPruner(_db).prune();
    await SyncTombstoneGc(_db).prune();
  }

  Future<void> _notifyApplied(SyncApplyResult result) async {
    final callback = onChangesApplied;
    if (callback == null || result.changes.isEmpty) return;
    try {
      await callback(result);
    } catch (error) {
      // The changes are already committed; do not report the sync as failed.
      stderr.writeln('LAN sync: post-apply hook failed: $error');
    }
  }

  Future<int> _tombstoneHorizon() async =>
      int.tryParse(
        await _db.getSetting(AppDatabase.syncTombstoneHorizonSettingKey) ?? '0',
      ) ??
      0;

  Future<void> _pruneQuietly() async {
    try {
      await pruneOutbox();
      await SyncActivityService(_db).prune();
    } catch (error) {
      // Pruning is housekeeping; it must never break sync or startup.
      stderr.writeln('LAN sync: outbox pruning failed: $error');
    }
  }

  Future<AttachmentStore?> _blobStoreOrNull() async {
    final attempt = _blobStoreFuture ??= _loadBlobStore();
    final store = await attempt;
    if (store == null && identical(attempt, _blobStoreFuture)) {
      _blobStoreFuture = null;
    }
    return store;
  }

  Future<AttachmentStore?> _loadBlobStore() async {
    final loader = blobStoreLoader;
    if (loader == null) return null;
    try {
      final store = await loader();
      await store.ensureLayout();
      return store;
    } catch (error, stackTrace) {
      developer.log(
        'Attachment blob storage is unavailable',
        name: 'LanSyncServer',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  Future<void> _missingBlobs(HttpRequest request) async {
    final store = await _blobStoreOrNull();
    if (store == null) {
      await _json(request, HttpStatus.serviceUnavailable, {
        'error': 'blob_storage_unavailable',
      });
      return;
    }
    final body = await _readJson(request);
    final raw = body['hashes'];
    if (raw is! List || raw.length > _maxMissingHashes) {
      await _json(request, 400, {'error': 'invalid_blob_hashes'});
      return;
    }
    final hashes = <String>[];
    for (final value in raw) {
      if (value is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(value)) {
        await _json(request, 400, {'error': 'invalid_blob_hash'});
        return;
      }
      hashes.add(value);
    }
    // Full verification is intentionally limited to a single eviction
    // candidate. Ordinary inventory requests must not decrypt the whole store.
    if (body['verifyForEviction'] == true) {
      if (hashes.length != 1) {
        await _json(request, 400, {'error': 'expected_one_blob'});
        return;
      }
      final hash = hashes.single;
      final readable = await store.hasVerifiedBlob(hash);
      final linked =
          readable &&
          await (_db.select(_db.attachments)
                    ..where((row) => row.sha256.equals(hash))
                    ..limit(1))
                  .getSingleOrNull() !=
              null;
      await _json(request, 200, {
        'missing': [if (!readable) hash],
        if (linked) 'verifiedForEviction': hash,
      });
      return;
    }
    final missing = <String>[];
    for (final hash in hashes) {
      if (!await store.hasBlob(hash)) missing.add(hash);
    }
    await _json(request, 200, {'missing': missing});
  }

  Future<void> _uploadBlob(HttpRequest request, String expectedHash) async {
    final store = await _blobStoreOrNull();
    if (store == null) {
      await _json(request, HttpStatus.serviceUnavailable, {
        'error': 'blob_storage_unavailable',
      });
      return;
    }
    if (_activeBlobUploads >= maxConcurrentBlobUploads) {
      await _json(request, HttpStatus.tooManyRequests, {
        'error': 'too_many_uploads',
      });
      return;
    }
    final declaredLength = request.headers.contentLength;
    if (declaredLength <= 0) {
      // A chunked body has no length to check before accepting it.
      await _json(request, HttpStatus.lengthRequired, {
        'error': 'content_length_required',
      });
      return;
    }
    if (declaredLength > maxBlobBytes) {
      await _json(request, HttpStatus.requestEntityTooLarge, {
        'error': 'blob_too_large',
      });
      return;
    }
    if (!await _hasRoomFor(store, declaredLength)) {
      await _json(request, HttpStatus.insufficientStorage, {
        'error': 'insufficient_storage',
      });
      return;
    }

    _activeBlobUploads++;
    File? temporary;
    try {
      temporary = await store.newImportFile();
      final sink = temporary.openWrite();
      var received = 0;
      try {
        await for (final chunk in request.timeout(requestReadTimeout)) {
          received += chunk.length;
          if (received > maxBlobBytes) {
            throw const _RequestTooLarge();
          }
          sink.add(chunk);
        }
      } on TimeoutException {
        await _jsonQuietly(request, HttpStatus.requestTimeout, {
          'error': 'request_timeout',
        });
        return;
      } finally {
        try {
          await sink.flush();
          await sink.close();
        } on FileSystemException catch (error, stack) {
          // Let the upload's size and integrity checks report the outcome.
          await ErrorLogService.log(error, stack);
        }
      }
      if (received != declaredLength) {
        await _json(request, 400, {'error': 'blob_length_mismatch'});
        return;
      }
      final bytes = await temporary.readAsBytes();
      if (sha256.convert(bytes).toString() != expectedHash) {
        await _json(request, 422, {'error': 'blob_hash_mismatch'});
        return;
      }
      final stored = await store.putBytes(bytes);
      // The link follows in a separate exchange. Protect this upload during
      // the orphan grace period, including a restart between exchanges.
      await _db.customUpdate(
        "INSERT INTO attachment_blobs (sha256,size_bytes,state,orphaned_at) "
        "VALUES (?,?,'present',?) ON CONFLICT(sha256) DO UPDATE SET "
        "size_bytes=excluded.size_bytes,state='present',orphaned_at=excluded.orphaned_at",
        variables: [
          Variable.withString(stored),
          Variable.withInt(bytes.length),
          Variable.withDateTime(AppClock.now()),
        ],
        updates: {_db.attachmentBlobs},
      );
      await _json(request, 200, {'sha256': stored, 'sizeBytes': bytes.length});
    } on _RequestTooLarge {
      await _jsonQuietly(request, HttpStatus.requestEntityTooLarge, {
        'error': 'blob_too_large',
      });
    } on FileSystemException {
      await _jsonQuietly(request, HttpStatus.insufficientStorage, {
        'error': 'insufficient_storage',
      });
    } finally {
      _activeBlobUploads--;
      if (temporary != null) {
        try {
          if (await temporary.exists()) await temporary.delete();
        } on FileSystemException catch (error, stack) {
          // The import sweep can remove a file that could not be deleted.
          await ErrorLogService.log(error, stack);
        }
      }
    }
  }

  Future<void> _downloadBlob(HttpRequest request, String hash) async {
    if (_activeBlobDownloads >= maxConcurrentBlobDownloads) {
      await _json(request, HttpStatus.tooManyRequests, {
        'error': 'too_many_downloads',
      });
      return;
    }
    _activeBlobDownloads++;
    try {
      await _sendBlob(request, hash);
    } finally {
      _activeBlobDownloads--;
    }
  }

  Future<void> _sendBlob(HttpRequest request, String hash) async {
    final store = await _blobStoreOrNull();
    if (store == null) {
      await _json(request, HttpStatus.serviceUnavailable, {
        'error': 'blob_storage_unavailable',
      });
      return;
    }
    if (!await store.hasBlob(hash)) {
      await _json(request, HttpStatus.notFound, {'error': 'blob_not_found'});
      return;
    }
    final Uint8List bytes;
    try {
      bytes = await store.readBytes(hash);
    } on AttachmentBlobCorruptException {
      await _json(request, 422, {'error': 'blob_corrupt'});
      return;
    }

    var start = 0;
    var end = bytes.length - 1;
    var partial = false;
    final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    if (rangeHeader != null) {
      final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(rangeHeader);
      if (match == null) {
        await _rangeNotSatisfiable(request, bytes.length);
        return;
      }
      final rawStart = match.group(1)!;
      final rawEnd = match.group(2)!;
      if (rawStart.isEmpty) {
        final suffix = int.tryParse(rawEnd);
        if (suffix == null || suffix <= 0) {
          await _rangeNotSatisfiable(request, bytes.length);
          return;
        }
        start = max(0, bytes.length - suffix);
      } else {
        start = int.tryParse(rawStart) ?? -1;
        end = rawEnd.isEmpty ? bytes.length - 1 : int.tryParse(rawEnd) ?? -1;
      }
      if (start < 0 || start >= bytes.length || end < start) {
        await _rangeNotSatisfiable(request, bytes.length);
        return;
      }
      if (end >= bytes.length) end = bytes.length - 1;
      partial = true;
    }

    final response = request.response
      ..statusCode = partial ? HttpStatus.partialContent : HttpStatus.ok
      ..headers.contentType = ContentType.binary
      ..headers.set('Accept-Ranges', 'bytes')
      ..headers.set('ETag', '"$hash"')
      ..headers.set('Cache-Control', 'no-store')
      ..headers.set(HttpHeaders.contentLengthHeader, '${end - start + 1}');
    if (partial) {
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $start-$end/${bytes.length}',
      );
    }
    response.add(bytes.sublist(start, end + 1));
    await response.close();
  }

  Future<void> _rangeNotSatisfiable(HttpRequest request, int length) async {
    request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
    request.response.headers.set(
      HttpHeaders.contentRangeHeader,
      'bytes */$length',
    );
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode({'error': 'invalid_range'}));
    await request.response.close();
  }

  /// Best-effort free-space check before accepting an upload. If the probe is
  /// unavailable the upload proceeds and a disk-full error is still reported.
  Future<bool> _hasRoomFor(AttachmentStore store, int bytes) async {
    final free = await _freeDiskBytes(store.root);
    if (free == null) return true;
    return free > bytes * 2 + 64 * 1024 * 1024;
  }

  static _GetDiskFreeSpaceEx? _getDiskFreeSpaceEx;

  Future<int?> _freeDiskBytes(Directory directory) async {
    try {
      if (Platform.isWindows) {
        // A direct kernel32 call avoids spawning PowerShell per upload.
        final api = _getDiskFreeSpaceEx ??= DynamicLibrary.open('kernel32.dll')
            .lookupFunction<_GetDiskFreeSpaceExNative, _GetDiskFreeSpaceEx>(
              'GetDiskFreeSpaceExW',
            );
        final path = directory.path.toNativeUtf16();
        final free = calloc<Uint64>();
        try {
          final ok = api(
            path,
            free,
            nullptr.cast<Uint64>(),
            nullptr.cast<Uint64>(),
          );
          if (ok != 0) return free.value;
        } finally {
          calloc.free(path);
          calloc.free(free);
        }
      } else {
        final result = await Process.run('df', [
          '-k',
          directory.path,
        ]).timeout(const Duration(seconds: 2));
        if (result.exitCode == 0) {
          final lines = (result.stdout as String).trim().split('\n');
          if (lines.length > 1) {
            final columns = lines.last.trim().split(RegExp(r'\s+'));
            final availableKb = int.tryParse(columns[3]);
            if (availableKb != null) return availableKb * 1024;
          }
        }
      }
    } catch (_) {
      // The probe is advisory; do not fail an otherwise valid upload.
    }
    return null;
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      request.response.headers
        ..set(HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8')
        ..set('Cache-Control', 'no-store')
        ..set('X-Content-Type-Options', 'nosniff');
      if (request.method == 'OPTIONS') {
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        return;
      }
      final overrideAddress = remoteAddressForTesting;
      final remote = overrideAddress == null
          ? request.connectionInfo?.remoteAddress
          : overrideAddress(request);
      final allowCgnat =
          await _db.getSetting(AppDatabase.syncAllowCgnatSettingKey) == '1';
      if (remote == null ||
          !NetworkGuard.isAllowed(remote, allowCgnat: allowCgnat)) {
        await _json(request, 403, {'error': 'network_not_allowed'});
        return;
      }
      final path = request.uri.path;
      final health = request.method == 'GET' && path == '/api/v1/health';
      final pairing =
          request.method == 'POST' && path == '/api/v1/pairing/exchange';
      if (health || pairing) {
        final address = remote.address;
        final release = _unauthenticatedLimit.acquire(address);
        if (release == null) {
          request.response.persistentConnection = false;
          await _json(request, 503, {'error': 'sync_busy'});
          return;
        }
        try {
          if (pairing) {
            await _pair(request, remote.address);
          } else {
            await _json(request, 200, {
              'apiVersion': 1,
              'service': 'locus-sync',
              'pairingAvailable': pairingCode != null,
              'features': advertisedFeatures,
              'maxBlobBytes': maxBlobBytes,
              'serverTimeMs': AppClock.now().millisecondsSinceEpoch,
            });
          }
        } finally {
          release();
        }
        return;
      }
      final rotating =
          request.method == 'POST' && path == '/api/v1/token/rotate';
      final client = await _authenticatedClient(request, rotating: rotating);
      if (client == null) {
        await _json(request, 401, {'error': 'unauthorized'});
        return;
      }
      if (rotating) {
        await _rotateToken(request, client);
        return;
      }
      final epoch = await _db.ensureSyncEpoch();
      final sentEpoch = request.headers.value(epochHeader);
      // The snapshot is how a phone recovers from a mismatch, so it is exempt.
      if (path != '/api/v1/snapshot' &&
          sentEpoch != null &&
          sentEpoch != epoch) {
        await _json(request, 409, {'error': 'epoch_mismatch', 'epoch': epoch});
        return;
      }
      if (request.method == 'GET' && path == '/api/v1/status') {
        final store = await _blobStoreOrNull();
        await _json(request, 200, {
          'apiVersion': 1,
          'features': advertisedFeatures,
          'tokenIssuedAt': client['tokenIssuedAt'],
          'tokenExpiresAt': client['tokenExpiresAt'],
          'maxBlobBytes': maxBlobBytes,
          'blobsAvailable': store != null,
          'serverDeviceId': await _db.getSetting(
            AppDatabase.syncDeviceIdSettingKey,
          ),
          'epoch': epoch,
          'serverTimeMs': AppClock.now().millisecondsSinceEpoch,
          'tombstoneHorizonMs':
              int.tryParse(
                await _db.getSetting(
                      AppDatabase.syncTombstoneHorizonSettingKey,
                    ) ??
                    '0',
              ) ??
              0,
        });
        return;
      }
      if (request.method == 'POST' && path == '/api/v1/blobs/missing') {
        await _missingBlobs(request);
        return;
      }
      if (path.startsWith('/api/v1/blobs/')) {
        final hash = path.substring('/api/v1/blobs/'.length);
        if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(hash)) {
          await _json(request, 400, {'error': 'invalid_blob_hash'});
          return;
        }
        if (request.method == 'PUT') {
          await _uploadBlob(request, hash);
          return;
        }
        if (request.method == 'GET') {
          await _downloadBlob(request, hash);
          return;
        }
        await _json(request, 405, {'error': 'method_not_allowed'});
        return;
      }
      if (request.method == 'GET' && path == '/api/v1/snapshot') {
        final offset = int.tryParse(
          request.uri.queryParameters['offset'] ?? '0',
        );
        final requestedCursor = request.uri.queryParameters['cursor'];
        final cursor = requestedCursor == null
            ? null
            : int.tryParse(requestedCursor);
        final requestedAfter = request.uri.queryParameters['after'];
        final after = requestedAfter == null
            ? null
            : _decodeSnapshotAfter(requestedAfter);
        final limit = int.tryParse(
          request.uri.queryParameters['limit'] ?? '$_snapshotPageSize',
        );
        if (offset == null ||
            offset < 0 ||
            (requestedCursor != null && (cursor == null || cursor < 0)) ||
            (requestedAfter != null && after == null) ||
            limit == null ||
            limit < 1 ||
            limit > _snapshotPageSize) {
          await _json(request, 400, {'error': 'invalid_snapshot_page'});
          return;
        }
        final snapshot = await _readInitialSnapshot(
          offset: offset,
          limit: limit,
          cursor: cursor,
          after: after,
        );
        await _json(request, 200, snapshot);
        return;
      }
      if (request.method == 'GET' && path == '/api/v1/changes') {
        final requestedAfter = request.uri.queryParameters['after'];
        final storedCursors =
            client['cursors'] as Map<String, dynamic>? ?? <String, dynamic>{};
        final after = requestedAfter == null
            ? (storedCursors['desktop'] as int? ?? 0)
            : int.tryParse(requestedAfter);
        final limit = int.tryParse(
          request.uri.queryParameters['limit'] ?? '100',
        );
        if (after == null ||
            after < 0 ||
            limit == null ||
            limit < 1 ||
            limit > 100) {
          await _json(request, 400, {'error': 'invalid_cursor_or_limit'});
          return;
        }
        // A cursor beyond anything this database ever issued, or before the
        // pruned range, cannot be served incrementally.
        if (after > await _db.outboxHead()) {
          await _json(request, 409, {'error': 'cursor_ahead', 'epoch': epoch});
          return;
        }
        if (after < await _db.outboxPrunedThrough()) {
          await _json(request, 409, {
            'error': 'resync_required',
            'epoch': epoch,
          });
          return;
        }
        // Ask for one extra row to learn whether another page exists. A full
        // page is not proof of more rows; without this look-ahead every sync
        // whose last page happened to be exactly `limit` rows paid one extra
        // empty round-trip.
        final rows = await _db
            .customSelect(
              'SELECT id, entity_type, entity_id, operation, payload, device_id, created_at '
              'FROM sync_outbox WHERE id > ? ORDER BY id LIMIT ?',
              variables: [Variable.withInt(after), Variable.withInt(limit + 1)],
            )
            .get();
        final hasMore = rows.length > limit;
        final pageRows = hasMore ? rows.sublist(0, limit) : rows;
        final requesterDeviceId = client['deviceId'] as String? ?? '';
        // Read a bounded window first, then omit changes that originated on
        // this phone. The cursor still advances over omitted rows, otherwise a
        // page containing only the requester's own changes could loop forever.
        final visibleRows = pageRows.where(
          (row) => row.readNullable<String>('device_id') != requesterDeviceId,
        );
        final filtered = visibleRows
            .map((row) {
              final data = row.data;
              final payload = jsonDecode(data['payload'] as String);
              final payloadOrigin = payload is Map
                  ? payload['originDeviceId']
                  : null;
              return <String, dynamic>{
                'id': data['id'],
                'entityType': data['entity_type'],
                'entityId': data['entity_id'],
                'operation': data['operation'],
                'payload': payload,
                'deviceId': data['device_id'],
                'originDeviceId': payloadOrigin is String
                    ? payloadOrigin
                    : data['device_id'],
                'createdAt': data['created_at'],
              };
            })
            .toList(growable: false);
        await _json(request, 200, {
          'apiVersion': 1,
          'epoch': epoch,
          'changes': filtered,
          'nextCursor': pageRows.isEmpty
              ? after
              : pageRows.last.read<int>('id'),
          'hasMore': hasMore,
          'serverTimeMs': AppClock.now().millisecondsSinceEpoch,
          'tombstoneHorizonMs': await _tombstoneHorizon(),
        });
        return;
      }
      if (request.method == 'POST' && path == '/api/v1/changes/ack') {
        final body = await _readJson(request);
        final cursor = body['cursor'];
        if (cursor is! int || cursor < 0) {
          await _json(request, 400, {'error': 'invalid_cursor'});
          return;
        }
        final deviceId = client['deviceId'] as String;
        final updated = await _withClientsLock(() async {
          // Read inside the lock: the list held by `client` may be stale, and
          // a device revoked in the meantime must not be written back.
          final clients = await _readClients();
          final index = clients.indexWhere(
            (entry) => entry['deviceId'] == deviceId,
          );
          if (index < 0) return false;
          final cursors =
              (clients[index]['cursors'] as Map<String, dynamic>?) ?? {};
          final old = cursors['desktop'] is int ? cursors['desktop'] as int : 0;
          if (cursor > old) cursors['desktop'] = cursor;
          clients[index]['cursors'] = cursors;
          await _saveClients(clients);
          final now = AppClock.now().millisecondsSinceEpoch;
          await _db.customStatement(
            'INSERT INTO sync_peer_progress '
            '(peer_id, epoch, direction, cursor, last_attempt_ms, '
            'last_exchange_ms, last_clean_ms, error_code) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, NULL) '
            'ON CONFLICT(peer_id, epoch, direction) DO UPDATE SET '
            'cursor = MAX(sync_peer_progress.cursor, excluded.cursor), '
            'last_attempt_ms = excluded.last_attempt_ms, '
            'last_exchange_ms = excluded.last_exchange_ms, '
            'last_clean_ms = excluded.last_clean_ms, '
            'error_code = NULL',
            [deviceId, epoch, 'pull', cursor, now, now, now],
          );
          return true;
        });
        if (updated) await _pruneQuietly();
        await _json(request, 200, {'acknowledgedCursor': cursor});
        return;
      }
      if (request.method == 'POST' && path == '/api/v1/changes/apply') {
        final body = await _readJson(request);
        final rawChanges = body['changes'];
        if (rawChanges is! List || rawChanges.length > _maxChanges) {
          await _json(request, 400, {'error': 'invalid_changes'});
          return;
        }
        final changes = rawChanges.whereType<Map<String, dynamic>>().toList();
        if (changes.length != rawChanges.length) {
          await _json(request, 400, {'error': 'invalid_change_shape'});
          return;
        }
        // The bearer token identifies the actual sender; do not trust a
        // deviceId supplied inside the JSON payload for origin filtering.
        final originDeviceId = client['deviceId'] as String?;
        final sender = originDeviceId ?? '';
        final startedAt = AppClock.now();
        final stopwatch = Stopwatch()..start();
        final identifiedChanges = <Map<String, dynamic>>[];
        for (final change in changes) {
          final claimed = change['originDeviceId'] ?? change['deviceId'];
          final origin = await _acceptedOrigin(
            change,
            claimed: claimed is String ? claimed : null,
            sender: sender,
          );
          final rawId = change['id'];
          final changeId = change['changeId'] is String
              ? change['changeId'] as String
              : (rawId is int ? '$sender/$rawId' : null);
          identifiedChanges.add(<String, dynamic>{
            ...change,
            'deviceId': sender,
            'originDeviceId': origin,
            'changeId': ?changeId,
            if (rawId is int) 'cursor': rawId,
          });
        }
        final result = await SyncChangeApplier(_db).apply(
          identifiedChanges,
          fanOutOriginDeviceId: originDeviceId,
          receiptContext: SyncReceiptContext(
            peerId: sender,
            epoch: epoch,
            direction: 'push',
          ),
        );
        for (final rejection in result.rejected) {
          developer.log(
            'Rejected sync change ${rejection.type}/${rejection.id}: '
            '${rejection.reason}',
            name: 'LanSyncServer',
          );
        }
        await _notifyApplied(result);
        // A parent that arrived in this batch can unblock earlier repairs.
        await _retryPeerRepairs(sender, epoch);
        await SyncActivityService(_db).record(
          startedAt: startedAt,
          durationMs: stopwatch.elapsedMilliseconds,
          peerId: originDeviceId,
          direction: 'push',
          applied: result.applied,
          skipped: result.skipped,
          rejected: result.rejected.length,
        );
        // A rejected change is reported alongside the count, but the request
        // still succeeds so the sender advances its cursor and does not retry
        // the same poisoned page forever.
        await _json(request, 200, {
          'accepted': changes.length,
          'applied': result.applied,
          'skipped': result.skipped,
          'receipts': [for (final receipt in result.receipts) receipt.toJson()],
          'rejected': [
            for (final rejection in result.rejected)
              {
                'entityType': rejection.type,
                'entityId': rejection.id,
                'reason': rejection.reason,
              },
          ],
        });
        return;
      }
      await _json(request, 404, {'error': 'not_found'});
    } on _ResponseSent {
      // The body reader already answered a timeout or oversized request and
      // closed the connection; there is nothing more to send.
    } on _InvalidJson {
      await _jsonQuietly(request, 400, {'error': 'invalid_json'});
    } on FormatException {
      // A semantic payload problem that could not be isolated to a single
      // change. This is deliberately distinct from malformed JSON.
      await _jsonQuietly(request, 422, {'error': 'unprocessable_change'});
    } catch (error, stackTrace) {
      developer.log(
        'LAN sync request failed',
        name: 'LanSyncServer',
        error: error,
        stackTrace: stackTrace,
      );
      // The cause is logged above; it is not sent to the network.
      await _jsonQuietly(request, 500, {'error': 'internal_error'});
    }
  }

  int? _pairingRetryAfter(String address) =>
      _pairingBudget.retryAfter(address, AppClock.now(), _pairingExpiresAt);

  Future<void> _rejectPairingRateLimit(HttpRequest request, int seconds) async {
    request.response.headers.set('Retry-After', max(1, seconds));
    request.response.persistentConnection = false;
    await _json(request, 429, {'error': 'pairing_rate_limited'});
  }

  Future<void> _pair(HttpRequest request, String address) async {
    final initialRetry = _pairingRetryAfter(address);
    if (initialRetry != null) {
      await _rejectPairingRateLimit(request, initialRetry);
      return;
    }
    final body = await _readJson(request);
    final code = body['code'];
    final deviceId = body['deviceId'];
    final name = body['name'];
    if (code is! String ||
        deviceId is! String ||
        deviceId.length > 128 ||
        name is! String ||
        name.trim().isEmpty ||
        name.length > 80) {
      await _json(request, 400, {'error': 'invalid_pairing_request'});
      return;
    }
    final retry = _pairingRetryAfter(address);
    if (retry != null) {
      await _rejectPairingRateLimit(request, retry);
      return;
    }
    if (_pairingInProgress) {
      await _json(request, 409, {'error': 'pairing_already_in_progress'});
      return;
    }
    final activeCode = pairingCode;
    if (activeCode == null || !_constantTimeEquals(code, activeCode)) {
      if (activeCode != null) {
        _pairingBudget.recordFailure(address, AppClock.now());
      }
      await _json(request, 403, {'error': 'invalid_or_expired_pairing_code'});
      return;
    }
    // Claim the one-time code before the first await so parallel requests
    // cannot exchange the same code for multiple tokens.
    _pairingInProgress = true;
    try {
      // The one-time code, which is only visible on the desktop, authorises
      // this pairing. A device that pairs again (after Forget pairing, a
      // reinstall, or the move to HTTPS) replaces its old entry and token.
      final token = _randomHex(32);
      await _withClientsLock(() async {
        final clients = await _readClients();
        clients.removeWhere((entry) => entry['deviceId'] == deviceId);
        clients.add({
          'deviceId': deviceId,
          'name': name.trim(),
          'pairedAt': AppClock.now().toUtc().toIso8601String(),
          'tokenHash': sha256.convert(utf8.encode(token)).toString(),
          'tokenIssuedAt': AppClock.now().toUtc().toIso8601String(),
          'tokenExpiresAt': AppClock.now()
              .toUtc()
              .add(tokenLifetime)
              .toIso8601String(),
          'lastSeenAt': AppClock.now().toUtc().toIso8601String(),
          'cursors': <String, dynamic>{},
        });
        await _saveClients(clients);
      });
      // Pairing code is one-time. The user must explicitly generate another.
      if (_pairingCode == activeCode) {
        _pairingCode = null;
        _pairingExpiresAt = null;
        _pairingBudget.reset();
      }
      await _json(request, 200, {
        'apiVersion': 1,
        'token': token,
        'serverDeviceId': await _db.getSetting(
          AppDatabase.syncDeviceIdSettingKey,
        ),
        'epoch': await _db.ensureSyncEpoch(),
        'serverTimeMs': AppClock.now().millisecondsSinceEpoch,
        'tokenExpiresAt': AppClock.now()
            .toUtc()
            .add(tokenLifetime)
            .toIso8601String(),
      });
    } finally {
      _pairingInProgress = false;
    }
  }

  Future<Map<String, dynamic>?> _authenticatedClient(
    HttpRequest request, {
    required bool rotating,
  }) async {
    final digest = _tokenDigest(request);
    if (digest == null) return null;
    return _withClientsLock(() async {
      final clients = await _readClients();
      final now = AppClock.now().toUtc();
      for (final client in clients) {
        final match = _matchToken(client, digest, now);
        if (match == null) continue;
        // Rotation rechecks the presented credential in its own transaction.
        if (rotating || match == 'previousTokenHash') return client;
        final pending = match == 'pendingTokenHash';
        final lastSeen = _tokenDate(client, 'lastSeenAt');
        final hasPrevious = client.containsKey('previousTokenHash');
        if (pending) {
          client['tokenHash'] = client.remove('pendingTokenHash');
          client.remove('pendingValidUntil');
          client['tokenIssuedAt'] = now.toIso8601String();
        }
        if (pending ||
            hasPrevious ||
            lastSeen == null ||
            now.difference(lastSeen).inHours >= 1) {
          client.remove('previousTokenHash');
          client.remove('previousValidUntil');
          client['lastSeenAt'] = now.toIso8601String();
          client['lastSeenIp'] = request.connectionInfo?.remoteAddress.address;
          client['tokenExpiresAt'] = now.add(tokenLifetime).toIso8601String();
          await _saveClients(clients);
        }
        return client;
      }
      return null;
    });
  }

  static DateTime? _tokenDate(Map<String, dynamic> client, String field) {
    final value = client[field];
    return value is String ? DateTime.tryParse(value) : null;
  }

  static String? _matchToken(
    Map<String, dynamic> client,
    String digest,
    DateTime now,
  ) {
    final expiry = _tokenDate(client, 'tokenExpiresAt');
    if (expiry != null && !expiry.isAfter(now)) return null;
    if (client['tokenHash'] == digest) return 'tokenHash';
    if (client['pendingTokenHash'] == digest &&
        _tokenDate(client, 'pendingValidUntil')?.isAfter(now) == true) {
      return 'pendingTokenHash';
    }
    if (client['previousTokenHash'] == digest &&
        _tokenDate(client, 'previousValidUntil')?.isAfter(now) == true) {
      return 'previousTokenHash';
    }
    return null;
  }

  static String? _tokenDigest(HttpRequest request) {
    final authorization = request.headers.value(
      HttpHeaders.authorizationHeader,
    );
    if (authorization == null || !authorization.startsWith('Bearer ')) {
      return null;
    }
    final token = authorization.substring(7).trim();
    if (token.isEmpty || token.length > 256) return null;
    return sha256.convert(utf8.encode(token)).toString();
  }

  Future<void> _rotateToken(
    HttpRequest request,
    Map<String, dynamic> client,
  ) async {
    final digest = _tokenDigest(request)!;
    final confirm =
        advertisedFeatures.contains(featureTokenConfirm) &&
        request.headers.value(featuresHeader) == featureTokenConfirm;
    final result = await _withClientsLock(() async {
      final now = AppClock.now().toUtc();
      final clients = await _readClients();
      final index = clients.indexWhere(
        (entry) => entry['deviceId'] == client['deviceId'],
      );
      if (index < 0) return null;
      final current = clients[index];
      final match = _matchToken(current, digest, now);
      if (match == null ||
          match == 'pendingTokenHash' ||
          (confirm && match != 'tokenHash')) {
        return null;
      }
      final token = _randomHex(32);
      final replacement = sha256.convert(utf8.encode(token)).toString();
      if (confirm) {
        // A lost reply or failed secure-store write leaves the current grant
        // intact. A retry replaces the unconfirmed digest.
        current['tokenExpiresAt'] ??= now.add(tokenLifetime).toIso8601String();
        current['pendingTokenHash'] = replacement;
        current['pendingValidUntil'] = current['tokenExpiresAt'];
      } else {
        // Older phones expect an immediate replacement. Preserve the original
        // deadline when a previous token retries a lost reply.
        current.remove('pendingTokenHash');
        current.remove('pendingValidUntil');
        if (match == 'tokenHash') {
          current['previousTokenHash'] = current['tokenHash'];
          final expiry = _tokenDate(current, 'tokenExpiresAt');
          final grace = now.add(tokenRotationGrace);
          current['previousValidUntil'] =
              (expiry != null && expiry.isBefore(grace) ? expiry : grace)
                  .toIso8601String();
        }
        current['tokenHash'] = replacement;
        current['tokenIssuedAt'] = now.toIso8601String();
        current['tokenExpiresAt'] = now.add(tokenLifetime).toIso8601String();
        current['lastSeenAt'] = now.toIso8601String();
      }
      await _saveClients(clients);
      return <String, dynamic>{
        'token': token,
        'tokenExpiresAt': current['tokenExpiresAt'],
        'serverTimeMs': now.millisecondsSinceEpoch,
      };
    });
    await _json(
      request,
      result == null ? 401 : 200,
      result ?? {'error': 'unauthorized'},
    );
  }

  /// Returns a bounded snapshot page. The first page captures the outbox
  /// cursor; later pages reuse it so all changes made during transfer are
  /// replayed by incremental sync after the snapshot is applied.
  ///
  /// [after] is an opaque token naming the last row already sent. Resuming from
  /// that row's ordered key, rather than from a list position, means deleting a
  /// row that was sent earlier cannot shift an unsent row past the page
  /// boundary and silently drop it. [offset] remains for older phones; it is
  /// positional and keeps the old behaviour. `nextAfter` is returned for every
  /// non-empty page, so a phone using offsets switches to keyset paging after
  /// its first page.
  Future<Map<String, dynamic>> _readInitialSnapshot({
    required int offset,
    required int limit,
    int? cursor,
    _SnapshotKey? after,
  }) async {
    final snapshot = await _snapshotFor(cursor);
    final allChanges = snapshot.changes;
    final start = after == null
        ? min(offset, allChanges.length)
        : _indexAfter(allChanges, after);
    final end = min(start + limit, allChanges.length);
    final page = allChanges.sublist(start, end);
    final nextOffset = start + page.length;
    return {
      'apiVersion': 1,
      'epoch': snapshot.epoch,
      'cursor': snapshot.cursor,
      'offset': start,
      'nextOffset': nextOffset,
      'nextAfter': page.isEmpty ? null : _encodeSnapshotAfter(page.last),
      'hasMore': nextOffset < allChanges.length,
      'changes': page,
      'serverTimeMs': AppClock.now().millisecondsSinceEpoch,
      'tombstoneHorizonMs': await _tombstoneHorizon(),
    };
  }

  /// Returns the snapshot materialisation for [requestedCursor].
  ///
  /// A phone sends the same cursor with every page of one transfer. Building
  /// the list once and slicing it keeps an initial sync O(rows), instead of
  /// re-reading five tables and sorting them for every page. Entries are
  /// bounded and expire so an abandoned transfer cannot retain memory.
  Future<_SnapshotMaterialization> _snapshotFor(int? requestedCursor) async {
    final now = AppClock.now();
    _snapshots.removeWhere(
      (_, snapshot) => now.difference(snapshot.lastUsed) > _snapshotCacheTtl,
    );
    if (requestedCursor != null) {
      final cached = _snapshots[requestedCursor];
      if (cached != null) {
        cached.lastUsed = now;
        return cached;
      }
    }
    // A phone resuming after this server restarted has no cache entry;
    // materialising again is correct and costs one scan.
    final key = requestedCursor ?? -1;
    final inFlight = _snapshotMaterializing[key];
    if (inFlight != null) return inFlight;
    final future = _materializeSnapshot(requestedCursor);
    _snapshotMaterializing[key] = future;
    try {
      return await future;
    } finally {
      unawaited(_snapshotMaterializing.remove(key));
    }
  }

  Future<_SnapshotMaterialization> _materializeSnapshot(
    int? requestedCursor,
  ) async {
    final generation = _snapshotGeneration;
    final materialized = await _db.transaction(() async {
      final epoch = await _db.ensureSyncEpoch();
      final snapshotCursor = requestedCursor ?? await _db.outboxHead();
      final changes = await SyncChangeApplier.readFullState(_db);
      return _SnapshotMaterialization(
        changes: changes,
        epoch: epoch,
        cursor: snapshotCursor,
        lastUsed: AppClock.now(),
      );
    });
    _snapshotMaterializations++;
    if (generation != _snapshotGeneration) return materialized;
    _snapshots[materialized.cursor] = materialized;
    _trimSnapshotCache();
    return materialized;
  }

  void _trimSnapshotCache() {
    while (_snapshots.length > _maxSnapshotCaches) {
      MapEntry<int, _SnapshotMaterialization>? oldest;
      for (final entry in _snapshots.entries) {
        if (oldest == null ||
            entry.value.lastUsed.isBefore(oldest.value.lastUsed)) {
          oldest = entry;
        }
      }
      if (oldest == null) return;
      _snapshots.remove(oldest.key);
    }
  }

  /// Index of the first row ordered after [after]. [readFullState] sorts by
  /// (entity type rank, entity id), so comparing those keys is enough.
  int _indexAfter(List<Map<String, dynamic>> rows, _SnapshotKey after) {
    for (var index = 0; index < rows.length; index++) {
      final row = rows[index];
      final rank = SyncChangeApplier.snapshotTypeRank(
        row['entityType'] as String,
      );
      if (rank > after.rank ||
          (rank == after.rank &&
              (row['entityId'] as String).compareTo(after.id) > 0)) {
        return index;
      }
    }
    return rows.length;
  }

  static String _encodeSnapshotAfter(Map<String, dynamic> row) {
    final encoded = jsonEncode([row['entityType'], row['entityId']]);
    return base64Url.encode(utf8.encode(encoded)).replaceAll('=', '');
  }

  /// Decodes a resume token, returning null for anything malformed or for an
  /// entity type this version does not know.
  static _SnapshotKey? _decodeSnapshotAfter(String token) {
    if (token.isEmpty || token.length > 512) return null;
    try {
      final decoded = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(token))),
      );
      if (decoded is! List || decoded.length != 2) return null;
      final type = decoded[0];
      final id = decoded[1];
      if (type is! String || id is! String || id.isEmpty) return null;
      if (!SyncChangeApplier.isSnapshotEntityType(type)) return null;
      return _SnapshotKey(SyncChangeApplier.snapshotTypeRank(type), id);
    } on FormatException {
      return null;
    }
  }

  Future<List<Map<String, dynamic>>> _readClients() async {
    final raw = await _db.getSetting(_pairingKey);
    if (raw == null) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      return decoded
          .whereType<Map<String, dynamic>>()
          .map((entry) => Map<String, dynamic>.from(entry))
          .toList();
    } on FormatException {
      // Malformed stored pairing JSON cannot authorize a client.
      return [];
    }
  }

  Future<void> _saveClients(List<Map<String, dynamic>> clients) =>
      _db.setSetting(_pairingKey, jsonEncode(clients));

  Future<Map<String, dynamic>> _readJson(HttpRequest request) async {
    final bytes = <int>[];
    final body = Completer<void>();
    late final StreamSubscription<List<int>> subscription;

    subscription = request.listen(
      (chunk) {
        if (body.isCompleted) return;
        if (bytes.length + chunk.length > _maxBodyBytes) {
          // Pause rather than cancel so the caller can still write a 413; an
          // outright cancel closes the socket first.
          subscription.pause();
          body.completeError(const _RequestTooLarge());
          return;
        }
        bytes.addAll(chunk);
      },
      onDone: () {
        if (!body.isCompleted) body.complete();
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!body.isCompleted) body.completeError(error, stackTrace);
      },
      cancelOnError: true,
    );

    // Bound how long a client may take to send a body. Without this an
    // unauthenticated LAN device could hold connections open for free.
    final timer = Timer(requestReadTimeout, () {
      if (body.isCompleted) return;
      // Cancelling the request subscription would close the connection before
      // the 408 could be sent, so pause it and answer from here instead.
      subscription.pause();
      body.completeError(const _RequestTimeout());
    });

    try {
      await body.future;
    } on _RequestTimeout {
      timer.cancel();
      request.response.persistentConnection = false;
      await _jsonQuietly(request, HttpStatus.requestTimeout, {
        'error': 'request_timeout',
      });
      await subscription.cancel();
      throw const _ResponseSent();
    } on _RequestTooLarge {
      timer.cancel();
      await _jsonQuietly(request, HttpStatus.requestEntityTooLarge, {
        'error': 'request_too_large',
      });
      await subscription.cancel();
      throw const _ResponseSent();
    } on Object {
      timer.cancel();
      // A streaming error already cancelled the subscription (cancelOnError).
      rethrow;
    }
    timer.cancel();
    await subscription.cancel();

    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const _InvalidJson();
    }
    if (decoded is! Map<String, dynamic>) {
      throw const _InvalidJson();
    }
    return decoded;
  }

  /// Authorship from a direct edit belongs to the authenticated sender. A
  /// relayed or snapshot change may preserve another writer only when this
  /// database already holds the matching baseline versions.
  Future<String> _acceptedOrigin(
    Map<String, dynamic> change, {
    required String? claimed,
    required String sender,
  }) async {
    if (claimed == null || claimed.isEmpty || claimed == sender) return sender;
    final type = change['entityType'];
    final id = change['entityId'];
    final payload = change['payload'];
    if (type is! String || id is! String || payload is! Map<String, dynamic>) {
      return sender;
    }
    final versionKey = SyncChangeApplier.versionKeyFor(type);
    if (versionKey == null) return sender;
    final version = payload[versionKey];
    final counter = payload['hlc_counter'];
    if (version is int && counter is int) {
      final row = await _db
          .customSelect(
            'SELECT 1 AS present FROM sync_row_versions '
            'WHERE entity_type = ? AND entity_id = ? AND updated_at = ? '
            'AND hlc_counter = ? AND device_id = ?',
            variables: [
              Variable.withString(type),
              Variable.withString(id),
              Variable.withInt(version),
              Variable.withInt(counter),
              Variable.withString(claimed),
            ],
          )
          .get();
      if (row.isNotEmpty) return claimed;
    }
    final fv = payload['fv'];
    if (fv is Map<String, dynamic> && fv.isNotEmpty) {
      var sawOrigin = false;
      var allMatch = true;
      for (final entry in fv.entries) {
        final value = entry.value;
        if (value is! List ||
            value.length < 3 ||
            value[0] is! int ||
            value[1] is! int ||
            value[2] != claimed) {
          allMatch = false;
          continue;
        }
        sawOrigin = true;
        final row = await _db
            .customSelect(
              'SELECT 1 AS present FROM sync_field_versions '
              'WHERE entity_type = ? AND entity_id = ? AND field = ? '
              'AND updated_at = ? AND hlc_counter = ? AND device_id = ?',
              variables: [
                Variable.withString(type),
                Variable.withString(id),
                Variable.withString(entry.key),
                Variable.withInt(value[0] as int),
                Variable.withInt(value[1] as int),
                Variable.withString(claimed),
              ],
            )
            .get();
        if (row.isEmpty) allMatch = false;
      }
      if (sawOrigin && allMatch) return claimed;
    }
    return sender;
  }

  /// Retries this peer's durable repairs with their original envelopes. A
  /// successful retry resolves the repair and still records the attempt.
  Future<void> _retryPeerRepairs(String peerId, String epoch) async {
    final store = SyncReceiptStore(_db);
    final claims = await store.claimRepairs(
      peerId: peerId,
      epoch: epoch,
      direction: 'push',
      limit: 50,
    );
    for (final claim in claims) {
      final decoded = claim.decodeEnvelope();
      if (decoded == null) {
        await store.markRepairMalformed(claim);
        continue;
      }
      try {
        final result = await SyncChangeApplier(_db).apply(
          [decoded],
          fanOutOriginDeviceId: peerId,
          receiptContext: SyncReceiptContext(
            peerId: peerId,
            epoch: epoch,
            direction: 'push',
          ),
        );
        final receipt = result.receipts.isEmpty ? null : result.receipts.first;
        final outcome = receipt?.outcome ?? 'rejected';
        if (outcome == 'applied' ||
            outcome == 'replay' ||
            outcome == 'superseded') {
          await store.resolveRepair(claim, resolutionKind: outcome);
        } else if (outcome == 'unsupported') {
          await store.deferRepair(
            claim,
            reasonCode: receipt?.reason ?? 'unsupported',
            capabilityGated: true,
          );
        } else {
          await store.deferRepair(
            claim,
            reasonCode: receipt?.reason ?? 'rejected',
          );
        }
      } catch (error) {
        await store.deferRepair(
          claim,
          reasonCode: 'retry_failed',
          retryAfter: SyncReceiptStore.backoffFor(claim.attempts + 1),
        );
      }
    }
  }

  Future<void> _json(HttpRequest request, int status, Object body) async {
    request.response.statusCode = status;
    request.response.write(jsonEncode(body));
    await request.response.close();
  }

  /// Reports an error without letting a client that already disconnected turn
  /// the error response into another unhandled failure.
  Future<void> _jsonQuietly(
    HttpRequest request,
    int status,
    Object body,
  ) async {
    try {
      await _json(request, status, body);
    } catch (_) {
      // The connection is gone; there is nobody left to tell.
    }
  }

  String _randomHex(int bytes) {
    final random = Random.secure();
    return List<int>.generate(
      bytes,
      (_) => random.nextInt(256),
    ).map((value) => value.toRadixString(16).padLeft(2, '0')).join();
  }

  static const _crockford = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

  String _newPairingCode() {
    final random = Random.secure();
    return List<String>.generate(
      10,
      (_) => _crockford[random.nextInt(_crockford.length)],
    ).join();
  }

  static bool _constantTimeEquals(String? a, String? b) {
    if (a == null || b == null) return false;
    final left = a.toUpperCase().codeUnits;
    final right = b.toUpperCase().codeUnits;
    var difference = left.length ^ right.length;
    final length = left.length > right.length ? left.length : right.length;
    for (var index = 0; index < length; index++) {
      difference |=
          (index < left.length ? left[index] : 0) ^
          (index < right.length ? right[index] : 0);
    }
    return difference == 0;
  }
}

/// Countdown text for the pairing code in Settings.
///
/// Kept as a pure function so the expiry display can be tested without a live
/// clock or a server.
String pairingCodeExpiryLabel(DateTime? expiresAt, DateTime now) {
  if (expiresAt == null) return 'expires soon';
  final remaining = expiresAt.difference(now);
  if (remaining <= Duration.zero) return 'expired';
  final seconds = remaining.inSeconds;
  return 'expires in ${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
}

typedef _GetDiskFreeSpaceExNative =
    Int32 Function(
      Pointer<Utf16> directory,
      Pointer<Uint64> freeBytesAvailable,
      Pointer<Uint64> totalBytes,
      Pointer<Uint64> totalFreeBytes,
    );
typedef _GetDiskFreeSpaceEx =
    int Function(
      Pointer<Utf16> directory,
      Pointer<Uint64> freeBytesAvailable,
      Pointer<Uint64> totalBytes,
      Pointer<Uint64> totalFreeBytes,
    );

class _InvalidJson implements Exception {
  const _InvalidJson();
}

class _RequestTimeout implements Exception {
  const _RequestTimeout();
}

/// The body reader has already written the error response.
class _ResponseSent implements Exception {
  const _ResponseSent();
}

class _RequestTooLarge implements Exception {
  const _RequestTooLarge();
}

/// Position of the last snapshot row sent: its entity type rank and id.
class _SnapshotKey {
  const _SnapshotKey(this.rank, this.id);

  final int rank;
  final String id;
}

/// One materialised initial snapshot, reused by every page of a transfer.
class _SnapshotMaterialization {
  _SnapshotMaterialization({
    required this.changes,
    required this.epoch,
    required this.cursor,
    required this.lastUsed,
  });

  final List<Map<String, dynamic>> changes;
  final String epoch;
  final int cursor;
  DateTime lastUsed;
}
