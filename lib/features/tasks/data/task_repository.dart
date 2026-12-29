import 'dart:async';

import 'package:drift/drift.dart' show Value, Variable;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/db/app_database.dart';
import '../../../core/models/reminder_kind.dart';
import '../../../core/providers/database_provider.dart';
import '../../../core/providers/service_providers.dart';
import '../../../core/reminders/reminder_identity.dart';
import '../../../core/reminders/floating_time.dart';
import '../../../core/services/notification_service.dart';
import '../../../core/services/undo_service.dart';
import '../../../core/utils/app_clock.dart';
import '../../../core/utils/completion_slot.dart';
import '../../events/data/reminder_inbox_service.dart';
import 'task_metadata.dart';

final taskRepositoryProvider = Provider<TaskRepository>((ref) {
  final repository = TaskRepository(
    ref.watch(databaseProvider),
    ref.watch(undoServiceProvider),
    ref.watch(notificationServiceProvider),
  );
  repository.onLateTaskReminder = (taskId, title, reminderAt) {
    // Read lazily: the inbox itself depends on tasks only through the
    // dialog's Mark done action, so there is no construction cycle.
    unawaited(
      ref
          .read(reminderInboxServiceProvider)
          .rememberMissedTask(
            taskId: taskId,
            title: title,
            reminderAt: reminderAt,
            owner: 'app',
            degraded: true,
          ),
    );
  };
  return repository;
});

final tasksStreamProvider = StreamProvider<List<TodoItem>>((ref) {
  return ref.watch(taskRepositoryProvider).watchAll();
});

/// Application-facing task API. Keeping database details here makes it
/// possible to add project filters, ordering, sync, or conflict handling
/// without coupling the Tasks screen to Drift.
class TaskRepository {
  /// [notifications] is optional so tests and headless callers can construct a
  /// repository without the native notifier.
  TaskRepository(this._db, this._undo, [this._notifications]);

  final AppDatabase _db;
  final UndoService _undo;
  final NotificationService? _notifications;
  void Function(String taskId, String title, DateTime reminderAt)?
  onLateTaskReminder;

  Stream<List<TodoItem>> watchAll() => _db.watchAllTodoItems();

  /// Completion history, newest first, for the task editor and My Day.
  Future<List<TodoCompletion>> completionsFor(String todoId) =>
      _db.todoCompletionsFor(todoId);

  /// Creates a to-do and returns its id. Callers that only need the side
  /// effect can ignore the result; My Day uses it to plan the new task.
  Future<String> add({
    String? id,
    required String title,
    String? notes,
    String notesFormat = 'plain',
    DateTime? startDate,
    DateTime? dueDate,
    TaskPriority priority = TaskPriority.none,
    Iterable<String> tags = const [],
    String? recurrenceRule,
    String? recurrenceSpec,
    String? parentId,
    String? projectId,
    DateTime? reminderAt,
    String? dueKind,
    String? dueDateKey,
    String? undatedGeneration,
  }) async {
    final kind =
        dueKind ??
        (dueDate == null && recurrenceSpec != null
            ? CompletionSlot.undated
            : CompletionSlot.inferKind(dueDate));
    final dateKey =
        dueDateKey ??
        (kind == CompletionSlot.dateOnly && dueDate != null
            ? CompletionSlot.civilDateKeyFromFields(dueDate)
            : null);
    final storedDue = CompletionSlot.dueFor(
      kind: kind,
      due: dueDate,
      dateKey: dateKey,
    );
    final generation =
        undatedGeneration ??
        (kind == CompletionSlot.undated
            ? CompletionSlot.newGeneration()
            : null);
    final todoId = await _db.addTodoItem(
      title,
      storedDue,
      id: id,
      notes: notes,
      notesFormat: notesFormat,
      startDate: startDate,
      priority: priority.value,
      tags: TaskTags.encode(tags),
      recurrenceRule: recurrenceRule,
      recurrenceSpec: recurrenceSpec,
      parentId: parentId,
      projectId: projectId,
      reminderAt: reminderAt,
      dueKind: kind,
      dueDateKey: dateKey,
      undatedGeneration: generation,
    );
    final created = await _db.getTodoItem(todoId);
    if (created != null) await _scheduleReminder(created);
    return todoId;
  }

