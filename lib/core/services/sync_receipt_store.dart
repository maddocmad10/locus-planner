import 'dart:convert';

import 'package:drift/drift.dart';

import '../db/app_database.dart';
import '../utils/app_clock.dart';

class SyncPeerProgress {
  const SyncPeerProgress({
    required this.peerId,
    required this.epoch,
    required this.direction,
    required this.cursor,
    required this.lastAttempt,
    required this.lastExchange,
    required this.lastClean,
    required this.errorCode,
  });

  final String peerId;
  final String epoch;
  final String direction;
  final int cursor;
  final DateTime? lastAttempt;
  final DateTime? lastExchange;
  final DateTime? lastClean;
  final String? errorCode;
}

/// Whole-exchange result. Directional cursors stay in `sync_peer_progress`;
/// this summary is the one source for Today/Sync/completion status.
class SyncExchangeSummary {
  const SyncExchangeSummary({
    required this.peerId,
    required this.epoch,
    required this.outcome,
    required this.continuationCursor,
    required this.requested,
    required this.accounted,
    required this.lastAttempt,
    required this.lastClean,
    required this.errorCode,
  });

  final String peerId;
  final String epoch;

  /// `clean`, `partial`, `attention` or `failed`.
  final String outcome;
  final int? continuationCursor;
  final int requested;
  final int accounted;
  final DateTime? lastAttempt;
  final DateTime? lastClean;
  final String? errorCode;

  bool get isClean => outcome == SyncExchangeOutcome.clean;
  bool get isPartial => outcome == SyncExchangeOutcome.partial;
}

abstract final class SyncExchangeOutcome {
  static const clean = 'clean';
  static const partial = 'partial';
  static const attention = 'attention';
  static const failed = 'failed';
}

class SyncRejectedRecord {
  const SyncRejectedRecord({
    required this.peerId,
    required this.epoch,
    required this.direction,
    required this.changeId,
    required this.entityType,
    required this.entityId,
    required this.operation,
    required this.reasonCode,
    required this.attempts,
    required this.firstSeen,
    required this.lastSeen,
    required this.resolved,
  });

  final String peerId;
  final String epoch;
  final String direction;
  final String changeId;
  final String entityType;
  final String entityId;
  final String operation;
  final String reasonCode;
  final int attempts;
  final DateTime firstSeen;
  final DateTime lastSeen;
  final bool resolved;
}

/// One repair row whose eligibility was advanced before any network I/O.
///
/// The lease is represented by `next_attempt_ms`, so it expires durably: a
/// process killed between [SyncReceiptStore.claimRepairs] and the reply leaves
/// the row claimed only until the lease ends. Duplicate delivery after a crash
/// is safe because the receiving side keeps change-id receipts.
class SyncRepairClaim {
  const SyncRepairClaim({
    required this.peerId,
    required this.epoch,
    required this.direction,
    required this.changeId,
    required this.entityType,
    required this.entityId,
    required this.operation,
    required this.reasonCode,
    required this.payloadJson,
    required this.attempts,
    required this.firstSeenMs,
    required this.nextAttemptMs,
  });

  final String peerId;
  final String epoch;
  final String direction;
  final String changeId;
  final String entityType;
  final String entityId;
  final String operation;
  final String reasonCode;
  final String payloadJson;
  final int attempts;
  final int firstSeenMs;

  /// Eligibility timestamp written by the claim (or the latest deferral).
  final int nextAttemptMs;

  /// Decodes the stored envelope. A corrupt payload returns null so the caller
  /// can close the capacity with an actionable reason instead of retrying it
  /// every pass forever.
  Map<String, dynamic>? decodeEnvelope() {
    try {
      final decoded = jsonDecode(payloadJson);
      if (decoded is! Map<String, dynamic>) return null;
      return {...decoded, 'changeId': changeId};
    } catch (_) {
      return null;
    }
  }
}

/// Negotiated capabilities for one exact peer and epoch.
///
/// [known] is true only when the status route supplied a feature list. A
/// receipts-bearing apply response may establish [receiptsObserved] even when
/// the status route is missing or older.
class SyncPeerCapabilities {
  const SyncPeerCapabilities({
    required this.features,
    required this.checkedAt,
    required this.known,
    required this.receiptsObserved,
  });

  const SyncPeerCapabilities.unknown()
    : features = const <String>{},
      checkedAt = null,
      known = false,
      receiptsObserved = false;

  final Set<String> features;
  final DateTime? checkedAt;

  /// Whether the status route supplied the feature list for this peer/epoch.
  final bool known;

  /// A `receipts` array was actually observed in an apply response.
  final bool receiptsObserved;

  bool supports(String feature) => known && features.contains(feature);
}

/// Labelled exchange data from an earlier pairing. Only the active peer/epoch
/// belongs in live status; everything else is history.
class SyncPeerHistoryEntry {
  const SyncPeerHistoryEntry({
    required this.peerId,
    required this.epoch,
    required this.outcome,
    required this.lastAttempt,
    required this.lastClean,
    required this.openRepairs,
  });

  final String peerId;
  final String epoch;
  final String? outcome;
  final DateTime? lastAttempt;
  final DateTime? lastClean;
  final int openRepairs;

  String get label => '$peerId · $epoch';
}

/// Reads and repairs the durable sync progress/repair records. Payloads stay
/// inside the encrypted database; callers only receive counts and reason codes.
class SyncReceiptStore {
  SyncReceiptStore(this._db);

  /// Bumped when this build can process a previously unsupported handler or
  /// capability. Repairs recorded below this value become retryable.
  static const currentCapabilityVersion = 1;

  /// How long a claimed repair is withheld from another pass. This is the
  /// crash-safe lease: dying after a claim only delays the row until expiry.
  static const defaultRepairLease = Duration(minutes: 2);

  /// Bounded retry pressure so a permanently failing row cannot crowd out
  /// normal delta sync or the rest of the repair queue.
  static const repairBaseBackoff = Duration(seconds: 30);
  static const repairMaxBackoff = Duration(hours: 1);

