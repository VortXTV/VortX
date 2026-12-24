package com.vortx.android.ui.network

import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import com.vortx.android.model.Playable
import com.vortx.android.network.NetworkFolderPin
import com.vortx.android.network.NetworkFolderViewer
import com.vortx.android.network.NetworkShare
import com.vortx.android.network.NetworkShareEntry
import com.vortx.android.network.NetworkShareException
import com.vortx.android.network.NetworkShareStore
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

/**
 * The folder browser behind Library > Network shares on phone and TV: a stack of opened folders, the current
 * folder's contents, and the Playable for a video (carrying the share's login only for files inside it).
 */
@Stable
class NetworkShareBrowserState internal constructor(
    val store: NetworkShareStore,
    private val scope: CoroutineScope,
    internal val viewer: NetworkFolderViewer?,
) {
    data class Level(val share: NetworkShare, val folder: String?, val title: String)

    var stack by mutableStateOf<List<Level>>(emptyList())
        private set
    var entries by mutableStateOf<List<NetworkShareEntry>?>(null)
        private set
    var error by mutableStateOf<String?>(null)
        private set
    /** Why the last video could not start (for example, the share redirected it elsewhere). */
    var playError by mutableStateOf<String?>(null)
        private set
    private var job: Job? = null
    private var playJob: Job? = null
    private var fromHome = false
    @Volatile private var retired = false

    val current: Level? get() = stack.lastOrNull()

    fun open(share: NetworkShare) {
        if (!retired && !fromHome && viewer?.current?.invoke() == true && store.contains(share))
            push(Level(share, null, share.name))
    }

    internal fun remove(share: NetworkShare): Boolean {
        val owner = viewer ?: return false
        return !retired && !fromHome && stack.isEmpty() && store.remove(share, owner)
    }

    internal fun openPinned(pin: NetworkFolderPin): Boolean {
        val owner = viewer ?: return false
        if (retired || stack.isNotEmpty() || !store.pins.permits(owner, pin)) return false
        fromHome = true
        push(Level(pin.share, pin.url, pin.label))
        return true
    }

    fun enter(entry: NetworkShareEntry) {
        val level = current ?: return
        if (!entry.isFolder || entries?.none { it === entry } != false || !admitted(level)) return
        push(Level(level.share, entry.url, entry.name))
    }

    /** Up one folder; false at the share list, so the caller leaves the screen. */
    fun back(): Boolean {
        if (stack.isEmpty() || (fromHome && stack.size == 1)) {
            retire()
            return false
        }
        stack = stack.dropLast(1)
        reload()
        return true
    }

    internal fun retire() {
        retired = true
        cancel()
    }

    private fun cancel() {
        job?.cancel()
        playJob?.cancel()
    }

    internal fun admitted(level: Level) = !retired && current === level && store.contains(level.share) &&
        viewer?.current?.invoke() == true

    fun reload() {
        cancel()
        entries = null
        error = null
        playError = null
        val level = current ?: return
        if (!admitted(level)) return
        job = scope.launch {
            try {
                val rows = store.list(level.share, level.folder) { isActive && admitted(level) }
                if (admitted(level)) entries = rows
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (failure: NetworkShareException) {
                if (admitted(level)) error = failure.reason.message
            } catch (_: Exception) {
                if (admitted(level)) error = NetworkShareException.Reason.UNREACHABLE.message
            }
        }
    }

    /**
     * Resolves [entry]'s final address first (redirects only within the share), then hands the player a Playable
     * with the login attached only for that address. A refusal shows in [playError] instead.
     */
    fun play(entry: NetworkShareEntry, onPlay: (Playable) -> Unit) {
        val level = current ?: return
        if (!entry.isVideo || entries?.none { it === entry } != false || !admitted(level)) return
        // The relay/player can outlive this browser. Keep only the original viewer and saved share.
        val source = level.share
        val shares = store
        val owner = viewer ?: return
        val access = { shares.contains(source) && owner.retained() }
        val openFile = { shares.contains(source) && owner.current() }
        playJob?.cancel()
        playError = null
        playJob = scope.launch {
            val selected = { isActive && admitted(level) && entries?.any { it === entry } == true }
            try {
                val playable = store.playbackTarget(source, entry.url, entry.name,
                    current = selected, retained = access, openFile = openFile)
                var handedOff = false
                try {
                    if (!selected()) return@launch
                    onPlay(playable)
                    handedOff = true
                } finally {
                    if (!handedOff) playable.playbackLease?.close()
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (failure: NetworkShareException) {
                if (selected()) playError = failure.reason.message
            } catch (_: Exception) {
                if (selected()) playError = NetworkShareException.Reason.UNREACHABLE.message
            }
        }
    }

    private fun push(level: Level) {
        stack = stack + level
        reload()
    }
}

@Composable
fun rememberNetworkShareBrowser(): NetworkShareBrowserState {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    val viewer = rememberNetworkFolderViewer()
    val browser = remember(viewer) { NetworkShareBrowserState(NetworkShareStore.shared(context), scope, viewer) }
    DisposableEffect(browser) { onDispose { browser.retire() } }
    return browser
}

/** Adds a share and reports the viewer-facing failure, or null on success. */
suspend fun NetworkShareStore.addReportingError(name: String, address: String, username: String, password: String): String? =
    try {
        add(name, address, username, password)
        null
    } catch (cancel: CancellationException) {
        throw cancel
    } catch (failure: NetworkShareException) {
        failure.reason.message
    } catch (_: Exception) {
        NetworkShareException.Reason.UNREACHABLE.message
    }

fun NetworkShareEntry.sizeLabel(): String? = size?.let { bytes ->
    val units = listOf("B", "KB", "MB", "GB", "TB")
    var value = bytes.toDouble()
    var unit = 0
    while (value >= 1000 && unit < units.lastIndex) { value /= 1000; unit++ }
    if (unit == 0) "$bytes B" else String.format(java.util.Locale.ROOT, "%.1f %s", value, units[unit])
}
