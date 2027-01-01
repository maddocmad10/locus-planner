import 'dart:async';
import 'dart:io' show SocketException;

import 'package:drift/drift.dart' show Value, Variable;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:uuid/uuid.dart';

import '../../core/db/app_database.dart';
import '../../core/providers/database_provider.dart';
import '../../core/providers/item_navigation_provider.dart';
import '../../core/providers/service_providers.dart';
import '../../core/services/natural_language_quick_add.dart';
import '../../core/services/sync_receipt_store.dart';
import '../../core/services/snapshot_reconciliation_service.dart';
import '../../core/services/sync_tls.dart';
import '../../core/utils/app_clock.dart';
import '../../core/utils/day_math.dart';
import '../../core/utils/md1_plain.dart';
import '../../core/utils/recurrence.dart';
import '../../core/widgets/attachment_strip.dart';
import '../../core/widgets/dispose_with.dart';
import '../../core/widgets/notes_field.dart';
import '../../core/widgets/quick_add_preview.dart';
import '../../core/widgets/user_action_error.dart';
import '../app_lock/presentation/app_lock_gate.dart';
import '../app_lock/presentation/app_lock_settings_card.dart';
import '../settings/presentation/settings_page.dart'
    show DatabaseProtectionCard;
import '../app_lock/providers/app_lock_controller.dart';
import '../diary/data/diary_repository.dart';
import '../events/data/event_repository.dart';
import '../habits/data/habit_repository.dart';
import '../my_day/data/my_day_models.dart';
import '../my_day/providers/my_day_providers.dart';
import '../tasks/data/task_metadata.dart';
import '../tasks/data/task_repository.dart';
import 'data/mobile_reminder_service.dart';
import 'data/mobile_sync_client.dart';
import 'data/mobile_sync_status.dart';
import 'data/reminder_platform.dart';
import '../../core/reminders/floating_time.dart';
import 'data/share_intake_importer.dart';
import 'data/share_intake_service.dart';
import 'data/today_agenda.dart';
import 'data/today_widget_service.dart';
import 'pair_scanner_page.dart';

part 'presentation/mobile_today_tab.dart';
part 'presentation/mobile_task_picker_sheet.dart';
part 'presentation/mobile_event_dialog.dart';
part 'presentation/mobile_tasks_screen.dart';
part 'presentation/mobile_task_dialog.dart';
part 'presentation/mobile_diary_screen.dart';
part 'presentation/mobile_sync_screen.dart';
part 'presentation/mobile_reminders_card.dart';
part 'presentation/mobile_quick_capture_sheet.dart';
part 'presentation/mobile_habits_tab.dart';
part 'presentation/mobile_search_page.dart';
part 'presentation/mobile_sync_status_card.dart';
part 'presentation/mobile_reconciliation_dialog.dart';
part 'presentation/mobile_share_intake_card.dart';

final _mobileEventsProvider = StreamProvider<List<Event>>((ref) {
  return ref.watch(databaseProvider).watchAllEvents();
});
final _mobileDiaryProvider = StreamProvider<List<DiaryEntry>>((ref) {
  return ref.watch(diaryRepositoryProvider).watchAll();
});

/// The day shown by the phone's Today tab. Null follows the real today so the
/// screen moves on after midnight.
final agendaDayProvider = StateProvider<DateTime?>((ref) => null);

/// Number of My Day items per day in the next 14 days, used by the Upcoming
/// list. The key is the `YYYY-MM-DD` plan key.
final mobileUpcomingPlanDaysProvider = FutureProvider.autoDispose
    .family<Map<String, int>, DateTime>((ref, from) async {
      final db = ref.watch(databaseProvider);
      final to = DayMath.addDays(from, 13);
      final rows = await db
          .customSelect(
            'SELECT p.day_key, COUNT(i.id) AS item_count '
            'FROM daily_plans p '
            'LEFT JOIN daily_plan_items i ON i.plan_id = p.id '
            'WHERE p.day_key >= ? AND p.day_key <= ? '
            'GROUP BY p.day_key',
            variables: [
              Variable.withString(myDayKey(from)),
              Variable.withString(myDayKey(to)),
            ],
          )
          .get();
      return {
        for (final row in rows)
          row.read<String>('day_key'): row.read<int>('item_count'),
      };
    });

