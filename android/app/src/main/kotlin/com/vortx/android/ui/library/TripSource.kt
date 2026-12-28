package com.vortx.android.ui.library

import com.vortx.android.debrid.DebridFileSelection
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.downloads.DownloadManager
import com.vortx.android.downloads.ServerDownloads
import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.Episode
import com.vortx.android.model.StreamSource
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

/** A release hint is never a grant or an identifier usable for discovery. */
internal fun tripRelease(source: StreamSource, installation: String = source.addon): String? {
    val group = source.bingeGroup?.takeIf { it.isNotBlank() } ?: return null
    if (source.addon.isBlank() || installation.isBlank()) return null
    val file = StreamRanking.episodeFile(source)
    val leaf = source.url?.toHttpUrlOrNull()?.pathSegments?.lastOrNull()?.let {
        StreamRanking.mediaFileTags(it, direct = true)
    }
    return ServerDownloads.digest("offline", installation, group, (file.team ?: leaf?.team).orEmpty(),
        (file.grade ?: leaf?.grade)?.toString().orEmpty())
}

private val unsafeOffer = Regex("""(?i)(?<![a-z0-9])(?:sample|trailer|pack|complete|extras?)(?![a-z0-9])""")
private val episodeLabel = Regex("""(?i)(?<![a-z0-9])(?:s[0-9]+e[0-9]+|[0-9]{1,2}x[0-9]{1,3}|season[ ._-]+[0-9]+[ ._-]+episode)""")
private fun actualHeight(height: Int) = if (height == 4000) 2160 else height

private fun exactFile(source: StreamSource, leaf: String, target: Episode?, minimum: Int): Boolean {
    val names = listOfNotNull(leaf, source.filename)
    val claims = names + listOfNotNull(source.title, source.description, source.quality)
    if (claims.any { it.length > 4096 || unsafeOffer.containsMatchIn(it) }) return false
    if (names.any { name ->
            name.any { it.isISOControl() || it in "/\\%?#" } ||
                !DebridResolver.DebridFile(0, name, name, 0L).isVideo
        }) return false
    if (target != null) {
        val episode = DebridResolver.Episode(target.season, target.episode)
        if (names.none { DebridFileSelection.episodeClaim(it, episode) == true } ||
            claims.any { DebridFileSelection.episodeClaim(it, episode) == false }) return false
    } else if (claims.any { episodeLabel.containsMatchIn(it) }) return false
    val files = names.map { StreamRanking.mediaFileTags(it, direct = true) }
    val heights = files.mapNotNull { it.height } + listOfNotNull(StreamRanking.knownResolution(source)?.let(::actualHeight))
    return (minimum == 0 || heights.isNotEmpty()) && heights.all { it >= minimum } &&
        heights.distinct().size <= 1 && files.mapNotNull { it.grade }.distinct().size <= 1 &&
        files.mapNotNull { it.team }.distinct().size <= 1
}

/** A hint for a separate manual choice in Sources. No lookup, ranking mutation or inferred file size.
 * Only direct, single-file offers are eligible. A known release mismatch requires a manual choice. */
internal fun tripSource(
    rows: List<StreamSource>, rule: TripRule, previous: String?, free: Long?, budget: Long?, unmetered: Boolean,
    floor: Int = 0, addon: String? = null, episode: Episode? = null,
    installation: (StreamSource) -> String? = { it.addon },
): StreamSource? {
    if (!unmetered || budget == null || free == null) return null
    val limit = minOf(free, budget)
    return rows.asSequence().filter { source ->
        val size = source.videoSize ?: return@filter false
        val raw = source.url ?: return@filter false
        if (size !in 1L..limit || source.isTorrent || source.infoHash != null || source.isUsenet ||
            source.fileIdx != null || source.fileMustInclude != null || source.usenetServers.isNotEmpty() ||
            source.nzbUrl != null || source.nzbUrls.isNotEmpty() || source.ytId != null || source.externalUrl != null ||
            source.vortxProvider != null || source.isMediaServer || !source.isFeatureCandidate ||
            source.communityJsTransport || ServerDownloads.reserved(raw, source.requestHeaders) ||
            DownloadManager.isHLSPlaylistURL(raw) || StreamRanking.isNonVideo(source)) return@filter false
        val uri = raw.toHttpUrlOrNull() ?: return@filter false
        if (!uri.isHttps || uri.username.isNotEmpty() || uri.password.isNotEmpty() || uri.fragment != null) return@filter false
        val instance = installation(source)?.takeIf { it.isNotBlank() } ?: return@filter false
        exactFile(source, uri.pathSegments.last(), episode, maxOf(actualHeight(floor), rule.quality)) &&
            (previous == null || tripRelease(source, instance) == previous)
    }.sortedWith(compareByDescending<StreamSource> { it.addon == addon }
        .thenByDescending { StreamRanking.knownResolution(it) ?: 0 }.thenBy { it.videoSize })
        .firstOrNull()
}
