package com.vortx.android.notifications

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters
import com.vortx.android.VortXApplication
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import java.time.ZoneId

/** Deliver a scheduled alert offline once the original account and profile are mounted. */
class NewEpisodeNotifyWorker(context: Context, params: WorkerParameters) :
    CoroutineWorker(context, params) {

    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        val context = applicationContext
        if (!NewEpisodeNotifications.isEnabled(context)) return@withContext Result.success()

        // A pre-upgrade job has only a profile ID, which can be shared by multiple accounts.
        val expected = EpisodeNotificationOwner.parse(
            inputData.getString(NewEpisodeNotifications.KEY_OWNER_SCOPE),
            inputData.getString(NewEpisodeNotifications.KEY_OWNER_PROFILE),
        ) ?: return@withContext Result.success()
        val seriesId = inputData.getString(NewEpisodeNotifications.KEY_SERIES_ID) ?: return@withContext Result.success()
        val airEpochMillis = inputData.getLong(NewEpisodeNotifications.KEY_AIR_EPOCH_MILLIS, 0L)
        val alert = UpcomingEpisodeAlert(
            seriesId, airEpochMillis,
            inputData.getInt(NewEpisodeNotifications.KEY_SEASON, -1),
            inputData.getInt(NewEpisodeNotifications.KEY_NUMBER, -1),
        )
        if (!alert.validEpisode) return@withContext Result.success()
        val notificationTag = expected.notificationTag(seriesId, airEpochMillis) ?: return@withContext Result.success()
        if (expected.eventKey(seriesId, airEpochMillis) !in tags) return@withContext Result.success()
        val queue = inputData.getString(NewEpisodeNotifications.KEY_QUEUE)
        val now = System.currentTimeMillis()
        if (now - airEpochMillis >= EPISODE_DAY_MILLIS ||
            airEpochMillis - now > NewEpisodeNotifications.HORIZON_DAYS * EPISODE_DAY_MILLIS)
            return@withContext Result.success()
        val app = context as? VortXApplication ?: return@withContext Result.success()
        app.awaitAccountSyncStartup()
        val captured = when (val owner = captureEpisodeNotificationOwner(app)) {
            is EpisodeNotificationOwnerObservation.Mounted -> owner
            EpisodeNotificationOwnerObservation.Unavailable -> return@withContext Result.retry()
            EpisodeNotificationOwnerObservation.SignedOut -> return@withContext Result.success()
        }
        if (expected != captured.owner) return@withContext Result.success()
        if (now < airEpochMillis) return@withContext Result.retry()

        val operation = this.coroutineContext
        try {
            val series = captured.savedSeries()?.firstOrNull { it.id == seriesId } ?: return@withContext Result.success()
            val store = NewEpisodeNotifications.reminders(context)
            val posted = NewEpisodeNotifications.postEpisodeAlert(
                context, seriesId, series.name.takeIf { captured.showTitle }, notificationTag,
            ) { post ->
                captured.publishIfCurrent {
                    operation.ensureActive()
                    if (!NewEpisodeNotifications.isEnabled(context)) return@publishIfCurrent
                    val active = store.activate(expected) ?: return@publishIfCurrent
                    if (matchesEpisodeQueue(active, queue) && store.reserve(expected, active, alert,
                            System.currentTimeMillis(), ZoneId.systemDefault())) {
                        operation.ensureActive()
                        if (NewEpisodeNotifications.isEnabled(context)) post()
                    }
                }
            }
            if (posted) Result.success() else Result.retry()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            Result.retry()
        }
    }
}
