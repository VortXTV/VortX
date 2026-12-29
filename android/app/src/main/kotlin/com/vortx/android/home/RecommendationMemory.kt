package com.vortx.android.home

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.NativeAccountBinding
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.security.MessageDigest
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject

/** A generated row, never a saved collection, editorial list or add-on catalogue. */
internal fun Catalog.isRecommendationRow() = engineIndex == null && type == null && when (HomeRail.forCatalog(this)) {
    HomeRail.FOR_YOU, HomeRail.TOP_PICKS, HomeRail.BECAUSE_YOU_WATCHED -> true
    else -> false
}

internal fun RecommendationSnapshot?.recommendationCurrent(expected: ContinueWatchingOwner?, revision: Long?) =
    this != null && owner.native == expected && this.revision == revision && owner.current()

internal fun RecommendationSnapshot?.recommendationBoard(rows: List<Catalog>, expected: ContinueWatchingOwner?): List<Catalog> =
    if (this != null && owner.native == expected && owner.current()) home(rows)
    else rows.filterNot(Catalog::isRecommendationRow)

private fun digest(vararg parts: String): String {
    val hash = MessageDigest.getInstance("SHA-256")
    for (part in parts) {
        hash.update("${part.length}:".toByteArray())
        hash.update(part.toByteArray())
    }
    return hash.digest().toHexString()
}

/** The account epoch survives a restart, but rotates at sign-out. A relink can reuse both account
 * and profile IDs, so the exact native binding is a separate condition for reading the local value. */
internal class RecommendationOwner private constructor(
    val slot: String, val binding: String, val native: ContinueWatchingOwner, val current: () -> Boolean,
) {
    companion object {
        const val PREFIX = "recommendations.v1."
        fun slot(account: String, epoch: Long, profile: String) = PREFIX + digest(account, epoch.toString(), profile)

        fun capture(account: String, epoch: Long, profile: String, native: ContinueWatchingOwner,
                    state: JSONObject, current: () -> Boolean): RecommendationOwner? {
            if (account.isBlank() || profile.isBlank() || epoch < 1L || native.profileId != profile ||
                native.accountSlot.isBlank() || !native.principal.equals("account.$account", ignoreCase = true)) return null
            val profiles = state.optJSONObject("roster")?.optJSONObject("profiles") ?: return null
            val viewer = profiles.optJSONObject(profile) ?: return null
            val policy = viewer.optJSONObject("parental") ?: return null
            if (viewer.opt("deleted") != false || policy.opt("kids") != false || !policy.isNull("maturityCeiling") ||
                !viewer.isNull("pin") || !policy.isNull("pin") ||
                viewer.has("locked") && viewer.opt("locked") != false ||
                policy.has("locked") && policy.opt("locked") != false) return null
            val link = try { NativeAccountBinding.read(state, profile) } catch (_: Exception) { return null }
            if (link.kind == "pending_own") return null
            // A shared slot names the primary profile. Its streaming account may itself have been relinked.
            val parent = if (link.kind == "shared") {
                val id = viewer.getJSONObject("account").getString("value")
                if (profiles.optJSONObject(id)?.opt("owner") != true) return null
                val root = try { NativeAccountBinding.read(state, id) } catch (_: Exception) { return null }
                if (root.kind != "own" && root.kind != "local_only") return null
                digest(id, root.kind, root.streamingUID.orEmpty(), root.revision.toString(), root.transactionID.orEmpty())
            } else ""
            val binding = digest(native.accountSlot, link.kind, link.streamingUID.orEmpty(),
                link.revision.toString(), link.transactionID.orEmpty(), parent)
            return RecommendationOwner(slot(account, epoch, profile), binding, native, current)
        }
    }
}

private val movieDatabaseId = Regex("(tmdb|tvdb):(?:(movie|tv|series|show):)?([1-9][0-9]{0,11})")

/** Only equivalent public spellings participate in exclusions. Never rewrite the provider's actual route. */
internal fun MetaItem.recommendationIds(): List<String> {
    if (id.length > 32 || type != MediaType.MOVIE && type != MediaType.SERIES) return listOf(id)
    val imdb = com.vortx.android.sources.CanonicalContentIdentity.imdb(id.removePrefix("imdb:"))
    if (imdb != null) return listOf(imdb, "imdb:$imdb")
    val match = movieDatabaseId.matchEntire(id) ?: return listOf(id)
    val source = match.groupValues[1]
    val value = match.groupValues[3]
    val keys = if (type == MediaType.MOVIE) listOf("$source:$value", "$source:movie:$value")
        else listOf("$source:$value", "$source:tv:$value", "$source:series:$value", "$source:show:$value")
    return if (id in keys) keys else listOf(id)
}

