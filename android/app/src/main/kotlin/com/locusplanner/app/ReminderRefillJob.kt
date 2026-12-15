package com.locusplanner.app

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import android.util.Log
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel

/** Replans from the app database when Android gives us background time. */
class ReminderRefillJob : JobService() {
    private val main = Handler(Looper.getMainLooper())
    private var active: JobParameters? = null
    private var engine: FlutterEngine? = null
    private var channel: MethodChannel? = null
    private val timeout = Runnable { finish(retry = true) }

    override fun onStartJob(params: JobParameters): Boolean {
        if (foreground || Reminders.refillDeadline(this) == null) return false
        active = params
        val generation = Reminders.generation(this)
        main.postDelayed(timeout, 45_000L)
        val loader = FlutterInjector.instance().flutterLoader()
        try {
            loader.startInitialization(applicationContext)
            loader.ensureInitializationCompleteAsync(applicationContext, null, main) {
                if (active != params) return@ensureInitializationCompleteAsync
                try {
                    val flutter = FlutterEngine(applicationContext)
                    engine = flutter
                    channel = MethodChannel(flutter.dartExecutor.binaryMessenger, CHANNEL)
                        .also { pipe ->
                            pipe.setMethodCallHandler { call, result ->
                                if (active != params) {
                                    result.success(null)
                                    return@setMethodCallHandler
                                }
                                if (call.method == "defer") {
                                    result.success(null)
                                    main.post { if (active == params) finish(retry = true) }
                                    return@setMethodCallHandler
                                }
                                if (call.method != "publish") {
                                    result.notImplemented()
                                    return@setMethodCallHandler
                                }
                                var applied = false
                                var retry = false
                                try {
                                    // Foreground updates or a clock change win over an
                                    // in-flight plan using an earlier database snapshot.
                                    if (!foreground && Reminders.generation(this) == generation) {
                                        if (call.argument<Boolean>("enabled") == true) {
                                            val items = call.argument<List<Map<String, Any?>>>("reminders").orEmpty()
                                            Reminders.replaceAll(
                                                this, items.map(Reminder::fromChannel),
                                                call.argument<Number>("refreshBy")?.toLong(),
                                                scheduleRefill = false,
                                            )
                                        } else {
                                            Reminders.cancelAll(this, scheduleRefill = false)
                                        }
                                        applied = true
                                    }
                                } catch (error: RuntimeException) {
                                    Log.w(TAG, "Reminder plan could not be published")
                                    retry = true
                                }
                                result.success(null)
                                main.post {
                                    if (active == params) {
                                        finish(retry)
                                        if (applied) {
                                            Log.i(TAG, "Reminder plan refreshed")
                                            schedule(this, replace = true)
                                        }
                                    }
                                }
                            }
                        }
                    flutter.dartExecutor.executeDartEntrypoint(
                        DartExecutor.DartEntrypoint(
                            loader.findAppBundlePath(), "reminderBackgroundMain",
                        ),
                    )
                } catch (error: RuntimeException) {
                    Log.w(TAG, "Reminder engine could not start")
                    finish(retry = true)
                }
            }
        } catch (error: RuntimeException) {
            main.post { if (active == params) finish(retry = true) }
        }
        return true
    }

    private fun finish(retry: Boolean) {
        val params = active ?: return
        release()
        jobFinished(params, retry)
    }

    private fun release() {
        active = null
        main.removeCallbacks(timeout)
        channel?.setMethodCallHandler(null)
        channel = null
        engine?.destroy()
        engine = null
    }

    override fun onStopJob(params: JobParameters): Boolean {
        if (active != params) return false
        release()
        return !foreground && Reminders.refillDeadline(this) != null
    }

    companion object {
        private const val TAG = "ReminderRefillJob"
        private const val CHANNEL = "locus_planner/reminder_refill"
        private const val ID = 7302
        private const val HOUR = 3_600_000L
        internal var foreground = false

        fun schedule(context: Context, immediate: Boolean = false, replace: Boolean = false) {
            val scheduler = context.getSystemService(JobScheduler::class.java) ?: return
            val deadline = Reminders.refillDeadline(context)
            if (deadline == null || (deadline == 0L && !immediate)) {
                scheduler.cancel(ID)
                return
            }
            val now = System.currentTimeMillis()
            val remaining = (deadline - now).coerceAtLeast(0L)
            val delay = if (immediate) 0L else
                (remaining - minOf(6 * HOUR, remaining / 2)).coerceAtLeast(60_000L)
            val eta = now + delay
            val pending = scheduler.getPendingJob(ID)
            if (!immediate && !replace && pending != null &&
                kotlin.math.abs(pending.extras.getLong("eta") - eta) < 300_000L
            ) return
            try {
                scheduler.schedule(
                    JobInfo.Builder(ID, ComponentName(context, ReminderRefillJob::class.java))
                        .setPersisted(true)
                        .setMinimumLatency(delay)
                        .setBackoffCriteria(15 * 60_000L, JobInfo.BACKOFF_POLICY_EXPONENTIAL)
                        .setExtras(PersistableBundle().apply { putLong("eta", eta) })
                        .build(),
                )
            } catch (error: IllegalStateException) {
                Log.w(TAG, "Android deferred reminder refill scheduling")
            }
        }
    }
}