/// Habit logs per day in the next 14 days, so the Upcoming list also shows a
/// day whose only entry is a habit tick.
final mobileUpcomingHabitDaysProvider = FutureProvider.autoDispose
    .family<Map<String, int>, DateTime>((ref, from) async {
      final db = ref.watch(databaseProvider);
      final to = DayMath.addDays(from, 14);
      final rows = await db
          .customSelect(
            'SELECT date, COUNT(*) AS habit_count '
            'FROM habit_logs WHERE date >= ? AND date < ? '
            'AND completed = 1 GROUP BY date',
            variables: [Variable.withDateTime(from), Variable.withDateTime(to)],
          )
          .get();
      return {
        for (final row in rows)
          myDayKey(
            DateTime.fromMillisecondsSinceEpoch(row.read<int>('date') * 1000),
          ): row.read<int>(
            'habit_count',
          ),
      };
    });

class LocusMobileApp extends StatelessWidget {
  const LocusMobileApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Locus Planner',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF5269A8)),
      useMaterial3: true,
    ),
    home: const _MobileHome(),
    builder: (context, child) =>
        AppLockGate(child: child ?? const SizedBox.shrink()),
  );
}

class _MobileHome extends ConsumerStatefulWidget {
  const _MobileHome();

  @override
  ConsumerState<_MobileHome> createState() => _MobileHomeState();
}

