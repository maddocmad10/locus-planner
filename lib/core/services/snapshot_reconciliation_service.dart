import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../db/app_database.dart';
import '../utils/app_clock.dart';
import 'sync_change_applier.dart';

class SnapshotReviewToken {
  const SnapshotReviewToken({
    required this.exists,
    required this.deleted,
    this.revision,
    this.counter,
    this.writer,
    this.digest,
  });

  final bool exists;
  final bool deleted;
  final int? revision;
  final int? counter;
  final String? writer;
  final String? digest;

  bool matches(SnapshotReviewToken? other) {
    if (other == null) return false;
    return exists == other.exists &&
        deleted == other.deleted &&
        revision == other.revision &&
        counter == other.counter &&
        writer == other.writer &&
        digest == other.digest;
  }
}

class SnapshotReviewScope {
  const SnapshotReviewScope({
    required this.peerId,
    required this.epoch,
    required this.snapshotId,
  });

  final String peerId;
  final String epoch;
  final String snapshotId;
}

class SnapshotOwnerCandidate {
  const SnapshotOwnerCandidate({
    required this.type,
    required this.id,
    required this.label,
  });

  final String type;
  final String id;
  final String label;
}

class SnapshotReviewDecision {
  const SnapshotReviewDecision({
    required this.action,
    this.token,
    this.ownerType,
    this.ownerId,
  });

  /// `keep`, `recover` or `leave`.
  final String action;
  final SnapshotReviewToken? token;
  final String? ownerType;
  final String? ownerId;
}

class SnapshotReviewRefreshException implements Exception {
  const SnapshotReviewRefreshException(this.items);

  final List<SnapshotReviewItem> items;

  @override
  String toString() =>
      '${items.length} reviewed item${items.length == 1 ? '' : 's'} changed. '
      'Review the refreshed title and choose again.';
}

class SnapshotReviewItem {
  const SnapshotReviewItem({
    required this.snapshotId,
    required this.changeId,
    required this.entityType,
    required this.entityId,
    required this.reason,
    required this.payloadJson,
    this.peerId = '',
    this.epoch = '',
    this.desktopName,
    this.title,
    this.attachmentCount = 0,
    this.childCount = 0,
    this.reviewedRevision,
    this.reviewedDigest,
    this.token,
  });

  final String snapshotId;
  final String changeId;
  final String entityType;
  final String entityId;
  final String reason;
  final String payloadJson;
  final String peerId;
  final String epoch;
  final String? desktopName;
  final String? title;
  final int attachmentCount;
  final int childCount;
  final int? reviewedRevision;
  final String? reviewedDigest;
  final SnapshotReviewToken? token;

  String get displayTitle =>
      title?.trim().isNotEmpty == true ? title! : '$entityType $entityId';

  SnapshotReviewItem copyWith({
    int? attachmentCount,
    int? childCount,
    String? title,
    SnapshotReviewToken? token,
  }) => SnapshotReviewItem(
    snapshotId: snapshotId,
    changeId: changeId,
    entityType: entityType,
    entityId: entityId,
    reason: reason,
    payloadJson: payloadJson,
    peerId: peerId,
    epoch: epoch,
    desktopName: desktopName,
    title: title ?? this.title,
    attachmentCount: attachmentCount ?? this.attachmentCount,
    childCount: childCount ?? this.childCount,
    reviewedRevision: reviewedRevision,
    reviewedDigest: reviewedDigest,
    token: token ?? this.token,
  );
}

class SnapshotReviewChangedException implements Exception {
  const SnapshotReviewChangedException(this.items);

  final List<SnapshotReviewItem> items;

  @override
  String toString() =>
      '${items.length} reviewed item${items.length == 1 ? '' : 's'} changed. '
      'Review the new title and choose again.';
}

class SnapshotRecoveryRequiresOwnerException implements Exception {
  const SnapshotRecoveryRequiresOwnerException(this.items);

  final List<SnapshotReviewItem> items;

  @override
  String toString() =>
      '${items.length} recovered row${items.length == 1 ? '' : 's'} need a '
      'surviving owner. Choose another parent or keep the desktop deletion.';
}

/// Resolves ambiguous phone-only rows captured during bootstrap. Recovering a
/// row allocates a fresh ID, remaps references and rewrites the staged receipt
/// in one transaction; keeping the desktop deletion discards the staged row.
class SnapshotReconciliationService {
  SnapshotReconciliationService(this._db);

  static const _tables = <String, String>{
    'project': 'projects',
    'event': 'events',
    'project_task': 'tasks',
    'project_status': 'project_statuses',
    'project_milestone': 'project_milestones',
    'task_dependency': 'task_dependencies',
    'habit': 'habits',
    'habit_log': 'habit_logs',
    'todo': 'todo_items',
    'todo_completion': 'todo_completions',
    'diary_entry': 'diary_entries',
    'daily_plan': 'daily_plans',
    'daily_plan_item': 'daily_plan_items',
    'task_schedule_block': 'task_schedule_blocks',
    'saved_filter': 'saved_filters',
    'planning_preference': 'planning_preferences',
    'working_hours': 'working_hours',
    'working_break': 'working_breaks',
    'attachment': 'attachments',
    'progress_log': 'progress_logs',
    'focus_session': 'focus_sessions',
  };

  static const _references = <String, List<String>>{
    'project_task': ['project_id'],
    'habit_log': ['habit_id'],
    'todo': ['parent_id', 'project_id'],
    'todo_completion': ['todo_id'],
    'daily_plan_item': ['plan_id', 'todo_item_id', 'project_task_id'],
    'task_schedule_block': ['todo_item_id', 'project_task_id'],
    'project_status': ['project_id'],
    'project_milestone': ['project_id'],
    'task_dependency': ['predecessor_task_id', 'successor_task_id'],
    'attachment': ['todo_id', 'event_id'],
    'progress_log': ['project_id'],
    'focus_session': ['project_id'],
  };

