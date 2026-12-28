package com.vortx.android.player

import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import com.vortx.android.player.subtitles.SubtitleMountBase
import com.vortx.android.player.subtitles.SubtitleTimingState
import com.vortx.android.player.subtitles.TimedCue
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow

/** A checked in-player choice. Its opaque scope cannot be reused on a new output or title. */
@ConsistentCopyVisibility
data class PlaybackOverride internal constructor(val enabled: Boolean, internal val scope: Any)

/// The engine-agnostic seam the Compose chrome drives. Both players (libmpv and ExoPlayer) implement
/// this, so [PlayerChrome] and [PlayerScreen] talk to ONE interface and never branch on which engine is
/// live. It mirrors the Apple player's split: the SwiftUI chrome renders [PlayerState] and calls
/// transport methods, while the concrete engine owns the surface + decode.
///
/// Contract:
///   - [state] is a hot [StateFlow] the chrome collects (position/duration/paused/tracks/ended). The
///     engine republishes it from its own property observers on its own thread; the chrome never reads
///     the engine directly.
///   - [VideoSurface] is the engine's render surface, hosted via Compose `AndroidView`. mpv attaches an
///     Android `Surface` from a `SurfaceView`; ExoPlayer hosts a Media3 `PlayerView` (SurfaceView mode).
///   - transport methods are idempotent and safe to call before the first frame; the engine buffers or
///     no-ops until it is ready.
///
/// Fail-soft: [MpvEngineFactory] can return null (mpv init/attach failure, or the `play` flavor that
/// ships no libmpv), and [PlayerEngineRouter] then hands the stream to the ExoPlayer engine so playback
/// degrades to Media3 instead of a black crash.
interface PlayerEngine {

    /// The transport + track state the chrome renders. Cold-start value is [PlayerState] defaults
    /// (position 0, duration 0, paused false, no tracks) until the engine loads the file.
    val state: StateFlow<PlayerState>

    /** Bind ONCE before any load. A retired original owner requires a NEW engine, never rebinding. */
    fun bindPlaybackOwner(original: PlaybackOwnerToken): Boolean = false

    /** Whether [load] would open [playable]'s prepared final URL. Only libmpv does; Media3 opens the add-on link. */
    fun opensFinalTransport(playable: com.vortx.android.model.Playable): Boolean = false

    /**
     * The next episode's prefetch handoff ([BingePrefetchConfig]): whether this engine can open the prepared next
     * episode ahead of the advance. Off for an engine that cannot; the player screen's arm gate reads it.
     */
    val supportsNextEpisodePrefetch: Boolean get() = false

    /** Opens [next] ahead of the advance, once per playing file. The caller already applied the arm gate. */
    fun armNextEpisodePrefetch(next: com.vortx.android.model.Playable): Boolean = false

    /** A non-advance end of the arm (sleep at the end, exit, error, an advance to anything else). */
    fun disarmNextEpisodePrefetch(reason: String) {}

    /**
     * True when this engine armed or started exactly [next]'s open, so the accepted advance keeps this engine and
     * loads [next] here, adopting the open, instead of building a new engine with a cold open.
     */
    fun adoptsNextEpisodePrefetch(next: com.vortx.android.model.Playable): Boolean = false

    /** True only when this engine can shift subtitle presentation time while playback is live. */
    val subtitleDelayAvailable: Boolean get() = false

    /** True when an external subtitle this engine mounts can be shifted once it is on screen. */
    val externalSubtitleDelayAvailable: Boolean get() = subtitleDelayAvailable

    /**
     * True when a subtitle track of the video itself can be shifted. Read before a pick is selected, so it must
     * not depend on what the subtitle before it left on screen.
     */
    val embeddedSubtitleDelayAvailable: Boolean get() = subtitleDelayAvailable

    /**
     * True only when this engine can run the automatic timing attempt against the video's own subtitle track
     * (design S1). An engine that cannot leaves subtitles as delivered and the status line says so.
     */
    val canCheckSubtitleTiming: Boolean get() = false

