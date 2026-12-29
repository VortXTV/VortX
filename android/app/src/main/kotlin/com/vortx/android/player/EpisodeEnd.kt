package com.vortx.android.player

import androidx.compose.runtime.*
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.Playable
import com.vortx.android.skip.SkipTimeline
import com.vortx.android.ui.UiState
import com.vortx.android.ui.viewmodel.DetailViewModel

/** One accepted history mount. Never substitute the selection of a newer route for the playing episode. */
class EpisodeEndSession internal constructor(
    internal val vm: DetailViewModel?,
    private val video: Playable,
    private val admitted: () -> Boolean,
) {
    private val epoch = PlaybackOwnerEpoch.capture()
    internal val preload = if (vm?.routeType == MediaType.SERIES) NextEpisodePreloadSignal() else null
    internal var watchingCredits by mutableStateOf(false)
    internal var presentingCredits by mutableStateOf(false)
    internal var holdsCredits by mutableStateOf(false)
    internal var interaction = EpisodeEndInteraction()
    internal var terminal by mutableStateOf<(() -> Boolean)?>(null)
    internal var interactive by mutableStateOf(false)

    internal fun next(): Episode? {
        val model = vm ?: return null
        if (epoch == null || !PlaybackOwnerEpoch.isCurrent(epoch) || !admitted() || !model.isRouteAdmissionCurrent()) return null
        val detail = (model.meta.value as? UiState.Success)?.data ?: return null
        val selected = model.selectedEpisodeId.value ?: return null
        if (model.routeType != detail.type || !video.matchesEndSelection(detail, selected, model.routeId))
            return null
        val next = model.nextEpisode() ?: return null
        return next.takeIf { detail.acceptsEndDestination(it) }
    }

    internal fun accepts(episode: Episode) = !watchingCredits && terminal?.invoke() == true && episode.sameEndDestination(next())

    internal fun replay() {
        terminal = null
        interaction = EpisodeEndInteraction()
        holdsCredits = false
    }

    internal fun capture(end: PlayerState, engine: PlayerEngine, witness: (() -> Boolean)?, current: () -> Boolean) {
        terminal = { witness?.invoke() == true && end.stillEnded(engine.state.value) && current() }
    }
}

@Composable
internal fun rememberEpisodeEnd(
    vm: DetailViewModel?, identity: PlayerEpisodeHistoryIdentity, current: () -> Boolean,
): EpisodeEndSession {
    val admitted by rememberUpdatedState(current)
    return remember(vm, identity) { EpisodeEndSession(vm, identity.playable) { admitted() } }
}

/** Before EOF only a deliberate choice may leave the episode. The real end effect owns every automatic play. */
@Composable
internal fun BindEpisodeEnd(
    host: EpisodeEndSession?, state: PlayerState, engine: PlayerEngine, timeline: SkipTimeline,
    waiting: Boolean, tv: Boolean, remaining: Int?, keep: () -> Unit, skip: (() -> Unit)?,
    canInteract: () -> Boolean,
    play: (Episode) -> Unit, sources: (String) -> Unit, pause: () -> Unit,
) {
    host ?: return
    if (timeline.segments.isEmpty() && !state.hasEnded && !host.interactive) return
    val credits = timeline.canOfferCredits(state, waiting)
    val active = (state.hasEnded || credits) && canInteract()
    SideEffect { host.interactive = active }
    val vm = host.vm ?: return
    if (!active || host.watchingCredits || !credits) return
    val detail = vm.meta.collectAsStateWithLifecycle().value
    val selected = vm.selectedEpisodeId.collectAsStateWithLifecycle().value
    val episode = remember(host, detail, selected, state.seekLoad, state.seekRevision) { host.next() } ?: return
    fun current(): Boolean {
        val live = engine.state.value
        return canInteract() && !host.watchingCredits && state.seekLoad == live.seekLoad &&
            state.seekRevision == live.seekRevision && timeline.canOfferCredits(live, waiting) &&
            episode.sameEndDestination(host.next())
    }
    DisposableEffect(host, episode) {
        host.presentingCredits = true
        onDispose { host.presentingCredits = false }
    }
    UpNextOverlay(
        episode = episode, tv = tv, current = ::current, interaction = host.interaction,
        onKeepCredits = {
            host.holdsCredits = true
            keep()
        }, onSkipCredits = skip, skipSeconds = remaining,
        onPlayNow = { play(episode) }, onChooseSource = { sources(episode.id) },
        onCancel = { host.watchingCredits = true }, onPauseCredits = pause, onRetire = {},
    )
}

/** The offline handoff has already picked a specific managed file. Never use ambient Detail metadata. */
internal fun Playable.downloadedEndEpisode(): Episode {
    val target = requireNotNull(playbackContext)
    return Episode(target.videoId, episodeTitle.orEmpty(), requireNotNull(target.season), requireNotNull(target.episode))
}
