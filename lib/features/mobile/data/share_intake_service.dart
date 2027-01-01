import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class SharedFile {
  const SharedFile({
    required this.path,
    required this.name,
    required this.mimeType,
    this.attachmentId,
    this.ordinal = 0,
  });

  final String path;
  final String name;
  final String mimeType;
  final String? attachmentId;
  final int ordinal;
}

class RejectedSharedItem {
  const RejectedSharedItem({
    required this.name,
    required this.mimeType,
    required this.reason,
    this.reasonCode,
    this.ordinal,
    this.retryable = false,
  });

  final String name;
  final String mimeType;
  final String reason;
  final String? reasonCode;
  final int? ordinal;
  final bool retryable;
}

/// One durable Android share. [id] is reused as the task id so replaying the
/// same pending intake cannot create a second task.
class ShareIntake {
  const ShareIntake({
    required this.id,
    required this.title,
    required this.text,
    required this.files,
    required this.rejected,
    this.createdAt = 0,
  });

  final String id;
  final String title;
  final String text;
  final List<SharedFile> files;
  final List<RejectedSharedItem> rejected;
  final int createdAt;

  /// A rejected-only intake is still user content: it needs durable per-file
  /// outcomes and a retry/discard surface, so it must not be silently dropped.
  bool get hasContent =>
      text.trim().isNotEmpty || files.isNotEmpty || rejected.isNotEmpty;

  bool get isEmpty => !hasContent;
}

/// Receives shares from Android's share sheet. The Kotlin side stages files
/// and a manifest; this class only parses and acknowledges completion.
class ShareIntakeService {
  ShareIntakeService({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel(channelName) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'sharedIntake') {
        _controller.add(await takeIntakes());
      }
    });
  }

  static const channelName = 'locus_planner/share_intake';

  final MethodChannel _channel;

  final _controller = StreamController<List<ShareIntake>>.broadcast();

  /// Intakes available while the app is already running.
  Stream<List<ShareIntake>> get pendingIntakes => _controller.stream;

  Future<List<ShareIntake>> takeIntakes() async {
    try {
      final raw = await _channel.invokeListMethod<dynamic>('takeSharedIntakes');
      return _parseIntakes(raw);
    } on MissingPluginException {
      return const [];
    } on PlatformException {
      return const [];
    }
  }

  /// Flattened view retained for callers that only need files.
  Future<List<SharedFile>> take() async => [
    for (final intake in await takeIntakes()) ...intake.files,
  ];

  /// Marks one intake complete after the task and attachment metadata commit.
  Future<void> complete(String intakeId) async {
    try {
      await _channel.invokeMethod<void>('completeIntake', {'id': intakeId});
    } on MissingPluginException {
      // Not on Android.
    }
  }

  static List<ShareIntake> _parseIntakes(Object? value) {
    if (value is! List) return const [];
    final result = <ShareIntake>[];
    for (final item in value) {
      if (item is! Map) continue;
      final id = item['id'];
      if (id is! String || id.isEmpty) continue;
      if (!_validEntries(item, id)) {
        result.add(
          ShareIntake(
            id: id,
            title: 'Damaged share',
            text: '',
            files: const [],
            rejected: const [
              RejectedSharedItem(
                name: 'Damaged share',
                mimeType: 'application/octet-stream',
                reason:
                    'The share manifest is damaged. Share again or discard this share.',
                reasonCode: 'damaged_manifest',
              ),
            ],
          ),
        );
        continue;
      }
      result.add(
        ShareIntake(
          id: id,
          title: item['title'] is String
              ? item['title'] as String
              : 'Shared item',
          text: item['text'] is String ? item['text'] as String : '',
          files: _parseFiles(item['files']),
          rejected: _parseRejected(item['rejected']),
          createdAt: item['createdAt'] is int ? item['createdAt'] as int : 0,
        ),
      );
    }
    return result;
  }

  static bool _validEntries(Map<dynamic, dynamic> manifest, String id) {
    final used = <int>{};
    for (final key in ['files', 'rejected']) {
      if (!manifest.containsKey(key)) continue;
      final entries = manifest[key];
      if (entries is! List) return false;
      for (final entry in entries) {
        if (entry is! Map) return false;
        final ordinal = entry['ordinal'];
        if (ordinal != null &&
            (ordinal is! int || ordinal < 0 || !used.add(ordinal))) {
          return false;
        }
        if (key == 'rejected') {
          final reason = entry['reason'];
          if (reason is! String || reason.trim().isEmpty) return false;
          continue;
        }
        final path = entry['path'];
        if (ordinal is! int || path is! String || path.trim().isEmpty) {
          return false;
        }
        if (entry.containsKey('attachmentId') &&
            entry['attachmentId'] != '$id-$ordinal') {
          return false;
        }
      }
    }
    return true;
  }

  static List<SharedFile> _parseFiles(Object? value) {
    if (value is! List) return const [];
    return [
      for (final item in value)
        if (item is Map && item['path'] is String)
          SharedFile(
            path: item['path'] as String,
            name: item['name'] is String
                ? item['name'] as String
                : 'shared-file',
            mimeType: item['mimeType'] is String
                ? item['mimeType'] as String
                : 'application/octet-stream',
            attachmentId: item['attachmentId'] is String
                ? item['attachmentId'] as String
                : null,
            ordinal: item['ordinal'] is int ? item['ordinal'] as int : 0,
          ),
    ];
  }

  static List<RejectedSharedItem> _parseRejected(Object? value) {
    if (value is! List) return const [];
    return [
      for (final item in value)
        if (item is Map)
          RejectedSharedItem(
            name: item['name'] is String ? item['name'] as String : 'item',
            mimeType: item['mimeType'] is String
                ? item['mimeType'] as String
                : 'application/octet-stream',
            reason: item['reason'] is String
                ? item['reason'] as String
                : 'rejected',
            reasonCode: item['reasonCode'] is String
                ? item['reasonCode'] as String
                : null,
            ordinal: item['ordinal'] is int ? item['ordinal'] as int : null,
            retryable: item['retryable'] == true,
          ),
    ];
  }

  void dispose() {
    _controller.close();
  }
}

/// Notifications arriving after the current queue snapshot need a new read.
/// Multiple notifications during the same pass share one follow-up.
class ShareIntakeDrain {
  Future<void>? _running;
  bool _again = false;

  Future<void> run(Future<void> Function() pass) {
    _again = true;
    return _running ??= Future.microtask(() async {
      try {
        while (_again) {
          _again = false;
          await pass();
        }
      } finally {
        _running = null;
      }
    });
  }
}

final shareIntakeServiceProvider = Provider<ShareIntakeService>((ref) {
  final service = ShareIntakeService();
  ref.onDispose(service.dispose);
  return service;
});
