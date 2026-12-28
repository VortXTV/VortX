package com.vortx.android.data

import com.vortx.android.foryou.ForYouEra
import com.vortx.android.foryou.ForYouGenre
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.RecommendationOwner
import com.vortx.android.model.DiscoverMood
import com.vortx.android.model.DiscoverQuery
import com.vortx.android.model.DiscoverRefinement
import com.vortx.android.model.DiscoverStage
import com.vortx.android.model.DiscoverStatus
import com.vortx.android.model.DiscoverTaste
import com.vortx.android.model.GenreFilterState
import com.vortx.android.model.MediaType
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject

/** Explicit local saves only. The synced discovery document never receives free text or draw history. */
internal data class SavedDiscoverDraw(val name: String, val query: DiscoverQuery, val home: Boolean = false) {
    fun valid() = HomeLayout.validName(name) && query.activeCount > 0 && query.refinement.valid &&
        with(query.refinement) { listOf(all, any, exclude).all { it.isBlank() || HomeLayout.validLabel(it) } } &&
        with(query.filters) { (includedGenres + excludedGenres + ageRatings).all(HomeLayout::validLabel) }

    override fun toString() = "SavedDiscoverDraw"

    fun encode() = JSONObject().apply {
        put("name", name)
        if (home) put("home", true)
        if (query.refinement.taste.activeCount > 0) put("taste", query.refinement.taste.encode())
        put("filters", JSONObject(CatalogPreferencesStore.encode(query.filters)))
        with(query.refinement) {
            put("all", all)
            put("any", any)
            put("exclude", exclude)
            put("minVotes", minVotes)
            put("status", status?.name)
            put("stage", stage?.name)
        }
    }

    companion object {
        fun decode(value: JSONObject): SavedDiscoverDraw {
            val legacy = value.getJSONObject("filters")
            val filters = CatalogPreferencesStore.decode(legacy.toString())
            // Reject invalid or newer filters instead of silently widening a draw.
            val canonical = JSONObject(CatalogPreferencesStore.encode(filters))
            require(legacy.length() == canonical.length() && canonical.keys().asSequence().all {
                legacy.get(it).toString() == canonical.get(it).toString()
            })
            val refinement = DiscoverRefinement(
                value.get("all") as String, value.get("any") as String, value.get("exclude") as String,
                if (value.has("minVotes")) value.get("minVotes") as Int else null,
                (value.opt("status") as String?)?.let(DiscoverStatus::valueOf),
                (value.opt("stage") as String?)?.let(DiscoverStage::valueOf),
                if (value.has("taste")) decodeTaste(value.getJSONObject("taste")) else DiscoverTaste(),
            )
            val home = if (value.has("home")) value.get("home") as Boolean else false
            return SavedDiscoverDraw(value.get("name") as String, DiscoverQuery(filters, refinement), home).also {
                require(it.valid() && it.encode().length() == value.length())
            }
        }
    }
}

private fun DiscoverTaste.encode() = JSONObject()
    .put("kind", kind?.name).put("mood", mood?.name).put("acclaimed", acclaimed)
    .put("anime", anime.name).put("anthology", anthology.name)
    .put("likes", JSONArray(likes.map { it.key })).put("dislikes", JSONArray(dislikes.map { it.key }))
    .put("eras", JSONArray(eras.map { it.key }))

private fun decodeTaste(value: JSONObject): DiscoverTaste {
    fun <T : Any> keys(key: String, read: (String) -> T?): Set<T> {
        val list = value.getJSONArray(key)
        return List(list.length()) { requireNotNull(read(list.get(it) as String)) }.toSet()
            .also { require(it.size == list.length()) }
    }
    return DiscoverTaste(
        kind = (value.opt("kind") as String?)?.let(MediaType::valueOf),
        mood = (value.opt("mood") as String?)?.let(DiscoverMood::valueOf),
        acclaimed = value.get("acclaimed") as Boolean,
        anime = GenreFilterState.valueOf(value.get("anime") as String),
        anthology = GenreFilterState.valueOf(value.get("anthology") as String),
        likes = keys("likes", ForYouGenre::fromKey), dislikes = keys("dislikes", ForYouGenre::fromKey),
        eras = keys("eras", ForYouEra::fromKey),
    ).also { require(it.valid && it.encode().length() == value.length()) }
}

