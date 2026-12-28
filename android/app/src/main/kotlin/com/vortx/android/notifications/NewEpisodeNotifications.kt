package com.vortx.android.notifications

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.content.res.Configuration
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.Operation
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.await
import androidx.work.workDataOf
import com.vortx.android.MainActivity
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sync.AccountSyncForeground
import com.vortx.android.ui.tv.TvActivity
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.channels.awaitClose
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.callbackFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.util.concurrent.TimeUnit

/**
 * New-episode alerts (Apple F5, `NewEpisodeNotifications` in iOSSettingsView.swift). A followed series pings
 * the moment its next episode drops, with no server push: a periodic WorkManager sweep over the ACTIVE
 * profile's library finds each series' soonest upcoming episode and schedules one local notification per
 * series at its air time.
 *
 * WHY a sweep + a per-series delayed worker rather than Apple's single `UNCalendarNotificationTrigger`:
 * Android has no OS primitive for "post this notification at a wall-clock time" that survives process death
 * without an exact-alarm permission. WorkManager's initial-delay does survive process death and reboot (it
 * reschedules its own jobs), needs no `SCHEDULE_EXACT_ALARM`, and an approximate delivery is the right
 * fidelity for "a new episode is out". The sweep re-runs on a 12h cadence and at launch, so a dropped alarm
 * (reboot) is re-armed and the library stays in step, exactly as Apple re-schedules keyed by series id.
 *
 * SAME KEY as every other platform: the on/off flag lives on Apple's exact `stremiox.notifyNewEpisodes`
 * UserDefaults key in the shared [ProfileStore.PREFS_FILE], default ON (an unset key reads enabled), so it
 * rides the settings backup and means the same thing on iOS/tvOS/Mac/Android/web.
 *
 * The sweep and delivery worker both verify the mounted account scope and selected profile.
 * The durable WorkData identity survives process death. Each worker also holds its own live admission.
 */
object NewEpisodeNotifications {

    /** Apple's exact key, shared across every platform (the same-key mandate). Default ON when unset. */
    const val ENABLED_KEY = "stremiox.notifyNewEpisodes"

    /** Apple's 45-day horizon: only the soonest not-yet-aired episode within this window is scheduled. */
    const val HORIZON_DAYS = 45L

    internal const val MAX_SERIES = 60
    internal const val MAX_CONCURRENT_FETCHES = 6

    private const val CHANNEL_ID = "vortx.newepisodes"
    private const val SWEEP_INTERVAL_HOURS = 12L
    private val scheduleMutex = Mutex()

    /** Unique-work names + tags. The tag lets the whole set be cancelled on disable or re-published cleanly. */
    internal const val SWEEP_PERIODIC_NAME = "vortx.newepisode.sweep.periodic"
    internal const val SWEEP_ONESHOT_NAME = "vortx.newepisode.sweep.now"
    internal const val NOTIFY_TAG = "vortx.newepisode.notify"

    internal const val KEY_SERIES_ID = "seriesId"
    internal const val KEY_QUEUE = "episodeQueue"
    private const val QUEUE_TAG = "vortx.newepisode.queue/"
    internal const val KEY_SEASON = "episodeSeason"
    internal const val KEY_NUMBER = "episodeNumber"
    internal const val KEY_AIR_EPOCH_MILLIS = "airEpochMillis"
    internal const val KEY_OWNER_PROFILE = "ownerProfileId"
    internal const val KEY_OWNER_SCOPE = "ownerScopeDigest"

    /**
     * On by default: an unset key reads as enabled, so a followed show pings out of the box and the first
     * enable asks for the notification permission in context. Once the user flips the toggle, the stored
     * value wins. Read the exact Apple semantics from [ENABLED_KEY].
     */
    fun isEnabled(context: Context): Boolean = try {
        prefs(context).getBoolean(ENABLED_KEY, true)
    } catch (_: ClassCastException) {
        false
    }

