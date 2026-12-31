package com.vortx.android.ui.viewmodel

import com.vortx.android.engine.SourceTitleMatch
import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.WatchedRelease
import com.vortx.android.engine.WatchedRelease.Companion.EpisodeLabelCheck
import com.vortx.android.engine.automaticEpisode
import com.vortx.android.engine.automaticSuccessor
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.warm.NextVideoBuffer
import com.vortx.android.player.warm.episodeLabelAgrees
import com.vortx.android.player.warm.episodePathLabels
import com.vortx.android.player.warm.episodeQuery
import com.vortx.android.player.warm.episodeRouteLabel
import com.vortx.android.player.warm.namedFileFields
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.sources.CanonicalContentIdentity
import com.vortx.android.sources.SourcePrefsSnapshot
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import kotlin.math.roundToLong

internal data class ContinueWatchingStart(
    val episode: Episode?, val offsetMs: Long, val episodeCheck: EpisodeLabelCheck? = null,
)

/** The card names the target. A default selection made while opening Detail is never permission to play it. */
internal fun continueWatchingStart(
    item: MetaItem, detail: MetaDetail, selected: String?, nowMs: Long = System.currentTimeMillis(),
): ContinueWatchingStart? {
    if (item.id.isBlank() || item.id != detail.id || item.type != detail.type || detail.hasEpisodeChoices ||
        item.continueWatchingUnavailableMessage != null || item.progress?.let { it !in 0f..<1f } == true) return null
    val lib = detail.libraryItem
    if (lib?.id != null && lib.id != item.id || lib?.timeOffsetMs?.let { it < 0L } == true) return null
    val seconds = item.resumeSeconds
    if (seconds != null && (!seconds.isFinite() || seconds < 0 || seconds * 1000 >= Long.MAX_VALUE)) return null
    val offset = seconds?.let { (it * 1000).roundToLong() }
    val hint = item.preferredEpisode
    val target = when (item.type) {
        MediaType.MOVIE -> {
            if (selected != null || item.watched || lib?.flaggedWatched == 1 || hint != null || lib?.videoId?.let {
                    it != item.id && it != detail.movieVideoId
                } == true) return null
            null
        }
        MediaType.SERIES -> {
            val episode = detail.automaticEpisode(selected) ?: return null
            if (!episode.mayAutoAdvance(nowMs) || episode.id in detail.watchedVideoIds) return null
            // Equal offsets cannot identify an episode that the rendered card did not name.
            val origin = detail.automaticEpisode(hint?.videoIdentity) ?: return null
            if (hint == null || hint.season != origin.season || hint.episode != origin.episode) return null
            if (lib?.videoId != null && lib.videoId != origin.id) return null
            if (hint.upNext) {
                if (origin.id !in detail.watchedVideoIds || (offset ?: 0) != 0L || (lib?.timeOffsetMs ?: 0) != 0L)
                    return null
                var next = origin
                do {
                    next = automaticSuccessor(detail.videos, next.id, nowMs) ?: return null
                    if (detail.automaticEpisode(next.id) == null) return null
                } while (next.id in detail.watchedVideoIds)
                return if (next == episode) ContinueWatchingStart(episode, 0L) else null
            }
            if (episode != origin) return null
            episode
        }
        else -> return null
    }
    val current = lib?.timeOffsetMs?.takeIf { it > 0 && (target == null || lib.videoId == target.id) }
    if (offset != null && current != null && offset != current) return null
    val start = offset ?: current ?: return null
    if (lib != null && lib.durationMs > 0L && start >= lib.durationMs) return null
    if (start == 0L && (item.continueWatchingActivityAtMillis == null || (item.progress ?: 0f) > 0f)) return null
    return ContinueWatchingStart(target, start)
}

/** A cached inventory may scope a fresh lookup, never invent an episode from a card.
 * Both ends of an Up Next transition must be canonical and independently confirmed. */
