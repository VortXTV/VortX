package com.vortx.android.player

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.View
import android.view.SurfaceView
import android.widget.FrameLayout
import android.os.SystemClock
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.viewinterop.AndroidView
import androidx.media3.common.C
import androidx.media3.common.Format
import androidx.media3.common.MediaItem
import androidx.media3.common.Metadata
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Timeline
import androidx.media3.extractor.metadata.id3.ChapterFrame
import androidx.media3.extractor.metadata.id3.TextInformationFrame
import androidx.media3.common.TrackSelectionOverride
import androidx.media3.common.Tracks
import androidx.media3.common.text.Cue
import androidx.media3.common.text.CueGroup
import androidx.media3.common.util.NetworkTypeObserver
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.hls.HlsManifest
import androidx.media3.exoplayer.hls.playlist.HlsMediaPlaylist
import com.vortx.android.engine.ArchiveReplayPolicy
import com.vortx.android.trailer.TrailerPictureProgress
import com.vortx.android.trailer.recordTrailerPlaylistError
import com.vortx.android.trailer.retainTrailerBackBuffer
import com.vortx.android.iptv.LiveProgrammeAccess
import androidx.media3.datasource.DefaultHttpDataSource
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.DecoderCounters
import androidx.media3.exoplayer.DecoderReuseEvaluation
import androidx.media3.exoplayer.analytics.AnalyticsListener
import androidx.media3.exoplayer.audio.AudioSink
import com.vortx.android.player.warm.NextVideoPlayback
import com.vortx.android.player.audio.AudioRoute
import androidx.media3.exoplayer.hls.HlsMediaSource
import androidx.media3.exoplayer.source.ConcatenatingMediaSource2
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.exoplayer.source.MediaSource
import androidx.media3.exoplayer.source.MergingMediaSource
import androidx.media3.exoplayer.source.ProgressiveMediaSource
import androidx.media3.exoplayer.source.SingleSampleMediaSource
import androidx.media3.exoplayer.upstream.DefaultBandwidthMeter
import androidx.media3.exoplayer.video.VideoFrameMetadataListener
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import androidx.media3.ui.SubtitleView
import com.vortx.android.player.warm.PreparedTransportFallback
import com.vortx.android.diagnostics.DiagnosticsLog
import com.vortx.android.mediaserver.JellyfinVideoRoute
import com.vortx.android.mediaserver.JellyfinVideoSource
import com.vortx.android.mediaserver.MediaServerPlayback
import com.vortx.android.mediaserver.serverAccessEnded
import com.vortx.android.model.Playable
import com.vortx.android.communityjs.CommunityJsMedia3DataSourceFactory
import com.vortx.android.player.extras.KeepPlayingBackgroundSetting
import com.vortx.android.player.tuning.AdaptiveTuning
import com.vortx.android.player.subtitles.Media3EmbeddedReferenceCapture
import com.vortx.android.player.subtitles.Media3ReferenceExtractorsFactory
import com.vortx.android.player.subtitles.Media3ReferenceDataSourceFactory
import com.vortx.android.player.subtitles.Media3AddonSubtitleParser
import com.vortx.android.player.subtitles.Media3ReferenceWait
import com.vortx.android.player.subtitles.SubtitleCuePresentation
import com.vortx.android.player.subtitles.SubtitleMountBase
import com.vortx.android.player.subtitles.SubtitleReferencePresentationCore
import com.vortx.android.player.subtitles.SubtitleTimingMemory
import com.vortx.android.player.subtitles.SubtitleTimingState
import com.vortx.android.player.subtitles.TimedCue
import com.vortx.android.player.subtitles.SubtitleReferencePresentation
import com.vortx.android.player.subtitles.SubtitleReferenceQuery
import com.vortx.android.player.subtitles.ReferenceOutcome
import com.vortx.android.player.subtitles.SubtitleAlignmentWork
import com.vortx.android.player.subtitles.SubtitleAlignmentFile
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.withContext
import java.io.InputStream
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow

// DefaultMediaSourceFactory discovers the DASH module on the classpath. Keep every ordinary
// factory on its previous formats. Only the dedicated reference test can build a DASH source.
@UnstableApi
internal fun isOrdinaryDash(url: String): Boolean =
    androidx.media3.common.util.Util.inferContentTypeForUriAndMimeType(Uri.parse(url), null) == C.CONTENT_TYPE_DASH

/** Media3 has no unambiguous hearing-impaired audio flag. Enhanced dialogue is a different role. */
internal fun media3TrackDisposition(type: Int, roles: Int, selection: Int) = TrackDisposition(
    described = type == C.TRACK_TYPE_AUDIO && (roles and C.ROLE_FLAG_DESCRIBES_VIDEO) != 0,
    sdh = type == C.TRACK_TYPE_TEXT && (roles and C.ROLE_FLAG_DESCRIBES_MUSIC_AND_SOUND) != 0 &&
        roles and (C.ROLE_FLAG_TRANSCRIBES_DIALOG or C.ROLE_FLAG_CAPTION) != 0,
    commentary = (roles and C.ROLE_FLAG_COMMENTARY) != 0,
    containerDefault = (selection and C.SELECTION_FLAG_DEFAULT) != 0,
    original = if (type == C.TRACK_TYPE_AUDIO && (roles and C.ROLE_FLAG_DUB) != 0) false else null,
)

/// Map Media3 [Tracks] to the chrome's [PlayerTrack] lists. The engine-native id is the group index
/// encoded with the track index inside it, so [selectAudioTrack] / [selectSubtitleTrack] can rebuild
/// the override. Kept simple: one entry per selectable format.
internal data class MappedTracks(val audio: List<PlayerTrack>, val subs: List<PlayerTrack>,
                                val unsupportedAudio: Boolean, val unsupportedSubs: Boolean)

@UnstableApi
internal fun mapMedia3Tracks(tracks: Tracks, serverFile: Boolean): MappedTracks {
    val audio = mutableListOf<PlayerTrack>()
    val subs = mutableListOf<PlayerTrack>()
    var unsupportedAudio = false
    var unsupportedSubs = false
    tracks.groups.forEachIndexed { groupIndex, group ->
        if (group.type != C.TRACK_TYPE_AUDIO && group.type != C.TRACK_TYPE_TEXT) return@forEachIndexed
        for (trackIndex in 0 until group.length) {
            val id = media3SelectableTrackId(groupIndex, trackIndex, group.getTrackSupport(trackIndex))
            if (id == null) {
                if (group.type == C.TRACK_TYPE_AUDIO) unsupportedAudio = true else unsupportedSubs = true
                continue
            }
            val format = group.getTrackFormat(trackIndex)
            val entry = PlayerTrack(
                id = id,
                title = format.label ?: format.language ?: "Track ${audio.size + subs.size + 1}",
                lang = format.language,
                selected = group.isTrackSelected(trackIndex),
                inspection = if (group.type == C.TRACK_TYPE_TEXT) SubtitleInspection.of(
                    format.sampleMimeType,
                    external = format.id?.takeIf { it.isNotBlank() }?.startsWith("vortx-sidecar:"),
                    protected = format.cryptoType != C.CRYPTO_TYPE_NONE || format.drmInitData != null,
                    wrappedMime = format.codecs,
                ) else null,
                fileAudio = group.type == C.TRACK_TYPE_AUDIO &&
                    (!serverFile ||
                        format.cryptoType == C.CRYPTO_TYPE_NONE && format.drmInitData == null),
                // Carry the container's forced disposition so TrackSelector's forced-subtitle policy
                // can key off the flag (not the title text), matching the mpv engine.
                forced = (format.selectionFlags and C.SELECTION_FLAG_FORCED) != 0,
                disposition = media3TrackDisposition(group.type, format.roleFlags, format.selectionFlags)
                    .withHearingLabel(group.type, group.getTrackSupport(trackIndex), format.label, format.labels),
                // Audio channel count for the fidelity tie-break (0 for non-audio; NO_VALUE there).
                channels = if (group.type == C.TRACK_TYPE_AUDIO && format.channelCount != Format.NO_VALUE) {
                    format.channelCount
                } else {
                    0
                },
            )
            when (group.type) {
                C.TRACK_TYPE_AUDIO -> audio.add(entry)
                C.TRACK_TYPE_TEXT -> subs.add(entry)
                else -> Unit
            }
        }
    }
    return MappedTracks(audio, subs, unsupportedAudio, unsupportedSubs)
}

/// The Media3/ExoPlayer [PlayerEngine]: the DV/Atmos-preferred engine AND the runtime fallback when
/// libmpv is unavailable. This is the same ExoPlayer setup the original [PlayerScreen] carried (one
/// [ExoPlayer] built with [DefaultRenderersFactory], rendered through a [PlayerView] as a SurfaceView),
/// now behind the engine-agnostic seam so the chrome does not care which engine is live.
///
/// DV / Atmos: we do NOT hand-pick codecs. [DefaultRenderersFactory] already does the DV -> HEVC/AVC/AV1
/// fallback against the device's real decoders, and [androidx.media3.exoplayer.audio.DefaultAudioSink]
/// negotiates Atmos/E-AC3-JOC/TrueHD passthrough against the device's AudioCapabilities. That is exactly
/// why the router sends DV/Atmos here.
@UnstableApi
class ExoPlayerEngine(context: Context, initial: Playable) : PlayerEngine, DownloadCaptionRenderer, StreamSubtitleRenderer, CaptionReadingSource, SceneOutput, PlaybackMeterSource, PictureRenderer, TvDisplayLoadOwner {

    private val appContext = context.applicationContext

    // The optional limiter belongs to this engine and its original owner, never to the device volume.
    @Volatile private var originalPlaybackOwner: PlaybackOwnerToken? = null
    private val soundRules = currentSoundRules(appContext)
    private val gain = PlaybackGain { originalPlaybackOwner?.isActive == true }.also { gain ->
        gain.setCeiling(soundRules.ceiling)
    }
    private val routedAudio = Media3RoutedAudio()
    private val player: ExoPlayer = buildPlayer(appContext, initial)
    private val episodeAudio = Media3EpisodeAudio()

    /**
     * Build the ExoPlayer. The renderers factory is always [DefaultRenderersFactory] (the DV/Atmos codec
     * fallback this engine exists for). With [BufferTuningSetting] on we attach:
     *   - [VortxExoLoadControl]: a deeper, RAM-tier-sized buffer so a 4K VBR peak is not starved.
     *   - A [DefaultBandwidthMeter] seeded from a fresh measurement for this host and network when available.
     * With the flag off, neither is set and the stock buffer policy applies.
     */
    private fun buildPlayer(context: Context, initial: Playable): ExoPlayer {
        val builder = ExoPlayer.Builder(context, Media3PlaybackGain(context, gain, routedAudio))
        if (BufferTuningSetting.isEnabled(context)) {
            // Adaptive plan = merged RAM tier + viewer buffer intent + freshest link sweep. At the default
            // BALANCED intent with no sweep it reproduces the merged RAM-tier LoadControl exactly.
            val measured = AdaptiveTuning.measuredLink(context, initial)
            val plan = AdaptiveTuning.currentPlan(context, measured)
            builder.setLoadControl(VortxExoLoadControl.create(plan, initial.retainTrailerBackBuffer(plan.targetBufferBytes)))
            builder.setBandwidthMeter(
                DefaultBandwidthMeter.Builder(context)
                    // The one-argument overload sets every network type. A Wi-Fi measurement must
                    // not become the mobile estimate when Media3 resets after a network change.
                    .setInitialBitrateEstimate(AdaptiveTuning.initialBitrateEstimate(null))
                    .apply {
                        if (measured != null) {
                            val type = NetworkTypeObserver.getInstance(context).networkType
                            if (type != C.NETWORK_TYPE_UNKNOWN && type != C.NETWORK_TYPE_OFFLINE) {
                                setInitialBitrateEstimate(type, AdaptiveTuning.initialBitrateEstimate(measured))
                            }
                        }
                    }
                    .build(),
            )
        } else if (initial.retainTrailerBackBuffer(24 * 1024 * 1024)) {
            // Keep default forward loading when tuning is off. Use the planner's minimum budget here.
            builder.setLoadControl(androidx.media3.exoplayer.DefaultLoadControl.Builder()
                .setBackBuffer(VortxExoLoadControl.TRAILER_BACK_BUFFER_MS, true).build())
        }
        return builder.build()
    }

    private val seekReceipt = PlaybackSeekReceipt()
    private val _state = MutableStateFlow(PlayerState())
    private val metadataInputs = ExoMetadataInputs()
    private var meterInput: MeterInput? = null
    private val sidecarIdentities = SubtitleSidecarIdentity()
    private val subtitleSelections = SubtitleSelectionAuthority()
    private val replayCaption = ReplayCaptionOwner()
    private class PendingSidecar(val formatId: String, val original: PlayerSubtitleSelection)
    private var pendingSidecar: PendingSidecar? = null
    private var subtitleReleased = false
    private var trailerProgress: TrailerPictureProgress? = null