  final AppDatabase _db;

  Future<List<SnapshotReviewItem>> reviewItems({
    String? peerId,
    String? epoch,
    String? snapshotId,
  }) async {
    final rows = await _db
        .customSelect(
          'SELECT i.snapshot_id, i.change_id, i.entity_type, i.entity_id, '
          'i.reason, i.payload_json, i.reviewed_revision, i.reviewed_digest, '
          's.peer_id, s.epoch, s.peer_name '
          'FROM snapshot_item i '
          'JOIN snapshot_session s ON s.snapshot_id = i.snapshot_id '
          "WHERE i.disposition = 'review' "
          "AND s.phase IN ('capture', 'download', 'upload') "
          '${peerId != null ? 'AND s.peer_id = ? ' : ''}'
          '${epoch != null ? 'AND s.epoch = ? ' : ''}'
          '${snapshotId != null ? 'AND i.snapshot_id = ? ' : ''}'
          'ORDER BY i.ordinal',
          variables: [
            if (peerId != null) Variable.withString(peerId),
            if (epoch != null) Variable.withString(epoch),
            if (snapshotId != null) Variable.withString(snapshotId),
          ],
        )
        .get();
    final items = <SnapshotReviewItem>[];
    for (final row in rows) {
      final item = _reviewFromRow(row);
      final token = await _liveToken(item.entityType, item.entityId);
      final liveTitle = await _liveTitle(item);
      items.add(
        item.copyWith(
          attachmentCount: await _attachmentCount(item),
          childCount: rows.where((other) {
            if (other.read<String>('change_id') == item.changeId) return false;
            final otherPayload = other.read<String>('payload_json');
            return _referencesToRaw(
              otherPayload,
            ).contains('${item.entityType}:${item.entityId}');
          }).length,
          title: liveTitle ?? item.title,
          token: token,
        ),
      );
    }
    return items;
  }

  Future<List<SnapshotOwnerCandidate>> ownerCandidates(
    SnapshotReviewItem item,
  ) async {
    final fields = _ownerFields[item.entityType];
    if (fields == null) return const [];
    final candidates = <SnapshotOwnerCandidate>[];
    for (final type in fields.keys) {
      final table = type == 'todo'
          ? 'todo_items'
          : type == 'project_task'
          ? 'tasks'
          : type == 'event'
          ? 'events'
          : null;
      if (table == null) continue;
      final rows = await _db
          .customSelect(
            'SELECT id, title AS label FROM $table '
            'ORDER BY label, id LIMIT 200',
          )
          .get();
      for (final row in rows) {
        final id = row.read<String>('id');
        if (id == item.entityId) continue;
        candidates.add(
          SnapshotOwnerCandidate(
            type: type,
            id: id,
            label: '${row.read<String>('label')} ($type)',
          ),
        );
      }
    }
    return candidates;
  }

  Future<SnapshotReviewScope?> activeScope() async {
    final rows = await _db
        .customSelect(
          'SELECT peer_id, epoch, snapshot_id FROM snapshot_session '
          "WHERE phase IN ('capture', 'download', 'upload') "
          'ORDER BY updated_at DESC, created_at DESC LIMIT 1',
        )
        .get();
    if (rows.isEmpty) return null;
    final row = rows.first;
    return SnapshotReviewScope(
      peerId: row.read<String>('peer_id'),
      epoch: row.read<String>('epoch'),
      snapshotId: row.read<String>('snapshot_id'),
    );
  }

  Future<SnapshotReviewToken> _liveToken(
    String entityType,
    String entityId,
  ) async {
    final table = _tables[entityType];
    if (table == null) {
      return const SnapshotReviewToken(exists: false, deleted: false);
    }
    final rows = await _db
        .customSelect(
          'SELECT * FROM $table WHERE id = ?',
          variables: [Variable.withString(entityId)],
        )
        .get();
    final version = await _db
        .customSelect(
          'SELECT updated_at, hlc_counter, device_id, deleted '
          'FROM sync_row_versions WHERE entity_type = ? AND entity_id = ?',
          variables: [
            Variable.withString(entityType),
            Variable.withString(entityId),
          ],
        )
        .getSingleOrNull();
    final exists = rows.isNotEmpty;
    final revision = version?.readNullable<int>('updated_at');
    final counter = version?.readNullable<int>('hlc_counter');
    final writer = version?.readNullable<String>('device_id');
    final deleted = (version?.readNullable<int>('deleted') ?? 0) == 1;
    final digest = exists ? _digestLiveRow(rows.first.data) : null;
    return SnapshotReviewToken(
      exists: exists,
      deleted: deleted,
      revision: revision,
      counter: counter,
      writer: writer,
      digest: digest,
    );
  }

  String _digestLiveRow(Map<String, Object?> data) {
    final keys = data.keys.toList()..sort();
    final material = <Object?>[];
    for (final key in keys) {
      material.add([key, data[key]?.toString()]);
    }
    return sha256.convert(utf8.encode(jsonEncode(material))).toString();
  }

  Future<String?> _liveTitle(SnapshotReviewItem item) async {
    final table = _tables[item.entityType];
    if (table == null) return null;
    final rows = await _db
        .customSelect(
          'SELECT * FROM $table WHERE id = ?',
          variables: [Variable.withString(item.entityId)],
        )
        .getSingleOrNull();
    if (rows == null) return null;
    for (final key in const ['title', 'name']) {
      final value = rows.data[key];
      if (value is String && value.trim().isNotEmpty) return value;
    }
    return null;
  }