    fun setEnabled(context: Context, on: Boolean) {
        prefs(context).edit().putBoolean(ENABLED_KEY, on).apply()
    }

    /** The shared setting can also be replaced while a screen or worker is mounted. */
    internal fun enabledChanges(context: Context): Flow<Boolean> = callbackFlow {
        val source = prefs(context)
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == null || key == ENABLED_KEY) trySend(isEnabled(context))
        }
        source.registerOnSharedPreferenceChangeListener(listener)
        trySend(isEnabled(context))
        awaitClose { source.unregisterOnSharedPreferenceChangeListener(listener) }
    }.distinctUntilChanged()

    internal fun reminders(context: Context): EpisodeReminderStore {
        val local = context.applicationContext.getSharedPreferences(EpisodeReminderStore.PREFERENCES_FILE, Context.MODE_PRIVATE)
        return EpisodeReminderStore(
            read = { key -> try { local.getString(key, null) } catch (_: ClassCastException) { "" } },
            persist = { entries ->
                val editor = local.edit()
                for ((key, value) in entries) editor.putString(key, value)
                editor.commit()
            },
        )
    }

    internal fun canPost(context: Context): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED) return false
        val manager = context.getSystemService(NotificationManager::class.java) ?: return false
        return manager.areNotificationsEnabled() &&
            manager.getNotificationChannel(CHANNEL_ID)?.importance != NotificationManager.IMPORTANCE_NONE
    }

    /** IO only. A resume revalidates the local queue without starting another metadata sweep. */
    internal suspend fun observe(app: VortXApplication, foreground: Flow<AccountSyncForeground>) {
        enabledChanges(app).collectLatest { enabled ->
            if (!enabled) {
                cancelAll(app)
                return@collectLatest
            }
            app.awaitAccountSyncStartup()
            val manager = app.syncManager ?: return@collectLatest
            val profiles = ProfileStore.sharedOrNull() ?: return@collectLatest
            var armed: EpisodeNotificationOwner? = null
            combine(foreground, manager.sessionUiState, profiles.pickerRoster,
                app.nativeStreamingAccounts().changes) { _, _, _, _ -> Unit }.collect {
                try {
                    if (!isEnabled(app) || !canPost(app)) {
                        cancelAll(app)
                        armed = null
                        return@collect
                    }
                    when (val viewer = captureEpisodeNotificationOwner(app)) {
                        EpisodeNotificationOwnerObservation.Unavailable -> Unit
                        EpisodeNotificationOwnerObservation.SignedOut -> {
                            cancelAll(app)
                            armed = null
                        }
                        is EpisodeNotificationOwnerObservation.Mounted -> {
                            if (!applySchedules(app, viewer, null)) {
                                armed = null
                            } else if (viewer.owner != armed) {
                                scheduleSweepIfEnabled(app)
                                armed = viewer.owner
                            }
                        }
                    }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    // A transient mount or scheduler failure can recover at the next publication or resume.
                    armed = null
                }
            }
        }
    }

    internal fun scheduleSweepIfEnabled(context: Context) {
        if (isEnabled(context) && canPost(context)) scheduleSweep(context)
    }

    private fun scheduleSweep(context: Context) {
        val wm = WorkManager.getInstance(context.applicationContext)
        // A meta fetch needs the network; the notify worker that POSTS the alert deliberately has NO
        // constraint so it fires at air time even offline.
        val constraints = Constraints.Builder()
            .setRequiredNetworkType(NetworkType.CONNECTED)
            .build()
        val periodic = PeriodicWorkRequestBuilder<NewEpisodeSweepWorker>(
            SWEEP_INTERVAL_HOURS, TimeUnit.HOURS,
        ).setConstraints(constraints).build()
        // KEEP: a relaunch must not reset the cadence; the one-shot below refreshes promptly on every launch.
        wm.enqueueUniquePeriodicWork(SWEEP_PERIODIC_NAME, ExistingPeriodicWorkPolicy.KEEP, periodic)
        val immediate = OneTimeWorkRequestBuilder<NewEpisodeSweepWorker>()
            .setConstraints(constraints)
            .build()
        wm.enqueueUniqueWork(SWEEP_ONESHOT_NAME, ExistingWorkPolicy.REPLACE, immediate)
    }

    private fun clearPosted(context: Context, titlesOnly: Boolean = false) {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        val generic = context.getString(R.string.new_episode_channel_name)
        for (note in manager.activeNotifications) {
            if (note.tag?.startsWith("vortx.newepisode/") != true) continue
            if (titlesOnly && note.notification.extras.getCharSequence(Notification.EXTRA_TITLE) == generic) continue
            manager.cancel(note.tag, note.id)
        }
    }

    private fun cancelAll(context: Context) {
        reminders(context).retire()
        val wm = WorkManager.getInstance(context.applicationContext)
        wm.cancelUniqueWork(SWEEP_PERIODIC_NAME)
        wm.cancelUniqueWork(SWEEP_ONESHOT_NAME)
        wm.cancelAllWorkByTag(NOTIFY_TAG)
        clearPosted(context)
    }

    /** A null plan rechecks the current saves and settings without replacing eligible future work. */
    internal suspend fun applySchedules(
        context: Context,
        captured: EpisodeNotificationOwnerObservation.Mounted,
        alerts: List<UpcomingEpisodeAlert>?,
    ): Boolean = scheduleMutex.withLock {
        val wm = WorkManager.getInstance(context.applicationContext)
        val previous = wm.getWorkInfosByTagFlow(NOTIFY_TAG).first()
        val operation = currentCoroutineContext()
        val owner = captured.owner
        val current = captured.refreshForScheduling() ?: return@withLock false
        val store = reminders(context)
        val settings = store.settings(owner)
        val series = settings?.let { current.savedSeries() }
        if (settings == null || series == null) {
            current.publishIfCurrent { cancelAll(context) }
            return@withLock false
        }
        val eligibleSeries = series.mapNotNullTo(hashSetOf()) { it.id.takeIf(settings::enabled) }
        val oldQueue = store.currentQueue()
        var activated: String? = null
        current.publishIfCurrent {
            operation.ensureActive()
            if (isEnabled(context) && canPost(context)) activated = store.activate(owner)
        }
        val queue = activated ?: return@withLock false
        if (oldQueue != queue) clearPosted(context)
        else if (!current.showTitle) clearPosted(context, titlesOnly = true)
        val desiredEvents = alerts?.mapTo(hashSetOf()) { owner.eventKey(it.seriesId, it.airEpochMillis) }
        val planningTime = System.currentTimeMillis()
        val requests = alerts.orEmpty().mapNotNull { alert ->
            if (!alert.validEpisode || alert.seriesId !in eligibleSeries || alert.airEpochMillis <= 0L) return@mapNotNull null
            val delay = alert.airEpochMillis - planningTime
            if (delay <= 0L) return@mapNotNull null
            val event = owner.eventKey(alert.seriesId, alert.airEpochMillis)
            val request = OneTimeWorkRequestBuilder<NewEpisodeNotifyWorker>()
                .setInitialDelay(delay, TimeUnit.MILLISECONDS)
                .setInputData(
                    workDataOf(
                        KEY_SERIES_ID to alert.seriesId,
                        KEY_QUEUE to queue,
                        KEY_SEASON to alert.season,
                        KEY_NUMBER to alert.episode,
                        KEY_AIR_EPOCH_MILLIS to alert.airEpochMillis,
                        KEY_OWNER_PROFILE to owner.profileId,
                        KEY_OWNER_SCOPE to owner.scopeDigest,
                    ),
                )
                .addTag(NOTIFY_TAG)
                .addTag(QUEUE_TAG + queue)
                .addTag(event)
                .build()
            event to request
        }
        val submitted = mutableListOf<Operation>()
        var allCommitted = true
        val admitted = try {
            current.publishIfCurrent {
                operation.ensureActive()
                if (!isEnabled(context) || queue != store.currentQueue() || store.settings(owner) != settings) {
                    allCommitted = false
                    return@publishIfCurrent
                }
                val now = System.currentTimeMillis()
                // Keep due work for the same owner and a still-saved series, even if the next sweep
                // found a later episode. An unrelated or legacy job never receives this protection.
                for (work in previous) {
                    val token = work.tags.firstOrNull { it.startsWith(QUEUE_TAG) }?.removePrefix(QUEUE_TAG)
                    if (!work.state.isFinished && (!matchesEpisodeQueue(queue, token) ||
                            !owner.retainsWork(work.tags, eligibleSeries, desiredEvents, now))) {
                        submitted += wm.cancelWorkById(work.id)
                    }
                }
                for ((event, request) in requests) {
                    submitted += wm.enqueueUniqueWork(event, ExistingWorkPolicy.KEEP, request)
                }
            }
        } finally {
            // Let already-submitted local database operations settle before another sweep queries.
            // Neither native nor authenticated-owner monitors are held over this wait.
            withContext(NonCancellable) {
                for (command in submitted) {
                    try { command.await() } catch (_: Exception) { allCommitted = false }
                }
            }
        }
        operation.ensureActive()
        admitted && allCommitted
    }

    /** Create the channel. Idempotent; required on API 26+, which is our minSdk, so it always runs. */
    private fun ensureChannel(context: Context) {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        val channel = NotificationChannel(
            CHANNEL_ID,
            context.getString(R.string.new_episode_channel_name),
            // DEFAULT: a followed show's new episode is worth a heads-up glance, unlike the LOW ambient
            // download-progress channel.
            NotificationManager.IMPORTANCE_DEFAULT,
        ).apply {
            description = context.getString(R.string.new_episode_channel_description)
            setShowBadge(true)
        }
        manager.createNotificationChannel(channel)
    }

    /**
     * Post the actual "new episode is out" notification. Called only from [NewEpisodeNotifyWorker] AFTER its
     * enabled + mounted owner checks pass. No-ops when the runtime POST_NOTIFICATIONS permission is missing
     * (API 33+), matching the downloads rule: the feature never crashes on a denied permission, the alert is
     * simply not shown.
     */
    internal fun postEpisodeAlert(
        context: Context,
        seriesId: String,
        seriesName: String?,
        notificationTag: String,
        admit: (() -> Unit) -> Boolean,
    ): Boolean {
        if (!canPost(context)) return true
        val tv = context.resources.configuration.uiMode and Configuration.UI_MODE_TYPE_MASK ==
            Configuration.UI_MODE_TYPE_TELEVISION
        ensureChannel(context)
        val open = PendingIntent.getActivity(
            context,
            0,
            Intent(context, if (tv) TvActivity::class.java else MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setContentTitle(seriesName?.takeIf { it.isNotBlank() } ?: context.getString(R.string.new_episode_channel_name))
            .setContentText(context.getString(R.string.reminders_episode_today))
            .setVisibility(NotificationCompat.VISIBILITY_SECRET)
            .setOnlyAlertOnce(true)
            .setSmallIcon(android.R.drawable.stat_notify_more)
            .setAutoCancel(true)
            .setContentIntent(open)
            .setCategory(NotificationCompat.CATEGORY_RECOMMENDATION)
            .build()
        val manager = NotificationManagerCompat.from(context)
        return admit {
            try {
                manager.notify(notificationTag, notificationId(seriesId), notification)
            } catch (_: SecurityException) {
                // The user can withdraw permission between the final check and notify().
            }
        }
    }

    /** The event tag distinguishes episodes within this numeric notification ID range. */
    private fun notificationId(seriesId: String): Int = 0x0E_00_00_00 + (seriesId.hashCode() and 0x00FF_FFFF)

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)
}