    private var embeddedReference: Media3EmbeddedReferenceCapture? = null
    @Volatile private var embeddedReferenceLoad: Any? = null
    /// The binge final transport of the current load: the playable whose captured final URL Media3 opened, and
    /// the one-shot reopen of its add-on link ([PreparedTransportFallback]).
    private var transportOrigin: Playable? = null
    private var liveMount: ArchiveReplayPolicy.Mount? = null
    private val transportFallback = PreparedTransportFallback<Any>()
    private val alignmentScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var alignmentJob: Job? = null
    private var serverWatch: Job? = null
    private var serverInterrupted = false
    private var compatibleVideo: JellyfinVideoRoute? = null
    // The app-drawn overlay: add-on, community and own files, in every format the add-on parser reads. It is
    // drawn over the current load with no media item re-issued, with or without an embedded reference.
    private class OwnedSubtitle(
        val original: PlayerSubtitleSelection,
        /** The end-of-input reference witness of the same load, or null when this load has none. */
        val capture: Media3EmbeddedReferenceCapture?,
        val sourceLoad: Any,
        val rawPresentation: SubtitleCuePresentation,
        val language: String,
        /** The cues as delivered, with their text. */
        val cues: List<TimedCue>,
        val permitsUse: () -> Boolean,
    ) {
        var presentation: SubtitleCuePresentation = rawPresentation
        var reference: Media3EmbeddedReferenceCapture.Snapshot? = null
        var referenceTrack: EmbeddedTrack? = null
        /** A delay was in force or written for this mount; a found correction must not stack on it. */
        var delayWritten = false
    }
    private var ownedSubtitle: OwnedSubtitle? = null
    override val hasUnlistedPrimarySubtitle: Boolean get() = ownedSubtitle != null
    override val activeSubtitleCues: List<TimedCue>? get() = ownedSubtitle?.cues
    // The published position is polled once a second; the ear tool's presses need the playhead itself.
    override val currentPositionMs: Long
        get() = if (Looper.myLooper() === player.applicationLooper) player.currentPosition.coerceAtLeast(0L) else state.value.positionMs
    override var subtitleTimingStateReader: (() -> SubtitleTimingState)? = null
    // Player-wide like libmpv's sub-delay: positive draws every overlay cue later. Bounded to the hand range.
    private var overlayDelayMs = 0L
    private val timingEvents = MutableSharedFlow<PlayerSubtitleTimingEvent>(
        extraBufferCapacity = 32,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    private val timingGate = SubtitleTimingEventGate { timingEvents.tryEmit(it) }
    override val subtitleTimingEvents: SharedFlow<PlayerSubtitleTimingEvent> = timingEvents.asSharedFlow()
    private val ownedSubtitleClock = SubtitleReferencePresentation.Clock()
    private var ownedSubtitleView: SubtitleView? = null
    private var drawnCues: List<Cue> = emptyList()

    override suspend fun readingText(selection: PlayerSubtitleSelection): String? {
        if (!isSubtitleSelectionCurrent(selection) || player.isPlayingAd) return null
        val owned = ownedSubtitle
        return when {
            owned != null -> if (acceptsReadingLanguage(owned.language) && ownsSubtitle(owned))
                drawnCues.readingText() else null
            state.value.subtitleTracks.any { it.selected && !acceptsReadingLanguage(it.lang) } -> null
            !player.currentTracks.isTypeSelected(C.TRACK_TYPE_TEXT) -> null
            else -> player.currentCues.cues.readingText()
        }
    }

    private val ownedSubtitleTicker = object : Runnable {
        override fun run() {
            val owned = ownedSubtitle ?: return
            if (!ownsSubtitle(owned)) { retireOwnedSubtitle(); return }
            val reference = owned.reference
            val track = owned.referenceTrack
            if (reference != null && (owned.capture?.isCurrent(reference) != true || track == null ||
                    !exactReferenceStillPresent(track) || !zeroOriginPrimaryPeriod(owned.sourceLoad))) {
                owned.presentation = owned.rawPresentation
                owned.reference = null
                owned.referenceTrack = null
                ownedSubtitleClock.reset()
            }
            val update = ownedSubtitleClock.sample(owned.presentation, player.currentPosition.coerceAtLeast(0L), overlayDelayMs)
            if (update.changed) {
                updateCaptionClearance(update.cues, owned = true)
                drawnCues = update.cues
                ownedSubtitleView?.setCues(maskSceneCues(update.cues, sceneMask))
            }
            mainHandler.postDelayed(this, 50L)
        }
    }

    override fun bindPlaybackOwner(original: PlaybackOwnerToken): Boolean {
        if (subtitleReleased || originalPlaybackOwner != null || Looper.myLooper() !== player.applicationLooper) return false
        originalPlaybackOwner = original
        return original.isActive
    }
    override val state: StateFlow<PlayerState> = _state.asStateFlow()
    override val audioOutputModeAvailable: Boolean = false
    override fun volumeBoost(): PlaybackOverride? = gain.offer()
    override fun toggleVolumeBoost(shown: PlaybackOverride): Boolean = gain.toggle(shown)
    override fun invalidateVolumeBoost() = gain.invalidate()

    // Refresh on the application looper for the open menu or an opted-in Night schedule.
    override fun refreshAudioPresets() {
        if (subtitleReleased || Looper.myLooper() !== player.applicationLooper) return
        val current = _state.value
        val selection = if (canControlPlayback() && player.isPlaying && !player.isPlayingAd &&
            !current.hasError && !current.hasEnded && current.engineFallbackReason == null) gain.presetState()
        else SessionAudioPresetState(availability = SessionAudioPresetAvailability.NOT_READY)
        if (current.sessionAudioPreset != selection) _state.value = current.copy(sessionAudioPreset = selection)
    }

    override fun setSessionAudioPreset(preset: SessionAudioPreset): Boolean {
        if (subtitleReleased || Looper.myLooper() !== player.applicationLooper) return false
        val shown = _state.value.sessionAudioPreset
        refreshAudioPresets()
        if (shown != _state.value.sessionAudioPreset || !gain.select(preset, shown)) return false
        refreshAudioPresets()
        return _state.value.sessionAudioPreset.selected == preset
    }

    private fun validServerTimeline(ended: Boolean): Boolean {
        val lease = lastPlayable?.playbackLease as? MediaServerPlayback ?: return true
        if (lease.periods.isEmpty()) return true
        if (player.currentMediaItem?.localConfiguration?.tag !== embeddedReferenceLoad) return !ended
        val timeline = player.currentTimeline
        val pending = timeline.isEmpty || timeline.getWindow(0, Timeline.Window()).isPlaceholder
        if (pending && !ended) return true
        val period = Timeline.Period()
        if (!pending && timeline.windowCount == 1 &&
            lease.validTimeline(timeline.periodCount, player.currentPeriodIndex, player.currentPosition, ended) { i ->
                timeline.getPeriod(i, period).durationMs.takeUnless { it == C.TIME_UNSET || period.isPlaceholder }
            }) return true
        interruptServerPlayback(lease)
        return false
    }

    private val listener = object : Player.Listener {
        override fun onTimelineChanged(timeline: androidx.media3.common.Timeline, reason: Int) {
            if (!serverInterrupted) validServerTimeline(false)
        }

        override fun onPlaybackStateChanged(playbackState: Int) {
            if (metadataInputs.isReleased || serverInterrupted || playbackState != player.playbackState ||
                !validServerTimeline(playbackState == Player.STATE_ENDED)) return
            if (playbackState == Player.STATE_ENDED) compatibleVideo?.close()
            if (playbackState == Player.STATE_BUFFERING) seekReceipt.moving(_state.value)
            if (playbackState == Player.STATE_READY) settleSeek()
            _state.value = _state.value.withPlaybackStatus(
                buffering = playbackState == Player.STATE_BUFFERING,
                ended = playbackState == Player.STATE_ENDED,
            )
            publish()
        }

        override fun onIsPlayingChanged(isPlaying: Boolean) {
            if (!isPlaying) trailerProgress?.interrupted()
            publish()
        }
        override fun onCues(cueGroup: CueGroup) {
            updateCaptionClearance(cueGroup.cues, owned = false)
            if (sceneMask != null && ownedSubtitle == null) showSceneCues(cueGroup.cues)
        }
        override fun onPlayWhenReadyChanged(playWhenReady: Boolean, reason: Int) = publish()
        override fun onTracksChanged(tracks: Tracks) {
            selectPendingSidecar()
            // An override can notify reentrantly. Publish the actual current selection, never the
            // outgoing callback's selection flags after an inner callback selected the exact file.
            publish(tracks = player.currentTracks)
        }
        override fun onVideoSizeChanged(videoSize: androidx.media3.common.VideoSize) {
            placeCaptions()
            publish()
        }

        // Surface an unrecoverable decode/network error so the chrome can fall back to the ranked source
        // list instead of leaving a dead black frame (error-to-sources fallback).
        override fun onPlayerError(error: PlaybackException) {
            // Conversion never replaces the underlying grant. Retry only that original, once.
            val conversion = compatibleVideo
            val original = lastPlayable
            if (conversion != null && original != null && ownsVideo(conversion) && canControlPlayback() &&
                subtitleSelections.beginSource() != null) {
                load(original, player.playWhenReady, player.currentPosition.coerceAtLeast(0L))
                return
            }
            conversion?.close()
            // The prepared final URL did not open: reopen the add-on link once, before any error is shown, and
            // only while nothing of this load has played.
            val origin = transportOrigin
            val failedLoad = embeddedReferenceLoad
            if (origin != null && origin === lastPlayable && failedLoad != null && displayMediaGeneration() != null &&
                NextVideoPlayback.permitsOpen(origin) && transportFallback.takeFallback(failedLoad,
                    _state.value.startupEvidence != PlaybackStartupEvidence.AWAITING) &&
                subtitleSelections.beginSource() != null) {
                DiagnosticsLog.log("binge", "final transport open failed; reopening the add-on link")
                pendingSidecar = null
                sidecarIdentities.reset()
                // Keep a viewer seek made before the first frame, otherwise use the original resume admission.
                load(origin.copy(transportUrl = null), playWhenReady = player.playWhenReady,
                    remountPositionMs = _state.value.seekTargetMs, retryOrigin = origin)
                return
            }
            // A playlist runs outside the file proxy. Attribute only a terminal HTTP response
            // to the current tagged delivery, never a timeout or an outgoing player callback.
            if (original?.isTrailer == true && player.playerError === error && displayMediaGeneration() != null) {
                generateSequence<Throwable>(error) { it.cause }.take(8)
                    .filterIsInstance<androidx.media3.datasource.HttpDataSource.InvalidResponseCodeException>()
                    .firstOrNull()?.let { original.recordTrailerPlaylistError(it.responseCode, it.dataSpec.uri.toString()) }
            }
            retireOwnedSubtitle()
            embeddedReference?.retire(); embeddedReference = null; embeddedReferenceLoad = null
            metadataInputs.fail()
            _state.value = _state.value.withPlaybackError().copy(startupEvidence = PlaybackStartupEvidence.UNAVAILABLE)
        }

        // In-stream ID3 chapter frames (`CHAP`), accumulated so [chapters] can offer a chapter picker on
        // this engine too. See [chapters] for what this can and cannot surface.
        override fun onMetadata(metadata: Metadata) {
            // Each file starts its embedded chapter clock at zero.
            if ((lastPlayable?.playbackLease as? MediaServerPlayback)?.periods?.isNotEmpty() == true) return
            for (i in 0 until metadata.length()) {
                val frame = metadata.get(i) as? ChapterFrame ?: continue
                val startMs = frame.startTimeMs.toLong().coerceAtLeast(0L)
                if (chapterStore.any { it.startMs == startMs }) continue
                chapterStore.add(PlayerChapter(chapterTitle(frame) ?: "Chapter ${chapterStore.size + 1}", startMs))
            }
        }
    }

    /// ID3 chapters discovered in the current stream, published from [Player.Listener.onMetadata]. Thread-safe
    /// because it is written on the player's callback thread and read (via [chapters]) from the chrome.
    private val chapterStore = java.util.concurrent.CopyOnWriteArrayList<PlayerChapter>()

    // Media3's format getters may still describe the previous source during replacement. Only
    // attributed decoder-input events can supply facts; ordinary callbacks never revive them.
    private val metadataListener = object : AnalyticsListener {
        override fun onRenderedFirstFrame(eventTime: AnalyticsListener.EventTime, output: Any, renderTimeMs: Long) {
            val surface = (playerView?.videoSurfaceView as? SurfaceView)?.holder?.surface
            // Dummy, detached and outgoing outputs cannot settle the currently hosted video surface.
            if (surface == null || !surface.isValid || output !== surface || !acceptsStartupEvent(eventTime)) return
            acceptStartupEvidence(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)
        }
        override fun onAudioPositionAdvancing(eventTime: AnalyticsListener.EventTime, playoutStartSystemTimeMs: Long) {
            if (!acceptsStartupEvent(eventTime)) return
            val groups = player.currentTracks.groups
            // No video FORMAT yet is not audio-only: require the actual current discovered inventory.
            val audio = groups.any { it.type == C.TRACK_TYPE_AUDIO && it.isSelected }
            val video = groups.any { it.type == C.TRACK_TYPE_VIDEO }
            if (audio && !video && activeMetadata().audioSelected)
                acceptStartupEvidence(PlaybackStartupEvidence.AUDIO_ONLY)
        }
        override fun onVideoDecoderInitialized(eventTime: AnalyticsListener.EventTime, decoderName: String,
            initializedTimestampMs: Long, initializationDurationMs: Long) {
            metadataInputs.decoder(exoMetadataEventContext(eventTime), video = true, decoderName)
        }
        override fun onAudioDecoderInitialized(eventTime: AnalyticsListener.EventTime, decoderName: String,
            initializedTimestampMs: Long, initializationDurationMs: Long) {
            metadataInputs.decoder(exoMetadataEventContext(eventTime), video = false, decoderName)
        }
        override fun onVideoDecoderReleased(eventTime: AnalyticsListener.EventTime, decoderName: String) {
            metadataInputs.releaseDecoder(exoMetadataEventContext(eventTime), video = true, decoderName)
        }
        override fun onAudioDecoderReleased(eventTime: AnalyticsListener.EventTime, decoderName: String) {
            metadataInputs.releaseDecoder(exoMetadataEventContext(eventTime), video = false, decoderName)
        }
        override fun onVideoInputFormatChanged(eventTime: AnalyticsListener.EventTime,
            format: Format, decoderReuseEvaluation: DecoderReuseEvaluation?) {
            metadataInputs.observeCurrent(exoMetadataCurrentContext(eventTime))
            metadataInputs.video(exoMetadataEventContext(eventTime), format)
            publish()
        }
        override fun onAudioInputFormatChanged(eventTime: AnalyticsListener.EventTime,
            format: Format, decoderReuseEvaluation: DecoderReuseEvaluation?) {
            metadataInputs.observeCurrent(exoMetadataCurrentContext(eventTime))
            metadataInputs.audio(exoMetadataEventContext(eventTime), format)
            publish()
        }
        override fun onVideoDisabled(eventTime: AnalyticsListener.EventTime, decoderCounters: DecoderCounters) {
            metadataInputs.observeCurrent(exoMetadataCurrentContext(eventTime))
            metadataInputs.disableVideo(exoMetadataEventContext(eventTime))
            publish()
        }
        override fun onAudioTrackInitialized(eventTime: AnalyticsListener.EventTime, audioTrackConfig: AudioSink.AudioTrackConfig) {
            if (!acceptsStartupEvent(eventTime)) return
            metadataInputs.output(exoMetadataEventContext(eventTime), eventTime.realtimeMs,
                AudioRoute.reportedMediaDevice(appContext)?.first, audioTrackConfig, routedAudio.bind(audioTrackConfig))
        }
        override fun onAudioTrackReleased(eventTime: AnalyticsListener.EventTime, audioTrackConfig: AudioSink.AudioTrackConfig) {
            metadataInputs.clearOutput(exoMetadataEventContext(eventTime), audioTrackConfig)
        }
        override fun onAudioSinkError(eventTime: AnalyticsListener.EventTime, audioSinkError: Exception) {
            metadataInputs.clearOutput(exoMetadataEventContext(eventTime))
        }
        override fun onAudioDisabled(eventTime: AnalyticsListener.EventTime, decoderCounters: DecoderCounters) {
            metadataInputs.observeCurrent(exoMetadataCurrentContext(eventTime))
            metadataInputs.disableAudio(exoMetadataEventContext(eventTime))
            publish()
        }
        override fun onTimelineChanged(eventTime: AnalyticsListener.EventTime, reason: Int) = current(eventTime)
        override fun onPlaybackStateChanged(eventTime: AnalyticsListener.EventTime, state: Int) = current(eventTime)
        override fun onPositionDiscontinuity(eventTime: AnalyticsListener.EventTime,
            oldPosition: Player.PositionInfo, newPosition: Player.PositionInfo, reason: Int) = current(eventTime)
        private fun current(eventTime: AnalyticsListener.EventTime) {
            metadataInputs.observeCurrent(exoMetadataCurrentContext(eventTime))
            publish()
        }
    }

    /// The title of an ID3 chapter frame, taken from its embedded TIT2 text sub-frame, or null when it
    /// carries no title (the caller then names it by index).
    private fun chapterTitle(frame: ChapterFrame): String? {
        for (i in 0 until frame.subFrameCount) {
            val sub = frame.getSubFrame(i)
            if (sub is TextInformationFrame) {
                sub.values.firstOrNull { it.isNotBlank() }?.let { return it }
            }
        }
        return null
    }

    // ExoPlayer pushes position only on discrete callbacks, never per second, so a 1s ticker republishes
    // while playing -- keeps the chrome scrubber live AND gives the progress reporter a fresh position.
    private val mainHandler = Handler(Looper.getMainLooper())
    private val ticker = object : Runnable {
        override fun run() {
            // Profile access can expire without a catalogue change, even on a paused, buffered file.
            val server = lastPlayable?.playbackLease as? MediaServerPlayback
            if (server != null && !server.active()) interruptServerPlayback(server)
            else if (player.isPlaying) {
                settleSeek(poll = true)
                publish()
            }
            trailerProgress?.let(::sampleTrailerPicture)
            mainHandler.postDelayed(this, POSITION_POLL_MS)
        }
    }

    init {
        player.addListener(listener)
        player.addAnalyticsListener(metadataListener)
        mainHandler.postDelayed(ticker, POSITION_POLL_MS)
    }

    /** A fast audio clock can hide a frozen picture from the ordinary transport stall detector. */
    private fun sampleTrailerPicture(progress: TrailerPictureProgress) {
        val state = _state.value
        val surface = (playerView?.videoSurfaceView as? SurfaceView)?.holder?.surface
        if (subtitleReleased || !canControlPlayback() || embeddedReferenceLoad == null ||
            player.currentMediaItem?.localConfiguration?.tag !== embeddedReferenceLoad ||
            !player.isPlaying || player.isPlayingAd || state.seekPending || state.hasError || state.hasEnded ||
            surface?.isValid != true
        ) return progress.interrupted()
        fun rendered(counters: DecoderCounters?): Long? = counters?.let {
            it.ensureUpdated()
            it.renderedOutputBufferCount.toLong()
        }
        val video = player.currentTracks.isTypeSelected(C.TRACK_TYPE_VIDEO)
        val audio = player.currentTracks.isTypeSelected(C.TRACK_TYPE_AUDIO)
        val frames = if (video) rendered(player.videoDecoderCounters) else null
        val samples = if (audio) rendered(player.audioDecoderCounters)?.takeIf { it > 0L } else null
        when (progress.sampleMedia3(SystemClock.elapsedRealtime(), player.currentPosition, state.durationMs,
            frames, samples, audio)) {
            TrailerPictureProgress.Action.RECOVER -> if (canReplay(state.seekLoad)) {
                seekTo(progress.resumeMs)
                return
            }
            TrailerPictureProgress.Action.STOP -> Unit
            else -> return
        }
        if (trailerProgress !== progress || !canControlPlayback()) return
        trailerProgress = null
        player.pause()
        _state.value = _state.value.withPlaybackError().copy(startupEvidence = PlaybackStartupEvidence.UNAVAILABLE)
    }

    /// Keep the startup indicator until READY or actual playback. A live playing tick can
    /// retire a stale spinner, but never overwrite a terminal failure with a late sample.
    private fun publish(tracks: Tracks? = null) {
        val current = _state.value
        if (metadataInputs.isReleased || serverInterrupted || current.hasError) return
        val mapped = tracks?.let(::mapTracks)
        _state.value = current.copy(
            positionMs = player.currentPosition.coerceAtLeast(0L),
            durationMs = current.observedDurationMs(player.duration),
            bufferedPositionMs = player.bufferedPosition.coerceAtLeast(0L),
            isPaused = !player.playWhenReady,
            isBuffering = current.isBuffering && !player.isPlaying,
            audioTracks = mapped?.audio ?: current.audioTracks,
            subtitleTracks = mapped?.subs ?: current.subtitleTracks,
            unsupportedAudioTracks = mapped?.unsupportedAudio ?: current.unsupportedAudioTracks,
            unsupportedSubtitleTracks = mapped?.unsupportedSubs ?: current.unsupportedSubtitleTracks,
            metadata = activeMetadata(),
        )
    }

    private data class ServerRead(val load: Any?, val tracks: Tracks, val overlay: Any?) {
        override fun toString() = "ServerRead(<private>)"
    }

    /** A file URL alone cannot authorize a saved caption. Match the admitted load on the player looper. */
    override fun downloadLoad(playable: Playable): Any? {
        val admission = playable.downloadedPlaybackAdmission ?: return null
        if (subtitleReleased || !admission.ownerToken.isActive || admission.ownerToken !== originalPlaybackOwner ||
            Looper.myLooper() !== player.applicationLooper || player.isPlayingAd ||
            lastPlayable?.downloadedPlaybackAdmission !== admission || lastPlayable?.url != playable.url) return null
        val item = player.currentMediaItem?.localConfiguration ?: return null
        return embeddedReferenceLoad?.takeIf { it === item.tag && item.uri.toString() == playable.url }
    }

    override fun retainsDownloadLoad(load: Any) = embeddedReferenceLoad === load

    /** Capture on the player looper. Workers compare only the one-way load identity. */
    internal fun captureServerLoad(lease: com.vortx.android.mediaserver.MediaServerPlayback): (() -> Boolean)? {
        if (!holdsServerFile(lease)) return null
        val load = embeddedReferenceLoad ?: return null
        return { embeddedReferenceLoad === load }
    }

    /** A sidecar can remount the same reader or replace a same-language track without changing its title. */
    internal fun serverReadKey(lease: com.vortx.android.mediaserver.MediaServerPlayback): Any? =
        if (holdsServerFile(lease)) ServerRead(embeddedReferenceLoad, player.currentTracks, ownedSubtitle) else null

    private var serverVideoOverride: TrackSelectionOverride? = null

    private fun clearServerVideoOverride() {
        val ours = serverVideoOverride ?: return
        serverVideoOverride = null
        val parameters = player.trackSelectionParameters
        if (parameters.overrides[ours.mediaTrackGroup] == ours) {
            player.trackSelectionParameters = parameters.buildUpon().clearOverride(ours.mediaTrackGroup).build()
        }
    }

    private fun serverVideoMatches(decoded: Format?, selected: Format): Boolean =
        decoded == selected || decoded != null && !selected.id.isNullOrBlank() && selected.id == decoded.id &&
            selected.sampleMimeType == decoded.sampleMimeType && selected.width == decoded.width &&
            selected.height == decoded.height

    /** A manual choice among video tracks already exposed by this original file's progressive reader. */
    internal fun serverVideoChoices(
        lease: MediaServerPlayback, reviewed: Any, display: android.view.Display?, current: () -> Boolean,
    ): List<ServerVideoChoice> {
        if (lease.editionHandle == null || serverReadKey(lease) != reviewed) return emptyList()
        val tracks = player.currentTracks
        val decoded = activeInputFormats().first ?: return emptyList()
        val previous = serverVideoOverride
        fun ownsChoice() = serverVideoOverride === previous && serverReadKey(lease) == reviewed &&
            _state.value.startupEvidence == PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME &&
            activeInputFormats().first == decoded &&
            player.trackSelectionParameters.overrides.values.filter { it.mediaTrackGroup.type == C.TRACK_TYPE_VIDEO } ==
                listOfNotNull(previous)
        if (tracks.groups.size > 256 || !ownsChoice()) return emptyList()
        val inputs = mutableListOf<ServerVideoInput>()
        val groups = mutableSetOf<androidx.media3.common.TrackGroup>()
        for ((index, group) in tracks.groups.withIndex()) {
            if (group.type != C.TRACK_TYPE_VIDEO) continue
            if (group.length != 1 || group.isAdaptiveSupported || inputs.size == 16 ||
                !groups.add(group.mediaTrackGroup)) return emptyList()
            val format = group.getTrackFormat(0)
            if (format.roleFlags !in listOf(0, C.ROLE_FLAG_MAIN, C.ROLE_FLAG_ALTERNATE)) return emptyList()
            if (group.isTrackSelected(0) && !serverVideoMatches(decoded, format)) return emptyList()
            val range = videoInputRange(format)
            val eligible = group.getTrackSupport(0) == C.FORMAT_HANDLED &&
                (range != PlaybackDynamicRange.DOLBY_VISION || dolbyVisionCodec(format.codecs) != null)
            inputs += ServerVideoInput(index, format.width, format.height, range, group.isTrackSelected(0),
                eligible, format.cryptoType == C.CRYPTO_TYPE_NONE && format.drmInitData == null)
        }
        fun choices() = serverVideoAlternatives(inputs) { serverDisplaySupport(display, it) }
        return buildList {
            if (previous != null) {
                add(ServerVideoChoice("Automatic video track", "Let the player choose again") {
                    if (current() && ownsChoice()) clearServerVideoOverride()
                })
            }
            for (track in choices()) {
                val number = inputs.indexOf(track) + 1
                add(ServerVideoChoice("Video track $number", track.detail) select@{
                    if (!current() || !ownsChoice() || track !in choices()) return@select
                    val group = tracks.groups[track.group].mediaTrackGroup
                    val next = TrackSelectionOverride(group, 0)
                    serverVideoOverride = next
                    player.trackSelectionParameters = player.trackSelectionParameters.buildUpon().setOverrideForType(next).build()
                })
            }
        }
    }

    /** Match actual decoder inputs and selected groups. A native selector is never a server track ID. */
    internal fun jellyfinTextEvidence(lease: MediaServerPlayback, state: PlayerState): JellyfinTextEvidence? {
        val key = serverReadKey(lease) ?: return null
        if (state.startupEvidence != PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME &&
            state.startupEvidence != PlaybackStartupEvidence.SAME_MEDIA_REMOUNT) return null
        val (video, audio) = activeInputFormats()
        if (video == null || audio == null || state.metadata != activeMetadata() || !state.matchesDecodedAudio()) return null
        val audioTrack = state.audioTracks.singleOrNull()?.takeIf { it.selected } ?: return null
        if (matchingAudioTrackId(audio) != audioTrack.id) return null
        fun handles(type: Int, input: Format): Boolean {
            val group = player.currentTracks.groups.singleOrNull { it.type == type } ?: return false
            if (group.length != 1 || !group.isTrackSelected(0) || group.getTrackSupport(0) != C.FORMAT_HANDLED) return false
            val selected = group.getTrackFormat(0)
            return input == selected || !input.id.isNullOrBlank() && input.id == selected.id &&
                input.sampleMimeType == selected.sampleMimeType && input.width == selected.width &&
                input.height == selected.height && input.channelCount == selected.channelCount
        }
        if (!handles(C.TRACK_TYPE_VIDEO, video) || !handles(C.TRACK_TYPE_AUDIO, audio)) return null
        val videoCodec = when (video.sampleMimeType) {
            "video/avc" -> "h264"
            "video/hevc" -> "hevc"
            "video/av01" -> "av1"
            "video/x-vnd.on2.vp9" -> "vp9"
            else -> return null
        }
        val audioCodec = when (audio.sampleMimeType) {
            "audio/mp4a-latm" -> "aac"
            "audio/ac3" -> "ac3"
            "audio/eac3" -> "eac3"
            "audio/opus" -> "opus"
            "audio/flac" -> "flac"
            "audio/mpeg" -> "mp3"
            else -> return null
        }
        val output = com.vortx.android.mediaserver.JellyfinOutput(state.durationMs, videoCodec,
            video.width, video.height, audioCodec, audio.channelCount)
        return JellyfinTextEvidence(key, output, captureSubtitleSelection() ?: return null)
            .takeIf { serverReadKey(lease) == key }
    }

    internal fun jellyfinVideoEvidence(lease: MediaServerPlayback, state: PlayerState): JellyfinTextEvidence? {
        if (state.hasEnded || state.hasError || state.engineFallbackReason != null || state.metadata.dolbyVision != null ||
            state.metadata.dynamicRange !in setOf(PlaybackDynamicRange.SDR, PlaybackDynamicRange.UNKNOWN) ||
            state.subtitleTracks.isNotEmpty() || ownedSubtitle != null || pendingSidecar != null ||
            normalizedExternalSubtitles(lastPlayable ?: return null).isNotEmpty()) return null
        return jellyfinTextEvidence(lease, state)?.takeIf { it.output.width <= 1920 && it.output.height <= 1080 }
    }

    private fun ownsVideo(route: JellyfinVideoRoute): Boolean {
        if (subtitleReleased || Looper.myLooper() !== player.applicationLooper || compatibleVideo !== route ||
            originalPlaybackOwner?.isActive != true || player.isPlayingAd || embeddedReferenceLoad == null) return false
        val item = player.currentMediaItem?.localConfiguration ?: return false
        return item.tag === embeddedReferenceLoad && item.uri.toString() == route.handle
    }

    internal fun playingConversion(lease: MediaServerPlayback) = compatibleVideo?.takeIf {
        ownsVideo(it) && lastPlayable?.playbackLease === lease && lease.ownsConversion(it)
    }

    internal fun changeVideo(lease: MediaServerPlayback, route: JellyfinVideoRoute, original: Boolean): Boolean {
        val loaded = lastPlayable ?: return false
        if (!lease.ownsConversion(route) || !canControlPlayback() || loaded.playbackLease !== lease ||
            (if (original) !ownsVideo(route) else jellyfinVideoEvidence(lease, state.value) == null) ||
            subtitleSelections.beginSource() == null) return false
        val position = player.currentPosition.coerceAtLeast(0L)
        load(loaded, player.playWhenReady, position, route.takeUnless { original })
        return if (original) holdsServerFile(lease) else ownsVideo(route)
    }

    /** Media3 only. The active item must still be the exact reader installed for this load. */
    private fun holdsServerFile(lease: com.vortx.android.mediaserver.MediaServerPlayback): Boolean {
        if (lease.periods.isNotEmpty()) return false
        if (subtitleReleased || originalPlaybackOwner?.isActive != true || metadataInputs.isReleased ||
            Looper.myLooper() !== player.applicationLooper || player.isPlayingAd) return false
        val item = player.currentMediaItem?.localConfiguration ?: return false
        val loaded = lastPlayable ?: return false
        return item.tag != null && item.tag === embeddedReferenceLoad && item.uri.toString() == lease.handle &&
            serverMountMatches(lease, loaded.playbackLease, loaded.url)
    }

    /** Only the selected selectors of this load count, never the first stream of a particular language. */
    internal fun serverFileInfo(
        lease: com.vortx.android.mediaserver.MediaServerPlayback, state: PlayerState, output: SoundPanelFacts,
        display: android.view.Display?,
    ): List<Pair<String, String>> {
        if (!holdsServerFile(lease)) return emptyList()
        val load = embeddedReferenceLoad
        val tracks = player.currentTracks
        if (tracks.groups.size > 4096 || tracks.groups.any { it.length > 1000 }) return emptyList()
        val (audio, text) = mapTracks(tracks)
        if (audio != state.audioTracks || text != state.subtitleTracks || activeMetadata() != state.metadata) return emptyList()
        val attached = normalizedExternalSubtitles(lastPlayable ?: return emptyList())
        val decodedVideo = activeInputFormats().first
        var video: ServerSupport? = null
        var voice: ServerTrack? = null
        var caption: ServerTrack? = null
        tracks.groups.forEachIndexed { groupIndex, group ->
            for (index in 0 until group.length) {
                if (!group.isTrackSelected(index)) continue
                val support = when (group.getTrackSupport(index)) {
                    C.FORMAT_HANDLED -> ServerSupport.HANDLED
                    C.FORMAT_EXCEEDS_CAPABILITIES -> ServerSupport.EXCEEDS
                    C.FORMAT_UNSUPPORTED_DRM -> ServerSupport.PROTECTED
                    C.FORMAT_UNSUPPORTED_TYPE, C.FORMAT_UNSUPPORTED_SUBTYPE -> ServerSupport.UNSUPPORTED
                    else -> ServerSupport.UNKNOWN
                }
                val selector = encodeTrackId(groupIndex, index)
                when (group.type) {
                    C.TRACK_TYPE_VIDEO -> {
                        val selected = group.getTrackFormat(index)
                        val matches = serverVideoMatches(decodedVideo, selected)
                        video = if (video != null || support == ServerSupport.HANDLED && !matches)
                            ServerSupport.UNKNOWN else support
                    }
                    C.TRACK_TYPE_AUDIO -> {
                        if (voice != null) return emptyList()
                        voice = ServerTrack(selector, support)
                    }
                    C.TRACK_TYPE_TEXT -> {
                        if (caption != null) return emptyList()
                        val format = group.getTrackFormat(index)
                        val sidecar = when {
                            attached.isEmpty() -> false
                            format.id == null -> null
                            attached.count { sidecarIdentities.existingId(it.url) == format.id } == 1 -> true
                            else -> null
                        }
                        caption = ServerTrack(selector, support, serverCaptionType(format.sampleMimeType), sidecar)
                    }
                }
            }
        }
        val overlay = ownedSubtitle
        if (overlay != null && !ownsSubtitle(overlay)) return emptyList()
        val rows = serverPlaybackAssessment(state, ServerFormats(video ?: ServerSupport.UNKNOWN, voice, caption,
            overlay != null), output, serverDisplaySupport(display, state.metadata.dynamicRange), lease.editionHandle != null)
        return if (holdsServerFile(lease) && load === embeddedReferenceLoad && player.currentTracks == tracks &&
            overlay === ownedSubtitle && (overlay == null || ownsSubtitle(overlay))) rows else emptyList()
    }

    private fun activeInputFormats(): Pair<Format?, Format?> {
        if (metadataInputs.isReleased) return null to null
        val timeline = player.currentTimeline
        val periodIndex = player.currentPeriodIndex
        if (player.isPlayingAd || periodIndex !in 0 until timeline.periodCount) return null to null
        val period = timeline.getPeriod(periodIndex, Timeline.Period(), true)
        if (period.windowIndex !in 0 until timeline.windowCount) return null to null
        val tag = timeline.getWindow(period.windowIndex, Timeline.Window()).mediaItem.localConfiguration?.tag
        return metadataInputs.snapshot(tag, period.uid)
    }

    // Decoder input and track selection arrive independently. Match the decoder to one selected
    // group entry, never by title, language or index alone. Duplicate identities are inconclusive.
    private fun matchingAudioTrackId(input: Format): Int? {
        var selector: Int? = null
        player.currentTracks.groups.forEachIndexed { groupIndex, group ->
            if (group.type != C.TRACK_TYPE_AUDIO) return@forEachIndexed
            for (trackIndex in 0 until group.length) {
                val candidate = group.getTrackFormat(trackIndex)
                val sameId = !input.id.isNullOrBlank() && input.id == candidate.id &&
                    input.sampleMimeType == candidate.sampleMimeType
                if (!sameId && candidate != input) continue
                if (selector != null || !group.isTrackSelected(trackIndex)) return null
                selector = encodeTrackId(groupIndex, trackIndex)
            }
        }
        return selector
    }

    private fun videoInputRange(video: Format?): PlaybackDynamicRange =
        when {
            video?.sampleMimeType == androidx.media3.common.MimeTypes.VIDEO_DOLBY_VISION ->
                PlaybackDynamicRange.DOLBY_VISION
            video?.colorInfo?.colorTransfer == C.COLOR_TRANSFER_ST2084 -> PlaybackDynamicRange.PQ
            video?.colorInfo?.colorTransfer == C.COLOR_TRANSFER_HLG -> PlaybackDynamicRange.HLG
            video?.colorInfo?.colorTransfer == C.COLOR_TRANSFER_SDR -> PlaybackDynamicRange.SDR
            else -> PlaybackDynamicRange.UNKNOWN
        }

    private fun activeMetadata(): PlaybackMetadata {
        val (video, audio) = activeInputFormats()
        val range = videoInputRange(video)
        return PlaybackMetadata(video?.width ?: 0, video?.height ?: 0, range,
            audioSelected = audio != null, audioLanguage = audio?.language,
            audioTrackId = audio?.let(::matchingAudioTrackId),
            audioCodec = audio?.sampleMimeType, audioChannels = audio?.channelCount ?: 0,
            dolbyVision = video?.let { metadataInputs.dolbyVision(it, player.currentTracks) })
    }

    private fun acceptsStartupEvent(time: AnalyticsListener.EventTime): Boolean {
        if (metadataInputs.isReleased) return false
        val playing = exoMetadataCurrentContext(time)
        metadataInputs.observeCurrent(playing)
        val timeline = player.currentTimeline
        val index = player.currentPeriodIndex
        if (player.isPlayingAd || index !in 0 until timeline.periodCount) return false
        val period = timeline.getPeriod(index, Timeline.Period(), true)
        if (period.windowIndex !in 0 until timeline.windowCount) return false
        val tag = timeline.getWindow(period.windowIndex, Timeline.Window()).mediaItem.localConfiguration?.tag
        return metadataInputs.acceptsPresentation(exoMetadataEventContext(time), playing, tag, period.uid)
    }

    private fun settleSeek(rendered: Boolean = false, poll: Boolean = false) {
        val state = _state.value
        if (!state.seekPending || player.playbackState != Player.STATE_READY || player.isPlayingAd) return
        val position = player.currentPosition
        if (seekReceipt.media3Ready(state, position, rendered, poll))
            _state.value = state.copy(positionMs = position, seekPending = false, seekLandingMs = seekReceipt.landingMs)
    }

    private fun acceptStartupEvidence(evidence: PlaybackStartupEvidence) {
        if (metadataInputs.isReleased) return
        settleSeek(rendered = true)
        _state.value = _state.value.copy(startupEvidence = settledStartupEvidence(_state.value.startupEvidence, evidence))
    }

    private fun mapTracks(tracks: Tracks) =
        mapMedia3Tracks(tracks, lastPlayable?.playbackLease is MediaServerPlayback)

    private fun encodeTrackId(group: Int, track: Int): Int = group * 1000 + track

    override fun load(playable: Playable) {
        if (subtitleReleased || originalPlaybackOwner?.isActive != true || Looper.myLooper() !== player.applicationLooper ||
            subtitleSelections.beginSource() == null) return
        pendingSidecar = null
        sidecarIdentities.reset()
        // PlaybackIntentController has already bound the foreground, focus and party intent.
        // Keep it through prepare, including a follower waiting for the first host heartbeat.
        load(playable, playWhenReady = player.playWhenReady)
    }

    private fun load(playable: Playable, playWhenReady: Boolean, remountPositionMs: Long? = null,
                     conversion: JellyfinVideoRoute? = null, retryOrigin: Playable? = null) {
        if (subtitleReleased || originalPlaybackOwner?.isActive != true) return
        if (conversion != null && (playable.playbackLease as? MediaServerPlayback)?.ownsConversion(conversion) != true) return
        pictureShade.clear()
        sceneSound.release()
        sceneMask = null
        replayCaption.end()
        clearServerVideoOverride()
        compatibleVideo?.close()
        compatibleVideo = conversion
        serverWatch?.cancel()
        serverWatch = null
        serverInterrupted = false
        gain.invalidate()
        val priorPresentation = _state.value.startupEvidence
        retireOwnedSubtitle()
        timingGate.reset()
        embeddedReference?.retire()
        routedAudio.clear()
        val metadataLoad = metadataInputs.begin()
        val input = MeterInput().also { meterInput = it }
        val reference = Media3EmbeddedReferenceCapture(metadataLoad, requireNotNull(originalPlaybackOwner).nativeLiveness)
        embeddedReferenceLoad = metadataLoad
        transportOrigin = null
        transportFallback.clear()
        embeddedReference = reference
        // A request scoped to a provider-selected byte range is not a complete reference resource.
        // Keep all playback headers. Neither timing nor whole-file evidence is available for a range.
        if (playable.headers.keys.any { it.trim().equals("Range", ignoreCase = true) }) reference.failTransport()
        val presentation = if (remountPositionMs != null && priorPresentation != PlaybackStartupEvidence.AWAITING &&
            priorPresentation != PlaybackStartupEvidence.UNAVAILABLE) PlaybackStartupEvidence.SAME_MEDIA_REMOUNT
            else PlaybackStartupEvidence.AWAITING
        val revision = seekReceipt.reset()
        displayGeneration = media3DisplayGeneration(displayGeneration, revision, lastPlayable, playable,
            remountPositionMs, retryOrigin)
        _state.value = freshPlayerStateForLoad().copy(isPaused = !playWhenReady, startupEvidence = presentation,
            seekLoad = revision, seekRevision = revision)
        lastPlayable = playable
        trailerProgress = if (playable.isTrailer) TrailerPictureProgress(preview = false, playable = playable) else null
        liveMount = if (playable.isLive && playable.liveProgramme != null) ArchiveReplayPolicy.Mount() else null
        // A fresh stream starts with no chapters; the ID3 frames for the new file repopulate the store.
        chapterStore.clear()

        // A server handle is not a URL. Never give its reader or credentials to adaptive
        // probing, manifests, sidecars, prepared redirects or another player.
        val server = playable.playbackLease as? MediaServerPlayback
        val transport = media3TransportTarget(playable, MpvEngineFactory.transportUserAgent)
        if (!NextVideoPlayback.permitsOpen(playable) ||
            (server == null && (isOrdinaryDash(playable.url) || transport?.let(::isOrdinaryDash) == true))) {
            player.stop()
            player.clearMediaItems()
            reference.retire()
            metadataInputs.fail()
            _state.value = _state.value.withPlaybackError().copy(startupEvidence = PlaybackStartupEvidence.UNAVAILABLE)
            return
        }
        val params = player.trackSelectionParameters
        episodeAudio.onLoad(params.preferredAudioLanguages, playable.episodeOpeningLanguage())?.let { languages ->
            player.trackSelectionParameters = params.buildUpon()
                .setPreferredAudioLanguages(*languages.toTypedArray()).build()
        }

        // Record this stream so the adaptive tuner can (when opted in, on an unmetered link) measure its
        // host in the background for the NEXT play. Fail-soft and gated inside noteStream.
        if (server == null) noteAdaptiveStreamIfTrusted(playable) { url, headers ->
            AdaptiveTuning.noteStream(appContext, url, headers)
        }

        // External sidecars need a concrete Media3 MIME. Admit recognized path extensions and explicit
        // format metadata carried by extensionless URLs. Opaque extensionless URLs are rejected with a
        // reason instead of guessed as a parser type or synchronously fetched on the playback thread.
        val subtitleTracks = normalizedExternalSubtitles(playable)
        val requestHeaderPlan = media3RequestHeaderPlan(playable, subtitleTracks)
        val subtitleConfigs = subtitleTracks.mapIndexedNotNull { index, subtitle ->
            val subUrl = subtitle.url
            val decision = externalSubtitleMimeDecision(subUrl)
            val mime = decision.mimeType ?: run {
                Log.w(TAG, "Skipping external subtitle: ${decision.rejectionReason}")
                return@mapIndexedNotNull null
            }
            MediaItem.SubtitleConfiguration.Builder(Uri.parse(subUrl))
                .setId(sidecarIdentities.idFor(subUrl))
                .setMimeType(mime)
                .setLanguage(subtitle.language)
                .setLabel(subtitle.name)
                .setSelectionFlags(C.SELECTION_FLAG_DEFAULT)
                .build() to requestHeaderPlan.subtitleHeaders(index)
        }

        if (server != null) {
            if (!server.active()) return interruptServerPlayback(server)
            // Dispatch onto the player looper, never run player teardown inside a repository writer.
            serverWatch = alignmentScope.launch(Dispatchers.Main) {
                server.awaitRetirement()
                interruptServerPlayback(server)
            }
            val reader = input.metered { com.vortx.android.mediaserver.MediaServerDataSource(server) }
            val item = MediaItem.Builder().setUri(conversion?.handle ?: playable.url).setTag(metadataLoad).build()
            val policy = com.vortx.android.mediaserver.ServerReadPolicy(server, conversion)
            if (conversion != null) {
                reference.failTransport()
                // A private VOD manifest contains only local segment handles. No fallback HTTP transport.
                val source = HlsMediaSource.Factory(input.metered { JellyfinVideoSource(conversion) })
                    .setLoadErrorHandlingPolicy(policy).createMediaSource(item)
                player.setMediaSource(source)
            } else if (server.periods.isEmpty()) {
                val source = ProgressiveMediaSource.Factory(Media3ReferenceDataSourceFactory(reader, reference),
                    Media3ReferenceExtractorsFactory(reference)).setLoadErrorHandlingPolicy(policy).createMediaSource(item)
                player.setMediaSource(mergeMediaSources(source,
                    createExternalSubtitleSources(subtitleConfigs, playable.communityJsTransport)))
            } else {
                // A single window keeps all player seeks, progress, remounts and terminal events on one clock.
                // Per-file timing references and single-period external media sources cannot span this window.
                reference.failTransport()
                val stack = ConcatenatingMediaSource2.Builder().setMediaItem(item)
                val factory = ProgressiveMediaSource.Factory(reader).setLoadErrorHandlingPolicy(policy)
                for (part in server.periods) {
                    val child = item.buildUpon().setUri(part.handle).build()
                    stack.add(factory.createMediaSource(child), part.durationMs)
                }
                player.setMediaSource(stack.build())
            }
            player.playWhenReady = playWhenReady
            (remountPositionMs ?: admittedResumePosition(playable.startPositionMs))?.let(player::seekTo)
            player.prepare()
            return
        }

        // yt-direct ADAPTIVE trailer: the InnerTube answer is a video-only leg + a separate audio-only leg
        // (not a single .mpd). Merge a subtitle-aware video source with a progressive audio source over a
        // [DefaultHttpDataSource] whose UA is the MINTING client's UA -- the UA/URL lockstep googlevideo
        // requires (a 403 otherwise). Both legs are already the loopback range-proxy's 127.0.0.1 URLs (the
        // proxy is what defeats googlevideo's Range-403 for ExoPlayer's DefaultHttpDataSource, exactly as for
        // libmpv), so this factory GETs 127.0.0.1 and the proxy replays the real UA upstream itself. Only a
        // client-resolved adaptive trailer carries [audioUrl]; every other stream falls through below.
        if (playable.audioUrl != null) {
            val trailerHttp = DefaultHttpDataSource.Factory().apply {
                playable.userAgent?.takeIf { it.isNotEmpty() }?.let { setUserAgent(it) }
                setAllowCrossProtocolRedirects(true)
            }
            val videoItem = MediaItem.Builder()
                .setUri(playable.url)
                .setTag(metadataLoad)
                .build()
            val videoSource = DefaultMediaSourceFactory(appContext, Media3ReferenceExtractorsFactory(reference))
                .setDataSourceFactory(input.metered(Media3ReferenceDataSourceFactory(
                    media3DataSourceFactory(playable.url, requestHeaderPlan.videoHeaders(), playable.userAgent, playable.communityJsTransport), reference)))
                .createMediaSource(videoItem)
            val audioSource = ProgressiveMediaSource.Factory(input.metered(trailerHttp))
                .createMediaSource(MediaItem.fromUri(playable.audioUrl))
            player.setMediaSource(
                mergeMediaSources(
                    videoSource,
                    listOf(audioSource) + createExternalSubtitleSources(subtitleConfigs, playable.communityJsTransport),
                ),
            )
            player.playWhenReady = playWhenReady
            (remountPositionMs ?: admittedResumePosition(playable.startPositionMs))?.let(player::seekTo)
            player.prepare()
            return
        }

        // Per-stream HTTP headers: some add-ons front CDNs needing a Referer / browser UA. Applied via a
        // DefaultHttpDataSource factory so both the manifest and media requests carry them. A muxed trailer /
        // worker-fallback trailer (single [url], [userAgent] possibly set) rides this path; fold its UA in.
        val trailerUa = playable.userAgent?.takeIf { it.isNotEmpty() }
        // The binge final transport: a prepared next episode opens the final URL its probe captured, carrying
        // exactly the agent that probe sent, and reopens the add-on link once if that URL fails before playing.
        transportOrigin = playable.takeIf { transport != null }
        if (transport != null) transportFallback.arm(metadataLoad) else transportFallback.clear()
        val videoDataSource = media3DataSourceFactory(transport ?: playable.url, requestHeaderPlan.videoHeaders(),
            if (transport != null) MpvEngineFactory.transportUserAgent else trailerUa, playable.communityJsTransport)
        val mediaSourceFactory = DefaultMediaSourceFactory(appContext, Media3ReferenceExtractorsFactory(reference))
            .setDataSourceFactory(input.metered(Media3ReferenceDataSourceFactory(videoDataSource, reference)))

        val item = MediaItem.Builder()
            .setUri(transport ?: playable.url)
            .setTag(metadataLoad)
            .build()

        // ExoPlayer has no runtime setMediaSourceFactory (that is a Builder-only API); create the video
        // source and each credential-isolated sidecar explicitly, then merge them for this load.
        player.setMediaSource(
            mergeMediaSources(
                mediaSourceFactory.createMediaSource(item),
                createExternalSubtitleSources(subtitleConfigs, playable.communityJsTransport),
            ),
        )
        player.playWhenReady = playWhenReady
        // Both Exo load routes use the same resume-admission policy. A tail guard cannot run here because
        // Media3 does not know the duration until after prepare; it clamps a past-end seek once known.
        (remountPositionMs ?: admittedResumePosition(playable.startPositionMs))?.let(player::seekTo)
        player.prepare()
    }

    /**
     * Keep every sidecar on its own data-source factory. Provider subtitle credentials are independent
     * from the video credentials and must never become defaults for the video or another subtitle.
     */
    private fun createExternalSubtitleSources(
        subtitles: List<Pair<MediaItem.SubtitleConfiguration, Map<String, String>>>,
        communityJsTransport: Boolean,
    ): List<MediaSource> = subtitles.map { (configuration, headers) ->
        SingleSampleMediaSource.Factory(
            media3DataSourceFactory(configuration.uri.toString(), headers, communityJsTransport = communityJsTransport),
        )
            .createMediaSource(configuration, C.TIME_UNSET)
    }

    private fun mergeMediaSources(primary: MediaSource, additions: List<MediaSource>): MediaSource =
        if (additions.isEmpty()) primary else MergingMediaSource(primary, *additions.toTypedArray())

    /** DefaultDataSource keeps local file/content support while its HTTP leg handles redirecting CDNs. */
    private fun media3DataSourceFactory(
        rootUrl: String,
        headers: Map<String, String>,
        userAgent: String? = null,
        communityJsTransport: Boolean = false,
    ): DataSource.Factory {
        return selectMedia3DataSourceFactory(
            communityJsTransport = communityJsTransport,
            restricted = {
                val scopedHeaders = if (userAgent.isNullOrEmpty()) headers else headers + ("User-Agent" to userAgent)
                // Do not wrap this in DefaultDataSource: that class dispatches file/content/asset/data/
                // rawresource/udp itself, which would let an untrusted manifest child bypass HTTP policy.
                CommunityJsMedia3DataSourceFactory(rootUrl, scopedHeaders)
            },
            trusted = {
                val http = DefaultHttpDataSource.Factory().apply {
                    if (headers.isNotEmpty()) setDefaultRequestProperties(headers)
                    userAgent?.takeIf(String::isNotEmpty)?.let(::setUserAgent)
                    setAllowCrossProtocolRedirects(true)
                }
                DefaultDataSource.Factory(appContext, http)
            },
        )
    }

    override fun completedEpisodeInput(playable: Playable, end: PlayerState): Boolean {
        val mounted = lastPlayable ?: return false
        val load = embeddedReferenceLoad ?: return false
        return !subtitleReleased && Looper.myLooper() === player.applicationLooper && canControlPlayback() &&
            playable.mountIdentity != null && mounted.mountIdentity === playable.mountIdentity && mounted.url == playable.url &&
            end.stillEnded(_state.value) && player.playbackState == Player.STATE_ENDED &&
            player.currentMediaItem?.localConfiguration?.tag === load && !player.isPlayingAd &&
            !player.isCurrentMediaItemLive && !player.isCurrentMediaItemDynamic && player.currentTimeline.periodCount == 1 &&
            embeddedReference?.playbackEndWitness?.readToEnd(load) == true
    }

    override fun opensFinalTransport(playable: Playable): Boolean =
        media3TransportTarget(playable, MpvEngineFactory.transportUserAgent) != null

    private fun interruptServerPlayback(server: MediaServerPlayback) {
        if (subtitleReleased || serverInterrupted || lastPlayable?.playbackLease !== server) return
        serverInterrupted = true
        compatibleVideo?.close()
        compatibleVideo = null
        val interrupted = _state.value.withServerInterruption()
        lastPlayable = null
        liveMount = null
        pendingSidecar = null
        subtitleSelections.beginSource()
        player.pause()
        player.stop()
        player.clearMediaItems()
        gain.invalidate()
        retireOwnedSubtitle()
        embeddedReference?.retire(); embeddedReference = null; embeddedReferenceLoad = null
        metadataInputs.fail()
        _state.value = interrupted.copy(sessionAudioPreset = SessionAudioPresetState())
    }

    /** Hand off the same decoder only while this exact foreground load is still on screen. */
    internal fun recordingMount(playable: Playable): LiveRecordMount? {
        val mounted = lastPlayable ?: return null
        val mount = liveMount ?: return null
        val load = embeddedReferenceLoad ?: return null
        if (playable.liveProgramme == null || mounted.liveProgramme !== playable.liveProgramme ||
            mounted.mountIdentity !== playable.mountIdentity || mounted.url != playable.url ||
            !_state.value.hasPlaybackReceipt() || _state.value.startupEvidence != PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME) return null
        fun owns() = !subtitleReleased && liveMount === mount && embeddedReferenceLoad === load &&
            lastPlayable === mounted && canControlPlayback() && playable.providerIsCurrent()
        if (!owns()) return null
        return LiveRecordMount.offered(player, playable, load, ::owns) {
            if (owns()) load(mounted.copy(startPositionMs = 0), player.playWhenReady)
        }
    }

    /** A dated, single clear HLS window on the actual reader. Never extrapolate from a VOD duration. */
    internal fun liveWindow(playable: Playable): LiveProgrammeAccess.Window? {
        val mounted = lastPlayable ?: return null
        val mount = liveMount ?: return null
        val access = playable.liveProgramme ?: return null
        val load = embeddedReferenceLoad ?: return null
        if (!canControlPlayback() || !playable.isLive || playable.isTrailer || !playable.providerIsCurrent() ||
            mounted.liveProgramme !== access || mounted.mountIdentity !== playable.mountIdentity ||
            !access.current(playable.watchPartyVideoId, playable.url, playable.headers) ||
            player.playbackState != Player.STATE_READY || player.isPlayingAd || player.currentMediaItemIndex != 0 ||
            !player.isCommandAvailable(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM)) return null
        val timeline = player.currentTimeline
        if (timeline.windowCount != 1 || timeline.periodCount != 1) return null
        val window = timeline.getWindow(0, Timeline.Window())
        val config = window.mediaItem.localConfiguration ?: return null
        if (!window.isLive || !window.isDynamic || !window.isSeekable || config.tag !== load ||
            config.uri.toString() != playable.url || config.drmConfiguration != null) return null
        val playlist = (window.manifest as? HlsManifest)?.mediaPlaylist ?: return null
        fun clear(segment: HlsMediaPlaylist.SegmentBase): Boolean = segment.relativeDiscontinuitySequence == 0 &&
            !segment.hasGapTag && segment.drmInitData == null && segment.fullSegmentEncryptionKeyUri == null &&
            segment.initializationSegment?.drmInitData == null && segment.initializationSegment?.fullSegmentEncryptionKeyUri == null
        if (playlist.hasEndTag || !playlist.hasProgramDateTime || playlist.protectionSchemes != null ||
            playlist.segments.isEmpty() || playlist.segments.any { !clear(it) || !it.parts.all(::clear) } ||
            !playlist.trailingParts.all(::clear) || window.windowStartTimeMs != playlist.startTimeUs / 1000L) return null
        return access.window(mount, window.windowStartTimeMs, playlist.endTimeUs / 1000L, System.currentTimeMillis(),
            window.durationMs, window.defaultPositionMs)
    }

    private fun canControlPlayback() = originalPlaybackOwner?.isActive == true &&
        !serverInterrupted && lastPlayable?.serverAccessEnded() != true

    private val pictureShade = PictureShade()
    override val nativePictureColour = false
    override fun setPictureValues(load: Long, first: Int, second: Int, third: Int): Boolean {
        if (subtitleReleased || Looper.myLooper() !== player.applicationLooper || load != state.value.seekLoad) return false
        val values = PictureValues(first, second, third)
        if (values != PictureValues() && !canReplay(load)) return false
        return pictureShade.show(playerView?.videoSurfaceView, values)
    }

    override fun canReplay(load: Long): Boolean = !subtitleReleased && Looper.myLooper() === player.applicationLooper &&
        canControlPlayback() && load == state.value.seekLoad && embeddedReferenceLoad != null &&
        player.currentMediaItem?.localConfiguration?.tag === embeddedReferenceLoad &&
        !player.isPlayingAd && !player.isCurrentMediaItemLive && !player.isCurrentMediaItemDynamic &&
        player.isCurrentMediaItemSeekable && player.isCommandAvailable(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM)

    override val hasTemporarySubtitle: Boolean get() = replayCaption.active

    override fun replaySubtitleTracks(): List<PlayerTrack> {
        // A manifest rendition or a merged sidecar can start a separate download on selection.
        if (!canReplay(state.value.seekLoad) || player.currentManifest != null || replayCaption.active ||
            ownedSubtitle != null || pendingSidecar != null || !player.isCommandAvailable(Player.COMMAND_SET_TRACK_SELECTION_PARAMETERS) ||
            C.TRACK_TYPE_TEXT !in player.trackSelectionParameters.disabledTrackTypes) return emptyList()
        val tracks = player.currentTracks
        if (tracks.groups.size > 4096 || tracks.groups.any { it.length > 1000 }) return emptyList()
        val subtitles = mapTracks(tracks).subs
        if (subtitles != state.value.subtitleTracks || subtitles.any { it.selected }) return emptyList()
        return subtitles.filter { track ->
            val group = tracks.groups[track.id / 1000]
            val index = track.id % 1000
            val format = group.getTrackFormat(index)
            group.getTrackSupport(index) == C.FORMAT_HANDLED && format.cryptoType == C.CRYPTO_TYPE_NONE &&
                format.drmInitData == null && format.id != null && !format.id.orEmpty().startsWith("vortx-sidecar:")
        }
    }

    override fun showReplaySubtitle(track: PlayerTrack, request: PlayerSubtitleSelection): ReplayCaption? {
        if (!isSubtitleSelectionCurrent(request) || track !in replaySubtitleTracks()) return null
        val load = embeddedReferenceLoad ?: return null
        val group = player.currentTracks.groups[track.id / 1000].mediaTrackGroup
        val choice = TrackSelectionOverride(group, track.id % 1000)
        val before = player.trackSelectionParameters
        val previous = before.overrides.values.filter { it.type == C.TRACK_TYPE_TEXT }
        fun owns() = !subtitleReleased && originalPlaybackOwner?.isActive == true && embeddedReferenceLoad === load &&
            player.trackSelectionParameters.overrides[group] == choice
        // Change the text parameters atomically. Restore just those fields so audio/video edits survive.
        val hold = replayCaption.hold(current = {
            owns() && isSubtitleSelectionCurrent(request) && ownedSubtitle == null &&
                player.currentTracks.groups.getOrNull(track.id / 1000)?.mediaTrackGroup === group
        }, restore = {
            if (owns()) {
                val builder = player.trackSelectionParameters.buildUpon()
                    .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true).clearOverridesOfType(C.TRACK_TYPE_TEXT)
                for (override in previous) builder.addOverride(override)
                player.trackSelectionParameters = builder.build()
            }
        })
        player.trackSelectionParameters = before.buildUpon()
            .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, false).setOverrideForType(choice).build()
        if (hold.current()) return hold
        hold.restore()
        return null
    }

    override fun play() { if (canControlPlayback()) player.play() }
    override fun pause() { if (originalPlaybackOwner?.isActive == true) player.pause() }
    override fun togglePause() { if (canControlPlayback()) { if (player.isPlaying) player.pause() else player.play() } }
    override fun seekTo(positionMs: Long) {
        if (!canControlPlayback() || player.isPlayingAd ||
            !player.isCommandAvailable(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM)) return
        val target = positionMs.coerceIn(0L, player.duration.takeIf { it > 0 } ?: Long.MAX_VALUE)
        trailerProgress?.interrupted()
        // Media3 can send callbacks synchronously and already expose the requested position.
        _state.value = _state.value.copy(seekRevision = seekReceipt.begin(target), seekPending = true,
            seekTargetMs = target, seekLandingMs = null)
        player.seekTo(target)
    }

    override fun seekBy(deltaMs: Long) {
        if (!canControlPlayback()) return
        val origin = _state.value
        seekTo(origin.followUpSeekMs(deltaMs) ?: boundedSeekBy(player.currentPosition, deltaMs, player.duration))
    }
    override fun setPlaybackSpeed(speed: Float) { player.setPlaybackSpeed(speed.coerceIn(MIN_SPEED, MAX_SPEED)) }

    override fun selectAudioTrack(id: Int) = selectTrack(id, C.TRACK_TYPE_AUDIO)

    override fun selectSubtitleTrack(id: Int?) {
        if (id != null && !canSelectTrack(id, C.TRACK_TYPE_TEXT)) return
        if (beginSubtitleSelection() == null) return
        applySubtitleTrack(id)
    }

    private fun applySubtitleTrack(id: Int?) {
        replayCaption.end()
        pendingSidecar = null
        if (id == null) {
            // Disable text rendering entirely (subtitles off).
            player.trackSelectionParameters = player.trackSelectionParameters.buildUpon()
                .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, true)
                .build()
            return
        }
        selectTrack(id, C.TRACK_TYPE_TEXT)
    }

    private fun canSelectTrack(id: Int, type: Int): Boolean {
        if (id < 0 || subtitleReleased || originalPlaybackOwner?.isActive != true ||
            Looper.myLooper() !== player.applicationLooper) return false
        val group = player.currentTracks.groups.getOrNull(id / 1000) ?: return false
        val index = id % 1000
        return group.type == type && index < group.length &&
            media3SelectableTrackId(id / 1000, index, group.getTrackSupport(index)) == id
    }

    private fun selectTrack(id: Int, type: Int) {
        if (!canSelectTrack(id, type)) return
        val group = player.currentTracks.groups[id / 1000]
        player.trackSelectionParameters = player.trackSelectionParameters.buildUpon()
            .setTrackTypeDisabled(type, false)
            .setOverrideForType(TrackSelectionOverride(group.mediaTrackGroup, id % 1000))
            .build()
    }

    // External subtitle add: a URL the viewer adds by hand re-issues the media item with the extra sidecar
    // appended. App-drawn files (add-on, community, own) never take that path: they go to the overlay, whose
    // clock carries the subtitle delay (Media3 itself has no live sub-delay knob).
    private var lastPlayable: Playable? = null
    private var displayGeneration = 0L

    override fun displayMediaGeneration(): Long? = displayGeneration.takeIf {
        !subtitleReleased && Looper.myLooper() === player.applicationLooper && canControlPlayback() &&
            embeddedReferenceLoad != null && player.currentMediaItem?.localConfiguration?.tag === embeddedReferenceLoad
    }

    // The hosted PlayerView, kept so [applySubtitleStyle] can restyle its SubtitleView after creation.
    private var playerView: PlayerView? = null
    private var pictureZoom = 1f

    override fun setPictureZoom(scale: Float) {
        if (!scale.isFinite() || scale !in 1f..3f) return
        pictureZoom = scale
        playerView?.videoSurfaceView?.apply {
            // The inner aspect frame can be narrower than the window. Keep clipping at the outer
            // PlayerView so enlarging a letterboxed picture can also fill the bars.
            (parent as? FrameLayout)?.clipChildren = scale == 1f
            scaleX = scale
            scaleY = scale
        }
    }

    // ExoPlayer has one volume and no separate mute, so keep the transition state explicitly.
    private var muteState = ExoMuteState()

    override fun addExternalSubtitle(url: String) {
        val original = beginSubtitleSelection() ?: return
        addExternalSubtitle(url, original)
    }

    override fun beginSubtitleSelection(): PlayerSubtitleSelection? {
        if (subtitleReleased || originalPlaybackOwner?.isActive != true || Looper.myLooper() !== player.applicationLooper) return null
        replayCaption.end()
        retireOwnedSubtitle()
        pendingSidecar = null
        return subtitleSelections.beginChoice()
    }
    override fun captureSubtitleSelection(): PlayerSubtitleSelection? =
        if (!subtitleReleased && originalPlaybackOwner?.isActive == true && Looper.myLooper() === player.applicationLooper) subtitleSelections.capture() else null
    override fun isSubtitleSelectionCurrent(request: PlayerSubtitleSelection): Boolean =
        !subtitleReleased && originalPlaybackOwner?.isActive == true && Looper.myLooper() === player.applicationLooper && subtitleSelections.isCurrent(request)

    // This reads only the published original owner and synchronized authority. No Player/Looper call
    // is permitted from the guarded download/parser worker; this is not final mount admission.
    override fun isSubtitlePreparationCurrent(request: PlayerSubtitleSelection): Boolean =
        originalPlaybackOwner?.isActive == true && subtitleSelections.isCurrent(request)

    override fun selectSubtitleTrack(id: Int?, request: PlayerSubtitleSelection): Boolean {
        if (!isSubtitleSelectionCurrent(request) || id != null && !canSelectTrack(id, C.TRACK_TYPE_TEXT)) return false
        retireOwnedSubtitle()
        applySubtitleTrack(id)
        return true
    }

    override suspend fun selectExternalSubtitleAutomatically(
        url: String,
        language: String,
        request: PlayerSubtitleSelection,
        subtitleKey: String?,
    ): PlayerExternalSubtitleSelectionResult {
        if (!isSubtitleSelectionCurrent(request)) return PlayerExternalSubtitleSelectionResult.SUPERSEDED
        // Community and own files are parsed by the add-on parser and drawn on the overlay in every format it
        // reads. The media item is never re-issued for them, so a pick never stalls playback.
        val format = overlayFormat(externalSubtitleMimeDecision(url).mimeType)
            ?: return PlayerExternalSubtitleSelectionResult.FAILED
        val base = lastPlayable ?: return PlayerExternalSubtitleSelectionResult.FAILED
        val declared = normalizedExternalSubtitles(base)
        val exact = declared.withIndex().filter { it.value.url == url }
        if (exact.size > 1) return PlayerExternalSubtitleSelectionResult.FAILED
        val headers = exact.singleOrNull()?.let { media3RequestHeaderPlan(base, declared).subtitleHeaders(it.index) }.orEmpty()
        val factory = media3DataSourceFactory(url, headers, communityJsTransport = base.communityJsTransport)
        val originalOwner = originalPlaybackOwner ?: return PlayerExternalSubtitleSelectionResult.SUPERSEDED
        val maxBytes = SubtitleReferencePresentationCore.maximumSrtBytes
        val bytes = runInterruptible(Dispatchers.IO) {
            if (!originalOwner.isActive || !subtitleSelections.isCurrent(request)) return@runInterruptible null
            val dataSource = factory.createDataSource()
            try {
                val started = SystemClock.elapsedRealtime()
                val expectedBytes = dataSource.open(DataSpec.Builder().setUri(Uri.parse(url)).build())
                if (expectedBytes > maxBytes) return@runInterruptible null
                val input = object : InputStream() {
                    override fun read(): Int {
                        val one = ByteArray(1)
                        val count = read(one, 0, 1)
                        return if (count < 0) -1 else one[0].toInt() and 255
                    }
                    override fun read(bytes: ByteArray, offset: Int, length: Int): Int {
                        if (!originalOwner.isActive || !subtitleSelections.isCurrent(request) ||
                            Thread.currentThread().isInterrupted || SystemClock.elapsedRealtime() - started >= 20_000L)
                            throw java.io.InterruptedIOException("Subtitle acquisition retired or expired")
                        return dataSource.read(bytes, offset, length)
                    }
                }
                val read = SubtitleAlignmentFile.readBounded(input, maxBytes) ?: return@runInterruptible null
                if (expectedBytes >= 0L && expectedBytes != read.size.toLong()) return@runInterruptible null
                read
            } catch (_: java.io.IOException) { null }
            catch (_: RuntimeException) { null }
            finally { try { dataSource.close() } catch (_: java.io.IOException) { } }
        }
        currentCoroutineContext().ensureActive()
        if (!isSubtitleSelectionCurrent(request)) return PlayerExternalSubtitleSelectionResult.SUPERSEDED
        if (bytes == null) return PlayerExternalSubtitleSelectionResult.FAILED
        val job = currentCoroutineContext()[Job]
        val parsed = withContext(Dispatchers.Default) {
            Media3AddonSubtitleParser.parse(bytes, format,
                permitsUse = { originalOwner.isActive && subtitleSelections.isCurrent(request) },
                isCancelled = { job?.isActive == false })
        }
        currentCoroutineContext().ensureActive()
        if (!isSubtitleSelectionCurrent(request)) return PlayerExternalSubtitleSelectionResult.SUPERSEDED
        if (parsed == null) return PlayerExternalSubtitleSelectionResult.FAILED
        return mountOverlay(request, parsed.presentation, parsed.cues, parsed.alignmentSrtBytes(), language) { true }
    }

    /** No external track URL, alignment attempt or unguarded prepared variant for a saved local SRT. */
    override fun selectDownloadCaption(source: PlayerAddonSubtitleSource, request: PlayerSubtitleSelection):
        PlayerExternalSubtitleSelectionResult {
        val snapshot = source.snapshotIfCurrent() ?: return PlayerExternalSubtitleSelectionResult.SUPERSEDED
        return mountOverlay(request, snapshot.presentation, snapshot.cues, null, "", attempt = false, permitsUse = snapshot::isCurrent)
    }

    override suspend fun selectAddonSubtitle(
        source: PlayerAddonSubtitleSource,
        language: String,
        request: PlayerSubtitleSelection,
        subtitleKey: String?,
    ): PlayerExternalSubtitleSelectionResult {
        if (!isSubtitleSelectionCurrent(request) || !source.isCurrent())
            return PlayerExternalSubtitleSelectionResult.SUPERSEDED
        val snapshot = source.snapshotIfCurrent() ?: return PlayerExternalSubtitleSelectionResult.SUPERSEDED
        // The presentation is already bounded and parsed. There is no Media3 URL datasource, video
        // remount, installed-origin permission expansion, or second file request at this boundary.
        return mountOverlay(request, snapshot.presentation, snapshot.cues, snapshot.alignmentSrtBytes(), language,
            streamDisplay = source.streamDisplay?.let { it::retainsDisplay }, permitsUse = snapshot::isCurrent)
    }

    /**
     * A prepared timing file (the engine's corrected file, or the kept lines retimed by a frame rate fix) is
     * drawn on the overlay like any app file, with no attempt: it is the result of one. The overlay keeps no
     * variants, so a variant is always parsed and drawn again.
     */
    override suspend fun mountPreparedSubtitle(
        srt: ByteArray,
        language: String,
        request: PlayerSubtitleSelection,
        subtitleKey: String,
        base: SubtitleMountBase,
    ): PlayerSubtitleMountResult =
        mountPreparedStreamSubtitle(srt, language, request, subtitleKey, base, { true }, { true })

    override suspend fun mountPreparedStreamSubtitle(
        srt: ByteArray,
        language: String,
        request: PlayerSubtitleSelection,
        subtitleKey: String,
        base: SubtitleMountBase,
        permitsUse: () -> Boolean,
        retainsDisplay: () -> Boolean,
    ): PlayerSubtitleMountResult {
        if (!isSubtitleSelectionCurrent(request) || !permitsUse()) return PlayerSubtitleMountResult.SUPERSEDED
        val originalOwner = originalPlaybackOwner ?: return PlayerSubtitleMountResult.SUPERSEDED
        val job = currentCoroutineContext()[Job]
        val parsed = withContext(Dispatchers.Default) {
            Media3AddonSubtitleParser.parse(srt, Media3AddonSubtitleParser.Format.SRT,
                permitsUse = { originalOwner.isActive && subtitleSelections.isCurrent(request) && permitsUse() },
                isCancelled = { job?.isActive == false })
        }
        currentCoroutineContext().ensureActive()
        if (!isSubtitleSelectionCurrent(request) || !permitsUse()) return PlayerSubtitleMountResult.SUPERSEDED
        if (parsed == null) return PlayerSubtitleMountResult.FAILED
        return when (mountOverlay(request, parsed.presentation, parsed.cues, alignmentBytes = null, language,
            attempt = false, streamDisplay = retainsDisplay, permitsUse = permitsUse)) {
            PlayerExternalSubtitleSelectionResult.SUPERSEDED, PlayerExternalSubtitleSelectionResult.NEEDS_STOP ->
                PlayerSubtitleMountResult.SUPERSEDED
            PlayerExternalSubtitleSelectionResult.FAILED, PlayerExternalSubtitleSelectionResult.LIMIT -> PlayerSubtitleMountResult.FAILED
            PlayerExternalSubtitleSelectionResult.ALIGNED, PlayerExternalSubtitleSelectionResult.SELECTED_WITHOUT_ALIGNMENT ->
                PlayerSubtitleMountResult.MOUNTED
        }
    }

    /**
     * Draws an app-parsed subtitle on the overlay over the load that is playing. No embedded reference is needed:
     * without one the subtitle is drawn as delivered and the attempt reports that this player cannot check it.
     */
    private fun mountOverlay(
        request: PlayerSubtitleSelection,
        presentation: SubtitleCuePresentation,
        cues: List<TimedCue>,
        alignmentBytes: ByteArray?,
        language: String,
        /** False for a prepared timing file: it is the result of an attempt and starts none. */
        attempt: Boolean = true,
        streamDisplay: (() -> Boolean)? = null,
        permitsUse: () -> Boolean,
    ): PlayerExternalSubtitleSelectionResult {
        if (!isSubtitleSelectionCurrent(request) || !permitsUse()) return PlayerExternalSubtitleSelectionResult.SUPERSEDED
        val sourceLoad = player.currentMediaItem?.localConfiguration?.tag
            ?: return PlayerExternalSubtitleSelectionResult.FAILED
        // The witness is used only for its own load; a failed or missing one leaves the overlay untimed.
        val capture = embeddedReference?.takeIf { embeddedReferenceLoad === sourceLoad }
        replayCaption.end()
        retireOwnedSubtitle()
        pendingSidecar = null
        val owned = OwnedSubtitle(request, capture, sourceLoad, presentation, language, cues,
            streamDisplay ?: permitsUse)
        owned.delayWritten = overlayDelayMs != 0L
        ownedSubtitle = owned
        playerView?.subtitleView?.visibility = View.INVISIBLE
        ownedSubtitleView?.visibility = View.VISIBLE
        applySubtitleStyle()
        redrawOwnedSubtitle()
        if (!ownsSubtitle(owned)) return PlayerExternalSubtitleSelectionResult.SUPERSEDED
        timingGate.mounted(request)
        if (attempt) startOverlayAttempt(owned, alignmentBytes, language)
        return PlayerExternalSubtitleSelectionResult.SELECTED_WITHOUT_ALIGNMENT
    }

    /**
     * The one automatic attempt of an overlay mount (design 5.5). Only an authored SRT can be checked. The
     * end-of-input witness rarely completes in ordinary viewing, so the wait for it is bounded by the attempt
     * budget from the mount, and the alignment gets what is left. Exactly one verdict follows the mount; a
     * newer mount, an Off or a new load cancels the attempt and it reports nothing.
     */
    private fun startOverlayAttempt(owned: OwnedSubtitle, alignmentBytes: ByteArray?, language: String) {
        if (alignmentBytes == null) {
            timingGate.verdict(owned.original, SubtitleTimingVerdict.NotEligible)
            return
        }
        val capture = owned.capture
        if (capture == null || capture.isUnavailable || !zeroOriginPrimaryPeriod(owned.sourceLoad)) {
            timingGate.verdict(owned.original, SubtitleTimingVerdict.PlayerCannot)
            return
        }
        val startedAtMs = SystemClock.elapsedRealtime()
        alignmentJob = alignmentScope.launch {
            var recorded: SubtitleTimingVerdict? = null
            var end = SubtitleAttemptEnd.SUPERSEDED
            try {
                end = overlayAttempt(owned, capture, alignmentBytes, language, startedAtMs) { recorded = it }
            } finally {
                SubtitleTimingVerdict.reported(recorded, end)?.let { timingGate.verdict(owned.original, it) }
            }
        }
    }

    private suspend fun overlayAttempt(
        owned: OwnedSubtitle,
        capture: Media3EmbeddedReferenceCapture,
        alignmentBytes: ByteArray,
        language: String,
        startedAtMs: Long,
        record: (SubtitleTimingVerdict) -> Unit,
    ): SubtitleAttemptEnd {
        val waited = Media3ReferenceWait.await(
            isOwned = { ownsSubtitle(owned) },
            isComplete = { capture.isComplete },
            isUnavailable = { capture.isUnavailable },
            startedAtMs = startedAtMs,
            nowMs = SystemClock::elapsedRealtime,
            pause = { delay(it) },
        )
        when (waited) {
            Media3ReferenceWait.End.RETIRED -> return SubtitleAttemptEnd.SUPERSEDED
            Media3ReferenceWait.End.UNAVAILABLE, Media3ReferenceWait.End.EXPIRED -> {
                record(SubtitleTimingVerdict.PlayerCannot)
                return SubtitleAttemptEnd.ENDED
            }
            Media3ReferenceWait.End.COMPLETE -> Unit
        }
        val (reference, track) = exactEmbeddedReference(capture, owned.sourceLoad, language)
            ?: return SubtitleAttemptEnd.ENDED
        val timings = reference.occurrences.map { SubtitleReferenceQuery.Timing(it.startUs / 1000L, it.endUs / 1000L) }
        val remainingMs = Media3ReferenceWait.BUDGET_MS - (SystemClock.elapsedRealtime() - startedAtMs)
        val outcome = SubtitleAlignmentWork.align(alignmentBytes, timings, track.language, track.forced,
            budgetMs = remainingMs)
        record(SubtitleTimingVerdict.of(outcome, SubtitleTimingVerdict.sentCues(alignmentBytes)))
        val file = (outcome as? ReferenceOutcome.Aligned)?.aligned ?: return SubtitleAttemptEnd.ENDED
        val corrected = withContext(Dispatchers.Default) { SubtitleReferencePresentation.prepare(file) }
            ?: return SubtitleAttemptEnd.ENDED
        if (!ownsSubtitle(owned)) return SubtitleAttemptEnd.SUPERSEDED
        if (!capture.isCurrent(reference) || !exactReferenceStillPresent(track) ||
            !zeroOriginPrimaryPeriod(owned.sourceLoad)) return SubtitleAttemptEnd.ENDED
        // Never over a hand timing or a rejection, and never on top of a delay already in force for this mount.
        if (!permitsLateSubtitleSwap(subtitleTimingStateReader?.invoke(), owned.delayWritten)) return SubtitleAttemptEnd.ENDED
        owned.reference = reference
        owned.referenceTrack = track
        owned.presentation = corrected
        redrawOwnedSubtitle()
        return SubtitleAttemptEnd.APPLIED
    }

    private fun redrawOwnedSubtitle() {
        ownedSubtitleClock.reset()
        mainHandler.removeCallbacks(ownedSubtitleTicker)
        ownedSubtitleTicker.run()
    }

    private fun overlayFormat(mimeType: String?): Media3AddonSubtitleParser.Format? = when (mimeType) {
        MimeTypes.APPLICATION_SUBRIP -> Media3AddonSubtitleParser.Format.SRT
        MimeTypes.TEXT_VTT -> Media3AddonSubtitleParser.Format.VTT
        MimeTypes.TEXT_SSA -> Media3AddonSubtitleParser.Format.ASS
        else -> null
    }

    private fun ownsSubtitle(owned: OwnedSubtitle): Boolean = ownedSubtitle === owned &&
        isSubtitleSelectionCurrent(owned.original) && owned.permitsUse() &&
        (owned.capture == null || embeddedReference === owned.capture && embeddedReferenceLoad === owned.sourceLoad) &&
        player.currentMediaItem?.localConfiguration?.tag === owned.sourceLoad

    private fun retireOwnedSubtitle() {
        alignmentJob?.cancel(); alignmentJob = null
        ownedSubtitle = null
        ownedSubtitleClock.reset()
        mainHandler.removeCallbacks(ownedSubtitleTicker)
        drawnCues = emptyList()
        ownedSubtitleView?.setCues(emptyList())
        ownedSubtitleView?.visibility = View.GONE
        playerView?.subtitleView?.visibility = View.VISIBLE
        if (sceneMask != null && !subtitleReleased) showSceneCues(player.currentCues.cues)
    }

    private class EmbeddedTrack(
        val group: androidx.media3.common.TrackGroup,
        val index: Int,
        val formatId: String,
        val language: String?,
        val forced: Boolean,
    )

    /** Both the real primary timeline origin and current track-group identity authenticate sample time. */
    private fun zeroOriginPrimaryPeriod(load: Any): Boolean {
        if (subtitleReleased || player.isPlayingAd) return false
        val timeline = player.currentTimeline
        if (timeline.periodCount != 1 || timeline.windowCount != 1 || player.currentPeriodIndex != 0) return false
        val period = timeline.getPeriod(0, Timeline.Period(), true)
        val window = timeline.getWindow(0, Timeline.Window())
        return period.windowIndex == 0 && period.positionInWindowUs == 0L && window.positionInFirstPeriodUs == 0L &&
            !window.isDynamic && !window.isLive && window.mediaItem.localConfiguration?.tag === load
    }

    private fun exactEmbeddedReference(capture: Media3EmbeddedReferenceCapture, load: Any, language: String):
        Pair<Media3EmbeddedReferenceCapture.Snapshot, EmbeddedTrack>? {
        if (!zeroOriginPrimaryPeriod(load)) return null
        val tracks = player.currentTracks.groups.filter { it.type == C.TRACK_TYPE_TEXT }
            .flatMap { group -> (0 until group.length).mapNotNull { index ->
                val format = group.getTrackFormat(index)
                val id = format.id?.takeIf { it.isNotEmpty() && !it.startsWith("vortx-sidecar:") } ?: return@mapNotNull null
                EmbeddedTrack(group.mediaTrackGroup, index, id, format.language,
                    (format.selectionFlags and C.SELECTION_FLAG_FORCED) != 0)
            } }
        if (tracks.size > 4096) return null
        val ordered = tracks.sortedBy { if (TrackSelector.matches(it.language, language)) 0 else 1 }
        for (track in ordered) {
            if (tracks.count { it.formatId == track.formatId } != 1) continue
            val snapshot = capture.snapshot(load, track.formatId) ?: continue
            if (capture.isCurrent(snapshot) && exactReferenceStillPresent(track)) return snapshot to track
        }
        return null
    }

    private fun exactReferenceStillPresent(original: EmbeddedTrack): Boolean {
        val matches = player.currentTracks.groups.filter { it.type == C.TRACK_TYPE_TEXT && it.mediaTrackGroup === original.group }
        val group = matches.singleOrNull() ?: return false
        return original.index in 0 until group.length && group.getTrackFormat(original.index).id == original.formatId
    }

    override fun addExternalSubtitle(url: String, request: PlayerSubtitleSelection): Boolean {
        if (compatibleVideo != null || (lastPlayable?.playbackLease as? MediaServerPlayback)?.periods?.isNotEmpty() == true) return false
        // Player commands and listeners share the application looper. Do not publish a pending
        // selection from another thread or adopt anything after retirement.
        if (!isSubtitleSelectionCurrent(request)) return false
        replayCaption.end()
        retireOwnedSubtitle()
        pendingSidecar = null
        val base = lastPlayable ?: return false
        if (externalSubtitleMimeDecision(url).mimeType == null) return false
        val existing = normalizedExternalSubtitles(base).count { it.url == url }
        if (existing > 1) return false // Ambiguous source configuration is not an exact file identity.
        pendingSidecar = PendingSidecar(sidecarIdentities.idFor(url), request)
        if (existing == 1) {
            // Off -> the same mounted URI is a selection, not a second download/remount. Inventory
            // need not grow, and an unrelated late sidecar cannot be selected in its place.
            selectPendingSidecar()
            publish(tracks = player.currentTracks)
            return true
        }
        val updated = withAdditionalExternalSubtitle(base, url)
        // Sidecars replace the Media3 item, not the viewer's intent. Capture before setMediaSource resets
        // state; preserve even a zero/sub-five-second position instead of replaying the old resume target.
        val intent = ExoSubtitleRemountIntent(player.currentPosition.coerceAtLeast(0L), player.playWhenReady)
        load(updated, playWhenReady = intent.playWhenReady, remountPositionMs = intent.positionMs)
        return true
    }

    /** Bind Cast consent to the selected Media3 format from this load, never a language or list index. */
    override fun castSubtitleKey(trackId: Int): String? {
        if (subtitleReleased || originalPlaybackOwner?.isActive != true || pendingSidecar != null ||
            Looper.myLooper() !== player.applicationLooper) return null
        val base = lastPlayable ?: return null
        var formatId: String? = null
        player.currentTracks.groups.forEachIndexed { groupIndex, group ->
            if (group.type == C.TRACK_TYPE_TEXT) for (i in 0 until group.length) {
                if (!group.isTrackSelected(i)) continue
                if (formatId != null || encodeTrackId(groupIndex, i) != trackId) return null
                formatId = group.getTrackFormat(i).id ?: return null
            }
        }
        val selected = formatId ?: return null
        val track = normalizedExternalSubtitles(base).singleOrNull { sidecarIdentities.existingId(it.url) == selected }
            ?: return null
        return if (track.headers.isEmpty()) SubtitleTimingMemory.addonSubtitleKey(track.url) else null
    }

    private fun selectPendingSidecar() {
        if (subtitleReleased || Looper.myLooper() !== player.applicationLooper) return
        val pending = pendingSidecar ?: return
        if (!isSubtitleSelectionCurrent(pending.original)) {
            pendingSidecar = null
            return
        }
        val groups = player.currentTracks.groups
        if (groups.size > 4096) return
        val candidates = mutableListOf<OwnedSubtitleTrack>()
        groups.forEachIndexed { groupIndex, group ->
            if (group.type == C.TRACK_TYPE_TEXT) {
                for (trackIndex in 0 until group.length) {
                    if (candidates.size == 4096) return
                    candidates.add(OwnedSubtitleTrack(groupIndex, trackIndex,
                        group.getTrackFormat(trackIndex).id))
                }
            }
        }
        val exact = uniqueOwnedSubtitleTrack(pending.formatId, candidates) ?: return
        // This method never suspends. Clear before applying the override, which may deliver a
        // reentrant track callback; that callback must not select the request a second time.
        if (pendingSidecar !== pending) return
        pendingSidecar = null
        val group = groups[exact.group]
        if (media3SelectableTrackId(exact.group, exact.track, group.getTrackSupport(exact.track)) == null) return
        player.trackSelectionParameters = player.trackSelectionParameters.buildUpon()
            .setTrackTypeDisabled(C.TRACK_TYPE_TEXT, false)
            .setOverrideForType(TrackSelectionOverride(group.mediaTrackGroup, exact.track))
            .build()
    }

    internal data class ExoSubtitleRemountIntent(val positionMs: Long, val playWhenReady: Boolean)

    // The overlay delay. A delay never begins a selection: beginning one retires the overlay it moves, so every
    // write uses a captured receipt. Media3's own text renderer has no delay; only the overlay is moved.
    override val subtitleDelayAvailable: Boolean get() = ownedSubtitle != null
    // Every external subtitle is drawn on the overlay, so its delay exists as soon as it is mounted.
    override val externalSubtitleDelayAvailable: Boolean get() = true
    // The video's own tracks are drawn by Media3's text renderer, which has no delay, whatever overlay is up.
    override val embeddedSubtitleDelayAvailable: Boolean get() = false
    override fun subtitleDelayReceipt(): PlayerSubtitleSelection? = captureSubtitleSelection()
    override fun setSubtitleDelay(seconds: Double, request: PlayerSubtitleSelection): Boolean {
        if (!isSubtitleSelectionCurrent(request)) return false
        val delayMs = SubtitleReferencePresentationCore.overlayDelayMs(seconds) ?: return false
        writeOverlayDelay(delayMs)
        return true
    }
    override suspend fun resetSubtitleDelay(): Boolean = withContext(Dispatchers.Main.immediate) {
        val receipt = captureSubtitleSelection() ?: return@withContext false
        setSubtitleDelay(0.0, receipt)
    }
    override fun setSubtitleDelay(seconds: Double) {
        val original = captureSubtitleSelection() ?: return
        setSubtitleDelay(seconds, original)
    }

    private fun writeOverlayDelay(delayMs: Long) {
        overlayDelayMs = delayMs
        val owned = ownedSubtitle ?: return
        owned.delayWritten = true
        redrawOwnedSubtitle()
    }

    override suspend fun readAudioOutput(routeChangedAtMs: Long, mediaDeviceId: Int?): AudioOutputReading? {
        if (subtitleReleased || originalPlaybackOwner?.isActive != true || Looper.myLooper() !== player.applicationLooper) return null
        val probe = metadataInputs.routeProbe
        val active = if (probe == null || !player.isPlaying) null else withContext(Dispatchers.IO) { probe() }
        if (subtitleReleased || originalPlaybackOwner?.isActive != true || probe !== metadataInputs.routeProbe) return null
        val timeline = player.currentTimeline
        val index = player.currentPeriodIndex
        if (player.isPlayingAd || index !in 0 until timeline.periodCount) return null
        val period = timeline.getPeriod(index, Timeline.Period(), true)
        if (period.windowIndex !in 0 until timeline.windowCount) return null
        val tag = timeline.getWindow(period.windowIndex, Timeline.Window()).mediaItem.localConfiguration?.tag
        return metadataInputs.audioOutput(tag, period.uid, routeChangedAtMs, mediaDeviceId, active.takeIf { player.isPlaying })
    }

    // Documented no-op: ExoPlayer exposes no live audio-delay (audio/video sync is the renderer's job),
    // so there is nothing to drive here. The mpv engine implements this via `audio-delay`.
    override fun setAudioDelay(seconds: Double) { /* not supported on ExoPlayer; mpv-only control */ }

    // Documented no-op: DefaultAudioSink negotiates channel layout / Atmos passthrough against the device's
    // AudioCapabilities on its own and offers no runtime force. The router already routes Atmos/passthrough
    // streams here precisely for that auto-negotiation, so there is nothing to override. The mpv engine
    // implements the manual auto/stereo/surround/passthrough control.
    override fun setAudioOutputMode(mode: AudioOutputMode) { /* auto-negotiated by DefaultAudioSink */ }

    /// Chapters this engine can see: ONLY the in-stream ID3 `CHAP` frames delivered through
    /// [Player.Listener.onMetadata] (HLS / MP3 / AAC that carry them). Media3 does NOT expose MP4 or Matroska
    /// container chapter atoms through any public API, so those titles still show none here (the libmpv engine
    /// reads `chapter-list` and does surface them). This is an honest partial, not a no-op: the picker now
    /// works wherever Media3 actually delivers chapters.
    override fun chapters(): List<PlayerChapter> = chapterStore.sortedBy { it.startMs }

    private val sceneSound = SceneSound()
    private var sceneMask: SceneWords? = null

    override fun sceneMute(load: Long): (() -> Unit)? {
        if (!canReplay(load) || muteState.muted) return null
        val previous = player.volume.takeIf { it > 0f } ?: return null
        return sceneSound.take(
            start = {
                player.volume = 0f
                player.volume == 0f
            },
            restore = { if (!subtitleReleased && !muteState.muted && player.volume == 0f) player.volume = previous },
        )
    }

    override fun sceneWords(load: Long, words: Set<String>): (() -> Unit)? {
        if (words.isEmpty() || !canReplay(load)) return null
        val requested = SceneWords(words)
        sceneMask = requested
        if (ownedSubtitle != null) redrawOwnedSubtitle() else showSceneCues(player.currentCues.cues)
        return {
            if (!subtitleReleased && sceneMask === requested) {
                sceneMask = null
                if (ownedSubtitle != null) redrawOwnedSubtitle() else showSceneCues(emptyList())
            }
        }
    }

    // PlayerView also receives the original cues. Hide its subtitle plane while the local plane
    // presents filtered text, so listener order cannot repaint the original over the replacement.
    private fun showSceneCues(cues: List<Cue>) {
        val display = ownedSubtitleView ?: return
        val filtered = sceneMask != null
        playerView?.subtitleView?.visibility = if (filtered) View.INVISIBLE else View.VISIBLE
        display.visibility = if (filtered) View.VISIBLE else View.GONE
        display.setApplyEmbeddedStyles(false)
        updateCaptionClearance(cues, owned = true)
        display.setCues(maskSceneCues(cues, sceneMask))
    }

    override fun setVolume(volume0to100: Double) {
        sceneSound.release()
        val transition = muteState.withRequestedVolume((soundRules.limit(volume0to100) / 100.0).toFloat())
        muteState = transition.state
        player.volume = transition.outputVolume
    }

    override fun setMuted(muted: Boolean) {
        sceneSound.release()
        val transition = muteState.transitionTo(muted, player.volume.coerceAtMost(soundRules.ceiling / 100f))
        muteState = transition.state
        player.volume = transition.outputVolume
    }

    private var captionStyle = SubtitleStyle.defaults()
    private var captionFaceJob: Job? = null
    private var captionTransportHeight = 0
    private var liftNativeCaption = false
    private var liftOwnedCaption = false

    override fun setCaptionTransportHeight(height: Int) {
        if (subtitleReleased || height == captionTransportHeight) return
        captionTransportHeight = height.coerceAtLeast(0)
        placeCaptions()
    }

    private fun updateCaptionClearance(cues: List<Cue>, owned: Boolean) {
        if (subtitleReleased) return
        val cue = cues.singleOrNull()
        val lift = cue?.text != null && cue.bitmap == null && cue.line == Cue.DIMEN_UNSET &&
            cue.verticalType == Cue.TYPE_UNSET
        if (lift == (if (owned) liftOwnedCaption else liftNativeCaption)) return
        if (owned) liftOwnedCaption = lift else liftNativeCaption = lift
        if (captionTransportHeight > 0) placeCaptions()
    }

    // Recompute only the geometry on rotation, letterboxing and zoom. The native view can already be
    // sized to the picture. The external overlay fills the entire host, including any letterbox bars.
    private fun placeCaptions() {
        val native = playerView ?: return
        val video = player.videoSize
        val aspect = video.width * video.pixelWidthHeightRatio / video.height.coerceAtLeast(1)
        for (view in listOfNotNull(native.subtitleView, ownedSubtitleView)) {
            val lift = if (view === ownedSubtitleView) liftOwnedCaption else liftNativeCaption
            val placement = captionStyle.placement(view.width, view.height, native.height, aspect,
                native.resizeMode == AspectRatioFrameLayout.RESIZE_MODE_FIT, if (lift) captionTransportHeight else 0,
                hostWidth = native.width)
            view.setFractionalTextSize(placement.textFraction)
            view.setBottomPaddingFraction(placement.bottomPadding)
        }
    }

    private val captionLayout = View.OnLayoutChangeListener { _, left, top, right, bottom, oldLeft, oldTop, oldRight, oldBottom ->
        if (!subtitleReleased && (right - left != oldRight - oldLeft || bottom - top != oldBottom - oldTop)) placeCaptions()
    }

    override fun applySubtitleStyle() {
        val views = listOfNotNull(playerView?.subtitleView, ownedSubtitleView)
        val style = SubtitleStyle.current(appContext)
        captionStyle = style
        val caption = style.asMedia3Style()
        for (view in views) {
            view.setApplyEmbeddedStyles(view === ownedSubtitleView && ownedSubtitle != null)
            view.setStyle(caption)
        }
        placeCaptions()
        captionFaceJob?.cancel()
        if (!style.adjustments.localFont || views.isEmpty()) return
        val viewer = CaptionViewer.current(appContext) ?: return
        captionFaceJob = alignmentScope.launch {
            val face = captionFace(appContext, viewer) ?: return@launch
            if (subtitleReleased || captionStyle !== style || viewer != CaptionViewer.current(appContext)) return@launch
            val personalised = style.asMedia3Style(face)
            for (view in views) {
                if (view === playerView?.subtitleView || view === ownedSubtitleView) view.setStyle(personalised)
            }
        }
    }

    // Ordinary format getters can still describe a previous load or a prebuffered successor.
    // Use the same attributed playing period as the metadata feeding the Info sheet.
    override fun playbackStats(): List<Pair<String, String>> {
        val (video, audio) = activeInputFormats()
        if (video == null && audio == null) return emptyList()
        val stats = mutableListOf<Pair<String, String>>()
        video?.let { v ->
            if (v.width > 0 && v.height > 0) stats += "Resolution" to "${v.width}x${v.height}"
            v.codecs?.let { stats += "Video codec" to it }
            if (v.frameRate > 0f) stats += "Frame rate" to String.format(java.util.Locale.ROOT, "%.3f fps", v.frameRate)
            if (v.bitrate != Format.NO_VALUE) stats += "Video bitrate" to "${v.bitrate / 1000} kbps"
        }
        audio?.takeIf { matchingAudioTrackId(it) != null }?.let { a ->
            a.codecs?.let { stats += "Audio codec" to it }
            if (a.channelCount != Format.NO_VALUE) stats += "Channels" to a.channelCount.toString()
            if (a.sampleRate != Format.NO_VALUE) stats += "Sample rate" to "${a.sampleRate} Hz"
        }
        // Performance rows: dropped video frames (from Media3's decoder counters) and how many seconds of
        // buffer sit ahead of the playhead, the ExoPlayer analogue of the mpv frame-drop / cache readout.
        if (video != null && video.width > 0 && video.height > 0) player.videoDecoderCounters?.let { counters ->
            counters.ensureUpdated()
            if (counters.droppedBufferCount >= 0) stats += "Dropped frames" to counters.droppedBufferCount.toString()
        }
        val buffered = player.bufferedPosition
        val current = player.currentPosition
        if (buffered >= 0L && current >= 0L) {
            val aheadMs = (buffered - current).coerceAtLeast(0L)
            stats += "Buffer ahead" to String.format(java.util.Locale.ROOT, "%.1fs", aheadMs / 1000.0)
        }
        return stats
    }

    override fun openPlaybackMeter(): PlaybackMeter? {
        if (subtitleReleased || Looper.myLooper() !== player.applicationLooper || !canControlPlayback()) return null
        val input = meterInput ?: return null
        val load = embeddedReferenceLoad ?: return null
        val initial = state.value
        val (video, audio) = activeInputFormats()
        val picture = video != null && video.width > 0 && video.height > 0
        if ((!picture && (audio == null || matchingAudioTrackId(audio) == null)) || initial.seekPending) return null
        val period = player.currentPeriodIndex
        val decoder = metadataInputs.decoderFor(video = true)
        val counters = if (picture) player.videoDecoderCounters else null
        val frames = FrameReleaseTimes()
        val bytes = input.start()
        val listener = VideoFrameMetadataListener { _, releaseNs, format, _ ->
            if (!input.current(bytes)) return@VideoFrameMetadataListener
            val now = state.value
            if (format == video && embeddedReferenceLoad === load && !now.isPaused && !now.isBuffering &&
                !now.seekPending && initial.seekRevision == now.seekRevision && originalPlaybackOwner?.isActive == true)
                frames.record(releaseNs)
            else frames.reset()
        }
        val observing = picture && try {
            player.setVideoFrameMetadataListener(listener)
            true
        } catch (_: RuntimeException) {
            false
        }
        fun current(): Boolean {
            val now = state.value
            if (subtitleReleased || !input.current(bytes) || !canControlPlayback() || embeddedReferenceLoad !== load ||
                now.seekPending || initial.seekRevision != now.seekRevision || !initial.matchesPlaybackInfo(now) ||
                period != player.currentPeriodIndex || decoder !== metadataInputs.decoderFor(video = true) ||
                (picture && counters !== player.videoDecoderCounters)) return false
            val (currentVideo, currentAudio) = activeInputFormats()
            return video === currentVideo && audio === currentAudio
        }
        return PlaybackMeter(read = read@{
            if (!current()) return@read null
            counters?.ensureUpdated()
            if (!player.isPlaying) frames.reset()
            MeterReading(
                positionS = player.currentPosition / 1000.0,
                endS = player.bufferedPosition / 1000.0,
                bytes = bytes.get(),
                dropped = counters?.droppedBufferCount,
                pacing = frames.take(),
                observesPacing = observing,
            ).takeIf { current() }
        }, close = {
            input.stop(bytes)
            if (observing && !metadataInputs.isReleased) {
                try { player.clearVideoFrameMetadataListener(listener) } catch (_: RuntimeException) { }
            }
        })
    }

    override suspend fun readPlaybackInfo(): List<Pair<String, String>>? {
        if (metadataInputs.isReleased || originalPlaybackOwner?.isActive != true ||
            Looper.myLooper() !== player.applicationLooper) return null
        val (video, audio) = activeInputFormats()
        if (video == null && audio == null) return null
        val voice = audio?.takeIf { matchingAudioTrackId(it) != null }
        val pictureDecoder = metadataInputs.decoderFor(video = true)
        val soundDecoder = metadataInputs.decoderFor(video = false)
        val components = media3DecoderDetails(pictureDecoder?.name?.takeIf { video != null },
            soundDecoder?.name?.takeIf { voice != null })
        val (nowVideo, nowAudio) = activeInputFormats()
        if (originalPlaybackOwner?.isActive != true || nowVideo !== video || nowAudio !== audio ||
            pictureDecoder !== metadataInputs.decoderFor(video = true) ||
            soundDecoder !== metadataInputs.decoderFor(video = false) ||
            (voice != null && matchingAudioTrackId(voice) == null)) return null
        return buildList {
            add("Player" to "Media3")
            (video ?: voice)?.containerMimeType?.let { add("Container" to it) }
            video?.sampleMimeType?.let { add("Video format" to it) }
            video?.colorInfo?.let { color ->
                if (color.lumaBitdepth == color.chromaBitdepth && color.lumaBitdepth > 0)
                    add("Video bit depth" to "${color.lumaBitdepth}-bit")
                when (color.colorSpace) {
                    C.COLOR_SPACE_BT709 -> add("Color primaries" to "BT.709")
                    C.COLOR_SPACE_BT2020 -> add("Color primaries" to "BT.2020")
                }
            }
            voice?.bitrate?.takeIf { it >= 1000 }?.let { add("Audio bitrate" to "${it / 1000} kbps") }
            addAll(components)
            addAll(playbackStats())
        }
    }

    /// Source frame rate + pixel size for the Match-Frame-Rate display switch, from Media3's decoded
    /// [Format]. Null until the video format is known (pre-first-frame). Read on the main looper, the same
    /// thread this engine reads all its player state from.
    override fun videoFrameProfile(): VideoFrameProfile? {
        val v = player.videoFormat ?: return null
        if (v.frameRate <= 0f) return null
        return VideoFrameProfile(v.frameRate.toDouble(), v.width.coerceAtLeast(0), v.height.coerceAtLeast(0))
    }

    /** A stored seek image can support HDR, but never an unidentified or protected item. */
    internal fun permitsStoredPreview(load: Long): Boolean {
        if (!canReplay(load)) return false
        val video = player.videoFormat ?: return false
        val item = player.currentMediaItem?.localConfiguration ?: return false
        return video.cryptoType == C.CRYPTO_TYPE_NONE && video.drmInitData == null && item.drmConfiguration == null
    }

    /** Read only an identified, unprotected SDR frame from the current video surface. */
    override suspend fun captureFrameJpeg(maxWidth: Int): ByteArray? {
        val load = state.value.seekLoad
        val revision = state.value.seekRevision
        if (!canReplay(load) || !player.isPlaying) return null
        val playable = lastPlayable ?: return null
        if (playable.privateSession != null || playable.isLive || playable.isTrailer) return null
        val video = player.videoFormat ?: return null
        val item = player.currentMediaItem?.localConfiguration ?: return null
        val size = surfacePreviewSize(video.width, video.height, maxWidth,
            clear = video.cryptoType == C.CRYPTO_TYPE_NONE && video.drmInitData == null && item.drmConfiguration == null,
            sdr = videoInputRange(video) == PlaybackDynamicRange.SDR &&
                video.colorInfo?.colorSpace != C.COLOR_SPACE_BT2020 && video.colorInfo?.hdrStaticInfo == null,
            dolbyVision = playable.isDolbyVision || dolbyVisionCodec(video.codecs) != null ||
                state.value.metadata.dolbyVision != null,
        ) ?: return null
        val surface = playerView?.videoSurfaceView as? SurfaceView ?: return null
        return surface.copyVideoPreview(size, mainHandler) {
            canReplay(load) && lastPlayable === playable && state.value.seekRevision == revision &&
                playerView?.videoSurfaceView === surface && player.isPlaying && player.videoFormat == video &&
                player.currentMediaItem?.localConfiguration?.tag === item.tag && state.value.metadata.dolbyVision == null
        }
    }

    override fun onEnterBackground() {
        gain.invalidate()
        // Keep audio going when "keep playing in the background" is on (Apple's default); the detached
        // surface stops video output on its own, so nothing extra is needed for that. Off = pause as before.
        if (!KeepPlayingBackgroundSetting.isEnabled(appContext)) player.pause()
    }
    override fun onEnterForeground() { /* resume is the chrome's choice; keep paused-on-return conservative */ }

    override fun release() {
        pictureShade.clear()
        sceneSound.release()
        sceneMask = null
        compatibleVideo?.close()
        compatibleVideo = null
        gain.detach()
        retireOwnedSubtitle()
        embeddedReference?.retire(); embeddedReference = null; embeddedReferenceLoad = null
        alignmentScope.cancel()
        timingGate.reset()
        subtitleReleased = true
        subtitleSelections.retire()
        pendingSidecar = null
        sidecarIdentities.reset()
        routedAudio.clear()
        metadataInputs.release()
        _state.value = _state.value.copy(metadata = PlaybackMetadata(), startupEvidence = PlaybackStartupEvidence.UNAVAILABLE,
            sessionAudioPreset = SessionAudioPresetState())
        mainHandler.removeCallbacks(ticker)
        player.removeListener(listener)
        player.removeAnalyticsListener(metadataListener)
        player.release()
    }

    @Composable
    override fun VideoSurface(modifier: Modifier, emberArgb: Int, scaleMode: VideoScaleMode) {
        AndroidView(
            modifier = modifier,
            factory = { ctx ->
                FrameLayout(ctx).apply {
                val nativeView = PlayerView(ctx).apply {
                    // PlayerView defaults to SURFACE_TYPE_SURFACE_VIEW when built in code (no TextureView
                    // attr): SurfaceView is required for HDR/DV passthrough and avoids TextureView's extra
                    // GPU copy. We hide the built-in controller because VortX draws its own chrome.
                    this.player = this@ExoPlayerEngine.player
                    useController = false
                    // The VortX chrome now draws the ONE buffering/connecting spinner for both engines
                    // (gated on PlayerState.isBuffering, which this engine publishes from
                    // STATE_BUFFERING). PlayerView's built-in indicator would double it up, so it is
                    // off; nothing is lost -- the chrome's spinner also covers the initial open, which
                    // SHOW_BUFFERING_WHEN_PLAYING did not.
                    setShowBuffering(PlayerView.SHOW_BUFFERING_NEVER)
                    resizeMode = scaleMode.toResizeMode()
                    setKeepContentOnPlayerReset(true)
                    // Hold the screen awake while the surface is attached (keep-screen-on during playback).
                    keepScreenOn = true
                    this@ExoPlayerEngine.playerView = this
                    this@ExoPlayerEngine.setPictureZoom(pictureZoom)
                    // Apply the persisted subtitle appearance now the SubtitleView exists.
                    this@ExoPlayerEngine.applySubtitleStyle()
                }
                addView(nativeView, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))
                val captions = SubtitleView(ctx).apply { visibility = View.GONE }
                ownedSubtitleView = captions
                nativeView.subtitleView?.addOnLayoutChangeListener(captionLayout)
                captions.addOnLayoutChangeListener(captionLayout)
                addView(captions, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))
                this@ExoPlayerEngine.applySubtitleStyle()
                val owned = ownedSubtitle
                if (owned != null && ownsSubtitle(owned)) {
                    nativeView.subtitleView?.visibility = View.INVISIBLE
                    captions.visibility = View.VISIBLE
                    ownedSubtitleClock.reset()
                    mainHandler.removeCallbacks(ownedSubtitleTicker)
                    ownedSubtitleTicker.run()
                } else if (sceneMask != null) showSceneCues(player.currentCues.cues)
                }
            },
            update = { _ ->
                playerView?.applyEmberScrubber(emberArgb)
                if (playerView?.resizeMode != scaleMode.toResizeMode()) {
                    playerView?.resizeMode = scaleMode.toResizeMode()
                    placeCaptions()
                }
            },
            onRelease = { host ->
                val native = (0 until host.childCount).map { host.getChildAt(it) }.filterIsInstance<PlayerView>().singleOrNull()
                native?.subtitleView?.removeOnLayoutChangeListener(captionLayout)
                native?.player = null
                if (playerView === native) {
                    pictureShade.clear()
                    playerView = null
                }
                val captions = (0 until host.childCount).map { host.getChildAt(it) }.filterIsInstance<SubtitleView>().singleOrNull()
                captions?.removeOnLayoutChangeListener(captionLayout)
                if (ownedSubtitleView === captions) {
                    ownedSubtitleView = null
                    mainHandler.removeCallbacks(ownedSubtitleTicker)
                }
            },
        )
    }

    private fun VideoScaleMode.toResizeMode(): Int = when (this) {
        VideoScaleMode.FIT -> AspectRatioFrameLayout.RESIZE_MODE_FIT
        VideoScaleMode.ZOOM -> AspectRatioFrameLayout.RESIZE_MODE_ZOOM
        // Stretch distorts the frame to fill the surface (ignores the source aspect), the Media3 analogue
        // of mpv's keepaspect=no.
        VideoScaleMode.STRETCH -> AspectRatioFrameLayout.RESIZE_MODE_FILL
    }

    private companion object {
        const val TAG = "ExoPlayerEngine"
        const val POSITION_POLL_MS = 1_000L
        const val MIN_SPEED = 0.25f
        const val MAX_SPEED = 4.0f
        // The bandwidth-meter seed now comes from AdaptiveTuning.initialBitrateEstimate (measured link when
        // known, else its own 50 Mbps default), so the constant that used to live here moved there.
    }
}

