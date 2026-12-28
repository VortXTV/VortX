package com.vortx.android.engine

import com.vortx.android.debrid.DebridFileSelection
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.debrid.ProviderRenewal
import com.vortx.android.model.Episode
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.UsenetReleaseMemory
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** Keep opaque providers usable. Reject a contradictory or malformed structured ID
 * before an unattended lookup, including a resume that never shows the Detail page. */
internal fun MetaDetail.automaticEpisode(videoId: String?): Episode? {
    val row = serverEpisode(videoId)
    if (row != null) return row.takeUnless { it.shuffleBlocked ||
        ':' in it.id && it.id != "$id:${it.season}:${it.episode}" }
    // A single absolute episode number is also used for one-season catalogues.
    if (type != com.vortx.android.model.MediaType.SERIES || hasEpisodeChoices ||
        id.isBlank() || videoId == null || !videoId.startsWith("$id:")) return null
    val absolute = videos.singleOrNull { it.id == videoId } ?: return null
    return absolute.takeIf { !it.shuffleBlocked && it.hasExplicitSeason && it.hasExplicitEpisode &&
        it.season == 1 && videos.none { peer -> peer.season > 1 } && it.episode > 0 && it.id == "$id:${it.episode}" &&
        videos.count { peer -> peer.season == 1 && peer.episode == it.episode } == 1 }
}

/** A title's successor comes from episode coordinates, never the order of history writes. */
internal fun automaticSuccessor(videos: List<Episode>, from: String, nowMs: Long = System.currentTimeMillis()): Episode? {
    if (from.isBlank()) return null
    val current = videos.singleOrNull { it.id == from } ?: return null
    val ordered = videos.filter { it.season > 0 }.sortedWith(compareBy({ it.season }, { it.episode }))
    val index = ordered.indexOf(current)
    if (index < 0 || current.episode <= 0 || ordered.count {
        it.season == current.season && it.episode == current.episode
    } != 1) return null
    val next = ordered.getOrNull(index + 1) ?: return null
    if (!next.mayAutoAdvance(nowMs) || next.id.isBlank() || videos.count { it.id == next.id } != 1 ||
        ordered.count { it.season == next.season && it.episode == next.episode } != 1) return null
    return next.takeIf {
        (it.season == current.season && it.episode == current.episode + 1) ||
            (it.season == current.season + 1 && it.episode == 1)
    }
}

internal data class AutomaticAccess(
    val profile: Any,
    val audioRevision: Long,
    val language: String?,
    val credentialRevision: Long,
    val metered: Boolean,
) {
    fun accepts(current: AutomaticAccess?) = current != null && profile === current.profile && this == current
}

/** Process-only failure memory. Never penalise every configuration that shares this add-on's label. */
internal class FailedReleaseRows {
    private val failures = linkedMapOf<Pair<String, String>, Long>()
    @Synchronized fun record(target: String, source: StreamSource, nowMs: Long) {
        val token = source.nativePlaybackToken ?: return
        failures[target to token] = nowMs
        while (failures.size > 32) failures.remove(failures.keys.first())
    }
    @Synchronized fun contains(target: String, source: StreamSource, nowMs: Long): Boolean {
        val token = source.nativePlaybackToken ?: return true
        val time = failures[target to token] ?: return false
        return nowMs - time in 0L until 120_000L
    }
}

