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
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** Replans from the app database when Android gives us background time. */
class ReminderRefillJob : JobService() {
    internal fun interface EngineFactory {
        fun initialize(context: Context, main: Handler, ready: (() -> Pair<String, FlutterEngine>) -> Unit)
    }

    private val main = Handler(Looper.getMainLooper())
    private var active: JobParameters? = null
    private var engine: FlutterEngine? = null
    private var channel: MethodChannel? = null
    private val timeout = Runnable { finish(retry = true) }
    internal var completeJob: (JobParameters, Boolean) -> Unit = ::jobFinished
    internal var engineFactory = EngineFactory { context, handler, ready ->
        val loader = FlutterInjector.instance().flutterLoader()
        loader.startInitialization(context)
        loader.ensureInitializationCompleteAsync(context, null, handler) {
            // Resolve the bundle path while inside the caller's catch boundary.
            ready {
                // This isolate only resolves the app directory, unlocks the
                // database and reads SQLite. Avoid loading camera, scanner,
                // picker, sharing and other UI plugins on a cold job.
                val bundle = loader.findAppBundlePath()
                val flutter = FlutterEngine(context, null, false)
                try {
                    flutter.plugins.add(com.github.dart_lang.jni.JniPlugin())
                    flutter.plugins.add(com.github.dart_lang.jni_flutter.JniFlutterPlugin())
                    flutter.plugins.add(com.it_nomads.fluttersecurestorage.FlutterSecureStoragePlugin())
                    flutter.plugins.add(eu.simonbinder.sqlite3_flutter_libs.Sqlite3FlutterLibsPlugin())
                    bundle to flutter
                } catch (error: Throwable) {
                    flutter.destroy()
                    throw error
                }
            }
        }
    }

    override fun onStartJob(params: JobParameters): Boolean {
        // A killed process never reaches onStopJob or the in-process timeout.
        // A separate JobScheduler ID survives that loss. If Android retried the
        // original job first, both paths converge on the same attempt marker.
        if (params.jobId == RECOVERY_ID) {
            if (!foreground && active == null && preferences(this).contains(IN_FLIGHT)) {
                val stale = preferences(this).getLong(IN_FLIGHT, -1) != Reminders.generation(this)
                if (stale) clearAttempt(this) else Log.i(TAG, "Retrying interrupted refill")
                schedule(this, immediate = !stale, replace = true)
            }
            return false
        }
        if (active != null) return false
        if (foreground || Reminders.refillDeadline(this) == null ||
            failures(this) >= MAX_FAILURES
        ) return false
        val generation = Reminders.generation(this)
        val prefs = preferences(this)
        if (prefs.getLong(IN_FLIGHT, -1) == generation && !recordFailure(this)) {
            clearAttempt(this)
            return false
        }
        active = params
        prefs.edit().putLong(IN_FLIGHT, generation).commit()
        armRecovery(this)
        main.postDelayed(timeout, 45_000L)
        try {
            engineFactory.initialize(applicationContext, main) ready@{ create ->
                if (active != params) return@ready
                try {
                    val (bundlePath, flutter) = create()
                    engine = flutter
                    channel = MethodChannel(flutter.dartExecutor.binaryMessenger, CHANNEL)
                        .also { pipe ->
                            pipe.setMethodCallHandler { call, result ->
                                handleRefillCall(params, generation, call, result)
                            }
                        }
                    flutter.dartExecutor.executeDartEntrypoint(
                        DartExecutor.DartEntrypoint(
                            bundlePath, "reminderBackgroundMain",
                        ),
                    )
                } catch (error: Throwable) {
                    deferFailure(params, error)
                }
            }
        } catch (error: Throwable) {
            deferFailure(params, error)
        }
        return true
    }