    /** True only when this engine can shift audio presentation time while playback is live. */
    val audioDelayAvailable: Boolean get() = false

    /** Currently configured output only. Ignore earlier device events and do not infer a receiver format. */
    suspend fun readAudioOutput(routeChangedAtMs: Long, mediaDeviceId: Int?): AudioOutputReading? = null

    /** True only when this engine can force a live audio output policy. */
    val audioOutputModeAvailable: Boolean get() = false

    /**
     * True only when this engine tone-maps HDR/DV in software and so can honour the HDR tone-map control
     * (libmpv via libplacebo). The ExoPlayer / Dolby Vision engine passes HDR through in hardware and lets
     * the panel present it, so it stays false and the chrome hides the control. Mirrors the Apple player's
     * mpv-only HDR tone-map setting.
     */
    val hdrToneMapAvailable: Boolean get() = false

    /**
     * True only when this engine can render a SECOND subtitle track at the same time as the primary
     * (libmpv `secondary-sid`). ExoPlayer has no secondary-subtitle overlay, so it stays false and the
     * chrome hides the control. Mirrors the Apple player's mpv-only dual-subtitle path.
     */
    val secondarySubtitleAvailable: Boolean get() = false

    /**
     * True only when this engine exposes a hardware/software decode switch (libmpv `hwdec`). ExoPlayer
     * chooses its own decoder and offers no runtime force, so it stays false and the chrome hides the
     * Decoder rows. Mirrors Apple `PlayerEngine.setHardwareDecoding` being an mpv-only control.
     */
    val hardwareDecodingAvailable: Boolean get() = false

    /**
     * The engine-native id of the PRIMARY subtitle track, or -1 for none / unsupported. When a secondary
     * subtitle is active, libmpv flags BOTH the primary and secondary tracks `selected`, so the chrome
     * keys the primary checkmark off this explicit id instead of the per-track flag. Mirrors Apple
     * `MPVMetalViewController.primarySubtitleID`.
     */
    val primarySubtitleId: Int get() = -1

    /** The engine-native id of the SECONDARY subtitle track, or -1 for none / unsupported. */
    val secondarySubtitleId: Int get() = -1

    /** A primary subtitle presentation that is not represented by the ordinary track inventory. */
    val hasUnlistedPrimarySubtitle: Boolean get() = false

    /// Begin (or replace) playback of [playable]. Applies per-stream headers and mounts external
    /// subtitles. Safe to call once per engine instance for the player's lifetime.
    fun load(playable: com.vortx.android.model.Playable)

    /// Toggle / set transport. [seekTo] takes an absolute position in milliseconds.
    fun play()
    fun pause()
    fun togglePause()
    fun seekTo(positionMs: Long)

    /** Replay stays on a seekable, loaded video. Unsupported engines never advertise frame stepping. */
    fun canReplay(load: Long): Boolean = false
    fun canStepFrame(backward: Boolean): Boolean = false
    fun stepFrame(backward: Boolean): Boolean = false

    /** Only already loaded tracks. The temporary presentation must yield before a choice or replacement. */
    val hasTemporarySubtitle: Boolean get() = false
    fun replaySubtitleTracks(): List<PlayerTrack> = emptyList()
    fun showReplaySubtitle(track: PlayerTrack, request: PlayerSubtitleSelection): ReplayCaption? = null

    /// Base a repeated press on the requested position until the engine confirms the landing.
    /// Concrete engines use the native clock for the first press, since the snapshot can be a poll behind.
    fun seekBy(deltaMs: Long) {
        val s = state.value
        seekTo(s.followUpSeekMs(deltaMs) ?: boundedSeekBy(s.positionMs, deltaMs, s.durationMs))
    }

    /// Set the playback speed multiplier (1.0 = normal). Both engines support this natively (ExoPlayer's
    /// `setPlaybackSpeed`, mpv's `speed` property); the chrome offers a small set of presets.
    fun setPlaybackSpeed(speed: Float)
    /** Temporary magnification of the video plane, independent of the saved aspect ratio. */
    fun setPictureZoom(scale: Float) {}