internal fun noteAdaptiveStreamIfTrusted(
    playable: Playable,
    probe: (String, Map<String, String>) -> Unit,
) {
    if (!playable.communityJsTransport && playable.playbackLease !is NextVideoPlayback) probe(playable.url, playable.headers)
}

internal fun selectMedia3DataSourceFactory(
    communityJsTransport: Boolean,
    restricted: () -> DataSource.Factory,
    trusted: () -> DataSource.Factory,
): DataSource.Factory = if (communityJsTransport) restricted() else trusted()

/** Only a fresh load can clear an error. Delayed callbacks must never turn one into an episode end. */
internal fun PlayerState.withPlaybackStatus(buffering: Boolean, ended: Boolean): PlayerState =
    if (hasError) this else copy(isBuffering = buffering && !ended, hasEnded = ended)

/** Apply an unrecoverable Media3 failure. A failed item is neither buffering nor successfully ended. */
internal fun PlayerState.withPlaybackError(): PlayerState = copy(
    isBuffering = false,
    hasEnded = false,
    hasError = true,
    metadata = PlaybackMetadata(),
)

internal fun PlayerState.withServerInterruption(): PlayerState = withPlaybackError().copy(
    isPaused = true,
    bufferedPositionMs = 0L,
    startupEvidence = PlaybackStartupEvidence.UNAVAILABLE,
)

