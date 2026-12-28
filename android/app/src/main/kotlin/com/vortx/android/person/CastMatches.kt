package com.vortx.android.person

import com.vortx.android.home.HomeLayout
import com.vortx.android.home.RecommendationSnapshot
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.sources.CanonicalContentIdentity
import java.text.Normalizer
import java.util.Locale

internal data class CastCredits(val tmdbId: Int? = null, val members: List<CastMember> = emptyList())

/** Library progress, watched flags and episode data have no bearing on this comparison. */
internal data class CastBasis(
    val id: String, val type: MediaType, val name: String, val year: String?,
    val names: List<String>, val genres: List<String>,
)

internal fun MetaDetail.castBasis() = CastBasis(
    id, type, name, releaseInfo?.take(4), castCredits.take(64).map { it.name }.ifEmpty { cast.take(64) }, genres.take(16),
)

internal class CastAudience(
    val snapshot: RecommendationSnapshot,
    val mount: PlaybackOwnerToken,
    private val revisionCurrent: () -> Boolean,
) {
    fun current() = PlaybackOwnerEpoch.isCurrent(mount) && snapshot.owner.current() && revisionCurrent()
}

internal data class CastMatch(val item: MetaItem, val performers: List<String>, val genres: List<String>)

internal class CastPage(
    val cards: List<CastMatch>, val performers: List<String>, val hasCast: Boolean,
    val current: () -> Boolean,
) {
    fun accepts(card: CastMatch) = current() && cards.any { it === card }
    fun filtered(names: List<String>) = cards.filter { it.performers.containsAll(names) }
    fun toggle(names: List<String>, name: String) = when (name) {
        !in performers -> names
        in names -> names - name
        else -> (names + name).takeLast(2)
    }
}

private val spaces = Regex("""\p{Zs}+""")
private val nameCharacters = Regex("""[\p{L}\p{M}][\p{L}\p{M} .’'ʼ-]*""")
private val unknown = Regex("""(?i)\b(unknown|unnamed|uncredited|anonymous|unspecified|various|tba|tbd|null|неизвестный)\b""")
private val placeholders = setOf(
    "no name", "actor name", "cast member", "not available", "full name", "not known",
    "guest star", "guest actor", "not specified", "not provided", "special guest", "guest appearance",
)
private fun label(raw: String): String? {
    if (raw.length > 160 || raw.any(Char::isISOControl)) return null
    val text = Normalizer.normalize(raw.trim(), Normalizer.Form.NFC).replace(spaces, " ")
    return text.takeIf { HomeLayout.validName(it) && !unknown.containsMatchIn(it) && it.lowercase(Locale.ROOT) !in placeholders }
}

private data class Credit(val id: Int?, val display: String, val key: String, val full: Boolean)

private fun credit(name: String, id: Int?): Credit? {
    val text = label(name)?.takeIf(nameCharacters::matches) ?: return null
    val full = text.split(' ').count { part -> part.count(Char::isLetter) >= 2 } >= 2
    if (!full && id == null) return null
    return Credit(id, text, text.lowercase(Locale.ROOT).replace('’', '\''), full)
}

private class Programme(
    val item: MetaItem, val tmdb: Int?, val people: List<Credit>, val genres: Map<String, String>,
) {
    val aliases = buildList {
        add(item.id)
        add("imdb:" + item.id)
        if (tmdb != null) {
            add("tmdb:$tmdb")
            add("tmdb:" + (if (item.type == MediaType.MOVIE) "movie" else "tv") + ":$tmdb")
            if (item.type == MediaType.SERIES) add("tmdb:series:$tmdb")
            add(tmdb.toString())
        }
    }

    fun visible(snapshot: RecommendationSnapshot): Boolean {
        if (snapshot.entries.isEmpty()) return true
        // More Like This can hide the TMDB alias before a title resolves to IMDb.
        if (tmdb == null) return false
        return snapshot.related(aliases.map { item.copy(id = it) }).size == aliases.size
    }

    fun sameTitle(other: Programme) = item.id == other.item.id ||
        (tmdb != null && tmdb == other.tmdb && item.type == other.item.type)
}