  Future<void> update({
    required String id,
    required String title,
    String? notes,
    String notesFormat = 'plain',
    DateTime? startDate,
    DateTime? dueDate,
    TaskPriority priority = TaskPriority.none,
    Iterable<String> tags = const [],
    String? recurrenceRule,
    String? recurrenceSpec,
    String? parentId,
    String? projectId,
    DateTime? reminderAt,
    String? dueKind,
    String? dueDateKey,
    String? undatedGeneration,
    bool dueEdited = false,
    bool reminderEdited = false,
  }) async {
    final cycle = await _db.wouldCreateTodoCycle(id, parentId);
    if (cycle) {
      throw ArgumentError('A task cannot be nested inside its own subtask.');
    }
    final existing = await _db.getTodoItem(id);
    // An undated after-completion series stores only a projected due moment
    // after it advances. Editing the title must not reinterpret that
    // projection as a timed occurrence and drop the series back to `instant`.
    final keepsUndatedSeries =
        existing?.dueKind == CompletionSlot.undated &&
        dueDateKey == null &&
        recurrenceSpec != null &&
        recurrenceSpec.isNotEmpty;
    final preserveDue =
        !dueEdited &&
        existing != null &&
        dueKind == null &&
        dueDateKey == null &&
        (dueDate == existing.dueDate || dueDate == existing.effectiveDueDate) &&
        (existing.dueKind != CompletionSlot.undated ||
            existing.recurrenceSpec == recurrenceSpec);
    final kind = preserveDue
        ? existing.dueKind
        : dueKind ??
              (keepsUndatedSeries && !dueEdited
                  ? CompletionSlot.undated
                  : dueDate == null && recurrenceSpec != null
                  ? CompletionSlot.undated
                  : CompletionSlot.inferKind(dueDate));
    final dateKey = preserveDue
        ? existing.dueDateKey
        : dueDateKey ??
              (kind == CompletionSlot.dateOnly && dueDate != null
                  ? CompletionSlot.civilDateKeyFromFields(dueDate)
                  : null);
    final storedDue = preserveDue
        ? existing.dueDate
        : CompletionSlot.dueFor(kind: kind, due: dueDate, dateKey: dateKey);
    final generation = preserveDue
        ? existing.undatedGeneration
        : undatedGeneration ??
              (kind == CompletionSlot.undated
                  ? existing?.undatedGeneration ??
                        CompletionSlot.newGeneration()
                  : null);
    await _db.updateTodoItem(
      id: id,
      title: title,
      notes: notes,
      notesFormat: notesFormat,
      startDate: startDate,
      dueDate: storedDue,
      priority: priority.value,
      tags: TaskTags.encode(tags),
      recurrenceRule: recurrenceRule,
      recurrenceSpec: recurrenceSpec,
      parentId: parentId,
      projectId: projectId,
      reminderAt: reminderAt,
      floatingReminder: reminderEdited
          ? Value(FloatingTime.capture(reminderAt))
          : const Value.absent(),
      dueKind: kind,
      dueDateKey: dateKey,
      undatedGeneration: generation,
    );
    final updated = await _db.getTodoItem(id);
    if (updated != null) {
      _cancelReminderFor(existing, forgetOsOwned: false);
      await _scheduleReminder(updated);
    }
  }

  /// Stable key for the scheduled slot being completed. `due_kind` decides
  /// whether the slot is a civil date, a UTC instant or an undated generation.
  static String occurrenceKeyFor(TodoItem task) => CompletionSlot.keyFor(
    taskId: task.id,
    kind: task.dueKind,
    due: task.dueDate,
    dateKey: task.dueDateKey,
    generation: task.undatedGeneration,
  );

  static String completionIdFor(String todoId, String occurrenceKey) =>
      CompletionSlot.completionIdFor(todoId, occurrenceKey);

