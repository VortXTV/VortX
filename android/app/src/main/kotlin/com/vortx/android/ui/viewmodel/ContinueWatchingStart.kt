package com.vortx.android.ui.viewmodel

import com.vortx.android.debrid.DebridResolver
import com.vortx.android.engine.SourceTitleMatch
import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.WatchedRelease
import com.vortx.android.engine.WatchedRelease.Companion.EpisodeLabelCheck
import com.vortx.android.engine.automaticEpisode
import com.vortx.android.engine.automaticSuccessor
import com.vortx.android.home.currentContinueWatchingPosition
import com.vortx.android.home.matchesContinueWatchingTarget
import com.vortx.android.home.validContinueWatchingPosition
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.playbackAudioLanguage
import com.vortx.android.player.warm.NextVideoBuffer
import com.vortx.android.player.warm.episodeFileClaim
import com.vortx.android.player.warm.episodeLabelAgrees
import com.vortx.android.player.warm.episodePathLabels
import com.vortx.android.player.warm.episodeQuery
import com.vortx.android.player.warm.episodeRouteLabel
import com.vortx.android.player.warm.mediaExtensions
import com.vortx.android.player.warm.namedFileFields
import com.vortx.android.player.warm.withoutMemberCredit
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
    previousOffsetMs: Long? = null,
): ContinueWatchingStart? {
    val position = item.currentContinueWatchingPosition() ?: return null
    return checkedContinueWatchingStart(item, position, detail, selected, nowMs, previousOffsetMs)
}

internal fun MetaItem.continueWatchingHistory(detail: MetaDetail): Set<String> {
    val origin = preferredEpisode?.takeIf { it.upNext }?.videoIdentity ?: return detail.watchedVideoIds
    return continueWatchingAdmission?.localPress?.watchedForUpNext(origin, detail.watchedVideoIds) ?: detail.watchedVideoIds
}

private fun checkedContinueWatchingStart(
    item: MetaItem, position: MetaItem, detail: MetaDetail, selected: String?, nowMs: Long, previousOffsetMs: Long? = null,
): ContinueWatchingStart? {
    if (item.id.isBlank() || item.id != detail.id || item.type != detail.type || detail.hasEpisodeChoices ||
        item.continueWatchingUnavailableMessage != null || !position.matchesContinueWatchingTarget(item) ||
        !item.validContinueWatchingPosition() || !position.validContinueWatchingPosition()) return null
    val press = item.continueWatchingAdmission?.localPress
    val lib = detail.libraryItem
    if (lib?.id != null && lib.id != item.id || lib?.timeOffsetMs?.let { it < 0L } == true) return null
    val offset = position.resumeSeconds?.let { (it * 1000).roundToLong() }
    val hint = item.preferredEpisode
    val target = when (item.type) {
        MediaType.MOVIE -> {
            if (selected != null || item.watched || press == null && lib?.flaggedWatched == 1 || hint != null || lib?.videoId?.let {
                    it != item.id && it != detail.movieVideoId
                } == true) return null
            null
        }
        MediaType.SERIES -> {
            val episode = detail.automaticEpisode(selected) ?: return null
            if (!episode.mayAutoAdvance(nowMs) || press == null && episode.id in detail.watchedVideoIds) return null
            // Equal offsets cannot identify an episode that the rendered card did not name.
            val origin = detail.automaticEpisode(hint?.videoIdentity) ?: return null
            if (hint == null || hint.season != origin.season || hint.episode != origin.episode) return null
            if (press == null && lib?.videoId != null && lib.videoId != origin.id) return null
            if (hint.upNext) {
                val watched = item.continueWatchingHistory(detail)
                if (origin.id !in watched || (offset ?: 0) != 0L || press == null && (lib?.timeOffsetMs ?: 0) != 0L)
                    return null
                var next = origin
                do {
                    next = automaticSuccessor(detail.videos, next.id, nowMs) ?: return null
                    if (detail.automaticEpisode(next.id) == null) return null
                } while (next.id in watched)
                if (next != episode || press?.acceptsSuccessor(episode) == false) return null
                return ContinueWatchingStart(episode, 0L)
            }
            if (episode != origin) return null
            episode
        }
        else -> return null
    }
    // A finished movie or the next episode's clock and duration cannot override this press.
    val progress = lib?.takeUnless { press != null && (if (target == null)
        it.flaggedWatched == 1 || it.isWatched else it.videoId != target.id || target.id in detail.watchedVideoIds) }
    val current = progress?.timeOffsetMs?.takeIf { it > 0 && (target == null || progress.videoId == target.id) }
    // Before Select, detail and the rail must agree on a known clock. An accepted
    // local press keeps its position even when this same video progresses elsewhere.
    if (press == null && offset != null && current != null && offset != current &&
        current != item.resumeSeconds?.let { (it * 1000).roundToLong() } && current != previousOffsetMs) return null
    val start = offset ?: current ?: return null
    if (progress != null && progress.durationMs > 0L && start >= progress.durationMs) return null
    if (start == 0L && (position.continueWatchingActivityAtMillis == null || (position.progress ?: 0f) > 0f)) return null
    return ContinueWatchingStart(target, start)
}

