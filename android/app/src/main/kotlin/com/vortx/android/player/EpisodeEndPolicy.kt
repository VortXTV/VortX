package com.vortx.android.player

import com.vortx.android.catalog.DetailMetaRecoveryPolicy
import com.vortx.android.catalog.DetailMetaRecoveryPolicy.CatalogIdShape
import com.vortx.android.catalog.catalogueArtworkUrl
import com.vortx.android.engine.automaticEpisode
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.skip.SkipSegment
import com.vortx.android.skip.SkipSegments
import com.vortx.android.skip.SkipTimeline

internal data class EpisodeEndOptions(
    val autoplay: Boolean = true, val title: Boolean = true, val description: Boolean = true,
    val artwork: Boolean = true, val countdown: Boolean = true, val compact: Boolean = false,
) {
    fun encode(): Int = listOf(autoplay, title, description, artwork, countdown, compact)
        .foldIndexed(0) { i, bits, enabled -> if (enabled) bits or (1 shl i) else bits }

    // Only this projection can reach text, spoken labels and image requests. No show title fallback.
    fun preview(episode: Episode, protected: Boolean) = EpisodeEndPreview(
        episode.season, episode.episode,
        if (protected || !title) null else episode.title.trim().takeIf(String::isNotEmpty),
        if (protected || !description) null else episode.overview?.trim()?.takeIf(String::isNotEmpty),
        if (protected || !artwork) null else episode.thumbnail.catalogueArtworkUrl(),
    )

    companion object {
        fun decode(bits: Int?): EpisodeEndOptions {
            if (bits == null) return EpisodeEndOptions()
            val safe = bits.takeIf { it in 0..63 } ?: 0
            fun enabled(bit: Int) = (safe and bit) != 0
            return EpisodeEndOptions(enabled(1), enabled(2), enabled(4), enabled(8), enabled(16), enabled(32))
        }
    }
}

internal data class EpisodeEndPreview(
    val season: Int, val episode: Int, val title: String?, val description: String?, val artwork: String?,
)

internal enum class EndChoice { PLAY, SOURCES, CANCEL, AUTO }

/** One terminal offer. Count only time the viewer actually had to act, including after a lifecycle gap. */
internal class EpisodeEndClock {
    private var remainingMs = 6_000L
    private var lastActive: Long? = null
    private var consumed = false

    fun tick(now: Long, running: Boolean): Int {
        val delta = lastActive?.let { now - it }
        if (running && delta != null && delta in 1L..1_250L) remainingMs = (remainingMs - delta).coerceAtLeast(0)
        lastActive = now.takeIf { running }
        return ((remainingMs + 999) / 1_000).toInt()
    }

    fun claim(choice: EndChoice, current: Boolean): Boolean {
        if (consumed) return false
        if (current && choice == EndChoice.AUTO && (remainingMs > 0 || lastActive == null)) return false
        consumed = true
        return current
    }
}

internal fun Playable.matchesEndSelection(detail: MetaDetail, selected: String, routeId: String = detail.id): Boolean {
    if (privateSession != null || isTrailer || isLive || downloadedPlaybackAdmission != null ||
        detail.type != MediaType.SERIES || selected.isBlank()) return false
    val row = detail.automaticEpisode(selected) ?: return false
    if (!row.hasExplicitSeason || !row.hasExplicitEpisode || row.season <= 0 || row.episode <= 0) return false
    val context = playbackContext
    if (context != null && (!context.hasExplicitSeason || !context.hasExplicitEpisode ||
            context.contentId != detail.id || context.videoId != selected ||
            context.type != detail.type.id || context.season != row.season || context.episode != row.episode)) return false
    if (watchPartyVideoId != null && watchPartyVideoId != selected) return false
    val ref = mediaRef
    if (ref != null && (!ref.isSeries || ref.season != null && ref.season != row.season ||
            ref.episode != null && ref.episode != row.episode)) return false
    // Episode IDs may be opaque and reused across shows. Compare every available same-provider ID.
    fun agreesWithRef(series: CatalogIdShape): Boolean? = when (series) {
        is CatalogIdShape.Imdb -> ref?.imdb?.equals(series.id, ignoreCase = true)
        is CatalogIdShape.Tmdb -> if (series.media == DetailMetaRecoveryPolicy.TmdbMedia.MOVIE) false
            else ref?.tmdb?.let { it == series.id }
        else -> null
    }
    val effective = DetailMetaRecoveryPolicy.catalogIdShape(detail.id)
    val matchingSeries = agreesWithRef(effective)
    if (matchingSeries == false) return false
    // Recovery changes a non-IMDb route to the IMDb ID already recorded by this playback.
    if (routeId != detail.id && (context == null || effective !is CatalogIdShape.Imdb || effective.id != detail.id ||
            !DetailMetaRecoveryPolicy.isRecoverableNonImdb(routeId) ||
            agreesWithRef(DetailMetaRecoveryPolicy.catalogIdShape(routeId)) == false)) return false
    if (context != null || watchPartyVideoId != null) return true
    return matchingSeries == true && ref?.season == row.season && ref.episode == row.episode
}

