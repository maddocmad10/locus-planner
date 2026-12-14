package com.locusplanner.app

import android.content.Context
import android.net.Uri
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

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
}
