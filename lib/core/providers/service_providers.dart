import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../security/database_bootstrap.dart';
import '../security/database_paths.dart';
import '../services/attachments/attachment_crypto.dart';
import '../services/attachments/attachment_key_store.dart';
import '../services/attachments/attachment_service.dart';
import '../services/attachments/attachment_store.dart';
import '../services/auto_backup_service.dart';
import '../services/app_lock_service.dart';
import '../services/backup_encryption_service.dart';
import '../services/calendar_subscription_service.dart';
import '../services/data_export_service.dart';
import '../services/encrypted_diary_service.dart';
import '../services/launch_at_startup_service.dart';
import '../services/notification_service.dart';
import '../reminders/windows_reminder_service.dart';
import '../services/lan_sync_server.dart';
import '../services/privacy_screen_service.dart';
import 'database_provider.dart';
import '../services/undo_service.dart';
import '../services/window_service.dart';

/// Loads the device-local blob key and prepares the encrypted attachment store.
///
/// Shared by the attachment UI and the LAN sync server so blobs received over
/// the LAN land in the same content-addressed store the UI reads.
final attachmentStoreProvider = FutureProvider<AttachmentStore>((ref) async {
  final db = ref.watch(databaseProvider);
  final root =
      DatabaseRuntimeContext.current?.paths.dataDirectory ??
      await DatabasePathsResolver.secureDataDirectory();
  final key = await SecureAttachmentKeyStore(root: root).loadOrCreate();
  final store = AttachmentStore(root: root, crypto: AttachmentCrypto(key));
  // Publish the store only after recovery and cleanup. An early sync must not
  // race the startup sweep or lose an in-flight temporary file.
  await AttachmentService(db, store).initialize();
  ref.onDispose(() {
    unawaited(store.clearOpenCopies());
  });
  return store;
});

/// Attachment counts per parent, used for the paperclip badge.
typedef AttachmentCounts = ({Map<String, int> todos, Map<String, int> events});

final attachmentCountsProvider = StreamProvider<AttachmentCounts>((ref) {
  final db = ref.watch(databaseProvider);
  return db.select(db.attachments).watch().map((rows) {
    final todos = <String, int>{};
    final events = <String, int>{};
    for (final row in rows) {
      final todoId = row.todoId;
      final eventId = row.eventId;
      if (todoId != null) {
        todos.update(todoId, (value) => value + 1, ifAbsent: () => 1);
      } else if (eventId != null) {
        events.update(eventId, (value) => value + 1, ifAbsent: () => 1);
      }
    }
    return (todos: todos, events: events);
  });
});

/// The store has already completed initialization before UI or sync access.
final attachmentServiceProvider = FutureProvider<AttachmentService>((
  ref,
) async {
  final store = await ref.watch(attachmentStoreProvider.future);
  return AttachmentService(
    ref.watch(databaseProvider),
    store,
    undo: ref.watch(undoServiceProvider),
  );
});

/// Reads the content-free native Android reminder buffer for diagnostics.
/// Returns an empty list on Windows, tests or an older Android build.
final nativeReminderStatsProvider =
    Provider<Future<List<Map<String, Object?>>> Function()>((ref) {
      const channel = MethodChannel('locus_planner/reminders');
      return () async {
        try {
          final result = await channel.invokeListMethod<dynamic>('stats');
          return [
            for (final item in result ?? const [])
              if (item is Map) Map<String, Object?>.from(item),
          ];
        } catch (_) {
          return const [];
        }
      };
    });

final notificationServiceProvider = Provider<NotificationService>((ref) {
  final service = NotificationService(db: ref.watch(databaseProvider));
  ref.onDispose(service.dispose);
  return service;
});

final calendarSubscriptionServiceProvider =
    Provider<CalendarSubscriptionService>((ref) {
      return CalendarSubscriptionService(ref.watch(databaseProvider));
    });

final windowsReminderServiceProvider = Provider<WindowsReminderService>((ref) {
  final service = WindowsReminderService(
    ref.watch(databaseProvider),
    notificationService: ref.watch(notificationServiceProvider),
  );
  ref.onDispose(() => unawaited(service.stop()));
  return service;
});

final windowServiceProvider = Provider<WindowService>((ref) {
  final service = WindowService();
  ref.onDispose(service.dispose);
  return service;
});

final launchAtStartupServiceProvider = Provider<LaunchAtStartupService>((ref) {
  return LaunchAtStartupService();
});

final undoServiceProvider = Provider<UndoService>((ref) {
  final service = UndoService();
  ref.onDispose(service.dispose);
  return service;
});

final dataExportServiceProvider = Provider<DataExportService>((ref) {
  return DataExportService(
    ref.watch(databaseProvider),
    undo: ref.watch(undoServiceProvider),
    backupEncryption: ref.watch(backupEncryptionServiceProvider),
  );
});

final backupEncryptionServiceProvider = Provider<BackupEncryptionService>((
  ref,
) {
  return BackupEncryptionService();
});

final appLockServiceProvider = Provider<AppLockService>((ref) {
  return AppLockService();
});

final privacyScreenProvider = Provider<PrivacyScreen>((ref) {
  return const MethodChannelPrivacyScreen();
});

final encryptedDiaryServiceProvider = Provider<EncryptedDiaryService>((ref) {
  final export = ref.watch(dataExportServiceProvider);
  return EncryptedDiaryService(
    ref.watch(databaseProvider),
    recoveryBackup: () async {
      await export.createRecoveryBackup();
    },
  );
});

final autoBackupServiceProvider = Provider<AutoBackupService>((ref) {
  return AutoBackupService(
    ref.watch(databaseProvider),
    ref.watch(dataExportServiceProvider),
    attachments: () async => ref.read(attachmentServiceProvider.future),
    backupEncryption: ref.watch(backupEncryptionServiceProvider),
  );
});

/// A failed provider future would otherwise be reused by every retry.
Future<AttachmentStore> loadAttachmentStoreForSync(Ref ref) {
  if (ref.read(attachmentStoreProvider).hasError) {
    ref.invalidate(attachmentStoreProvider);
  }
  return ref.read(attachmentStoreProvider.future);
}

final lanSyncServerProvider = Provider<LanSyncServer>((ref) {
  final service = LanSyncServer(
    ref.watch(databaseProvider),
    blobStoreLoader: () => loadAttachmentStoreForSync(ref),
  );
  ref.onDispose(() => unawaited(service.stop()));
  return service;
});
