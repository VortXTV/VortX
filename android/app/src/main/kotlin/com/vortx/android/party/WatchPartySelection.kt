package com.vortx.android.party

import com.vortx.android.engine.PublicAddressPolicy
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.PreferredEpisode
import com.vortx.android.model.StreamSource
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull

// A room card must also open on Apple (VortXLink.titleShareURL and maxSeason).
private val imdb = Regex("tt[0-9]{6,10}")
private val publicCatalog = Regex("${imdb.pattern}|(?:tmdb|kitsu):[1-9][0-9]{0,9}")
private val posterPath = Regex("""/[A-Za-z0-9_-]{1,96}[.](jpg|png|webp)""")
private val tmdb = Regex("""https://image\.tmdb\.org/t/p/(?:w[0-9]{2,4}|original)(/[A-Za-z0-9_-]{1,96}\.(?:jpg|png|webp))""")
/** Collapse separators and controls before the byte limit. Never truncate inside a code point. */
private fun String.display(limit: Int): String {
    val text = StringBuilder()
    var length = 0
    var end = 0
    var pendingSpace = false
    var remaining = limit + 1
    while (end < this.length && remaining-- > 0) {
        val point = Character.codePointAt(this, end)
        end += Character.charCount(point)
        if (Character.isWhitespace(point) || Character.isSpaceChar(point) || Character.isISOControl(point)) {
            pendingSpace = text.isNotEmpty()
            continue
        }
        val bytes = when { point < 128 -> 1; point < 2048 -> 2; point < 65536 -> 3; else -> 4 }
        length += bytes + if (pendingSpace) 1 else 0
        if (length > limit) break
        if (pendingSpace) text.append(' ')
        pendingSpace = false
        text.appendCodePoint(point)
    }
    return text.toString().takeIf { WatchPartyWire.Selection.displayText(it, limit) }.orEmpty()
}

/** Only a single literal slash between letters is ordinary title punctuation on both clients. */
private fun String.publicTitle(): String {
    val slash = indexOf('/')
    if (slash < 0) return display(240)
    if (length > 2048 || toByteArray().size > 2048 || any { it in "?%#." } ||
        slash == 0 || slash == lastIndex || slash != lastIndexOf('/') ||
        !Character.isLetter(Character.codePointBefore(this, slash)) ||
        !Character.isLetter(Character.codePointAt(this, slash + 1))) return ""
    val title = replace('/', ' ')
    return if (WatchPartyWire.Selection.displayText(title, 2048)) title.display(240) else ""
}

internal fun partySelection(meta: MetaDetail?, video: String?): WatchPartyWire.Control? {
    if (meta == null || meta.hasEpisodeChoices || !publicCatalog.matches(meta.id)) return null
    val episode = when (meta.type) {
        MediaType.MOVIE -> if (video == null || video == meta.id) null else return null
        MediaType.SERIES -> {
            val row = meta.videos.singleOrNull { it.id == video } ?: return null
            if (row.episode <= 0 || meta.videos.count { it.season == row.season && it.episode == row.episode } != 1) return null
            row
        }
        else -> return null
    }
    val token = WatchPartyWire.titleToken(episode?.id ?: meta.id) ?: return null
    val poster = meta.poster?.takeIf(posterPath::matches)
        ?: tmdb.matchEntire(meta.poster.orEmpty())?.groupValues?.get(1).orEmpty()
    val title = meta.name.publicTitle().ifBlank { if (episode == null) "Movie" else "Series" }
    val selection = WatchPartyWire.Selection(meta.type.id, meta.id, title,
        meta.description.orEmpty().display(1400), poster, episode?.season ?: 0, episode?.episode ?: 0)
    return WatchPartyWire.Control("select", token, 0, selection).takeIf { selection.valid() && it.localTarget() != null }
}