    /// Select a track by its engine-native id (from [PlayerState.audioTracks] / [subtitleTracks]).
    /// `null` disables the track (subtitles off). No-op for an unknown id.
    fun selectAudioTrack(id: Int)
    fun selectSubtitleTrack(id: Int?)

    /// Capture a manual decision BEFORE asynchronous subtitle IO; do not adopt a newer source or
    /// choice at completion. Unsupported engines fail closed. The concrete final mount rechecks it.
    fun beginSubtitleSelection(): PlayerSubtitleSelection? = null
    fun captureSubtitleSelection(): PlayerSubtitleSelection? = null
    fun isSubtitleSelectionCurrent(request: PlayerSubtitleSelection): Boolean = false
    /** Background preparation witness only; final commands still require the concrete engine gate. */
    fun isSubtitlePreparationCurrent(request: PlayerSubtitleSelection): Boolean = false
    fun selectSubtitleTrack(id: Int?, request: PlayerSubtitleSelection): Boolean = false

    /**
     * Applies a load-time subtitle decision. libmpv holds [track] selected and switches only its visibility, so a
     * later On never reselects a demuxer stream; other engines select [track] when [visible], else Off.
     */
    fun applySubtitleDecision(track: Int?, visible: Boolean, request: PlayerSubtitleSelection): Boolean =
        selectSubtitleTrack(track?.takeIf { visible && it >= 0 }, request)
    fun addExternalSubtitle(url: String, request: PlayerSubtitleSelection): Boolean = false

    /**
     * Mount the requested file first; unsupported/unmatched alignment keeps that ordinary selection. [subtitleKey]
     * is the timing key of the file (SubtitleTimingMemory); without one, players derive it from the address.
     */
    suspend fun selectExternalSubtitleAutomatically(
        url: String,
        language: String,
        request: PlayerSubtitleSelection,
        subtitleKey: String? = null,
    ): PlayerExternalSubtitleSelectionResult = if (addExternalSubtitle(url, request))
        PlayerExternalSubtitleSelectionResult.SELECTED_WITHOUT_ALIGNMENT else PlayerExternalSubtitleSelectionResult.FAILED
    /** Already-fetched installed add-on bytes. Unsupported engines must never refetch the identity URL. */
    suspend fun selectAddonSubtitle(
        source: PlayerAddonSubtitleSource,
        language: String,
        request: PlayerSubtitleSelection,
        subtitleKey: String? = null,
    ): PlayerExternalSubtitleSelectionResult = PlayerExternalSubtitleSelectionResult.FAILED

    fun setSubtitleDelay(seconds: Double, request: PlayerSubtitleSelection): Boolean = false

    /**
     * The receipt a subtitle delay is written with. libmpv begins a manual choice; an engine whose app-drawn
     * subtitle would be retired by a new choice (the Media3 overlay) captures the current one instead.
     */
    fun subtitleDelayReceipt(): PlayerSubtitleSelection? = beginSubtitleSelection()

    /**
     * The cues of the app-drawn subtitle with their text, as delivered, or null when the player draws none
     * itself. Read by the hand timing tools; kept in app memory only.
     */
    val activeSubtitleCues: List<TimedCue>? get() = null

    /** The playhead now, for the hand timing tools; the published state may lag it. Main thread only. */
    val currentPositionMs: Long get() = state.value.positionMs

    /**
     * Set by the host: reads the subtitle timing state of this playback. A player that can replace what it
     * draws after the mount asks it first, so a late correction never lands on a subtitle timed by hand.
     */
    var subtitleTimingStateReader: (() -> SubtitleTimingState)?
        get() = null
        set(_) {}

