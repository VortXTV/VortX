package com.vortx.android.ui.components

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sources.ResolvedPin
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.sources.SourceQuickFilterIndex
import com.vortx.android.sources.SourceSortPolicy
import com.vortx.android.usenet.UsenetReleaseMemory
import com.vortx.android.sources.SourceQuickFilters
import com.vortx.android.sources.sourceSearchFacts
import java.lang.ref.WeakReference
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/** The phone rebuilds the outer list for its add-on filter. Keep only the same ordered group objects. */
internal class SourceFilterRows(private val rows: List<StreamGroup>) {
    override fun equals(other: Any?): Boolean = other is SourceFilterRows &&
        (rows === other.rows || rows.size == other.rows.size && rows.indices.all { rows[it] === other.rows[it] })

    override fun hashCode(): Int = rows.fold(1) { hash, group -> 31 * hash + System.identityHashCode(group) }
}

/** Keep the already admitted rows visible while scoring. A replacement publication,
 *  title or profile owns new state, so an older job cannot publish into it. */
@Composable
internal fun rememberManualBest(
    scope: Any, groups: List<StreamGroup>, prefs: SourcePrefsSnapshot, pin: ResolvedPin?,
    releases: UsenetReleaseMemory.Snapshot,
): List<StreamGroup> {
    if (!prefs.useAddonOrder || groups.isEmpty()) return groups
    val displayed = remember(scope, SourceFilterRows(groups), prefs, pin, releases) { mutableStateOf(groups) }
    LaunchedEffect(displayed) {
        displayed.value = withContext(Dispatchers.Default) {
            SourceSortPolicy.manualBest(groups, prefs, pin, releases)
        }
    }
    return displayed.value
}

@Composable
internal fun rememberSourceFilterSession(
    scope: Any, groups: List<StreamGroup>, currentCacheRevision: Long,
): SourceFilterSession {
    val profiles = ProfileStore.sharedOrNull()
    val viewer = profiles?.activeProfile?.collectAsState()?.value?.id
    // A picker can reopen and close on the same profile without changing its ID.
    val selection = profiles?.preparedPlaybackChanges?.collectAsState()?.value
    val access = profiles?.preparedPlaybackAccess
    val work = remember(scope, viewer, selection, access, currentCacheRevision) { SourceFilterWork() }
    return remember(work, SourceFilterRows(groups)) {
        SourceFilterSession(groups, ::sourceSearchFacts, work = work, current = {
            profiles?.activeProfile?.value?.id == viewer && profiles?.preparedPlaybackAccess === access &&
                DebridKeys.credentialRevision.value == currentCacheRevision
        })
    }
}

/** Shared only within this viewer, credential revision, episode and mounted list. A discarded
 * snapshot need not stay alive just to save parsing work on a subsequent publication. */
internal class SourceFilterWork {
    val gate = Mutex()
    var previous: WeakReference<SourceQuickFilterIndex>? = null
}

internal class SourceFilterSession(
    groups: List<StreamGroup>,
    facts: (StreamSource) -> List<String>,
    private val current: () -> Boolean = { true },
    private val work: SourceFilterWork = SourceFilterWork(),
) {
    private val index = SourceQuickFilterIndex(groups, facts)

    /** Plain rows, Clear and cache-only choices need no documents or format parsing. */
    fun immediate(filters: SourceQuickFilters, revision: Long): List<StreamGroup>? =
        if (filters.search.isActive || filters.range != null || filters.codec != null) null
        else index.matchingGroups(filters, revision)

    suspend fun resolve(filters: SourceQuickFilters, revision: Long): List<StreamGroup> =
        withContext(Dispatchers.Default) {
            work.gate.withLock {
                fun checkpoint() {
                    ensureActive()
                    if (!current()) throw CancellationException("Source list changed")
                }
                checkpoint()
                if (filters.search.isActive) {
                    val previous = work.previous?.get()
                    if (previous !== index) {
                        if (previous != null) index.reuseDocuments(previous, ::checkpoint)
                        work.previous = WeakReference(index)
                    }
                }
                index.matchingGroups(filters, revision, ::checkpoint).also { checkpoint() }
            }
        }

    /** Each request owns its publication slot. Stale rows cannot be selected during a replacement. */
    @Composable
    fun matchingGroups(filters: SourceQuickFilters, revision: Long): List<StreamGroup>? {
        val slot = remember(this, filters, revision) {
            mutableStateOf(immediate(filters, revision))
        }
        if (slot.value == null) {
            LaunchedEffect(slot) {
                val next = resolve(filters, revision)
                ensureActive()
                if (current()) slot.value = next
            }
        }
        return slot.value.takeIf { current() }
    }
}