internal data class ExoMuteState(
    val muted: Boolean = false,
    val restoreVolume: Float = 1f,
)

internal data class ExoMuteTransition(
    val state: ExoMuteState,
    val outputVolume: Float,
)

/** Idempotent mute transition. Repeating the current request cannot overwrite the restore volume. */
internal fun ExoMuteState.transitionTo(requestedMuted: Boolean, currentVolume: Float): ExoMuteTransition {
    if (requestedMuted == muted) {
        return ExoMuteTransition(this, if (muted) 0f else currentVolume.coerceIn(0f, 1f))
    }
    return if (requestedMuted) {
        val saved = currentVolume.coerceIn(0f, 1f)
        ExoMuteTransition(ExoMuteState(muted = true, restoreVolume = saved), outputVolume = 0f)
    } else {
        ExoMuteTransition(ExoMuteState(muted = false, restoreVolume = restoreVolume), restoreVolume)
    }
}

/** Change the desired level without accidentally unmuting the player. */
internal fun ExoMuteState.withRequestedVolume(requestedVolume: Float): ExoMuteTransition {
    val volume = requestedVolume.coerceIn(0f, 1f)
    return if (muted) {
        ExoMuteTransition(copy(restoreVolume = volume), outputVolume = 0f)
    } else {
        ExoMuteTransition(this, outputVolume = volume)
    }
}