  /// Actionable reason for a staged envelope that cannot be decoded. The row
  /// stays visible for review/discard but is not retried every pass.
  static const malformedPayloadReason = 'malformed_payload';

  static const _statusFeaturesMarker = 'status:features-v1';
  static const _observedReceiptsFeature = 'observed:change-receipts-v1';

  /// Capped exponential backoff for the given total attempt count.
  static Duration backoffFor(int attempts) {
    final exponent = (attempts <= 1 ? 0 : attempts - 1).clamp(0, 10);
    final seconds = repairBaseBackoff.inSeconds * (1 << exponent);
    return Duration(
      seconds: seconds.clamp(
        repairBaseBackoff.inSeconds,
        repairMaxBackoff.inSeconds,
      ),
    );
  }

  final AppDatabase _db;

  Future<List<SyncPeerProgress>> progress({
    String? peerId,
    String? epoch,
  }) async {
    final rows = await _db
        .customSelect(
          'SELECT * FROM sync_peer_progress '
          '${peerId != null || epoch != null ? 'WHERE 1 = 1 ' : ''}'
          '${peerId != null ? 'AND peer_id = ? ' : ''}'
          '${epoch != null ? 'AND epoch = ? ' : ''}'
          'ORDER BY last_exchange_ms DESC',
          variables: [
            if (peerId != null) Variable.withString(peerId),
            if (epoch != null) Variable.withString(epoch),
          ],
        )
        .get();
    return [for (final row in rows) _progressFromRow(row)];
  }

  /// The newest clean exchange for an exact pairing. Passing [peerId] and
  /// [epoch] keeps a newly paired desktop from inheriting an earlier peer's
  /// clean checkpoint.
  Future<SyncExchangeSummary?> latestClean({
    String? peerId,
    String? epoch,
  }) async {
    final rows = await _db
        .customSelect(
          'SELECT * FROM sync_peer_exchange '
          "WHERE outcome = 'clean' AND last_clean_ms IS NOT NULL "
          '${peerId != null ? 'AND peer_id = ? ' : ''}'
          '${epoch != null ? 'AND epoch = ? ' : ''}'
          'ORDER BY last_clean_ms DESC LIMIT 1',
          variables: [
            if (peerId != null) Variable.withString(peerId),
            if (epoch != null) Variable.withString(epoch),
          ],
        )
        .get();
    return rows.isEmpty ? null : _exchangeFromRow(rows.first);
  }

  Future<SyncExchangeSummary?> latestExchange({
    String? peerId,
    String? epoch,
  }) async {
    final rows = await _db
        .customSelect(
          'SELECT * FROM sync_peer_exchange '
          'WHERE last_attempt_ms IS NOT NULL '
          '${peerId != null && epoch != null ? 'AND peer_id = ? AND epoch = ? ' : ''}'
          'ORDER BY COALESCE(last_attempt_ms, 0) DESC LIMIT 1',
          variables: [
            if (peerId != null && epoch != null) ...[
              Variable.withString(peerId),
              Variable.withString(epoch),
            ],
          ],
        )
        .get();
    return rows.isEmpty ? null : _exchangeFromRow(rows.first);
  }

