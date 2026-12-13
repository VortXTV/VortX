package com.vortx.android.ui.components

import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.SystemClock
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLifecycleOwner
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import com.vortx.android.debrid.CloudLibraryComparison
import com.vortx.android.debrid.LibrarySourceCheck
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

private fun ConnectivityManager.validatedNetwork() = runCatching {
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
internal class LibrarySourceFilter {
    private var matches by mutableStateOf<List<StreamSource>?>(null)
    private var failed by mutableStateOf(false)
    private var loading by mutableStateOf(false)
    private var job: Job? = null
    private var mounted = false
    @Volatile private var attempt: Any? = null

    val isFiltering get() = !matches.isNullOrEmpty()
    fun displayed(groups: List<StreamGroup>) = libraryMatchesOnly(groups, matches)

    private fun clear() {
        attempt = null
        job?.cancel()
        job = null
        matches = null
        failed = false
        loading = false
    }

    @Composable
    fun Control(check: LibrarySourceCheck, tv: Boolean, onManual: () -> Boolean) {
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
        val active = isFiltering
        val click: () -> Unit = click@{
            if (!mounted || loading || active != isFiltering ||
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
                        loading = false
                    }
                }
            }
        }
        val label = when {
            loading -> "Checking TorBox library…"
            active -> "Clear library filter"
            else -> "Find TorBox library matches"
        }
        if (tv) TvFilterChip(label, active, click, enabled = !loading)
        else TextButton(onClick = click, enabled = !loading) { Text(label) }
        val detail = when {
            failed -> "Library comparison unavailable. Try again when connected."
            active -> "Showing exact files found at the last check for up to 15 seconds. Playback availability is separate."
            matches != null -> "No exact matches verified in the checked sources."
            else -> "Compare up to ${CloudLibraryComparison.MAX_ROWS} rows and verify up to ${CloudLibraryComparison.MAX_ITEMS} files. Watch Now stays unchanged."
        }
        Text(detail, style = VortXTheme.type.label.copy(color = VortXTheme.colors.textSecondary))
    }
}

internal class LibrarySourceFilterView(val check: LibrarySourceCheck, val filter: LibrarySourceFilter)

@Composable
internal fun rememberLibrarySourceFilter(
    model: DetailViewModel?, groups: List<StreamGroup>, event: Long, resolving: Boolean,
): LibrarySourceFilterView? {
    if (model == null || resolving) return null
    val evidence = model.cacheEvidence.collectAsState().value
    val order = TorrentCacheOrder.changes.collectAsState().value
    val profile = ProfileStore.sharedOrNull()?.activeProfile?.collectAsState()?.value
    return remember(model, groups, event, model.torrentRouteGeneration, evidence, order, profile) {
        model.librarySourceCheck(groups)?.let { LibrarySourceFilterView(it, LibrarySourceFilter()) }
    }
}