  Future<List<SnapshotReviewItem>> archivedReviewItems() async {
    final rows = await _db
        .customSelect(
          'SELECT i.snapshot_id, i.change_id, i.entity_type, i.entity_id, '
          'i.reason, i.payload_json, i.reviewed_revision, i.reviewed_digest, '
          's.peer_id, s.epoch, s.peer_name '
          'FROM snapshot_item i '
          'JOIN snapshot_session s ON s.snapshot_id = i.snapshot_id '
          "WHERE i.disposition = 'review' "
          "AND s.phase IN ('retired', 'stale', 'complete') "
          'ORDER BY i.ordinal',
        )
        .get();
    return [for (final row in rows) _reviewFromRow(row)];
  }

  SnapshotReviewItem _reviewFromRow(dynamic row) {
    var type = row.read<String>('entity_type');
    var id = row.read<String>('entity_id');
    final payloadJson = row.read<String>('payload_json');
    String? title;
    try {
      final decoded = jsonDecode(payloadJson);
      if (decoded is Map) {
        if (type.isEmpty && decoded['entityType'] is String) {
          type = decoded['entityType'] as String;
        }
        if (id.isEmpty && decoded['entityId'] is String) {
          id = decoded['entityId'] as String;
        }
        final payload = decoded['payload'];
        if (payload is Map) {
          final rawTitle = payload['title'] ?? payload['name'];
          if (rawTitle is String) title = rawTitle;
        }
      }
    } catch (_) {
      // Leave empty; the UI will offer only Leave for an unreadable item.
    }
    return SnapshotReviewItem(
      snapshotId: row.read<String>('snapshot_id'),
      changeId: row.read<String>('change_id'),
      entityType: type,
      entityId: id,
      reason: row.readNullable<String>('reason') ?? 'phone_only',
      payloadJson: payloadJson,
      peerId: row.read<String>('peer_id'),
      epoch: row.read<String>('epoch'),
      desktopName: row.readNullable<String>('peer_name'),
      title: title,
      reviewedRevision: row.readNullable<int>('reviewed_revision'),
      reviewedDigest: row.readNullable<String>('reviewed_digest'),
    );
  }

  Future<int> _attachmentCount(SnapshotReviewItem item) async {
    if (item.entityType != 'todo' && item.entityType != 'event') return 0;
    final column = item.entityType == 'todo' ? 'todo_id' : 'event_id';
    final row = await _db
        .customSelect(
          'SELECT COUNT(*) AS count FROM attachments WHERE $column = ?',
          variables: [Variable.withString(item.entityId)],
        )
        .getSingle();
    return row.read<int>('count');
  }

  Future<int> reviewCount({
    String? peerId,
    String? epoch,
    String? snapshotId,
  }) async {
    final row = await _db
        .customSelect(
          'SELECT COUNT(*) AS count FROM snapshot_item i '
          'JOIN snapshot_session s ON s.snapshot_id = i.snapshot_id '
          "WHERE i.disposition = 'review' "
          "AND s.phase IN ('capture', 'download', 'upload') "
          '${peerId != null ? 'AND s.peer_id = ? ' : ''}'
          '${epoch != null ? 'AND s.epoch = ? ' : ''}'
          '${snapshotId != null ? 'AND i.snapshot_id = ? ' : ''}',
          variables: [
            if (peerId != null) Variable.withString(peerId),
            if (epoch != null) Variable.withString(epoch),
            if (snapshotId != null) Variable.withString(snapshotId),
          ],
        )
        .getSingle();
    return row.read<int>('count');
  }

  Future<String?> _recoveredIdFor(
    String snapshotId,
    String entityType,
    String originalId,
  ) async {
    final row = await _db
        .customSelect(
          'SELECT recovered_id FROM snapshot_recovery_map '
          'WHERE snapshot_id = ? AND entity_type = ? AND original_id = ?',
          variables: [
            Variable.withString(snapshotId),
            Variable.withString(entityType),
            Variable.withString(originalId),
          ],
        )
        .getSingleOrNull();
    return row?.read<String>('recovered_id');
  }

  Future<SnapshotReviewItem?> _reviewItemForChange(
    String changeId,
    String snapshotId,
  ) async {
    final row = await _db
        .customSelect(
          'SELECT i.snapshot_id, i.change_id, i.entity_type, i.entity_id, '
          'i.reason, i.payload_json, i.reviewed_revision, i.reviewed_digest, '
          's.peer_id, s.epoch, s.peer_name '
          'FROM snapshot_item i '
          'JOIN snapshot_session s ON s.snapshot_id = i.snapshot_id '
          'WHERE i.snapshot_id = ? AND i.change_id = ? LIMIT 1',
          variables: [
            Variable.withString(snapshotId),
            Variable.withString(changeId),
          ],
        )
        .getSingleOrNull();
    return row == null ? null : _reviewFromRow(row);
  }

