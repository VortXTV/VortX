package com.vortx.android.model

import com.vortx.android.foryou.ForYouEra
import com.vortx.android.foryou.ForYouGenre
import com.vortx.android.foryou.ForYouInterests
import com.vortx.android.home.GroupPreview
import com.vortx.android.home.HomeProjection
import java.time.Clock
import java.time.LocalDate
import java.time.Year
import java.util.Locale

internal enum class DiscoverMood(val genres: Set<ForYouGenre>) {
    UPBEAT(setOf(ForYouGenre.COMEDY, ForYouGenre.FAMILY)),
    TENSE(setOf(ForYouGenre.THRILLER, ForYouGenre.MYSTERY)),
    IMAGINATIVE(setOf(ForYouGenre.FANTASY, ForYouGenre.SCIFI)),
    HEARTFELT(setOf(ForYouGenre.ROMANCE, ForYouGenre.DRAMA)),
}

/** These are literal presets. Selecting one creates the same editable draft as selecting its chips. */
internal enum class DiscoverShortcut(val query: DiscoverQuery) {
    LIGHT_MOVIE(DiscoverQuery(refinement = DiscoverRefinement(
        taste = DiscoverTaste(kind = MediaType.MOVIE, mood = DiscoverMood.UPBEAT)))),
    FINISHED(DiscoverQuery(refinement = DiscoverRefinement(
        status = DiscoverStatus.ENDED, taste = DiscoverTaste(kind = MediaType.SERIES)))),
    HIGHLY_RATED_ANIME(DiscoverQuery(refinement = DiscoverRefinement(
        taste = DiscoverTaste(anime = GenreFilterState.INCLUDE, acclaimed = true)))),
    TENSE_ANTHOLOGY(DiscoverQuery(refinement = DiscoverRefinement(
        taste = DiscoverTaste(anthology = GenreFilterState.INCLUDE, mood = DiscoverMood.TENSE)))),
}

internal data class DiscoverTaste(
    val kind: MediaType? = null,
    val mood: DiscoverMood? = null,
    val acclaimed: Boolean = false,
    val anime: GenreFilterState = GenreFilterState.OFF,
    val anthology: GenreFilterState = GenreFilterState.OFF,
    val likes: Set<ForYouGenre> = emptySet(),
    val dislikes: Set<ForYouGenre> = emptySet(),
    val eras: Set<ForYouEra> = emptySet(),
) {
    private val tagsRequired = mood != null || anime != GenreFilterState.OFF || anthology != GenreFilterState.OFF ||
        likes.isNotEmpty() || dislikes.isNotEmpty()
    val activeCount = listOf(kind != null, mood != null, acclaimed, anime != GenreFilterState.OFF,
        anthology != GenreFilterState.OFF, likes.isNotEmpty(), dislikes.isNotEmpty(), eras.isNotEmpty()).count { it }
    val valid = (kind == null || kind == MediaType.MOVIE || kind == MediaType.SERIES) && dislikes.none(likes::contains)

    fun cycle(genre: ForYouGenre) = when (genre) {
        in likes -> copy(likes = likes - genre, dislikes = dislikes + genre)
        in dislikes -> copy(dislikes = dislikes - genre)
        else -> copy(likes = likes + genre)
    }

    fun matches(item: MetaItem, clock: Clock): Boolean {
        if (activeCount == 0) return true
        val facts = item.previewFacts ?: return false
        if (!valid || !facts.eligibleType || facts.restricted || kind != null && item.type != kind ||
            item.groupPreview?.sensitive != false || item.liveEvidence || !GroupPreview.publicLabel(item.name) ||
            item.genres.any { !GroupPreview.publicLabel(it) }) return false
        if (acclaimed && ((facts.votes ?: 0) < 1000 || (facts.score ?: 0.0) < 7.5)) return false
        if (eras.isNotEmpty()) {
            val year = facts.year ?: return false
            if (year !in 1801..2199 || item.year != null && item.releaseYear != year) return false
            val current = Year.now(clock).value
            if (eras.none {
                val (first, last) = it.years(current)
                year in (first ?: 1801)..(last ?: current)
            }) return false
        }
        if (!tagsRequired) return true
        if (facts.conflictingGenres) return false
        val labels = item.genres.mapTo(mutableSetOf()) { it.trim().lowercase(Locale.ROOT) } + facts.extraGenres
        if (labels.none(String::isNotBlank) && (facts.keywords.isEmpty() || likes.isNotEmpty() || dislikes.isNotEmpty() ||
            mood != null || anime == GenreFilterState.EXCLUDE || anthology == GenreFilterState.EXCLUDE)) return false
        fun accepts(tag: String, state: GenreFilterState): Boolean {
            val present = tag in labels || tag in facts.keywords
            return when (state) {
                GenreFilterState.OFF -> true
                GenreFilterState.INCLUDE -> present
                GenreFilterState.EXCLUDE -> !present
            }
        }
        if (!accepts("anime", anime) || !accepts("anthology", anthology)) return false
        if (likes.isEmpty() && dislikes.isEmpty() && mood == null) return true
        val genres = labels.mapNotNullTo(hashSetOf()) {
            when (it) {
                "sci-fi", "sci fi", "science fiction" -> ForYouGenre.SCIFI
                else -> ForYouGenre.fromKey(it)
            }
        }
        return (mood == null || genres.any(mood.genres::contains)) &&
            (likes.isEmpty() || genres.any(likes::contains)) && genres.none(dislikes::contains)
    }

    override fun toString() = "DiscoverTaste"

    companion object {
        fun from(interests: ForYouInterests) = DiscoverTaste(
            likes = interests.genreChoices.toSet(), eras = interests.eraChoices.toSet())
    }
}