/** Resume admission shared by every Exo media-source route. */
/**
 * The final media URL Media3 opens for [playable] (the binge final transport), or null to open the add-on link.
 * Only a headerless link with no bound agent, no separate audio leg and no community transport adopts it, and only
 * when the build has the identity the capturing probe sent ([identity]); the open then carries exactly that agent.
 */
internal fun media3TransportTarget(playable: Playable, identity: String?): String? =
    playable.transportUrl?.takeIf {
        it.isNotBlank() && !identity.isNullOrBlank() && NextVideoPlayback.permitsTransport(playable) &&
            playable.headers.isEmpty() && playable.userAgent == null &&
            playable.audioUrl == null && !playable.communityJsTransport && !playable.isTrailer
    }

internal fun admittedResumePosition(startPositionMs: Long): Long? =
    startPositionMs.takeIf { it > EXO_RESUME_FLOOR_MS }

/**
 * Immutable, log-safe request-header routing for one Media3 load. This is deliberately not a data class:
 * credentials must not participate in generated equality/hash keys or appear in generated `toString` text.
 */
internal class Media3RequestHeaderPlan(
    videoHeaders: Map<String, String>,
    subtitleHeaders: List<Map<String, String>>,
) {
    private val video = videoHeaders.toMap()
    private val subtitles = subtitleHeaders.map { it.toMap() }

    fun videoHeaders(): Map<String, String> = video.toMap()

    fun subtitleHeaders(index: Int): Map<String, String> =
        subtitles.getOrNull(index)?.toMap().orEmpty()

    override fun toString(): String =
        "Media3RequestHeaderPlan(videoHeaderCount=${video.size}, subtitleHeaderCounts=${subtitles.map { it.size }})"
}