  Future<void> _rewriteStagedReferences({
    required SnapshotReviewScope scope,
    required Map<String, String> idMap,
    required Map<String, ({String type, String id})> owners,
  }) async {
    final ownerByKey = <String, ({String type, String id})>{};
    for (final entry in owners.entries) {
      final item = await _reviewItemForChange(entry.key, scope.snapshotId);
      if (item != null) {
        ownerByKey['${item.entityType}:${item.entityId}'] = entry.value;
      }
    }
    final writer = await _db.ensureDeviceIdentity();
    final snapshotRows = await _db
        .customSelect(
          'SELECT snapshot_id, change_id, payload_json FROM snapshot_item '
          'WHERE snapshot_id = ?',
          variables: [Variable.withString(scope.snapshotId)],
        )
        .get();
    for (final row in snapshotRows) {
      final decoded = _decodeEnvelope(row.read<String>('payload_json'));
      if (decoded == null) continue;
      if (_applyEnvelopeRemap(
        decoded,
        idMap,
        ownerByKey,
        '${decoded['entityType']}:${decoded['entityId']}',
      )) {
        await _db.customStatement(
          'UPDATE snapshot_item SET payload_json = ? '
          'WHERE snapshot_id = ? AND change_id = ?',
          [
            jsonEncode(decoded),
            row.read<String>('snapshot_id'),
            row.read<String>('change_id'),
          ],
        );
      }
    }

    // Pull repairs are remote-authored evidence: never rewrite their bytes or
    // fabricate a replacement receipt. Local push repairs may be superseded by
    // a fresh outbox row after that successor is durable.
    final repairs = await _db
        .customSelect(
          'SELECT peer_id, epoch, direction, change_id, entity_type, '
          'entity_id, operation, payload_json FROM sync_rejected_changes '
          'WHERE peer_id = ? AND epoch = ? AND resolved_ms IS NULL',
          variables: [
            Variable.withString(scope.peerId),
            Variable.withString(scope.epoch),
          ],
        )
        .get();
    final now = AppClock.now().millisecondsSinceEpoch;
    for (final row in repairs) {
      final direction = row.read<String>('direction');
      final type = row.read<String>('entity_type');
      final id = row.read<String>('entity_id');
      if (direction != 'push') continue;
      if (idMap.containsKey('$type:$id')) {
        await _db.customStatement(
          'UPDATE sync_rejected_changes SET resolved_ms = ?, '
          "resolution_kind = 'superseded_by_recovery', last_attempt_ms = ? "
          'WHERE peer_id = ? AND epoch = ? AND direction = ? AND change_id = ?',
          [
            now,
            now,
            row.read<String>('peer_id'),
            row.read<String>('epoch'),
            direction,
            row.read<String>('change_id'),
          ],
        );
        continue;
      }
      final decoded = _decodeEnvelope(row.read<String>('payload_json'));
      if (decoded == null) continue;
      if (!_applyEnvelopeRemap(decoded, idMap, ownerByKey, '$type:$id')) {
        continue;
      }
      final payload = decoded['payload'];
      if (payload is! Map<String, dynamic>) continue;
      final successor = await _db.customInsert(
        'INSERT INTO sync_outbox '
        '(entity_type, entity_id, operation, payload, device_id, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?)',
        variables: [
          Variable.withString(type),
          Variable.withString(id),
          Variable.withString(row.read<String>('operation')),
          Variable.withString(jsonEncode(payload)),
          Variable.withString(writer),
          Variable.withInt(now),
        ],
      );
      await _db.customStatement(
        'UPDATE sync_rejected_changes SET resolved_ms = ?, '
        "resolution_kind = 'replaced', replacement_change_id = ?, "
        'last_attempt_ms = ? WHERE peer_id = ? AND epoch = ? AND direction = ? '
        'AND change_id = ?',
        [
          now,
          successor.toString(),
          now,
          row.read<String>('peer_id'),
          row.read<String>('epoch'),
          direction,
          row.read<String>('change_id'),
        ],
      );
    }

    // The flat outbox payload has no envelope wrapper. Replace an altered
    // queued payload with a fresh AUTOINCREMENT row so a transmitted change ID
    // never changes content. Supersede the old row only after the successor is
    // durable in this transaction.
    final outbox = await _db
        .customSelect(
          'SELECT id, entity_type, entity_id, operation, payload, device_id, '
          'created_at FROM sync_outbox ORDER BY id',
        )
        .get();
    for (final row in outbox) {
      final type = row.read<String>('entity_type');
      final id = row.read<String>('entity_id');
      final operation = row.read<String>('operation');
      final oldId = '$type:$id';
      if (operation != 'upsert' && idMap.containsKey(oldId)) {
        await _db.customStatement('DELETE FROM sync_outbox WHERE id = ?', [
          row.read<int>('id'),
        ]);
        continue;
      }
      if (operation != 'upsert') continue;
      final decoded = _decodeFlat(row.read<String>('payload'));
      if (decoded == null) continue;
      final changed = _applyFlatRemap(
        decoded,
        type: type,
        originalId: id,
        idMap: idMap,
        ownerByKey: ownerByKey,
      );
      if (!changed && !idMap.containsKey(oldId)) continue;
      final successor = await _db.customInsert(
        'INSERT INTO sync_outbox '
        '(entity_type, entity_id, operation, payload, device_id, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?)',
        variables: [
          Variable.withString(type),
          Variable.withString(
            idMap[oldId] ?? (decoded['id'] is String ? decoded['id'] : id),
          ),
          Variable.withString(operation),
          Variable.withString(jsonEncode(decoded)),
          Variable.withString(row.readNullable<String>('device_id') ?? writer),
          Variable.withInt(row.read<int>('created_at')),
        ],
      );
      await _db.customStatement('DELETE FROM sync_outbox WHERE id = ?', [
        row.read<int>('id'),
      ]);
      if (successor <= 0) {
        throw StateError('Could not enqueue the recovered outbox change.');
      }
    }

    await _touchReferenceVersions(idMap, owners, writer);
  }

