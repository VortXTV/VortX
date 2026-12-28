package com.vortx.android.ui.library

import androidx.compose.foundation.layout.Column
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import com.vortx.android.R
import com.vortx.android.VortXApplication
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.downloads.OfflineInventory
import com.vortx.android.downloads.DownloadStore
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.FinishTimes
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.components.Chip
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.withContext

internal class OfflinePlanner(
    val plan: OfflineTimePlan,
    val inventory: OfflineInventory?,
    val limit: FinishWithin,
    val checking: Boolean,
    val failed: Boolean,
    val retry: () -> Unit,
    val select: (FinishWithin) -> Unit,
    val records: List<DownloadRecord>,
    val readyOnly: Boolean,
    val current: () -> Boolean,
    val sizes: Map<DownloadRecord, Long>,
    val trip: TripFilter?,
    val applyTrip: (TripFilter?) -> Unit,
)

/** Both downloads lists use the same inventory. Neither transfer ticks nor changing a limit
 * rechecks the directory or reopens history. Returning from playback refreshes both. */
@Composable
internal fun rememberOfflinePlanner(
    records: List<DownloadRecord>,
    readyOnly: Boolean = false,
    readyViewerIsCurrent: () -> Boolean = { true },
): OfflinePlanner {
    val completed = remember(records) { records.filter { it.state == DownloadState.COMPLETED } }
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    val profiles = ProfileStore.sharedOrNull()
    val prepared = profiles?.preparedPlaybackAccess
    val profile = profiles?.active?.id
    val token = PlaybackOwnerEpoch.capture()
    val latestViewer by rememberUpdatedState(readyViewerIsCurrent)
    fun current() = token != null && PlaybackOwnerEpoch.isCurrent(token) && prepared != null &&
        ProfileStore.sharedOrNull() === profiles && profiles.preparedPlaybackAccess === prepared &&
        profiles.active?.id == profile && profiles.active?.isKids == false &&
        !profiles.needsPicker && (!readyOnly || latestViewer())
    var limit by remember(token, prepared, profile, readyOnly) { mutableStateOf(FinishWithin.OFF) }
    val credentials = DebridKeys.credentialRevision.collectAsStateWithLifecycle().value
    var trip by remember(token, prepared, profile, readyOnly, credentials) { mutableStateOf<TripFilter?>(null) }
    var retry by remember { mutableStateOf(0) }
    val inventory by key(completed, token, prepared, profile, readyOnly, retry, lifecycle) {
        produceState<Result<OfflineInventory>?>(null) {
            lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                if (!current()) {
                    value = null
                    return@repeatOnLifecycle
                }
                val result = try {
                    Result.success(withContext(Dispatchers.IO) { DownloadStore.offlineInventory(completed) })
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (failure: Exception) {
                    Result.failure(failure)
                }
                value = result.takeIf { current() }
            }
        }
    }
    val storage = inventory?.getOrNull()?.takeIf { current() }
    val ready = remember(storage) { storage?.sizes?.keys?.toList().orEmpty() }
    val readyGroups = remember(ready) { DownloadStore.groupedDownloads(ready) }
    val sizes = storage?.sizes.orEmpty()
    val app = LocalContext.current.applicationContext as? VortXApplication
    val snapshot by key(ready, token, prepared, profile, readyOnly, lifecycle) {
        produceState<FinishTimes<DownloadRecord>?>(null) {
            if (ready.isEmpty() || token == null || profile == null) return@produceState
            val repository = app?.catalogRepository as? NativeCatalogRepository ?: return@produceState
            lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
                repository.ctxUpdates().flowOn(Dispatchers.IO).collectLatest {
                    value = if (!current()) null else repository.downloadFinishTimes(ready, profile, token)
                        ?.takeIf { current() }
                }
            }
        }
    }
    val times = snapshot?.current().orEmpty()
    val groups = if (readyOnly) readyGroups else remember(records) { DownloadStore.groupedDownloads(records) }
    val plan = remember(groups, ready, times, limit, trip, sizes) {
        val all = limit.downloads(groups, ready, times)
        trip?.apply(all, sizes) ?: all
    }
    return OfflinePlanner(plan, storage, limit, inventory == null, inventory?.isFailure == true,
        retry = { retry++ }, select = { if (current()) { trip = null; limit = it } },
        records = if (readyOnly) ready else records, readyOnly = readyOnly, current = ::current,
        sizes = sizes, trip = trip, applyTrip = {
            if (current() && DebridKeys.credentialRevision.value == credentials) {
                limit = FinishWithin.OFF
                trip = it
            }
        })
}

@Composable
internal fun OfflineControls(planner: OfflinePlanner, tv: Boolean) {
    val plan = planner.plan
    if (planner.failed) {
        Column {
            Text(stringResource(R.string.finish_offline_unavailable), color = VortXTheme.colors.textSecondary)
            val retry = stringResource(R.string.finish_retry)
            if (tv) TvFilterChip(retry, false, onClick = planner.retry)
            else Chip(retry, false, onClick = planner.retry)
        }
    } else if (!planner.checking && (plan.times.isNotEmpty() || planner.limit != FinishWithin.OFF)) {
        FinishWithinControls(planner.limit, plan.matching, plan.unknown, tv, offline = plan, onSelect = planner.select)
    }
    TripPlannerButton(planner, tv)
}

@Composable
internal fun OfflineTimeLabel(record: DownloadRecord, plan: OfflineTimePlan) {
    if (record in plan.times) Text(finishLabel(plan.times[record]),
        style = VortXTheme.type.label, color = VortXTheme.colors.textSecondary)
}