internal fun media3RequestHeaderPlan(
    playable: Playable,
    subtitles: List<com.vortx.android.model.ExternalSubtitle>,
): Media3RequestHeaderPlan = Media3RequestHeaderPlan(
    videoHeaders = playable.headers,
    subtitleHeaders = subtitles.map { it.headers },
)

/** A new play always starts a new generation. Only explicit same-video remounts retain the TV hold. */
internal fun media3DisplayGeneration(
    previousGeneration: Long,
    revision: Long,
    previous: Playable?,
    next: Playable,
    remountPositionMs: Long?,
    retryOrigin: Playable? = null,
): Long {
    if (previous == null || previous.mountIdentity !== next.mountIdentity ||
        previous.playbackLease !== next.playbackLease) return revision
    if (retryOrigin != null) {
        // This reference comes only from the current item's consumed, pre-presentation fallback.
        return if (retryOrigin === previous && !previous.transportUrl.isNullOrBlank() &&
            previous.copy(transportUrl = null) == next) previousGeneration else revision
    }
    if (remountPositionMs == null) return revision
    if (previous === next) return previousGeneration
    return if (previous.copy(externalSubtitles = next.externalSubtitles,
            externalSubtitleTracks = next.externalSubtitleTracks) == next) previousGeneration else revision
}