  Map<String, dynamic>? _decodeEnvelope(String payloadJson) {
    try {
      final decoded = jsonDecode(payloadJson);
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['payload'] is! Map) return null;
      return decoded;
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic>? _decodeFlat(String payloadJson) {
    try {
      final decoded = jsonDecode(payloadJson);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  bool _applyEnvelopeRemap(
    Map<String, dynamic> envelope,
    Map<String, String> idMap,
    Map<String, ({String type, String id})> ownerByKey,
    String ownerKey,
  ) {
    final payload = envelope['payload'];
    final type = envelope['entityType'];
    if (payload is! Map<String, dynamic> || type is! String) return false;
    var changed = false;
    final refs = _references[type] ?? const <String>[];
    for (final field in refs) {
      final old = payload[field];
      final target = _referenceTargets[field];
      if (old is! String || target == null) continue;
      final replacement = idMap['$target:$old'];
      if (replacement != null) {
        payload[field] = replacement;
        changed = true;
      }
    }
    final owner = ownerByKey[ownerKey];
    final ownerFields = _ownerFields[type];
    final chosenField = owner == null ? null : ownerFields?[owner.type];
    if (chosenField != null) {
      final selectedOwner = owner!;
      for (final field in ownerFields!.values) {
        payload[field] = field == chosenField
            ? idMap['${selectedOwner.type}:${selectedOwner.id}'] ??
                  selectedOwner.id
            : null;
      }
      changed = true;
    }
    return changed;
  }

  bool _applyFlatRemap(
    Map<String, dynamic> payload, {
    required String type,
    required String originalId,
    required Map<String, String> idMap,
    required Map<String, ({String type, String id})> ownerByKey,
  }) {
    var changed = false;
    final ownKey = '$type:$originalId';
    final recovered = idMap[ownKey];
    if (recovered != null) {
      payload['id'] = recovered;
      changed = true;
    }
    for (final field in _references[type] ?? const <String>[]) {
      final old = payload[field];
      final target = _referenceTargets[field];
      if (old is! String || target == null) continue;
      final replacement = idMap['$target:$old'];
      if (replacement != null) {
        payload[field] = replacement;
        changed = true;
      }
    }
    final owner = ownerByKey[ownKey];
    final ownerFields = _ownerFields[type];
    final chosenField = owner == null ? null : ownerFields?[owner.type];
    if (chosenField != null) {
      final selectedOwner = owner!;
      for (final field in ownerFields!.values) {
        payload[field] = field == chosenField
            ? idMap['${selectedOwner.type}:${selectedOwner.id}'] ??
                  selectedOwner.id
            : null;
      }
      changed = true;
    }
    return changed;
  }

  Future<void> _touchReferenceVersions(
    Map<String, String> idMap,
    Map<String, ({String type, String id})> owners,
    String writer,
  ) async {
    final now = AppClock.now().millisecondsSinceEpoch;
    for (final entry in _references.entries) {
      final childType = entry.key;
      final table = _tables[childType];
      if (table == null) continue;
      for (final column in entry.value) {
        final targetType = _referenceTargets[column];
        if (targetType == null) continue;
        final newIds = <String>[
          for (final map in idMap.entries)
            if (map.key.startsWith('$targetType:')) map.value,
        ];
        if (newIds.isEmpty) continue;
        final placeholders = List.filled(newIds.length, '?').join(', ');
        final rows = await _db
            .customSelect(
              'SELECT id FROM $table WHERE $column IN ($placeholders)',
              variables: [for (final id in newIds) Variable.withString(id)],
            )
            .get();
        for (final row in rows) {
          await _touchField(
            childType,
            row.read<String>('id'),
            column,
            writer,
            now,
          );
        }
      }
    }
    for (final entry in owners.entries) {
      final type = owners[entry.key]?.type;
      if (type == null) continue;
      // The child row is touched below by its own recovered entity branch.
    }
  }

  Future<void> _touchField(
    String type,
    String id,
    String field,
    String writer,
    int now,
  ) async {
    await _db.customStatement(
      'INSERT INTO sync_field_versions '
      '(entity_type, entity_id, field, updated_at, hlc_counter, device_id) '
      'VALUES (?, ?, ?, ?, 0, ?) '
      'ON CONFLICT(entity_type, entity_id, field) DO UPDATE SET '
      'updated_at = MAX(sync_field_versions.updated_at, excluded.updated_at), '
      'device_id = excluded.device_id',
      [type, id, field, now, writer],
    );
    await _db.customStatement(
      'INSERT INTO sync_row_versions '
      '(entity_type, entity_id, updated_at, device_id, deleted, hlc_counter) '
      'VALUES (?, ?, ?, ?, 0, 0) '
      'ON CONFLICT(entity_type, entity_id) DO UPDATE SET '
      'updated_at = MAX(sync_row_versions.updated_at, excluded.updated_at), '
      'device_id = excluded.device_id',
      [type, id, now, writer],
    );
  }

  static const _exclusiveOwnerFields = <String, Set<String>>{
    'attachment': {'todo_id', 'event_id'},
    'daily_plan_item': {'todo_item_id', 'project_task_id'},
    'task_schedule_block': {'todo_item_id', 'project_task_id'},
  };

  static const _ownerFields = <String, Map<String, String>>{
    'attachment': {'todo': 'todo_id', 'event': 'event_id'},
    'daily_plan_item': {
      'todo': 'todo_item_id',
      'project_task': 'project_task_id',
    },
    'task_schedule_block': {
      'todo': 'todo_item_id',
      'project_task': 'project_task_id',
    },
  };

  bool _ownerTypeAllowed(String entityType, String ownerType) =>
      _ownerFields[entityType]?.containsKey(ownerType) ?? false;

  Future<bool> _ownerAvailable(
    String ownerType,
    String ownerId,
    List<SnapshotReviewItem> all,
  ) async {
    final table = _tables[ownerType];
    if (table == null) return false;
    final matching = all.where(
      (item) =>
          item.entityType == ownerType &&
          item.entityId == ownerId &&
          (item.reason != 'kept_desktop_deletion'),
    );
    if (matching.isNotEmpty) return true;
    final rows = await _db
        .customSelect(
          'SELECT 1 AS present FROM $table WHERE id = ?',
          variables: [Variable.withString(ownerId)],
        )
        .get();
    return rows.isNotEmpty;
  }

  Future<void> _refreshReviewItem(
    SnapshotReviewItem item,
    SnapshotReviewToken live,
  ) async {
    await _db.customStatement(
      'UPDATE snapshot_item SET reviewed_revision = ?, reviewed_counter = ?, '
      'reviewed_writer = ?, reviewed_digest = ?, reason = ?, updated_at = ? '
      'WHERE snapshot_id = ? AND change_id = ?',
      [
        live.revision,
        live.counter,
        live.writer,
        live.digest,
        'stale_review',
        AppClock.now().millisecondsSinceEpoch,
        item.snapshotId,
        item.changeId,
      ],
    );
  }

  bool _exclusiveOwnerSurvives(SnapshotReviewItem item, Set<String> keptKeys) {
    final fields = _exclusiveOwnerFields[item.entityType];
    if (fields == null) return true;
    final owners = _referencesOf(
      item,
    ).where((ref) => fields.contains(ref.field)).toList();
    if (owners.isEmpty) return true;
    return owners.any((ref) => !keptKeys.contains(ref.key));
  }

  Future<bool> _sessionIsActive(String snapshotId) async {
    final rows = await _db
        .customSelect(
          'SELECT phase FROM snapshot_session WHERE snapshot_id = ?',
          variables: [Variable.withString(snapshotId)],
        )
        .get();
    if (rows.isEmpty) return false;
    final phase = rows.first.read<String>('phase');
    return phase == 'capture' || phase == 'download' || phase == 'upload';
  }

  /// [decisions] maps change id to `keep` or `recover`. Omitted or `leave`
  /// rows stay for later unless a kept parent deletes their branch, in which
  /// case they follow it. Recovering a parent pulls its referenced children in.
  Future<({int recovered, int kept, int remaining})> resolve(
    Map<String, String> decisions, {
    SnapshotReviewScope? scope,
    Map<String, SnapshotReviewToken> tokens = const {},
    Map<String, ({String type, String id})> owners = const {},
    bool explicitRestoreAll = false,
  }) async {
    final active = scope ?? await activeScope();
    if (active == null) {
      return (recovered: 0, kept: 0, remaining: 0);
    }
    final all = await reviewItems(
      peerId: active.peerId,
      epoch: active.epoch,
      snapshotId: active.snapshotId,
    );
    if (all.isEmpty) {
      return (recovered: 0, kept: 0, remaining: 0);
    }
    if (!await _sessionIsActive(active.snapshotId)) {
      throw const SnapshotReviewChangedException([]);
    }
    final byId = {for (final item in all) item.changeId: item};
    final needsOwner = <String, SnapshotReviewItem>{};
    final status = <String, String>{
      for (final item in all)
        item.changeId:
            decisions[item.changeId] ??
            (explicitRestoreAll ? 'recover' : 'leave'),
    };

    // Validate the rendered tokens and selected replacement owners against the
    // live rows before any mutation. Unselected rows left for later do not
    // block the submission.
    final refreshed = <SnapshotReviewItem>[];
    for (final item in all) {
      final action = status[item.changeId];
      if (action == null || action == 'leave') continue;
      final expected = tokens[item.changeId] ?? item.token;
      final live = await _liveToken(item.entityType, item.entityId);
      if (expected != null && !expected.matches(live)) {
        await _refreshReviewItem(item, live);
        refreshed.add(
          item.copyWith(token: live, title: await _liveTitle(item)),
        );
        continue;
      }
      final owner = owners[item.changeId];
      if (owner != null && action == 'recover') {
        if (!_ownerTypeAllowed(item.entityType, owner.type) ||
            !await _ownerAvailable(owner.type, owner.id, all)) {
          needsOwner[item.changeId] = item;
        }
      }
    }
    if (refreshed.isNotEmpty) {
      throw SnapshotReviewRefreshException(refreshed);
    }

    // Settle the graph before touching rows. Explicit decisions win unless
    // they are impossible (a recovered row cannot keep a NOT NULL reference to
    // a deleted row), and an undecided row follows its parent. Iterating to a
    // fixed point handles chains such as project -> task -> completion.
    final detach = <String, Set<String>>{};
    var changed = true;
    while (changed) {
      changed = false;
      final keptKeys = <String>{
        for (final item in all)
          if (status[item.changeId] == 'keep')
            '${item.entityType}:${item.entityId}',
      };
      final recoveredKeys = <String>{
        for (final item in all)
          if (status[item.changeId] == 'recover')
            '${item.entityType}:${item.entityId}',
      };
      for (final item in all) {
        final current = status[item.changeId];
        if (current == 'keep') continue;
        final refs = _referencesOf(item);
        if (current == 'recover') {
          for (final ref in refs) {
            if (!keptKeys.contains(ref.key)) continue;
            if (_detachable(item.entityType, ref.field)) {
              (detach[item.changeId] ??= <String>{}).add(ref.field);
            } else {
              // The child cannot exist without the deleted parent.
              status[item.changeId] = 'keep';
              changed = true;
              break;
            }
          }
          if (status[item.changeId] == 'recover' &&
              owners[item.changeId] == null &&
              !_exclusiveOwnerSurvives(item, keptKeys)) {
            if (decisions[item.changeId] == 'recover') {
              needsOwner[item.changeId] = item;
            } else {
              // An undecided dependent follows the deleted branch.
              status[item.changeId] = 'keep';
              changed = true;
            }
          }
        } else if (refs.any((ref) => keptKeys.contains(ref.key))) {
          status[item.changeId] = 'keep';
          changed = true;
        } else if (refs.any((ref) => recoveredKeys.contains(ref.key))) {
          status[item.changeId] = 'recover';
          changed = true;
        }
      }
    }

    if (needsOwner.isNotEmpty) {
      throw SnapshotRecoveryRequiresOwnerException(needsOwner.values.toList());
    }

    final recovered = <String, SnapshotReviewItem>{
      for (final item in all)
        if (status[item.changeId] == 'recover') item.changeId: item,
    };
    final kept = <String, SnapshotReviewItem>{
      for (final item in all)
        if (status[item.changeId] == 'keep') item.changeId: item,
    };
    final idMap = <String, String>{};
    for (final item in recovered.values) {
      final existing = await _recoveredIdFor(
        active.snapshotId,
        item.entityType,
        item.entityId,
      );
      idMap['${item.entityType}:${item.entityId}'] =
          existing ?? const Uuid().v4();
    }
    var recoveredCount = 0;
    final now = AppClock.now().millisecondsSinceEpoch;
    await _db.transaction(() async {
      await _db.customStatement('PRAGMA defer_foreign_keys = ON');
      await _db.setSetting(AppDatabase.syncSuppressOutboxSettingKey, '1');
      try {
        // Detach explicitly recovered rows from deleted branches before the
        // deletes cascade them away.
        for (final entry in detach.entries) {
          final item = byId[entry.key];
          if (item == null || !recovered.containsKey(entry.key)) continue;
          if (owners.containsKey(entry.key)) continue;
          final table = _tables[item.entityType];
          if (table == null) continue;
          for (final field in entry.value) {
            await _db.customStatement(
              'UPDATE $table SET $field = NULL WHERE id = ?',
              [item.entityId],
            );
          }
        }

        // Explicitly reassigned exclusive owners are written as one atomic
        // owner change: clear both owner columns, then set the selected one.
        for (final entry in owners.entries) {
          final item = byId[entry.key];
          if (item == null || status[entry.key] != 'recover') continue;
          final fields = _ownerFields[item.entityType];
          final chosenField = fields?[entry.value.type];
          final table = _tables[item.entityType];
          if (chosenField == null || table == null) continue;
          final newOwner =
              idMap['${entry.value.type}:${entry.value.id}'] ?? entry.value.id;
          final clear = fields!.values
              .where((field) => field != chosenField)
              .map((field) => '$field = NULL')
              .join(', ');
          await _db.customStatement(
            'UPDATE $table SET $clear, $chosenField = ? WHERE id = ?',
            [newOwner, item.entityId],
          );
        }

        for (final item in kept.values) {
          final table = _tables[item.entityType];
          if (table != null) {
            await _db.customStatement('DELETE FROM $table WHERE id = ?', [
              item.entityId,
            ]);
            await _db.customStatement(
              'DELETE FROM sync_row_versions '
              'WHERE entity_type = ? AND entity_id = ?',
              [item.entityType, item.entityId],
            );
            await _db.customStatement(
              'DELETE FROM sync_field_versions '
              'WHERE entity_type = ? AND entity_id = ?',
              [item.entityType, item.entityId],
            );
          }
          await _db.customStatement(
            'UPDATE snapshot_item SET disposition = ?, reason = ?, '
            'updated_at = ? WHERE snapshot_id = ? AND change_id = ?',
            [
              'superseded',
              'kept_desktop_deletion',
              now,
              item.snapshotId,
              item.changeId,
            ],
          );
        }

        // A pending insert for a kept row would recreate it. Recovered rows
        // are handled by _rewriteStagedReferences, which allocates fresh
        // outbox rows after their successors are durable.
        for (final item in kept.values) {
          await _db.customStatement(
            'DELETE FROM sync_outbox WHERE entity_type = ? AND entity_id = ?',
            [item.entityType, item.entityId],
          );
        }

        // Update references before primary keys. Deferred foreign keys let the
        // whole graph settle at commit. Only columns whose target type matches
        // the recovered type are touched, so two unrelated records may share a
        // literal id without moving each other's references.
        for (final entry in idMap.entries) {
          final separator = entry.key.indexOf(':');
          final entityType = entry.key.substring(0, separator);
          final oldId = entry.key.substring(separator + 1);
          final newId = entry.value;
          for (final ref in _references.entries) {
            final table = _tables[ref.key];
            if (table == null) continue;
            for (final column in ref.value) {
              if (_referenceTargets[column] != entityType) continue;
              await _db.customStatement(
                'UPDATE $table SET $column = ? WHERE $column = ?',
                [newId, oldId],
              );
            }
          }
        }

        await _rewriteStagedReferences(
          scope: active,
          idMap: idMap,
          owners: owners,
        );

        for (final item in recovered.values) {
          final table = _tables[item.entityType];
          if (table == null) continue;
          final newId = idMap['${item.entityType}:${item.entityId}']!;
          final updated = await _db.customUpdate(
            'UPDATE $table SET id = ? WHERE id = ?',
            variables: [
              Variable.withString(newId),
              Variable.withString(item.entityId),
            ],
          );
          if (updated == 0) {
            // The local row is already gone; there is nothing to recover.
            await _db.customStatement(
              'UPDATE snapshot_item SET disposition = ?, reason = ?, '
              'updated_at = ? WHERE snapshot_id = ? AND change_id = ?',
              [
                'superseded',
                'local_row_missing',
                now,
                item.snapshotId,
                item.changeId,
              ],
            );
            continue;
          }
          recoveredCount++;
          await _db.customStatement(
            'UPDATE sync_row_versions SET entity_id = ? '
            'WHERE entity_type = ? AND entity_id = ?',
            [newId, item.entityType, item.entityId],
          );
          await _db.customStatement(
            'UPDATE sync_field_versions SET entity_id = ? '
            'WHERE entity_type = ? AND entity_id = ?',
            [newId, item.entityType, item.entityId],
          );

          final decoded = jsonDecode(item.payloadJson);
          if (decoded is! Map<String, dynamic>) continue;
          decoded['entityId'] = newId;
          final payload = decoded['payload'];
          if (payload is Map<String, dynamic>) {
            payload['id'] = newId;
            for (final field
                in _references[item.entityType] ?? const <String>[]) {
              final old = payload[field];
              final target = _referenceTargets[field];
              if (old is! String || target == null) continue;
              final replacement = idMap['$target:$old'];
              if (replacement != null) {
                payload[field] = replacement;
              } else if (detach[item.changeId]?.contains(field) ?? false) {
                payload[field] = null;
              }
            }
            final owner = owners[item.changeId];
            final ownerFields = _ownerFields[item.entityType];
            final chosenField = owner == null ? null : ownerFields?[owner.type];
            if (chosenField != null) {
              for (final field in ownerFields!.values) {
                payload[field] = field == chosenField
                    ? idMap['${owner!.type}:${owner.id}'] ?? owner.id
                    : null;
              }
            }
          }
          final newChangeId =
              'recovered:${item.snapshotId}:${item.entityType}:$newId';
          decoded['changeId'] = newChangeId;
          await _db.customStatement(
            'DELETE FROM snapshot_item WHERE snapshot_id = ? AND change_id = ?',
            [item.snapshotId, item.changeId],
          );
          await _db.customStatement(
            'INSERT INTO snapshot_item '
            '(snapshot_id, change_id, ordinal, payload_json, disposition, '
            'reason, updated_at, entity_type, entity_id, reviewed_revision, '
            'reviewed_digest, upload_change_id) '
            "VALUES (?, ?, (SELECT COALESCE(MAX(ordinal), 0) + 1 FROM "
            'snapshot_item WHERE snapshot_id = ?), ?, ?, NULL, ?, ?, ?, ?, ?, ?)',
            [
              item.snapshotId,
              newChangeId,
              item.snapshotId,
              jsonEncode(decoded),
              'approved_upload',
              now,
              item.entityType,
              newId,
              item.reviewedRevision ?? _payloadRevision(item),
              item.reviewedDigest,
              newChangeId,
            ],
          );
          await _db.customStatement(
            'INSERT OR IGNORE INTO snapshot_recovery_map '
            '(snapshot_id, entity_type, original_id, recovered_id, created_at) '
            'VALUES (?, ?, ?, ?, ?)',
            [item.snapshotId, item.entityType, item.entityId, newId, now],
          );
        }
        final violations = await _db
            .customSelect('PRAGMA foreign_key_check')
            .get();
        if (violations.isNotEmpty) {
          throw StateError(
            'The recovery choice would leave an invalid reference. Choose a '
            'surviving owner for the affected row.',
          );
        }
      } finally {
        await _db.setSetting(AppDatabase.syncSuppressOutboxSettingKey, '0');
      }
    });
    final remaining = await reviewCount();
    return (recovered: recoveredCount, kept: kept.length, remaining: remaining);
  }

  int? _payloadRevision(SnapshotReviewItem item) {
    try {
      final decoded = jsonDecode(item.payloadJson);
      if (decoded is! Map) return null;
      final payload = decoded['payload'];
      if (payload is! Map) return null;
      final key = SyncChangeApplier.versionKeyFor(item.entityType);
      final value = key == null ? null : payload[key];
      return value is int ? value : null;
    } catch (_) {
      return null;
    }
  }

  /// References that can be cleared when a recovered row loses its parent but
  /// still makes sense on its own. Every other reference is NOT NULL, so a
  /// recovered child of a kept parent must keep the deletion instead.
  static const _detachableReferences = <String, Set<String>>{
    'todo': {'parent_id', 'project_id'},
    'daily_plan_item': {'todo_item_id', 'project_task_id'},
    'task_schedule_block': {'todo_item_id', 'project_task_id'},
    'attachment': {'todo_id', 'event_id'},
  };

  static const _referenceTargets = <String, String>{
    'parent_id': 'todo',
    'project_id': 'project',
    'habit_id': 'habit',
    'todo_id': 'todo',
    'plan_id': 'daily_plan',
    'todo_item_id': 'todo',
    'project_task_id': 'project_task',
    'predecessor_task_id': 'project_task',
    'successor_task_id': 'project_task',
    'event_id': 'event',
  };

  bool _detachable(String entityType, String field) =>
      _detachableReferences[entityType]?.contains(field) ?? false;

  List<({String field, String key})> _referencesOf(SnapshotReviewItem item) {
    return _referencesOfPayload(item.entityType, item.payloadJson);
  }

  List<({String field, String key})> _referencesOfPayload(
    String entityType,
    String payloadJson,
  ) {
    try {
      final decoded = jsonDecode(payloadJson);
      if (decoded is! Map) return const [];
      final payload = decoded['payload'];
      if (payload is! Map) return const [];
      final refs = _references[entityType] ?? const [];
      return [
        for (final field in refs)
          if (payload[field] is String && _referenceTargets[field] != null)
            (
              field: field,
              key: '${_referenceTargets[field]}:${payload[field]}',
            ),
      ];
    } catch (_) {
      return const [];
    }
  }

  List<String> _referencesToRaw(String payloadJson) {
    try {
      final decoded = jsonDecode(payloadJson);
      if (decoded is! Map) return const [];
      final type = decoded['entityType'];
      if (type is! String) return const [];
      return [
        for (final ref in _referencesOfPayload(type, payloadJson)) ref.key,
      ];
    } catch (_) {
      return const [];
    }
  }
}
