package com.locusplanner.app

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.os.Build
import org.json.JSONArray
import org.json.JSONObject
import java.time.DateTimeException
import java.time.LocalDateTime
import java.time.ZoneId

/** One notification to show at [at], in epoch milliseconds. */
data class Reminder(
    val id: String,
    val kind: String,
    val at: Long,
    val title: String,
    val body: String,
    val entityId: String,
    val civilOccurrence: String? = null,
    val leadMinutes: Int = 0,
) {
    fun inZone(zone: ZoneId): Reminder {
        val civil = civilOccurrence ?: return this
        return try {
            val occurrence = LocalDateTime.parse(civil).atZone(zone).toInstant()
            copy(at = occurrence.minusSeconds(leadMinutes * 60L).toEpochMilli())
        } catch (error: DateTimeException) {
            this
        }
    }

    companion object {
        fun fromChannel(raw: Map<String, Any?>) = Reminder(
            id = raw["id"] as String,
            kind = (raw["kind"] as String?) ?: "event",
            at = (raw["at"] as Number).toLong(),
            title = raw["title"] as String,
            body = raw["body"] as String,
            entityId = (raw["entityId"] as String?) ?: "",
            civilOccurrence = raw["civilOccurrence"] as? String,
            leadMinutes = (raw["leadMinutes"] as? Number)?.toInt() ?: 0,
        ).inZone(ZoneId.systemDefault())
    }
}

/**
 * Event reminders that work while the app is closed.
 *
 * The Dart side computes the upcoming reminders (it knows how events recur)
 * and hands over the whole list with [replaceAll]. The list is stored here and
 * a single alarm is kept armed for the earliest entry; when it fires, every
 * due entry is shown and the alarm moves on to the next one. One alarm at a
 * time keeps well inside Android's limits on alarms per app, and because the
 * list is stored, [fireDue] can rebuild everything after a reboot without the
 * Flutter engine.
 */
object Reminders {
    const val CHANNEL_ID = "event_reminders"

    private const val PREFS = "locus_reminders"
    private const val KEY_ITEMS = "items"
    private const val KEY_STATS = "stats"
    private const val KEY_EXACT_ENABLED = "exact_enabled"
    private const val KEY_REFRESH_BY = "refresh_by"
    private const val KEY_REFRESH_NOTICE_SENT = "refresh_notice_sent"
    private const val KEY_ENABLED = "plan_enabled"
    private const val KEY_GENERATION = "plan_generation"
    private const val KEY_DELIVERED = "delivered"
    private const val ALARM_REQUEST_CODE = 7301
    private const val MAX_STATS = 200

    /** Same rule as the desktop app: a reminder over 15 minutes late is skipped. */
    private const val MAX_LATENESS_MS = 15 * 60 * 1000L

    private fun hideTitles(context: Context) =
        context.getSharedPreferences("HomeWidgetPreferences", Context.MODE_PRIVATE)
            .getBoolean("hide_titles", false)

