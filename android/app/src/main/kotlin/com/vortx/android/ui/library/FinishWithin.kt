package com.vortx.android.ui.library

import com.vortx.android.downloads.DownloadGroup
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.FinishTime
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem

internal enum class FinishWithin(val minutes: Int) {
    OFF(0), THIRTY(30), SIXTY(60), TWO_HOURS(120);

    private fun fits(time: FinishTime) = this == OFF || time.remainingMs <= minutes * 60_000L

    fun library(items: List<MetaItem>, times: Map<Pair<MediaType, String>, FinishTime>): LibraryTimePlan {
        if (this == OFF) return LibraryTimePlan(items, emptyMap(), 0, 0)
        var unknown = 0
        val shown = items.filter { item ->
            val time = times[item.type to item.id]
            if (time == null) unknown++
            time == null || fits(time)
        }
        return LibraryTimePlan(shown, times, shown.size - unknown, unknown)
    }

    /** Keep existing folder order and never hide a transfer, failed row or missing file's recovery actions.
     * The offline total covers all ready copies, independent of the current time filter. */
    fun downloads(groups: List<DownloadGroup>, ready: List<DownloadRecord>, times: Map<DownloadRecord, FinishTime>): OfflineTimePlan {
        val eligible = ready.toHashSet()
        val admitted = mutableMapOf<DownloadRecord, FinishTime?>()
        var total = 0L
        var matching = 0
        var unknown = 0
        for (group in groups) for (record in group.records) {
            if (record.state != DownloadState.COMPLETED || record !in eligible) continue
            val time = times[record]
            admitted[record] = time
            if (time == null) unknown++ else {
                total += time.remainingMs
                if (fits(time)) matching++
            }
        }
        val shown = if (this == OFF) groups else groups.mapNotNull { group ->
            val records = group.records.filter { record -> admitted[record]?.let(::fits) != false }
            if (records.isEmpty()) null else group.copy(records = records)
        }
        return OfflineTimePlan(shown, admitted, total.takeIf { it > 0 }, matching, unknown)
    }
}

internal data class LibraryTimePlan(
    val items: List<MetaItem>,
    val times: Map<Pair<MediaType, String>, FinishTime>,
    val matching: Int,
    val unknown: Int,
)

internal data class OfflineTimePlan(
    val groups: List<DownloadGroup>,
    val times: Map<DownloadRecord, FinishTime?>,
    val totalMs: Long?,
    val matching: Int,
    val unknown: Int,
)
