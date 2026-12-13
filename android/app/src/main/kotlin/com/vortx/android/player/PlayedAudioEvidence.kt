package com.vortx.android.player

import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalContext
import com.vortx.android.VortXApplication
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.TrackViewer
import com.vortx.android.sources.VerifiedTrackFacts
import com.vortx.android.sources.VerifiedTrackFactsStore
import com.vortx.android.sources.playedAudioKey
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

internal data class PlayedAudioEvidence(val key: VerifiedTrackFacts.FileKey, val reading: VerifiedTrackFacts.Reading)

private val audioTag = Regex("[A-Za-z]{2,3}(?:[-_][A-Za-z]{2}|[-_][0-9]{3})?")

private fun confirmedLanguage(value: String?): String? {
    if (value == null || !audioTag.matches(value) || !isKnownAudioLanguage(value)) return null
    val base = value.lowercase().substringBefore('-').substringBefore('_')
    // A three-letter code without an explicit mapping must not turn into another language by truncation.
    return if (base.length == 3) TrackSelector.twoLetterFromTable(base) else base
}

/** Only the audio that was selected when this exact file played. Track titles and subtitle inventories
 * cannot establish origin, and a video declaration alone cannot establish decoder support. */
internal fun playedAudioEvidence(
    playable: Playable, source: StreamSource, state: PlayerState, profile: String, owner: PlaybackOwnerToken,
): PlayedAudioEvidence? {
    val context = playable.playbackContext ?: return null
    val key = source.playedAudioKey() ?: return null
    if (!playable.isTorrent || !playable.viaStreamingServer || playable.streamingServerRoute != null ||
        playable.isLive || playable.isTrailer || playable.communityJsTransport || playable.audioUrl != null ||
        playable.transportUrl != null || playable.mountIdentity == null || playable.downloadedPlaybackAdmission != null ||
        context.nativeSessionRevision == null || context.owner.profileId != profile || context.videoId.isBlank() ||
        context.videoId != playable.watchPartyVideoId || context.type !in setOf("movie", "series") ||
        source.nativePlaybackToken.isNullOrBlank() ||
        playable.torrentObservation?.admitsFile(playable.url, source.infoHash, source.indexedTorrentEvidence, owner) != true ||
        !playable.providerIsCurrent()) return null
    return heardAudio(playable, state)?.let { PlayedAudioEvidence(key, it) }
}

private fun heardAudio(playable: Playable, state: PlayerState): VerifiedTrackFacts.Reading? {
    if (state.startupEvidence != PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME &&
        state.startupEvidence != PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK) return null
    if (state.hasError || state.hasEnded || state.engineFallbackReason != null || state.isPaused || state.isBuffering ||
        state.positionMs !in 1L until state.durationMs || !canReportPlayerProgress(playable, state.positionMs, state.durationMs) ||
        state.metadata.width <= 0 || state.metadata.height <= 0 || state.metadata.audioCodec.isNullOrBlank() ||
        !state.matchesDecodedAudio()) return null
    val track = state.audioTracks.singleOrNull { it.selected } ?: return null
    if (!track.fileAudio || state.audioTracks.count { it.id == track.id } != 1) return null
    val language = confirmedLanguage(track.lang) ?: return null
    if (language != confirmedLanguage(state.metadata.audioLanguage)) return null
    val channels = track.channels.takeIf { it in 1..32 && it == state.metadata.audioChannels }
    return VerifiedTrackFacts.Reading(audio = listOf(VerifiedTrackFacts.Reading.Audio(language, channels, null)))
}

/** Observe an accepted load without polling or doing cold preferences reads in the owner gate. */
@Composable
internal fun RecordPlayedAudio(
    viewer: TrackViewer, playable: Playable, source: StreamSource, engine: PlayerEngine, state: PlayerState,
    admit: (() -> Boolean) -> Boolean,
) {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return
    val saved = remember(engine, playable.mountIdentity) { mutableSetOf<PlayedAudioEvidence>() }
    LaunchedEffect(engine, playable.mountIdentity, source, state.audioTracks, state.metadata, state.startupEvidence,
        state.isPaused, state.isBuffering, state.positionMs > 0L, state.durationMs) {
        if (saved.size >= VerifiedTrackFacts.MAX_AUDIO_TRACKS || !viewer.retainedBy(TrackViewer.current(app))) return@LaunchedEffect
        fun sample() = playedAudioEvidence(playable, source, engine.state.value, viewer.profileId, viewer.epoch)
        val evidence = sample()?.takeUnless { it in saved } ?: return@LaunchedEffect
        try {
            val store = withContext(Dispatchers.IO) {
                VerifiedTrackFactsStore.shared(app).also { it.snapshot(viewer.scope) }
            }
            if (sample() != evidence) return@LaunchedEffect
            if (admit {
                viewer.retainedBy(TrackViewer.current(app)) && playable.torrentObservation?.admits(playable.url) == true &&
                    heardAudio(playable, engine.state.value) == evidence.reading &&
                    store.record(evidence.reading, evidence.key, expectedOwner = viewer.scope)
            }) saved.add(evidence)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            // An unavailable local memory must never interrupt playback.
        }
    }
}