  /// Completes a plain task, or advances a repeating one to its next due date.
  /// The returned date is the new due date when the task repeated.
  Future<DateTime?> toggle(String id, bool completed) async {
    final task = await _db.getTodoItem(id);
    if (task == null) return null;

    if (!completed) {
      await _db.toggleTodoItem(id, false);
      _cancelReminderFor(task);
      await _scheduleReminder(task.copyWith(completed: false));
      return null;
    }

    // One completion instant supplies both identity/evidence and the successor
    // calculation. The helper is pure, so a replay cannot move the civil result
    // by reading the device clock a second time.
    final completedAt = AppClock.now();
    final advance = advanceTaskOccurrence(
      taskId: task.id,
      slotKind: task.dueKind,
      slotDateKey: task.dueDateKey,
      slotDue: task.dueDate,
      slotGeneration: task.undatedGeneration,
      recurrenceRule: task.recurrenceRule,
      recurrenceSpec: task.recurrenceSpec,
      completedAt: completedAt,
      completedDateKey: CompletionSlot.civilDateKey(completedAt),
    );
    final nextDue = advance?.due;
    if (advance == null) {
      await _db.toggleTodoItem(id, true);
      _cancelReminderFor(task);
      return null;
    }
    _cancelReminderFor(task);
    final slotKey = advance.completedOccurrenceKey;

    // Move the reminder with the due date so a repeating task keeps its lead
    // time instead of firing at the previous occurrence's moment.
    final shift = task.dueDate == null || nextDue == null
        ? Duration.zero
        : nextDue.difference(task.dueDate!);
    final storedReminder = task.reminderAt;
    final civilReminder = storedReminder == null
        ? null
        : FloatingTime.civilFor(storedReminder, task.floatingReminder);
    final DateTime? reminderAt;
    if (civilReminder == null) {
      reminderAt = storedReminder?.toUtc().add(shift);
    } else {
      final civilShift = task.dueDate == null || nextDue == null
          ? Duration.zero
          : DateTime.parse(
              '${FloatingTime.civil(nextDue.toLocal())}Z',
            ).difference(
              DateTime.parse(
                '${FloatingTime.civil(task.effectiveDueDate!.toLocal())}Z',
              ),
            );
      final civil = DateTime.parse('${civilReminder}Z').add(civilShift);
      reminderAt = FloatingTime.localFromCivil(FloatingTime.civil(civil));
    }
    // The due-date advance and its history row must commit together: a crash
    // between them would either lose the completion or show the task as done
    // twice.
    late final String completionId;
    await _db.transaction(() async {
      await _db.updateTodoItem(
        id: task.id,
        title: task.title,
        notes: task.notes,
        notesFormat: task.notesFormat,
        startDate: task.startDate,
        dueDate: nextDue,
        priority: task.priority,
        tags: task.tags,
        recurrenceRule: task.recurrenceRule,
        recurrenceSpec: task.recurrenceSpec,
        parentId: task.parentId,
        projectId: task.projectId,
        reminderAt: reminderAt,
        dueKind: advance.kind,
        dueDateKey: advance.dueDateKey,
        undatedGeneration: advance.generation,
      );
      completionId = await _db.addTodoCompletion(
        id: completionIdFor(task.id, slotKey),
        todoId: task.id,
        occurrenceKey: slotKey,
        occurrenceDue: task.dueDate,
        completedAt: completedAt,
        slotKind: task.dueKind,
        slotDate: task.dueDateKey,
        slotGeneration: task.undatedGeneration,
      );
    });
    _undo.offer(
      label: 'to-do completion',
      restore: () async {
        _notifications?.cancelOccurrence(ReminderKind.task, task.id);
        await _db.transaction(() async {
          await _db.deleteTodoCompletion(completionId);
          await _db.updateTodoItem(
            id: task.id,
            title: task.title,
            notes: task.notes,
            notesFormat: task.notesFormat,
            startDate: task.startDate,
            dueDate: task.dueDate,
            priority: task.priority,
            tags: task.tags,
            recurrenceRule: task.recurrenceRule,
            recurrenceSpec: task.recurrenceSpec,
            parentId: task.parentId,
            projectId: task.projectId,
            reminderAt: task.reminderAt,
            floatingReminder: Value(task.floatingReminder),
            dueKind: task.dueKind,
            dueDateKey: task.dueDateKey,
            undatedGeneration: task.undatedGeneration,
          );
        });
        await _scheduleReminder(task);
      },
    );
    final updated = await _db.getTodoItem(id);
    if (updated != null) await _scheduleReminder(updated);
    return nextDue;
  }

  Future<void> delete(String id) async {
    final descendants = await _db.getTodoDescendants(id);
    await _db.deleteTodoItem(id);
    _notifications?.cancelOccurrence(ReminderKind.task, id);
    for (final task in descendants) {
      _notifications?.cancelOccurrence(ReminderKind.task, task.id);
    }
  }

  /// Capture the whole cascade while the task and its dependent rows still
  /// belong to the same database snapshot. Both mobile and desktop use it.
  Future<Future<void> Function()> deleteForUndo(TodoItem task) async {
    final snapshot = await _db.transaction(() async {
      final root = await _db.getTodoItem(task.id);
      if (root == null) throw StateError('This task was already deleted.');
      final tasks = [root, ...await _db.getTodoDescendants(task.id)];
      final ids = tasks.map((row) => row.id).toList();
      final items = await (_db.select(
        _db.dailyPlanItems,
      )..where((t) => t.todoItemId.isIn(ids))).get();
      final blocks = await (_db.select(
        _db.taskScheduleBlocks,
      )..where((t) => t.todoItemId.isIn(ids))).get();
      final completions = await (_db.select(
        _db.todoCompletions,
      )..where((t) => t.todoId.isIn(ids))).get();
      final attachments = await (_db.select(
        _db.attachments,
      )..where((t) => t.todoId.isIn(ids))).get();
      final aliases = await _db
          .customSelect(
            'SELECT * FROM todo_completion_aliases WHERE todo_id IN (${List.filled(ids.length, '?').join(',')})',
            variables: ids.map(Variable.withString).toList(),
          )
          .get();
      await _db.deleteTodoItem(root.id);
      return (
        tasks: tasks,
        items: items,
        blocks: blocks,
        completions: completions,
        attachments: attachments,
        aliases: aliases,
      );
    });
    for (final task in snapshot.tasks) {
      _notifications?.cancelOccurrence(ReminderKind.task, task.id);
    }
    return () async {
      await _db.transaction(() async {
        await _db.batch((batch) {
          batch.insertAll(_db.todoItems, snapshot.tasks);
          batch.insertAll(_db.dailyPlanItems, snapshot.items);
          batch.insertAll(_db.taskScheduleBlocks, snapshot.blocks);
          batch.insertAll(_db.todoCompletions, snapshot.completions);
          batch.insertAll(_db.attachments, snapshot.attachments);
        });
        for (final alias in snapshot.aliases) {
          await _db.customStatement(
            'INSERT INTO todo_completion_aliases (alias_id, canonical_id, todo_id, created_at) VALUES (?, ?, ?, ?)',
            [
              alias.read<String>('alias_id'),
              alias.read<String>('canonical_id'),
              alias.read<String>('todo_id'),
              alias.read<int>('created_at'),
            ],
          );
        }
      });
      for (final task in snapshot.tasks) {
        await _scheduleReminder(task);
      }
    };
  }