    internal fun handleRefillCall(
        params: JobParameters,
        generation: Long,
        call: MethodCall,
        result: MethodChannel.Result,
    ) {
        if (active != params) {
            result.success(null)
            return
        }
        if (call.method == "defer") {
            result.success(null)
            main.post { if (active == params) finish(retry = true) }
            return
        }
        if (call.method != "publish") {
            result.notImplemented()
            return
        }
        var applied = false
        var retry = false
        try {
            // Foreground updates or a clock change win over an
            // in-flight plan using an earlier database snapshot.
            if (canPublish(this, generation)) {
                if (call.argument<Boolean>("enabled") == true) {
                    val items = call.argument<List<Map<String, Any?>>>("reminders").orEmpty()
                    Reminders.replaceAll(
                        this, items.map(Reminder::fromChannel),
                        call.argument<Number>("refreshBy")?.toLong(),
                        scheduleRefill = false,
                        eventsEnabled = call.argument<Boolean>("eventsEnabled") ?: true,
                        tasksEnabled = call.argument<Boolean>("tasksEnabled") ?: true,
                    )
                } else {
                    Reminders.cancelAll(this, scheduleRefill = false)
                }
                applied = true
            }
        } catch (error: Throwable) {
            logFailure(error)
            retry = true
        }
        result.success(null)
        main.post {
            if (active == params) {
                if (applied) preferences(this).edit().remove(FAILURES).commit()
                finish(retry, applied)
                if (applied) Log.i(TAG, "Reminder plan refreshed")
            }
        }
    }

    private fun finish(retry: Boolean, applied: Boolean = false) {
        val params = active ?: return
        release()
        completeJob(params, retry && recordFailure(this))
        if (applied) schedule(this, replace = true)
        clearAttempt(this)
    }

    private fun deferFailure(params: JobParameters, error: Throwable) {
        logFailure(error)
        main.post { if (active == params) finish(retry = true) }
    }

    private fun release() {
        active = null
        main.removeCallbacks(timeout)
        val previousChannel = channel.also { channel = null }
        val previousEngine = engine.also { engine = null }
        try {
            previousChannel?.setMethodCallHandler(null)
        } catch (error: Throwable) {
            logFailure(error)
        }
        try {
            previousEngine?.destroy()
        } catch (error: Throwable) {
            logFailure(error)
        }
    }

    override fun onStopJob(params: JobParameters): Boolean {
        // JobScheduler parcels start and stop parameters in separate calls.
        if (active?.jobId != params.jobId) return false
        release()
        clearAttempt(this)
        return !foreground && Reminders.refillDeadline(this) != null
    }

    companion object {
        private const val TAG = "ReminderRefillJob"
        private const val CHANNEL = "locus_planner/reminder_refill"
        private const val ID = 7302
        private const val RECOVERY_ID = 7303
        private const val IN_FLIGHT = "in_flight_generation"
        private const val MAX_FAILURES = 5
        private const val FAILURES = "consecutive_failures"
        private const val HOUR = 3_600_000L
        internal var foreground = false

        internal fun canPublish(context: Context, generation: Long): Boolean =
            !foreground && Reminders.generation(context) == generation

        private fun logFailure(error: Throwable) {
            Log.w(TAG, error.javaClass.simpleName)
        }

        private fun preferences(context: Context) =
            context.getSharedPreferences("locus_reminder_refill", Context.MODE_PRIVATE)

        private fun failures(context: Context) = preferences(context).getInt(FAILURES, 0)

        private fun recordFailure(context: Context): Boolean {
            val count = (failures(context) + 1).coerceAtMost(MAX_FAILURES)
            preferences(context).edit().putInt(FAILURES, count).commit()
            return count < MAX_FAILURES
        }

        private fun armRecovery(context: Context) {
            val scheduler = context.getSystemService(JobScheduler::class.java) ?: return
            try {
                val result = scheduler.schedule(
                    JobInfo.Builder(RECOVERY_ID, ComponentName(context, ReminderRefillJob::class.java))
                        .setPersisted(true)
                        .setMinimumLatency(90_000L)
                        .setOverrideDeadline(180_000L)
                        .build(),
                )
                if (result == JobScheduler.RESULT_SUCCESS) {
                    Log.i(TAG, "Refill recovery armed")
                } else {
                    Log.w(TAG, "Recovery job not accepted")
                }
            } catch (_: IllegalStateException) {
                Log.w(TAG, "Android deferred scheduling refill recovery")
            }
        }

        private fun clearAttempt(context: Context) {
            preferences(context).edit().remove(IN_FLIGHT).commit()
            context.getSystemService(JobScheduler::class.java)?.cancel(RECOVERY_ID)
        }

        internal fun resetFailures(context: Context) {
            clearAttempt(context)
            preferences(context).edit().remove(FAILURES).apply()
        }

        fun schedule(context: Context, immediate: Boolean = false, replace: Boolean = false) {
            val scheduler = context.getSystemService(JobScheduler::class.java) ?: return
            val deadline = Reminders.refillDeadline(context)
            if (deadline == null || (deadline == 0L && !immediate) ||
                failures(context) >= MAX_FAILURES
            ) {
                scheduler.cancel(ID)
                clearAttempt(context)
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