/** A cached inventory may scope a fresh lookup, never invent an episode from a card.
 * Both ends of an Up Next transition must be canonical and independently confirmed. */
internal fun cachedContinueEpisode(item: MetaItem, detail: MetaDetail, position: MetaItem = item): Episode? {
    if (item.type != MediaType.SERIES || item.liveEvidence || detail.liveEvidence || detail.hasEpisodeChoices) return null
    val lib = detail.libraryItem ?: return null
    val hint = item.preferredEpisode ?: return null
    val pressed = item.continueWatchingAdmission?.localPress != null
    if (lib.id != item.id || hint.videoIdentity == null || !pressed && lib.videoId != hint.videoIdentity ||
        hint.videoIdentity != CanonicalContentIdentity.imdb(item.id, hint.season, hint.episode)) return null
    val target = detailEpisodeTargetForRoute(detail.videos, hint, null, item.continueWatchingHistory(detail)) ?: return null
    if (target.id != CanonicalContentIdentity.imdb(item.id, target.season, target.episode)) return null
    val checked = checkedContinueWatchingStart(item, position, detail, target.id, System.currentTimeMillis()) ?: return null
    return checked.episode?.takeIf {
        pressed || checked.offsetMs == lib.timeOffsetMs || item.resumeSeconds?.let { (it * 1000).roundToLong() } == lib.timeOffsetMs
    }
}

/** Bring the existing manual source list into view only for the captured title and verified episode. */
internal fun continueSourceTarget(
    admission: com.vortx.android.home.ContinueWatchingAdmission?, detail: MetaDetail, selected: String?,
): Boolean {
    val card = admission?.sourceChoice ?: return false
    return admission.canStart() && continueWatchingStart(card, detail, selected) != null
}

/** A local press owns its target through progress changes. Selection and inventory still have to match. */
internal fun MetaDetail.sameContinueWatchingDetail(live: MetaDetail?, pressed: Boolean = false): Boolean {
    if (this === live) return true
    if (live == null || hasEpisodeChoices || live.hasEpisodeChoices || videos !== live.videos) return false
    if (pressed) return libraryItem?.id == live.libraryItem?.id && libraryItem?.removed == live.libraryItem?.removed &&
        libraryItem?.temp == live.libraryItem?.temp && copy(libraryItem = live.libraryItem, watchedVideoIds = live.watchedVideoIds) == live
    val prior = libraryItem ?: return false
    val current = live.libraryItem ?: return false
    return prior.copy(timeOffsetMs = current.timeOffsetMs, durationMs = current.durationMs) == current &&
        copy(libraryItem = current) == live
}

internal fun ContinueWatchingStart.delivery(playable: Playable, server: Boolean): Playable? {
    if (server && !continueWatchingPositionMatches(offsetMs, playable.startPositionMs)) return null
    return if (offsetMs == playable.startPositionMs) playable else playable.copy(startPositionMs = offsetMs)
}

/** The file/edition resolver owns its position. A title clock alone cannot authorize a different cut. */
internal fun continueWatchingPositionMatches(expected: Long, resolved: Long): Boolean = expected >= 0 && expected == resolved

private val extraFile = Regex("""(?i)(?<![\p{L}\p{N}])(?:samples?|trailers?|previews?|featurettes?)\d*(?![\p{L}\p{N}])""")

private val archiveFile = Regex("""(?i)[.](?:zip|rar|7z|r[0-9]{2}|tar|gz|bz2|xz|tgz|iso)(?:[.][0-9]+)?(?:$|[/\\])""")

/** Unmarked files use the repository's exact request. Never let an explicit contradiction override it. */
private fun Episode?.acceptsLabel(name: String?, floor: Int? = null, check: EpisodeLabelCheck? = null,
                                  member: String? = null, numbered: String? = null): Boolean {
    if (name.isNullOrBlank()) return true
    if (archiveFile.containsMatchIn(name.trim())) return false
    if (check != null && !check.repeats(name)) {
        if (member != null) return check.agreesDisplay(name, member)
        if (!check.agrees(name, numbered)) return false
        // A resolver can introduce a different release after the listing passed.
        // Apply the saved member only to this episode's own resume handoff.
        val file = check.presentedFileFor(name)
        if (file != null && name != file) {
            val leaf = name.substringAfterLast('/')
            val expected = StreamRanking.mediaFileTags(file)
            if (leaf != file && leaf.contradictsEpisode(expected, expected.height, this?.title.orEmpty())) return false
        }
    } else if (extraFile.containsMatchIn(name) || !episodeLabelAgrees(name, this?.season, this?.episode)) return false
    if (floor == null) return true
    val height = StreamRanking.mediaFileTags(name).height ?: return true
    // Ranking records 4K as 4000, file tags use the actual pixel height.
    return height >= (if (floor == 4000) 2160 else floor)
}