internal class DiscoverDraws(
    private val load: (String) -> String?,
    private val write: (String, String?) -> Unit,
) {
    private val changes = MutableStateFlow(0L)
    val revision = changes.asStateFlow()

    // Account scoped so one roster refresh never removes another account's local choices.
    private fun prefix(account: String) = PREFIX + HomeLayout.ownerKey(account.lowercase(), "") + "."
    private fun key(owner: RecommendationOwner) = prefix(owner.native.principal.substringAfter('.')) + owner.slot

    @Synchronized fun forget(account: String, epoch: Long, profile: String) {
        write(prefix(account) + RecommendationOwner.slot(account, epoch, profile), null)
        changes.value++
    }

    @Synchronized fun read(owner: RecommendationOwner): List<SavedDiscoverDraw> {
        if (!owner.current()) return emptyList()
        val raw = load(key(owner))?.takeIf { it.length <= MAX_SIZE } ?: return emptyList()
        return try {
            val data = JSONObject(raw)
            if (data.opt("binding") != owner.binding) return emptyList()
            val saved = data.getJSONArray("draws")
            require(saved.length() <= LIMIT)
            List(saved.length()) { SavedDiscoverDraw.decode(saved.getJSONObject(it)) }.takeIf { rows ->
                owner.current() && rows.distinctBy { it.name.lowercase() }.size == rows.size
            }.orEmpty()
        } catch (_: Exception) { emptyList() }
    }

    fun save(owner: RecommendationOwner, expected: List<SavedDiscoverDraw>, draw: SavedDiscoverDraw): Boolean {
        if (draw.name.length > NAME_LIMIT || !draw.valid() || expected.size >= LIMIT || expected.any { it.name.equals(draw.name, true) }) return false
        return replace(owner, expected, listOf(draw) + expected)
    }

    fun remove(owner: RecommendationOwner, expected: List<SavedDiscoverDraw>, draw: SavedDiscoverDraw) =
        draw in expected && replace(owner, expected, expected - draw)

    fun setHome(owner: RecommendationOwner, expected: List<SavedDiscoverDraw>, draw: SavedDiscoverDraw, home: Boolean) =
        draw in expected && draw.home != home && replace(owner, expected, expected.map { if (it == draw) it.copy(home = home) else it })

    // Moving a shelf never reorders the presets that are only used in Discover.
    fun move(owner: RecommendationOwner, expected: List<SavedDiscoverDraw>, draw: SavedDiscoverDraw, delta: Int): Boolean {
        if (!draw.home || delta != -1 && delta != 1) return false
        val slots = expected.indices.filter { expected[it].home }
        val from = expected.indexOf(draw)
        if (from < 0) return false
        val to = slots.getOrNull(slots.indexOf(from) + delta) ?: return false
        return replace(owner, expected, expected.toMutableList().apply { set(from, expected[to]); set(to, draw) })
    }

    @Synchronized private fun replace(
        owner: RecommendationOwner, expected: List<SavedDiscoverDraw>, next: List<SavedDiscoverDraw>,
    ): Boolean {
        if (read(owner) != expected) return false
        val encoded = if (next.isEmpty()) null else JSONObject().put("binding", owner.binding)
            .put("draws", JSONArray(next.map { it.encode() })).toString()
        if ((encoded?.length ?: 0) > MAX_SIZE || !owner.current()) return false
        write(key(owner), encoded)
        changes.value++
        return true
    }

    @Synchronized fun retain(keys: Set<String>, active: Set<String>, account: String) {
        val prefix = prefix(account)
        val removed = keys.filter { it.startsWith(prefix) && it.removePrefix(prefix) !in active }
        removed.forEach { write(it, null) }
        if (removed.isNotEmpty()) changes.value++
    }

    companion object {
        const val PREFIX = "discoverDraws.v1."
        const val LIMIT = 12
        // Older saves up to HomeLayout.NAME_LIMIT still decode.
        const val NAME_LIMIT = 48
        private const val MAX_SIZE = 64_000
    }
}
