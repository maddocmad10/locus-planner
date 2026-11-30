import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/providers/database_provider.dart';
import '../../../core/services/lan_sync_server.dart';
import '../../../core/services/sync_receipt_store.dart';
import '../../../core/services/snapshot_reconciliation_service.dart';
import '../data/mobile_sync_client.dart';

class MobileSyncStatusSnapshot {
  const MobileSyncStatusSnapshot({
    required this.paired,
    required this.host,
    required this.pendingEdits,
    required this.attention,
    required this.lastClean,
    required this.lastAttempt,
    required this.errorCode,
    required this.exchangeOutcome,
    required this.continuationCursor,
    required this.needsRepair,
    required this.peerUpdateNeeded,
    required this.reconciliation,
    this.peerId,
    this.epoch,
    this.features = const <String>{},
    this.capabilitiesKnown = false,
    this.receiptsSupported = false,
    this.receiptsUnsupported = false,
    this.completionSlotsSupported,
    this.featuresCheckedAt,
    this.recurrenceSpecMissing = false,
    this.previousPeers = const [],
  });

  final bool paired;
  final String? host;

  /// Unsent outbox rows belonging to this phone, not to a prior pairing.
  final int pendingEdits;
  final int attention;
  final DateTime? lastClean;
  final DateTime? lastAttempt;
  final String? errorCode;
  final String? exchangeOutcome;
  final int? continuationCursor;
  final bool needsRepair;

  /// Receipt support is not confirmed by this peer. Kept for callers that used
  /// the older single warning; [receiptsUnsupported] is the precise flag.
  final bool peerUpdateNeeded;

  /// Open snapshot review decisions for the current peer/epoch only.
  final int reconciliation;

  /// The authenticated pairing these live values belong to.
  final String? peerId;
  final String? epoch;
  final Set<String> features;

  /// False when the peer has no readable status route; missing features are
  /// not guessed in that case.
  final bool capabilitiesKnown;

  /// A receipts-bearing apply response was actually observed.
  final bool receiptsSupported;

  /// The peer's status route is known and does not advertise receipts (and no
  /// receipts-bearing response was seen).
  final bool receiptsUnsupported;

  /// Null when capabilities are unknown.
  final bool? completionSlotsSupported;
  final DateTime? featuresCheckedAt;

  /// Rich recurrence work is held locally until the peer advertises support.
  final bool recurrenceSpecMissing;

  /// Earlier pairings, labelled with their peer and epoch. Live status never
  /// borrows these values.
  final List<SyncPeerHistoryEntry> previousPeers;

  bool get isPartial =>
      paired && exchangeOutcome == SyncExchangeOutcome.partial;

  bool get needsAttention =>
      paired &&
      (attention > 0 ||
          reconciliation > 0 ||
          exchangeOutcome == SyncExchangeOutcome.attention ||
          exchangeOutcome == SyncExchangeOutcome.failed);

  bool get completionSlotsMissing => completionSlotsSupported == false;

  bool get hasPriorPeerHistory => previousPeers.isNotEmpty;

  String get pendingWorkLabel => pendingEdits == 1
      ? '1 edit on this device'
      : '$pendingEdits edits on this device';
}

/// Reads durable sync state for Today and Sync. Counts only; rejected payloads
/// stay inside the encrypted database.
///
/// The authenticated pairing is resolved once. Every live query is scoped to
/// that peer and epoch, so a newly paired desktop cannot inherit an earlier
/// peer's clean checkpoint, repairs or review decisions.
final mobileSyncStatusProvider =
    FutureProvider.autoDispose<MobileSyncStatusSnapshot>((ref) async {
      final db = ref.watch(databaseProvider);
      final status = await ref.watch(mobileSyncClientProvider).status();
      final rows = await db
          .customSelect('SELECT COUNT(*) AS count FROM sync_outbox')
          .get();
      final receipts = SyncReceiptStore(db);
      final peerId = status.paired ? status.peerId : null;
      final epoch = status.paired ? status.epoch : null;
      final scoped = peerId != null && epoch != null && epoch.isNotEmpty;
      final progress = scoped
          ? await receipts.progress(peerId: peerId, epoch: epoch)
          : const <SyncPeerProgress>[];
      final exchange = scoped
          ? await receipts.latestExchange(peerId: peerId, epoch: epoch)
          : null;
      final clean = scoped
          ? await receipts.latestClean(peerId: peerId, epoch: epoch)
          : null;
      final capabilities = scoped
          ? await receipts.peerCapabilities(peerId: peerId, epoch: epoch)
          : const SyncPeerCapabilities.unknown();
      final history = await receipts.peerHistory(
        excludePeerId: scoped ? peerId : null,
        excludeEpoch: scoped ? epoch : null,
      );
      final attention = scoped
          ? await receipts.openRejectionCount(peerId: peerId, epoch: epoch)
          : 0;
      final reconciliation = scoped
          ? await SnapshotReconciliationService(
              db,
            ).reviewCount(peerId: peerId, epoch: epoch)
          : 0;
      final receiptsUnsupported =
          capabilities.known &&
          !capabilities.receiptsObserved &&
          !capabilities.features.contains(LanSyncServer.featureReceipts);
      return MobileSyncStatusSnapshot(
        paired: status.paired,
        host: status.host,
        peerId: peerId,
        epoch: epoch,
        pendingEdits: rows.first.read<int>('count'),
        attention: attention,
        lastClean: clean?.lastClean,
        lastAttempt:
            exchange?.lastAttempt ??
            (progress.isEmpty ? null : progress.first.lastExchange),
        errorCode:
            exchange?.errorCode ??
            (progress.isEmpty ? null : progress.first.errorCode),
        exchangeOutcome: exchange?.outcome,
        continuationCursor: exchange?.continuationCursor,
        needsRepair: status.needsRepair,
        peerUpdateNeeded: receiptsUnsupported,
        reconciliation: reconciliation,
        features: capabilities.features,
        capabilitiesKnown: capabilities.known,
        receiptsSupported: capabilities.receiptsObserved,
        receiptsUnsupported: receiptsUnsupported,
        completionSlotsSupported: capabilities.known
            ? capabilities.features.contains(
                LanSyncServer.featureCompletionSlots,
              )
            : null,
        featuresCheckedAt: capabilities.checkedAt,
        recurrenceSpecMissing:
            await db.getSetting('locus.sync.peer_recurrence_spec_missing') ==
            '1',
        previousPeers: history,
      );
    });
