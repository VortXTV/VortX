package com.vortx.android.stats

import com.vortx.android.data.CatalogRepository
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.engine.NativeWatchStatsSnapshot
import com.vortx.android.engine.VortxNativeSession
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.withContext

internal enum class WatchStatsError { UNAVAILABLE }

internal data class WatchStatsUiState(
    val isLoading: Boolean = true,
    val stats: WatchStats? = null,
    val calendar: WatchCalendar? = null,
    val selectedYear: Int? = null,
    val error: WatchStatsError? = null,
) {
    val availableYears get() = calendar?.years.orEmpty()
}

/** Read-only, scoped to one screen visit. Even a year change must retain the original snapshot. */
internal class WatchStatsModel(
    repository: CatalogRepository? = null,
    private val admits: (VortxNativeSession, String) -> Boolean = { _, _ -> true },
) {
    private val native = repository as? NativeCatalogRepository
    private val _state = MutableStateFlow(WatchStatsUiState())
    val state = _state.asStateFlow()
    private var snapshot: NativeWatchStatsSnapshot? = null

    suspend fun load() = withContext(Dispatchers.IO) {
        _state.value = WatchStatsUiState()
        snapshot = null
        try {
            val captured = checkNotNull(native).watchStatsSnapshot(admits) { ensureActive() }
            val calendar = WatchCalendar(captured.records) { ensureActive() }
            publish(captured, calendar, null) { ensureActive() }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            unavailable()
        }
    }

    suspend fun selectYear(year: Int?) = withContext(Dispatchers.Default) {
        try {
            publish(checkNotNull(snapshot), checkNotNull(_state.value.calendar), year) { ensureActive() }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            unavailable()
        }
    }

    private fun publish(captured: NativeWatchStatsSnapshot, calendar: WatchCalendar, year: Int?, checkActive: () -> Unit) {
        val stats = WatchStats.compute(
            records = if (year == null) calendar.records else calendar.inYear(year),
            genresByTitle = captured.genres,
            scopeLabel = year?.toString().orEmpty(),
            topTitles = WatchStats.TOP_TITLES_LIMIT,
            topGenres = WatchStats.TOP_GENRES_LIMIT,
            checkActive = checkActive,
        )
        checkNotNull(native).withWatchStatsSnapshot(captured) {
            checkActive()
            check(admits(captured.session, captured.owner.profileID))
            snapshot = captured
            _state.value = WatchStatsUiState(false, stats, calendar, year)
        }
    }

    private fun unavailable() {
        snapshot = null
        _state.value = WatchStatsUiState(isLoading = false, error = WatchStatsError.UNAVAILABLE)
    }
}