internal val MetaItem.previewFacts get() = discoverFacts ?: groupPreview?.shelfFacts

/** Keep future titles out of generated rows and sharing unless the viewer asked for them. */
internal fun DiscoverQuery.permitsPublicRelease(item: MetaItem, clock: Clock): Boolean {
    if (filters.upcomingOnly || refinement.stage == DiscoverStage.ANNOUNCED ||
        refinement.status == DiscoverStatus.PLANNED || refinement.status == DiscoverStatus.PRODUCTION) return true
    val facts = item.previewFacts ?: return false
    return facts.status != DiscoverStatus.PLANNED && facts.status != DiscoverStatus.PRODUCTION &&
        facts.stage(clock) != DiscoverStage.ANNOUNCED && item.groupPreview?.earliest?.isAfter(LocalDate.now(clock)) != true
}

/** Reasons name a matched condition only. Never echo a synopsis, a private keyword or a provider label. */
internal enum class DiscoverReason {
    ACCLAIM, FINISHED, ANIME, ANTHOLOGY, MOOD, GENRE, YEAR, WORDS, VOTES, STATUS, STAGE, RUNTIME, SEASONS,
    CERTIFICATE, UPCOMING, MOVIE, SERIES,
}

internal fun DiscoverQuery.reason(item: MetaItem, clock: Clock): DiscoverReason? {
    if (activeCount == 0 || !matches(item, clock, strict = true)) return null
    val taste = refinement.taste
    return when {
        taste.acclaimed -> DiscoverReason.ACCLAIM
        refinement.status == DiscoverStatus.ENDED -> DiscoverReason.FINISHED
        taste.anime == GenreFilterState.INCLUDE -> DiscoverReason.ANIME
        taste.anthology == GenreFilterState.INCLUDE -> DiscoverReason.ANTHOLOGY
        taste.mood != null -> DiscoverReason.MOOD
        taste.likes.isNotEmpty() || taste.dislikes.isNotEmpty() || taste.anime != GenreFilterState.OFF ||
            taste.anthology != GenreFilterState.OFF || filters.includedGenres.isNotEmpty() ||
            filters.excludedGenres.isNotEmpty() -> DiscoverReason.GENRE
        taste.eras.isNotEmpty() || filters.minYear != null || filters.maxYear != null -> DiscoverReason.YEAR
        refinement.minVotes != null -> DiscoverReason.VOTES
        refinement.status != null -> DiscoverReason.STATUS
        refinement.stage != null -> DiscoverReason.STAGE
        filters.minMinutes != null || filters.maxMinutes != null -> DiscoverReason.RUNTIME
        filters.minSeasons != null || filters.maxSeasons != null -> DiscoverReason.SEASONS
        filters.ageRatings.isNotEmpty() -> DiscoverReason.CERTIFICATE
        filters.upcomingOnly -> DiscoverReason.UPCOMING
        taste.kind == MediaType.MOVIE -> DiscoverReason.MOVIE
        taste.kind == MediaType.SERIES -> DiscoverReason.SERIES
        else -> DiscoverReason.WORDS
    }
}

internal fun DiscoverDraw.sharePreview(): String = publicMatches().asSequence()
    .mapNotNull { HomeProjection.identity(it.type.id, it.id) }.joinToString("\n")