internal fun normalizedExternalSubtitles(playable: Playable): List<com.vortx.android.model.ExternalSubtitle> =
    playable.externalSubtitleTracks.ifEmpty {
        playable.externalSubtitles.map { com.vortx.android.model.ExternalSubtitle(url = it) }
    }

/** Preserve typed credentials and legacy sidecars; appending only the ignored legacy field loses tracks. */
internal fun withAdditionalExternalSubtitle(playable: Playable, url: String): Playable =
    playable.copy(externalSubtitles = emptyList(),
        externalSubtitleTracks = normalizedExternalSubtitles(playable) + com.vortx.android.model.ExternalSubtitle(url = url))

internal data class ExternalSubtitleMimeDecision(
    val mimeType: String? = null,
    val rejectionReason: String? = null,
)

/**
 * Resolve a subtitle MIME without network I/O. Path extensions work with signed URLs; extensionless URLs
 * must carry explicit `format`, `mime`, `type`, `filename`, `file`, or `name` metadata. Truly opaque URLs
 * are rejected rather than guessed, because feeding the wrong parser is not safe detection.
 */
internal fun externalSubtitleMimeDecision(url: String): ExternalSubtitleMimeDecision {
    val dataMime = if (url.startsWith("data:", ignoreCase = true)) {
        url.substringAfter("data:").substringBefore(';').substringBefore(',')
    } else {
        null
    }
    mimeFromSubtitleDeclaration(dataMime)?.let { return ExternalSubtitleMimeDecision(mimeType = it) }

    val path = decodeUrlComponent(url.substringBefore('#').substringBefore('?'))
    mimeFromSubtitleDeclaration(path)?.let { return ExternalSubtitleMimeDecision(mimeType = it) }

    val declaredKeys = setOf("format", "mime", "type", "filename", "file", "name", "response-content-disposition")
    val query = url.substringAfter('?', missingDelimiterValue = "").substringBefore('#')
    query.split('&').forEach { field ->
        val key = decodeUrlComponent(field.substringBefore('=')).lowercase()
        if (key !in declaredKeys) return@forEach
        val value = decodeUrlComponent(field.substringAfter('=', missingDelimiterValue = ""))
        mimeFromSubtitleDeclaration(value)?.let { return ExternalSubtitleMimeDecision(mimeType = it) }
    }

    return ExternalSubtitleMimeDecision(
        rejectionReason = "no supported subtitle format was declared",
    )
}

