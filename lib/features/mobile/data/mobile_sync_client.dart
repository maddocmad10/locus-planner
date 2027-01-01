import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:drift/drift.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../../core/db/app_database.dart';
import '../../../core/services/attachments/attachment_crypto.dart';
import '../../../core/services/attachments/attachment_images.dart';
import '../../../core/services/attachments/attachment_store.dart';
import '../../../core/services/attachments/attachment_types.dart';
import '../../../core/services/error_log_service.dart';
import '../../../core/services/lan_sync_server.dart';
import '../../../core/services/sync_change_applier.dart';
import '../../../core/services/sync_discovery.dart';
import '../../../core/services/sync_outbox_pruner.dart';
import '../../../core/services/sync_receipt_store.dart';
import '../../../core/services/snapshot_reconciliation_service.dart';
import '../../../core/services/sync_tls.dart';
import '../../../core/utils/app_clock.dart';
import '../../../core/providers/database_provider.dart';
import '../../../core/providers/service_providers.dart';

final mobileSyncClientProvider = Provider<MobileSyncClient>((ref) {
  return MobileSyncClient(
    ref.watch(databaseProvider),
    storeLoader: () => loadAttachmentStoreForSync(ref),
  );
});

class _PushReceipt {
  const _PushReceipt({
    required this.outcome,
    this.reason,
    this.revision,
    this.counter,
    this.operation,
    this.entityType,
    this.entityId,
  });

  final String outcome;
  final String? reason;
  final int? revision;
  final int? counter;
  final String? operation;
  final String? entityType;
  final String? entityId;
}

class _SyncAuthorizationRequired implements Exception {
  const _SyncAuthorizationRequired();

  @override
  String toString() =>
      'Pair this phone with the desktop again to resume sync. Local edits are kept.';
}

class MobileSyncStatus {
  const MobileSyncStatus({
    required this.paired,
    this.host,
    this.lastSync,
    this.needsRepair = false,
    this.peerId,
    this.epoch,
    this.rotationWarning,
  });
  final bool paired;
  final String? host;
  final DateTime? lastSync;

  /// The peer identity and epoch proven by this pairing. Null when unpaired,
  /// and deliberately not taken from another peer's recorded exchange.
  final String? peerId;
  final String? epoch;
  final String? rotationWarning;

  /// This phone paired with an earlier version that used plain HTTP. It has no
  /// pinned certificate, so it must pair again.
  final bool needsRepair;
}

/// Typed bootstrap outcome. `reviewRequired` is an expected, actionable state
/// (staged local-only rows need a decision), not an operation failure, so it
/// must never be recorded as `failed`.
enum SyncBootstrapStatus { complete, partial, reviewRequired }

class SyncBootstrapResult implements Exception {
  const SyncBootstrapResult._({
    required this.status,
    required this.stagedCount,
    required this.message,
  });

  const SyncBootstrapResult.reviewRequired(int stagedCount)
    : this._(
        status: SyncBootstrapStatus.reviewRequired,
        stagedCount: stagedCount,
        message:
            'Local-only items need reconciliation before the snapshot '
            'can finish.',
      );

  const SyncBootstrapResult.partial({int stagedCount = 0})
    : this._(
        status: SyncBootstrapStatus.partial,
        stagedCount: stagedCount,
        message: 'The initial snapshot continues from its saved position.',
      );

  final SyncBootstrapStatus status;
  final int stagedCount;
  final String message;

  bool get reviewRequired => status == SyncBootstrapStatus.reviewRequired;

  @override
  String toString() => stagedCount == 0
      ? message
      : '$message ($stagedCount staged item'
            '${stagedCount == 1 ? '' : 's'}).';
}

/// Where the bearer token is kept. Production uses Keystore-backed secure
/// storage; tests substitute an in-memory store.
abstract interface class SyncTokenStore {
  Future<String?> read();
  Future<void> write(String token);
  Future<void> delete();
}

class SecureSyncTokenStore implements SyncTokenStore {
  const SecureSyncTokenStore();

  static const _tokenKey = 'locus.sync.bearer_token';
  static const _storage = FlutterSecureStorage();

  @override
  Future<String?> read() => _storage.read(key: _tokenKey);

  @override
  Future<void> write(String token) =>
      _storage.write(key: _tokenKey, value: token);

  @override
  Future<void> delete() => _storage.delete(key: _tokenKey);
}

/// The desktop's change history no longer matches this phone's cursors (it was
/// reset, replaced, or pruned past them), so incremental sync cannot continue.
class SyncResyncRequired implements Exception {
  const SyncResyncRequired(this.reason);

  final String reason;

  @override
  String toString() =>
      'The desktop data changed and could not be re-synced ($reason). '
      'Try again, or unpair and pair this phone again.';
}

/// The server answered with a certificate other than the one this phone pinned
/// when it paired, or is not a Locus desktop at all.
class SyncCertificateMismatch implements Exception {
  const SyncCertificateMismatch();

  @override
  String toString() =>
      'This is not the desktop this phone was paired with. If you reset Locus '
      'on the desktop, tap Forget pairing and pair again.';
}

/// Looks for the desktop with the given pinned certificate fingerprint on the
/// local network. Tests substitute a fake.
typedef DesktopLocator =
    Future<DiscoveredDesktop?> Function(String fingerprint);

Future<DiscoveredDesktop?> _locateDesktop(String fingerprint) =>
    discoverDesktop(fingerprint: fingerprint);

/// Android-side client for the desktop LAN sync API. The bearer token is kept
/// in Android Keystore-backed secure storage; only non-secret settings/cursors
/// use SharedPreferences.
class MobileSyncClient {
  /// [locator] finds the desktop again when its address has changed; it
  /// defaults to a UDP broadcast on the local network (see [discoverDesktop]).
  MobileSyncClient(
    this._db, {
    this._tokenStore = const SecureSyncTokenStore(),
    this._locator = _locateDesktop,
    this.storeLoader,
  });

  final AppDatabase _db;
  final Future<AttachmentStore> Function()? storeLoader;
  static const _hostKey = 'locus.sync.host';

  /// SHA-256 fingerprint of the desktop certificate pinned at pairing. It is
  /// public information, so it lives with the other non-secret settings.
  static const _pinKey = 'locus.sync.pin';
  static const _snapshotKey = 'locus.sync.snapshot_done';
  static const _remoteCursorKey = 'locus.sync.remote_cursor';
  static const _pushedCursorKey = 'locus.sync.pushed_cursor';
  static const _epochKey = 'locus.sync.server_epoch';
  static const _tokenExpiryKey = 'locus.sync.token_expires';
  static const _peerIdKey = 'locus.sync.peer_device_id';
  static const _bootstrapReasonKey = 'locus.sync.bootstrap_reason';
  static const _priorEpochKey = 'locus.sync.prior_epoch';
  static const _epochHeader = 'X-Locus-Epoch';

  /// Kept separate from the receipt warning: an older desktop can support
  /// change receipts but not portable completion slots, and vice versa.
  static const _completionSlotsMissingKey =
      'locus.sync.peer_completion_slots_missing';
  static const _recurrenceSpecMissingKey =
      'locus.sync.peer_recurrence_spec_missing';
  static const _lastSyncKey = 'locus.sync.last_sync';
  static const _maxBatch = 100;
  // Keep requests comfortably below the desktop server's 1 MiB body limit.
  static const _maxBatchBytes = 512 * 1024;
  final _skewSamples = <int>[];
  static const _needsRepairMessage =
      'Locus sync now uses a verified, encrypted connection. Pair this phone '
      'with the desktop again, scanning the QR code in desktop Settings.';
  final SyncTokenStore _tokenStore;
  final DesktopLocator _locator;
  String? _rotationWarning;
  bool _authorizationRequired = false;

  Future<MobileSyncStatus> status() async {
    if (await _db.getSetting(AppDatabase.syncRebaseRequiredSettingKey) == '1') {
      return const MobileSyncStatus(paired: false, needsRepair: true);
    }
    final prefs = await SharedPreferences.getInstance();
    final token = await _tokenStore.read();
    final host = prefs.getString(_hostKey);
    final pin = prefs.getString(_pinKey);
    final last = prefs.getString(_lastSyncKey);
    final hasCredentials = token != null && token.isNotEmpty && host != null;
    final paired = hasCredentials && pin != null;
    return MobileSyncStatus(
      paired: paired && !_authorizationRequired,
      needsRepair: hasCredentials && (pin == null || _authorizationRequired),
      host: host,
      lastSync: paired && last != null ? DateTime.tryParse(last) : null,
      peerId: paired ? prefs.getString(_peerIdKey) : null,
      epoch: paired ? prefs.getString(_epochKey) : null,
      rotationWarning: paired ? _rotationWarning : null,
    );
  }

  /// Connects to the desktop and returns the fingerprint of the certificate it
  /// presents, without sending anything. Used by manual pairing: the user
  /// compares it with the fingerprint shown on the desktop before trusting it.
  Future<String> fetchDesktopFingerprint(String host) async {
    final base = _normalizeHost(host);
    try {
      return await fetchSyncFingerprint(base.host, base.port);
    } on TlsException {
      throw const FormatException(
        'That address did not answer with a secure connection. Update Locus '
        'on the desktop and check the address.',
      );
    }
  }