internal fun StreamSource.currentContinueLink(): Boolean {
    fun fresh(value: String) = value.toHttpUrlOrNull()?.let { NextVideoBuffer.expiresAt(it) }
        ?.let { it > System.currentTimeMillis() } ?: true
    return if (isUsenet) usenetUrls.all(::fresh) else url?.let(::fresh) ?: true
}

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

// A refreshed listing may move the delivery. A resolver cannot silently replace
// the selected member with an unrelated filename lacking episode or team tags.
private fun StreamSource.keepsPresentedFile(playable: Playable): Boolean {
    val file = filename ?: return false
    fun matches(leaf: String) = leaf == file || file.substringAfterLast('.', "").lowercase() !in mediaExtensions &&
        leaf.substringAfterLast('.', "").lowercase() in mediaExtensions && leaf.substringBeforeLast('.') == file
    if (playable.title.isBlank() && title.isNotBlank()) return false
    if (playable.title != title && playable.title.lineSequence().any { line ->
            val leaf = line.trim().substringAfterLast('/').substringAfterLast('\\')
            leaf.substringAfterLast('.', "").lowercase() in mediaExtensions && !matches(leaf)
        }) return false
    for (address in listOfNotNull(playable.url, playable.transportUrl)) {
        if (address == url) continue
        val link = address.toHttpUrlOrNull() ?: return false
        if (!matches(link.pathSegments.last())) return false
        for (i in 0 until link.querySize) {
            if (link.queryParameterName(i).lowercase() in namedFileFields &&
                !matches(link.queryParameterValue(i).orEmpty().substringAfterLast('/'))) return false
        }
    }
    return true
}

internal fun ContinueWatchingStart.acceptsPlayback(playable: Playable, id: String, profile: String, floor: Int?): Boolean {
    if (episodeCheck?.presentedDirectRow?.keepsPresentedFile(playable) == false) return false
    episodeCheck?.countedRow?.let { row ->
        val leaf = playable.title.trim().substringAfterLast('/')
        if (row.url != playable.url || playable.transportUrl?.let { it != row.url } == true ||
            leaf.substringAfterLast('.', "").lowercase() in mediaExtensions && leaf != row.filename) return false
    }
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
                         groups: List<StreamGroup>, profile: String, priorSeason: Int? = null,
                         wholeList: Boolean = false): EpisodeLabelCheck {
    val witness = watched?.takeIf { it.mediaId == detail.id && it.mediaType == MediaType.SERIES &&
        !it.source.isTorrent && (it.format != null || it.nextCount != null) && it.installation != null &&
        it.videoKey != null && !it.sameVideo(episode.id) }
    val rows = witness?.let { saved ->
        groups.singleOrNull { LastStreamStore.installationKey(it, profile) == saved.installation }
            ?.streams?.filter { it.addon == saved.source.addon && it.sourceInstallation != null &&
                !it.nativePlaybackToken.isNullOrBlank() && saved.allowsAlias(it) }?.toSet()
    }
    val season = priorSeason ?: witness?.mediaRef?.season
    if (rows == null) return EpisodeLabelCheck(detail, episode, priorSeason = season, wholeList = wholeList)
    val counted = if (witness.nextCount == null) emptySet() else {
        val from = detail.videos.singleOrNull { it.season == season && it.episode == witness.mediaRef?.episode &&
            witness.sameVideo(it.id) && detail.automaticEpisode(it.id) == it }
        if (from != null && automaticSuccessor(detail.videos, from.id) == episode &&
            detail.automaticEpisode(episode.id) == episode) rows.filterTo(mutableSetOf()) { witness.followsCount(it, episode) } else emptySet()
    }
    // A translated or longer title is evidence only on the installation that presented it.
    return EpisodeLabelCheck(detail, episode, remembered = witness::rememberedSeries, witnessRows = rows,
        priorSeason = season, wholeList = wholeList, countedRows = counted)
}

// A fallback track cannot replace an explicit language or add-on order.
private fun LastStreamStore.Record.resumeLanguage(prefs: SourcePrefsSnapshot, keepOrder: Boolean) =
    dialogue ?: format?.rankingLanguage?.takeIf { language ->
        !prefs.preferredAudioOnly && !keepOrder &&
            (prefs.audioLanguages.isEmpty() || prefs.audioLanguages.any { playbackAudioLanguage(it) == language })
    }

/** A settled card press prefers the same file across listings, then the same team.
 * A hidden live match on the original installation is never a missing reply. */