private fun decodeUrlComponent(value: String): String =
    runCatching { java.net.URLDecoder.decode(value, Charsets.UTF_8.name()) }.getOrDefault(value)

private fun mimeFromSubtitleDeclaration(value: String?): String? {
    val declaration = value?.trim()?.lowercase().orEmpty()
    if (declaration.isEmpty()) return null
    return when {
        declaration in setOf("srt", "subrip", MimeTypes.APPLICATION_SUBRIP) -> MimeTypes.APPLICATION_SUBRIP
        declaration in setOf("vtt", "webvtt", MimeTypes.TEXT_VTT) -> MimeTypes.TEXT_VTT
        declaration in setOf("ssa", "ass", MimeTypes.TEXT_SSA) -> MimeTypes.TEXT_SSA
        declaration in setOf("ttml", "dfxp", MimeTypes.APPLICATION_TTML) -> MimeTypes.APPLICATION_TTML
        SUBTITLE_EXTENSION_REGEX.containsMatchIn(declaration) -> when (
            SUBTITLE_EXTENSION_REGEX.find(declaration)?.groupValues?.get(1)
        ) {
            "srt" -> MimeTypes.APPLICATION_SUBRIP
            "vtt" -> MimeTypes.TEXT_VTT
            "ssa", "ass" -> MimeTypes.TEXT_SSA
            "ttml", "dfxp" -> MimeTypes.APPLICATION_TTML
            else -> null
        }
        else -> null
    }
}

private const val EXO_RESUME_FLOOR_MS = 5_000L
private val SUBTITLE_EXTENSION_REGEX = Regex("\\.(srt|vtt|ssa|ass|ttml|dfxp)(?:$|[\\s;\\\"'])")

/// Tint the Media3 controller's scrubber to the ember accent, if the built-in controller is present.
/// Harmless when `useController = false` (the view is absent), so callers can always apply it.
@UnstableApi
private fun PlayerView.applyEmberScrubber(argb: Int) {
    val bar = findViewById<View>(androidx.media3.ui.R.id.exo_progress)
    if (bar is androidx.media3.ui.DefaultTimeBar) {
        bar.setPlayedColor(argb)
        bar.setScrubberColor(argb)
    }
}

/** Media3 keeps its language list across loads. Undo only a preference we still own. */
internal class Media3EpisodeAudio {
    private var original: List<String>? = null
    private var applied: List<String>? = null

    fun onLoad(current: List<String>, language: String?): List<String>? {
        if (current != applied) original = null
        val fallback = original ?: current
        applied = language?.let { listOf(it) }
        original = fallback.takeIf { applied != null }
        return (applied ?: fallback).takeUnless { it == current }
    }
}