  /// Pairs with a desktop whose certificate has [fingerprint]. The fingerprint
  /// comes from the desktop's QR code, or from [fetchDesktopFingerprint] after
  /// the user has confirmed it matches. Nothing, including the pairing code, is
  /// sent to a server that presents any other certificate.
  Future<void> pair({
    required String host,
    required String code,
    required String fingerprint,
  }) async {
    final base = _normalizeHost(host);
    final normalizedCode = code.trim().toUpperCase();
    if (normalizedCode.isEmpty || normalizedCode.length > 32) {
      throw const FormatException('Enter the pairing code shown on desktop.');
    }
    final pin = normalizeFingerprint(fingerprint);
    if (pin == null) {
      throw const FormatException(
        'The desktop fingerprint is not valid. Scan the QR code again.',
      );
    }
    if (await _db.getSetting(AppDatabase.syncRebaseRequiredSettingKey) == '1') {
      await unpair();
    }
    final deviceId = await _db.ensureDeviceIdentity();
    final result = await _request(
      'POST',
      base.resolve('/api/v1/pairing/exchange'),
      body: {
        'code': normalizedCode,
        'deviceId': deviceId,
        'name': 'Locus Android',
      },
      authenticated: false,
      pin: pin,
    );
    final token = result['token'];
    if (token is! String || token.isEmpty) {
      throw const FormatException(
        'The desktop returned an invalid pairing response.',
      );
    }
    await _tokenStore.write(token);
    _authorizationRequired = false;
    _rotationWarning = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _hostKey,
      base.toString().replaceFirst(RegExp(r'/$'), ''),
    );
    await prefs.setString(_pinKey, pin);
    await prefs.remove(_snapshotKey);
    await prefs.remove(_remoteCursorKey);
    await prefs.remove(_lastSyncKey);
    await prefs.setInt(_pushedCursorKey, 0);
    final nextPeer = result['serverDeviceId'];
    final previousEpoch = prefs.getString(_epochKey);
    final knownPeer =
        nextPeer is String &&
        (prefs.getString(_peerIdKey) == nextPeer ||
            prefs.getBool('locus.sync.known_peer.$nextPeer') == true ||
            await SyncReceiptStore(_db).hasPeerHistory(nextPeer));
    final samePeer =
        nextPeer != null && prefs.getString(_peerIdKey) == nextPeer;
    if (nextPeer is String) {
      await prefs.setBool('locus.sync.known_peer.$nextPeer', true);
      if (knownPeer && result['epoch'] is String) {
        await _db.customStatement(
          "UPDATE snapshot_session SET bootstrap_reason='re_pair' "
          "WHERE peer_id=? AND epoch=? AND phase IN ('capture','download','upload') "
          "AND (bootstrap_reason IS NULL OR bootstrap_reason='first_pair')",
          [nextPeer, result['epoch']],
        );
      }
    }
    await _storeEpoch(prefs, result['epoch']);
    if (nextPeer is String && nextPeer.isNotEmpty) {
      await prefs.setString(_peerIdKey, nextPeer);
    } else {
      await prefs.remove(_peerIdKey);
    }
    await prefs.setString(
      _bootstrapReasonKey,
      nextPeer is! String || nextPeer.isEmpty
          ? 'unknown_history'
          : knownPeer
          ? 're_pair'
          : 'first_pair',
    );
    if (samePeer && previousEpoch != null) {
      await prefs.setString(_priorEpochKey, previousEpoch);
    } else {
      await prefs.remove(_priorEpochKey);
    }
    final expires = result['tokenExpiresAt'];
    if (expires is String) {
      await prefs.setString(_tokenExpiryKey, expires);
    }
    await _db.setSetting(AppDatabase.syncRebaseRequiredSettingKey, '0');
  }

  Future<void> unpair() async {
    final prefs = await SharedPreferences.getInstance();
    final epoch = prefs.getString(_epochKey);
    final peerId = prefs.getString(_peerIdKey) ?? prefs.getString(_hostKey);
    if (epoch != null && epoch.isNotEmpty && peerId != null) {
      await SyncReceiptStore(
        _db,
      ).retireSnapshotSessions(peerId: peerId, epoch: epoch);
    }
    await _tokenStore.delete();
    await prefs.remove(_hostKey);
    await prefs.remove(_pinKey);
    await prefs.remove(_snapshotKey);
    await prefs.remove(_remoteCursorKey);
    await prefs.remove(_pushedCursorKey);
    await prefs.remove(_epochKey);
    await prefs.remove(_peerIdKey);
    await prefs.remove(_lastSyncKey);
    await prefs.remove(_priorEpochKey);
    await prefs.remove(_tokenExpiryKey);
    await prefs.remove(_bootstrapReasonKey);
  }

  /// Clears this phone's outbox while it has no desktop to send changes to.
  ///
  /// An unpaired phone has nowhere to push its changes, so keeping them only
  /// grows the database and retains deleted diary text. A paired phone is
  /// never pruned here: its outbox holds changes the desktop has not received.
  /// A phone paired with the old plain-HTTP version ([MobileSyncStatus
  /// .needsRepair]) still has its bearer token and unsent changes, so it is
  /// left alone until it pairs again (pairing resets its cursors and takes a
  /// snapshot).
  Future<void> pruneOutboxIfUnpaired() async {
    // Called before mounting Android's UI. Remove the old installation's
    // credentials before any automatic refresh can use them.
    if (await _db.getSetting(AppDatabase.syncRebaseRequiredSettingKey) == '1') {
      await unpair();
      return;
    }
    final current = await status();
    if (current.paired || current.needsRepair) return;
    await SyncOutboxPruner(_db).clearAll();
  }

  /// Syncs now. If the desktop cannot be reached, the phone asks the local
  /// network where the desktop with the pinned certificate went, and tries
  /// once more at its new address (see [_rediscoverDesktop]).
  /// Serializes live sync, retry and background refresh. A second caller joins
  /// the in-flight exchange instead of starting a competing one.
  Future<String>? _activeSync;

  Future<String> syncNow() {
    final running = _activeSync;
    if (running != null) return running;
    final future = _syncNow();
    _activeSync = future;
    return future.whenComplete(() {
      if (identical(_activeSync, future)) _activeSync = null;
    });
  }

  Future<String> _syncNow() async {
    if (await _db.getSetting(AppDatabase.syncRebaseRequiredSettingKey) == '1') {
      await unpair();
      return 'This database was restored. Pair this phone with the desktop '
          'again using the QR code in desktop Settings.';
    }
    // Bind failure status to the pairing that started this exchange. If the
    // user re-pairs while a request is awaiting a reply, the old peer must not
    // receive the new pairing's result.
    final prefs = await SharedPreferences.getInstance();
    final startedPeerId = prefs.getString(_peerIdKey);
    final startedEpoch = prefs.getString(_epochKey);
    try {
      return await _syncRecovering(expectedPeerId: startedPeerId);
    } on Object catch (error) {
      if (error is! SyncBootstrapResult) {
        await _recordFailedExchange(peerId: startedPeerId, epoch: startedEpoch);
      }
      if (!_mayHaveMoved(error)) rethrow;
      final moved = await _rediscoverDesktop();
      if (moved == null) rethrow;
      final message = await _syncRecovering(expectedPeerId: startedPeerId);
      return '$message The desktop is now at $moved; the saved address was '
          'updated.';
    }
  }

  Future<void> _recordFailedExchange({String? peerId, String? epoch}) async {
    if (peerId == null || peerId.isEmpty || epoch == null || epoch.isEmpty) {
      return;
    }
    try {
      await SyncReceiptStore(_db).recordExchangeOutcome(
        peerId: peerId,
        epoch: epoch,
        outcome: SyncExchangeOutcome.failed,
        requested: 0,
        accounted: 0,
        errorCode: 'sync_failed',
      );
    } on Object catch (_) {
      // Status recording must never hide the original sync error.
    }
  }

  /// Syncs only if the last sync is older than [minInterval] and the phone is
  /// paired; returns null when it did nothing. Meant for syncing in the
  /// background of normal use, such as when the app is opened.
  Future<String?> syncIfDue({
    Duration minInterval = const Duration(minutes: 1),
  }) async {
    final current = await status();
    if (!current.paired) return null;
    final last = current.lastSync;
    final now = AppClock.now();
    if (last != null &&
        !now.isBefore(last) &&
        now.difference(last) < minInterval) {
      return null;
    }
    return syncNow();
  }

  /// A desktop that does not answer, or answers with another certificate, may
  /// simply have a new address (and the old one may now belong to another
  /// device).
  bool _mayHaveMoved(Object error) =>
      error is SocketException ||
      error is TimeoutException ||
      error is SyncCertificateMismatch;

  /// Asks the network for the desktop with the pinned fingerprint. If it is
  /// found somewhere other than the saved address, saves the new address and
  /// returns it; otherwise returns null. The connection that follows is still
  /// pinned to the same certificate, so a wrong answer cannot redirect the
  /// phone's data to another machine.
  Future<String?> _rediscoverDesktop() async {
    final prefs = await SharedPreferences.getInstance();
    final pin = prefs.getString(_pinKey);
    final hostText = prefs.getString(_hostKey);
    if (pin == null || hostText == null) return null;
    final found = await _locator(pin);
    if (found == null) return null;
    final current = _normalizeHost(hostText);
    if (found.host == current.host && found.port == current.port) return null;
    await prefs.setString(_hostKey, 'https://${found.host}:${found.port}');
    return '${found.host}:${found.port}';
  }

  Future<String> _syncRecovering({String? expectedPeerId}) async {
    try {
      return await _syncOnce();
    } on SyncResyncRequired catch (error) {
      // The desktop was reset or pruned past this phone's position. Record why
      // before clearing cursors so the replacement capture can classify rows.
      final prefs = await SharedPreferences.getInstance();
      final epoch = prefs.getString(_epochKey);
      final peerId = prefs.getString(_peerIdKey);
      final reason = error.reason == 'epoch_mismatch'
          ? 'epoch_reset'
          : 'pruned_history';
      final samePairing =
          expectedPeerId == null || peerId == null || peerId == expectedPeerId;
      if (samePairing && peerId != null) {
        await prefs.setString(_bootstrapReasonKey, reason);
        if (epoch != null && epoch.isNotEmpty) {
          await prefs.setString(_priorEpochKey, epoch);
        }
      }
      if (samePairing && epoch != null && epoch.isNotEmpty && peerId != null) {
        await SyncReceiptStore(_db).resetPeerForResync(
          peerId: peerId,
          epoch: epoch,
          bootstrapReason: reason,
          priorEpoch: epoch,
        );
      }
      if (samePairing) {
        await prefs.remove(_snapshotKey);
        await prefs.remove(_remoteCursorKey);
        await _storeEpoch(prefs, null, expectedPeerId: expectedPeerId);
      }
      final message = await _syncOnce();
      return '$message The desktop data was reset or replaced, so everything '
          'was re-synced.';
    }
  }

  Future<void> _storeEpoch(
    SharedPreferences prefs,
    Object? epoch, {
    String? expectedPeerId,
  }) async {
    if (expectedPeerId != null) {
      if (prefs.getString(_peerIdKey) != expectedPeerId) return;
    }
    if (epoch is String && epoch.isNotEmpty) {
      await prefs.setString(_epochKey, epoch);
    } else {
      await prefs.remove(_epochKey);
    }
  }

  Future<void> _maybeRotateToken(Uri host, Map<String, dynamic>? status) async {
    final features = status?['features'];
    if (features is! List ||
        !features.contains(LanSyncServer.featureTokenConfirm)) {
      return;
    }
    final issued = DateTime.tryParse('${status?['tokenIssuedAt']}');
    final expires = DateTime.tryParse('${status?['tokenExpiresAt']}');
    if (issued == null || expires == null) return;
    final timeMs = status?['serverTimeMs'];
    final now = timeMs is int
        ? DateTime.fromMillisecondsSinceEpoch(timeMs, isUtc: true)
        : AppClock.now().toUtc();
    if (now.difference(issued) < const Duration(days: 60) &&
        expires.difference(now) > const Duration(days: 14)) {
      _rotationWarning = null;
      return;
    }
    try {
      final result = await _request(
        'POST',
        host.resolve('/api/v1/token/rotate'),
        feature: LanSyncServer.featureTokenConfirm,
      );
      final token = result['token'];
      if (token is! String || token.isEmpty) {
        throw const FormatException('Desktop returned no replacement token.');
      }
      await _tokenStore.write(token);
      // The next authenticated request confirms the replacement.
      _rotationWarning = null;
    } on _SyncAuthorizationRequired {
      rethrow;
    } on Exception catch (error, stack) {
      _rotationWarning = error is PlatformException
          ? 'Could not save the new sync credential. Check secure storage.'
          : 'Could not renew the sync credential. Locus will retry next sync.';
      await ErrorLogService.log(error, stack);
    }
  }

  Future<String> _syncOnce() async {
    final prefs = await SharedPreferences.getInstance();
    final token = await _tokenStore.read();
    final hostText = prefs.getString(_hostKey);
    if (token == null || token.isEmpty || hostText == null) {
      throw StateError('Pair this phone with Locus on desktop first.');
    }
    if (prefs.getString(_pinKey) == null) {
      throw StateError(_needsRepairMessage);
    }
    final host = _normalizeHost(hostText);
    final status = await _serverStatus(host);
    final deviceId = await _db.ensureDeviceIdentity();
    final receiptStore = SyncReceiptStore(_db);
    var epoch =
        (status?['epoch'] as String?) ?? prefs.getString(_epochKey) ?? '';
    final peerId =
        (status?['serverDeviceId'] as String?) ??
        prefs.getString(_peerIdKey) ??
        host.authority;
    final pairedPeer = prefs.getString(_peerIdKey);
    if (pairedPeer != null &&
        status?['serverDeviceId'] is String &&
        pairedPeer != status!['serverDeviceId']) {
      throw StateError(
        'The desktop identity at this address changed. Re-pair this phone '
        'before syncing; local work is kept.',
      );
    }
    await _maybeRotateToken(host, status);

    // Capabilities belong to this exact peer/epoch. A missing status route is
    // recorded as unknown, not as a peer without features.
    final reportedFeatures = status?['features'] is List
        ? (status!['features'] as List).whereType<String>().toSet()
        : null;
    if (epoch.isNotEmpty) {
      final priorCapabilities = await receiptStore.peerCapabilities(
        peerId: peerId,
        epoch: epoch,
      );
      if (reportedFeatures == null) {
        await receiptStore.recordPeerFeaturesUnavailable(
          peerId: peerId,
          epoch: epoch,
        );
      } else {
        await receiptStore.recordPeerFeatures(
          peerId: peerId,
          epoch: epoch,
          features: reportedFeatures,
        );
        if (!priorCapabilities.known ||
            !_sameFeatures(priorCapabilities.features, {
              ...reportedFeatures,
              if (priorCapabilities.receiptsObserved)
                LanSyncServer.featureReceipts,
            })) {
          // A peer update or a changed feature set may make unsupported
          // repairs retryable.
          await receiptStore.requeueRepairsForCapabilityChange(
            peerId: peerId,
            epoch: epoch,
          );
        }
      }
    }
    final completionSlotsSupported =
        reportedFeatures != null &&
        reportedFeatures.contains(LanSyncServer.featureCompletionSlots);
    final recurrenceSpecSupported =
        reportedFeatures != null &&
        reportedFeatures.contains(LanSyncServer.featureRecurrenceSpec);
    await _db.setSetting(
      _completionSlotsMissingKey,
      reportedFeatures != null && !completionSlotsSupported ? '1' : '0',
    );
    await _db.setSetting(
      _recurrenceSpecMissingKey,
      reportedFeatures != null && !recurrenceSpecSupported ? '1' : '0',
    );
    var pushPartial = false;
    var pullPartial = false;
    bool hold(Map<String, dynamic> change) => _requiresPeerUpgrade(
      change,
      recurrenceSpecSupported: recurrenceSpecSupported,
      completionSlotsSupported: completionSlotsSupported,
    );
    var requested = 0;
    var accounted = 0;

    // Existing desktop data predates outbox tracking, so take one initial
    // snapshot before exchanging incremental changes. The capture is staged in
    // SQLite under a stable snapshot id and resumes after a process kill.
    if (!(prefs.getBool(_snapshotKey) ?? false)) {
      var session = await receiptStore.latestSnapshotSession(
        peerId: peerId,
        epoch: epoch,
      );
      final bootstrapReason =
          session?['bootstrap_reason'] as String? ??
          prefs.getString(_bootstrapReasonKey) ??
          'unknown_history';
      final priorEpoch =
          session?['prior_epoch'] as String? ?? prefs.getString(_priorEpochKey);
      Future<void> createCapture() async {
        final snapshotId = 'snap_${const Uuid().v4()}';
        await receiptStore.captureSnapshot(
          snapshotId: snapshotId,
          peerId: peerId,
          epoch: epoch,
          // A new bootstrap has no trusted pre-deletion checkpoint on the
          // phone, so unexplained phone-only rows may need review.
          trustedBaselineServerMs: null,
          bootstrapReason: bootstrapReason,
          priorEpoch: priorEpoch,
          readInventory: () async {
            final localState = await SyncChangeApplier.readFullState(_db);
            final captured =
                <({String changeId, int ordinal, String payloadJson})>[];
            for (var index = 0; index < localState.length; index++) {
              final change = localState[index];
              final type = change['entityType'];
              final id = change['entityId'];
              final operation = change['operation'];
              final payload = change['payload'];
              final versionKey = type is String
                  ? SyncChangeApplier.versionKeyFor(type)
                  : null;
              final revision = payload is Map && versionKey != null
                  ? payload[versionKey]
                  : null;
              final counter = payload is Map && payload['hlc_counter'] is int
                  ? payload['hlc_counter'] as int
                  : 0;
              final changeId =
                  'snapshot:$snapshotId:$type:$id:$operation:$revision:$counter';
              captured.add((
                changeId: changeId,
                ordinal: index,
                payloadJson: jsonEncode({...change, 'changeId': changeId}),
              ));
            }
            return captured;
          },
        );

        session = await receiptStore.latestSnapshotSession(
          peerId: peerId,
          epoch: epoch,
        );
        if (session == null) {
          throw StateError('Could not stage the initial sync snapshot.');
        }
      }

      if (session == null) {
        await createCapture();
      } else if (session!['capture_complete'] != 1) {
        final oldSnapshotId = session!['snapshot_id'] as String;
        await _db.transaction(() async {
          await receiptStore.retireSnapshotSessions(
            peerId: peerId,
            epoch: epoch,
            reason: 'legacy_recapture',
          );
          await createCapture();
          await receiptStore.carryRecoveryEvidence(
            fromSnapshotId: oldSnapshotId,
            toSnapshotId: session!['snapshot_id'] as String,
          );
        });
      }
      await prefs.remove(_bootstrapReasonKey);
      await prefs.remove(_priorEpochKey);
      final activeSession = session;
      if (activeSession == null) {
        throw StateError('Could not stage the initial sync snapshot.');
      }

      final snapshotId = activeSession['snapshot_id'] as String;
      var sessionEpoch = '${activeSession['epoch']}';
      var snapshotCursor = activeSession['remote_cursor'] is int
          ? activeSession['remote_cursor'] as int
          : null;
      var after = activeSession['resume_token'] as String?;
      var offset = 0;
      if (activeSession['phase'] != 'upload') {
        var snapshotPages = 0;
        while (true) {
          snapshotPages++;
          final requestedAfter = after;
          final query = <String, String>{
            'limit': '100',
            'after': ?requestedAfter,
            if (requestedAfter == null) 'offset': '$offset',
            if (snapshotCursor != null) 'cursor': '$snapshotCursor',
          };
          final snapshot = await _request(
            'GET',
            host.resolve('/api/v1/snapshot').replace(queryParameters: query),
          );
          final raw = snapshot['changes'];
          final cursor = snapshot['cursor'];
          final nextOffset = snapshot['nextOffset'];
          if (raw is! List ||
              cursor is! int ||
              nextOffset is! int ||
              nextOffset < 0 ||
              snapshot['hasMore'] is! bool) {
            throw const FormatException('Invalid initial sync snapshot page.');
          }
          if (sessionEpoch.isEmpty &&
              snapshot['epoch'] is String &&
              (snapshot['epoch'] as String).isNotEmpty) {
            sessionEpoch = snapshot['epoch'] as String;
            epoch = sessionEpoch;
          } else if (snapshot['epoch'] != sessionEpoch) {
            await receiptStore.retireSnapshotSessions(
              peerId: peerId,
              epoch: sessionEpoch,
              reason: 'stale',
            );
            throw const FormatException(
              'The desktop snapshot epoch changed; local work was kept.',
            );
          }
          snapshotCursor = cursor;
          await _storeEpoch(prefs, sessionEpoch, expectedPeerId: peerId);
          final page = raw.cast<Map<String, dynamic>>();
          final pageKeys = <String>{};
          for (final change in page) {
            final type = change['entityType'];
            final id = change['entityId'];
            if (type is String && id is String) pageKeys.add('$type:$id');
          }
          if (pageKeys.isNotEmpty) {
            await receiptStore.markSnapshotItemsOnDesktop(snapshotId, pageKeys);
          }
          if (page.isNotEmpty) {
            await _applyChanges(
              page,
              peerId: peerId,
              epoch: sessionEpoch,
              direction: 'pull',
            );
          }
          await receiptStore.updateSnapshotSession(
            snapshotId: snapshotId,
            remoteCursor: snapshotCursor,
          );
          if (snapshot['hasMore'] != true) break;
          final nextAfter = snapshot['nextAfter'];
          if (nextAfter is String && nextAfter.isNotEmpty) {
            if (nextAfter == requestedAfter) {
              throw const FormatException(
                'The desktop returned the same snapshot page twice.',
              );
            }
            after = nextAfter;
          } else if (requestedAfter == null &&
              page.isNotEmpty &&
              nextOffset > offset) {
            offset = nextOffset;
          } else {
            throw const FormatException(
              'The desktop returned an empty snapshot page.',
            );
          }
          await receiptStore.updateSnapshotSession(
            snapshotId: snapshotId,
            resumeToken: after,
          );
          if (snapshotPages >= 100 && snapshot['hasMore'] == true) {
            await receiptStore.updateSnapshotSession(
              snapshotId: snapshotId,
              phase: 'download',
            );
            await receiptStore.recordExchangeOutcome(
              peerId: peerId,
              epoch: sessionEpoch,
              outcome: SyncExchangeOutcome.partial,
              requested: 0,
              accounted: 0,
              continuationCursor: snapshotCursor,
              errorCode: 'snapshot_partial',
            );
            return 'Sync partial: the initial snapshot continues on the next '
                'sync from its saved position.';
          }
        }
      }
      await receiptStore.updateSnapshotSession(
        snapshotId: snapshotId,
        phase: 'upload',
      );

      final baseline = activeSession['trusted_baseline_server_ms'];
      final horizon = status?['tombstoneHorizonMs'] is int
          ? status!['tombstoneHorizonMs'] as int
          : null;
      final sessionBootstrapReason =
          activeSession['bootstrap_reason'] as String? ?? 'unknown_history';
      final uncertainHistory = sessionBootstrapReason != 'first_pair';
      final ambiguousHistory = sessionBootstrapReason == 'explicit_restore'
          ? false
          : uncertainHistory
          ? horizon == null ||
                horizon <= 0 ||
                baseline is! int ||
                baseline < horizon
          : horizon != null &&
                horizon > 0 &&
                (baseline is! int || baseline < horizon);
      if (ambiguousHistory) {
        final capturedItems = await receiptStore.snapshotItems(snapshotId);
        for (final item in capturedItems) {
          if (item['disposition'] != 'pending') continue;
          final decoded = jsonDecode(item['payload_json'] as String);
          if (decoded is! Map<String, dynamic>) continue;
          final type = decoded['entityType'];
          final id = decoded['entityId'];
          if (type is String &&
              id is String &&
              (item['desktop_present'] as int? ?? 0) == 0) {
            final payload = decoded['payload'];
            final versionKey = SyncChangeApplier.versionKeyFor(type);
            final revision = payload is Map && versionKey != null
                ? payload[versionKey]
                : null;
            final digest = payload is Map
                ? sha256.convert(utf8.encode(jsonEncode(payload))).toString()
                : null;
            final counter = payload is Map && payload['hlc_counter'] is int
                ? payload['hlc_counter'] as int
                : 0;
            final writer = decoded['deviceId'] is String
                ? decoded['deviceId'] as String
                : null;
            await receiptStore.markSnapshotItem(
              snapshotId: snapshotId,
              changeId: item['change_id'] as String,
              disposition: 'review',
              reason: 'phone_only_$sessionBootstrapReason',
              reviewedRevision: revision is int ? revision : null,
              reviewedCounter: counter,
              reviewedWriter: writer,
              reviewedDigest: digest,
            );
          }
        }
      }

      // Upload the frozen capture, consuming an exact receipt per row. Only a
      // pending or explicitly approved row is sent; a missing reply keeps an
      // approved row staged for replay.
      final items = await receiptStore.snapshotItems(snapshotId);
      final pending = [
        for (final item in items)
          if (item['disposition'] == 'pending' ||
              item['disposition'] == 'approved_upload')
            item,
      ];
      final changes = <Map<String, dynamic>>[];
      for (final item in pending) {
        final decoded = jsonDecode(item['payload_json'] as String);
        if (decoded is! Map<String, dynamic>) continue;
        if (hold(decoded)) {
          await _db.transaction(() async {
            await receiptStore.holdForPeerUpgrade(
              peerId,
              sessionEpoch,
              decoded,
            );
            await receiptStore.markSnapshotItem(
              snapshotId: snapshotId,
              changeId: decoded['changeId'] as String,
              disposition: 'held',
              reason: 'peer_upgrade',
            );
          });
        } else {
          changes.add(decoded);
        }
      }
      var allAccounted = true;
      for (final batch in _splitIntoBatches(changes)) {
        final response = await _request(
          'POST',
          host.resolve('/api/v1/changes/apply'),
          body: {'changes': batch},
        );
        await _noteReceiptSupport(
          response,
          batch,
          peerId: peerId,
          epoch: epoch,
          receiptStore: receiptStore,
        );
        final outcomes = _readReceipts(response, batch);
        final needsAttention = outcomes.values.any(
          (outcome) =>
              outcome.outcome == 'rejected' || outcome.outcome == 'unsupported',
        );
        await _recordPushReceipts(
          receiptStore,
          peerId: peerId,
          epoch: epoch,
          changes: batch,
          outcomes: outcomes,
          clean: !needsAttention,
          cursor: null,
        );
        for (final change in batch) {
          final changeId = change['changeId'] as String?;
          if (changeId == null) continue;
          final outcome = outcomes[changeId];
          if (outcome == null) {
            allAccounted = false;
            continue;
          }
          await receiptStore.markSnapshotItem(
            snapshotId: snapshotId,
            changeId: changeId,
            disposition: outcome.outcome,
            reason: outcome.reason,
          );
        }
      }
      if (!allAccounted) {
        throw StateError(
          'The snapshot upload was interrupted; the captured rows will '
          'resume on the next sync.',
        );
      }
      final reviewCount = items
          .where((item) => item['disposition'] == 'review')
          .length;
      if (reviewCount > 0) {
        // Review is a typed, actionable bootstrap state, not an operation
        // failure. The durable summary keeps the staged row count so the
        // status survives a restart.
        await receiptStore.recordExchangeOutcome(
          peerId: peerId,
          epoch: epoch,
          outcome: SyncExchangeOutcome.attention,
          requested: reviewCount,
          accounted: 0,
          errorCode: 'snapshot_review',
        );
        throw SyncBootstrapResult.reviewRequired(reviewCount);
      }
      await receiptStore.completeSnapshotSession(snapshotId);
      await receiptStore.noteExchange(
        peerId: peerId,
        epoch: epoch,
        direction: 'pull',
        cursor: snapshotCursor,
      );
      if (_pairingStillCurrent(prefs, peerId)) {
        await prefs.setInt(_remoteCursorKey, snapshotCursor!);
        await prefs.setBool(_snapshotKey, true);
      }
    }

    final store = await _storeOrNull();
    // Pre-existing remote files still require verification before eviction.
    // New imports and uploads may still be waiting for a metadata receipt.
    final remoteCandidates = <String>{};
    final failedUploads = <String>{};
    var uploadedCount = 0;
    if (status != null && store != null) {
      uploadedCount = await _uploadLocalBlobs(
        host,
        status,
        store,
        remoteCandidates,
        failedUploads,
      );
    }

    var pushed = await _initialCursor(
      receiptStore: receiptStore,
      prefs: prefs,
      peerId: peerId,
      epoch: epoch,
      direction: 'push',
      preferenceKey: _pushedCursorKey,
    );
    // Confirmed rows are removed from the phone outbox. Include surviving
    // rows below an older build's cursor (a feature hold or interrupted ack).
    var scanAfter = 0;
    var pushedCount = 0;
    pushLoop:
    while (true) {
      final rows = await _db
          .customSelect(
            'SELECT id, entity_type, entity_id, operation, payload, device_id, created_at '
            'FROM sync_outbox WHERE id > ? ORDER BY id LIMIT ?',
            variables: [
              Variable.withInt(scanAfter),
              Variable.withInt(_maxBatch),
            ],
          )
          .get();
      if (rows.isEmpty) break;
      final changes = rows
          .map((row) {
            final data = row.data;
            final outboxId = data['id'] as int;
            return <String, dynamic>{
              'id': outboxId,
              'changeId': '$deviceId/$outboxId',
              'entityType': data['entity_type'],
              'entityId': data['entity_id'],
              'operation': data['operation'],
              'payload': jsonDecode(data['payload'] as String),
              'deviceId': data['device_id'],
              'originDeviceId': data['device_id'],
              'createdAt': data['created_at'],
            };
          })
          .toList(growable: false);
      scanAfter = rows.last.read<int>('id');
      final sendableChanges = <Map<String, dynamic>>[];
      for (final change in changes) {
        if (hold(change)) {
          await _db.transaction(() async {
            await receiptStore.holdForPeerUpgrade(peerId, epoch, change);
            await _db.customStatement('DELETE FROM sync_outbox WHERE id = ?', [
              change['id'],
            ]);
          });
        } else {
          sendableChanges.add(change);
        }
      }
      for (final batch in _splitIntoBatches(sendableChanges)) {
        final response = await _request(
          'POST',
          host.resolve('/api/v1/changes/apply'),
          body: {'changes': batch},
        );
        await _noteReceiptSupport(
          response,
          batch,
          peerId: peerId,
          epoch: epoch,
          receiptStore: receiptStore,
        );
        final outcomes = _readReceipts(response, batch);
        final expectedIds = [
          for (final change in batch)
            if (change['changeId'] is String) change['changeId'] as String,
        ];
        final answeredPrefix = <Map<String, dynamic>>[];
        for (final change in batch) {
          final changeId = change['changeId'] as String?;
          if (changeId == null || !outcomes.containsKey(changeId)) break;
          answeredPrefix.add(change);
        }
        final prefixCursor = answeredPrefix.isEmpty
            ? null
            : answeredPrefix.last['id'] as int?;
        await _recordPushReceipts(
          receiptStore,
          peerId: peerId,
          epoch: epoch,
          changes: batch,
          outcomes: outcomes,
          clean: false,
          cursor: prefixCursor != null && prefixCursor > pushed
              ? prefixCursor
              : null,
        );
        requested += expectedIds.length;
        accounted += answeredPrefix.length;
        // A confirmed outcome is durable even when it was rejected: the repair
        // record keeps the original revision for review.
        final confirmed = <int>{
          for (final change in batch)
            if (outcomes.containsKey(change['changeId'] as String? ?? ''))
              change['id'] as int,
        };
        if (confirmed.isNotEmpty) {
          final placeholders = List.filled(confirmed.length, '?').join(', ');
          await _db.customStatement(
            'DELETE FROM sync_outbox WHERE id IN ($placeholders)',
            confirmed.toList(growable: false),
          );
        }
        if (answeredPrefix.length != expectedIds.length) {
          // Keep the cursor before the first unanswered change so a retry
          // sends it again instead of silently skipping it.
          if (prefixCursor != null && prefixCursor > pushed) {
            pushed = prefixCursor;
            if (_pairingStillCurrent(prefs, peerId)) {
              await prefs.setInt(_pushedCursorKey, pushed);
            }
          }
          pushPartial = true;
          pushedCount += answeredPrefix.length;
          break pushLoop;
        }
        if (prefixCursor! > pushed) pushed = prefixCursor;
        if (_pairingStillCurrent(prefs, peerId)) {
          await prefs.setInt(_pushedCursorKey, pushed);
        }
        pushedCount += answeredPrefix.length;
      }
    }

    await _retryPushRepairs(
      hold: hold,
      host: host,
      peerId: peerId,
      epoch: epoch,
      receiptStore: receiptStore,
    );

    var remoteCursor = await _initialCursor(
      receiptStore: receiptStore,
      prefs: prefs,
      peerId: peerId,
      epoch: epoch,
      direction: 'pull',
      preferenceKey: _remoteCursorKey,
    );
    var pulledCount = 0;
    var pullPages = 0;
    for (; pullPages < 20; pullPages++) {
      final response = await _request(
        'GET',
        host.resolve('/api/v1/changes?after=$remoteCursor&limit=$_maxBatch'),
      );
      final raw = response['changes'];
      final next = response['nextCursor'];
      if (raw is! List || next is! int) {
        throw const FormatException('Invalid changes response from desktop.');
      }
      if (epoch.isEmpty && response['epoch'] is String) {
        epoch = response['epoch'] as String;
        await _storeEpoch(prefs, epoch, expectedPeerId: peerId);
      }
      // Stay bound to the epoch this exchange started with. Re-reading prefs
      // here would let a concurrent re-pair relabel this page to a new peer.
      final pageEpoch = epoch;
      final changes = _prepareChanges(
        raw.cast<Map<String, dynamic>>(),
        peerId: peerId,
        epoch: pageEpoch,
      );
      var pageNeedsAttention = false;
      if (changes.isNotEmpty) {
        final result = await SyncChangeApplier(_db).apply(
          changes,
          receiptContext: SyncReceiptContext(
            peerId: peerId,
            epoch: pageEpoch,
            direction: 'pull',
          ),
        );
        pageNeedsAttention = result.receipts.any(
          (receipt) =>
              receipt.outcome == 'rejected' || receipt.outcome == 'unsupported',
        );
        pulledCount += changes.length;
        requested += changes.length;
        accounted += changes.length;
      }
      remoteCursor = next;
      if (response['serverTimeMs'] is int) {
        await receiptStore.noteTrustedServerTime(
          peerId: peerId,
          epoch: pageEpoch,
          serverTimeMs: response['serverTimeMs'] as int,
        );
      }
      // Persist the cursor before acknowledging it to the desktop.
      await receiptStore.noteExchange(
        peerId: peerId,
        epoch: pageEpoch,
        direction: 'pull',
        cursor: remoteCursor,
        errorCode: pageNeedsAttention ? 'changes_need_attention' : null,
      );
      if (_pairingStillCurrent(prefs, peerId)) {
        await prefs.setInt(_remoteCursorKey, remoteCursor);
      }
      await _request(
        'POST',
        host.resolve('/api/v1/changes/ack'),
        body: {'cursor': remoteCursor},
      );
      if (response['hasMore'] != true) break;
      if (pullPages == 19) pullPartial = true;
    }

    await _retryPullRepairs(
      peerId: peerId,
      epoch: epoch,
      receiptStore: receiptStore,
    );

    var downloadedCount = 0;
    var failedDownloads = 0;
    var repairedUploads = 0;
    if (status != null && store != null) {
      (
        downloadedCount,
        failedDownloads,
        repairedUploads,
      ) = await _downloadReferencedBlobs(
        host,
        status,
        store,
        remoteCandidates,
        failedUploads,
      );
    }
    uploadedCount += repairedUploads;
    final storageUnavailable =
        storeLoader != null &&
        (store == null ||
            (_advertisesAttachments(status) &&
                status?['blobsAvailable'] == false)) &&
        await (_db.select(_db.attachments)..limit(1)).getSingleOrNull() != null;

    final openRepairs = await receiptStore.openRejectionCount(
      peerId: peerId,
      epoch: epoch,
    );
    final reviewCount = await SnapshotReconciliationService(
      _db,
    ).reviewCount(peerId: peerId, epoch: epoch);
    // Only durable, still-actionable work blocks a clean checkpoint. A repair
    // that was rejected and then successfully retried in this same exchange no
    // longer blocks it.
    final actionable =
        openRepairs > 0 ||
        reviewCount > 0 ||
        failedUploads.isNotEmpty ||
        failedDownloads > 0 ||
        storageUnavailable;
    final clean = !pushPartial && !pullPartial && !actionable;
    final outcome = clean
        ? SyncExchangeOutcome.clean
        : actionable
        ? SyncExchangeOutcome.attention
        : SyncExchangeOutcome.partial;
    await receiptStore.recordExchangeOutcome(
      peerId: peerId,
      epoch: epoch,
      outcome: outcome,
      requested: requested < accounted ? accounted : requested,
      accounted: accounted,
      continuationCursor: outcome == SyncExchangeOutcome.partial
          ? (pullPartial ? remoteCursor : pushed)
          : null,
      errorCode: clean
          ? null
          : storageUnavailable
          ? 'attachment_storage_unavailable'
          : failedUploads.isNotEmpty
          ? 'attachment_upload_failed'
          : failedDownloads > 0
          ? 'attachment_download_failed'
          : outcome == SyncExchangeOutcome.partial
          ? 'exchange_partial'
          : 'exchange_needs_attention',
    );
    if (_pairingStillCurrent(prefs, peerId)) {
      await prefs.setString(_lastSyncKey, AppClock.now().toIso8601String());
    }
    if (storageUnavailable) {
      return 'Sync needs attention. Attachment storage is unavailable. Sync again to retry.';
    }
    if (failedUploads.isNotEmpty) {
      return 'Sync needs attention: ${failedUploads.length} attachment upload(s) failed. Check the original files and sync again.';
    }
    if (failedDownloads > 0) {
      return 'Sync needs attention: $failedDownloads attachment download(s) failed. Sync again to retry.';
    }
    final attachmentNote = uploadedCount == 0 && downloadedCount == 0
        ? ''
        : ', $uploadedCount files uploaded, $downloadedCount downloaded';
    if (outcome == SyncExchangeOutcome.clean) {
      return 'Sync complete: $pushedCount sent, $pulledCount received'
          '$attachmentNote.';
    }
    if (outcome == SyncExchangeOutcome.partial) {
      return 'Sync partial: $pushedCount sent, $pulledCount received. '
          'Sync again to continue from the saved position.';
    }
    return 'Sync needs attention: $pushedCount sent, $pulledCount received'
        '$attachmentNote. Open the Sync tab to review the remaining items.';
  }

  /// Seeds a direction cursor from the legacy preference only when the saved
  /// peer and epoch prove the cursor belongs to this same pairing. A cursor is
  /// never copied into a new peer or epoch.
  Future<int> _initialCursor({
    required SyncReceiptStore receiptStore,
    required SharedPreferences prefs,
    required String peerId,
    required String epoch,
    required String direction,
    required String preferenceKey,
  }) async {
    final stored = await receiptStore.directionCursor(
      peerId: peerId,
      epoch: epoch,
      direction: direction,
    );
    if (stored != null) return stored;
    if (prefs.getString(_peerIdKey) != peerId ||
        prefs.getString(_epochKey) != epoch) {
      return 0;
    }
    final legacy = prefs.getInt(preferenceKey) ?? 0;
    await receiptStore.noteExchange(
      peerId: peerId,
      epoch: epoch,
      direction: direction,
      cursor: legacy,
    );
    return legacy;
  }

  bool _requiresPeerUpgrade(
    Map<String, dynamic> change, {
    required bool recurrenceSpecSupported,
    required bool completionSlotsSupported,
  }) {
    if (change['operation'] != 'upsert') return false;
    final payload = change['payload'];
    if (payload is! Map) return false;
    final spec = payload['recurrence_spec'];
    final rich = spec is String && spec.trim().isNotEmpty;
    if (rich && !recurrenceSpecSupported) return true;
    if (completionSlotsSupported) return false;
    if (change['entityType'] == 'todo_completion') {
      return payload['slot_kind'] != null &&
          payload['slot_kind'] != 'legacy_instant';
    }
    final rule = payload['recurrence_rule'];
    return change['entityType'] == 'todo' &&
        (rich || (rule is String && rule.isNotEmpty && rule != 'none')) &&
        payload['due_kind'] != null &&
        payload['due_kind'] != 'legacy_instant';
  }

  /// Splits changes by both row count and encoded request size. The size
  /// calculation includes the JSON envelope sent to the server.
  List<List<Map<String, dynamic>>> _splitIntoBatches(
    List<Map<String, dynamic>> changes,
  ) {
    final batches = <List<Map<String, dynamic>>>[];
    var current = <Map<String, dynamic>>[];

    for (final change in changes) {
      final candidate = [...current, change];
      final encodedSize = utf8
          .encode(jsonEncode({'changes': candidate}))
          .length;
      if (encodedSize > _maxBatchBytes || candidate.length > _maxBatch) {
        if (current.isEmpty) {
          throw StateError(
            'A single sync change is too large to send safely. Shorten or '
            'remove the oversized record, then try syncing again.',
          );
        }
        batches.add(current);
        current = <Map<String, dynamic>>[];
        final singleSize = utf8
            .encode(
              jsonEncode({
                'changes': [change],
              }),
            )
            .length;
        if (singleSize > _maxBatchBytes) {
          throw StateError(
            'A single sync change is too large to send safely. Shorten or '
            'remove the oversized record, then try syncing again.',
          );
        }
        current.add(change);
      } else {
        current.add(change);
      }
    }

    if (current.isNotEmpty) batches.add(current);
    return batches;
  }

  /// Conflict rules live in [SyncChangeApplier], shared with the desktop
  /// server, so both sides pick the same winner for a row.
  Future<void> _applyChanges(
    List<Map<String, dynamic>> changes, {
    String? peerId,
    String? epoch,
    String direction = 'pull',
  }) async {
    if (peerId == null || epoch == null) {
      await SyncChangeApplier(_db).apply(changes);
      return;
    }
    await SyncChangeApplier(_db).apply(
      _prepareChanges(changes, peerId: peerId, epoch: epoch),
      receiptContext: SyncReceiptContext(
        peerId: peerId,
        epoch: epoch,
        direction: direction,
      ),
    );
  }

  /// Gives every change a repeatable receipt key. Incremental rows use the
  /// origin stream and outbox id; snapshot rows use the tuple from §3.
  List<Map<String, dynamic>> _prepareChanges(
    List<Map<String, dynamic>> changes, {
    required String peerId,
    required String epoch,
  }) {
    return [
      for (final change in changes)
        if (change['changeId'] is String)
          change
        else
          <String, dynamic>{
            ...change,
            'changeId': _changeKey(change, peerId: peerId, epoch: epoch),
          },
    ];
  }

  String _changeKey(
    Map<String, dynamic> change, {
    required String peerId,
    required String epoch,
  }) {
    final id = change['id'];
    if (id is int) return '$peerId/$id';
    final type = change['entityType'];
    final entityId = change['entityId'];
    final payload = change['payload'];
    var version = '';
    var counter = 0;
    if (payload is Map) {
      final versionKey = type is String
          ? SyncChangeApplier.versionKeyFor(type)
          : null;
      if (versionKey != null && payload[versionKey] is int) {
        version = '${payload[versionKey]}';
      }
      if (payload['hlc_counter'] is int) {
        counter = payload['hlc_counter'] as int;
      }
    }
    return 'snapshot:$epoch:$type:$entityId:$version:$counter';
  }

  Map<String, _PushReceipt> _readReceipts(
    Map<String, dynamic> response,
    List<Map<String, dynamic>> batch,
  ) {
    final raw = response['receipts'];
    final outcomes = <String, _PushReceipt>{};
    final expected = <String, Map<String, dynamic>>{};
    final duplicateEnvelopeIds = <String>{};
    for (final change in batch) {
      final changeId = change['changeId'];
      if (changeId is! String) continue;
      if (expected.containsKey(changeId)) {
        duplicateEnvelopeIds.add(changeId);
      } else {
        expected[changeId] = change;
      }
    }
    if (raw is List) {
      for (final item in raw.whereType<Map>()) {
        final changeId = item['changeId'];
        final outcome = item['outcome'];
        if (changeId is! String || outcome is! String) continue;
        if (!expected.containsKey(changeId) ||
            duplicateEnvelopeIds.contains(changeId)) {
          // Unsolicited IDs and ambiguous duplicate envelopes acknowledge
          // nothing.
          continue;
        }
        if (!const {
          'applied',
          'replay',
          'superseded',
          'rejected',
          'unsupported',
        }.contains(outcome)) {
          continue;
        }
        final envelope = expected[changeId]!;
        final receiptType = item['entityType'];
        final receiptEntity = item['entityId'];
        if (receiptType is String && receiptType != envelope['entityType']) {
          continue;
        }
        if (receiptEntity is String && receiptEntity != envelope['entityId']) {
          continue;
        }
        final envelopeOperation = envelope['operation'];
        final receiptOperation = item['operation'];
        if (receiptOperation is String &&
            envelopeOperation is String &&
            receiptOperation != envelopeOperation) {
          continue;
        }
        final receipt = _PushReceipt(
          outcome: outcome,
          reason: item['reason'] is String ? item['reason'] as String : null,
          revision: item['revision'] is int ? item['revision'] as int : null,
          counter: item['counter'] is int ? item['counter'] as int : null,
          operation: receiptOperation is String ? receiptOperation : null,
          entityType: receiptType is String ? receiptType : null,
          entityId: receiptEntity is String ? receiptEntity : null,
        );
        final prior = outcomes[changeId];
        if (prior != null &&
            (prior.outcome != receipt.outcome ||
                prior.reason != receipt.reason)) {
          // Duplicate contradictory receipts acknowledge nothing.
          outcomes.remove(changeId);
          duplicateEnvelopeIds.add(changeId);
          continue;
        }
        outcomes[changeId] = receipt;
      }
      // A receipt bound to another revision, counter or operation is not this
      // request. The operation is read from the envelope when the receipt does
      // not echo it, matching the actual v28 wire shape.
      for (final change in batch) {
        final changeId = change['changeId'] as String?;
        final receipt = changeId == null ? null : outcomes[changeId];
        if (receipt == null) continue;
        final payload = change['payload'];
        final type = change['entityType'];
        final versionKey = type is String
            ? SyncChangeApplier.versionKeyFor(type)
            : null;
        final revision = payload is Map && versionKey != null
            ? payload[versionKey]
            : null;
        final counter = payload is Map && payload['hlc_counter'] is int
            ? payload['hlc_counter'] as int
            : 0;
        if ((receipt.revision != null &&
                revision is int &&
                receipt.revision != revision) ||
            (receipt.counter != null && receipt.counter != counter) ||
            (receipt.operation != null &&
                receipt.operation != change['operation'])) {
          outcomes.remove(changeId);
        }
      }
      return outcomes;
    }

    // Older desktops do not echo receipts. Match any returned rejection by
    // entity conservatively: when two edits to the same entity cannot be told
    // apart, keep both for reconciliation instead of guessing one.
    final rejected = response['rejected'];
    final rejectedTypes = <String, Set<String>>{};
    if (rejected is List) {
      for (final item in rejected.whereType<Map>()) {
        final type = item['entityType'];
        final id = item['entityId'];
        final reason = item['reason'];
        if (type is String && id is String) {
          rejectedTypes.putIfAbsent(type, () => <String>{}).add(id);
          outcomes['legacy:$type:$id'] = _PushReceipt(
            outcome: 'rejected',
            reason: reason is String ? reason : 'rejected',
          );
        }
      }
    }
    for (final change in batch) {
      final changeId = change['changeId'] as String?;
      if (changeId == null) continue;
      final type = change['entityType'];
      final id = change['entityId'];
      final ambiguous =
          rejectedTypes[type]?.contains(id) == true &&
          batch
                  .where((c) => c['entityType'] == type && c['entityId'] == id)
                  .length >
              1;
      final rejection = rejectedTypes[type]?.contains(id) == true;
      if (rejection || ambiguous) {
        outcomes[changeId] = const _PushReceipt(
          outcome: 'rejected',
          reason: 'rejected_by_peer',
        );
      }
      // No per-change receipt means the request is unanswered. It stays in the
      // outbox and the UI asks the user to update the peer.
    }
    return outcomes;
  }

  Future<bool> _retryPushRepairs({
    required bool Function(Map<String, dynamic>) hold,
    required Uri host,
    required String peerId,
    required String epoch,
    required SyncReceiptStore receiptStore,
  }) async {
    final claims = await receiptStore.claimRepairs(
      peerId: peerId,
      epoch: epoch,
      direction: 'push',
    );
    if (claims.isEmpty) return false;
    var unresolved = false;
    final byChangeId = <String, SyncRepairClaim>{};
    final repairs = <Map<String, dynamic>>[];
    for (final claim in claims) {
      final envelope = claim.decodeEnvelope();
      if (envelope == null) {
        unresolved = true;
        await receiptStore.markRepairMalformed(claim);
        continue;
      }
      if (hold(envelope)) {
        await receiptStore.deferRepair(
          claim,
          reasonCode: 'peer_upgrade',
          capabilityGated: true,
          incrementAttempts: false,
        );
        continue;
      }
      byChangeId[claim.changeId] = claim;
      repairs.add(envelope);
    }
    for (final batch in _splitIntoBatches(repairs)) {
      final response = await _request(
        'POST',
        host.resolve('/api/v1/changes/apply'),
        body: {'changes': batch},
      );
      await _noteReceiptSupport(
        response,
        batch,
        peerId: peerId,
        epoch: epoch,
        receiptStore: receiptStore,
      );
      final outcomes = _readReceipts(response, batch);
      for (final change in batch) {
        final changeId = change['changeId'] as String?;
        final claim = changeId == null ? null : byChangeId[changeId];
        if (claim == null) continue;
        final outcome = outcomes[changeId];
        if (outcome == null) {
          // The reply did not account for this envelope. Keep the repair open;
          // its claim lease expires on its own, so the next pass can retry.
          unresolved = true;
          await receiptStore.deferRepair(
            claim,
            reasonCode: 'no_receipt',
            incrementAttempts: false,
          );
          continue;
        }
        final needsAttention =
            outcome.outcome == 'rejected' || outcome.outcome == 'unsupported';
        if (needsAttention) {
          unresolved = true;
          await receiptStore.deferRepair(
            claim,
            reasonCode: outcome.reason ?? 'rejected',
            capabilityGated: outcome.outcome == 'unsupported',
          );
        } else {
          await receiptStore.resolveRepair(
            claim,
            resolutionKind: outcome.outcome,
          );
        }
      }
    }
    if (await receiptStore.openRejectionCount(
          peerId: peerId,
          epoch: epoch,
          direction: 'push',
        ) >
        0) {
      unresolved = true;
    }
    return unresolved;
  }

  Future<bool> _retryPullRepairs({
    required String peerId,
    required String epoch,
    required SyncReceiptStore receiptStore,
  }) async {
    final claims = await receiptStore.claimRepairs(
      peerId: peerId,
      epoch: epoch,
      direction: 'pull',
    );
    if (claims.isEmpty) return false;
    var unresolved = false;
    final byChangeId = <String, SyncRepairClaim>{};
    final repairs = <Map<String, dynamic>>[];
    for (final claim in claims) {
      final envelope = claim.decodeEnvelope();
      if (envelope == null) {
        unresolved = true;
        await receiptStore.markRepairMalformed(claim);
        continue;
      }
      byChangeId[claim.changeId] = claim;
      repairs.add(envelope);
    }
    if (repairs.isEmpty) return unresolved;
    try {
      final result = await SyncChangeApplier(_db).apply(
        repairs,
        receiptContext: SyncReceiptContext(
          peerId: peerId,
          epoch: epoch,
          direction: 'pull',
        ),
      );
      final outcomes = {
        for (final receipt in result.receipts)
          if (receipt.changeId != null) receipt.changeId!: receipt,
      };
      for (final entry in byChangeId.entries) {
        final receipt = outcomes[entry.key];
        if (receipt == null) {
          unresolved = true;
          await receiptStore.deferRepair(
            entry.value,
            reasonCode: 'no_receipt',
            incrementAttempts: false,
          );
          continue;
        }
        final needsAttention =
            receipt.outcome == 'rejected' || receipt.outcome == 'unsupported';
        if (needsAttention) {
          unresolved = true;
          // The applier already counted this rejection once.
          await receiptStore.deferRepair(
            entry.value,
            reasonCode: receipt.reason ?? 'rejected',
            incrementAttempts: false,
            capabilityGated: receipt.outcome == 'unsupported',
          );
        } else {
          await receiptStore.resolveRepair(
            entry.value,
            resolutionKind: receipt.outcome,
          );
        }
      }
    } on Object catch (_) {
      for (final claim in byChangeId.values) {
        await receiptStore.deferRepair(claim, reasonCode: 'apply_failed');
      }
      return true;
    }
    return unresolved ||
        await receiptStore.openRejectionCount(
              peerId: peerId,
              epoch: epoch,
              direction: 'pull',
            ) >
            0;
  }

  /// Receipt support is proven only by an apply response that actually echoes
  /// a `receipts` array. Exchange outcomes never change this evidence.
  Future<void> _noteReceiptSupport(
    Map<String, dynamic> response,
    List<Map<String, dynamic>> batch, {
    required String peerId,
    required String epoch,
    required SyncReceiptStore receiptStore,
  }) async {
    if (response['receipts'] is List) {
      await receiptStore.recordObservedReceipts(peerId: peerId, epoch: epoch);
      // Kept for older callers; live status derives receipt support from the
      // peer/epoch-scoped capability row.
      await _db.setSetting(AppDatabase.syncPeerUpdateNeededSettingKey, '0');
      return;
    }
    if (batch.isNotEmpty) {
      await _db.setSetting(AppDatabase.syncPeerUpdateNeededSettingKey, '1');
    }
  }

  static bool _sameFeatures(Set<String> a, Set<String> b) {
    if (a.length != b.length) return false;
    for (final feature in a) {
      if (!b.contains(feature)) return false;
    }
    return true;
  }

  bool _pairingStillCurrent(SharedPreferences prefs, String peerId) {
    return prefs.getString(_peerIdKey) == peerId;
  }

  Future<void> _recordPushReceipts(
    SyncReceiptStore store, {
    required String peerId,
    required String epoch,
    required List<Map<String, dynamic>> changes,
    required Map<String, _PushReceipt> outcomes,
    required bool clean,
    required int? cursor,
  }) async {
    final now = AppClock.now().millisecondsSinceEpoch;
    for (final change in changes) {
      final changeId = change['changeId'] as String?;
      if (changeId == null) continue;
      final outcome = outcomes[changeId];
      if (outcome == null) continue;
      final needsAttention =
          outcome.outcome == 'rejected' || outcome.outcome == 'unsupported';
      final payloadSha256 = sha256
          .convert(utf8.encode(jsonEncode(change['payload'])))
          .toString();
      final prior = await _db
          .customSelect(
            'SELECT payload_sha256 FROM sync_change_receipts '
            'WHERE peer_id = ? AND epoch = ? AND direction = ? '
            'AND change_id = ?',
            variables: [
              Variable.withString(peerId),
              Variable.withString(epoch),
              Variable.withString('push'),
              Variable.withString(changeId),
            ],
          )
          .getSingleOrNull();
      if (prior != null &&
          prior.readNullable<String>('payload_sha256') != payloadSha256) {
        // Never overwrite an acknowledged change under the same ID. Keep the
        // outbox row queued and surface a durable conflict for the user.
        outcomes.remove(changeId);
        await _db.customStatement(
          'INSERT INTO sync_rejected_changes '
          '(peer_id, epoch, direction, change_id, entity_type, entity_id, '
          'operation, payload_json, reason_code, attempts, first_seen_ms, '
          'last_seen_ms, resolved_ms, last_attempt_ms, payload_sha256, '
          'capability_version) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, NULL, ?, ?, ?) '
          'ON CONFLICT(peer_id, epoch, direction, change_id) DO UPDATE SET '
          'attempts = sync_rejected_changes.attempts + 1, '
          'last_seen_ms = excluded.last_seen_ms, '
          'last_attempt_ms = excluded.last_attempt_ms, '
          'reason_code = excluded.reason_code, '
          'payload_json = excluded.payload_json',
          [
            peerId,
            epoch,
            'push',
            changeId,
            change['entityType'],
            change['entityId'],
            change['operation'],
            jsonEncode(change),
            'change_id_conflict',
            now,
            now,
            now,
            payloadSha256,
            SyncReceiptStore.currentCapabilityVersion,
          ],
        );
        continue;
      }
      await _db.customStatement(
        'INSERT INTO sync_change_receipts '
        '(peer_id, epoch, direction, change_id, entity_type, entity_id, '
        'payload_sha256, revision, counter, operation, outcome, reason, '
        'capability_version, first_seen_ms, last_seen_ms) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
        'ON CONFLICT(peer_id, epoch, direction, change_id) DO UPDATE SET '
        'outcome = excluded.outcome, reason = excluded.reason, '
        'entity_type = COALESCE(excluded.entity_type, '
        'sync_change_receipts.entity_type), '
        'entity_id = COALESCE(excluded.entity_id, '
        'sync_change_receipts.entity_id), '
        'capability_version = COALESCE(excluded.capability_version, '
        'sync_change_receipts.capability_version), '
        'last_seen_ms = excluded.last_seen_ms',
        [
          peerId,
          epoch,
          'push',
          changeId,
          change['entityType'],
          change['entityId'],
          payloadSha256,
          outcome.revision,
          outcome.counter,
          outcome.operation ?? change['operation'],
          outcome.outcome,
          outcome.reason,
          outcome.outcome == 'unsupported'
              ? SyncReceiptStore.currentCapabilityVersion
              : null,
          now,
          now,
        ],
      );
      if (!needsAttention) {
        await _db.customStatement(
          'UPDATE sync_rejected_changes SET resolved_ms = ?, '
          'resolution_kind = ?, last_attempt_ms = ? '
          'WHERE peer_id = ? AND epoch = ? AND direction = ? '
          'AND change_id = ? AND resolved_ms IS NULL',
          [now, outcome.outcome, now, peerId, epoch, 'push', changeId],
        );
        continue;
      }
      await _db.customStatement(
        'INSERT INTO sync_rejected_changes '
        '(peer_id, epoch, direction, change_id, entity_type, entity_id, '
        'operation, payload_json, reason_code, attempts, first_seen_ms, '
        'last_seen_ms, resolved_ms, last_attempt_ms, payload_sha256, '
        'capability_version) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 1, ?, ?, NULL, ?, ?, ?) '
        'ON CONFLICT(peer_id, epoch, direction, change_id) DO UPDATE SET '
        'attempts = sync_rejected_changes.attempts + 1, '
        'last_seen_ms = excluded.last_seen_ms, '
        'last_attempt_ms = excluded.last_attempt_ms, '
        'reason_code = excluded.reason_code, '
        'resolved_ms = NULL',
        [
          peerId,
          epoch,
          'push',
          changeId,
          change['entityType'],
          change['entityId'],
          change['operation'],
          jsonEncode(change),
          outcome.reason ?? 'rejected',
          now,
          now,
          now,
          payloadSha256,
          outcome.outcome == 'unsupported'
              ? SyncReceiptStore.currentCapabilityVersion
              : null,
        ],
      );
    }
    await store.noteExchange(
      peerId: peerId,
      epoch: epoch,
      direction: 'push',
      cursor: cursor,
      clean: clean,
      errorCode: clean ? null : 'changes_need_attention',
    );
  }

  /// Downloads one missing attachment from the paired desktop. Exposed for
  /// the placeholder tile's Download action; returns false when offline or
  /// when the desktop does not advertise attachments.
  Future<bool> downloadAttachment(
    String sha256Hex, {
    required String kind,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    if (await _db.getSetting(AppDatabase.syncRebaseRequiredSettingKey) == '1') {
      return false;
    }
    final hostText = prefs.getString(_hostKey);
    if (hostText == null || prefs.getString(_pinKey) == null) return false;
    final store = await _storeOrNull();
    if (store == null) return false;
    if (await store.hasVerifiedBlob(sha256Hex)) return true;
    final status = await _serverStatus(_normalizeHost(hostText));
    if (status == null || !_supportsAttachments(status)) return false;
    return _downloadBlob(_normalizeHost(hostText), store, sha256Hex, kind);
  }

  /// Pins a blob so the phone cache eviction pass keeps it.
  Future<void> pinAttachment(String sha256Hex, bool pinned) async {
    await _db.customStatement(
      'INSERT INTO attachment_blobs (sha256, size_bytes, state, pinned) '
      "VALUES (?, 0, 'missing', ?) "
      'ON CONFLICT(sha256) DO UPDATE SET pinned = excluded.pinned',
      [sha256Hex, pinned ? 1 : 0],
    );
  }

  Future<AttachmentStore?> _storeOrNull() async {
    final loader = storeLoader;
    if (loader == null) return null;
    try {
      final store = await loader();
      await store.ensureLayout();
      return store;
    } on Object catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> _serverStatus(Uri host) async {
    try {
      return await _request('GET', host.resolve('/api/v1/status'));
    } on HttpException {
      // An older desktop has no status route; metadata-only sync still works.
      return null;
    }
  }

  bool _advertisesAttachments(Map<String, dynamic>? status) {
    final features = status?['features'];
    return features is List &&
        features.contains(LanSyncServer.featureAttachments);
  }

  bool _supportsAttachments(Map<String, dynamic> status) =>
      _advertisesAttachments(status) && status['blobsAvailable'] == true;

  Future<int> _uploadLocalBlobs(
    Uri host,
    Map<String, dynamic> status,
    AttachmentStore store,
    Set<String> remoteCandidates,
    Set<String> failedUploads,
  ) async {
    if (!_supportsAttachments(status)) return 0;
    final maxBlob = status['maxBlobBytes'] is int
        ? status['maxBlobBytes'] as int
        : LanSyncServer.maxBlobBytes;
    // Inventory both sides even when the expected local original vanished.
    // A download preference must never turn a missing upload into success.
    final rows = await _db
        .customSelect(
          'SELECT DISTINCT a.sha256, b.state, b.fail_count FROM attachments a '
          'LEFT JOIN attachment_blobs b ON b.sha256=a.sha256 ORDER BY a.sha256',
        )
        .get();
    final manual =
        await _downloadPolicy() == AttachmentRules.downloadPolicyManual;
    final hashes = <String>[];
    final unresolved = <String>{};
    for (final row in rows) {
      final hash = row.read<String>('sha256');
      final state = row.readNullable<String>('state');
      // A failed explicit download can change a missing original's cache
      // state from present to missing/failed. Keep checking it until one
      // peer has good bytes. Intentional evictions have no failed attempts.
      if ((row.readNullable<int>('fail_count') ?? 0) > 0) {
        unresolved.add(hash);
      }
      if (state == 'present' ||
          (manual && state == null) ||
          unresolved.contains(hash) ||
          await store.hasBlob(hash)) {
        hashes.add(hash);
      }
    }
    var uploaded = 0;
    for (var start = 0; start < hashes.length; start += 200) {
      final end = (start + 200).clamp(0, hashes.length);
      final batch = hashes.sublist(start, end);
      final response = await _request(
        'POST',
        host.resolve('/api/v1/blobs/missing'),
        body: {'hashes': batch},
      );
      final missing = response['missing'];
      if (missing is! List ||
          !missing.every((h) => h is String && batch.contains(h))) {
        throw const FormatException(
          'Invalid attachment availability response.',
        );
      }
      final pending = missing.cast<String>().toSet();
      for (final hash in batch) {
        if (pending.contains(hash)) continue;
        final features = status['features'];
        if (unresolved.contains(hash) &&
            features is List &&
            features.contains(LanSyncServer.featureBlobVerification)) {
          final proof = await _request(
            'POST',
            host.resolve('/api/v1/blobs/missing'),
            body: {
              'hashes': [hash],
              'verifyForEviction': true,
            },
          );
          if (proof['verifiedForEviction'] != hash) {
            pending.add(hash);
            continue;
          }
          // Proof of a remote copy does not repair the local cache.
          // Only a successful local transfer resets its failure counter.
        }
        if (await store.hasBlob(hash)) {
          remoteCandidates.add(hash);
        }
      }
      for (final hash in pending) {
        if (await _tryUpload(host, store, hash, maxBlob)) {
          uploaded++;
        } else {
          failedUploads.add(hash);
        }
      }
    }
    // Check one rotating remote original per sync independently of the
    // cache cap. Use the existing single-hash verification protocol.
    final features = status['features'];
    if (remoteCandidates.isNotEmpty &&
        features is List &&
        features.contains(LanSyncServer.featureBlobVerification)) {
      const cursor = 'sync.lastVerifiedAttachment';
      final prefs = await SharedPreferences.getInstance();
      final previous = prefs.getString(cursor) ?? '';
      final hash = remoteCandidates.firstWhere(
        (hash) => hash.compareTo(previous) > 0,
        orElse: () => remoteCandidates.first,
      );
      final proof = await _request(
        'POST',
        host.resolve('/api/v1/blobs/missing'),
        body: {
          'hashes': [hash],
          'verifyForEviction': true,
        },
      );
      final missing = proof['missing'];
      if (missing is List && missing.contains(hash)) {
        remoteCandidates.remove(hash);
        if (await _tryUpload(host, store, hash, maxBlob)) {
          uploaded++;
        } else {
          failedUploads.add(hash);
        }
      }
      await prefs.setString(cursor, hash);
    }
    return uploaded;
  }

  // Isolate file failures from metadata exchange. Pairing, transport and
  // protocol failures still follow the normal sync recovery path.
  Future<bool> _tryUpload(
    Uri host,
    AttachmentStore store,
    String hash,
    int limit,
  ) async {
    try {
      final bytes = await store.readBytes(hash);
      if (bytes.length > limit) return false;
      await _putBlob(host, hash, bytes);
      return true;
    } on AttachmentBlobCorruptException {
      return false;
    } on FileSystemException {
      return false;
    }
  }

  Future<void> _putBlob(Uri host, String hash, Uint8List bytes) async {
    final prefs = await SharedPreferences.getInstance();
    final pin = prefs.getString(_pinKey);
    final token = await _tokenStore.read();
    if (pin == null || token == null || token.isEmpty) {
      throw StateError('Phone is not paired.');
    }
    final client = pinnedSyncHttpClient(pin);
    try {
      final request = await client
          .openUrl('PUT', host.resolve('/api/v1/blobs/$hash'))
          .timeout(const Duration(seconds: 12));
      request.headers
        ..contentType = ContentType.binary
        ..contentLength = bytes.length
        ..set(HttpHeaders.authorizationHeader, 'Bearer $token');
      final epoch = prefs.getString(_epochKey);
      if (epoch != null) request.headers.set(_epochHeader, epoch);
      request.add(bytes);
      final response = await request.close().timeout(
        const Duration(seconds: 60),
      );
      await response.drain<void>();
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException(
          'Blob upload failed with HTTP ${response.statusCode}',
          uri: request.uri,
        );
      }
    } finally {
      client.close(force: true);
    }
  }

  Future<(int, int, int)> _downloadReferencedBlobs(
    Uri host,
    Map<String, dynamic> status,
    AttachmentStore store,
    Set<String> remoteCandidates,
    Set<String> failedUploads,
  ) async {
    if (!_supportsAttachments(status)) return (0, 0, 0);
    final policy = await _downloadPolicy();
    final rows = await _db
        .customSelect(
          // With schema 33 an intentional eviction is a previously accessed,
          // missing file without failures. Pins and failed transfers must retry.
          'SELECT DISTINCT a.sha256, a.kind, a.size_bytes, COALESCE(local.pinned, 0) AS keep_local '
          'FROM attachments a LEFT JOIN attachment_blobs local ON local.sha256=a.sha256 '
          'WHERE NOT EXISTS (SELECT 1 FROM attachment_blobs b '
          "WHERE b.sha256=a.sha256 AND b.state='missing' AND b.pinned=0 "
          'AND b.fail_count=0 AND b.last_accessed_at IS NOT NULL)',
        )
        .get();
    var downloaded = 0;
    var failed = 0;
    for (final row in rows) {
      final hash = row.read<String>('sha256');
      final pinned = row.read<int>('keep_local') == 1;
      if (failedUploads.contains(hash) ||
          (!pinned && policy == AttachmentRules.downloadPolicyManual)) {
        continue;
      }
      try {
        if (await store.readableCacheEntry(hash)) continue;
      } on FileSystemException {
        failed++;
        continue;
      }
      final kind = row.read<String>('kind');
      final size = row.read<int>('size_bytes');
      if (!pinned &&
          policy == AttachmentRules.downloadPolicyAuto &&
          kind == 'image' &&
          size > AttachmentRules.autoDownloadMaxImageBytes) {
        continue;
      }
      remoteCandidates.remove(hash);
      if (await _downloadBlob(host, store, hash, kind)) {
        downloaded++;
      } else {
        failed++;
      }
    }
    final features = status['features'];
    final repairs =
        policy != AttachmentRules.downloadPolicyManual &&
            features is List &&
            features.contains(LanSyncServer.featureBlobVerification)
        ? await _evictCache(host, store, remoteCandidates, failedUploads)
        : 0;
    return (downloaded, failed, repairs);
  }

  Future<String> _downloadPolicy() async {
    final value = await _db.getSetting(
      AttachmentRules.downloadPolicySettingKey,
    );
    if (value == AttachmentRules.downloadPolicyAll ||
        value == AttachmentRules.downloadPolicyManual ||
        value == AttachmentRules.downloadPolicyAuto) {
      return value!;
    }
    return AttachmentRules.downloadPolicyAuto;
  }

  Future<bool> _downloadBlob(
    Uri host,
    AttachmentStore store,
    String hash,
    String kind,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final pin = prefs.getString(_pinKey);
    final token = await _tokenStore.read();
    if (pin == null || token == null || token.isEmpty) return false;
    // Resume within this transfer only. Never persist plaintext partial files.
    final received = BytesBuilder(copy: false);
    for (var attempt = 0; attempt < 2; attempt++) {
      HttpClient? client;
      try {
        final existing = received.length;
        client = pinnedSyncHttpClient(pin);
        final request = await client
            .openUrl('GET', host.resolve('/api/v1/blobs/$hash'))
            .timeout(const Duration(seconds: 12));
        request.headers
          ..set(HttpHeaders.authorizationHeader, 'Bearer $token')
          ..set(HttpHeaders.acceptHeader, 'application/octet-stream');
        final epoch = prefs.getString(_epochKey);
        if (epoch != null) request.headers.set(_epochHeader, epoch);
        if (existing > 0) {
          request.headers.set(HttpHeaders.rangeHeader, 'bytes=$existing-');
        }
        final response = await request.close().timeout(
          const Duration(seconds: 30),
        );
        if (response.statusCode == HttpStatus.ok) {
          received.clear();
        } else if (response.statusCode == HttpStatus.partialContent) {
          if (existing == 0 ||
              !(response.headers.value(HttpHeaders.contentRangeHeader) ?? '')
                  .startsWith('bytes $existing-')) {
            received.clear();
            throw const FormatException('Invalid download range.');
          }
        } else if (response.statusCode !=
            HttpStatus.requestedRangeNotSatisfiable) {
          throw HttpException(
            'Blob download failed with HTTP ${response.statusCode}',
            uri: request.uri,
          );
        }
        if (response.statusCode != HttpStatus.requestedRangeNotSatisfiable) {
          final limit = AttachmentRules.maxFileBytes;
          if (response.contentLength > limit - received.length) {
            throw const FormatException(
              'Attachment exceeds the download limit.',
            );
          }
          await for (final chunk in response.timeout(
            const Duration(seconds: 30),
          )) {
            if (chunk.length > limit - received.length) {
              received.clear();
              throw const FormatException(
                'Attachment exceeds the download limit.',
              );
            }
            received.add(chunk);
          }
        }
        final bytes = received.takeBytes();
        if (bytes.isEmpty || sha256.convert(bytes).toString() != hash) {
          throw const FormatException('Downloaded attachment hash mismatch.');
        }
        await store.putBytes(bytes);
        final hasThumb = kind == 'image'
            ? await _makeThumbnail(store, hash, bytes)
            : false;
        await _recordBlobPresent(hash, bytes.length, hasThumb: hasThumb);
        return true;
      } on Object catch (_) {
        if (attempt == 1) {
          await _recordBlobFailure(hash);
          return false;
        }
        await Future<void>.delayed(Duration(seconds: attempt + 1));
      } finally {
        client?.close(force: true);
      }
    }
    return false;
  }

  Future<bool> _makeThumbnail(
    AttachmentStore store,
    String hash,
    Uint8List bytes,
  ) async {
    try {
      final processed = await processImageBytes(bytes, keepOriginal: true);
      if (processed.isSuccess && processed.thumbnail != null) {
        await store.putThumb(hash, processed.thumbnail!);
        return true;
      }
    } on Object catch (_) {
      // A missing thumbnail still leaves the full image usable.
    }
    return false;
  }

  Future<void> _recordBlobPresent(
    String hash,
    int size, {
    required bool hasThumb,
  }) async {
    await _db
        .into(_db.attachmentBlobs)
        .insertOnConflictUpdate(
          AttachmentBlobsCompanion.insert(
            sha256: hash,
            sizeBytes: size,
            state: const Value('present'),
            hasThumb: Value(hasThumb),
            lastAccessedAt: Value(AppClock.now()),
            orphanedAt: const Value(null),
            failCount: const Value(0),
          ),
        );
  }

  Future<void> _recordBlobFailure(String hash) async {
    await _db.customStatement(
      'INSERT INTO attachment_blobs '
      '(sha256, size_bytes, state, has_thumb, pinned, fail_count) '
      "VALUES (?, 0, 'failed', 0, 0, 1) "
      'ON CONFLICT(sha256) DO UPDATE SET '
      "fail_count = fail_count + 1, "
      "state = CASE WHEN fail_count + 1 >= 3 THEN 'failed' ELSE 'missing' END",
      [hash],
    );
  }

  Future<int> _evictCache(
    Uri host,
    AttachmentStore store,
    Set<String> remoteCandidates,
    Set<String> failedUploads,
  ) async {
    if (remoteCandidates.isEmpty) return 0;
    var repairs = 0;
    var total = await store.totalBlobBytes();
    if (total <= AttachmentRules.phoneCacheCapBytes) return 0;
    const eligible =
        "pinned=0 AND state='present' AND orphaned_at IS NULL "
        "AND EXISTS (SELECT 1 FROM attachments a WHERE a.sha256=attachment_blobs.sha256)";
    final rows = await _db
        .customSelect(
          'SELECT sha256 FROM attachment_blobs '
          'WHERE $eligible ORDER BY '
          'COALESCE(last_accessed_at, 0) ASC',
        )
        .get();
    for (final row in rows) {
      if (total <= AttachmentRules.phoneCacheCapBytes) break;
      final hash = row.read<String>('sha256');
      if (!remoteCandidates.contains(hash)) continue;
      final proof = await _request(
        'POST',
        host.resolve('/api/v1/blobs/missing'),
        body: {
          'hashes': [hash],
          'verifyForEviction': true,
        },
      );
      final missing = proof['missing'];
      if (missing is List && missing.contains(hash)) {
        // Repair the desktop, retaining this copy through the next exchange.
        if (await _tryUpload(host, store, hash, LanSyncServer.maxBlobBytes)) {
          repairs++;
        } else {
          failedUploads.add(hash);
        }
        continue;
      }
      // Older hosts and unlinked uploads cannot authorize eviction.
      if (proof['verifiedForEviction'] != hash ||
          missing is! List ||
          missing.isNotEmpty) {
        continue;
      }
      await _db.transaction(() async {
        final changed = await _db.customUpdate(
          "UPDATE attachment_blobs SET state='missing',has_thumb=0,fail_count=0, "
          "last_accessed_at=COALESCE(last_accessed_at,0) WHERE sha256=? AND $eligible",
          variables: [Variable.withString(hash)],
          updates: {_db.attachmentBlobs},
        );
        if (changed == 0) return;
        final length = await store.blobLength(hash);
        await store.deleteBlob(hash);
        if (await store.hasBlob(hash)) {
          throw const FileSystemException(
            'Could not evict the cached attachment.',
          );
        }
        total -= length ?? 0;
      });
    }
    return repairs;
  }

  Future<Map<String, dynamic>> _request(
    String method,
    Uri uri, {
    Map<String, dynamic>? body,
    bool authenticated = true,
    String? pin,
    String? feature,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final pinned = pin ?? prefs.getString(_pinKey);
    if (pinned == null) throw StateError(_needsRepairMessage);
    final client = pinnedSyncHttpClient(pinned);
    try {
      final request = await client
          .openUrl(method, uri)
          .timeout(const Duration(seconds: 12));
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      if (feature != null) {
        request.headers.set(LanSyncServer.featuresHeader, feature);
      }
      if (body != null) request.headers.contentType = ContentType.json;
      if (authenticated) {
        final token = await _tokenStore.read();
        if (token == null || token.isEmpty) {
          throw StateError('Phone is not paired.');
        }
        request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
        // The snapshot is how a mismatch is repaired, so it never sends one.
        if (!uri.path.endsWith('/snapshot')) {
          final epoch = prefs.getString(_epochKey);
          if (epoch != null) request.headers.set(_epochHeader, epoch);
        }
      }
      if (body != null) request.write(jsonEncode(body));
      final response = await request.close().timeout(
        const Duration(seconds: 20),
      );
      final text = await utf8.decoder
          .bind(response.timeout(const Duration(seconds: 20)))
          .join()
          .timeout(const Duration(minutes: 2));
      final decoded = text.isEmpty ? <String, dynamic>{} : jsonDecode(text);
      if (response.statusCode == HttpStatus.conflict &&
          decoded is Map &&
          const {
            'epoch_mismatch',
            'cursor_ahead',
            'resync_required',
          }.contains(decoded['error'])) {
        throw SyncResyncRequired('${decoded['error']}');
      }
      if (response.statusCode == HttpStatus.unauthorized && authenticated) {
        _authorizationRequired = true;
        throw const _SyncAuthorizationRequired();
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        final message = decoded is Map
            ? decoded['error'] ?? decoded['details']
            : null;
        throw HttpException(
          'Locus sync HTTP ${response.statusCode}${message == null ? '' : ': $message'}',
          uri: uri,
        );
      }
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Invalid JSON response from desktop.');
      }
      await _recordServerTime(decoded);
      return decoded;
    } on TlsException {
      // The pinned certificate was not presented. Nothing was sent.
      throw const SyncCertificateMismatch();
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _recordServerTime(Map<String, dynamic> response) async {
    final server = response['serverTimeMs'];
    if (server is! int) return;
    final sample = server - AppClock.now().millisecondsSinceEpoch;
    _skewSamples.add(sample);
    if (_skewSamples.length > 5) _skewSamples.removeAt(0);
    final sorted = [..._skewSamples]..sort();
    final median = sorted[sorted.length ~/ 2];
    // A pinned desktop is trusted, but do not let a bad sample shift local
    // edits by an implausible amount.
    final bounded = median.clamp(-3600000, 3600000);
    await _db.setSetting(AppDatabase.syncClockSkewMsSettingKey, '$bounded');
  }

  Uri _normalizeHost(String input) {
    var value = input.trim();
    if (value.isEmpty) {
      throw const FormatException('Enter the desktop IP address.');
    }
    if (!value.contains('://')) value = 'https://$value';
    final uri = Uri.tryParse(value);
    if (uri == null ||
        uri.host.isEmpty ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      throw const FormatException(
        'Enter a valid desktop address, e.g. 192.168.1.20:43821.',
      );
    }
    final port = uri.hasPort ? uri.port : 43821;
    if (port < 1 ||
        port > 65535 ||
        uri.userInfo.isNotEmpty ||
        uri.query.isNotEmpty ||
        uri.fragment.isNotEmpty) {
      throw const FormatException('Enter a desktop address with a valid port.');
    }
    // Always HTTPS: an http:// address from older instructions is upgraded.
    return Uri(scheme: 'https', host: uri.host, port: port);
  }
}