internal fun cachedContinueEpisode(item: MetaItem, detail: MetaDetail): Episode? {
    if (item.type != MediaType.SERIES || item.liveEvidence || detail.liveEvidence || detail.hasEpisodeChoices) return null
    val lib = detail.libraryItem ?: return null
    val hint = item.preferredEpisode ?: return null
    if (lib.id != item.id || hint.videoIdentity == null || lib.videoId != hint.videoIdentity ||
        hint.videoIdentity != CanonicalContentIdentity.imdb(item.id, hint.season, hint.episode)) return null
    val target = detailEpisodeTargetForRoute(detail.videos, hint, null, detail.watchedVideoIds) ?: return null
    if (target.id != CanonicalContentIdentity.imdb(item.id, target.season, target.episode)) return null
    val checked = continueWatchingStart(item, detail, target.id) ?: return null
    return checked.episode?.takeIf { checked.offsetMs == lib.timeOffsetMs }
}

/** Bring the existing manual source list into view only for the captured title and verified episode. */
internal fun continueSourceTarget(
    admission: com.vortx.android.home.ContinueWatchingAdmission?, detail: MetaDetail, selected: String?,
): Boolean {
    val card = admission?.sourceChoice ?: return false
    return admission.canStart() && continueWatchingStart(card, detail, selected) != null
}

/** The file/edition resolver owns its position. A title clock alone cannot authorize a different cut. */
internal fun continueWatchingPositionMatches(expected: Long, resolved: Long): Boolean = expected >= 0 && expected == resolved

private val extraFile = Regex("""(?i)(?<![\p{L}\p{N}])(?:samples?|trailers?|previews?|featurettes?)\d*(?![\p{L}\p{N}])""")

private val archiveFile = Regex("""(?i)[.](?:zip|rar|7z|r[0-9]{2}|tar|gz|bz2|xz|tgz|iso)(?:[.][0-9]+)?(?:$|[/\\])""")

/** Unmarked files use the repository's exact request. Never let an explicit contradiction override it. */
private fun Episode?.acceptsLabel(name: String?, floor: Int? = null, check: EpisodeLabelCheck? = null,
                                  member: String? = null): Boolean {
    if (name.isNullOrBlank()) return true
    if (archiveFile.containsMatchIn(name.trim())) return false
    if (check != null) {
        if (member != null) return check.agreesDisplay(name, member)
        if (!check.agrees(name)) return false
    } else if (extraFile.containsMatchIn(name) || !episodeLabelAgrees(name, this?.season, this?.episode)) return false
    if (floor == null) return true
    val height = StreamRanking.mediaFileTags(name).height ?: return true
    // Ranking records 4K as 4000, file tags use the actual pixel height.
    return height >= (if (floor == 4000) 2160 else floor)
}

internal fun StreamSource.currentContinueLink(): Boolean =
    url?.toHttpUrlOrNull()?.let { NextVideoBuffer.expiresAt(it) }?.let { it > System.currentTimeMillis() } ?: true

private fun Episode?.acceptsLink(url: String?, floor: Int?, check: EpisodeLabelCheck? = null): Boolean {
    val link = url?.toHttpUrlOrNull() ?: return true // Non-HTTP sources are owned by their resolver.
    val target = this?.takeIf { it.hasExplicitSeason && it.hasExplicitEpisode }
    if (!link.episodeQuery().agreesWith(target?.season, target?.episode) ||
        NextVideoBuffer.expiresAt(link)?.let { it <= System.currentTimeMillis() } == true) return false
    val path = link.episodePathLabels()
    if (!acceptsLabel(path.joinToString("/"), floor, check) || check != null && !path.all(check::agrees)) return false
    // Check every decoded filename, including repeated fields. Opaque parameters are not media labels.
    for (index in 0 until link.querySize) {
        if (link.queryParameterName(index).lowercase() in namedFileFields &&
            !acceptsLabel(link.queryParameterValue(index)?.episodeRouteLabel(), floor, check)) return false
    }
    return true
}

internal fun ContinueWatchingStart.acceptsPlayback(playable: Playable, id: String, profile: String, floor: Int?): Boolean {
    if (playable.isTorrent || playable.isLive || playable.isTrailer || playable.privateSession != null ||
        !episode.acceptsLink(playable.url, floor, episodeCheck) || !episode.acceptsLink(playable.transportUrl, floor, episodeCheck) ||
        !episode.acceptsLabel(playable.title, floor, episodeCheck)) return false
    val video = episode?.id ?: id
    if (playable.watchPartyVideoId?.let { it != video } == true) return false
    val context = playable.playbackContext ?: return true
    return context.owner.profileId == profile && context.contentId == id && context.videoId == video &&
        context.type == (if (episode == null) MediaType.MOVIE.id else MediaType.SERIES.id) &&
        context.season == episode?.season && context.episode == episode?.episode
}

