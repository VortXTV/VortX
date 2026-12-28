package com.vortx.android.notifications

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import com.vortx.android.VortXApplication
import com.vortx.android.deeplink.VortXDeepLinks
import com.vortx.android.engine.onDemandEpisode
import com.vortx.android.engine.onDemandMetadata
import com.vortx.android.home.HttpUpcomingMetaFetcher
import com.vortx.android.home.UpcomingMetaFetcher
import com.vortx.android.home.UpcomingMetaResponse
import com.vortx.android.home.upcomingMetaBases
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.time.Instant

/**
 * The periodic library sweep behind new-episode alerts. Reads the ACTIVE profile's library, finds each
 * series' soonest not-yet-aired episode within the [NewEpisodeNotifications.HORIZON_DAYS] window from the
 * installed meta add-ons (reusing the SAME `HttpUpcomingMetaFetcher` + `upcomingMetaBases` the Home release
 * calendar uses), and hands the results to [NewEpisodeNotifications.applySchedules] to arm one delayed
 * notification per series.
 *
 * The library snapshot must belong to the captured native account and profile. The original
 * mount and profile publication witness also fence scheduling after the add-on fetches.
 */
class NewEpisodeSweepWorker(context: Context, params: WorkerParameters) :
    CoroutineWorker(context, params) {

    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        val context = applicationContext
        if (!NewEpisodeNotifications.isEnabled(context) || !NewEpisodeNotifications.canPost(context)) {
            // The user disabled alerts (or another surface did) since this work was enqueued: clear any
            // pending per-series alerts and stop, rather than posting stale notifications.
            WorkManager.getInstance(context).cancelAllWorkByTag(NewEpisodeNotifications.NOTIFY_TAG)
            return@withContext Result.success()
        }

        val app = context as? VortXApplication ?: return@withContext Result.success()
        app.awaitAccountSyncStartup()
        val captured = when (val owner = captureEpisodeNotificationOwner(app)) {
            is EpisodeNotificationOwnerObservation.Mounted -> owner
            EpisodeNotificationOwnerObservation.Unavailable -> return@withContext Result.retry()
            EpisodeNotificationOwnerObservation.SignedOut -> return@withContext Result.success()
        }
        val settings = NewEpisodeNotifications.reminders(context).settings(captured.owner)
        val series = try {
            settings?.let { captured.savedSeries()?.let(it::forSweep) }.orEmpty()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            return@withContext Result.retry()
        }
        val now = Instant.now()
        val horizon = now.plusSeconds(NewEpisodeNotifications.HORIZON_DAYS * SECONDS_PER_DAY)
        val bases = if (series.isEmpty()) emptyList()
            else upcomingMetaBases(app.catalogRepository.installedAddons().getOrElse { emptyList() })
        // The add-on list and saved shows must still belong to the original selection before a fetch.
        if (!captured.publishIfCurrent { } || !NewEpisodeNotifications.isEnabled(context))
            return@withContext Result.retry()
        val alerts = if (bases.isEmpty()) null else coroutineScope {
            val slots = Semaphore(NewEpisodeNotifications.MAX_CONCURRENT_FETCHES)
            series.map { seed -> async {
                slots.withPermit { nextEpisodeAlert(seed, bases, now, horizon, HttpUpcomingMetaFetcher) }
            } }.awaitAll()
        }.filterNotNull()

        val scheduled = try {
            NewEpisodeNotifications.applySchedules(context, captured, alerts)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        }
        if (scheduled) Result.success() else Result.retry()
    }

    private companion object {
        const val SECONDS_PER_DAY = 86_400L
    }
}

/** One series' soonest upcoming episode, or null when it has nothing within the horizon / no meta. */
internal suspend fun nextEpisodeAlert(
    seed: MetaItem,
    bases: List<String>,
    now: Instant,
    horizon: Instant,
    fetcher: UpcomingMetaFetcher,
): UpcomingEpisodeAlert? {
    if (seed.type != MediaType.SERIES) return null
    val meta = firstMeta(seed.id, bases, fetcher) ?: return null
    if (!meta.onDemandMetadata()) return null
    val videos = meta.optJSONArray("videos") ?: return null
    if (videos.length() !in 1..10_000) return null
    val ids = mutableSetOf<String>()
    val numbers = mutableSetOf<Pair<Int, Int>>()
    var best: UpcomingEpisodeAlert? = null
    for (index in 0 until videos.length()) {
        val video = videos.optJSONObject(index) ?: continue
        if (!video.onDemandEpisode(seed.id)) continue
        val id = video.opt("id") as? String ?: continue
        val season = (video.opt("season") as? Number)?.toString()?.toIntOrNull() ?: continue
        val number = (video.opt("episode") as? Number)?.toString()?.toIntOrNull() ?: continue
        if (season !in 0..VortXDeepLinks.MAX_SEASON || number !in 1..VortXDeepLinks.MAX_EPISODE) continue
        // Opaque episode handles are legitimate. A named address must identify this exact episode.
        if (id == seed.id || id == "." || id == ".." || id.length !in 1..512 ||
            id.any { !it.isLetterOrDigit() && it !in "._-:" } ||
            (':' in id && id != "${seed.id}:$season:$number")) continue
        if (!ids.add(id) || !numbers.add(season to number)) return null
        val date = episodeRelease(video.opt("released") as? String) ?: continue
        if (date <= now || date >= horizon) continue
        val air = date.toEpochMilli()
        if (best == null || air < best.airEpochMillis) best = UpcomingEpisodeAlert(seed.id, air, season, number)
    }
    return best
}

/** Unrelated metadata is a miss, so a later enabled add-on may still answer the original request. */
private suspend fun firstMeta(id: String, bases: List<String>, fetcher: UpcomingMetaFetcher): JSONObject? {
    for (base in bases) {
        val response = try {
            fetcher.fetch(base, MediaType.SERIES, id)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            continue
        }
        if (response is UpcomingMetaResponse.Success) {
            val meta = response.payload?.optJSONObject("meta")
            if (meta != null && meta.opt("id") == id && meta.opt("type") == MediaType.SERIES.id) return meta
        }
    }
    return null
}