internal fun MetaDetail.acceptsEndDestination(next: Episode) = next.sameEndDestination(automaticEpisode(next.id))

internal fun Episode.sameEndDestination(current: Episode?) = this == current && id.isNotBlank() &&
    hasExplicitSeason && hasExplicitEpisode && season > 0 && episode > 0 && mayAutoAdvance()

internal fun Long.isEndSeekTarget(durationMs: Long) =
    durationMs > 0L && this in 0L..durationMs && durationMs - this <= 1_000L

internal fun PlayerState.stillEnded(current: PlayerState) =
    hasEnded && current.hasEnded && !current.hasError && current.engineFallbackReason == null &&
        (!current.seekPending || seekPending && current.seekTargetMs == seekTargetMs &&
            seekTargetMs?.isEndSeekTarget(durationMs) == true) &&
        current.durationMs > 0 && current.durationMs == durationMs && current.seekLoad == seekLoad &&
        current.seekRevision == seekRevision

internal enum class EpisodeStopAction { REFRESH, NEXT, RETIRE }

internal fun episodeStopAction(hasNext: Boolean, cleanStop: Boolean, forced: Boolean) = when {
    cleanStop && hasNext -> EpisodeStopAction.NEXT
    cleanStop && forced -> EpisodeStopAction.RETIRE
    else -> EpisodeStopAction.REFRESH
}

internal enum class EpisodeRecoveryPanel { SWITCHING, RECONNECTING, NEXT, SOURCES }

internal fun episodeRecoveryPanel(switching: Boolean, refreshing: Boolean, hasNext: Boolean) = when {
    switching -> EpisodeRecoveryPanel.SWITCHING
    refreshing -> EpisodeRecoveryPanel.RECONNECTING
    hasNext -> EpisodeRecoveryPanel.NEXT
    else -> EpisodeRecoveryPanel.SOURCES
}

/** A brief buffer can separate the last presented frame from EOF. It proves no new position. */
internal fun PlayerState.lastPlayingFrame(previous: PlayerState?, failed: Boolean): PlayerState? = when {
    failed || hasError || seekPending || engineFallbackReason != null || isPaused && !hasEnded -> null
    hasEnded || isBuffering -> previous?.takeIf { it.seekLoad == seekLoad && it.seekRevision == seekRevision }
    hasPlaybackReceipt() -> this
    else -> null
}

internal fun episodeClosingWindowMs(durationMs: Long) = minOf(30_000L, durationMs / 50)

