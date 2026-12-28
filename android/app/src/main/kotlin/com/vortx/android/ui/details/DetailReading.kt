package com.vortx.android.ui.details

import com.vortx.android.catalog.FinancialsClient
import com.vortx.android.model.MovieMoney
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.roleLabel
import com.vortx.android.person.CastMember
import com.vortx.android.ratings.RatingPresentation
import com.vortx.android.ui.components.EpisodeNavigation

internal enum class DetailSection { STORY, PROVIDERS, CAST, EPISODES, RELATED }

/** Device-local display settings only. The existing episode spoiler veil always takes precedence. */
internal data class DetailPreferences(
    val hideText: Boolean = false, val hideCast: Boolean = false, val originalArt: Boolean = false,
    val sections: List<DetailSection> = DetailSection.entries,
) {
    fun synopsis(text: String?, veiled: Boolean = false) = text?.takeIf { !hideText && !veiled && it.isNotBlank() }
    fun showCredits(veiled: Boolean = false) = !hideCast && !veiled
    fun artwork(detail: MetaDetail) = detail.information?.originalBackdrop?.takeIf { originalArt && !detail.liveEvidence }

    fun move(section: DetailSection, delta: Int): DetailPreferences {
        val from = sections.indexOf(section)
        val to = from + delta
        if (from < 0 || to !in sections.indices || delta !in listOf(-1, 1)) return this
        return copy(sections = sections.toMutableList().apply { add(to, removeAt(from)) })
    }

    /** Each value counts real LazyColumn items, including optional rows that arrive asynchronously. */
    fun beforeEpisodes(story: Int, providers: Int, cast: Int, related: Int) =
        sections.takeWhile { it != DetailSection.EPISODES }.sumOf { section ->
            when (section) {
                DetailSection.STORY -> story
                DetailSection.PROVIDERS -> providers
                DetailSection.CAST -> cast
                DetailSection.RELATED -> related
                DetailSection.EPISODES -> 0
            }
        }

    fun encode() = "$hideText|$hideCast|$originalArt|" + sections.joinToString(",") { it.name }

    companion object {
        private val tvOrder = listOf(DetailSection.STORY, DetailSection.EPISODES, DetailSection.CAST,
            DetailSection.PROVIDERS, DetailSection.RELATED)
        val masked = DetailPreferences(hideText = true, hideCast = true)
        fun read(raw: String?, tv: Boolean = false): DetailPreferences {
            if (raw == null) return DetailPreferences(sections = if (tv) tvOrder else DetailSection.entries)
            if (raw.length > 100) return masked
            val parts = raw.split('|')
            if (parts.size != 4) return masked
            val sections = parts[3].split(',').mapNotNull { name -> DetailSection.entries.find { it.name == name } }
            if (sections.size != DetailSection.entries.size || sections.toSet().size != sections.size) return masked
            val parsed = DetailPreferences(parts[0] == "true", parts[1] == "true", parts[2] == "true", sections)
            return if (parsed.encode() == raw) parsed else masked
        }
    }
}

/** A verified fallback provides whole USD only. Keep the supplied currency and prefer local fields. */
internal fun mergedMoney(local: MovieMoney?, fetched: FinancialsClient.Financials?): MovieMoney? {
    if (fetched == null || local != null && local.currency != "USD") return local
    val budget = local?.budget ?: fetched.budget.takeIf { it > 0 }
    val revenue = local?.revenue ?: fetched.revenue.takeIf { it > 0 }
    return if (budget == null && revenue == null) null else MovieMoney("USD", budget, revenue)
}

internal class ReadingCredit(val name: String, val role: String?, val member: CastMember?)

internal fun DetailPreferences.titleCredits(
    detail: MetaDetail, verified: List<CastMember>, admitted: Boolean,
): List<ReadingCredit> {
    if (!admitted || hideCast || detail.liveEvidence) return emptyList()
    val displayed = detail.displayCast(verified)
    val all = if (displayed == verified) displayed else displayed + verified
    return all.map { ReadingCredit(it.name, it.character, it.takeIf { member -> member.isTappable }) }
}

internal fun DetailPreferences.episodeCredits(
    detail: MetaDetail, episode: Episode, verified: List<CastMember>, admitted: Boolean, veiled: Boolean,
): List<ReadingCredit> {
    if (!admitted || !showCredits(veiled) || detail.liveEvidence || detail.type != MediaType.SERIES) return emptyList()
    val guests = detail.information?.episode(episode)?.guests ?: return emptyList()
    val roles = mutableMapOf<Int, MutableSet<String>>()
    val rows = guests.map { guest ->
        val member = guest.person(verified)
        if (member != null) roles.getOrPut(member.id) { linkedSetOf() }.addAll(guest.roles)
        guest to member
    }
    return rows.mapNotNull { (guest, member) ->
        if (member == null) ReadingCredit(guest.name, guest.role, null)
        else roles.remove(member.id)?.let { ReadingCredit(member.name, it.roleLabel(), member) }
    }
}

internal fun MetaDetail.appearances(
    member: CastMember, navigation: EpisodeNavigation, admitted: List<Episode>, hideCast: Boolean,
): List<Episode> {
    if (hideCast || liveEvidence || !member.isTappable || type != MediaType.SERIES || information == null) return emptyList()
    return admitted.filter { row ->
        navigation.visible(row) && information.episode(row)?.guests?.any { it.matches(member) } == true &&
            row.mayAutoAdvance()
    }.sortedWith(compareBy({ it.season }, { it.episode }))
}

internal fun MetaDetail.readingScores(row: Episode, navigation: EpisodeNavigation) =
    if (!navigation.visible(row)) null else RatingPresentation.merged(
        navigation.score(row)?.ratings, fallbackIMDb = information?.episode(row)?.imdb?.toString(),
    )

internal class RelatedPage<T>(val rows: List<T>, val index: Int, val total: Int)

internal fun <T> relatedPage(items: List<T>, requested: Int): RelatedPage<T> {
    val size = 12
    val total = if (items.isEmpty()) 0 else 1 + (items.size - 1) / size
    val index = requested.coerceIn(0, (total - 1).coerceAtLeast(0))
    val start = size * index
    return RelatedPage(items.subList(start, start + minOf(size, items.size - start)), index, total)
}
