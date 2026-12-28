package com.vortx.android.model

import com.vortx.android.downloads.DownloadedSeasonBoundary
import java.util.UUID

/** Non-replayable digests. A transfer always requires a new selection and an in-memory grant. */
data class ServerOriginalReference @JvmOverloads constructor(
    val owner: String, val edition: String,
    /** Only for a direct file verified while playing. Never a server download grant. */
    val playerDurationMs: Long? = null,
    val playerFileWitness: String? = null,
)

/**
 * Offline downloads: the device-local data model. The Android port of Apple
 * `app/SourcesShared/DownloadModels.swift`. A download is a physical file on ONE device plus a row in the
 * local index: it is NEVER account-synced and NEVER written into a `libraryItem` document.
 *
 * The iOS-only HLS `.movpkg` branch (`hlsRelativePath` / `isHLSOffline`) is intentionally omitted (Android
 * has no `AVAssetDownloadTask`). Apple's `playbackMeta` convenience IS ported: [PlaybackContext] carries
 * the same identity (`contentId` / `videoId` / `type` / `season` / `episode` + title/poster) plus the
 * play-time owner binding, and [localPlayable] attaches it to every local session.
 */

/** Lifecycle of one download. Wire strings match Apple's `DownloadState` rawValues. */
enum class DownloadState(val wireValue: String) {
    QUEUED("queued"),
    DOWNLOADING("downloading"),
    PAUSED("paused"),
    COMPLETED("completed"),
    FAILED("failed");

    companion object {
        fun fromWire(raw: String?): DownloadState = entries.firstOrNull { it.wireValue == raw } ?: QUEUED
    }
}

/**
 * One offline download. All playback-relevant ids ([contentId] / [videoId] / [type] / [season] / [episode])
 * are the SAME values the streaming play path uses, so the engine records progress against the right library
 * item and Continue Watching keeps working for a downloaded title exactly as for a streamed one.
 */