    /**
     * Subtitle timing (design 5.5): [PlayerSubtitleTimingEvent.Mounted] when a picked subtitle is drawn as
     * delivered, then at most one [PlayerSubtitleTimingEvent.Verdict] for the same request. Players without
     * automatic timing never emit.
     */
    val subtitleTimingEvents: SharedFlow<PlayerSubtitleTimingEvent> get() = NO_SUBTITLE_TIMING_EVENTS

    /** The reference read for the current load, or null. Held for the candidate check; never sent anywhere. */
    val retainedSubtitleReference: SubtitleReferenceSnapshot? get() = null

    /** Write the subtitle delay to exactly 0 and report whether the player confirmed it. */
    suspend fun resetSubtitleDelay(): Boolean = false

    /**
     * Mount a prepared timing variant of [subtitleKey] with no automatic attempt, or select it again when this
     * load already holds it. The mount ledger decides; a full ledger mounts nothing and changes nothing.
     */
    suspend fun mountPreparedSubtitle(
        srt: ByteArray,
        language: String,
        request: PlayerSubtitleSelection,
        subtitleKey: String,
        base: SubtitleMountBase,
    ): PlayerSubtitleMountResult = PlayerSubtitleMountResult.FAILED

    /** Select again a variant this load already mounted. Writes only a track the app itself mounted. */
    fun reselectMountedSubtitle(subtitleKey: String, base: SubtitleMountBase, request: PlayerSubtitleSelection): Boolean = false

    /** The timing key of a subtitle track the app mounted in this load, or null for a track of the file itself. */
    fun mountedSubtitleKey(trackId: Int): String? = null

    /** Only a sidecar provably bound to this load may be considered for receiver handoff. */
    fun castSubtitleKey(trackId: Int): String? = mountedSubtitleKey(trackId)

    /// Mount and select the exact additional external subtitle file. Re-selecting a mounted file
    /// must not depend on inventory growth or its order. Subtitle timing is a separate command.
    fun addExternalSubtitle(url: String)
    fun setSubtitleDelay(seconds: Double)

    /// Select a SECOND subtitle track shown alongside the primary (libmpv `secondary-sid`), for language
    /// study; `null` (or a negative id) turns the second subtitle off. A documented no-op on engines with
    /// no secondary-subtitle overlay (ExoPlayer). Mirrors Apple `setSecondarySubtitleTrack`.
    fun setSecondarySubtitleTrack(id: Int?) {}

    /// Force hardware (`true`) or software (`false`) decode (libmpv `hwdec`). Software is the escape hatch
    /// for green / garbled frames on a device whose hardware codec mishandles a stream; hardware
    /// (`mediacodec`) is the default and the DV/HDR passthrough path. A documented no-op on ExoPlayer,
    /// which chooses its own decoder. Mirrors Apple `setHardwareDecoding`.
    fun setHardwareDecoding(hardware: Boolean) {}

    /// Offset the AUDIO track's timing relative to video (seconds, +/-) to fix a lip-sync drift. mpv's
    /// `audio-delay`. ExoPlayer has no live audio-delay knob, so its implementation is a documented no-op
    /// (the chrome hides the control when the mpv engine is not live). Mirrors Apple `setAudioDelay`.
    fun setAudioDelay(seconds: Double) {}

    /// Apply the persisted [SubtitleStyle] to the live engine (mpv `sub-*` properties / ExoPlayer
    /// `SubtitleView` style). Both concrete engines override; the default is a no-op for any future engine
    /// that renders no subtitles. Mirrors Apple `applySubtitleStyle`.
    fun applySubtitleStyle() {}

    fun captionOverride(): PlaybackOverride? = null
    fun toggleCaptionOverride(shown: PlaybackOverride): Boolean = false
    fun volumeBoost(): PlaybackOverride? = null
    fun toggleVolumeBoost(shown: PlaybackOverride): Boolean = false
    fun invalidateVolumeBoost() {}

    /// Re-read the persisted HDR tone-map policy (`stremiox.hdrToneMapMode`) and apply it to the live engine
    /// (libmpv `target-trc` / `target-prim`). A documented no-op on ExoPlayer, whose HDR/DV passthrough is
    /// hardware. Mirrors Apple applying the tone-map decision on the mpv lane.
    fun applyHdrToneMap() {}