/** Use the accepted mount only, including a later episode opened without the original detail. */
internal fun partyPlaybackCard(meta: MetaDetail?, context: PlaybackContext?, source: StreamSource?): WatchPartyWire.Selection? {
    if (context?.nativeSessionRevision == null || !publicCatalog.matches(context.contentId) ||
        source == null || source.isMediaServer || source.vortxProvider != null || source.communityJsTransport ||
        source.sourceInstallation == null || source.nativePlaybackToken.isNullOrBlank()) return null
    val type = when (context.type) {
        "movie" -> MediaType.MOVIE
        "series" -> MediaType.SERIES
        else -> return null
    }
    val rows = if (type == MediaType.SERIES) {
        val season = context.season ?: return null
        val episode = context.episode ?: return null
        if (context.videoId != "${context.contentId}:$season:$episode") return null
        listOf(Episode(context.videoId, "", season, episode))
    } else {
        if (context.videoId != context.contentId || context.season != null || context.episode != null) return null
        emptyList()
    }
    val bound = meta?.takeIf { it.type == type && it.id == context.contentId }
        ?: MetaDetail(context.contentId, type, context.title, poster = context.poster, videos = rows)
    val chosen = partySelection(bound, context.videoId) ?: return null
    return chosen.selection?.copy(match = source.partyMatch(chosen.mediaId))
}

internal fun WatchPartyWire.Selection.artworkUrl(): String? = when {
    !valid() -> null
    poster.isNotEmpty() -> "https://image.tmdb.org/t/p/w342$poster"
    imdb.matches(id) -> "https://images.metahub.space/poster/medium/$id/img"
    else -> null
}

/** Only approved public identifiers can drive a local lookup. The catalog rechecks episode membership. */
internal data class PartyTarget(val type: MediaType, val id: String, val mediaId: String, val episode: Episode?) {
    val videoId get() = episode?.id ?: id
    fun item(): MetaItem = MetaItem(id, type, id,
        preferredEpisode = episode?.let { PreferredEpisode(it.season, it.episode, it.id) })
    override fun toString() = "PartyTarget(redacted)"
}

internal fun WatchPartyWire.Control.localTarget() = selection?.localTarget(mediaId)
internal fun PartyPresence.localTarget() = selection?.localTarget(mediaId)

private fun WatchPartyWire.Selection.localTarget(mediaId: String): PartyTarget? {
    if (!valid() || !publicCatalog.matches(id)) return null
    val row = when (type) {
        "series" -> if (season in 0..9999 && episode > 0) Episode("$id:$season:$episode", "", season, episode) else return null
        "movie" -> if (season == 0 && episode == 0) null else return null
        else -> return null
    }
    return PartyTarget(MediaType.fromId(type), id, mediaId, row)
        .takeIf { WatchPartyWire.titleToken(it.videoId) == mediaId }
}

private fun StreamSource.partyPublicLink(): okhttp3.HttpUrl? {
    val link = url?.toHttpUrlOrNull() ?: return null
    val host = link.host.trimEnd('.')
    if (!link.isHttps || link.username.isNotEmpty() || link.password.isNotEmpty() || '.' !in host ||
        host.endsWith(".local") || host.endsWith(".localhost") || host.endsWith(".internal") ||
        host.endsWith(".lan") || host == "home.arpa" || host.endsWith(".home.arpa") ||
        runCatching { PublicAddressPolicy.requireLiteralPublicOrHostname(host) }.isFailure) return null
    return link
}

internal fun StreamSource.partyDirectMedia(): Boolean {
    val link = partyPublicLink() ?: return false
    return link.port == 443 && link.query == null && link.fragment == null &&
        link.encodedPath.substringAfterLast('.', "").lowercase() in setOf("mp4", "m4v", "mov", "mkv", "webm")
}

internal fun StreamSource.partyMatch(title: String): String? {
    if (isMediaServer || vortxProvider != null || communityJsTransport || sourceInstallation == null ||
        nativePlaybackToken.isNullOrBlank() || externalUrl != null || ytId != null || isUsenet ||
        usenetServers.isNotEmpty() || nzbUrls.isNotEmpty() || nzbUrl != null) return null
    if (url != null) {
        if (partyPublicLink() == null) return null
    } else if (!isTorrent || infoHash == null || indexedTorrentEvidence == null) return null
    return WatchPartySourceMatch.token(title, videoHash, videoSize, infoHash, indexedTorrentEvidence, filename)
}

internal fun partyUniqueMatch(title: String, match: String?, rows: List<StreamSource>): StreamSource? {
    if (match == null || !WatchPartySourceMatch.valid(match)) return null
    return rows.singleOrNull { it.partyMatch(title) == match }
}
