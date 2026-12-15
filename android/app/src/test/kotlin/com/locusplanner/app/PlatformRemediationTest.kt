package com.locusplanner.app

import android.content.Context
import android.app.job.JobScheduler
import android.net.Uri
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import java.time.Instant
import java.time.ZoneId

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class PlatformRemediationTest {
    private val context: Context get() = RuntimeEnvironment.getApplication()

    @Test
    fun shareAcceptsOnlyExternalContentUris() {
        assertFalse(ShareIntake.canReadSharedUri(context, Uri.parse("file:///share.txt")))
        assertFalse(ShareIntake.canReadSharedUri(context, Uri.parse("https://example.com/share")))
        assertFalse(ShareIntake.canReadSharedUri(context, Uri.parse("content://0@provider/item")))
        assertFalse(ShareIntake.canReadSharedUri(
            context, Uri.parse("content://${context.packageName}.fileprovider/item"),
        ))
        assertTrue(ShareIntake.canReadSharedUri(context, Uri.parse("content://other.provider/item")))
    }

    @Test
    fun reminderQueueOrdersPendingItemsAndDiscardsStaleEntries() {
        val now = System.currentTimeMillis()
        fun reminder(id: String, at: Long) = Reminder(
            id = id, kind = "event", at = at, title = "Reminder", body = "", entityId = id,
        )
        Reminders.replaceAll(
            context,
            listOf(
                reminder("later", now + 120_000),
                reminder("stale", now - 3_600_000),
                reminder("earlier", now + 60_000),
            ),
        )
        assertEquals(listOf("earlier", "later"), Reminders.load(context).map { it.id })
    }

    @Test
    fun civilRemindersMoveAcrossZonesAndHandleDaylightSaving() {
        val reminder = Reminder(
            id = "event-1", kind = "event", at = 1_000, title = "Reminder",
            body = "", entityId = "event-1", civilOccurrence = "2027-03-14T02:15:00",
            leadMinutes = 15,
        )
        val newYork = ZoneId.of("America/New_York")
        val kolkata = ZoneId.of("Asia/Kolkata")
        assertEquals(Instant.parse("2027-03-14T07:00:00Z").toEpochMilli(), reminder.inZone(newYork).at)
        assertEquals(Instant.parse("2027-03-13T20:30:00Z").toEpochMilli(), reminder.inZone(kolkata).at)
        val overlap = reminder.copy(civilOccurrence = "2027-11-07T01:30:00", leadMinutes = 0)
        assertEquals(Instant.parse("2027-11-07T05:30:00Z").toEpochMilli(), overlap.inZone(newYork).at)
        assertEquals(1_000L, reminder.copy(civilOccurrence = null).inZone(kolkata).at)
    }

    @Test
    fun queueDeadlineSchedulesPersistentRefillAndDisablingCancelsIt() {
        val scheduler = context.getSystemService(JobScheduler::class.java)
        Reminders.replaceAll(context, emptyList(), System.currentTimeMillis() + 24 * 3_600_000)
        val job = scheduler.allPendingJobs.single()
        assertEquals(ReminderRefillJob::class.java.name, job.service.className)
        assertTrue(job.isPersisted)
        assertTrue(job.minLatencyMillis > 0)
        Reminders.cancelAll(context)
        assertTrue(scheduler.allPendingJobs.isEmpty())
    }
}
