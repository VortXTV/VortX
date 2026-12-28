package com.vortx.android.downloads

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.PublicAddressPolicy
import com.vortx.android.engine.SourceTitleMatch
import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.nativeDirectPlayable
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.Episode
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import java.io.DataInputStream
import java.io.InputStream
import java.util.UUID
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** A manual replacement gets a new file and worker identity even when only a signed link changed. */
internal object DownloadReplacement {
    private val extensions = setOf("mp4", "mkv", "avi", "mov", "m4v", "webm", "ts", "wmv")
    private val episodeTag = Regex("""(?:s(\d+)e|(\d{1,3})x)(\d+)""")
    private val yearTag = Regex("""(?:19|20)\d{2}""")
    // Only technical labels can follow a complete title and single episode. An unknown suffix
    // may be a sequel number, season pack, episode range or a different cut.
    private val technical = setOf(
        "480p", "576p", "720p", "1080i", "1080p", "2160p", "4k", "uhd", "web", "dl", "webdl",
        "webrip", "bluray", "bdrip", "remux", "h264", "x264", "h265", "x265", "avc", "hevc", "av1",
        "10bit", "hdr", "hdr10", "dv", "dovi", "atmos", "truehd", "aac", "ddp", "eac3", "flac",
    )
    private val provider = Regex("[a-zA-Z0-9.-]{1,96}")
    private val permittedHeaders = setOf("user-agent", "referer", "origin", "accept", "accept-language")
    private fun catalogId(value: String) = value.length in 1..512 && value != "." && value != ".." &&
        value.all { it.isLetterOrDigit() || it in "._-:" }

    fun supports(row: DownloadRecord): Boolean = !ServerDownloads.scoped(row) &&
        row.state == DownloadState.FAILED && row.transferGeneration == null && hasCatalogTarget(row)

    fun hasCatalogTarget(row: DownloadRecord): Boolean {
        if (!catalogId(row.contentId) || !catalogId(row.videoId) || row.name.isBlank()) return false
        return when (row.type) {
            "movie" -> row.contentId == row.videoId && row.season == null && row.episode == null
            "series" -> row.videoId != row.contentId && (row.season ?: -1) >= 0 && (row.episode ?: 0) > 0 &&
                (':' !in row.videoId || row.videoId == "${row.contentId}:${row.season}:${row.episode}")
            else -> false
        }
    }

    /** Require an installed direct source and one recognizable media file. Never infer a pack index. */
    fun fileName(row: DownloadRecord, source: StreamSource): String? {
        if (!supports(row) || source.sourceInstallation == null || source.nativePlaybackToken.isNullOrBlank() ||
            source.isMediaServer || source.vortxProvider != null || source.communityJsTransport ||
            source.isTorrent || source.infoHash != null || source.fileIdx != null || source.fileMustInclude != null ||
            source.nzbUrl != null || source.nzbUrls.isNotEmpty() || source.usenetServers.isNotEmpty() ||
            source.usenetKnownHash != null || source.ytId != null || source.externalUrl != null) return null
        val raw = source.url ?: return null
        if (ServerDownloads.reserved(raw, source.requestHeaders) || raw == row.remoteURL || nativeDirectPlayable(source)?.url != raw ||
            raw != raw.trim() || raw.contains(".m3u8", true)) return null
        val url = raw.toHttpUrlOrNull() ?: return null
        if (url.username.isNotEmpty() || url.password.isNotEmpty() || url.fragment != null ||
            url.host.trimEnd('.').substringAfterLast('.') in setOf("local", "localhost") ||
            runCatching { PublicAddressPolicy.requireLiteralPublicOrHostname(url.host) }.isFailure) return null
        if (source.requestHeaders.any { (name, value) ->
                name.lowercase() !in permittedHeaders || value.any { it.isISOControl() }
            }) return null
        val file = url.pathSegments.lastOrNull() ?: return null
        if (file.length !in 1..240 || file.any { it.isISOControl() || it in "/\\?#" || it.category == CharCategory.FORMAT } ||
            file.substringAfterLast('.', "").lowercase() !in extensions ||
            source.filename?.let { it != file } == true) return null
        return file.takeIf { matchesTitle(file, row.name, row.season, row.episode) }
    }

    fun matchesMetadata(source: StreamSource, detail: MetaDetail, episode: Episode?, year: Int?): Boolean {
        val file = source.url?.toHttpUrlOrNull()?.pathSegments?.lastOrNull() ?: return false
        return matchesTitle(file, detail.name, episode?.season, episode?.episode, year)
    }