    /// Apply the device's [AudioOutputMode] (auto/stereo/surround/passthrough). The libmpv engine drives
    /// its AO channel/passthrough policy; ExoPlayer's `DefaultAudioSink` self-negotiates and exposes no
    /// runtime force, so its implementation is a documented no-op. Mirrors Apple `setAudioOutputMode`.
    fun setAudioOutputMode(mode: AudioOutputMode) {}

    /** Cleanup/admission receipt only, not proof of AO negotiation. Commit preferences after acceptance. */
    fun trySetAudioOutputMode(mode: AudioOutputMode): Boolean {
        if (!audioOutputModeAvailable) return false
        setAudioOutputMode(mode)
        return true
    }

    /** Recheck the current output while the sound panel is open. */
    fun refreshAudioPresets() {}
    fun setSessionAudioPreset(preset: SessionAudioPreset): Boolean = false

    /// Live audio volume, 0..100, and mute without losing the level. Both engines override (mpv `volume`/
    /// `mute`; ExoPlayer `player.volume` 0..1). Mirrors Apple `setVolume` / `setMuted`.
    fun setVolume(volume0to100: Double) {}
    fun setMuted(muted: Boolean) {}

    /// The container's chapter markers, for a chapter picker. mpv reads `chapter-list`; ExoPlayer has no
    /// generic chapter API, so it returns empty (a documented no-op). Mirrors Apple `chapters`.
    fun chapters(): List<PlayerChapter> = emptyList()

    /// A label -> value list of live playback stats (resolution, codecs, bitrate, hwdec) for a stats
    /// overlay. Both engines override with what their API exposes. Mirrors Apple `playbackStats`.
    fun playbackStats(): List<Pair<String, String>> = emptyList()

    /** Info sheet only. A null result retires a sample that raced a load or track change. */
    suspend fun readPlaybackInfo(): List<Pair<String, String>>? = playbackStats()

    /// The decoded picture size (width to height) for the binge quality check, null until known. The default
    /// reads the "Resolution" stats row; an engine with a cheaper read overrides it.
    fun decodedVideoSize(): Pair<Int, Int>? = BingeQualityAdmission.decodedSize(playbackStats())

    /// Where [decodedVideoSize] may be read. Null reads on the caller's thread (ExoPlayer's formats are
    /// main-looper state); an engine whose reads are thread-safe names a background dispatcher.
    val decodedSizeDispatcher: CoroutineDispatcher? get() = null

    /// The live source's frame rate + pixel size for the Match-Frame-Rate display switch ([AfrController]),
    /// or null when the engine has not decoded enough to know its own rate yet. Both concrete engines
    /// override (mpv `container-fps` + `video-params/w`/`h`; ExoPlayer `videoFormat`); the default null is
    /// safe for any future engine. Read on the caller's thread (AFR polls the main looper, matching the
    /// engines' own state-read thread).
    fun videoFrameProfile(): VideoFrameProfile? = null