internal fun relistedDirectSource(
    groups: List<StreamGroup>, raw: List<StreamGroup>, saved: LastStreamStore.Record, profile: String,
    detail: MetaDetail, episode: Episode?, prefs: SourcePrefsSnapshot, floor: Int?,
): StreamSource? {
    val prior = saved.installation ?: return null
    if (saved.mediaId != detail.id || saved.mediaType != detail.type || !saved.sameVideo(episode?.id ?: detail.id) ||
        (episode == null && saved.movieMember == null) || (episode != null &&
            (saved.episodeMember == null || saved.mediaRef?.season != episode.season || saved.mediaRef.episode != episode.episode)))
        return null
    val installations = raw.groupBy { LastStreamStore.installationKey(it, profile) }
    val original = installations[prior].orEmpty()
    if (original.size > 1 || original.any { group -> group.streams.any { row ->
        row.currentContinueLink() && (saved.sameFile(row) || saved.samePresentedMember(row) ||
            saved.sameMovieMember(row, onPress = true) || saved.sameDirectMember(row))
    } }) return null
    val tokens = raw.asSequence().flatMap { it.streams.asSequence() }.mapNotNull { it.nativePlaybackToken }
        .groupingBy { it }.eachCount()
    val addresses = raw.asSequence().flatMap { it.streams.asSequence() }.mapNotNull { it.url }
        .groupingBy { it }.eachCount()
    val language = if (prefs.useAddonOrder) saved.dialogue else saved.dialogue ?: saved.format?.rankingLanguage
    var chosen: StreamSource? = null
    var rank = Int.MAX_VALUE
    var formatRank = Int.MAX_VALUE
    val year = SourceTitleMatch.year(detail.releaseInfo)
    for (shown in groups) {
        val key = LastStreamStore.installationKey(shown, profile) ?: continue
        if (!shown.base.startsWith("https://")) continue
        val group = installations[key]?.singleOrNull() ?: continue
        if (group.base != shown.base || raw.count { it.base == shown.base } != 1) continue
        val published = group.streams.associateBy { it.nativePlaybackToken }
        for (row in shown.streams) {
            val token = row.nativePlaybackToken ?: continue
            if (tokens[token] != 1 || published[token] != row || addresses[row.url] != 1 ||
                !row.currentContinueLink()) continue
            val copy = saved.relistedCopyRank(row, key == prior, prefs.isKids, detail.name, year) ?: continue
            val check = if (episode == null) null else resumeFileLabels(detail, episode, saved, row, false) ?: continue
            if (check != null && copy.release > 0 && !check.confirmedEdition(row, saved.format?.year ?: saved.mediaRef?.year))
                continue
            val voice = if (episode != null) WatchedRelease.upNextAudioRank(row, language, episode, prefs)
                else WatchedRelease.upNextAudioRank(row, language, detail.name, prefs)
            if (voice == null || copy.release > 0 && voice >= 2) continue
            val preference = copy.release * 3 + voice
            if (preference > rank || preference == rank && copy.format >= formatRank ||
                continueWatchingSources(row, null, emptyList(), floor, episode,
                    requireRemembered = true, episodeCheck = check).isEmpty()) continue
            chosen = row
            rank = preference
            formatRank = copy.format
            if (rank == 0) return row
        }
    }
    return chosen
}

/** A half-watched file may use a different episode count. The installed record must
 * reproduce that file, and the player must still open this exact current delivery. */
internal fun sameFileResumeLabels(
    detail: MetaDetail, episode: Episode, saved: LastStreamStore.Record, row: StreamSource,
    groups: List<StreamGroup>, profile: String,
): EpisodeLabelCheck? {
    val name = row.filename?.takeUnless { it.isBlank() } ?: return null
    val link = row.url?.toHttpUrlOrNull() ?: return null
    val ref = saved.mediaRef ?: return null
    if (!ref.isSeries || ref.season != episode.season || ref.episode != episode.episode ||
        detail.type != MediaType.SERIES || saved.mediaType != detail.type || saved.mediaId != detail.id ||
        saved.videoKey == null || !saved.sameVideo(episode.id) || detail.automaticEpisode(episode.id) != episode ||
        saved.installation == null || saved.debridService != null || row.sourceInstallation == null ||
        row.nativePlaybackToken.isNullOrBlank() || row.liveEvidence || row.isTorrent || row.isUsenet ||
        row.infoHash != null || row.fileIdx != null || row.fileMustInclude != null || row.requestHeaders.isNotEmpty() ||
        row.communityJsTransport || !row.currentContinueLink() || !saved.allowsAlias(row) ||
        LastStreamStore.episodeContainerFor(row) == null || !saved.sameFile(row)) return null
    val group = groups.singleOrNull { LastStreamStore.installationKey(it, profile) == saved.installation } ?: return null
    if (row !in group.streams) return null
    // The release digest binds the delivery, but only a file digest or a named
    // delivery can also vouch for a separately supplied spelling of the file.
    if (saved.fileKey == null && !saved.repeatsEpisodeText(row)) return null
    val leaf = link.pathSegments.last()
    val bound = saved.fileKey != null || leaf == name
    if (!bound && leaf.substringAfterLast('.', "").lowercase() in mediaExtensions) return null
    val agrees = episodeLabelAgrees(name, episode.season, episode.episode)
    val own = agrees && (bound || saved.copyName != null)
    return EpisodeLabelCheck(detail, episode, watched = if (own) WatchedRelease.presentedTitle(name) else null,
        witnessRows = setOf(row), priorSeason = episode.season, presentedFile = name,
        countedRow = row.takeIf { bound && !agrees }, watchedListing = row.takeIf { own })
}

