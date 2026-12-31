package com.vortx.android.trailer

import com.vortx.android.home.HomeRail
import com.vortx.android.home.isHomeWatchRail
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.sources.CanonicalContentIdentity
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive

private val publicTitle = Regex("""(?:tmdb|tvdb|kitsu|anilist|mal|anidb):(?:(movie|series|tv|show):)?[1-9][0-9]{0,9}""")

/** Read-only shelves allow playback without granting any library edits to a preview or remote list. */
internal fun Catalog.offersReadOnlyTrailers() = readOnly && (isHomeWatchRail(id) ||
    when (HomeRail.forCatalog(this)) {
        HomeRail.FOR_YOU, HomeRail.SMART_COLLECTIONS -> true
        else -> false
    })

/** Safe to evaluate while drawing the card. Only a menu selection may resolve metadata or media. */
internal fun MetaItem.supportsCardTrailer(): Boolean {
    if (type != MediaType.MOVIE && type != MediaType.SERIES || liveEvidence || serverTitleOnly || inferredEditorialType ||
        continueWatchingUnavailableMessage != null || continueWatchingAdmission?.peerTarget != null ||
        continueWatchingPermit != null && continueWatchingAdmission == null) return false
    if (CanonicalContentIdentity.imdb(id) != null) return id.any { it in '1'..'9' }
    val kind = publicTitle.matchEntire(id)?.groupValues?.get(1) ?: return false
    return kind.isEmpty() || kind == type.id || (type == MediaType.SERIES && kind in listOf("tv", "show"))
}

/** A verified public title may lack a video key. A direct provider file remains tap-only. */
internal fun MetaDetail.publicTrailerCard(): MetaItem? {
    if (liveEvidence || queueBlocked || hasEpisodeChoices || directTrailer != null && trailerYouTubeId == null)
        return null
    val card = MetaItem(id, type, name, year = releaseInfo?.take(4), trailerYouTubeId = trailerYouTubeId)
    if (!card.supportsCardTrailer()) return null
    return card.takeIf { trailerYouTubeId != null || id.startsWith("tmdb:") || CanonicalContentIdentity.imdb(id) != null }
}

internal fun trailerViewerAllowed(kids: Boolean?, needsPicker: Boolean) = kids == false && !needsPicker

/** A manual tap can play a verified in-app file without granting discovery or an outside link. */
internal class ManualTrailerAccess(val card: MetaItem?, val file: MetaDetail?)

internal fun MetaDetail.manualTrailerAccess(
    expectedId: String, expectedType: MediaType, titleAllowed: Boolean, peer: Boolean,
    station: Boolean, mix: Boolean, routeCurrent: Boolean, kids: Boolean?, needsPicker: Boolean,
): ManualTrailerAccess? {
    if (id != expectedId || type != expectedType || !titleAllowed || peer || station || mix ||
        !routeCurrent || kids == null || needsPicker) return null
    val title = publicTrailerCard() ?: return null
    return ManualTrailerAccess(title.takeIf { trailerViewerAllowed(kids, needsPicker) },
        takeIf { directTrailer?.accepts(it) == true })
}

/** A refresh may reorder or add unrelated clips. A file actually chosen at the tap must
 * still be available for the same title, viewer and language before publication. */
internal fun MetaDetail.sameTrailerChoice(other: MetaDetail, selected: Playable? = null): Boolean {
    if (id != other.id || type != other.type || trailerYouTubeId != other.trailerYouTubeId ||
        liveEvidence != other.liveEvidence || queueBlocked != other.queueBlocked ||
        hasEpisodeChoices != other.hasEpisodeChoices || directTrailer?.accepts(this) == false ||
        other.directTrailer?.accepts(other) == false) return false
    if (selected == null) return true
    if (!selected.isTrailer || selected.isLive || selected.privateSession != null ||
        selected.mediaRef != null || selected.playbackContext != null) return false
    val tapped = other.directTrailer
    if (tapped != null && tapped.contains(selected.url)) {
        return directTrailer?.retains(tapped, selected.url) == true
    }
    return trailerYouTubeId != null || other.directTrailer == null
}

/** Use only the files from this title response. A specifically requested dub never changes clips. */
internal suspend fun chooseManualTrailer(
    detail: MetaDetail?, key: String, languages: List<String>, explicitLanguage: Boolean, selectedDub: String?,
    refused: () -> Boolean, host: suspend () -> Playable?,
): Playable? {
    val same = detail?.takeIf { selectedDub == null && it.trailerYouTubeId == key && !it.liveEvidence }
    same?.directTrailer?.preferred(same, languages.firstOrNull(), explicitLanguage)?.let { return it }
    val result = host()
    currentCoroutineContext().ensureActive()
    if (result != null || !refused()) return result
    return same?.directTrailer?.afterRefusal(same, languages)
}

/** TMDB movie and series numbers overlap. A failed mapping can only fall back to the original typed id. */
internal suspend fun MetaItem.cardTrailerTarget(
    current: () -> Boolean,
    lookup: suspend (String, MediaType) -> String?,
): MetaItem? {
    if (!current() || !supportsCardTrailer()) return null
    if (trailerYouTubeId != null || !id.startsWith("tmdb:")) return this
    val imdb = lookup("tmdb:${id.substringAfterLast(':')}", type)
    currentCoroutineContext().ensureActive()
    if (!current()) return null
    if (imdb == null) return this
    return copy(id = imdb).takeIf { CanonicalContentIdentity.imdb(it.id) != null && it.supportsCardTrailer() }
}

/** Keep the original card and viewer across both suspensions. Never resolve a feature source. */
internal suspend fun resolveCardTrailer(
    item: MetaItem,
    languages: List<String>,
    current: () -> Boolean,
    metadata: suspend (MetaItem) -> MetaDetail?,
    youtube: suspend (String) -> Playable?,
    discover: suspend (MetaItem) -> String? = { null },
    explicitLanguage: Boolean = false,
    refusedKey: () -> String? = { null },
): Playable? {
    suspend fun admitted(): Boolean {
        currentCoroutineContext().ensureActive()
        return current() && item.continueWatchingAdmission?.isCurrent() != false
    }
    if (!item.supportsCardTrailer() || !admitted()) return null
    val detail = if (item.trailerYouTubeId != null) null else {
        val loaded = metadata(item) ?: return null
        if (!admitted() || loaded.type != item.type || loaded.id != item.id || loaded.liveEvidence) return null
        loaded
    }
    val result = if (detail?.directTrailer != null && detail.trailerYouTubeId == null) {
        detail.manualDirectTrailer(languages)
    } else {
        // A public title that matched its provider can lack a clip. Never substitute a clip after an
        // invalid response, a rejected direct file, a private title or an owner change.
        val key = item.trailerYouTubeId ?: detail?.trailerYouTubeId ?: discover(item) ?: return null
        if (!admitted() || !trailerKey.matches(key)) return null
        chooseManualTrailer(detail, key, languages, explicitLanguage, null, { refusedKey() == key }) { youtube(key) }
    } ?: return null
    return result.takeIf { admitted() && it.isTrailer && it.mediaRef == null && it.playbackContext == null }
}