  Future<void> deleteWithUndo(TodoItem task) async {
    _undo.offer(label: 'task', restore: await deleteForUndo(task));
  }

  Future<void> restore(TodoItem task) async {
    await _db.into(_db.todoItems).insert(task);
    await _scheduleReminder(task);
  }

  /// Rebuilds in-memory task reminders after startup, import or a sync batch.
  /// Occurrences Windows confirmed are skipped so one occurrence has one owner.
  Future<void> restoreAllReminders({
    Set<String> osConfirmedIds = const {},
  }) async {
    final notifications = _notifications;
    if (notifications == null) return;
    notifications.cancelAllTaskReminders();
    final tasks = await _db.watchAllTodoItems().first;
    for (final task in tasks) {
      await _scheduleReminder(task, osConfirmedIds: osConfirmedIds);
    }
  }

  /// Re-arms only the to-dos named by a sync batch. The desktop can receive
  /// large batches; cancelling and rebuilding every task reminder makes the
  /// sync wait on work that did not change.
  Future<void> rescheduleReminders(
    Iterable<String> taskIds, {
    Set<String> osConfirmedIds = const {},
  }) async {
    final notifications = _notifications;
    if (notifications == null) return;
    for (final id in taskIds) {
      notifications.cancelOccurrence(ReminderKind.task, id);
      final task = await _db.getTodoItem(id);
      if (task != null) {
        await _scheduleReminder(task, osConfirmedIds: osConfirmedIds);
      }
    }
  }

  /// Cancels the legacy entity key, the canonical occurrence key and the
  /// hashed OS fallback for this task's current reminder.
  void _cancelReminderFor(TodoItem? task, {bool forgetOsOwned = true}) {
    final notifications = _notifications;
    if (task == null || notifications == null) return;
    final reminder = TaskSchedule.reminderTime(task);
    if (reminder == null) {
      notifications.cancelOccurrence(
        ReminderKind.task,
        task.id,
        forgetOsOwned: forgetOsOwned,
      );
      return;
    }
    final occurrence = ReminderOccurrence(
      kind: ReminderKind.task,
      entityId: task.id,
      occurrenceStart: reminder,
    );
    notifications.cancelOccurrence(
      ReminderKind.task,
      task.id,
      keys: [occurrence.key],
      stableIds: [occurrence.stableId],
      forgetOsOwned: forgetOsOwned,
    );
  }

  Future<void> _scheduleReminder(
    TodoItem task, {
    Set<String> osConfirmedIds = const {},
  }) async {
    final notifications = _notifications;
    if (notifications == null) return;
    final reminder = TaskSchedule.pendingReminder(task, AppClock.now());
    if (reminder == null) {
      notifications.cancelOccurrence(ReminderKind.task, task.id);
      return;
    }
    final occurrence = ReminderOccurrence(
      kind: ReminderKind.task,
      entityId: task.id,
      occurrenceStart: reminder,
    );
    final stableId = occurrence.stableId;
    if (osConfirmedIds.contains(stableId) ||
        NotificationService.isOsOwnedId(stableId)) {
      notifications.cancelReminderId(occurrence.key);
      notifications.cancelReminderId(stableId);
      return;
    }
    await notifications.scheduleTaskReminder(
      taskId: task.id,
      reminderId: occurrence.key,
      stableId: stableId,
      title: task.title,
      scheduledTime: reminder,
      onSkippedLate: onLateTaskReminder == null
          ? null
          : () async {
              onLateTaskReminder!(task.id, task.title, reminder);
            },
    );
  }
}