/** A refreshed member is still the saved file. Its new labels and resolved link
 * must agree independently, and may use just that file's witnessed spelling. */
internal fun resumeLabels(
    detail: MetaDetail, episode: Episode, saved: LastStreamStore.Record, row: StreamSource,
    groups: List<StreamGroup>, profile: String,
): EpisodeLabelCheck? {
    if (saved.mediaType != MediaType.SERIES || saved.mediaId != detail.id || saved.installation == null ||
        saved.videoKey == null || !saved.sameVideo(episode.id) || !saved.samePresentedMember(row)) return null
    val group = groups.singleOrNull { LastStreamStore.installationKey(it, profile) == saved.installation } ?: return null
    if (row !in group.streams || !saved.allowsAlias(row) || saved.mediaRef?.season != episode.season ||
        saved.mediaRef.episode != episode.episode) return null
    return resumeFileLabels(detail, episode, saved, row, true)
}

internal fun resumeFileLabels(detail: MetaDetail, episode: Episode, saved: LastStreamStore.Record,
    row: StreamSource, sameInstallation: Boolean): EpisodeLabelCheck? {
    val check = if (sameInstallation) EpisodeLabelCheck(detail, episode,
        remembered = saved::rememberedSeries, witnessRows = setOf(row),
        priorSeason = episode.season, presentedFile = row.filename,
        countedRow = row.takeIf { saved.nextCount != null && saved.samePresentedMember(it) })
    else EpisodeLabelCheck(detail, episode, witnessRows = setOf(row), presentedFile = row.filename)
    // The same file may carry a translated heading already seen at playback.
    // New display claims must stand on their own, even on an opaque delivery.
    val old = saved.source
    val file = StreamRanking.mediaFileTags(row.filename.orEmpty())
    val height = file.height ?: saved.format?.height ?: StreamRanking.knownResolution(old)?.let { if (it == 4000) 2160 else it }
    val year = SourceTitleMatch.year(detail.releaseInfo) ?: saved.mediaRef?.year
    val catalogue = SourceTitleMatch.normalized(detail.name)
    fun changed(text: String?, prior: String?) = text != null && (!sameInstallation || text != prior) && text.lineSequence().any { line ->
        if (sameInstallation && line in prior.orEmpty().lineSequence()) return@any false
        val label = SourceTitleMatch.normalized(line)
        val date = label.removePrefix("$catalogue ").toIntOrNull()?.takeIf { it in 1900..2099 }
        !check.agrees(line, row.filename) ||
            label != catalogue && line.contradictsEpisode(file, height, episode.title, catalogue) ||
            year != null && date != null && date != year && date != check.seasonYear && date != saved.format?.year
    }
    if (changed(row.title, old.title) || changed(row.quality, old.quality) || changed(row.description, old.description))
        return null
    return check
}

private fun String.contradictsEpisode(
    file: StreamRanking.EpisodeFile, height: Int?, caption: String, catalogue: String? = null,
): Boolean {
    val tags = StreamRanking.mediaFileTags(this)
    if (height != null && tags.height != null && tags.height != height ||
        file.team != null && tags.team != null && file.team != tags.team ||
        file.grade != null && tags.grade != null && file.grade != tags.grade) return true
    val label = SourceTitleMatch.normalized(this)
    val title = SourceTitleMatch.normalized(caption)
    val claim = if (catalogue == null) label else label.removePrefix("$catalogue ")
    return label != title && resumedSupplement.containsMatchIn(claim.removeSuffix(" $title"))
}

private val standaloneFilm = Regex("""(?:^| )(?:movie|film)(?: |$)""")
private val resumedSupplement = Regex("""(?:^| )(?:recaps?|extras?|bonus|promos?)(?: |$)""")
private val plainHeading = Regex("""[\p{L}\p{M}]+(?: [\p{L}\p{M}]+){1,12}(?: [0-9]{1,4})?""")

private fun EpisodeLabelCheck.unfamiliarHeading(row: StreamSource): Boolean {
    val member = provenMember(row) ?: return false
    if (listOfNotNull(row.title, row.quality, row.description).any { !agrees(it) }) return true
    // A bare title above the repeated member may have no season marker to check.
    // Use it only to break a tie, never to reject a row or replace its audio labels.
    val text = row.description ?: return false
    val line = SourceTitleMatch.normalized(text.substringBefore('\n'))
    return text.substringAfter('\n', "").trim() == member && plainHeading.matches(line) &&
        !SourceTitleMatch.normalized(member).startsWith("$line ") &&
        WatchedRelease.reportedLanguage(row) == null
}

