package com.vortx.android.ui.library

import com.vortx.android.downloads.DownloadDebridOwnerPolicy
import com.vortx.android.downloads.DownloadQueuePolicy
import com.vortx.android.downloads.PeerDownload
import com.vortx.android.downloads.ServerDownloads
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.FinishTime

internal const val TRIP_GB = 1_000_000_000L

/** A trip is a fresh local projection, never a persisted list of sources or a playback grant. */
internal data class TripOwner(
    val viewer: String, val identity: String?, val generation: Long?, val stamp: String = viewer,
) {
    fun permits(row: DownloadRecord): Boolean {
        if (viewer.isBlank() || !ServerDownloads.visible(row, viewer)) return false
        if (row.tripViewer != null && row.tripViewer != stamp) return false
        // Existing device-wide copies remain playable. Unbound unfinished jobs cannot be reviewed.
        if (row.state != DownloadState.COMPLETED && row.tripViewer == null && row.serverOriginal == null) return false
        val current = if (!identity.isNullOrBlank() && generation != null)
            DownloadDebridOwnerPolicy.Owner(identity, generation) else null
        return DownloadDebridOwnerPolicy.isCurrent(row.debridOwnerIdentity, row.debridOwnerGeneration, current)
    }
}

internal sealed class TripBudget(val limit: Long) {
    data class Minutes(val count: Int) : TripBudget(count * 60_000L)
    data class Gigabytes(val count: Int) : TripBudget(count * TRIP_GB)
}

internal data class TripTime(val duration: Long, val remaining: Long, val untimed: Int) {
    private fun minutes(ms: Long) = if (ms > 0) 1 + (ms - 1) / 60_000L else 0L
    val runtimeMinutes get() = minutes(duration)
    val remainingMinutes get() = minutes(remaining)
}

internal data class TripReview(
    val id: String, val added: Long, val generation: String?, val video: String,
    val bytes: Long?, val owner: String?, val release: String?, val edition: String?,
    val transfer: String?, val sequence: Long?, val runtime: Long?,
)

private fun DownloadRecord.review(size: Long?) = TripReview(id, addedAt, transferGeneration, videoId,
    size, tripViewer ?: serverOriginal?.owner, tripRelease, serverOriginal?.edition,
    debridOwnerIdentity, debridOwnerGeneration, tripRuntimeMs)

internal fun tripMovieKey(id: String): String {
    val number = id.removePrefix("tmdb:movie:")
    return if (number != id && number.toLongOrNull()?.let { it > 0 && it.toString() == number } == true)
        "tmdb:$number" else id
}

/** This filter changes only the visible ready rows. A replacement must be reviewed afresh.
 * Transfers, failures and missing files keep their normal recovery actions. */
internal class TripFilter(
    plan: TripPlan, val budget: TripBudget = TripBudget.Minutes(120),
    val reviewed: Set<TripReview> = emptySet(), val omitted: Set<String> = emptySet(),
) {
    // A worker clears its generation on completion. Keep every other reviewed identity field,
    // including the owner, edition, creation time and exact byte count.
    private val selected = plan.selected.mapTo(hashSetOf()) {
        if (it.pending) it.review.copy(generation = null) else it.review
    }

    fun apply(plan: OfflineTimePlan, sizes: Map<DownloadRecord, Long>): OfflineTimePlan =
        plan.copy(groups = plan.groups.mapNotNull { group ->
            val rows = group.records.filter { row ->
                row !in plan.times || row.review(sizes[row]) in selected
            }
            if (rows.isEmpty()) null else group.copy(records = rows)
        })
}

internal data class TripEntry(
    val review: TripReview, val title: String, val pending: Boolean, val time: FinishTime?,
) {
    val id get() = review.id
    val bytes get() = review.bytes
}

private fun List<TripEntry>.summary() = TripTime(
    sumOf { it.time?.runtimeMs ?: 0L },
    sumOf { it.time?.remainingMs ?: 0L },
    count { it.time == null },
)

internal class TripPlan(val selected: List<TripEntry>, val unknown: Int) {
    val time = selected.summary()
    val pending = selected.count { it.pending }
    val bytes: Long? = run {
        var sum = 0L
        for (entry in selected) {
            val size = entry.bytes ?: return@run null
            if (size > Long.MAX_VALUE - sum) return@run null
            sum += size
        }
        sum
    }
}

/** Preserve display order within each section. Allocate completed copies first. Each pending
 * transfer needs an explicit review tied to its exact generation and size. Paused and failed
 * rows stay in Downloads, where their recovery actions retain the original admission checks. */
