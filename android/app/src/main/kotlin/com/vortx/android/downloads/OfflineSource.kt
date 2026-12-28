package com.vortx.android.downloads

import com.vortx.android.engine.PublicAddressPolicy
import com.vortx.android.mediaserver.RecordingOriginal
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.Episode
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.ServerOriginalReference
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerState
import com.vortx.android.player.hasPlaybackReceipt
import com.vortx.android.player.warm.SourceWarmer
import com.vortx.android.usenet.RecoveryFiles
import java.io.File
import java.io.IOException
import java.io.InputStream
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.Response

/** A single mounted, direct file. Neither the grant nor the request can be reconstructed from the index. */
internal class OfflineSource private constructor(
    val url: HttpUrl,
    private val target: PlaybackContext,
    private val release: Long?,
    private val resolution: String?,
    val expectedBytes: Long?,
    val durationMs: Long,
) {
    fun plan(id: String, owner: String, bytes: Long) = row(id, owner, bytes, null)

    /** Called only after a clear container has been completely written and synced. */
    fun saved(id: String, owner: String, bytes: Long, staged: File): DownloadRecord? {
        val witness = OfflineFile.witness(staged, bytes) ?: return null
        return row(id, owner, bytes, witness)
    }

    private fun row(id: String, owner: String, bytes: Long, witness: String?): DownloadRecord {
        val edition = ServerDownloads.digest(MARKER, owner, id, target.type, target.contentId, target.videoId,
            bytes.toString(), durationMs.toString(), witness.orEmpty())
        return DownloadRecord(id, target.contentId, target.videoId, target.type, target.title,
            season = target.season, episode = target.episode, qualityText = resolution, episodeReleaseAtMs = release,
            isDolbyVision = false, isAtmos = false, remoteURL = MARKER, localFilename = "$id.mp4",
            serverOriginal = ServerOriginalReference(owner, edition, durationMs, witness), state = DownloadState.COMPLETED,
            bytesTotal = bytes, bytesDone = bytes)
    }

    fun length(response: Response): Long? {
        if (response.code != 200 || response.request.url != url || response.request.method != "GET" ||
            response.priorResponse != null || response.cacheResponse != null ||
            response.headers("Content-Type").singleOrNull()?.substringBefore(';')?.trim()?.lowercase() != "video/mp4" ||
            response.headers("Content-Encoding").any { !it.equals("identity", true) } ||
            listOf("Content-Range", "Transfer-Encoding", "Location", "Set-Cookie", "WWW-Authenticate").any {
                response.headers(it).isNotEmpty()
            }) return null
        val raw = response.headers("Content-Length").singleOrNull() ?: return null
        val length = raw.toLongOrNull() ?: return null
        return length.takeIf { it in 12..RecoveryFiles.MAX_VIDEO && raw == it.toString() &&
            (expectedBytes == null || expectedBytes == it) && response.body.contentLength() == it }
    }

    /** Inspect the sample tables before writing a byte. No segmented, external or encrypted tracks. */
    fun copy(
        input: InputStream, length: Long, current: () -> Boolean, write: (ByteArray, Int, Int) -> Unit,
    ): Boolean {
        if (length !in 12..RecoveryFiles.MAX_VIDEO || !current()) return false
        val buffer = ByteArray(minOf(RecordingOriginal.PREFIX_LIMIT.toLong(), length).toInt())
        return try {
            var offset = 0
            while (offset < buffer.size) {
                if (!current()) return false
                val count = input.read(buffer, offset, minOf(64 * 1024, buffer.size - offset))
                if (count <= 0) return false
                offset += count
            }
            if (!current() || !RecordingOriginal.clear(buffer, length, durationMs) || !current()) return false
            write(buffer, 0, offset)
            var remaining = length - offset
            while (remaining > 0 && current()) {
                val count = input.read(buffer, 0, minOf(remaining, 128L * 1024, buffer.size.toLong()).toInt())
                if (count <= 0 || !current()) return false
                write(buffer, 0, count)
                remaining -= count
            }
            remaining == 0L && current() && input.read() == -1 && current()
        } catch (_: IOException) { false }
        finally { buffer.fill(0) }
    }

    companion object {
        const val MARKER = "vortx-offline:player-v1"
        private val digest = Regex("[a-f0-9]{64}")
        private val titleId = Regex("(?:tt[0-9]{5,12}|tmdb:(?:(?:movie|tv|series):)?[1-9][0-9]{0,11}|kitsu:[1-9][0-9]{0,11})")
        private val dimensions = Regex("[1-9][0-9]{0,4} × [1-9][0-9]{0,4}")
        private val token = Regex("[A-Za-z0-9_\\-]{28,}")
        private val privateSegment = Regex("(?i)(?:^|[._-])(?:auth|token|sig(?:nature)?|secret|key|api[_-]?key|password|passkey|session|bearer|access[_-]?token|oauth)")
        private val path = Regex("[A-Za-z0-9][A-Za-z0-9_.-]{0,119}")
        private val unsafeName = Regex(
            """(?i)[/\\@?#=\p{Cc}\p{Cf}]|\b(?:www\.|[a-z][a-z0-9+.\-]*:\S|""" +
                """(?:blob|urn|file|magnet|data|content|intent|https?|javascript|mailto)\s*:|""" +
                """(?:authorization|cookie|bearer|token|secret|password|api[_-]?key|session[_-]?id|""" +
                """access[_-]?token|refresh[_-]?token|x-plex-token|x-emby-token)[\s:])""",
        )

        fun safeName(title: String) = title.length in 1..180 && title.isNotBlank() &&
            !unsafeName.containsMatchIn(title) && !token.containsMatchIn(title)

        private fun identity(type: String, content: String, video: String, season: Int?, episode: Int?, title: String): Boolean {
            if (!titleId.matches(content) || !safeName(title)) return false
            return when (type) {
                "movie" -> season == null && episode == null && video == content
                "series" -> season != null && season in 0..1000 && episode != null && episode in 1..10000 &&
                    video == "$content:$season:$episode"
                else -> false
            }
        }

        fun duration(row: DownloadRecord, staging: Boolean = false): Long? {
            if (row.remoteURL != MARKER) return null
            val reference = row.serverOriginal ?: return null
            val witness = reference.playerFileWitness
            if (staging != (witness == null) || witness != null && !digest.matches(witness)) return null
            val duration = reference.playerDurationMs?.takeIf { it in 1..86_400_000L } ?: return null
            if (!identity(row.type, row.contentId, row.videoId, row.season, row.episode, row.name) ||
                !digest.matches(reference.owner) || !digest.matches(reference.edition) ||
                row.state != DownloadState.COMPLETED || row.bytesDone != row.bytesTotal ||
                row.bytesTotal !in 12..RecoveryFiles.MAX_VIDEO || row.localFilename != "${row.id}.mp4" ||
                row.isTorrent || row.headers != null || row.transferGeneration != null || row.representationETag != null ||
                row.debridOwnerIdentity != null || row.debridOwnerGeneration != null || row.poster != null ||
                row.sourceName != null || row.qualityText?.let { !dimensions.matches(it) } == true ||
                row.taskIdentifier != null || row.errorText != null || row.retryNote != null) return null
            val edition = ServerDownloads.digest(MARKER, reference.owner, row.id, row.type, row.contentId, row.videoId,
                row.bytesTotal.toString(), duration.toString(), witness.orEmpty())
            return duration.takeIf { edition == reference.edition }
        }

        /** Only a position derived from this file's exact duration and authenticated local history. */
        fun resume(row: DownloadRecord, remaining: Long?): Long {
            val duration = duration(row) ?: return 0
            if (remaining == null || remaining !in 1..duration) return 0
            return playableDownloadResumeMs(duration - remaining, duration)
        }

        fun visible(row: DownloadRecord, owner: String?) =
            owner != null && row.serverOriginal?.owner == owner && duration(row) != null

        fun select(playable: Playable, source: StreamSource, profile: String, frame: PlayerState,
                   episodes: List<Episode>): OfflineSource? {
            val context = playable.playbackContext ?: return null
            if (profile.isBlank() || context.owner.profileId != profile || context.nativeSessionRevision == null ||
                playable.watchPartyVideoId != context.videoId || playable.mountIdentity == null || playable.privateSession != null ||
                playable.downloadedPlaybackAdmission != null || playable.isTrailer || playable.isLive ||
                playable.liveProgramme != null || playable.isTorrent ||
                playable.audioUrl != null || playable.userAgent != null || playable.headers.isNotEmpty() ||
                playable.viaStreamingServer || playable.streamingServerRoute != null || playable.transportUrl != null ||
                playable.communityJsTransport || playable.playbackLease != null || playable.providerRenewal != null ||
                context.provenance.debridOwnerIdentity != null || context.provenance.debridOwnerGeneration != null ||
                context.provenance.torrentFetched || !playable.providerIsCurrent() ||
                !frame.hasPlaybackReceipt() || frame.startupEvidence == PlaybackStartupEvidence.AUDIO_ONLY ||
                frame.durationMs !in 1..86_400_000L) return null
            if (source.url != playable.url || source.nativePlaybackToken.isNullOrBlank() ||
                source.isMediaServer || source.vortxProvider != null || source.requestHeaders.isNotEmpty() ||
                source.communityJsAdmission != null || source.accountConfirmedCacheRevision != null ||
                !SourceWarmer.canStageLocally(source) ||
                source.videoSize?.let { it !in 12..RecoveryFiles.MAX_VIDEO } == true ||
                ServerDownloads.reserved(playable.url, null)) return null
            val url = playable.url.takeIf { it.length <= 1024 }?.toHttpUrlOrNull() ?: return null
            if (url.toString() != playable.url || !url.isHttps || url.port != 443 || url.query != null || url.fragment != null ||
                url.username.isNotEmpty() || url.password.isNotEmpty() || '@' in playable.url || '%' in playable.url ||
                SourceWarmer.mentionsDebrid(playable.url) || '.' !in url.host ||
                url.host.substringAfterLast('.') in setOf("", "local", "localhost", "internal", "lan", "home") ||
                url.host.split('.').any { it.startsWith("0x") || privateSegment.containsMatchIn(it) || token.containsMatchIn(it) } ||
                url.pathSegments.any { !path.matches(it) || privateSegment.containsMatchIn(it) || token.containsMatchIn(it) } ||
                !url.pathSegments.last().endsWith(".mp4", true) ||
                runCatching { PublicAddressPolicy.requireLiteralPublicOrHostname(url.host) }.isFailure) return null
            if (!identity(context.type, context.contentId, context.videoId, context.season, context.episode, context.title)) return null
            val episode = if (context.type == "series") {
                if (!context.hasExplicitSeason || !context.hasExplicitEpisode) return null
                episodes.singleOrNull { it.id == context.videoId }?.takeIf {
                    it.hasExplicitSeason && it.hasExplicitEpisode && it.season == context.season && it.episode == context.episode
                } ?: return null
            } else null
            val resolution = frame.metadata.run { if (width in 1..16384 && height in 1..16384) "$width × $height" else null }
            return OfflineSource(url, context, episode?.automaticReleaseAtMs, resolution, source.videoSize, frame.durationMs)
        }
    }
}