    /// Grab the CURRENT video frame as JPEG bytes, downscaled so its width is at most [maxWidth]. This is
    /// the capture primitive the community-trickplay pipeline feeds
    /// ([com.vortx.android.trickplay.TrickplaySession]); it is the Android analogue of Apple's
    /// `PlayerEngine.captureFrameJPEGData(maxWidth:completion:)`, re-shaped as a `suspend` function
    /// because every Android caller is already a coroutine (Apple needs a completion handler only because
    /// its libmpv grab is serviced asynchronously on the Metal VO thread).
    ///
    /// Returns null when this engine cannot read the frame back, which is NOT an error and must stay
    /// fail-soft: the session simply captures nothing and the title stays a fetch-only consumer of the
    /// community pool. The default is null so any future engine is safe by construction.
    ///
    /// PLATFORM REALITY, and why this is not symmetric with Apple. Apple reads pixels back in-process on
    /// BOTH engines (a Metal texture blit off mpv's VO; `AVPlayerItemVideoOutput.copyPixelBuffer` off
    /// AVPlayer). Neither Android engine has an equivalent that survives the DV mandate:
    ///   - [ExoPlayerEngine] renders through a Media3 `PlayerView` in SURFACE_TYPE_SURFACE_VIEW mode. A
    ///     `SurfaceView`'s buffers are owned by the compositor and are NOT readable by the app; the only
    ///     readback route is `TextureView`, which the DV/HDR passthrough path explicitly rules out. So it
    ///     returns null (a documented no-op, like its `setAudioDelay` / `setAudioOutputMode`).
    ///   - The libmpv engine CAN ask mpv to write a screenshot, so it implements this. See
    ///     `MpvPlayer.captureFrameJpeg` for the `hwdec=mediacodec` caveat that governs whether the grab
    ///     actually yields a real frame on a given device.
    suspend fun captureFrameJpeg(maxWidth: Int): ByteArray? = null

    /// Lifecycle. [onEnterBackground] drops video decode (and, per policy, pauses); [onEnterForeground]
    /// resumes. [release] tears the engine down; the instance is unusable afterward.
    fun onEnterBackground()
    fun onEnterForeground()

    /** Runtime memory-pressure seam. Engines without a live cache keep the fail-soft no-op. */
    fun onTrimMemory(level: Int) {}

    fun release()

    /// The engine's video surface, hosted by the caller's `AndroidView`. Implementations own surface
    /// attach/detach against their lifecycle. [emberArgb] lets an engine tint any built-in chrome
    /// (ExoPlayer's scrubber) to the VortX accent; mpv ignores it (VortX draws its own chrome).
    /// [scaleMode] is re-applied on recomposition (ExoPlayer's `resizeMode`, mpv's `panscan`) so the
    /// chrome's aspect/zoom toggle takes effect without rebuilding the surface.
    @Composable
    fun VideoSurface(modifier: Modifier, emberArgb: Int, scaleMode: VideoScaleMode)
}

/// How the video fills the surface: [FIT] letterboxes to preserve the whole frame (default), [ZOOM]
/// crops to fill the screen keeping aspect (fill), [STRETCH] distorts the frame to fill the screen
/// (mpv `keepaspect=no` / ExoPlayer `RESIZE_MODE_FILL`). The chrome's aspect sheet picks between them.
/// Mirrors the Apple player's Aspect Ratio panel (`original` / `fill` / `stretch`).
enum class VideoScaleMode { FIT, ZOOM, STRETCH }

/// A single audio or subtitle track the chrome can offer. `id` is the engine-native selector passed
/// back to [PlayerEngine.selectAudioTrack] / [selectSubtitleTrack]; `title` / `lang` are for display.
data class PlayerTrack(
    val id: Int,
    val title: String,
    val lang: String? = null,
    val selected: Boolean = false,
    /// The container's FORCED disposition (mpv track-list `forced` / ExoPlayer `SELECTION_FLAG_FORCED`).
    /// [TrackSelector] keys the forced-subtitle policy off this flag, not the title text, so real forced
    /// tracks auto-enable even when they carry no "forced" label. Mirrors Apple `MPVTrack.forced`.
    val forced: Boolean = false,
    /// An AUDIO track's channel count (2 = stereo, 6 = 5.1, 8 = 7.1); 0 when unknown or for a
    /// subtitle/video track. [com.vortx.android.player.audio.AudioTrackFidelity] breaks a same-language tie
    /// toward the layout the active output route can render, the fidelity dimension Apple's `MPVTrack`
    /// deliberately omits (`TrackSelector.swift` notes it "carries no channel counts to break ties on").
    /// mpv `demux-channel-count` / ExoPlayer `Format.channelCount`.
    val channels: Int = 0,
    val disposition: TrackDisposition = TrackDisposition(),
    /** A supported audio stream of this input. A sidecar or unknown origin supplies no evidence. */
    val fileAudio: Boolean = false,
)