    internal fun redactQueuedTitles(context: Context) {
        // Also cover a background refill racing the privacy change.
        if (!hideTitles(context)) return
        val items = load(context)
        if (items.isNotEmpty()) save(context, items)
        val manager = context.getSystemService(NotificationManager::class.java)
        // setSecure also runs on cold starts. Keep delivered alerts actionable
        // and replace sensitive content only once, without another sound.
        for (active in manager.activeNotifications) {
            val old = active.notification
            if (old.category != Notification.CATEGORY_REMINDER) continue
            if (old.extras.getCharSequence(Notification.EXTRA_TITLE)?.toString() == "Locus reminder" &&
                old.extras.getCharSequence(Notification.EXTRA_TEXT).isNullOrEmpty()) continue
            val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                Notification.Builder(context, old.channelId ?: CHANNEL_ID)
            } else {
                @Suppress("DEPRECATION")
                Notification.Builder(context)
            }
            val redacted = builder.setSmallIcon(R.drawable.ic_stat_reminder)
                .setContentTitle("Locus reminder")
                .setContentText("")
                .setCategory(Notification.CATEGORY_REMINDER)
                .setWhen(old.`when`)
                .setContentIntent(old.contentIntent)
                .setOnlyAlertOnce(true)
                .setAutoCancel(true)
                .build()
            try {
                manager.notify(active.tag, active.id, redacted)
            } catch (_: SecurityException) {
                // Permission may have been revoked since the original post.
                manager.cancel(active.tag, active.id)
            }
        }
    }

    fun load(context: Context): List<Reminder> {
        val raw = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getString(KEY_ITEMS, null) ?: return emptyList()
        return try {
            val array = JSONArray(raw)
            (0 until array.length()).map { index ->
                val item = array.getJSONObject(index)
                Reminder(
                    id = item.getString("id"),
                    kind = item.optString("kind", "event"),
                    at = item.getLong("at"),
                    title = item.getString("title"),
                    body = item.getString("body"),
                    entityId = item.optString("entityId", ""),
                    civilOccurrence = item.optString("civilOccurrence").ifEmpty { null },
                    leadMinutes = item.optInt("leadMinutes"),
                )
            }
        } catch (e: Exception) {
            emptyList()
        }
    }

    private fun save(
        context: Context,
        items: List<Reminder>,
        refreshBy: Long? = null,
        enabled: Boolean = true,
    ) {
        val array = JSONArray()
        val hidden = hideTitles(context)
        for (item in items) {
            array.put(
                JSONObject()
                    .put("id", item.id)
                    .put("kind", item.kind)
                    .put("at", item.at)
                    .put("title", if (hidden) "Locus reminder" else item.title)
                    .put("body", if (hidden) "" else item.body)
                    .put("entityId", item.entityId)
                    .put("civilOccurrence", item.civilOccurrence)
                    .put("leadMinutes", item.leadMinutes),
            )
        }
        // commit(), not apply(): this can run in a receiver whose process may
        // be stopped right after it returns.
        val edit = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_ITEMS, array.toString())
        if (refreshBy != null) {
            edit.putLong(KEY_REFRESH_BY, refreshBy)
                .putBoolean(KEY_ENABLED, enabled)
                .putLong(KEY_GENERATION, generation(context) + 1)
                .remove(KEY_REFRESH_NOTICE_SENT)
        }
        edit.commit()
    }

    /** Replaces every pending reminder with [items] and re-arms the alarm. */
    fun replaceAll(
        context: Context,
        items: List<Reminder>,
        refreshBy: Long? = null,
        scheduleRefill: Boolean = true,
        eventsEnabled: Boolean = true,
        tasksEnabled: Boolean = true,
    ) {
        // A reminder that is due but whose alarm was late must not be lost
        // just because the app was opened and sent a fresh list that no longer
        // contains it.
        // A lead-time edit retains the occurrence ID. Do not deliver the
        // superseded time and consume the new reminder's delivery token.
        val planningTime = System.currentTimeMillis()
        fireDue(
            context, notifyRefresh = false, now = planningTime,
            eventsEnabled = eventsEnabled, tasksEnabled = tasksEnabled,
            rescheduled = items.filter { it.at > planningTime }.mapTo(hashSetOf()) { it.id },
            // A task has one active reminder. Moving it also changes its ID.
            movedTasks = items.filter {
                it.kind == "task" && it.at > planningTime && it.entityId.isNotBlank()
            }.mapTo(hashSetOf()) { it.entityId },
        )
        val now = System.currentTimeMillis()
        val delivered = delivered(context, now)
        val kept = items.filter {
            now - it.at <= MAX_LATENESS_MS && !delivered.has(it.id)
        }.sortedBy { it.at }
        save(context, kept, refreshBy ?: 0L)
        if ((context.applicationInfo.flags and android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0) {
            android.util.Log.d("LocusReminders", "Queue size: ${kept.size}")
        }
        recordStat(
            context,
            kind = "batch",
            outcome = "scheduled",
            minutesLate = 0,
            alarmType = if (exactRemindersEnabled(context)) "exact" else "approximate",
            count = kept.size,
        )
        schedule(context)
        if (scheduleRefill) ReminderRefillJob.schedule(context)
    }

    fun cancelAll(context: Context, scheduleRefill: Boolean = true) {
        save(context, emptyList(), 0L, enabled = false)
        schedule(context)
        if (scheduleRefill) ReminderRefillJob.schedule(context)
    }

    fun generation(context: Context): Long =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getLong(KEY_GENERATION, 0L)

    fun refillDeadline(context: Context): Long? {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (!prefs.getBoolean(KEY_ENABLED, true)) return null
        return prefs.getLong(KEY_REFRESH_BY, 0L)
    }

    fun onClockChanged(context: Context) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit().putLong(KEY_GENERATION, generation(context) + 1).commit()
        val zone = ZoneId.systemDefault()
        save(context, load(context).map { it.inZone(zone) })
        fireDue(context, notifyRefresh = false)
        ReminderRefillJob.schedule(context, immediate = true)
    }

    /**
     * Shows every reminder that is due (skipping any more than 15 minutes
     * late), removes them from the list and arms the alarm for the next one.
     * Also the way back after a reboot or an app update, when alarms are gone.
     */
    internal fun fireDue(
        context: Context,
        notifyRefresh: Boolean = true,
        now: Long = System.currentTimeMillis(),
        eventsEnabled: Boolean = true,
        tasksEnabled: Boolean = true,
        rescheduled: Set<String> = emptySet(),
        movedTasks: Set<String> = emptySet(),
    ) {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val delivered = delivered(context, now)
        val (due, upcoming) = load(context).partition { it.at <= now }
        if (due.isNotEmpty()) save(context, upcoming)
        val alarmType = if (exactRemindersEnabled(context)) "exact" else "approximate"
        val stats = ArrayDeque<JSONObject>()
        for (reminder in due) {
            if (reminder.id in rescheduled || (reminder.kind == "task" && reminder.entityId in movedTasks)) continue
            if ((reminder.kind == "event" && !eventsEnabled) ||
                (reminder.kind == "task" && !tasksEnabled)
            ) continue
            val lateness = now - reminder.at
            val minutesLate = (lateness / 60_000L).toInt().coerceAtLeast(0)
            if (delivered.has(reminder.id)) continue
            val fired = lateness <= MAX_LATENESS_MS
            if (fired) {
                show(context, reminder)
                delivered.put(reminder.id, now)
            }
            if (stats.size == MAX_STATS) stats.removeFirst()
            stats.addLast(stat(reminder.kind, if (fired) "fired" else "skipped_late", minutesLate, alarmType))
        }
        if (due.isNotEmpty()) {
            val newest = delivered.keys().asSequence().sortedByDescending { delivered.getLong(it) }
                .take(1500)
            val bounded = JSONObject()
            newest.forEach { bounded.put(it, delivered.getLong(it)) }
            prefs.edit().putString(KEY_DELIVERED, bounded.toString()).commit()
            recordStats(context, stats)
        }
        if (notifyRefresh && needsRefresh(context) &&
            !prefs.getBoolean(KEY_REFRESH_NOTICE_SENT, false)
        ) {
            show(context, Reminder(
                id = "refresh", kind = "maintenance", at = now,
                title = "Refresh Locus reminders",
                body = "Open Locus to schedule reminders beyond the current window.",
                entityId = "",
            ))
            prefs.edit().putBoolean(KEY_REFRESH_NOTICE_SENT, true).commit()
        }
        schedule(context)
    }

    private fun delivered(context: Context, now: Long): JSONObject {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val recent = JSONObject()
        val stored = try {
            JSONObject(prefs.getString(KEY_DELIVERED, "{}") ?: "{}")
        } catch (error: org.json.JSONException) {
            return recent
        }
        for (id in stored.keys()) {
            val at = stored.optLong(id, 0L)
            if (now - at <= 14 * 24 * 60 * 60 * 1000L) recent.put(id, at)
        }
        return recent
    }

    fun needsRefresh(context: Context): Boolean {
        val refreshBy = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getLong(KEY_REFRESH_BY, 0L)
        return refreshBy > 0 && refreshBy <= System.currentTimeMillis()
    }

    /** Content-free delivery statistics for the diagnostics ZIP. */
    fun stats(context: Context): List<Map<String, Any?>> {
        val raw = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getString(KEY_STATS, null) ?: return emptyList()
        return try {
            val array = JSONArray(raw)
            (0 until array.length()).map { index ->
                val item = array.getJSONObject(index)
                mapOf(
                    "at" to item.optLong("at", 0L),
                    "kind" to item.optString("kind", "unknown"),
                    "outcome" to item.optString("outcome", "unknown"),
                    "minutesLate" to item.optInt("minutesLate", 0),
                    "alarmType" to item.optString("alarmType", "unknown"),
                    "count" to item.optInt("count", 1),
                )
            }
        } catch (e: Exception) {
            emptyList()
        }
    }

    private fun recordStat(
        context: Context,
        kind: String,
        outcome: String,
        minutesLate: Int,
        alarmType: String,
        count: Int = 1,
    ) = recordStats(context, listOf(stat(kind, outcome, minutesLate, alarmType, count)))

    private fun stat(
        kind: String,
        outcome: String,
        minutesLate: Int,
        alarmType: String,
        count: Int = 1,
    ): JSONObject = JSONObject()
        .put("at", System.currentTimeMillis())
        .put("kind", kind)
        .put("outcome", outcome)
        .put("minutesLate", minutesLate)
        .put("alarmType", alarmType)
        .put("count", count)

    private fun recordStats(context: Context, stats: Collection<JSONObject>) {
        if (stats.isEmpty()) return
        try {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val raw = prefs.getString(KEY_STATS, null)
            val array = if (raw == null) JSONArray() else JSONArray(raw)
            while (array.length() + stats.size > MAX_STATS) array.remove(0)
            stats.forEach { array.put(it) }
            prefs.edit().putString(KEY_STATS, array.toString()).commit()
        } catch (_: Exception) {
            // Diagnostics must never break reminder delivery.
        }
    }

    /** Arms one alarm for the earliest stored reminder, or none if empty. */
    private fun schedule(context: Context) {
        val alarms = context.getSystemService(Context.ALARM_SERVICE) as AlarmManager
        val pending = alarmIntent(context)
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val refreshBy = prefs.getLong(KEY_REFRESH_BY, 0L)
            .takeIf { it > 0 && !prefs.getBoolean(KEY_REFRESH_NOTICE_SENT, false) }
        val next = listOfNotNull(load(context).minOfOrNull { it.at }, refreshBy).minOrNull()
        if (next == null) {
            alarms.cancel(pending)
            return
        }
        try {
            if (canScheduleExact(context, alarms)) {
                alarms.setExactAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, next, pending)
            } else {
                alarms.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, next, pending)
            }
        } catch (e: SecurityException) {
            // Exact alarms were revoked between the check and the call.
            alarms.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, next, pending)
        }
    }

    /** The user can prefer approximate alarms, even when the OS permits exact. */
    fun exactRemindersEnabled(context: Context): Boolean =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getBoolean(KEY_EXACT_ENABLED, true)

    fun setExactRemindersEnabled(context: Context, enabled: Boolean) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_EXACT_ENABLED, enabled)
            .commit()
        schedule(context)
    }

    /** Android 12/12L makes exact alarms a permission the user can withdraw. */
    fun systemAllowsExact(alarms: AlarmManager): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.S || alarms.canScheduleExactAlarms()

    fun canScheduleExact(context: Context, alarms: AlarmManager): Boolean =
        systemAllowsExact(alarms) && exactRemindersEnabled(context)

    private fun alarmIntent(context: Context): PendingIntent =
        PendingIntent.getBroadcast(
            context,
            ALARM_REQUEST_CODE,
            Intent(context, ReminderReceiver::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

    private fun show(context: Context, reminder: Reminder) {
        val manager =
            context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "Event reminders",
                NotificationManager.IMPORTANCE_HIGH,
            )
            channel.description = "Alerts shortly before your planner events start."
            manager.createNotificationChannel(channel)
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(context, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context).setPriority(Notification.PRIORITY_HIGH)
        }
        val hidden = hideTitles(context) && reminder.kind != "maintenance"
        builder
            .setSmallIcon(R.drawable.ic_stat_reminder)
            .setContentTitle(if (hidden) "Locus reminder" else reminder.title)
            .setContentText(if (hidden) "" else reminder.body)
            .setCategory(Notification.CATEGORY_REMINDER)
            .setAutoCancel(true)
        // Tapping the notification opens the app. Tasks open the Tasks tab.
        context.packageManager.getLaunchIntentForPackage(context.packageName)?.let { launch ->
            // Categories participate in PendingIntent identity. Extras alone do not.
            launch.addCategory("com.locusplanner.reminder.${reminder.kind}:${reminder.id}")
            launch.putExtra(
                "locus.open_tab",
                if (reminder.kind == "task") "tasks" else "today",
            )
            if (reminder.entityId.isNotEmpty()) {
                launch.putExtra("locus.open_kind", reminder.kind)
                launch.putExtra("locus.open_id", reminder.entityId)
            }
            builder.setContentIntent(
                PendingIntent.getActivity(
                    context,
                    0,
                    launch,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                ),
            )
        }
        // Without the notification permission (Android 13+) this is a no-op.
        manager.notify("${reminder.kind}:${reminder.id}", 0, builder.build())
    }
}