/** Only current, admitted rows enter here. A server version is selected exclusively by its own resolver. */
internal fun continueWatchingSources(
    remembered: StreamSource?, best: StreamSource?, ranked: List<StreamSource>, floor: Int?, episode: Episode? = null,
    rememberedDebridHash: String? = null, requireRemembered: Boolean = false, episodeCheck: EpisodeLabelCheck? = null,
    keepOrder: Boolean = false,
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
        val file = it.filename
        if (!requireRemembered && episode != null && file != null &&
            standaloneFilm.containsMatchIn(SourceTitleMatch.normalized(file)) &&
            episodeFileClaim(file, DebridResolver.Episode(episode.season, episode.episode)) == null) return@filter false
        val member = check?.provenMember(it)
        // A plain numbered file can supply a missing region on a matching
        // season heading, without granting the broader display-title exception.
        val numbered = member ?: check?.numberedMember(it)
        val exact = check?.countedRow?.filename
        val description = if (exact == null) it.description else it.description?.lineSequence()?.joinToString("\n") { line ->
            if (line == "📄 $exact" || line == "📂 $exact") exact else line
        }
        it.isFeatureCandidate && (it.vortxProvider == null && !it.isMediaServer || it == best && it.isMediaServer) &&
            it.externalUrl == null && it.ytId == null && (debridMatch || !StreamRanking.isPeerToPeer(it)) &&
            episode.acceptsLabel(it.title, check = check, member = member, numbered = numbered) &&
            (check == null || episode.acceptsLabel(it.quality, check = check, member = member, numbered = numbered)) &&
            episode.acceptsLabel(description, check = check, member = member, numbered = numbered) &&
            episode.acceptsLink(it.url, floor, check) &&
            (check == null || it.usenetUrls.all { link -> episode.acceptsLink(link, floor, check) }) &&
            StreamRanking.meetsQualityFloor(it, floor)
    }.distinctBy { it.nativePlaybackToken ?: it.id }
    if (keepOrder || episodeCheck == null || remembered != null || admitted.size < 2) return admitted
    // A display heading can describe a collection. Prefer the same file without an
    // unrelated heading, without moving another release or another installation.
    val result = admitted.toMutableList()
    val copies = admitted.indices.groupBy { index ->
        val row = admitted[index]
        Triple(row.sourceInstallation, row.addon, row.filename)
    }
    for ((key, slots) in copies) {
        if (slots.size < 2 || key.first == null || key.third == null) continue
        val rows = slots.map(admitted::get)
        val service = WatchedRelease.aliasService(rows.first()) ?: continue
        val cache = WatchedRelease.cacheRank(rows.first())
        if (rows.any { WatchedRelease.aliasService(it) != service || WatchedRelease.cacheRank(it) != cache }) continue
        val sizes = rows.mapNotNull(StreamRanking::episodeSizeBytes)
        // Unknown sizes tie each other, never a known size. Allow rounding in an otherwise equal listing.
        if (sizes.isNotEmpty() && (sizes.size != rows.size || sizes.min() < sizes.max() - sizes.max() / 10)) continue
        val ordered = rows.sortedBy { episodeCheck.forSource(it).unfamiliarHeading(it) }
        slots.forEachIndexed { i, slot -> result[slot] = ordered[i] }
    }
    return result
}

private class UpNextChoice(
    val row: StreamSource, val matching: Boolean, val voice: Int, val priority: Int, val picture: Int,
    val catalogue: Boolean, val supplement: Boolean, val height: Int?, val alternative: Boolean,
) {
    val bytes = StreamRanking.episodeSizeBytes(row)
    val cache = WatchedRelease.cacheRank(row)
}

/** The record comes from this viewer's current card. A different provider may order its
 * own admitted rows by that evidence, never borrow a file, service or playback grant. */