/** True only for roles explicitly reported by the engine. Selection is a separate, mutable fact. */
data class TrackDisposition(
    val described: Boolean = false,
    val hearingImpaired: Boolean = false,
    val sdh: Boolean = false,
    val commentary: Boolean = false,
    val containerDefault: Boolean = false,
    /** Null leaves room for an explicit track label. A declared dub is never original. */
    val original: Boolean? = null,
)

/// A single chapter marker from the container, for the chrome's chapter picker. `startMs` is the chapter
/// start in milliseconds. Mirrors Apple `MPVChapter`.
data class PlayerChapter(
    val title: String,
    val startMs: Long,
)

/// The immutable transport + track snapshot the chrome renders. The engine copies-on-write and
/// republishes through [PlayerEngine.state]; the chrome never mutates it.
data class PlayerState(
    val positionMs: Long = 0L,
    val durationMs: Long = 0L,
    /// Absolute position (ms) the engine has buffered/loaded ahead of the playhead: ExoPlayer's
    /// `bufferedPosition`, libmpv's `demuxer-cache-time`. Feeds the scrubber's YouTube-style buffered-ahead
    /// band (mirrors Apple `SeekBarTrack.buffered`). 0 = unknown, which draws nothing (fail-soft).
    val bufferedPositionMs: Long = 0L,
    val isPaused: Boolean = false,
    val isBuffering: Boolean = false,
    val hasEnded: Boolean = false,
    /// Set when the live engine reports an unrecoverable playback error (ExoPlayer's `onPlayerError`;
    /// the mpv engine's END_FILE-before-real-playback, its only reachable error signal since the JNI
    /// seam drops the END_FILE reason), so the chrome can offer a return-to-sources fallback instead of
    /// a dead black frame. Mutually exclusive with [hasEnded] by construction: a failed source must
    /// never read as a finished one (the host's next-episode auto-advance keys off [hasEnded]).
    val hasError: Boolean = false,
    /** Same-source engine demotion request. This is not a bad-source verdict. */
    val engineFallbackReason: EngineFallbackReason? = null,
    val audioTracks: List<PlayerTrack> = emptyList(),
    val subtitleTracks: List<PlayerTrack> = emptyList(),
    val metadata: PlaybackMetadata = PlaybackMetadata(),
    val sessionAudioPreset: SessionAudioPresetState = SessionAudioPresetState(),
    /** Load-owned evidence; UNAVAILABLE is fail-open for unsupported/fake engines, never a first frame. */
    val startupEvidence: PlaybackStartupEvidence = PlaybackStartupEvidence.UNAVAILABLE,
    /** A seek can expose the old clock or its requested destination before presenting either. */
    val seekLoad: Long = 0L,
    val seekRevision: Long = 0L,
    val seekPending: Boolean = false,
    /** Absolute request while pending. After settlement only a command-matched Media3 proof retains it. */
    val seekTargetMs: Long? = null,
    /** First clock of the confirmed seek. The collector can wake after the next several ticks. */
    val seekLandingMs: Long? = null,
    val unsupportedAudioTracks: Boolean = false,
    val unsupportedSubtitleTracks: Boolean = false,
)

enum class EngineFallbackReason {
    SURFACE_ATTACH_FAILED,
    AUDIO_OUTPUT_FAILED,
    SUBTITLE_RETIREMENT_UNCONFIRMED,
}

internal fun PlayerState.requestEngineFallback(reason: EngineFallbackReason): PlayerState =
    copy(
        hasEnded = false,
        hasError = false,
        isBuffering = false,
        engineFallbackReason = reason,
    )

internal fun shouldDemoteEngine(reason: EngineFallbackReason?, alreadyDemoted: Boolean): Boolean =
    reason != null && !alreadyDemoted

internal sealed interface EngineFailureResolution<out T> {
    data object None : EngineFailureResolution<Nothing>
    data class CommitTerminal<T>(val terminal: T) : EngineFailureResolution<T>
    data class Demote(val reason: EngineFallbackReason) : EngineFailureResolution<Nothing>
}

