package com.locusplanner.app

import android.app.Notification
import android.app.NotificationManager
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Looper
import android.text.SpannableString
import android.text.style.StyleSpan
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.util.ReflectionHelpers
import java.time.Duration
import java.time.ZoneId
import java.util.TimeZone

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class ReminderAndShareRegressionTest {
    private val context: Context get() = RuntimeEnvironment.getApplication()
    private val prefs get() = context.getSharedPreferences("locus_reminders", Context.MODE_PRIVATE)
    private val scheduler get() = context.getSystemService(JobScheduler::class.java)
    private val now get() = System.currentTimeMillis()

    private fun reminder(id: String, at: Long) =
        Reminder(id = id, kind = "event", at = at, title = "Reminder", body = "", entityId = id)

    private fun reminders(vararg values: Reminder) = Reminders.replaceAll(context, values.toList())
    private fun delivered() = JSONObject(prefs.getString("delivered", "{}")!!)
    private fun seedDelivered(value: JSONObject) =
        prefs.edit().putString("delivered", value.toString()).commit()

    @After
    fun resetForeground() {
        ReminderRefillJob.foreground = false
    }

    @Test
    fun appLockKeepsDeliveredRemindersAcrossRepeatedPrivacyInitialization() {
        val manager = context.getSystemService(NotificationManager::class.java)
        val privacy = context.getSharedPreferences("HomeWidgetPreferences", Context.MODE_PRIVATE)
        privacy.edit().putBoolean("hide_titles", false).commit()
        reminders(reminder("posted", now - 1000).copy(title = "Private", body = "Secret"))
        Reminders.fireDue(context)
        val original = manager.activeNotifications.single()
        assertEquals("Private", original.notification.extras.getString(Notification.EXTRA_TITLE))
        privacy.edit().putBoolean("hide_titles", true).commit()
        repeat(2) {
            Reminders.redactQueuedTitles(context)
            val kept = manager.activeNotifications.single()
            assertEquals(original.id, kept.id)
            assertEquals("Locus reminder", kept.notification.extras.getString(Notification.EXTRA_TITLE))
            assertTrue(kept.notification.extras.getCharSequence(Notification.EXTRA_TEXT).isNullOrEmpty())
            assertEquals(original.notification.contentIntent, kept.notification.contentIntent)
            assertTrue(kept.notification.flags and Notification.FLAG_ONLY_ALERT_ONCE != 0)
        }
    }

    @Test
    fun appLockRedactsExistingAndRefilledReminders() {
        val privateItem = reminder("event", now + 60_000).copy(title = "Private title", body = "Secret")
        reminders(privateItem)
        context.getSharedPreferences("HomeWidgetPreferences", Context.MODE_PRIVATE)
            .edit().putBoolean("hide_titles", true).commit()
        Reminders.redactQueuedTitles(context)
        assertEquals("Locus reminder", Reminders.load(context).single().title)
        reminders(privateItem)
        val saved = Reminders.load(context).single()
        assertEquals("", saved.body)
        assertEquals("Locus reminder", saved.title)
        assertEquals(privateItem.at, saved.at)
    }

    @Test
    fun replacementSkipsOnlyDisabledKindsWhenAnAlarmIsLate() {
        val due = now - 2000L
        reminders(reminder("off", due), reminder("on", due).copy(kind = "task"))
        Reminders.replaceAll(context, emptyList(), eventsEnabled = false)
        assertFalse(delivered().has("off"))
        assertTrue(delivered().has("on"))
        reminders(reminder("task", due).copy(kind = "task"))
        Reminders.replaceAll(context, emptyList(), tasksEnabled = false)
        assertFalse(delivered().has("task"))
        assertEquals(1, context.getSystemService(NotificationManager::class.java).activeNotifications.size)
    }

    @Test
    fun simultaneousAlertsWithCollidingHashesStayDistinct() {
        val due = now - 1000L
        val ids = listOf("event:Aa@1234567890000", "event:BB@1234567890000")
        assertEquals(ids.first().hashCode(), ids.last().hashCode())
        reminders(*ids.map { reminder(it, due) }.toTypedArray())
        Reminders.fireDue(context)
        val active = context.getSystemService(NotificationManager::class.java).activeNotifications
        assertEquals(ids.map { "event:$it" }.toSet(), active.map { it.tag }.toSet())
    }

    @Test
    fun twoThousandEntryQueueSurvivesFiringItsHead() {
        val start = now
        val expected = (0 until 2000).map { reminder("r-$it", start + (it + 1) * 60_000L) }
        Reminders.replaceAll(context, expected)
        assertEquals(expected, Reminders.load(context))
        Reminders.fireDue(context, now = expected.first().at)
        val remaining = Reminders.load(context)
        assertEquals(1999, remaining.size)
        assertTrue(expected.drop(1) == remaining)
        assertTrue(delivered().has("r-0"))
    }

    @Test
    fun fireDoesNotRewriteQueueWhenNothingIsDue() {
        reminders(reminder("future", now + 60_000L))
        val stored = prefs.getString("items", null)
        Reminders.fireDue(context)
        assertEquals(stored, prefs.getString("items", null))
        assertEquals(0, delivered().length())
    }

    @Test
    fun fireSuppressesAnAlreadyDeliveredId() {
        val due = now + 60_000L
        reminders(reminder("done", due))
        seedDelivered(JSONObject().put("done", now))
        Reminders.fireDue(context, now = due)
        assertTrue(Reminders.load(context).isEmpty())
        assertFalse(Reminders.stats(context).any { it["outcome"] == "fired" })
    }

    @Test
    fun firePrunesAnExpiredDeliveryRecord() {
        val due = now + 60_000L
        reminders(reminder("due", due))
        seedDelivered(JSONObject().put("old", now - Duration.ofDays(15).toMillis()))
        Reminders.fireDue(context, now = due)
        assertFalse(delivered().has("old"))
        assertTrue(delivered().has("due"))
    }

    @Test
    fun fireKeepsOnlyThe1500NewestDeliveryRecords() {
        val due = now + 60_000L
        reminders(reminder("due", due))
        val history = JSONObject()
        repeat(1500) { history.put("previous-$it", now - 1500 + it) }
        seedDelivered(history)
        Reminders.fireDue(context, now = due)
        assertEquals(1500, delivered().length())
        assertFalse(delivered().has("previous-0"))
        assertTrue(delivered().has("due"))
    }

    @Test
    fun replaceDropsDeliveredIdsAndHonorsTheLatenessBoundary() {
        seedDelivered(JSONObject().put("done", now))
        reminders(
            reminder("done", now + 1000L),
            reminder("accepted", now - 14 * 60_000L),
            reminder("expired", now - 16 * 60_000L),
        )
        assertEquals(listOf("accepted"), Reminders.load(context).map { it.id })
    }

    @Test
    fun replacingForegroundPlanInvalidatesOlderBackgroundGeneration() {
        val generation = Reminders.generation(context)
        assertTrue(ReminderRefillJob.canPublish(context, generation))
        reminders()
        assertEquals(generation + 1, Reminders.generation(context))
        assertFalse(ReminderRefillJob.canPublish(context, generation))
    }

    @Test
    fun onClockChangedRecomputesFloatingEntriesAndKeepsFixedEntries() {
        val original = TimeZone.getDefault()
        try {
            TimeZone.setDefault(TimeZone.getTimeZone("Asia/Kolkata"))
            val fixed = reminder("fixed", now + 60_000L)
            val floating = reminder("floating", now + 120_000L)
                .copy(civilOccurrence = "2037-03-14T09:00:00")
            reminders(fixed, floating)
            Reminders.onClockChanged(context)
            val rearmed = Reminders.load(context).associateBy { it.id }
            assertEquals(fixed, rearmed["fixed"])
            assertEquals(floating.inZone(ZoneId.of("Asia/Kolkata")), rearmed["floating"])
            assertNotNull(scheduler.getPendingJob(7302))
        } finally {
            TimeZone.setDefault(original)
        }
    }

    private fun assertRearmsOnClockAction(action: String) {
        val generation = Reminders.generation(context)
        BootReceiver().onReceive(context, Intent(action))
        assertEquals(generation + 1, Reminders.generation(context))
        assertNotNull(scheduler.getPendingJob(7302))
    }

    @Test fun rebootRearmsThePlan() = assertRearmsOnClockAction(Intent.ACTION_BOOT_COMPLETED)
    @Test fun packageReplacementRearmsThePlan() = assertRearmsOnClockAction(Intent.ACTION_MY_PACKAGE_REPLACED)
    @Test fun clockSetRearmsThePlan() = assertRearmsOnClockAction(Intent.ACTION_TIME_CHANGED)
    @Test fun timezoneChangeRearmsThePlan() = assertRearmsOnClockAction(Intent.ACTION_TIMEZONE_CHANGED)

    @Test
    fun dateChangeFiresDueItemsWithoutChangingGeneration() {
        reminders(reminder("due", now - 1_000L))
        val generation = Reminders.generation(context)
        BootReceiver().onReceive(context, Intent(Intent.ACTION_DATE_CHANGED))
        assertEquals(generation, Reminders.generation(context))
        assertTrue(delivered().has("due"))
    }

    @Test
    fun engineLinkageErrorRetriesAndStopsAfterFiveFailures() {
        val controller = Robolectric.buildService(ReminderRefillJob::class.java).create()
        try {
            val job = controller.get()
            val retries = mutableListOf<Boolean>()
            job.completeJob = { _, retry -> retries.add(retry) }
            job.engineFactory = ReminderRefillJob.EngineFactory { _, _, ready ->
                ready { throw UnsatisfiedLinkError("synthetic test failure") }
            }
            val params = ReflectionHelpers.newInstance(JobParameters::class.java)
            repeat(5) {
                assertTrue(job.onStartJob(params))
                shadowOf(Looper.getMainLooper()).idle()
            }
            assertEquals(listOf(true, true, true, true, false), retries)
            assertFalse(job.onStartJob(params))
            ReminderRefillJob.resetFailures(context)
            assertTrue(job.onStartJob(params))
            shadowOf(Looper.getMainLooper()).idle()
            assertTrue(retries.last())
        } finally {
            controller.destroy()
        }
    }

    @Test
    fun aSuccessfulPublishResetsTheRetryCountButAStalePublishDoesNot() {
        val controller = Robolectric.buildService(ReminderRefillJob::class.java).create()
        try {
            val job = controller.get()
            val completions = mutableListOf<Boolean>()
            job.completeJob = { _, retry -> completions.add(retry) }
            val params = ReflectionHelpers.newInstance(JobParameters::class.java)
            val failedEngine = ReminderRefillJob.EngineFactory { _, _, ready ->
                ready { throw UnsatisfiedLinkError("fixture") }
            }
            fun failAttempt() {
                job.engineFactory = failedEngine
                assertTrue(job.onStartJob(params))
                shadowOf(Looper.getMainLooper()).idle()
                assertTrue(completions.last())
            }
            val reply = object : MethodChannel.Result {
                override fun success(result: Any?) = Unit
                override fun error(code: String, message: String?, details: Any?) = error(code)
                override fun notImplemented() = error("Unexpected channel call")
            }
            val deadline = now + 120_000L
            fun publish(makeStale: Boolean) {
                job.engineFactory = ReminderRefillJob.EngineFactory { _, _, _ -> }
                val generation = Reminders.generation(context)
                assertTrue(job.onStartJob(params))
                if (makeStale) reminders(reminder("foreground", now + 60_000L))
                job.handleRefillCall(params, generation, MethodCall("publish", mapOf(
                    "enabled" to true,
                    "reminders" to emptyList<Map<String, Any?>>(),
                    "refreshBy" to deadline,
                )), reply)
                shadowOf(Looper.getMainLooper()).idle()
                assertFalse(completions.last())
            }

            repeat(4) { failAttempt() }
            publish(makeStale = true)
            assertEquals(listOf("foreground"), Reminders.load(context).map { it.id })
            val failures = context.getSharedPreferences("locus_reminder_refill", Context.MODE_PRIVATE)
            assertEquals(4, failures.getInt("consecutive_failures", 0))
            publish(makeStale = false)
            assertEquals(0, failures.getInt("consecutive_failures", 0))
            assertEquals(deadline, Reminders.refillDeadline(context))
            assertTrue(Reminders.load(context).isEmpty())
            repeat(4) { failAttempt() }
            assertNotNull(scheduler.getPendingJob(7302))
        } finally {
            controller.destroy()
        }
    }

    private fun jobParams(id: Int = 7302): JobParameters =
        ReflectionHelpers.newInstance(JobParameters::class.java).also {
            ReflectionHelpers.setField(it, "jobId", id)
        }

    private fun withRefillJob(run: (ReminderRefillJob) -> Unit) {
        val controller = Robolectric.buildService(ReminderRefillJob::class.java).create()
        try {
            val job = controller.get()
            job.engineFactory = ReminderRefillJob.EngineFactory { _, _, _ -> }
            run(job)
        } finally {
            controller.destroy()
        }
    }

    @Test
    fun repeatedPreemptionWithSeparateParametersDoesNotDisableRefill() = withRefillJob { job ->
        val completions = mutableListOf<Boolean>()
        job.completeJob = { _, retry -> completions.add(retry) }
        repeat(6) {
            assertTrue(job.onStartJob(jobParams()))
            assertTrue(job.onStopJob(jobParams()))
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(46))
        }
        assertTrue(completions.isEmpty())
        assertTrue(job.onStartJob(jobParams()))
        assertTrue(job.onStopJob(jobParams()))
    }

    @Test
    fun preemptionDoesNotCountTowardTheFiveFailureLimit() = withRefillJob { job ->
        val looper = shadowOf(Looper.getMainLooper())
        val retries = mutableListOf<Boolean>()
        job.completeJob = { _, retry -> retries.add(retry) }
        repeat(4) {
            assertTrue(job.onStartJob(jobParams()))
            looper.idleFor(Duration.ofSeconds(45))
        }
        assertTrue(job.onStartJob(jobParams()))
        assertTrue(job.onStopJob(jobParams()))
        assertTrue(job.onStartJob(jobParams()))
        looper.idleFor(Duration.ofSeconds(45))
        assertEquals(listOf(true, true, true, true, false), retries)
        assertFalse(job.onStartJob(jobParams()))
    }

    @Test
    fun stoppingAnUnrelatedJobLeavesTheCurrentTimeoutActive() = withRefillJob { job ->
        val completions = mutableListOf<Boolean>()
        job.completeJob = { _, retry -> completions.add(retry) }
        assertTrue(job.onStartJob(jobParams()))
        assertFalse(job.onStopJob(jobParams(id = 42)))
        shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(45))
        assertEquals(listOf(true), completions)
    }

    @Test
    fun lateInitializationAfterStopCannotResumeAnOldExecution() = withRefillJob { job ->
        val callbacks = mutableListOf<() -> Unit>()
        var created = false
        job.engineFactory = ReminderRefillJob.EngineFactory { _, _, ready ->
            callbacks.add { ready { created = true; error("Stopped execution created an engine") } }
        }
        assertTrue(job.onStartJob(jobParams()))
        assertTrue(job.onStopJob(jobParams()))
        assertTrue(job.onStartJob(jobParams()))
        callbacks.first().invoke()
        assertFalse(created)
        assertTrue(job.onStopJob(jobParams()))
    }

    @Test
    fun foregroundStopDoesNotRequestRetry() = withRefillJob { job ->
        assertTrue(job.onStartJob(jobParams()))
        ReminderRefillJob.foreground = true
        assertFalse(job.onStopJob(jobParams()))
    }

    @Test
    fun disablingRemindersBeforeStopDoesNotRequestRetry() = withRefillJob { job ->
        assertTrue(job.onStartJob(jobParams()))
        Reminders.cancelAll(context, scheduleRefill = false)
        assertFalse(job.onStopJob(jobParams()))
    }

    @Test
    fun processLossArmsAReplacementWithoutOpeningTheApp() {
        val attempt = context.getSharedPreferences("locus_reminder_refill", Context.MODE_PRIVATE)
        Reminders.replaceAll(context, emptyList(), now + 86400000L)
        withRefillJob { job ->
            assertTrue(job.onStartJob(jobParams()))
            assertTrue(requireNotNull(scheduler.getPendingJob(7303)).isPersisted)
            assertTrue(attempt.contains("in_flight_generation"))
            // Simulate service process loss without an onStopJob callback.
        }
        withRefillJob { job ->
            assertFalse(job.onStartJob(jobParams(7303)))
            assertEquals(0L, requireNotNull(scheduler.getPendingJob(7302)).minLatencyMillis)
            assertTrue(job.onStartJob(jobParams()))
            assertEquals(1, attempt.getInt("consecutive_failures", 0))
            assertTrue(job.onStopJob(jobParams()))
            assertNull(scheduler.getPendingJob(7303))
            assertFalse(attempt.contains("in_flight_generation"))
        }
    }

    @Test
    fun recoveryCannotReviveADisabledQueue() = withRefillJob { job ->
        Reminders.replaceAll(context, emptyList(), now + 86400000L)
        assertTrue(job.onStartJob(jobParams()))
        Reminders.cancelAll(context)
        assertNull(scheduler.getPendingJob(7303))
        assertFalse(job.onStartJob(jobParams(7303)))
        assertNull(scheduler.getPendingJob(7302))
    }

    @Test
    fun changedLeadSupersedesLateDeliveryForSameOccurrence() {
        val old = reminder("lead", now - 2000)
        val future = old.copy(at = now + 300000)
        reminders(old, reminder("other", now - 1000))
        reminders(future)
        assertEquals(listOf(future), Reminders.load(context))
        assertFalse(delivered().has("lead"))
        assertTrue(delivered().has("other"))
    }

    @Test
    fun cachePurgeFreesPendingSlots() {
        val ids = org.json.JSONArray(List(ShareIntake.MAX_PENDING) { "purged-$it" })
        context.getSharedPreferences(ShareIntake.PREFS, Context.MODE_PRIVATE)
            .edit().putString(ShareIntake.KEY_PENDING, ids.toString()).commit()
        ShareIntake.sweep(context)
        assertEquals("new text", receive(Intent(Intent.ACTION_SEND)
            .putExtra(Intent.EXTRA_TEXT, "new text"))["text"])
    }

    @Test
    fun unreadableSharesRemainVisibleUntilExplicitDiscard() {
        val dir = java.io.File(context.cacheDir, "share_intake/damaged")
        dir.mkdirs()
        val file = java.io.File(dir, "staged.dat").apply { writeText("retain") }
        context.getSharedPreferences(ShareIntake.PREFS, Context.MODE_PRIVATE)
            .edit().putString(ShareIntake.KEY_PENDING, "[\"damaged\"]").commit()
        for (manifest in listOf(
            null, "{", "{}",
            """{"id":"damaged","files":[{"ordinal":0,"name":"a.txt"}]}""",
            """{"id":"damaged","files":[null],"text":"keep"}""",
            """{"id":"damaged","files":[{"ordinal":0,"path":"/unrelated/0-other"}]}""",
        )) {
            if (manifest != null) java.io.File(dir, "manifest.json").writeText(manifest)
            ShareIntake.sweep(context)
            val rejected = ShareIntake.take(context).single()["rejected"] as List<*>
            assertEquals("damaged_manifest", (rejected.single() as Map<*, *>)["reasonCode"])
            assertEquals("retain", file.readText())
        }
        ShareIntake.complete(context, "damaged")
        assertTrue(ShareIntake.take(context).isEmpty())
    }

    private fun receive(intent: Intent): Map<String, Any?> {
        ShareIntake.handle(context, intent)
        val deadline = System.nanoTime() + Duration.ofSeconds(5).toNanos()
        while (System.nanoTime() < deadline) {
            val item = ShareIntake.take(context).singleOrNull()
            if (item != null) return item
            Thread.sleep(10)
        }
        error("No share manifest was staged")
    }

    private fun rejection(uri: Uri): String? {
        val item = receive(Intent(Intent.ACTION_SEND).setType("text/plain")
            .putExtra(Intent.EXTRA_STREAM, uri))
        val rejected = (item["rejected"] as List<*>).single() as Map<*, *>
        return rejected["reasonCode"] as String?
    }

    @Test fun transportCopiesOfTextAppearOnlyOnce() {
        val intent = Intent(Intent.ACTION_SEND).setType("text/plain")
            .putExtra(Intent.EXTRA_SUBJECT, "List")
            .putExtra(Intent.EXTRA_TEXT, "Buy milk")
        intent.clipData = android.content.ClipData.newPlainText("text", SpannableString("Buy milk")).apply {
            addItem(android.content.ClipData.Item("And bread"))
        }
        assertEquals("List\nBuy milk\nAnd bread", receive(intent)["text"])
    }

    @Test fun taskTimeChangeRetiresOnlyTheOldTaskAlert() {
        val old = Reminder("task:X@1", "task", now - 3000, "Old", "", "X")
        val moved = old.copy(id = "task:X@2", at = now + 3600000)
        val other = old.copy(id = "task:Y@1", entityId = "Y")
        reminders(old, other)
        reminders(moved)
        assertEquals(listOf(moved), Reminders.load(context))
        assertFalse(delivered().has(old.id))
        assertTrue(delivered().has(other.id))
    }

    @Test fun repeatedProcessLossStopsAfterFiveAttempts() {
        Reminders.replaceAll(context, emptyList(), now + 86400000L)
        repeat(6) { index ->
            withRefillJob { job ->
                if (index > 0) job.onStartJob(jobParams(7303))
                assertEquals(index < 5, job.onStartJob(jobParams()))
            }
        }
        assertNull(scheduler.getPendingJob(7303))
    }

    @Test fun fileShareIsRejectedWithReason() =
        assertEquals("unsupported_uri", rejection(Uri.parse("file:///synthetic.txt")))

    @Test fun ownProviderShareIsRejectedWithReason() =
        assertEquals("unsupported_uri", rejection(Uri.parse("content://${context.packageName}.fileprovider/item")))

    @Test
    fun spansDoNotPreventSharedTextFromBeingStaged() {
        val text = SpannableString("Line one\nLine two")
        text.setSpan(StyleSpan(1), 0, 4, 0)
        val item = receive(Intent(Intent.ACTION_SEND).setType("text/plain")
            .putExtra(Intent.EXTRA_TEXT, text as CharSequence))
        assertEquals("Line one\nLine two", item["text"])
    }

    @Test
    fun twentyFirstFileIsRejectedWithoutReadingIt() {
        val uris = ArrayList((0..20).map { Uri.parse("file:///example-$it.txt") })
        val item = receive(Intent(Intent.ACTION_SEND_MULTIPLE).setType("text/plain")
            .putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris))
        val rejected = item["rejected"] as List<*>
        assertEquals("too_many_files", (rejected.last() as Map<*, *>)["reasonCode"])
    }
}
