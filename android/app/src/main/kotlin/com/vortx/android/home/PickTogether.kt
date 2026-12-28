package com.vortx.android.home

import com.vortx.android.foryou.ForYouGenre
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.time.LocalDate

/** These are explicit certificate groups, never an inference from a title, genre or review score. */
internal enum class GroupMaturity {
    GENERAL, PARENTAL, TEEN, ANY;

    fun allows(rating: String?) = this == ANY || when (rating) {
        "G", "TV-G", "TV-Y", "U" -> true
        "PG", "TV-PG", "TV-Y7" -> this >= PARENTAL
        "PG-13", "TV-14", "12", "12A" -> this >= TEEN
        else -> false
    }
}

internal enum class GroupMood(val genres: List<ForYouGenre>) {
    ANY(emptyList()),
    UPBEAT(listOf(ForYouGenre.COMEDY, ForYouGenre.FAMILY)),
    ADVENTUROUS(listOf(ForYouGenre.ACTION, ForYouGenre.ADVENTURE)),
    SUSPENSEFUL(listOf(ForYouGenre.MYSTERY, ForYouGenre.THRILLER)),
    HEARTFELT(listOf(ForYouGenre.DRAMA, ForYouGenre.ROMANCE)),
}

internal data class GroupVote(
    val likes: Set<ForYouGenre> = emptySet(),
    val avoids: Set<ForYouGenre> = emptySet(),
    val prefer: MediaType? = null,
    val minutes: Int? = null,
    val maturity: GroupMaturity = GroupMaturity.ANY,
    val mood: GroupMood = GroupMood.ANY,
) {
    fun cycle(genre: ForYouGenre) = when (genre) {
        in likes -> copy(likes = likes - genre, avoids = avoids + genre)
        in avoids -> copy(avoids = avoids - genre)
        else -> copy(likes = likes + genre)
    }
}

/** Passing the remote counts as a vote, even for a participant happy with any title. */
internal data class GroupRound(val votes: List<GroupVote> = List(2) { GroupVote() }, val index: Int = 0) {
    val finished get() = index == votes.size
    fun resize(count: Int) = GroupRound(List(count.coerceIn(2, 6)) { votes.getOrNull(it) ?: GroupVote() })
    fun choose(vote: GroupVote) = copy(votes = votes.mapIndexed { i, old -> if (index == i) vote else old })
    fun confirm() = copy(index = (index + 1).coerceAtMost(votes.size))
    fun previous() = copy(index = (index - 1).coerceAtLeast(0))
    fun edit() = copy(index = 0)
}

internal class GroupTitle(
    val row: Catalog, val item: MetaItem, val evidence: GroupPreview, val genres: Set<ForYouGenre>,
) {
    /** Admission belongs to one rendered choice. A late tap may neither replace it nor adopt a new board. */
    fun admitted(current: () -> Boolean, admit: (Catalog) -> Catalog?): MetaItem? {
        if (!current()) return null
        val accepted = admit(row.copy(items = listOf(item))) ?: return null
        return item.takeIf { accepted.id == row.id && accepted.items.singleOrNull() === it && current() }
    }
}

internal class GroupMatch(
    val title: GroupTitle, val genreMatches: Int, val matchedGenres: Set<ForYouGenre>, val formatMatches: Int,
    val least: Int, val total: Int, val moods: List<GroupMood>,
)

internal class GroupPool private constructor(val titles: List<GroupTitle>) {
    fun rank(votes: List<GroupVote>, relaxLikes: Boolean = false): List<GroupMatch> {
        if (votes.size !in 2..6) return emptyList()
        val maximum = votes.mapNotNull { it.minutes }.minOrNull()
        val maturity = votes.minOf { it.maturity }
        val avoided = votes.flatMapTo(mutableSetOf()) { it.avoids }
        return titles.mapNotNull { title ->
            val evidence = title.evidence
            if (!maturity.allows(evidence.rating) || maximum != null &&
                (title.item.type != MediaType.MOVIE || evidence.minutes == null || evidence.minutes !in 1..maximum) ||
                avoided.isNotEmpty() && (title.genres.isEmpty() || title.genres.any { it in avoided })) return@mapNotNull null
            val matched = linkedSetOf<ForYouGenre>()
            var genreMatches = 0
            var formatMatches = 0
            var least = 100
            var total = 0
            for (vote in votes) {
                val common = vote.likes.intersect(title.genres)
                if (!relaxLikes && vote.likes.isNotEmpty() && common.isEmpty()) return@mapNotNull null
                if (common.isNotEmpty()) genreMatches++
                matched.addAll(common)
                val format = vote.prefer == title.item.type
                if (format) formatMatches++
                // Each viewer gets the same weight, including someone with just one favourite.
                val fields = vote.likes.size + if (vote.prefer == null) 0 else 1
                if (fields == 0) continue
                val satisfaction = (common.size + if (format) 1 else 0) * 100 / fields
                least = minOf(least, satisfaction)
                total += satisfaction
            }
            // Each viewer can break a tie once, even if both genre tags fit the mood.
            val moods = votes.mapNotNull { vote -> vote.mood.takeIf { it.genres.any(title.genres::contains) } }
            GroupMatch(title, genreMatches, matched, formatMatches, least, total, moods)
        }.sortedWith(compareByDescending<GroupMatch> { it.genreMatches }.thenByDescending { it.least }
            .thenByDescending { it.total }.thenByDescending { it.moods.size })
    }

