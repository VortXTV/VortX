package com.vortx.android.ui.components

import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.SystemClock
import androidx.compose.foundation.layout.Row
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import com.vortx.android.debrid.CloudLibraryComparison
import com.vortx.android.debrid.LibrarySourceCheck
import com.vortx.android.debrid.LibrarySourceOrder
import com.vortx.android.debrid.TorrentCacheOrder
import com.vortx.android.debrid.libraryMatchesOnly
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.theme.VortXTheme
import com.vortx.android.ui.tv.TvFilterChip
import com.vortx.android.ui.viewmodel.DetailViewModel
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull

internal fun ConnectivityManager.validatedNetwork() = runCatching {
    activeNetwork?.takeIf { network ->
        val capabilities = getNetworkCapabilities(network) ?: return@takeIf false
        capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
            capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
    }
}.getOrNull()

/** A restored sibling can share the configured key and stream ID but refer to another file. */
internal class SourceMenuTarget<K>(private val key: K, private val row: StreamSource) {
    fun matches(candidate: K, source: StreamSource) = key == candidate && row === source
}

/** Only a press starts a check. Closing this menu, backgrounding or changing the viewer drops the result. */
internal class LibrarySourceFilter(private val check: LibrarySourceCheck) {
    private var order by mutableStateOf<LibrarySourceOrder?>(null)
    private var started = 0L
    private var matches by mutableStateOf<List<StreamSource>?>(null)
    private var failed by mutableStateOf(false)
    private var loading by mutableStateOf(false)
    private var job: Job? = null
    private var mounted = false
    @Volatile private var attempt: Any? = null

    val isFiltering get() = !matches.isNullOrEmpty()
    private fun live() = mounted && attempt != null && check.valid(started, SystemClock.elapsedRealtime())

    fun displayed(groups: List<StreamGroup>) =
        if (order != null || !isFiltering || !live()) groups else libraryMatchesOnly(groups, matches)

    fun promote(rows: List<StreamSource>) = order?.takeIf { live() }?.promoted(rows) ?: rows

    private fun clear() {
        attempt = null
        job?.cancel()
        job = null
        matches = null
        order = null
        failed = false
        loading = false
    }

    @Composable
    fun Control(tv: Boolean, visible: Boolean, onManual: () -> Boolean) {
        val manager = LocalContext.current.getSystemService(ConnectivityManager::class.java) ?: return
        val owner = LocalLifecycleOwner.current
        val scope = rememberCoroutineScope()
        DisposableEffect(owner, check) {
            mounted = true
            val observer = LifecycleEventObserver { _, event -> if (event == Lifecycle.Event.ON_STOP) clear() }
            owner.lifecycle.addObserver(observer)
            onDispose {
                owner.lifecycle.removeObserver(observer)
                mounted = false
                clear()
            }
        }
        // A pending search keeps verification and expiry running but retires every old click.
        val action = remember(owner, check, visible) { Any() }
        val currentAction by rememberUpdatedState(action)
        if (!visible) return
        val active = isFiltering
        val click: (Boolean) -> Unit = click@{ first ->
            if (currentAction !== action || !mounted || loading || active != isFiltering ||
                !owner.lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) return@click
            clear()
            if (active || !onManual()) return@click
            val network = manager.validatedNetwork()
            if (network == null) {
                failed = true
                return@click
            }
            val token = Any()
            attempt = token
            val start = SystemClock.elapsedRealtime()
            started = start
            loading = true
            job = scope.launch {
                val online = { attempt === token && manager.validatedNetwork() == network }
                try {
                    val found = withTimeoutOrNull(8_000L) { check.matches(online) }
                    if (attempt !== token) return@launch
                    if (!online() || !check.valid(start, SystemClock.elapsedRealtime())) {
                        failed = true
                        return@launch
                    }
                    order = if (first && !found.isNullOrEmpty()) LibrarySourceOrder(found) else null
                    matches = found
                    failed = found == null
                    loading = false
                    // Observe revocation locally. Never schedule another provider request.
                    while (matches != null && online()) {
                        val now = SystemClock.elapsedRealtime()
                        if (!check.valid(start, now)) break
                        delay(minOf(500L, CloudLibraryComparison.LIFETIME_MS - (now - start)))
                    }
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (_: Exception) {
                    if (attempt === token) failed = true
                } finally {
                    if (attempt === token) {
                        attempt = null
                        matches = null
                        order = null
                        loading = false
                    }
                }
            }
        }
        val label = when {
            loading -> "Checking TorBox library…"
            order != null -> "Clear library order"
            active -> "Clear library filter"
            else -> "TorBox library first"
        }
        Row {
            if (tv) TvFilterChip(label, active, { click(true) }, enabled = !loading)
            else TextButton(onClick = { click(true) }, enabled = !loading) { Text(label) }
            if (!active && !loading) {
                if (tv) TvFilterChip("Library only", false, { click(false) })
                else TextButton(onClick = { click(false) }) { Text("Library only") }
            }
        }
        val detail = when {
            failed -> "Library comparison unavailable. Try again when connected."
            order != null -> "Verified files appear first within each add-on for up to 15 seconds. Watch Now stays unchanged."
            active -> "Showing exact files found at the last check for up to 15 seconds. Playback availability is separate."
            matches != null -> "No exact matches verified in the checked sources."
            else -> "Compare up to ${CloudLibraryComparison.MAX_ROWS} rows and verify up to ${CloudLibraryComparison.MAX_ITEMS} files. Watch Now stays unchanged."
        }
        Text(detail, style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
    }
}

/** A pending local query has no rows to act on yet. Keep only the preceding check key for
 * this exact session until we know if its ordered members changed. */
internal class LibrarySourceSelection {
    class Rows(val groups: List<StreamGroup>)
    private var settled: Rows? = null

    fun project(groups: List<StreamGroup>?): Rows? {
        val prior = settled
        if (groups == null) return prior
        val old = prior?.groups ?: return Rows(groups)
        if (old === groups) return prior
        if (old.size != groups.size) return Rows(groups)
        for (index in groups.indices) {
            val a = old[index]
            val b = groups[index]
            if (a === b) continue
            if (a.addon != b.addon || a.base != b.base || a.streams.size != b.streams.size ||
                a.streams.indices.any { a.streams[it] !== b.streams[it] }) return Rows(groups)
        }
        return prior
    }

    fun commit(rows: Rows) { settled = rows }
}

internal class LibrarySourceFilterView(val filter: LibrarySourceFilter)

@Composable
internal fun rememberLibrarySourceFilter(
    model: DetailViewModel?, groups: List<StreamGroup>?, event: Long, resolving: Boolean,
): LibrarySourceFilterView? {
    if (model == null || resolving) return null
    val evidence = model.cacheEvidence.collectAsState().value
    val order = TorrentCacheOrder.changes.collectAsState().value
    val profile = ProfileStore.sharedOrNull()?.activeProfile?.collectAsState()?.value
    val selection = remember(model, event, model.torrentRouteGeneration, evidence, order, profile) {
        LibrarySourceSelection()
    }
    val rows = selection.project(groups) ?: return null
    SideEffect { selection.commit(rows) }
    return remember(rows) {
        model.librarySourceCheck(rows.groups)?.let { LibrarySourceFilterView(LibrarySourceFilter(it)) }
    }
}