/** A remembered spelling belongs to one installed source. A filtered listing cannot resolve a duplicate. */
internal fun upNextLabels(detail: MetaDetail, episode: Episode, watched: LastStreamStore.Record?,
                         groups: List<StreamGroup>, profile: String): EpisodeLabelCheck {
    val witness = watched?.takeIf { it.mediaId == detail.id && it.mediaType == MediaType.SERIES &&
        it.format != null && it.installation != null && it.videoKey != null && !it.sameVideo(episode.id) }
    val rows = witness?.let { saved ->
        groups.singleOrNull { LastStreamStore.installationKey(it, profile) == saved.installation }
            ?.streams?.filter { it.addon == saved.source.addon && it.sourceInstallation != null &&
                !it.nativePlaybackToken.isNullOrBlank() && saved.allowsAlias(it) }?.toSet()
    }
    if (rows == null) return EpisodeLabelCheck(detail, episode)
    val catalogue = SourceTitleMatch.normalized(detail.name)
    return EpisodeLabelCheck(detail, episode, remembered = { series, country, years ->
        // A longer series starting with the full catalogue title may be a different show.
        // Countries and years have already been separated from this stem by the label parser.
        witness.rememberedSeries(series, country, years)?.takeUnless { it && series.startsWith("$catalogue ") }
    }, witnessRows = rows)
}

private val plainHeading = Regex("""[\p{L}\p{M}]+(?:[ \t]+[\p{L}\p{M}]+){1,12}""")

private fun EpisodeLabelCheck.unfamiliarHeading(row: StreamSource): Boolean {
    val member = provenMember(row) ?: return false
    if (listOfNotNull(row.title, row.quality, row.description).any { !agrees(it) }) return true
    // A bare title above the repeated member may have no season marker to check.
    // Use it only to break a tie, never to reject a row or replace its audio labels.
    val text = row.description ?: return false
    val line = text.substringBefore('\n').trim()
    return text.substringAfter('\n', "").trim() == member && plainHeading.matches(line) &&
        !SourceTitleMatch.normalized(member).startsWith(SourceTitleMatch.normalized(line) + " ") &&
        WatchedRelease.reportedLanguage(row) == null
}

/** Only current, admitted rows enter here. A server version is selected exclusively by its own resolver. */
internal fun continueWatchingSources(
    remembered: StreamSource?, best: StreamSource?, ranked: List<StreamSource>, floor: Int?, episode: Episode? = null,
    rememberedDebridHash: String? = null, requireRemembered: Boolean = false, episodeCheck: EpisodeLabelCheck? = null,
): List<StreamSource> {
    val candidates = when {
        requireRemembered -> listOfNotNull(remembered)
        best == null -> return emptyList()
        best.isMediaServer -> listOfNotNull(remembered, best)
        else -> listOfNotNull(remembered, best) + ranked
    }
    val admitted = candidates.filter {
        // A previous instant result permits a fresh debrid lookup for that exact row only.
        // The transport and final handoff still reject peer playback on a cache miss.
        val debridMatch = it === remembered && !rememberedDebridHash.isNullOrBlank() &&
            it.infoHash.equals(rememberedDebridHash, ignoreCase = true)
        val check = episodeCheck?.forSource(it)
        if (check?.permitsCaption(it) == false || !episode.acceptsLabel(it.filename, floor, check)) return@filter false
        val member = check?.provenMember(it)
        it.isFeatureCandidate && (it.vortxProvider == null && !it.isMediaServer || it == best && it.isMediaServer) &&
            it.externalUrl == null && it.ytId == null && (debridMatch || !StreamRanking.isPeerToPeer(it)) &&
            episode.acceptsLabel(it.title, check = check, member = member) &&
            (check == null || episode.acceptsLabel(it.quality, check = check, member = member)) &&
            episode.acceptsLabel(it.description, check = check, member = member) &&
            episode.acceptsLink(it.url, floor, check) &&
            (check == null || it.usenetUrls.all { link -> episode.acceptsLink(link, floor, check) }) &&
            StreamRanking.meetsQualityFloor(it, floor)
    }.distinctBy { it.nativePlaybackToken ?: it.id }
    if (episodeCheck == null || remembered != null || admitted.size < 2) return admitted
    // A display heading can describe a collection. Prefer the same file without an
    // unrelated heading, without moving another release or another installation.
    val result = admitted.toMutableList()
    val copies = admitted.indices.groupBy { index ->
        val row = admitted[index]
        Triple(row.sourceInstallation, row.addon, row.filename)
    }
    for ((key, slots) in copies) {
        if (slots.size < 2 || key.first == null || key.third == null) continue
        val ordered = slots.map(admitted::get).sortedBy { episodeCheck.forSource(it).unfamiliarHeading(it) }
        slots.forEachIndexed { i, slot -> result[slot] = ordered[i] }
    }
    return result
}