private fun List<StreamSource>.wholeListOrder(
    prior: LastStreamStore.Record?, target: Episode, groups: List<StreamGroup>, profile: String,
    prefs: SourcePrefsSnapshot, labels: EpisodeLabelCheck, ordinary: (List<StreamSource>) -> List<StreamSource>,
): List<StreamSource> {
    val original = prior?.installation?.let { key -> groups.filter { LastStreamStore.installationKey(it, profile) == key } }
    val missing = original != null && (original.isEmpty() || original.singleOrNull()?.streams?.isEmpty() == true)
    val heard = prior?.dialogue ?: prior?.format?.rankingLanguage
    val installed = groups.filter { LastStreamStore.installationKey(it, profile) != null }
        .flatMap { it.streams }.toHashSet()
    class Choice(val row: StreamSource, val unsure: Boolean, val step: Int, val voice: Int, val sameHeight: Boolean)
    val choices = mapNotNull { row ->
        val alternate = labels.forSource(row).alternate
        if (!alternate && !missing) return@mapNotNull Choice(row, false, 3, 0, false)
        if (row !in installed || row.nativePlaybackToken.isNullOrBlank() || row.sourceInstallation == null)
            return@mapNotNull if (alternate) null else Choice(row, false, 3, 1, false)
        val voice = WatchedRelease.upNextAudioRank(row, heard, target, prefs) ?: return@mapNotNull null
        val name = WatchedRelease.presentedName(row, target.season, target.episode)
            ?: WatchedRelease.debridTeamName(row, target.season, target.episode)
        val familiar = name != null && prior?.rememberedSeries(name.series, name.country, name.year?.let { it..it }) == true &&
            name.year == prior.format?.year
        val team = name != null && prior?.fallbackTeam(name, row) == true
        // A known dub is a last resort only within the watched team. The viewer's
        // configured language remains eligible even if the last file played another track.
        if (!team && voice == 2 && WatchedRelease.upNextAudioRank(row, null, target, prefs) != 0)
            return@mapNotNull null
        val group = !row.bingeGroup.isNullOrBlank() && row.bingeGroup == prior?.source?.bingeGroup
        val step = when {
            team && group -> 0
            team -> 1
            group -> 2
            else -> 3
        }
        val height = prior?.format?.height
        Choice(row, alternate && !familiar, step, voice, height != null && StreamRanking.episodeFile(row).height == height)
    }
    val (sure, unsure) = choices.partition { !it.unsure }
    // Only the watched team or group gets a same-height tie break. Stable sorting
    // preserves the original source ranking within each bucket.
    val order = compareBy<Choice> { it.voice == 2 }.thenBy { it.step }.thenBy { it.voice }
        .thenByDescending { it.step < 3 && it.sameHeight }
    val first = if (missing) sure.sortedWith(order).map { it.row } else ordinary(sure.map { it.row })
    return first + unsure.sortedWith(order).map { it.row }
}