    companion object {
        const val ROW_LIMIT = 48
        private const val PER_ROW = 32
        private const val LIMIT = 512
        private val personal = Regex(
            """(?<![\p{L}\p{N}])(?:watch[\s._-]*(?:history|list|again)|history|for[\s._-]*you|""" +
                """(?:my|your|our)[\s._-]*(?:lists?|library|(?:top[\s._-]*)?picks|collections?|recommendations|downloads?|queue)|""" +
                """(?:continue|resume|keep)[\s._-]*watching|recently[\s._-]*(?:watched|viewed|played)|""" +
                """because[\s._-]*you[\s._-]*watched|watched|downloads?|downloaded|favou?rites|saved|personal|private|""" +
                """избранное|мои списки|история просмотров|для вас|продолжить просмотр|личные подборки|мои загрузки|ваша библиотека""" +
                """)(?![\p{L}\p{N}])""",
        )

        /** Shared by group picks and Discover draws. Never infer a public row from the poster alone. */
        internal fun ordinaryCatalogue(id: String, title: String, type: String?): Boolean {
            if (type != "movie" && type != "series" || title.length > 256 || id.length > 8192 ||
                !GroupPreview.publicLabel(title) { HomeLayout.validLabel(it) && !personal.containsMatchIn(it.lowercase()) }) return false
            val origin = id.substringBeforeLast("|$type|", "")
            if ("://" in origin && !HomeCatalogueSource.ordinarySearch(origin)) return false
            val name = id.substringAfterLast(CatalogLayoutKey.SEPARATOR)
            return !GroupPreview.sensitive(name) && !personal.containsMatchIn(name.lowercase())
        }

        private fun safe(item: MetaItem, today: LocalDate, region: String?): Boolean {
            if (item.groupPreview?.sensitive != false || !item.groupPreview.visibleIn(region) || item.watched ||
                item.continueWatchingPermit != null || item.continueWatchingActivityAtMillis != null || item.continueWatchingAdmission != null ||
                item.continueWatchingUnavailableMessage != null || item.resumeSeconds != null || item.progress != null ||
                item.preferredEpisode != null || item.serverTitleOnly || item.inferredEditorialType ||
                item.name == item.id || !GroupPreview.publicLabel(item.name, HomeLayout::validName) ||
                item.genres.size > 32 || item.genres.any { it.length > 64 || !GroupPreview.publicLabel(it) }) return false
            if ((item.year?.take(4)?.toIntOrNull() ?: 0) > today.year || item.groupPreview.earliest?.isAfter(today) == true) return false
            return item.previewRelease?.let {
                runCatching { !LocalDate.parse(it.take(10)).isAfter(today) }.getOrDefault(false)
            } != false
        }

        /** Bound source reads *before* copying, hashing or ranking. Only ordinary Home catalogues supply group choices. */
        fun sample(rows: Sequence<Catalog>, region: String? = null, visible: (List<MetaItem>) -> List<MetaItem>): GroupPool {
            val titles = linkedMapOf<Pair<MediaType, String>, GroupTitle?>()
            var budget = LIMIT
            val today = LocalDate.now()
            for (row in rows.take(ROW_LIMIT)) {
                if (!CatalogLayoutPolicy.isAddonCatalog(row) || row.readOnly ||
                    row.engineIndex == null && row.pageGeneration == null || !ordinaryCatalogue(row.id, row.title, row.type)) continue
                val items = row.items.take(minOf(PER_ROW, budget))
                budget -= items.size
                for (item in visible(items)) {
                    if (item.type.id != row.type || item.id.length !in 1..4096 || item.id.isBlank()) continue
                    val key = item.type to item.recommendationIds().first()
                    val prior = titles[key]
                    if (key in titles && prior == null) continue
                    if (!safe(item, today, region) || prior != null && item.name != prior.item.name) {
                        titles[key] = null
                        continue
                    }
                    val evidence = item.groupPreview ?: continue
                    val tags = GroupPreview.genres(item.genres) + evidence.extraGenres
                    titles[key] = if (prior == null) GroupTitle(row, item, evidence, tags)
                        else GroupTitle(prior.row, prior.item, prior.evidence.intersect(evidence), prior.genres + tags)
                }
                if (budget == 0) break
            }
            return GroupPool(titles.values.filterNotNull())
        }
    }
}