class _MobileHomeState extends ConsumerState<_MobileHome>
    with WidgetsBindingObserver {
  /// A phone that is not on the home network, or a desktop that is switched
  /// off, would otherwise be retried (and wait for a timeout) every time the
  /// app is opened.
  static const _autoSyncInterval = Duration(minutes: 1);

  int _index = 0;
  bool _syncing = false;
  DateTime? _lastAutoAttempt;
  late final MobileReminderService _reminders;
  StreamSubscription<String>? _tabSubscription;
  StreamSubscription<ItemTarget>? _targetSubscription;
  StreamSubscription<List<ShareIntake>>? _shareSubscription;
  Timer? _widgetUpdateTimer;
  ItemTarget? _pendingTarget;
  final Set<String> _activeShareIntakes = <String>{};
  List<ShareIntakeIssue> _shareIssues = const [];
  final _shareDrain = ShareIntakeDrain();
  Future<ShareIntakeImporter>? _shareImporterFuture;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Event reminders follow the events table, so they also pick up rows that
    // a sync brings in.
    _reminders = ref.read(mobileReminderServiceProvider)..start();
    _tabSubscription = ref.read(reminderPlatformProvider).requestedTabs.listen((
      tab,
    ) {
      if (tab == 'tasks' && mounted) setState(() => _index = 1);
      if (tab == 'quick_capture' && mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_quickCapture());
        });
      }
    });
    _targetSubscription = ref
        .read(reminderPlatformProvider)
        .requestedTargets
        .listen(_activateTarget);
    _shareSubscription = ref
        .read(shareIntakeServiceProvider)
        .pendingIntakes
        // Drain the native queue instead of trusting only the event payload,
        // so a share delivered while the app was running is not imported a
        // second time by the next resume.
        .listen((_) => unawaited(_importSharedFiles()));
    // Opening the app is the moment the user expects to see current data.
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      unawaited(_autoSync());
      unawaited(ref.read(todayWidgetServiceProvider).update());
      final tab = await ref.read(reminderPlatformProvider).launchTab();
      if (tab == 'tasks' && mounted) setState(() => _index = 1);
      if (tab == 'quick_capture' && mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) unawaited(_quickCapture());
        });
      }
      final target = await ref.read(reminderPlatformProvider).launchTarget();
      if (target != null) _activateTarget(target);
      unawaited(_importSharedFiles());
    });
  }

  /// Routes a typed target through app-lock handling. The page that owns the
  /// kind consumes the request and opens its editor.
  void _activateTarget(ItemTarget target) {
    final lock = ref.read(appLockControllerProvider).valueOrNull;
    if (lock == null || lock.locked) {
      _pendingTarget = target;
      return;
    }
    if (!mounted) return;
    setState(() => _index = target.kind == ItemKind.task ? 1 : 0);
    ref.read(itemOpenRequestProvider.notifier).publish(target);
  }

  Future<ShareIntakeImporter> _shareImporterForUse() {
    final existing = _shareImporterFuture;
    if (existing != null) return existing;
    final future = _createShareImporter();
    _shareImporterFuture = future;
    return future;
  }

  Future<ShareIntakeImporter> _createShareImporter() async {
    try {
      final db = ref.read(databaseProvider);
      final attachments = await ref.read(attachmentServiceProvider.future);
      final importer = ShareIntakeImporter(
        db: db,
        attachments: DatabaseShareAttachmentRepository(
          db: db,
          attachments: attachments,
        ),
        createTask:
            ({
              required String id,
              required String title,
              required String? notes,
            }) async {
              await ref
                  .read(taskRepositoryProvider)
                  .add(id: id, title: title, notes: notes);
            },
      );
      return importer;
    } catch (_) {
      _shareImporterFuture = null;
      rethrow;
    }
  }

  bool get _canImportShares {
    if (!mounted) return false;
    final lock = ref.read(appLockControllerProvider);
    return !lock.isLoading &&
        !lock.hasError &&
        lock.valueOrNull?.locked == false;
  }

  Future<void> _importSharedFiles() {
    if (!_canImportShares) return Future.value();
    return _shareDrain.run(() async {
      if (_canImportShares) await _runShareImport();
    });
  }

  Future<void> _runShareImport() async {
    final service = ref.read(shareIntakeServiceProvider);
    final intakes = await service.takeIntakes();
    if (intakes.isEmpty) {
      if (mounted && _shareIssues.isNotEmpty) {
        setState(() => _shareIssues = const []);
      }
      return;
    }
    if (!mounted) return;
    final ShareIntakeImporter importer;
    try {
      importer = await _shareImporterForUse();
    } catch (error) {
      debugPrint('Shared files could not be prepared: $error');
      if (mounted) _message('Shared files could not be prepared.');
      return;
    }
    final issues = <ShareIntakeIssue>[];
    var createdTasks = 0;
    var importedFiles = 0;
    var fresh = false;
    for (final intake in intakes) {
      if (!_canImportShares) break;
      if (!_activeShareIntakes.add(intake.id)) continue;
      try {
        if (intake.rejected.any(
          (item) => item.reasonCode == 'damaged_manifest',
        )) {
          issues.add(
            ShareIntakeIssue(
              intakeId: intake.id,
              title: intake.title,
              ordinal: 0,
              attachmentId: '',
              name: intake.title,
              status: ShareFileStatus.permanentlyRejected,
              reason: intake.rejected.first.reason,
              reasonCode: 'damaged_manifest',
            ),
          );
          continue;
        }
        final result = await importer.importIntake(intake);
        issues.addAll(result.issues);
        if (result.taskCreated && result.taskKept) createdTasks++;
        importedFiles += result.importedFiles;
        if (!result.replayed) fresh = true;
        // Acknowledge native cleanup only after every file is terminal and the
        // user has seen any permanent rejection. A crash before this call
        // replays the completed state harmlessly.
        if (result.acknowledgeNative) await service.complete(intake.id);
      } catch (error) {
        // The durable rows are the source of truth; keep the intake pending so
        // the next launch retries the same id and shows the file.
        issues.add(
          ShareIntakeIssue(
            intakeId: intake.id,
            title: intake.title,
            ordinal: -1,
            attachmentId: '',
            name: intake.title,
            status: ShareFileStatus.retryable,
            reason: '$error',
            reasonCode: 'import_failed',
          ),
        );
      } finally {
        _activeShareIntakes.remove(intake.id);
      }
    }
    if (!mounted) return;
    setState(() {
      _shareIssues = issues;
      if (createdTasks > 0 || importedFiles > 0) _index = 1;
    });
    if (!fresh) {
      // An idempotent replay only refreshes the durable issues card.
      return;
    }
    final parts = <String>[
      if (createdTasks > 0)
        '$createdTasks shared item${createdTasks == 1 ? '' : 's'} added to Tasks',
      if (importedFiles > 0)
        '$importedFiles file${importedFiles == 1 ? '' : 's'} attached',
      if (issues.isNotEmpty)
        '${issues.length} item${issues.length == 1 ? '' : 's'} need attention',
    ];
    if (parts.isEmpty) return;
    _message(parts.join(' · '));
    for (final issue in issues.take(3)) {
      _message('${issue.name}: ${issue.label}');
    }
  }

  Future<void> _retryShareIssues() async {
    await _importSharedFiles();
  }

  Future<void> _discardShareIssue(ShareIntakeIssue issue) async {
    if (!_activeShareIntakes.add(issue.intakeId)) {
      _message('This share is still importing. Try again shortly.');
      return;
    }
    try {
      final importer = await _shareImporterForUse();
      final completed =
          issue.reasonCode == 'damaged_manifest' ||
          await importer.discardFile(issue.intakeId, issue.ordinal);
      if (completed) {
        await ref.read(shareIntakeServiceProvider).complete(issue.intakeId);
      } else if (issue.ordinal < 0 ||
          (await importer.issuesFor(
            issue.intakeId,
          )).any((item) => item.ordinal == issue.ordinal)) {
        throw StateError('The share is still pending.');
      }
      if (!mounted) return;
      setState(() {
        _shareIssues = [
          for (final current in _shareIssues)
            if (current.intakeId != issue.intakeId ||
                current.ordinal != issue.ordinal)
              current,
        ];
      });
      _message('Discarded ${issue.name}.');
    } catch (error) {
      if (mounted) _message('Could not discard the file: $error');
    } finally {
      _activeShareIntakes.remove(issue.intakeId);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _widgetUpdateTimer?.cancel();
    unawaited(_tabSubscription?.cancel());
    unawaited(_targetSubscription?.cancel());
    unawaited(_shareSubscription?.cancel());
    unawaited(_reminders.stop());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      // Moves the window of upcoming reminders forward.
      unawaited(_reminders.refresh());
      unawaited(_autoSync());
      unawaited(ref.read(todayWidgetServiceProvider).update());
      unawaited(_importSharedFiles());
    }
  }

  /// Coalesces database stream changes into one widget refresh.
  void _scheduleWidgetUpdate() {
    _widgetUpdateTimer?.cancel();
    _widgetUpdateTimer = Timer(const Duration(seconds: 1), () {
      if (mounted) {
        unawaited(ref.read(todayWidgetServiceProvider).update());
      }
    });
  }

  /// Syncs quietly when the app is opened or returns to the foreground, if the
  /// phone is paired and has not synced in the last minute. Failures are not
  /// shown: being away from the desktop is normal, and the Sync tab still
  /// reports problems when the user syncs by hand.
  Future<void> _autoSync() async {
    if (_syncing || !mounted) return;
    final now = AppClock.now();
    final last = _lastAutoAttempt;
    if (last != null &&
        !now.isBefore(last) &&
        now.difference(last) < _autoSyncInterval) {
      return;
    }
    _lastAutoAttempt = now;
    setState(() => _syncing = true);
    try {
      await ref
          .read(mobileSyncClientProvider)
          .syncIfDue(minInterval: _autoSyncInterval);
    } catch (_) {
      // Quiet by design; see above.
    } finally {
      if (mounted) {
        ref.invalidate(mobileSyncStatusProvider);
        setState(() => _syncing = false);
      }
    }
  }

  Future<void> _syncNow() async {
    if (_syncing) return;
    setState(() => _syncing = true);
    try {
      final result = await ref.read(mobileSyncClientProvider).syncNow();
      if (mounted) _message(result);
    } on SocketException {
      if (mounted) {
        _message(
          'Could not reach the desktop. Check that both devices are on '
          'the same trusted Wi-Fi, Locus is running with sync on, '
          'and the Windows network profile is Private.',
        );
      }
    } on TimeoutException {
      if (mounted) {
        _message(
          'The desktop timed out. Check Wi-Fi, desktop sync and the Windows '
          'Private-network firewall settings.',
        );
      }
    } catch (error) {
      if (mounted) _message('Sync failed: $error');
    } finally {
      if (mounted) {
        ref.invalidate(mobileSyncStatusProvider);
        setState(() => _syncing = false);
      }
    }
  }

  void _message(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _quickCapture() async {
    final selected = ref.read(agendaDayProvider);
    final now = AppClock.now();
    final day = selected == null ? now : DayMath.dateOnly(selected);
    final sameDay = DayMath.calendarDaysBetween(now, day) == 0;
    final start = sameDay ? now : DateTime(day.year, day.month, day.day, 9);
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _QuickCaptureSheet(initialStart: start),
    );
    if (saved == true && mounted) {
      _message(
        'Saved on this device. It will sync when you next open the app, '
        'or tap Sync now.',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<AsyncValue<AppLockState>>(appLockControllerProvider, (
      previous,
      next,
    ) {
      final lock = next.valueOrNull;
      if (previous?.valueOrNull?.enabled != lock?.enabled) {
        unawaited(ref.read(todayWidgetServiceProvider).update());
        unawaited(_reminders.refresh());
      }
      if (lock == null || lock.locked) return;
      if (previous?.valueOrNull?.locked != false) {
        unawaited(_importSharedFiles());
      }
      final pending = _pendingTarget;
      if (pending != null) {
        _pendingTarget = null;
        _activateTarget(pending);
      }
    });
    ref.listen(_mobileEventsProvider, (_, _) => _scheduleWidgetUpdate());
    ref.listen(tasksStreamProvider, (_, _) => _scheduleWidgetUpdate());
    ref.listen(habitsStreamProvider, (_, _) => _scheduleWidgetUpdate());
    ref.listen(
      habitLogsForDayProvider(DayMath.dateOnly(AppClock.now())),
      (_, _) => _scheduleWidgetUpdate(),
    );
    final pages = <Widget>[
      _TodayScreen(onSync: _syncing ? null : _syncNow),
      const _TasksScreen(),
      const _DiaryScreen(),
      _SyncScreen(
        syncing: _syncing,
        onSync: _syncNow,
        shareIssues: _shareIssues,
        onRetryShares: _retryShareIssues,
        onDiscardShare: _discardShareIssue,
      ),
    ];
    return Scaffold(
      appBar: AppBar(
        title: const Text('Locus'),
        actions: [
          IconButton(
            tooltip: 'Search',
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => _MobileSearchPage(
                    onOpenTask: (task) {
                      _activateTarget(
                        ItemTarget(kind: ItemKind.task, id: task.id),
                      );
                    },
                    onOpenEvent: (event) {
                      _activateTarget(
                        ItemTarget(kind: ItemKind.event, id: event.id),
                      );
                    },
                  ),
                ),
              );
            },
            icon: const Icon(Icons.search),
          ),
          IconButton(
            tooltip: 'Quick capture',
            onPressed: _quickCapture,
            icon: const Icon(Icons.add_circle_outline),
          ),
          if (_index == 3)
            IconButton(
              tooltip: 'Sync now',
              onPressed: _syncing ? null : _syncNow,
              icon: _syncing
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.sync),
            ),
        ],
      ),
      body: IndexedStack(index: _index, children: pages),
      floatingActionButton: _index == 0 || _index == 1
          ? FloatingActionButton(
              onPressed: _quickCapture,
              child: const Icon(Icons.add),
            )
          : null,
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index,
        onDestinationSelected: (value) => setState(() => _index = value),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.today_outlined),
            selectedIcon: Icon(Icons.today),
            label: 'Today',
          ),
          NavigationDestination(
            icon: Icon(Icons.checklist_outlined),
            selectedIcon: Icon(Icons.checklist),
            label: 'Tasks',
          ),
          NavigationDestination(
            icon: Icon(Icons.book_outlined),
            selectedIcon: Icon(Icons.book),
            label: 'Diary',
          ),
          NavigationDestination(
            icon: Icon(Icons.sync_outlined),
            selectedIcon: Icon(Icons.sync),
            label: 'Sync',
          ),
        ],
      ),
    );
  }
}