/** Order already admitted, current rows only. A resume cannot use this hint. */
internal fun List<StreamSource>.orderedForUpNext(
    prior: LastStreamStore.Record?, origin: String?, target: Episode?, groups: List<StreamGroup>,
    profile: String, prefs: SourcePrefsSnapshot, pinned: Boolean, seasonYear: Int? = null, catalogue: String? = null,
    replyLabels: EpisodeLabelCheck? = null,
): List<StreamSource> {
    if (origin == null || target == null || origin == target.id || prior != null &&
        (prior.mediaType != MediaType.SERIES || prior.videoKey == null || !prior.sameVideo(origin) || prior.sameVideo(target.id)))
        return this
    if (replyLabels != null && !pinned && !prefs.useAddonOrder) {
        return wholeListOrder(prior, target, groups, profile, prefs, replyLabels) {
            it.orderedForUpNext(prior, origin, target, groups, profile, prefs, pinned, seasonYear, catalogue)
        }
    }
    if (prior == null) return this
    if (prior.installation == null || groups.count { LastStreamStore.installationKey(it, profile) == prior.installation } != 1)
        return this
    val keepOrder = pinned || prefs.useAddonOrder
    val teamOnly = prior.editionKey == null
    if (teamOnly && prior.format?.rankingTeam == null && prior.nextCount == null) return this
    val heard = prior.format?.rankingLanguage
    val rankLanguage = prior.resumeLanguage(prefs, keepOrder)
    val hint = prior.withUpNextFormat(this, groups, profile, target.season, target.episode)
    val title = catalogue ?: prior.mediaRef?.title ?: prior.title
    // The provider receipt is an ordering hint only. Keep other installations, transports and
    // unverified rows in their existing slots. The live resolver still owns the service and file.
    // Index by position, not by source equality. A rejected dub drops its
    // own position and must not move a later file ahead of a direct link.
    val slots = if (prior.source.isTorrent) arrayOfNulls<Boolean>(size) else null
    fun place(ranked: List<StreamSource>): List<StreamSource> {
        if (slots == null) return ranked
        val replacements = ranked.iterator()
        return mapIndexedNotNull { index, row ->
            when (slots[index]) {
                null -> row
                false -> null
                true -> replacements.next()
            }
        }
    }
    // Only the catalogue-checked list has independently verified the requested episode.
    // A sparse, unverified list must not use a different service as a fallback.
    val choices = mapIndexedNotNull { index, row ->
        val namedMember = WatchedRelease.catalogueMember(row, title)
        val allowAlternate = catalogue != null && namedMember
        val match = hint.upNextMatch(row, groups, profile, target.season, target.episode, seasonYear, ranking = allowAlternate)
        if (match == LastStreamStore.UpNextMatch.CONFLICT) return@mapIndexedNotNull null
        if (teamOnly && !hint.allowsAlias(row) &&
            (!allowAlternate || !hint.cachedAlternative(row))) return@mapIndexedNotNull null
        val matching = if (prior.nextCount != null) {
            groups.any { row in it.streams && LastStreamStore.installationKey(it, profile) == prior.installation } &&
                prior.followsCount(row, target)
        } else if (slots != null) {
            val same = hint.teamMatch(row, groups, profile, target.season, target.episode) ?: return@mapIndexedNotNull null
            slots[index] = false
            same
        } else if (teamOnly) hint.teamMatch(row, groups, profile, target.season, target.episode, ranking = allowAlternate) == true
            else match == LastStreamStore.UpNextMatch.TEAM
        val voice = WatchedRelease.upNextAudioRank(row, rankLanguage, target, prefs) ?: return@mapIndexedNotNull null
        // A previously heard dub remains usable after the configured languages
        // and unlabelled copies. It never admits a third language on a different team.
        val heardDub = voice == 2 && heard != null && WatchedRelease.upNextAudioRank(row, heard, target, prefs) == 0
        if (!matching && voice == 2 && !heardDub && WatchedRelease.upNextAudioRank(row, null, target, prefs) != 0)
            return@mapIndexedNotNull null
        slots?.set(index, true)
        val priority = when {
            matching && voice == 2 -> if (heardDub) 4 else 6
            matching -> WatchedRelease.releasePreference(true, voice)
            teamOnly || match == LastStreamStore.UpNextMatch.FORMAT ->
                if (voice == 2) 5 else WatchedRelease.releasePreference(false, voice)
            else -> 7
        }
        val picture = if (teamOnly && matching) prior.format?.picture?.let {
            StreamRanking.episodePicture(row.filename)?.changesFrom(it)
        } else null
        UpNextChoice(row, matching, voice, priority, picture ?: 0,
            namedMember || matching && prior.nextCount != null, WatchedRelease.supplement(row, target.title),
            StreamRanking.episodeFile(row).height, hint.cachedAlternative(row))
    }
    if (pinned || choices.size < 2) return place(choices.map { it.row })
    val watched = StreamRanking.episodeSizeBytes(prior.source)
    val atHeight = choices.groupBy { it.height }
    val largest = atHeight.mapValues { (_, rows) -> rows.maxOf { it.bytes ?: 0L } }
    val available = atHeight.mapValues { (_, rows) -> rows.maxOf { if (it.cache == 0) it.bytes ?: 0L else 0L } }
    fun short(copy: UpNextChoice): Boolean {
        val size = copy.bytes ?: return false
        val peer = largest[copy.height] ?: 0L
        val previous = watched?.takeIf { copy.height == hint.format?.height }
        // A download-only remux is not evidence the smaller cached encode
        // is a clip. Continue to check tiny files and explicit supplements.
        val comparable = if (copy.cache == 0 && size >= WatchedRelease.SHORT_VIDEO_BYTES)
            available[copy.height] ?: 0L else peer
        return WatchedRelease.shortEpisode(size, previous, comparable, copy.matching)
    }
    // A longer learned name can be a season subtitle or a different show. Only
    // the same team on the same installation can resolve that tie. A translated
    // title does not lose its place to an unrelated catalogue spelling.
    val prefix = SourceTitleMatch.normalized(title) + " "
    val longer = choices.filter {
        it.matching && !it.catalogue && it.row.filename?.withoutMemberCredit()?.let { name ->
            SourceTitleMatch.normalized(name).startsWith(prefix)
        } == true
    }.distinctBy {
        Triple(it.row.sourceInstallation, StreamRanking.episodeFile(it.row), WatchedRelease.aliasService(it.row) to it.voice)
    }
    val plain = if (longer.isEmpty()) emptySet() else choices.filter { choice ->
        choice.catalogue && choice.voice < 2 && longer.any {
            choice.voice <= it.voice && WatchedRelease.samePickedTeam(it.row, choice.row)
        }
    }.toSet()
    val firstHeight = choices.first().height?.takeIf { teamOnly && hint.format?.height == null }
    // A cache hit cannot turn a recap or a short clip into the episode.
    // Keep the existing order within each group, including when only extras remain.
    val ordered = choices.sortedWith(WatchedRelease.memberOrder<UpNextChoice>(
        clip = { it.supplement }, short = ::short,
        preference = { when {
            keepOrder -> 0
            it.matching && firstHeight != null && it.height != null && it.height < firstHeight -> 7
            it in plain -> it.voice
            else -> it.priority
        } },
        unavailable = { !keepOrder && it.cache > 0 },
        picture = { if (keepOrder) 0 else it.picture },
    ).thenBy { !keepOrder && it.matching && firstHeight != null && it.height != null && it.height < firstHeight }
        .thenByDescending { !keepOrder && it in plain }.thenBy { !keepOrder && it.alternative }
        .thenByDescending { !keepOrder && it.matching && prior.matchesCountTeam(it.row) })
    val ranked = ordered.map { it.row }
    if (teamOnly || keepOrder) return place(ranked)
    val team = ordered.filter { it.matching && !it.supplement && !short(it) }.associate { it.row to it.voice }
    return WatchedRelease.preferPicture(ranked, prior.format?.picture, prefs, pinned, team::get)
}
