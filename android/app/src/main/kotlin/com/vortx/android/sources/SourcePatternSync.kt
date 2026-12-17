package com.vortx.android.sources

import com.vortx.android.engine.NativeAccountCoordinator
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.getAndUpdate
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/** A read-only projection of the admitted profile. No polling, network requests or import migration. */
internal object SourcePatternSync {
    class Snapshot(
        val viewer: SourceLimitViewer,
        val capture: NativeAccountCoordinator.PatternCapture,
        val kids: Boolean,
        val generation: Long,
    )

    private val observedViewer = MutableStateFlow<SourceLimitViewer?>(null)
    private val generation = MutableStateFlow(0L)
    private val refresh = MutableStateFlow(0L)
    private val projection = MutableStateFlow<Snapshot?>(null)
    val state = projection.asStateFlow()

    fun invalidate() {
        generation.update { it + 1 }
        if (projection.getAndUpdate { null } != null) SourceSettingsRevision.sharedPatternsChanged()
        requestRefresh()
    }

    // A viewer can finish opening after a profile notification, including a PIN unlock.
    fun observe(viewer: SourceLimitViewer) { observedViewer.value = viewer }
    fun requestRefresh() { refresh.update { it + 1 } }

    fun install(scope: CoroutineScope, accounts: NativeAccountCoordinator, store: SourcePatternStore) {
        val profiles = ProfileStore.sharedOrNull() ?: return
        scope.launch {
            // This signal covers account mounts, profile changes and full peer merges, never playback ticks.
            combine(accounts.playlistChanges, profiles.activeProfile, observedViewer, refresh) { _, _, _, _ -> Unit }
                .collectLatest {
                    val epoch = generation.value
                    val viewer = sourceLimitViewer()?.takeIf { store.enabled(it) }
                    val snapshot = if (viewer == null) null else try {
                        val capture = accounts.captureSourcePatterns()
                        val profile = profiles.active
                        if (profile != null && capture.target.accountId == LastStreamStore.confirmedOwner() &&
                            capture.target.profileId == profile.id && store.enabled(viewer)) {
                            Snapshot(viewer, capture, profile.isKids, epoch)
                        } else null
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) { null }
                    if (generation.value != epoch) return@collectLatest
                    val previous = projection.getAndUpdate { if (generation.value == epoch) snapshot else it }
                    if (previous?.viewer != snapshot?.viewer || previous?.kids != snapshot?.kids ||
                        previous?.capture?.revision != snapshot?.capture?.revision) {
                        SourceSettingsRevision.sharedPatternsChanged()
                    }
                }
        }
    }

    fun current(original: Snapshot, store: SourcePatternStore): Boolean {
        val live = state.value ?: return false
        return original.generation == generation.value && live.generation == original.generation &&
            !original.kids && ProfileStore.sharedOrNull()?.active?.isKids == false &&
            live.viewer == original.viewer && live.capture.revision == original.capture.revision &&
            store.enabled(original.viewer)
    }

    suspend fun save(
        accounts: NativeAccountCoordinator,
        store: SourcePatternStore,
        original: Snapshot,
        next: SourcePatternList,
    ): Boolean = withContext(Dispatchers.IO) {
        try {
            if (!current(original, store)) return@withContext false
            accounts.saveSourcePatterns(original.capture, next) { current(original, store) }
            true
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        } finally { requestRefresh() }
    }
}