/** Captured from the accepted player. No pin, label or handle alone establishes a release. */
internal class WatchedRelease private constructor(
    val source: StreamSource,
    val target: String,
    val measuredHeight: Int,
    val language: String,
    private val tier: Tier,
    private val renewal: ProviderRenewal?,
    private val floor: Int,
    private val watchedFile: StreamRanking.EpisodeFile,
) {
    private enum class Tier { DIRECT, CACHED, PEER, OWNED }

    fun permits(playable: Playable): Boolean = !playable.isLive && !playable.isTrailer &&
        playable.url.isNotBlank() && playable.providerIsCurrent() && playable.isTorrent == (tier == Tier.PEER) &&
        (tier != Tier.OWNED || playable.providerRenewal === renewal)

    /** One eligible row only. Check uniqueness before any handle deduplication or quality scoring. */
    fun eligible(
        groups: List<StreamGroup>,
        successor: Episode?,
        cacheRevision: Long,
        releases: UsenetReleaseMemory.Snapshot,
        failed: (StreamSource) -> Boolean,
    ): List<StreamGroup> {
        val group = groups.singleOrNull { g -> g.streams.any { it.sourceInstallation === source.sourceInstallation } }
            ?.takeIf { it.base.isNotBlank() } ?: return emptyList()
        val expected = successor?.let { DebridResolver.Episode(it.season, it.episode) }
        val rows = group.streams.asSequence().filter { row ->
            row.sourceInstallation === source.sourceInstallation && !row.nativePlaybackToken.isNullOrBlank() &&
                source.bingeGroup == row.bingeGroup && !failed(row) &&
                StreamRanking.releaseVerdict(row, releases) != UsenetReleaseMemory.Verdict.DEAD &&
                StreamRanking.knownResolution(row)?.let { quality(it) >= floor } == true &&
                language == StreamRanking.continuityLanguage(row) &&
                (if (expected == null) sameFile(row) else distinctEpisode(row, expected)) &&
                (if (expected == null && row.nativePlaybackToken == source.nativePlaybackToken) row == source
                else tier != Tier.OWNED && accessTier(row, cacheRevision) == tier)
        }
        // When the add-on groups different editions, an unlabelled row cannot win
        // solely because another team or a lower source was filtered out.
        val candidate = if (expected == null) rows.singleOrNull() else {
            val candidates = rows.iterator()
            if (!candidates.hasNext()) return emptyList()
            val first = candidates.next()
            val multiple = candidates.hasNext()
            (sequenceOf(first) + candidates.asSequence()).singleOrNull {
                watchedFile.accepts(StreamRanking.episodeFile(it), floor, multiple)
            }?.takeIf { directFileAgrees(it, expected) }
        } ?: return emptyList()
        return listOf(group.copy(streams = listOf(candidate)))
    }

    private fun distinctEpisode(row: StreamSource, expected: DebridResolver.Episode): Boolean {
        val filename = row.filename?.substringAfterLast('/')?.substringAfterLast('\\')
        if (filename != null && absoluteEpisode.containsMatchIn(filename) &&
            filename.equals(source.filename?.substringAfterLast('/')?.substringAfterLast('\\'), ignoreCase = true)) return false
        // When the add-on omits its name, EngineState uses the description for both fields.
        val description = row.description
        if (filename != null && DebridFileSelection.episodeClaim(filename, expected) == false) return false
        if (row.title != description && DebridFileSelection.episodeClaim(row.title, expected) == false) return false
        if (description != null && DebridFileSelection.episodeClaim(description, expected) == false &&
            !confirmsPackMember(description, filename, expected)) return false
        if (row.nativePlaybackToken == source.nativePlaybackToken || row.url != null && row.url == source.url) return false
        if (!source.videoHash.isNullOrBlank() && row.videoHash.equals(source.videoHash, ignoreCase = true)) return false
        if (!source.infoHash.isNullOrBlank() && row.infoHash.equals(source.infoHash, ignoreCase = true) &&
            (row.fileIdx == null || source.fileIdx == null || row.fileIdx == source.fileIdx)) return false
        return true
    }

    // A season range is only a directory when the add-on also names the exact
    // member. Keep the same range, season and continuation checks as file selection.
    private fun confirmsPackMember(description: String, filename: String?, expected: DebridResolver.Episode): Boolean {
        if (filename == null || DebridFileSelection.episodeClaim(filename, expected) != true) return false
        val labels = description.lineSequence().filter { it.isNotBlank() }.take(4).toMutableList()
        if (labels.size == 3) {
            val track = labels.indexOfFirst(StreamRanking::isEpisodeTrackLine)
            if (track < 0) return false
            labels.removeAt(track)
        }
        if (labels.size != 2 || labels.last() != filename || !packTitle.matches(labels.first())) return false
        return DebridFileSelection.episodeClaim(labels.joinToString("/"), expected) == true
    }

    // A decoded media filename can veto a match but cannot establish one or break a tie.
    // Ignore directory names, query parameters and opaque add-on identifiers.
    private fun directFileAgrees(row: StreamSource, expected: DebridResolver.Episode): Boolean {
        val leaf = if (tier == Tier.DIRECT) row.url?.toHttpUrlOrNull()?.pathSegments?.lastOrNull()
            ?.substringAfterLast('/')?.substringAfterLast('\\')
            ?.takeIf { it.substringAfterLast('.', "").lowercase() in mediaExtensions } else null
        if (leaf == null) return true
        return DebridFileSelection.episodeClaim(leaf, expected) != false &&
            watchedFile.accepts(StreamRanking.mediaFileTags(leaf, direct = true), floor)
    }

    private fun sameFile(row: StreamSource): Boolean {
        if (source.fileIdx != row.fileIdx || source.fileMustInclude != row.fileMustInclude) return false
        if (source.nativePlaybackToken == row.nativePlaybackToken) return source == row
        // Different signed links require independent proof of the same file, never a guessed same-height cut.
        return source.videoHash?.matches(Regex("[a-fA-F0-9]{16}")) == true && source.videoHash.equals(row.videoHash, ignoreCase = true) &&
            (source.videoSize ?: 0L) > 0 && source.videoSize == row.videoSize && source.infoHash.equals(row.infoHash, ignoreCase = true)
    }

    companion object {
        private val packTitle = Regex("""(?i)[^/%\\]*\bs[0-9]{1,4}e[0-9]{1,4}[ ._]*\p{Pd}[ ._]*e[0-9]{1,4}\s*""")
        private val mediaExtensions = setOf("mkv", "mp4", "m4v", "webm", "mov", "avi", "ts", "m2ts", "m3u8", "mpd")
        private val absoluteEpisode = Regex("""(?i)(?:^|\s+\p{Pd}\s+)[0-9]{1,4}(?:v[0-9]+)?(?=[ ._\[]|$)""")
        private fun quality(value: Int) = if (value == 4000) 2160 else value
        private fun accessTier(row: StreamSource, cacheRevision: Long): Tier? = when {
            row.isUsenet || row.isYouTubeTrailer || row.communityJsTransport -> null
            !row.url.isNullOrBlank() && row.directPlaybackUrl("") == row.url && !row.isTorrent &&
                StreamRanking.isCachedSource(row) -> Tier.DIRECT
            row.isTorrent && row.infoHash?.matches(Regex("[a-fA-F0-9]{40}")) == true &&
                row.accountConfirmedCacheRevision == cacheRevision &&
                cacheRevision >= 0 -> Tier.CACHED
            else -> null
        }

        fun capture(source: StreamSource, playable: Playable, height: Int, audio: String?, cacheRevision: Long,
                    decodedClass: Int = height,
                    file: StreamRanking.EpisodeFile = StreamRanking.episodeFile(source)): WatchedRelease? {
            if (height <= 0 || source.sourceInstallation == null || source.nativePlaybackToken.isNullOrBlank() ||
                source.bingeGroup.isNullOrBlank() || playable.isLive || playable.isTrailer || !playable.providerIsCurrent()) return null
            val target = playable.watchPartyVideoId?.takeIf(String::isNotBlank) ?: return null
            val language = StreamRanking.continuityLanguage(source) ?: return null
            if (audio != null && audio != language) return null
            val tier = when {
                playable.providerRenewal != null -> Tier.OWNED
                playable.isTorrent && source.isTorrent -> Tier.PEER
                else -> accessTier(source, cacheRevision) ?: return null
            }
            val floor = maxOf(height, quality(decodedClass), quality(StreamRanking.knownResolution(source) ?: return null))
            return WatchedRelease(source, target, height, language, tier, playable.providerRenewal, floor, file)
        }
    }
}
