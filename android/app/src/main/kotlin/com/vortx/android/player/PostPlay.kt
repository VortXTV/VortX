package com.vortx.android.player

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.R
import com.vortx.android.catalog.CollectionClient
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.NativeCatalogRepository
import com.vortx.android.home.HomeRailPreferences
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.person.TMDBPersonClient
import com.vortx.android.ui.UiState
import com.vortx.android.ui.components.RecommendationEdits
import com.vortx.android.ui.components.rememberRecommendations
import com.vortx.android.ui.screens.SettingsSection
import com.vortx.android.ui.screens.ToggleRow
import com.vortx.android.ui.viewmodel.DetailViewModel
import com.vortx.android.ui.viewmodel.boundedDetailRecoveryLookup
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
internal fun PostPlaySetting() {
    val owner = rememberRecommendations()?.snapshot?.owner ?: return
    val memory = HomeRailPreferences.shared(LocalContext.current).recommendations
    var checked by remember(owner) { mutableStateOf(memory.postPlayEnabled(owner)) }
    SettingsSection(title = stringResource(R.string.post_play_heading), footer = null) {
        ToggleRow(stringResource(R.string.post_play_setting), stringResource(R.string.post_play_detail), checked) { enable ->
            if (owner.current()) {
                memory.setPostPlay(owner, enable)
                checked = memory.postPlayEnabled(owner)
            }
        }
    }
}

/** This cache lives only as long as the admitted Detail. No discovery, posters or playback lookups at EOF. */
internal class PostPlayCatalog(private val repo: NativeCatalogRepository) {
    class Shelf(
        val owner: ContinueWatchingOwner, val collection: CollectionClient.MovieCollection?,
        val related: List<MetaItem>, val current: () -> Boolean, val visible: (MetaItem) -> Boolean,
    )

    var shelf: Shelf? = null

    suspend fun picks(source: Shelf, detail: MetaDetail, release: Boolean, current: () -> Boolean) =
        loadPostPlay(source.owner, current, history = {
            withContext(Dispatchers.IO) { repo.playbackHistorySnapshot(source.owner).getOrNull() }
        }) { history ->
            postPlayPicks(detail, release, source.collection, source.related, history, source.visible)
        }
}

@Composable
internal fun BindPostPlayCatalog(
    vm: DetailViewModel, detail: MetaDetail?, edits: RecommendationEdits?,
    collection: CollectionClient.MovieCollection?, related: List<MetaItem>,
) {
    val catalog = vm.postPlay ?: return
    val memory = HomeRailPreferences.shared(LocalContext.current).recommendations
    val shelf = remember(vm, detail?.id, detail?.type, edits, collection, related) {
        val owner = edits?.snapshot?.owner
        if (owner == null || !memory.postPlayEnabled(owner) || detail?.id != vm.routeId || detail.type != vm.routeType) null
        else PostPlayCatalog.Shelf(owner.native, collection, related,
            current = { memory.postPlayEnabled(owner) && edits.current() },
            visible = { item -> edits.snapshot.related(listOf(item)).isNotEmpty() })
    }
    SideEffect { catalog.shelf = shelf }
}

private class PostPlayVisit(
    val vm: DetailViewModel, val catalog: PostPlayCatalog, val source: PostPlayCatalog.Shelf,
    val release: Boolean, val detail: MetaDetail, val ownsEnd: () -> Boolean,
)

/** Installed in the player's existing end effect. A rejected offer leaves the original handoff untouched. */
@Composable
internal fun rememberPostPlay(
    session: PlayerPlaybackSessionKey, video: Playable, host: PlayerBrowseHost?, tv: Boolean,
    eligible: () -> Boolean, exit: () -> Unit, engine: PlayerEngine, coordinator: PlayerSourceSwitchCoordinator,
): (PlayerState) -> Boolean {
    val latestSession by rememberUpdatedState(session)
    val latestEngine by rememberUpdatedState(engine)
    val latestHost by rememberUpdatedState(host)
    val allowed by rememberUpdatedState(eligible)
    val close by rememberUpdatedState(exit)
    var offer by remember(session) { mutableStateOf<PostPlayVisit?>(null) }
    fun current(visit: PostPlayVisit): Boolean {
        val live = latestHost ?: return false
        return latestSession == session && visit.ownsEnd() && live.vm === visit.vm && live.owner == visit.source.owner &&
            video.matchesPostPlayOwner(visit.source.owner) &&
            visit.catalog.shelf === visit.source && live.current() && live.postPlayAllowed() &&
            visit.source.current() && allowed() && visit.vm.isRouteAdmissionCurrent() &&
            visit.vm.releaseOrder.value == visit.release
    }
    val visit = offer
    if (visit != null) {
        val state by visit.vm.meta.collectAsStateWithLifecycle()
        val selected by visit.vm.selectedEpisodeId.collectAsStateWithLifecycle()
        val detail = (state as? UiState.Success)?.data
        val complete = remember(visit, detail, selected) {
            detail?.id == visit.detail.id && detail.type == visit.detail.type && detail.completedForPostPlay(video, selected)
        }
        fun active() = offer === visit && complete && visit.vm.meta.value === state &&
            visit.vm.selectedEpisodeId.value == selected && current(visit)
        fun retire() {
            if (offer === visit) offer = null
        }
        fun finish(target: MetaItem? = null) {
            if (!active()) return retire()
            val navigation = latestHost
            offer = null
            close()
            if (target != null && visit.source.current()) navigation?.open?.invoke(target)
        }
        var picks by remember(visit) { mutableStateOf(emptyList<PostPlayPick>()) }
        var opening by remember(visit) { mutableStateOf(false) }
        val scope = rememberCoroutineScope()
        if (!active()) {
            LaunchedEffect(visit) { retire() }
        } else {
            LaunchedEffect(visit) {
                val rows = visit.catalog.picks(visit.source, visit.detail, visit.release, ::active)
                ensureActive()
                when {
                    !active() -> retire()
                    rows.isEmpty() -> finish()
                    else -> picks = rows
                }
            }
            PostPlayStrip(picks, tv, opening, onOpen = { card ->
                if (!opening && active() && picks.any { it.item === card }) {
                    opening = true
                    scope.launch {
                        val target = postPlayDestination(card, visit.detail.id, ::active) { id, type ->
                            boundedDetailRecoveryLookup(timeoutMs = 6_000L) {
                                TMDBPersonClient.recommendationSeed(id, type, visit.source.current)
                            }
                        }
                        finish(target?.takeIf(visit.source.visible))
                    }
                }
            }, onDismiss = { finish() })
        }
    }
    return begin@{ end ->
        val vm = latestHost?.vm ?: return@begin false
        val catalog = vm.postPlay ?: return@begin false
        val source = catalog.shelf ?: return@begin false
        val detail = (vm.meta.value as? UiState.Success)?.data ?: return@begin false
        val ownsEnd = coordinator.capturePostPlayEnd(session.outerSessionId, end) ?: return@begin false
        val next = PostPlayVisit(vm, catalog, source, vm.releaseOrder.value, detail) {
            latestEngine === engine && ownsEnd(engine.state.value)
        }
        if (!current(next) || detail.id != vm.routeId || detail.type != vm.routeType ||
            vm.nextEpisode() != null || !detail.completedForPostPlay(video, vm.selectedEpisodeId.value)) return@begin false
        offer = next
        true
    }
}