/** Keep a human label only. Never persist provider IDs, artwork, metadata or playback handles. */
internal data class HiddenRecommendation(val key: String, val type: MediaType, val name: String?, val year: String?) {
    companion object {
        private val yearPattern = Regex("[0-9]{4}")
        private val keyPattern = Regex("[0-9a-f]{64}")

        fun key(item: MetaItem, id: String = item.id): String? {
            if (item.type != MediaType.MOVIE && item.type != MediaType.SERIES || item.id.isBlank() ||
                item.id.length > 4096 || item.inferredEditorialType || item.serverTitleOnly ||
                item.id.toByteArray().decodeToString() != item.id) return null
            // Never lowercase, split opaque IDs or use the display name.
            return digest(item.type.id, id)
        }

        fun from(item: MetaItem): HiddenRecommendation? {
            val key = key(item) ?: return null
            val title = item.name.trim()
            val short = if (title.length <= HomeLayout.NAME_LIMIT) title else
                title.take(HomeLayout.NAME_LIMIT - 1).trimEnd { it.isHighSurrogate() || it.isWhitespace() } + "…"
            val label = short.takeIf { title != item.id && HomeLayout.validLabel(title) && HomeLayout.validName(it) }
            return HiddenRecommendation(key, item.type, label, item.year?.takeIf(yearPattern::matches))
        }

        fun decode(line: String): HiddenRecommendation? {
            val fields = line.split('\t')
            if (fields.size != 4 || !keyPattern.matches(fields[0])) return null
            val type = when (fields[1]) {
                "movie" -> MediaType.MOVIE
                "series" -> MediaType.SERIES
                else -> return null
            }
            val label = fields[2].takeIf(String::isNotEmpty)
            val year = fields[3].takeIf(String::isNotEmpty)
            if (label != null && !HomeLayout.validName(label) || year != null && !yearPattern.matches(year)) return null
            return HiddenRecommendation(fields[0], type, label, year)
        }
    }
}

internal class RecommendationSnapshot(
    val owner: RecommendationOwner, val revision: Long, val entries: List<HiddenRecommendation>,
) {
    private val hidden = entries.mapTo(hashSetOf()) { it.key }
    fun related(items: List<MetaItem>): List<MetaItem> =
        if (hidden.isEmpty()) items else items.filterNot { item ->
            item.recommendationIds().any { HiddenRecommendation.key(item, it) in hidden }
        }

    fun home(rows: List<Catalog>): List<Catalog> {
        if (hidden.isEmpty()) return rows
        return rows.mapNotNull { row ->
            if (!row.isRecommendationRow()) return@mapNotNull row
            val kept = related(row.items)
            when {
                kept.size == row.items.size -> row
                kept.isEmpty() -> null
                HomeRail.forCatalog(row) == HomeRail.BECAUSE_YOU_WATCHED && kept.first() != row.items.first() ->
                    row.copy(title = HomeRail.BECAUSE_YOU_WATCHED.title, items = kept)
                else -> row.copy(items = kept)
            }
        }
    }
}

internal class RecommendationMemory(
    private val read: (String) -> String?,
    private val write: (String, String?) -> Unit,
) {
    companion object {
        const val LIMIT = 200
        private const val POST_PLAY = ".postPlay"
    }

    private val changes = MutableStateFlow(0L)
    val revision = changes.asStateFlow()

    @Synchronized fun snapshot(owner: RecommendationOwner): RecommendationSnapshot? {
        if (!owner.current()) return null
        val lines = read(owner.slot)?.takeIf { it.length <= 32_000 }?.lineSequence()?.take(LIMIT + 2)?.toList()
        val entries = if (lines == null || lines.size > LIMIT + 1 || lines.firstOrNull() != owner.binding)
            emptyList() else lines.drop(1).mapNotNull(HiddenRecommendation::decode).distinctBy { it.key }
        return RecommendationSnapshot(owner, changes.value, entries).takeIf { owner.current() }
    }

    // Existing affirmative bindings remain valid. Record an explicit Off so a
    // fresh preference can default on without re-enabling it on every launch.
    @Synchronized fun postPlayEnabled(owner: RecommendationOwner): Boolean =
        owner.current() && (read(owner.slot + POST_PLAY) ?: owner.binding) == owner.binding

    @Synchronized fun setPostPlay(owner: RecommendationOwner, enabled: Boolean) {
        if (owner.current()) write(owner.slot + POST_PLAY, if (enabled) owner.binding else "off." + owner.binding)
    }

    /** Only our values in the device-local file. A deleted slot must be retired before it can be reused. */
    @Synchronized fun retain(keys: Collection<String>, active: Set<String>) {
        val removed = keys.filter { it.startsWith(RecommendationOwner.PREFIX) && it.removeSuffix(POST_PLAY) !in active }
        if (removed.isEmpty()) return
        removed.forEach { write(it, null) }
        changes.value++
    }

    @Synchronized private fun replace(owner: RecommendationOwner, version: Long, entries: List<HiddenRecommendation>): Boolean {
        if (version != changes.value || !owner.current()) return false
        val raw = if (entries.isEmpty()) null else buildString {
            append(owner.binding)
            for (item in entries) {
                append('\n').append(item.key).append('\t').append(item.type.id)
                    .append('\t').append(item.name.orEmpty()).append('\t').append(item.year.orEmpty())
            }
        }
        if (!owner.current()) return false
        write(owner.slot, raw)
        changes.value++
        return true
    }

    class Change(val undo: () -> Boolean)

    fun hide(from: RecommendationSnapshot, item: MetaItem): Change? {
        val entry = HiddenRecommendation.from(item) ?: return null
        if (from.entries.any { it.key == entry.key } ||
            !replace(from.owner, from.revision, listOf(entry) + from.entries.take(LIMIT - 1))) return null
        // Undo the whole edit, including any entry evicted at the limit. A newer edit wins.
        return Change { replace(from.owner, from.revision + 1, from.entries) }
    }

    fun restore(from: RecommendationSnapshot, entry: HiddenRecommendation) =
        entry in from.entries && replace(from.owner, from.revision, from.entries - entry)
}