/**
 * Engine-owned arbitration for terminal callbacks that overlap a concrete demotion opportunity.
 * There is no elapsed-time assumption: terminal publication waits until every active opportunity has
 * completed, and a fallback completion permanently suppresses the old engine's pending terminal.
 */
internal class EngineFailureCoordinator<T> {
    private var nextOpportunity = 0L
    private val activeOpportunities = mutableSetOf<Long>()
    private var pendingTerminal: T? = null
    private var terminalCommitted = false
    private var fallbackConsumed = false

    @Synchronized
    fun reset() {
        activeOpportunities.clear()
        pendingTerminal = null
        terminalCommitted = false
        fallbackConsumed = false
    }

    @Synchronized
    fun beginOpportunity(): Long {
        nextOpportunity += 1L
        activeOpportunities += nextOpportunity
        return nextOpportunity
    }

    @Synchronized
    fun onTerminal(terminal: T): EngineFailureResolution<T> {
        if (fallbackConsumed || terminalCommitted) return EngineFailureResolution.None
        if (activeOpportunities.isNotEmpty()) {
            pendingTerminal = terminal
            return EngineFailureResolution.None
        }
        terminalCommitted = true
        return EngineFailureResolution.CommitTerminal(terminal)
    }

    @Synchronized
    fun completeOpportunity(
        opportunity: Long,
        fallbackReason: EngineFallbackReason? = null,
    ): EngineFailureResolution<T> {
        if (!activeOpportunities.remove(opportunity)) return EngineFailureResolution.None
        if (fallbackReason != null) {
            pendingTerminal = null
            activeOpportunities.clear()
            if (fallbackConsumed || terminalCommitted) return EngineFailureResolution.None
            fallbackConsumed = true
            return EngineFailureResolution.Demote(fallbackReason)
        }
        if (fallbackConsumed || terminalCommitted || activeOpportunities.isNotEmpty()) {
            return EngineFailureResolution.None
        }
        val terminal = pendingTerminal ?: return EngineFailureResolution.None
        pendingTerminal = null
        terminalCommitted = true
        return EngineFailureResolution.CommitTerminal(terminal)
    }
}

/** Fresh per-item state. No terminal, timing, buffering, or track data may leak across [PlayerEngine.load]. */
internal fun freshPlayerStateForLoad(): PlayerState = PlayerState(isBuffering = true)

/// Builds the libmpv [PlayerEngine], or returns null when mpv is unavailable. This is the FLAVOR SEAM,
/// declared PER FLAVOR (never in `src/main`) so exactly one definition is on the classpath per variant
/// and the two never collide:
///   - `src/full/.../MpvEngineFactory.kt` builds the real `MpvPlayer`, catching any native create /
///     surface-attach failure and returning null so the router falls back to ExoPlayer.
///   - `src/play/.../MpvEngineFactory.kt` always returns null (that flavor ships no libmpv AAR), so the
///     `play` build compiles and always runs on ExoPlayer.
/// Kotlin resolves the flavor-specific copy at compile time, the JVM analogue of Apple's `#if` engine
/// gating. The contract both copies satisfy:
///
///     object MpvEngineFactory { fun create(context: android.content.Context): PlayerEngine? }
///
/// It intentionally does NOT live here: a `src/main` copy plus a flavor copy is a duplicate-class build
/// error (the flavor source set is additive to main, not an override of a same-named declaration).

/** A result describes this exact selection, never a claim about another source/engine or device. */
enum class PlayerExternalSubtitleSelectionResult {
    ALIGNED, SELECTED_WITHOUT_ALIGNMENT, SUPERSEDED, NEEDS_STOP, FAILED,

    /** No room in this load (N_SUB_LIMIT): nothing was mounted and the active subtitle is unchanged. */
    LIMIT;
    val selected: Boolean get() = this == ALIGNED || this == SELECTED_WITHOUT_ALIGNMENT
}