/** Order already admitted, current rows only. A resume or another installation cannot use this hint. */
internal fun List<StreamSource>.orderedForUpNext(
    prior: LastStreamStore.Record?, origin: String?, target: Episode?, groups: List<StreamGroup>,
    profile: String, prefs: SourcePrefsSnapshot, pinned: Boolean, seasonYear: Int? = null,
): List<StreamSource> {
    if (origin == null || target == null || origin == target.id ||
        prior == null || prior.mediaType != MediaType.SERIES || prior.videoKey == null ||
        !prior.sameVideo(origin) || prior.sameVideo(target.id)) return this
    if (prior.installation == null || groups.count { LastStreamStore.installationKey(it, profile) == prior.installation } != 1)
        return this
    val keepOrder = pinned || prefs.useAddonOrder || prefs.preferTerms.isNotEmpty() ||
        prefs.avoidBehavior == "rank" && prefs.keywordFilterActive
    val rankLanguage = prior.dialogue ?: prior.format?.rankingLanguage?.takeUnless { prefs.preferredAudioOnly || keepOrder }
    if (prior.editionKey == null) {
        if (prior.format?.rankingTeam == null) return this
        if (keepOrder) return if (!prefs.preferredAudioOnly) this else filter {
            WatchedRelease.upNextAudioRank(it, null, target.title, prefs) != null
        }
        return mapNotNull { row ->
            val voice = WatchedRelease.upNextAudioRank(row, rankLanguage, target.title, prefs) ?: return@mapNotNull null
            val matching = prior.ranksWithTeam(row, groups, profile, target.season, target.episode)
            val picture = prior.format.picture?.let { StreamRanking.episodePicture(row.filename)?.changesFrom(it) }
            // Preserve all three audio ranks. At most two picture attributes can differ.
            row to if (matching) 3 * voice + (picture ?: 0) else 9 + voice
        }.sortedBy { it.second }.map { it.first }
    }
    val hint = prior.withUpNextFormat(this, groups, profile, target.season, target.episode)
    val team = mutableMapOf<StreamSource, Int>()
    val ranked = mapNotNull { row ->
        val match = hint.upNextMatch(row, groups, profile, target.season, target.episode, seasonYear)
        if (match == LastStreamStore.UpNextMatch.CONFLICT) return@mapNotNull null
        val preferred = if (match == LastStreamStore.UpNextMatch.TEAM) rankLanguage else prior.dialogue
        val voice = WatchedRelease.upNextAudioRank(row, preferred, target.title, prefs) ?: return@mapNotNull null
        // A fitting or unlabelled copy of the saved format comes before the
        // watched team's other audio. Keep that team as the first fallback.
        if (voice == 2 && match != LastStreamStore.UpNextMatch.TEAM) return@mapNotNull null
        if (match == LastStreamStore.UpNextMatch.TEAM) team[row] = voice
        row to when {
            keepOrder -> 0
            voice == 2 -> 4
            match == LastStreamStore.UpNextMatch.TEAM -> voice
            match == LastStreamStore.UpNextMatch.FORMAT -> 2 + voice
            else -> 5
        }
    }.sortedBy { it.second }.map { it.first }
    return WatchedRelease.preferPicture(ranked, prior.format?.picture, prefs, pinned, team::get)
}