data class DownloadRecord(
    /** Stable id; also the on-disk filename stem (`<id>.<ext>`). */
    val id: String = UUID.randomUUID().toString(),

    /** The movie/series id (the libraryItem `_id`). For a movie this equals [videoId]; for an episode it is the series id. */
    val contentId: String,
    /** The movie id, or `imdbId:season:episode` for an episode. */
    val videoId: String,
    /** "movie" | "series" (an episode download carries "series", matching the streaming episode play path). */
    val type: String,

    val name: String,
    val poster: String? = null,
    val season: Int? = null,
    val episode: Int? = null,

    /** The add-on / source label this download came from (`stream.name`), for display. */
    val sourceName: String? = null,
    /** Quality signature shown on the row + re-recorded on play, so a CW resume keeps quality continuity. */
    val qualityText: String? = null,
    /**
     * Preserve the streamed source's routing decision when the completed file is opened offline.
     * Null is reserved for legacy index rows that predate capability persistence and therefore need
     * a one-time probe of the completed file before playback.
     */
    val isDolbyVision: Boolean? = null,
    /**
     * Preserve the streamed source's passthrough routing decision when the completed file is opened offline.
     * Null means unknown, not false. Successful local probing replaces it with an evidence-backed value.
     */
    val isAtmos: Boolean? = null,

    /**
     * True when this was a torrent-to-disk download. A *finished* download always plays from the LOCAL file;
     * this flag only records HOW it was fetched.
     */
    val isTorrent: Boolean = false,

    /** `behaviorHints.proxyHeaders.request` the source declared, applied to the download request (some CDNs 403 without them). */
    val headers: Map<String, String>? = null,

    /** An unfinished request or a non-network source marker. Playback uses the local file. */
    val remoteURL: String,

    /**
     * Owner of a native-debrid capability URL. Both fields are null for direct/local and legacy records.
     * Identity is the opaque account/local scope, never an API key or token.
     */
    val debridOwnerIdentity: String? = null,
    val debridOwnerGeneration: Long? = null,

    /** On-disk filename (`<id>.<ext>`), relative to the Downloads directory. The absolute path is rebuilt on demand. */
    val localFilename: String,

    val bytesTotal: Long = 0,
    val bytesDone: Long = 0,
    val state: DownloadState = DownloadState.QUEUED,
    /**
     * Opaque ownership token for the currently scheduled transfer. Every worker callback must present this exact
     * value; pause and terminal transitions clear it so delayed work from an older generation becomes inert.
     */
    val transferGeneration: String? = null,
    /**
     * Strong HTTP ETag for the bytes in the partial file. A Range continuation is allowed only when the response
     * presents this exact validator; absent or weak validators force a zero-byte restart.
     */
    val representationETag: String? = null,
    /** Creation time, epoch millis (device-local; never cross-platform-synced). */
    val addedAt: Long = System.currentTimeMillis(),
    /** Human-readable failure reason when [state] == [DownloadState.FAILED]; null otherwise. */
    val errorText: String? = null,
    /** Honest note that this record is a batch auto-retry (an earlier source failed and the next-best was swapped in). */
    val retryNote: String? = null,
    /** The live transfer task id filling this record, persisted so a relaunch can re-wire pause/cancel. A RECONNECT HINT only. */
    val taskIdentifier: Int? = null,
    /** Confirmed I/O retries charged to this generation, independent of WorkManager admission waits. */
    val transferRetryCount: Int = 0,
    /** An optional exact canonical season boundary retained only in the local download index. */
    val seasonBoundary: DownloadedSeasonBoundary? = null,
    val serverOriginal: ServerOriginalReference? = null,
    /** Device-local evidence for a stopped peer partial. Never a source or a background grant. */
    val peerCheckpoint: String? = null,
    /** Optional UTC release time for unattended playback. Older index rows omit it. */
    val episodeReleaseAtMs: Long? = null,
    /** Device-only planning evidence. These digests cannot identify a source URL or grant a transfer. */
    val tripViewer: String? = null,
    val tripRelease: String? = null,
    /** Exact selected single-file original only, in milliseconds. */
    val tripRuntimeMs: Long? = null,
) {
    /** Display title, episode-aware (matches the streaming episode title format). */
    val displayTitle: String
        get() = if (type == "series" && season != null && episode != null) "$name  ·  S${season}E$episode" else name

    /** 0..1 download progress; 0 until a total is known (a torrent's total is unknown up front). */
    val fractionComplete: Double
        get() = if (bytesTotal > 0) (bytesDone.toDouble() / bytesTotal.toDouble()).coerceIn(0.0, 1.0) else 0.0

    /**
     * Rebuild the local playback identity (the Android port of Apple `record.playbackMeta`): an
     * immutable [PlaybackContext] binding who is watching ([owner], captured at play time -- the
     * download index itself is device-local, never per-profile) with the SAME content/video/type/
     * season/episode/title/poster values the streaming play path resolves against, plus a provenance
     * snapshot. Every progress / watched / scrobble / auto-next decision for this session must derive
     * from this context, never from resident engine or detail-surface state (audit AND-DL-01).
     */
    fun playbackContext(owner: PlaybackContext.Owner): PlaybackContext = PlaybackContext(
        owner = owner,
        contentId = contentId,
        videoId = videoId,
        type = type,
        season = season,
        episode = episode,
        title = name,
        poster = poster,
        provenance = PlaybackContext.Provenance(
            sourceName = sourceName,
            qualityText = qualityText,
            torrentFetched = isTorrent,
            debridOwnerIdentity = debridOwnerIdentity,
            debridOwnerGeneration = debridOwnerGeneration,
        ),
    )

    /**
     * Rebuild the local playback handle without losing known source capabilities. Unknown legacy
     * capabilities fail closed to false here; [com.vortx.android.downloads.DownloadedMediaCapabilityResolver]
     * probes them before this function is called and leaves them unknown when probing fails.
     *
     * The returned playable carries the immutable [PlaybackContext] for [owner] AND the derived
     * [Playable.mediaRef], so every downstream identity consumer (scrobble, add-on subtitles, skip
     * segments, trickplay keys, auto-skip memory) binds to THIS title before playback starts instead
     * of falling back to whatever the resident engine surface held.
     */
    fun localPlayable(localURL: String, owner: PlaybackContext.Owner): Playable {
        val context = playbackContext(owner)
        return Playable(
            url = localURL,
            title = displayTitle,
            viaStreamingServer = false,
            isTorrent = false,
            isDolbyVision = isDolbyVision == true,
            isAtmos = isAtmos == true,
            // The downloaded item's own art on the system media session / lockscreen card.
            posterUrl = poster,
            mediaRef = context.toMediaRef(),
            playbackContext = context,
        )
    }
}
