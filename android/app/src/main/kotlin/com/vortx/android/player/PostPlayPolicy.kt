package com.vortx.android.player

import com.vortx.android.catalog.CollectionClient
import com.vortx.android.catalog.collection
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.ContinueWatchingSnapshot
import com.vortx.android.home.recommendationIds
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.player.queue.PlaybackQueueState
import java.time.LocalDate
import java.time.ZoneOffset
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

internal fun Playable.matchesPostPlayOwner(expected: ContinueWatchingOwner): Boolean {
    val mounted = playbackContext ?: return false
    return expected.usesEngineHistory && mounted.owner.usesEngineHistory &&
        mounted.owner.profileId == expected.profileId && mounted.nativeSessionRevision == expected.revision
}

internal fun PlaybackQueueState.allowsPostPlay(expected: ContinueWatchingOwner?) =
    expected != null && ready && owner == expected && entries.isEmpty() && !order.active

/** Called only after the ordinary terminal, progress, protected-scene, sleep and queue decisions. */
internal fun MetaDetail.completedForPostPlay(video: Playable, selected: String?): Boolean {
    if (video.privateSession != null || video.isTrailer || video.isLive || video.userForcedSource ||
        video.downloadedPlaybackAdmission != null || hasEpisodeChoices || PlayerBrowseText.catalog(id, type) == null) return false
    val mounted = video.playbackContext
    if (mounted != null && (mounted.contentId != id || mounted.type != type.id ||
        mounted.videoId != video.watchPartyVideoId)) return false
    if (type == MediaType.MOVIE) return video.watchPartyVideoId == id && selected == null
    if (type != MediaType.SERIES || selected == null || selected != seriesFinaleId || video.watchPartyVideoId != selected ||
        videos.any { !it.hasExplicitSeason || it.season < 0 } || videos.distinctBy { it.id }.size != videos.size) return false
    val episodes = orderedEpisodes.filter { it.season > 0 }
    if (episodes.lastOrNull()?.id != selected) return false
    var season = 1
    var number = 0
    for (episode in episodes) {
        if (episode.season == season + 1 && number > 0) {
            season++
            number = 0
        }
        number++
        if (episode.season != season || !episode.hasExplicitEpisode || episode.episode != number ||
            episode.id != "$id:$season:$number" || !episode.mayAutoAdvance() ||
            episode.id != selected && episode.id !in watchedVideoIds) return false
    }
    return mounted == null || mounted.season == season && mounted.episode == number
}

internal data class PostPlayPick(val item: MetaItem, val inOrder: Boolean)

/** Only stable catalogue keys and explicit guide aliases count. A title match never supplies an identity. */
internal fun postPlayPicks(
    detail: MetaDetail, release: Boolean, collection: CollectionClient.MovieCollection?,
    related: List<MetaItem>, history: List<MetaItem>,
    visible: (MetaItem) -> Boolean = { true },
): List<PostPlayPick> {
    val type = detail.type
    val guide = detail.filmGuide?.takeIf { type == MediaType.MOVIE }?.forRoute(detail.id)
    val films = guide?.films(true).orEmpty().associateBy { it.imdb }
    val aliases = films.values.flatMap { film -> film.aliases.map { it to film.imdb } }.toMap()
    fun key(id: String) = aliases[id] ?: PlayerBrowseText.catalog(id, type)
    val excluded = history.asSequence().filter { it.type == type && it.id.length <= 32 }
        .flatMap { it.copy(id = it.id.lowercase()).recommendationIds().asSequence() }
        .mapNotNull(::key).toMutableSet()
    excluded += key(detail.id) ?: return emptyList()
    val today = LocalDate.now(ZoneOffset.UTC)
    fun candidate(row: MetaItem): MetaItem? {
        if (row.type != type || row.name.isBlank() || row.inferredEditorialType || row.serverTitleOnly ||
            row.watched || row.preferredEpisode != null || row.progress != null || row.resumeSeconds != null ||
            row.continueWatchingAdmission != null || row.continueWatchingPermit != null ||
            row.continueWatchingUnavailableMessage != null) return null
        val id = key(row.id) ?: return null
        if (id in excluded) return null
        val known = films[id]?.let { it.aliases + ("imdb:" + it.imdb) } ?: row.recommendationIds()
        if (known.any { !visible(if (it == row.id) row else row.copy(id = it)) }) return null
        val released = row.previewRelease
        if (released != null) {
            val date = runCatching { LocalDate.parse(released) }.getOrNull() ?: return null
            if (date > today) return null
        } else if ((row.year?.take(4)?.toIntOrNull() ?: 0) > today.year) return null
        return MetaItem(row.id, type, row.name, year = row.year)
    }
    val result = mutableListOf<PostPlayPick>()
    val group = if (type == MediaType.MOVIE) {
        guide?.collection(release) ?: collection?.takeIf { it.postPlayOrigin == detail.id }
    } else null
    if (group != null) {
        val anchor = group.parts.indices.singleOrNull { group.parts[it].id == group.currentPartId }
        if (anchor != null && (guide != null || group.currentPartId in group.datedPartIds)) {
            group.parts.asSequence().drop(anchor + 1)
                .filter { guide != null || it.id in group.datedPartIds }
                .mapNotNull(::candidate).firstOrNull()?.let { result += PostPlayPick(it, true) }
            group.parts.mapNotNullTo(excluded) { key(it.id) }
        }
    }
    for (row in related) {
        val card = candidate(row) ?: continue
        if (excluded.add(key(card.id) ?: continue)) result += PostPlayPick(card, false)
        if (result.size == 5) break
    }
    return result
}

/** Only an explicit card tap can resolve an alias. Never retry the other media namespace. */
internal suspend fun postPlayDestination(
    card: MetaItem, origin: String, current: () -> Boolean, lookup: suspend (String, MediaType) -> String?,
): MetaItem? {
    currentCoroutineContext().ensureActive()
    val selected = PlayerBrowseText.catalog(card.id, card.type) ?: return null
    val seed = PlayerBrowseText.catalog(origin, card.type) ?: return null
    if (!current() || selected == seed) return null
    if (!selected.startsWith("tmdb:")) return card
    val alias = try { lookup(selected, card.type) } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { null }
    currentCoroutineContext().ensureActive()
    if (!current() || alias == seed) return null
    return if (alias != null && alias.startsWith("tt") && PlayerBrowseText.catalog(alias, card.type) != null)
        card.copy(id = alias) else card
}

/** A failed read must never masquerade as a new viewer with an empty history. */
internal suspend fun loadPostPlay(
    owner: ContinueWatchingOwner, current: () -> Boolean, history: suspend () -> ContinueWatchingSnapshot?,
    picks: (List<MetaItem>) -> List<PostPlayPick>,
): List<PostPlayPick> {
    currentCoroutineContext().ensureActive()
    if (!current()) return emptyList()
    val snapshot = try { history() } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { null }
    currentCoroutineContext().ensureActive()
    if (snapshot == null || snapshot.owner != owner || !current()) return emptyList()
    return picks(snapshot.items).takeIf { current() }.orEmpty()
}