private fun programme(detail: CastBasis, route: String, credits: CastCredits): Programme? {
    if (detail.type != MediaType.MOVIE && detail.type != MediaType.SERIES ||
        CanonicalContentIdentity.imdb(detail.id) == null) return null
    val tmdb = credits.tmdbId?.takeIf { it > 0 }
    val name = label(detail.name)?.takeUnless { it == detail.id } ?: return null
    val year = detail.year?.takeIf { it.length == 4 && it.all(Char::isDigit) }
    val people = buildList {
        if (tmdb != null) credits.members.take(128).forEach { member ->
            if (member.id > 0) credit(member.name, member.id)?.let(::add)
        }
        // Provider-generated negative IDs are display positions only. Never compare them.
        detail.names.forEach { credit(it, null)?.let(::add) }
    }.distinctBy { it.id to it.key }
    val genres = detail.genres.mapNotNull(::label).distinctBy { it.lowercase(Locale.ROOT) }
        .associateBy { it.lowercase(Locale.ROOT) }
    return Programme(MetaItem(detail.id, detail.type, name, year = year), tmdb, people, genres)
        .takeIf { route in it.aliases }
}

/** Only titles actually opened in this viewer lifetime. No persisted history, images or playback data. */
internal class CastMatchBook {
    private data class Scope(val mount: PlaybackOwnerToken, val slot: String, val binding: String, val revision: Long)
    @Volatile private var scope: Scope? = null
    private val recent = ArrayList<Programme>()

    @Synchronized
    fun visit(viewer: CastAudience, detail: CastBasis, route: String, credits: CastCredits): CastPage? {
        if (!viewer.current()) return null
        val owner = viewer.snapshot.owner
        val identity = Scope(viewer.mount, owner.slot, owner.binding, owner.native.revision)
        if (scope != identity) {
            recent.clear()
            scope = identity
        }
        val seed = programme(detail, route, credits) ?: return null
        recent.removeAll { it.sameTitle(seed) }
        if (!seed.visible(viewer.snapshot)) return null
        val pool = recent.filter { it.visible(viewer.snapshot) }
        // A full name cannot bridge two known people, even if only one occurs on this title.
        val ids = (pool + seed).flatMap { it.people }.filter { it.id != null }
            .groupBy { it.key }.mapValues { (_, people) -> people.map { it.id }.toSet() }
        fun Credit.identity() = id ?: ids[key]?.singleOrNull() ?: key
        val seedIds = seed.people.filter { it.id != null }.groupBy { it.key }
            .mapValues { (_, people) -> people.map { it.id }.toSet() }
        val actors = seed.people.filter {
            // Two people with identical labels on this page would make an ambiguous filter.
            (seedIds[it.key]?.size ?: 0) <= 1 && (it.id != null || (ids[it.key]?.size ?: 0) <= 1)
        }
        val display = actors.distinctBy { it.identity() }.associate { it.identity() to it.display }
        val cards = pool.mapNotNull { target ->
            val targetIds = target.people.mapNotNullTo(hashSetOf()) { it.id }
            val names = target.people.filter { it.full }.mapTo(hashSetOf()) { it.key }
            val shared = actors.filter { actor ->
                actor.id in targetIds || actor.full && (ids[actor.key]?.size ?: 0) <= 1 && actor.key in names
            }.mapNotNull { display[it.identity()] }.distinct()
            if (shared.isEmpty()) return@mapNotNull null
            CastMatch(target.item, shared, seed.genres.filterKeys { it in target.genres }.values.take(2))
        }.sortedByDescending { it.performers.size }
        if (!viewer.current()) return null
        if (seed.people.isNotEmpty()) recent.add(0, seed)
        if (recent.size > 48) recent.removeAt(recent.lastIndex)
        val matched = cards.flatMapTo(hashSetOf()) { it.performers }
        val session = scope
        return CastPage(cards, display.values.filter { it in matched }, actors.isNotEmpty()) {
            viewer.current() && scope === session
        }
    }
}

/** TV uses one replaceable Detail slot. Only an exact visit may restore its previous page. */
internal class CastMatchReturn {
    private class Step(val source: MetaItem, val current: () -> Boolean)
    private val path = mutableListOf<Step>()
    private var target: MetaItem? = null
    private var generation = -1L

    fun push(source: MetaItem, from: Long, next: MetaItem, to: Long, current: () -> Boolean) {
        if (target !== source || generation != from) path.clear()
        if (path.size >= 12) path.removeAt(0)
        path.add(Step(source, current))
        target = next
        generation = to
    }

    fun pop(item: MetaItem, from: Long, to: Long): MetaItem? {
        val step = path.removeLastOrNull() ?: return null
        if (item !== target || generation != from || !step.current() ||
            step.source.continueWatchingAdmission?.isCurrent() == false) {
            path.clear()
            target = null
            return null
        }
        generation = to
        target = step.source.takeIf { path.isNotEmpty() }
        return step.source
    }
}