  /// Features reported by the peer's status route for this exact pairing.
  /// A missing status route leaves [SyncPeerCapabilities.known] false rather
  /// than treating the peer as having no features.
  Future<SyncPeerCapabilities> peerCapabilities({
    required String peerId,
    required String epoch,
  }) async {
    final rows = await _db
        .customSelect(
          'SELECT features_json, features_checked_ms FROM sync_peer_exchange '
          'WHERE peer_id = ? AND epoch = ?',
          variables: [Variable.withString(peerId), Variable.withString(epoch)],
        )
        .get();
    if (rows.isEmpty) return const SyncPeerCapabilities.unknown();
    final raw = rows.first.readNullable<String>('features_json');
    final checkedMs = rows.first.readNullable<int>('features_checked_ms');
    if (raw == null) {
      return SyncPeerCapabilities(
        features: const <String>{},
        checkedAt: _date(checkedMs),
        known: false,
        receiptsObserved: false,
      );
    }
    final features = <String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        features.addAll(decoded.whereType<String>());
      }
    } catch (_) {
      // An unreadable stored list means capabilities are unknown, not empty.
      return SyncPeerCapabilities(
        features: const <String>{},
        checkedAt: _date(checkedMs),
        known: false,
        receiptsObserved: false,
      );
    }
    final known = features.contains(_statusFeaturesMarker);
    final receiptsObserved = features.contains(_observedReceiptsFeature);
    features
      ..remove(_statusFeaturesMarker)
      ..remove(_observedReceiptsFeature);
    if (receiptsObserved) features.add('change-receipts-v1');
    return SyncPeerCapabilities(
      features: features,
      checkedAt: _date(checkedMs),
      known: known,
      receiptsObserved: receiptsObserved,
    );
  }

  /// Records the status feature list for one exact peer/epoch. A previously
  /// observed receipts response is preserved across a later status refresh.
  Future<void> recordPeerFeatures({
    required String peerId,
    required String epoch,
    required Iterable<String> features,
  }) async {
    final prior = await peerCapabilities(peerId: peerId, epoch: epoch);
    final stored = <String>{
      _statusFeaturesMarker,
      ...features,
      if (prior.receiptsObserved) _observedReceiptsFeature,
    };
    await _writePeerFeatures(peerId, epoch, stored);
  }

  /// The status route is missing or unreadable. Capabilities stay unknown for
  /// this pairing; no feature is guessed from a clean exchange.
  Future<void> recordPeerFeaturesUnavailable({
    required String peerId,
    required String epoch,
  }) async {
    final prior = await peerCapabilities(peerId: peerId, epoch: epoch);
    await _db.customStatement(
      'INSERT INTO sync_peer_exchange '
      '(peer_id, epoch, features_json, features_checked_ms, updated_at) '
      'VALUES (?, ?, ?, ?, ?) '
      'ON CONFLICT(peer_id, epoch) DO UPDATE SET '
      'features_json = excluded.features_json, '
      'features_checked_ms = excluded.features_checked_ms, '
      'updated_at = excluded.updated_at',
      [
        peerId,
        epoch,
        prior.receiptsObserved ? jsonEncode([_observedReceiptsFeature]) : null,
        AppClock.now().millisecondsSinceEpoch,
        AppClock.now().millisecondsSinceEpoch,
      ],
    );
  }

  /// Receipt support is proven by an apply response that actually carried a
  /// `receipts` array, never by an exchange outcome.
  Future<void> recordObservedReceipts({
    required String peerId,
    required String epoch,
  }) async {
    final prior = await peerCapabilities(peerId: peerId, epoch: epoch);
    final stored = <String>{
      if (prior.known) _statusFeaturesMarker,
      ...prior.features,
      _observedReceiptsFeature,
    };
    await _writePeerFeatures(peerId, epoch, stored);
  }

  Future<void> _writePeerFeatures(
    String peerId,
    String epoch,
    Set<String> features,
  ) async {
    final now = AppClock.now().millisecondsSinceEpoch;
    await _db.customStatement(
      'INSERT INTO sync_peer_exchange '
      '(peer_id, epoch, features_json, features_checked_ms, updated_at) '
      'VALUES (?, ?, ?, ?, ?) '
      'ON CONFLICT(peer_id, epoch) DO UPDATE SET '
      'features_json = excluded.features_json, '
      'features_checked_ms = excluded.features_checked_ms, '
      'updated_at = excluded.updated_at',
      [peerId, epoch, jsonEncode(features.toList()..sort()), now, now],
    );
  }

  /// Labelled prior-pairing history. Live status never borrows these values;
  /// callers may show them explicitly with the peer/epoch label.
  Future<List<SyncPeerHistoryEntry>> peerHistory({
    String? excludePeerId,
    String? excludeEpoch,
  }) async {
    final rows = await _db
        .customSelect(
          'SELECT * FROM sync_peer_exchange '
          'WHERE last_attempt_ms IS NOT NULL '
          '${excludePeerId != null && excludeEpoch != null ? 'AND NOT (peer_id = ? AND epoch = ?) ' : ''}'
          'ORDER BY COALESCE(last_attempt_ms, 0) DESC',
          variables: [
            if (excludePeerId != null && excludeEpoch != null) ...[
              Variable.withString(excludePeerId),
              Variable.withString(excludeEpoch),
            ],
          ],
        )
        .get();
    final history = <SyncPeerHistoryEntry>[];
    for (final row in rows) {
      final peerId = row.read<String>('peer_id');
      final epoch = row.read<String>('epoch');
      history.add(
        SyncPeerHistoryEntry(
          peerId: peerId,
          epoch: epoch,
          outcome: row.readNullable<String>('outcome'),
          lastAttempt: _date(row.readNullable<int>('last_attempt_ms')),
          lastClean: _date(row.readNullable<int>('last_clean_ms')),
          openRepairs: await openRejectionCount(peerId: peerId, epoch: epoch),
        ),
      );
    }
    return history;
  }

  Future<int?> directionCursor({
    required String peerId,
    required String epoch,
    required String direction,
  }) async {
    final rows = await _db
        .customSelect(
          'SELECT cursor FROM sync_peer_progress '
          'WHERE peer_id = ? AND epoch = ? AND direction = ?',
          variables: [
            Variable.withString(peerId),
            Variable.withString(epoch),
            Variable.withString(direction),
          ],
        )
        .get();
    return rows.isEmpty ? null : rows.first.read<int>('cursor');
  }

  /// Persists the whole-exchange outcome. Only a clean exchange advances both
  /// directional clean timestamps; a partial or attention result leaves the
  /// previous clean checkpoint untouched.
  Future<void> recordExchangeOutcome({
    required String peerId,
    required String epoch,
    required String outcome,
    required int requested,
    required int accounted,
    int? continuationCursor,
    String? errorCode,
  }) async {
    final now = AppClock.now().millisecondsSinceEpoch;
    final clean = outcome == SyncExchangeOutcome.clean;
    await _db.transaction(() async {
      await _db.customStatement(
        'INSERT INTO sync_peer_exchange '
        '(peer_id, epoch, last_attempt_ms, last_clean_ms, '
        'last_trusted_server_ms, outcome, continuation_cursor, '
        'requested_count, accounted_count, error_code, updated_at) '
        'VALUES (?, ?, ?, ?, NULL, ?, ?, ?, ?, ?, ?) '
        'ON CONFLICT(peer_id, epoch) DO UPDATE SET '
        'last_attempt_ms = excluded.last_attempt_ms, '
        'last_clean_ms = CASE WHEN excluded.last_clean_ms IS NOT NULL '
        'THEN excluded.last_clean_ms '
        'ELSE sync_peer_exchange.last_clean_ms END, '
        'outcome = excluded.outcome, '
        'continuation_cursor = excluded.continuation_cursor, '
        'requested_count = excluded.requested_count, '
        'accounted_count = excluded.accounted_count, '
        'error_code = excluded.error_code, '
        'updated_at = excluded.updated_at',
        [
          peerId,
          epoch,
          now,
          clean ? now : null,
          outcome,
          continuationCursor,
          requested,
          accounted,
          errorCode,
          now,
        ],
      );
      if (clean) {
        await _db.customStatement(
          'UPDATE sync_peer_progress SET last_clean_ms = ? '
          'WHERE peer_id = ? AND epoch = ?',
          [now, peerId, epoch],
        );
      }
    });
  }

  /// Clears proven cursor state for a resync. The old snapshot session is
  /// retired rather than deleted so its captured evidence remains available.
  Future<void> resetPeerForResync({
    required String peerId,
    required String epoch,
    String? bootstrapReason,
    String? priorEpoch,
  }) async {
    final now = AppClock.now().millisecondsSinceEpoch;
    await _db.transaction(() async {
      await _db.customStatement(
        'UPDATE sync_peer_progress SET cursor = 0, last_clean_ms = NULL, '
        "error_code = 'resync' WHERE peer_id = ? AND epoch = ?",
        [peerId, epoch],
      );
      await _db.customStatement(
        'UPDATE sync_peer_exchange SET last_clean_ms = NULL, '
        "outcome = 'failed', error_code = 'resync', continuation_cursor = NULL "
        'WHERE peer_id = ? AND epoch = ?',
        [peerId, epoch],
      );
      await _db.customStatement(
        'UPDATE snapshot_session SET phase = ?, retired_at = ?, updated_at = ?, '
        'bootstrap_reason = COALESCE(?, bootstrap_reason), '
        'prior_epoch = COALESCE(?, prior_epoch) '
        'WHERE peer_id = ? AND epoch = ? '
        "AND phase IN ('capture', 'download', 'upload')",
        ['retired', now, now, bootstrapReason, priorEpoch, peerId, epoch],
      );
    });
  }

  Future<bool> hasPeerHistory(String peerId) async {
    final rows = await _db
        .customSelect(
          'SELECT 1 FROM snapshot_session WHERE peer_id = ? '
          'UNION ALL SELECT 1 FROM sync_peer_exchange WHERE peer_id = ? LIMIT 1',
          variables: [Variable.withString(peerId), Variable.withString(peerId)],
        )
        .get();
    return rows.isNotEmpty;
  }

  /// Retain the original envelope locally, without manufacturing a peer receipt.
  Future<void> holdForPeerUpgrade(
    String peerId,
    String epoch,
    Map<String, dynamic> change,
  ) async {
    final now = AppClock.now().millisecondsSinceEpoch;
    await _db.customStatement(
      'INSERT INTO sync_rejected_changes '
      '(peer_id, epoch, direction, change_id, entity_type, entity_id, operation, '
      'payload_json, reason_code, first_seen_ms, last_seen_ms, capability_version) '
      "VALUES (?, ?, 'push', ?, ?, ?, ?, ?, 'peer_upgrade', ?, ?, ?) "
      'ON CONFLICT(peer_id, epoch, direction, change_id) DO NOTHING',
      [
        peerId,
        epoch,
        change['changeId'],
        change['entityType'],
        change['entityId'],
        change['operation'],
        jsonEncode(change),
        now,
        now,
        currentCapabilityVersion,
      ],
    );
  }

  /// Carries proven approvals and recovery mappings into a replacement capture.
  Future<void> carryRecoveryEvidence({
    required String fromSnapshotId,
    required String toSnapshotId,
  }) async {
    await _db.transaction(() async {
      // Reuse the captured row and its dependency order. Carry approval only
      // for an entity still present in the new inventory. An intervening edit
      // already has a new immutable change ID and must retain its new bytes.
      await _db.customStatement(
        r"""
        UPDATE snapshot_item AS fresh
        SET disposition = 'approved_upload',
            change_id = CASE WHEN json_extract(fresh.payload_json, '$.payload')
                                = json_extract(old.payload_json, '$.payload')
                             THEN old.change_id ELSE fresh.change_id END,
            upload_change_id = CASE WHEN json_extract(fresh.payload_json, '$.payload')
                                = json_extract(old.payload_json, '$.payload')
                             THEN old.change_id ELSE fresh.change_id END,
            payload_json = CASE WHEN json_extract(fresh.payload_json, '$.payload')
                                = json_extract(old.payload_json, '$.payload')
                             THEN old.payload_json ELSE fresh.payload_json END,
            reviewed_revision = old.reviewed_revision,
            reviewed_counter = old.reviewed_counter,
            reviewed_writer = old.reviewed_writer,
            reviewed_digest = old.reviewed_digest
        FROM snapshot_item AS old
        WHERE fresh.snapshot_id = ? AND old.snapshot_id = ?
          AND fresh.disposition = 'pending' AND old.disposition = 'approved_upload'
          AND fresh.entity_type = old.entity_type AND fresh.entity_id = old.entity_id
          AND json_extract(fresh.payload_json, '$.operation') = 'upsert'
        """,
        [toSnapshotId, fromSnapshotId],
      );
      await _db.customStatement(
        'INSERT OR IGNORE INTO snapshot_recovery_map '
        '(snapshot_id, entity_type, original_id, recovered_id, created_at) '
        'SELECT ?, entity_type, original_id, recovered_id, created_at '
        'FROM snapshot_recovery_map WHERE snapshot_id = ?',
        [toSnapshotId, fromSnapshotId],
      );
    });
  }

  Future<int> openRejectionCount({
    String? peerId,
    String? epoch,
    String? direction,
  }) async {
    final rows = await _db
        .customSelect(
          'SELECT COUNT(*) AS count FROM sync_rejected_changes '
          'WHERE resolved_ms IS NULL'
          '${peerId != null ? ' AND peer_id = ?' : ''}'
          '${epoch != null ? ' AND epoch = ?' : ''}'
          '${direction != null ? ' AND direction = ?' : ''}',
          variables: [
            if (peerId != null) Variable.withString(peerId),
            if (epoch != null) Variable.withString(epoch),
            if (direction != null) Variable.withString(direction),
          ],
        )
        .get();
    return rows.first.read<int>('count');
  }

  Future<List<SyncRejectedRecord>> openRejections({
    int limit = 50,
    String? peerId,
    String? epoch,
    String? direction,
  }) async {
    final rows = await _db
        .customSelect(
          'SELECT * FROM sync_rejected_changes '
          'WHERE resolved_ms IS NULL '
          '${peerId != null ? 'AND peer_id = ? ' : ''}'
          '${epoch != null ? 'AND epoch = ? ' : ''}'
          '${direction != null ? 'AND direction = ? ' : ''}'
          'ORDER BY last_seen_ms DESC LIMIT ?',
          variables: [
            if (peerId != null) Variable.withString(peerId),
            if (epoch != null) Variable.withString(epoch),
            if (direction != null) Variable.withString(direction),
            Variable.withInt(limit),
          ],
        )
        .get();
    return [for (final row in rows) _rejectedFromRow(row)];
  }

  /// Exact envelopes for retry, oldest first. The payload is decoded only for
  /// the sync client; UI callers use [openRejections] and see reason codes.
  Future<List<Map<String, dynamic>>> openRepairPayloads({
    required String peerId,
    required String epoch,
    required String direction,
    int limit = 100,
  }) async {
    final rows = await _db
        .customSelect(
          'SELECT change_id, payload_json FROM sync_rejected_changes '
          'WHERE peer_id = ? AND epoch = ? AND direction = ? '
          'AND resolved_ms IS NULL ORDER BY first_seen_ms LIMIT ?',
          variables: [
            Variable.withString(peerId),
            Variable.withString(epoch),
            Variable.withString(direction),
            Variable.withInt(limit),
          ],
        )
        .get();
    final result = <Map<String, dynamic>>[];
    for (final row in rows) {
      try {
        final decoded = jsonDecode(row.read<String>('payload_json'));
        if (decoded is Map<String, dynamic>) {
          result.add({...decoded, 'changeId': row.read<String>('change_id')});
        }
      } catch (_) {
        // Leave the repair open; a corrupt envelope is never discarded.
      }
    }
    return result;
  }

  /// One scheduler for push and pull. Selects only repairs that are due for the
  /// exact peer/epoch/direction, oldest first with deterministic ties, and
  /// advances their eligibility before the caller performs network I/O.
  ///
  /// A second pass (or another isolate) sees the claimed rows only after the
  /// lease expires. The limit bounds repair work so normal delta sync still
  /// proceeds; repeatedly failing rows move behind fresh work as their
  /// `next_attempt_ms` advances.
  Future<List<SyncRepairClaim>> claimRepairs({
    required String peerId,
    required String epoch,
    required String direction,
    int limit = 100,
    Duration lease = defaultRepairLease,
  }) async {
    if (limit <= 0) return const [];
    final now = AppClock.now().millisecondsSinceEpoch;
    final leaseUntil = now + lease.inMilliseconds;
    return _db.transaction(() async {
      final rows = await _db
          .customSelect(
            'SELECT * FROM sync_rejected_changes '
            'WHERE peer_id = ? AND epoch = ? AND direction = ? '
            'AND resolved_ms IS NULL AND next_attempt_ms <= ? '
            'ORDER BY next_attempt_ms, first_seen_ms, change_id LIMIT ?',
            variables: [
              Variable.withString(peerId),
              Variable.withString(epoch),
              Variable.withString(direction),
              Variable.withInt(now),
              Variable.withInt(limit),
            ],
          )
          .get();
      if (rows.isEmpty) return const <SyncRepairClaim>[];
      for (final row in rows) {
        await _db.customStatement(
          'UPDATE sync_rejected_changes SET next_attempt_ms = ?, '
          'last_attempt_ms = ? '
          'WHERE peer_id = ? AND epoch = ? AND direction = ? '
          'AND change_id = ? AND resolved_ms IS NULL',
          [
            leaseUntil,
            now,
            peerId,
            epoch,
            direction,
            row.read<String>('change_id'),
          ],
        );
      }
      return [
        for (final row in rows)
          SyncRepairClaim(
            peerId: peerId,
            epoch: epoch,
            direction: direction,
            changeId: row.read<String>('change_id'),
            entityType: row.read<String>('entity_type'),
            entityId: row.read<String>('entity_id'),
            operation: row.read<String>('operation'),
            reasonCode: row.read<String>('reason_code'),
            payloadJson: row.read<String>('payload_json'),
            attempts: row.read<int>('attempts'),
            firstSeenMs: row.read<int>('first_seen_ms'),
            nextAttemptMs: leaseUntil,
          ),
      ];
    });
  }

  /// Closes exactly one claimed repair after a confirmed successful outcome.
  Future<void> resolveRepair(
    SyncRepairClaim claim, {
    String resolutionKind = 'applied',
  }) async {
    final now = AppClock.now().millisecondsSinceEpoch;
    await _db.customStatement(
      'UPDATE sync_rejected_changes SET resolved_ms = ?, '
      'resolution_kind = ?, last_attempt_ms = ? '
      'WHERE peer_id = ? AND epoch = ? AND direction = ? AND change_id = ? '
      'AND resolved_ms IS NULL',
      [
        now,
        resolutionKind,
        now,
        claim.peerId,
        claim.epoch,
        claim.direction,
        claim.changeId,
      ],
    );
  }

  /// Keeps a claimed repair open with a bounded next-attempt time.
  ///
  /// [incrementAttempts] must be false when the applier already counted the
  /// rejection (pull repairs), so a failure is counted exactly once.
  Future<void> deferRepair(
    SyncRepairClaim claim, {
    required String reasonCode,
    bool incrementAttempts = true,
    Duration? retryAfter,
    bool capabilityGated = false,
    String? replacementChangeId,
  }) async {
    final now = AppClock.now().millisecondsSinceEpoch;
    final nextAttempts = claim.attempts + (incrementAttempts ? 1 : 0);
    final delay = retryAfter ?? backoffFor(nextAttempts);
    await _db.customStatement(
      'UPDATE sync_rejected_changes SET attempts = attempts + ?, '
      'next_attempt_ms = ?, last_seen_ms = ?, last_attempt_ms = ?, '
      'reason_code = ?, '
      'capability_version = CASE WHEN ? = 1 THEN ? '
      'ELSE capability_version END, '
      'replacement_change_id = COALESCE(?, replacement_change_id) '
      'WHERE peer_id = ? AND epoch = ? AND direction = ? AND change_id = ? '
      'AND resolved_ms IS NULL',
      [
        incrementAttempts ? 1 : 0,
        now + delay.inMilliseconds,
        now,
        now,
        reasonCode,
        capabilityGated ? 1 : 0,
        capabilityGated ? currentCapabilityVersion : null,
        replacementChangeId,
        claim.peerId,
        claim.epoch,
        claim.direction,
        claim.changeId,
      ],
    );
  }

  /// A corrupt envelope can never succeed by replay. Give it an actionable
  /// reason and advance its eligibility so it stops claiming repair capacity.
  Future<void> markRepairMalformed(SyncRepairClaim claim) => deferRepair(
    claim,
    reasonCode: malformedPayloadReason,
    retryAfter: backoffFor(claim.attempts + 1),
  );

  /// Makes open repairs due again for the same pairing. Used after dependency
  /// arrival, an explicit user retry, or a capability re-evaluation. Passing
  /// [reasonCode] limits the requeue to rows blocked by that dependency.
  Future<int> requeueRepairs({
    required String peerId,
    required String epoch,
    String? direction,
    String? reasonCode,
    Duration delay = Duration.zero,
  }) async {
    final next = AppClock.now().add(delay).millisecondsSinceEpoch;
    final updated = await _db.customUpdate(
      'UPDATE sync_rejected_changes SET next_attempt_ms = ? '
      'WHERE peer_id = ? AND epoch = ? AND resolved_ms IS NULL '
      '${direction != null ? 'AND direction = ? ' : ''}'
      '${reasonCode != null ? 'AND reason_code = ? ' : ''}',
      variables: [
        Variable.withInt(next),
        Variable.withString(peerId),
        Variable.withString(epoch),
        if (direction != null) Variable.withString(direction),
        if (reasonCode != null) Variable.withString(reasonCode),
      ],
    );
    return updated;
  }

  /// Re-evaluate repairs recorded as unsupported once the peer advertises a
  /// newer capability set (or this build gains support).
  Future<int> requeueRepairsForCapabilityChange({
    String? peerId,
    String? epoch,
  }) async {
    final updated = await _db.customUpdate(
      'UPDATE sync_rejected_changes SET next_attempt_ms = 0 '
      'WHERE resolved_ms IS NULL AND capability_version IS NOT NULL '
      '${peerId != null ? 'AND peer_id = ? ' : ''}'
      '${epoch != null ? 'AND epoch = ? ' : ''}',
      variables: [
        if (peerId != null) Variable.withString(peerId),
        if (epoch != null) Variable.withString(epoch),
      ],
    );
    return updated;
  }

  Future<void> discard({
    required String peerId,
    required String epoch,
    required String direction,
    required String changeId,
  }) async {
    await _db.customStatement(
      'UPDATE sync_rejected_changes SET resolved_ms = ?, '
      "resolution_kind = 'discarded', last_attempt_ms = ? "
      'WHERE peer_id = ? AND epoch = ? AND direction = ? AND change_id = ?',
      [
        AppClock.now().millisecondsSinceEpoch,
        AppClock.now().millisecondsSinceEpoch,
        peerId,
        epoch,
        direction,
        changeId,
      ],
    );
  }

  /// Creates a resumable bootstrap capture. The caller keeps the same id until
  /// every captured row has a durable client-side disposition.
  Future<void> createSnapshotSession({
    required String snapshotId,
    required String peerId,
    required String epoch,
    int? trustedBaselineServerMs,
    int committedItemCount = 0,
    bool captureComplete = false,
    String phase = 'capture',
    String? peerName,
    String? bootstrapReason,
    String? priorEpoch,
  }) async {
    final now = AppClock.now().millisecondsSinceEpoch;
    await _db.customStatement(
      'INSERT OR IGNORE INTO snapshot_session '
      '(snapshot_id, peer_id, epoch, phase, remote_cursor, resume_token, '
      'trusted_baseline_server_ms, committed_item_count, capture_complete, '
      'peer_name, bootstrap_reason, prior_epoch, created_at, updated_at) '
      'VALUES (?, ?, ?, ?, NULL, NULL, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        snapshotId,
        peerId,
        epoch,
        phase,
        trustedBaselineServerMs,
        committedItemCount,
        captureComplete ? 1 : 0,
        peerName,
        bootstrapReason,
        priorEpoch,
        now,
        now,
      ],
    );
  }

  /// Captures the local inventory, session and every immutable envelope in one
  /// transaction. A crash before commit leaves no partial capture; a committed
  /// empty inventory is valid.
  Future<void> captureSnapshot({
    required String snapshotId,
    required String peerId,
    required String epoch,
    required Future<List<({String changeId, int ordinal, String payloadJson})>>
    Function()
    readInventory,
    int? trustedBaselineServerMs,
    String? peerName,
    String? bootstrapReason,
    String? priorEpoch,
  }) async {
    final now = AppClock.now().millisecondsSinceEpoch;
    await _db.transaction(() async {
      final items = await readInventory();
      await _db.customStatement(
        'INSERT OR IGNORE INTO snapshot_session '
        '(snapshot_id, peer_id, epoch, phase, remote_cursor, resume_token, '
        'trusted_baseline_server_ms, committed_item_count, capture_complete, '
        'peer_name, bootstrap_reason, prior_epoch, created_at, updated_at) '
        "VALUES (?, ?, ?, 'download', NULL, NULL, ?, ?, 1, ?, ?, ?, ?, ?)",
        [
          snapshotId,
          peerId,
          epoch,
          trustedBaselineServerMs,
          items.length,
          peerName,
          bootstrapReason,
          priorEpoch,
          now,
          now,
        ],
      );
      for (final item in items) {
        final (entityType, entityId) = _identityFromPayload(item.payloadJson);
        await _db.customStatement(
          'INSERT OR IGNORE INTO snapshot_item '
          '(snapshot_id, change_id, ordinal, payload_json, disposition, '
          'updated_at, entity_type, entity_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [
            snapshotId,
            item.changeId,
            item.ordinal,
            item.payloadJson,
            'pending',
            now,
            entityType,
            entityId,
          ],
        );
      }
    });
  }

  (String, String) _identityFromPayload(String payloadJson) {
    try {
      final decoded = jsonDecode(payloadJson);
      if (decoded is Map) {
        final type = decoded['entityType'];
        final id = decoded['entityId'];
        if (type is String && id is String) return (type, id);
      }
    } catch (_) {
      // Leave empty; review cannot safely act on an unreadable item.
    }
    return ('', '');
  }

  Future<Map<String, Object?>?> latestSnapshotSession({
    required String peerId,
    required String epoch,
  }) async {
    final rows = await _db
        .customSelect(
          'SELECT * FROM snapshot_session '
          'WHERE peer_id = ? AND epoch = ? '
          "AND phase IN ('capture', 'download', 'upload') "
          'ORDER BY created_at DESC LIMIT 1',
          variables: [Variable.withString(peerId), Variable.withString(epoch)],
        )
        .get();
    return rows.isEmpty ? null : Map<String, Object?>.from(rows.first.data);
  }

  Future<void> retireSnapshotSessions({
    required String peerId,
    required String epoch,
    String reason = 'retired',
  }) async {
    final now = AppClock.now().millisecondsSinceEpoch;
    await _db.customStatement(
      'UPDATE snapshot_session SET phase = ?, retired_at = ?, updated_at = ?, '
      'bootstrap_reason = COALESCE(?, bootstrap_reason) '
      'WHERE peer_id = ? AND epoch = ? '
      "AND phase IN ('capture', 'download', 'upload')",
      ['retired', now, now, reason, peerId, epoch],
    );
  }

  /// Marks a recovered item approved for upload. The old staged change is
  /// removed and replaced by an immutable envelope under a fresh change id.
  Future<void> approveSnapshotUpload({
    required String snapshotId,
    required String changeId,
    required String uploadChangeId,
    required String payloadJson,
    required int? reviewedRevision,
    required String? reviewedDigest,
    required String entityType,
    required String entityId,
  }) async {
    final now = AppClock.now().millisecondsSinceEpoch;
    await _db.transaction(() async {
      await _db.customStatement(
        'DELETE FROM snapshot_item WHERE snapshot_id = ? AND change_id = ?',
        [snapshotId, changeId],
      );
      await _db.customStatement(
        'INSERT INTO snapshot_item '
        '(snapshot_id, change_id, ordinal, payload_json, disposition, reason, '
        'updated_at, entity_type, entity_id, reviewed_revision, '
        'reviewed_digest, upload_change_id) '
        'VALUES (?, ?, (SELECT COALESCE(MAX(ordinal), 0) + 1 FROM snapshot_item '
        'WHERE snapshot_id = ?), ?, ?, NULL, ?, ?, ?, ?, ?, ?)',
        [
          snapshotId,
          uploadChangeId,
          snapshotId,
          payloadJson,
          'approved_upload',
          now,
          entityType,
          entityId,
          reviewedRevision,
          reviewedDigest,
          uploadChangeId,
        ],
      );
    });
  }

  Future<void> recordRecoveryMapping({
    required String snapshotId,
    required String entityType,
    required String originalId,
    required String recoveredId,
  }) async {
    await _db.customStatement(
      'INSERT OR IGNORE INTO snapshot_recovery_map '
      '(snapshot_id, entity_type, original_id, recovered_id, created_at) '
      'VALUES (?, ?, ?, ?, ?)',
      [
        snapshotId,
        entityType,
        originalId,
        recoveredId,
        AppClock.now().millisecondsSinceEpoch,
      ],
    );
  }

  Future<String?> recoveredIdFor({
    required String snapshotId,
    required String entityType,
    required String originalId,
  }) async {
    final rows = await _db
        .customSelect(
          'SELECT recovered_id FROM snapshot_recovery_map '
          'WHERE snapshot_id = ? AND entity_type = ? AND original_id = ?',
          variables: [
            Variable.withString(snapshotId),
            Variable.withString(entityType),
            Variable.withString(originalId),
          ],
        )
        .get();
    return rows.isEmpty ? null : rows.first.read<String>('recovered_id');
  }

  Future<void> saveSnapshotItems(
    String snapshotId,
    List<({String changeId, int ordinal, String payloadJson})> items,
  ) async {
    final now = AppClock.now().millisecondsSinceEpoch;
    for (final item in items) {
      var entityType = '';
      var entityId = '';
      try {
        final decoded = jsonDecode(item.payloadJson);
        if (decoded is Map) {
          if (decoded['entityType'] is String) {
            entityType = decoded['entityType'] as String;
          }
          if (decoded['entityId'] is String) {
            entityId = decoded['entityId'] as String;
          }
        }
      } catch (_) {
        // Leave empty; review cannot safely act on an unreadable item.
      }
      await _db.customStatement(
        'INSERT OR IGNORE INTO snapshot_item '
        '(snapshot_id, change_id, ordinal, payload_json, disposition, '
        'updated_at, entity_type, entity_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
        [
          snapshotId,
          item.changeId,
          item.ordinal,
          item.payloadJson,
          'pending',
          now,
          entityType,
          entityId,
        ],
      );
    }
  }

  Future<List<Map<String, Object?>>> snapshotItems(String snapshotId) async {
    final rows = await _db
        .customSelect(
          'SELECT * FROM snapshot_item WHERE snapshot_id = ? '
          'ORDER BY ordinal',
          variables: [Variable.withString(snapshotId)],
        )
        .get();
    return [for (final row in rows) Map<String, Object?>.from(row.data)];
  }

  /// Remembers that a captured row also exists in the desktop snapshot. The
  /// flag is durable so a capture resumed after a restart still knows which
  /// rows came from earlier desktop pages.
  Future<void> markSnapshotItemsOnDesktop(
    String snapshotId,
    Iterable<String> entityKeys,
  ) async {
    if (entityKeys.isEmpty) return;
    await _db.transaction(() async {
      for (final key in entityKeys) {
        final separator = key.indexOf(':');
        if (separator <= 0 || separator == key.length - 1) continue;
        await _db.customStatement(
          'UPDATE snapshot_item SET desktop_present = 1 '
          'WHERE snapshot_id = ? AND entity_type = ? AND entity_id = ?',
          [
            snapshotId,
            key.substring(0, separator),
            key.substring(separator + 1),
          ],
        );
      }
    });
  }

  Future<void> markSnapshotItem({
    required String snapshotId,
    required String changeId,
    required String disposition,
    String? reason,
    int? reviewedRevision,
    int? reviewedCounter,
    String? reviewedWriter,
    String? reviewedDigest,
  }) async {
    await _db.customStatement(
      'UPDATE snapshot_item SET disposition = ?, reason = ?, updated_at = ?, '
      'reviewed_revision = COALESCE(?, reviewed_revision), '
      'reviewed_counter = COALESCE(?, reviewed_counter), '
      'reviewed_writer = COALESCE(?, reviewed_writer), '
      'reviewed_digest = COALESCE(?, reviewed_digest) '
      'WHERE snapshot_id = ? AND change_id = ?',
      [
        disposition,
        reason,
        AppClock.now().millisecondsSinceEpoch,
        reviewedRevision,
        reviewedCounter,
        reviewedWriter,
        reviewedDigest,
        snapshotId,
        changeId,
      ],
    );
  }

  Future<void> updateSnapshotSession({
    required String snapshotId,
    String? phase,
    int? remoteCursor,
    String? resumeToken,
  }) async {
    await _db.customStatement(
      'UPDATE snapshot_session SET phase = COALESCE(?, phase), '
      'remote_cursor = COALESCE(?, remote_cursor), '
      'resume_token = COALESCE(?, resume_token), updated_at = ? '
      'WHERE snapshot_id = ?',
      [
        phase,
        remoteCursor,
        resumeToken,
        AppClock.now().millisecondsSinceEpoch,
        snapshotId,
      ],
    );
  }

  Future<void> completeSnapshotSession(String snapshotId) async {
    await _db.transaction(() async {
      await _db.customStatement(
        'UPDATE snapshot_session SET phase = ?, updated_at = ? '
        'WHERE snapshot_id = ?',
        ['complete', AppClock.now().millisecondsSinceEpoch, snapshotId],
      );
      await _db.customStatement(
        'DELETE FROM snapshot_item WHERE snapshot_id = ? '
        "AND COALESCE(reason,'') NOT IN ('recovered_as_new','kept_desktop_deletion')",
        [snapshotId],
      );
    });
  }

  Future<void> noteExchange({
    required String peerId,
    required String epoch,
    required String direction,
    required int? cursor,
    bool clean = false,
    String? errorCode,
  }) async {
    final now = AppClock.now().millisecondsSinceEpoch;
    await _db.customStatement(
      'INSERT INTO sync_peer_progress '
      '(peer_id, epoch, direction, cursor, last_attempt_ms, '
      'last_exchange_ms, last_clean_ms, error_code) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(peer_id, epoch, direction) DO UPDATE SET '
      'cursor = excluded.cursor, '
      'last_attempt_ms = excluded.last_attempt_ms, '
      'last_exchange_ms = excluded.last_exchange_ms, '
      'error_code = excluded.error_code',
      [peerId, epoch, direction, cursor ?? 0, now, now, null, errorCode],
    );
  }

  /// Records the server's own clock for the last trusted checkpoint.
  Future<void> noteTrustedServerTime({
    required String peerId,
    required String epoch,
    required int serverTimeMs,
  }) async {
    await _db.customStatement(
      'INSERT INTO sync_peer_exchange '
      '(peer_id, epoch, last_attempt_ms, last_trusted_server_ms) '
      'VALUES (?, ?, ?, ?) '
      'ON CONFLICT(peer_id, epoch) DO UPDATE SET '
      'last_trusted_server_ms = MAX('
      'COALESCE(sync_peer_exchange.last_trusted_server_ms, 0), '
      'excluded.last_trusted_server_ms)',
      [peerId, epoch, AppClock.now().millisecondsSinceEpoch, serverTimeMs],
    );
  }

  /// Migrates the pre-25 preference cursors into SQLite. Provenance that is
  /// missing stays unknown: no clean sync time is guessed.
  Future<void> recoverLegacyCursors({
    required String peerId,
    required String epoch,
    required int pushCursor,
    required int pullCursor,
  }) async {
    for (final entry in {'push': pushCursor, 'pull': pullCursor}.entries) {
      await _db.customStatement(
        'INSERT OR IGNORE INTO sync_peer_progress '
        '(peer_id, epoch, direction, cursor, last_attempt_ms, '
        'last_exchange_ms, last_clean_ms, error_code) '
        'VALUES (?, ?, ?, ?, NULL, NULL, NULL, NULL)',
        [peerId, epoch, entry.key, entry.value],
      );
    }
  }

  static SyncExchangeSummary _exchangeFromRow(dynamic row) =>
      SyncExchangeSummary(
        peerId: row.read<String>('peer_id'),
        epoch: row.read<String>('epoch'),
        outcome:
            row.readNullable<String>('outcome') ??
            SyncExchangeOutcome.attention,
        continuationCursor: row.readNullable<int>('continuation_cursor'),
        requested: row.readNullable<int>('requested_count') ?? 0,
        accounted: row.readNullable<int>('accounted_count') ?? 0,
        lastAttempt: _date(row.readNullable<int>('last_attempt_ms')),
        lastClean: _date(row.readNullable<int>('last_clean_ms')),
        errorCode: row.readNullable<String>('error_code'),
      );

  static SyncPeerProgress _progressFromRow(dynamic row) => SyncPeerProgress(
    peerId: row.read<String>('peer_id'),
    epoch: row.read<String>('epoch'),
    direction: row.read<String>('direction'),
    cursor: row.read<int>('cursor'),
    lastAttempt: _date(row.readNullable<int>('last_attempt_ms')),
    lastExchange: _date(row.readNullable<int>('last_exchange_ms')),
    lastClean: _date(row.readNullable<int>('last_clean_ms')),
    errorCode: row.readNullable<String>('error_code'),
  );

  static SyncRejectedRecord _rejectedFromRow(dynamic row) => SyncRejectedRecord(
    peerId: row.read<String>('peer_id'),
    epoch: row.read<String>('epoch'),
    direction: row.read<String>('direction'),
    changeId: row.read<String>('change_id'),
    entityType: row.read<String>('entity_type'),
    entityId: row.read<String>('entity_id'),
    operation: row.read<String>('operation'),
    reasonCode: row.read<String>('reason_code'),
    attempts: row.read<int>('attempts'),
    firstSeen: _date(row.read<int>('first_seen_ms'))!,
    lastSeen: _date(row.read<int>('last_seen_ms'))!,
    resolved: row.readNullable<int>('resolved_ms') != null,
  );

  static DateTime? _date(int? ms) =>
      ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);
}