    private fun matchesTitle(file: String, name: String, seasonNumber: Int?, episodeNumber: Int?, year: Int? = null): Boolean {
        val title = SourceTitleMatch.normalized(name)
        val stem = SourceTitleMatch.normalized(file.substringBeforeLast('.'))
        if (title.isEmpty() || (stem != title && !stem.startsWith("$title "))) return false
        val suffix = stem.removePrefix(title).trim().split(' ').filter(String::isNotEmpty)
        var index = 0
        if (suffix.firstOrNull()?.matches(yearTag) == true) {
            if (year != null && suffix.first().toIntOrNull() != year) return false
            index++
        }
        if (seasonNumber != null || episodeNumber != null) {
            val tag = episodeTag.matchEntire(suffix.getOrNull(index++) ?: return false) ?: return false
            val season = tag.groupValues[1].ifEmpty { tag.groupValues[2] }.toIntOrNull()
            if (season != seasonNumber || tag.groupValues[3].toIntOrNull() != episodeNumber) return false
        }
        return suffix.drop(index).all { it in technical }
    }

    fun confirmed(row: DownloadRecord, source: StreamSource, playable: Playable, owner: ContinueWatchingOwner): DownloadRecord? {
        val file = fileName(row, source) ?: return null
        val target = playable.playbackContext ?: return null
        if (target.owner.profileId != owner.profileId || target.nativeSessionRevision != owner.revision ||
            SourceTitleMatch.normalized(target.title) != SourceTitleMatch.normalized(row.name) ||
            target.type != row.type || target.contentId != row.contentId || target.videoId != row.videoId ||
            target.season != row.season || target.episode != row.episode ||
            playable.url != source.url || playable.headers != source.requestHeaders || !playable.providerIsCurrent() ||
            playable.isTorrent || playable.viaStreamingServer || playable.streamingServerRoute != null ||
            playable.isLive || playable.isTrailer || playable.audioUrl != null || playable.playbackLease != null ||
            playable.communityJsTransport || playable.providerRenewal != null) return null
        val id = UUID.randomUUID().toString()
        return DownloadRecord(
            id = id, contentId = row.contentId, videoId = row.videoId, type = row.type, name = row.name,
            poster = row.poster, season = row.season, episode = row.episode, addedAt = row.addedAt,
            episodeReleaseAtMs = row.episodeReleaseAtMs,
            sourceName = providerLabel(source), qualityText = StreamRanking.qualityLabel(source),
            isDolbyVision = playable.isDolbyVision, isAtmos = playable.isAtmos,
            headers = playable.headers.toMap().takeIf { it.isNotEmpty() }, remoteURL = playable.url,
            localFilename = id + "." + file.substringAfterLast('.').lowercase(),
        )
    }

    fun providerLabel(source: StreamSource) = source.addon.takeIf(provider::matches)

    fun onlyTarget(rows: List<DownloadRecord>, old: DownloadRecord): Boolean = rows.count {
        it.id == old.id || it.localFilename == old.localFilename ||
            (!ServerDownloads.scoped(it) && (it.videoId == old.videoId ||
                it.type == old.type && it.contentId == old.contentId && it.season == old.season && it.episode == old.episode))
    } == 1

    fun swap(rows: List<DownloadRecord>, old: DownloadRecord, next: DownloadRecord): List<DownloadRecord>? {
        val index = rows.indexOfFirst { it === old }
        if (index < 0 || !supports(old) || ServerDownloads.scoped(next) || ServerDownloads.reserved(next.remoteURL, next.headers) ||
            next.contentId != old.contentId || next.videoId != old.videoId ||
            next.type != old.type || next.season != old.season || next.episode != old.episode ||
            next.addedAt != old.addedAt || next.state != DownloadState.QUEUED || next.transferGeneration != null ||
            next.bytesDone != 0L || next.bytesTotal != 0L || next.representationETag != null ||
            !next.localFilename.startsWith(next.id + ".") || rows.any { it.id == next.id || it.localFilename == next.localFilename } ||
            !onlyTarget(rows, old)) return null
        return rows.toMutableList().also { it[index] = next }
    }

    fun order(ids: List<String>, old: DownloadRecord, next: DownloadRecord): List<String> =
        ids.map { if (it == old.id) next.id else it }

    /** A successful return from finishWrite alone does not prove the rename. After it returns
     * the stream no longer belongs to us. A failed readback keeps the old media and partial. */
    fun persistIndex(
        expected: ByteArray,
        current: () -> Boolean,
        writeAndSync: () -> Unit,
        finish: () -> Unit,
        abort: () -> Unit,
        openRead: () -> InputStream,
        restore: () -> Unit,
    ): Boolean {
        try {
            writeAndSync()
            check(current())
            finish()
        } catch (_: Exception) {
            runCatching { abort() }
            return false
        }
        val verified = runCatching {
            DataInputStream(openRead()).use { input ->
                val observed = ByteArray(expected.size)
                input.readFully(observed)
                input.read() == -1 && observed.contentEquals(expected)
            }
        }.getOrDefault(false)
        if (!verified) runCatching { restore() }
        return verified
    }
}