internal class TripInventory private constructor(val entries: List<TripEntry>, val available: Long?) {
    val readyTime = entries.filterNot { it.pending }.summary()
    val byId = entries.associateBy { it.id }

    fun plan(budget: TripBudget, reviewed: Set<TripReview> = emptySet(), omitted: Set<String> = emptySet()): TripPlan {
        var remaining = budget.limit
        var unknown = 0
        val selected = entries.filter { entry ->
            if (entry.id in omitted || entry.pending && (entry.review !in reviewed || available == null)) return@filter false
            val cost = when (budget) {
                is TripBudget.Gigabytes -> entry.bytes
                is TripBudget.Minutes -> entry.time?.remainingMs
            }
            when {
                cost == null -> { unknown++; false }
                cost > remaining -> false
                else -> { remaining -= cost; true }
            }
        }
        return TripPlan(selected, unknown)
    }

    companion object {
        fun build(
            rows: List<DownloadRecord>, ready: Map<DownloadRecord, FinishTime?>,
            owner: TripOwner, free: Long?, reservations: List<DownloadRecord> = rows,
            sizes: Map<DownloadRecord, Long> = ready.keys.associateWith { it.bytesTotal },
        ): TripInventory {
            val seen = hashSetOf<Triple<String, Int?, Int?>>()
            val unique = rows.groupingBy { it.id }.eachCount()
            val entries = rows.sortedBy { it.state != DownloadState.COMPLETED }.mapNotNull { row ->
                if (row.id.isBlank() || unique[row.id] != 1 || row.contentId.isBlank() || row.name.isBlank() ||
                    !owner.permits(row) || !row.plannableIdentity()) return@mapNotNull null
                val pending = when (row.state) {
                    DownloadState.COMPLETED -> if (row in ready) false else return@mapNotNull null
                    DownloadState.DOWNLOADING -> if (!row.transferGeneration.isNullOrBlank()) true else return@mapNotNull null
                    DownloadState.QUEUED -> true
                    else -> return@mapNotNull null
                }
                val size = if (pending) row.bytesTotal.takeIf { it > 0 } else sizes[row]?.takeIf {
                    it > 0 && (it == row.bytesTotal || row.bytesTotal <= 0 && row.serverOriginal == null &&
                        (row.bytesDone <= 0 || it == row.bytesDone))
                } ?: return@mapNotNull null
                val title = if (row.type == "movie") tripMovieKey(row.contentId) else row.contentId
                if (!seen.add(Triple(title, row.season, row.episode))) return@mapNotNull null
                // Server originals start from zero. Never borrow a resume position from another cut.
                val time = if (row.remoteURL == ServerDownloads.MARKER) {
                    row.tripRuntimeMs?.takeIf {
                        row.serverOriginal != null && it in 1L..86_400_000L &&
                            row.bytesTotal > 0 && (pending || row.bytesDone == row.bytesTotal)
                    }?.let { FinishTime(it) }
                } else ready[row]?.takeIf {
                    !pending && !ServerDownloads.recovered(row) &&
                        it.runtimeMs in 1..31_536_000_000L && it.remainingMs in 1..it.runtimeMs
                }
                TripEntry(row.review(size), row.displayTitle, pending, time)
            }
            return TripInventory(entries, free?.let { availableAfterTransfers(it, reservations) })
        }

        private fun DownloadRecord.plannableIdentity() = when (type) {
            "movie" -> season == null && episode == null && videoId == contentId
            "series" -> (season ?: -1) >= 0 && (episode ?: 0) > 0 &&
                (videoId == "$contentId:$season:$episode" ||
                    contentId.startsWith("kitsu:") && season == 1 && videoId == "$contentId:$episode")
            else -> false
        }

        // Reserve the same managed-volume margin and both peer writes. Include queued jobs
        // from every viewer without exposing them. Unknown demand cannot clear a new plan.
        private fun availableAfterTransfers(free: Long, rows: List<DownloadRecord>): Long? {
            val margin = 200L * 1024L * 1024L
            if (free < margin) return null
            var available = free - margin
            for (row in rows) {
                if (row.state != DownloadState.QUEUED && row.state != DownloadState.DOWNLOADING) continue
                if (row.bytesTotal <= 0 || row.bytesDone !in 0..row.bytesTotal) return null
                repeat(if (row.remoteURL == PeerDownload.MARKER) 2 else 1) {
                    if (DownloadQueuePolicy.hasStorageShortfall(row.bytesTotal, row.bytesDone, available, 0)) return null
                    available -= row.bytesTotal - row.bytesDone
                }
            }
            return available
        }
    }
}