/** A failed source can offer a deliberate Next near the end. Never use this to confirm progress or autoplay. */
internal fun PlayerState.canOfferRecoveryNext(playable: Playable, stalled: Boolean, admittedPositionMs: Long): Boolean {
    if ((!hasEnded && !hasError && !stalled) || engineFallbackReason != null ||
        playable.isLive || playable.isTrailer || playable.privateSession != null || durationMs <= 0 ||
        isJunkPlayerDuration(durationMs, playable) ||
        (startupEvidence != PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME &&
            startupEvidence != PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) return false
    // A seek target or a reset error clock cannot replace a position the mounted player reached.
    val position = if (seekPending || positionMs == 0L) admittedPositionMs else positionMs
    return position in 1..durationMs && durationMs - position <= episodeClosingWindowMs(durationMs)
}

/** No percentage heuristic. A prompt before EOF needs the active, final, story-safe credits span. */
internal fun SkipTimeline.canOfferCredits(state: PlayerState, waiting: Boolean): Boolean {
    if (waiting || state.hasEnded || state.hasError || state.isBuffering || state.isPaused || state.seekPending ||
        state.engineFallbackReason != null || state.positionMs !in 1 until state.durationMs ||
        holdsAdvance(state.positionMs)) return false
    val segment = SkipSegments.activeAt(segments, state.positionMs) ?: return false
    return segment.kind == SkipSegment.Kind.CREDITS && !segment.manualOnly && !segment.serverPrompt &&
        segment.end.isFinite() && segment.end * 1_000 >= state.durationMs - 1_000
}

/** A clean stop in proven final credits can offer the normal Up Next, never grant a completion write. */
internal fun SkipTimeline.canHandoffLateCredits(
    end: PlayerState, played: PlayerState?, playable: Playable, waiting: Boolean,
): Boolean {
    if (played == null || playable.userForcedSource || !end.hasEnded || end.hasError || end.isBuffering ||
        end.seekPending || !end.isRejectedPlayerEnd(playable) || !end.canOfferRecoveryNext(playable, false, 0L) ||
        end.startupEvidence != played.startupEvidence || end.durationMs != played.durationMs ||
        end.seekLoad != played.seekLoad || end.seekRevision != played.seekRevision ||
        end.positionMs - played.positionMs !in 0L..2_000L || !played.hasPlaybackReceipt() ||
        !canOfferCredits(played, waiting)) return false
    return SkipSegments.activeAt(segments, end.positionMs) == SkipSegments.activeAt(segments, played.positionMs)
}

/** Only mpv can collect a new file-end witness after a seek, once the native clock has landed. */
internal fun PlayerState.hasEpisodeInputClock() = !seekPending && seekLoad > 0L &&
    (seekRevision == seekLoad || seekRevision > seekLoad && seekLandingMs != null &&
        startupEvidence == PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)

/** Only a short gap in a long episode can be a duration overstatement. A live,
 * moving decoder and the exact source's complete input are independent witnesses. */
internal class EpisodeClosingFrames {
    var last: PlayerState? = null
        private set
    private var movedAt: Long? = null

    fun observe(state: PlayerState, failed: Boolean, nowMs: Long) {
        val prior = last
        val frame = state.lastPlayingFrame(prior, failed)
        last = frame
        if (state.isBuffering || prior == null || frame == null || prior.seekLoad != frame.seekLoad ||
            prior.seekRevision != frame.seekRevision || prior.durationMs != frame.durationMs ||
            prior.startupEvidence != frame.startupEvidence || frame.positionMs - prior.positionMs !in 0L..2_000L)
            movedAt = null
        else if (frame.positionMs > prior.positionMs) movedAt = nowMs
    }

    fun canHandoff(end: PlayerState, playable: Playable, timeline: SkipTimeline, waiting: Boolean,
                   autoplay: Boolean, nowMs: Long, readToEnd: () -> Boolean): Boolean {
        val played = last ?: return false
        val movement = movedAt ?: return false
        if (!autoplay || waiting || nowMs - movement !in 0L..2_000L || end.durationMs < 600_000L ||
            !end.hasEnded || end.hasError || end.isBuffering || !end.hasEpisodeInputClock() ||
            !end.isRejectedPlayerEnd(playable) ||
            !end.canOfferRecoveryNext(playable, false, 0L) || end.startupEvidence != played.startupEvidence ||
            end.durationMs != played.durationMs || end.seekLoad != played.seekLoad ||
            end.seekRevision != played.seekRevision || end.positionMs - played.positionMs !in 0L..2_000L ||
            played.isPaused || !played.hasPlaybackReceipt() || timeline.holdsAdvance(played.positionMs)) return false
        if (timeline.segments.any { it.kind == SkipSegment.Kind.CREDITS || it.end * 1000.0 > played.positionMs } &&
            (!timeline.canOfferCredits(played, waiting) ||
                SkipSegments.activeAt(timeline.segments, end.positionMs) != SkipSegments.activeAt(timeline.segments, played.positionMs)))
            return false
        return readToEnd()
    }
}
