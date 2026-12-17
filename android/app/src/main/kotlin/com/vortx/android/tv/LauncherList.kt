package com.vortx.android.tv

import com.vortx.android.home.CollectionsHubBrowseState
import com.vortx.android.home.CollectionsHubTarget
import com.vortx.android.home.DiscoverList
import com.vortx.android.home.HomeRail
import com.vortx.android.home.HubCategoryKey
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.security.MessageDigest
import java.util.UUID

/** Only the fixed public TMDB Discover routes can leave the app. Never accept a user-supplied list name. */
internal data class PublicTVList(val list: DiscoverList, val type: MediaType) {
    fun visible(enabled: Boolean, hiddenRows: Set<String>, hiddenTiles: Set<String>): Boolean =
        enabled && HomeRail.COLLECTIONS_HUB.key !in hiddenRows && HubCategoryKey.SECTION_DISCOVER !in hiddenTiles &&
            CollectionsHubTarget.Discover(list).id !in hiddenTiles

    /** EdgeCollectionsHubSource.page normalizes both kinds to tmdb:<number> and carries type separately. */
    fun validID(id: String): Boolean {
        val value = id.removePrefix("tmdb:").toIntOrNull() ?: return false
        return value > 0 && id == "tmdb:$value"
    }

    fun accepts(item: MetaItem): Boolean =
        item.type == type && validID(item.id) && item.name.isNotBlank() && item.name.length <= 160 &&
            !item.name.contains("://") && item.name.none(Char::isISOControl) && artwork.matches(item.poster.orEmpty())

    companion object {
        const val LIMIT = 10
        private val artwork = Regex("https://image[.]tmdb[.]org/t/p/w342/[A-Za-z0-9_-]{1,100}[.](jpg|png|webp)")

        fun from(state: CollectionsHubBrowseState): PublicTVList? {
            val target = state.target as? CollectionsHubTarget.Discover ?: return null
            val selected = state.selectedCategory?.takeIf { it in state.categories } ?: return null
            val type = when (selected.id) {
                "movies" -> MediaType.MOVIE
                "shows" -> MediaType.SERIES
                else -> return null
            }
            return PublicTVList(target.list, type)
        }
    }

    /** Null is a failed/incomplete read. Only a successful empty response may withdraw the row. */
    fun items(state: CollectionsHubBrowseState): List<MetaItem>? {
        if (state.loading || state.error != null || state.page < 1 || from(state) != this ||
            (state.items.isEmpty() && state.hasMore)) return null
        return state.items.asSequence().filter(::accepts).distinctBy { it.id }.take(LIMIT).toList()
            .takeUnless { it.isEmpty() && state.items.isNotEmpty() }
    }
}

internal fun launcherAdult(
    viewer: WatchNextOwnerIdentity, account: String, profile: String, kids: Boolean, pin: Boolean, pending: Boolean,
): Boolean = viewer.accountId == account && viewer.profileId == profile && !kids && !pin && !pending

internal data class LauncherGate(
    val identity: WatchNextOwnerIdentity,
    val visible: (PublicTVList) -> Boolean,
    val admit: (() -> Boolean) -> Boolean,
) {
    fun binding(nonce: String) = WatchNextRowIdentity.owner(nonce.toByteArray(), identity).let {
        it.account.account + "." + it.binding
    }
    fun allows(grant: ListGrant): Boolean = grant.binding == binding(grant.nonce) &&
        admit { visible(grant.source) }
}

/** The local grant never contains titles, URLs, profile IDs or account identifiers. No IDs means retired/pending. */
internal data class ListGrant(
    val nonce: String, val binding: String, val source: PublicTVList, val ids: List<String>, val channel: Long = -1,
) {
    private fun digest(value: String) = MessageDigest.getInstance("SHA-256")
        .digest((nonce + "/" + value).toByteArray()).toHexString()
    val tag = PREFIX + digest("list")
    fun token(id: String) = digest(id)
    fun ownsAccount(accountId: String) = WatchNextRowIdentity.account(nonce.toByteArray(), accountId).account == binding.substringBefore('.')
    fun encode() = listOf(nonce, binding, source.list.wire, source.type.id, channel.toString(), ids.joinToString(",")).joinToString("|")

    companion object {
        const val PREFIX = "vortx-preview-v1:"
        fun decode(raw: String): ListGrant? {
            val parts = raw.split('|')
            if (parts.size != 6 || !parts[1].matches(Regex("[A-Za-z0-9_-]{22}[.][A-Za-z0-9_-]{22}")) ||
                runCatching { UUID.fromString(parts[0]).toString() }.getOrNull() != parts[0]) return null
            val list = DiscoverList.entries.singleOrNull { it.wire == parts[2] } ?: return null
            val type = listOf(MediaType.MOVIE, MediaType.SERIES).singleOrNull { it.id == parts[3] } ?: return null
            val source = PublicTVList(list, type)
            val channel = parts[4].toLongOrNull() ?: return null
            val ids = if (parts[5].isEmpty()) emptyList() else parts[5].split(',')
            if ((ids.isEmpty() && channel != -1L) || (ids.isNotEmpty() && channel <= 0L)) return null
            if (ids.size > PublicTVList.LIMIT || ids.distinct() != ids || !ids.all(source::validID)) return null
            return ListGrant(parts[0], parts[1], source, ids, channel)
        }
    }
}

internal data class ListChannel(val id: Long, val tag: String, val browsable: Boolean)
internal data class ListProgram(
    val id: Long, val channel: Long, val token: String, val title: String?, val poster: String?, val weight: Int,
)
internal data class ListCard(
    val id: Long, val channel: Long, val token: String, val type: MediaType, val title: String,
    val poster: String, val weight: Int,
)

/** The adapter scopes both queries to our package and this feature's namespace. Query failure throws. */
internal interface ListProvider {
    fun channels(): List<ListChannel>
    fun programs(): List<ListProgram>
    fun create(tag: String, list: PublicTVList): Long
    fun reconcile(dropChannels: List<Long>, dropPrograms: List<Long>, writes: List<ListCard>)
}

internal sealed interface LaunchResult {
    data object Pinned : LaunchResult
    data object Declined : LaunchResult
    data object Unavailable : LaunchResult
    data class Ask(val id: Long) : LaunchResult
}

/** All entry points are serialized on the TV adapter's IO lock. Only an explicit pin creates a channel. */
internal class LauncherList(
    private val provider: ListProvider,
    private val read: () -> ListGrant?,
    private val save: (ListGrant?) -> Unit,
) {
    private data class Pending(val gate: LauncherGate, val channel: Long, val items: List<MetaItem>, val grant: ListGrant)
    private var pending: Pending? = null
    val awaitingApproval: Boolean get() = pending != null

    fun pin(gate: LauncherGate?, page: CollectionsHubBrowseState): LaunchResult {
        val source = PublicTVList.from(page) ?: return LaunchResult.Unavailable
        val items = source.items(page)?.takeIf { it.isNotEmpty() } ?: return LaunchResult.Unavailable
        gate ?: return LaunchResult.Unavailable
        val nonce = UUID.randomUUID().toString()
        val grant = ListGrant(nonce, gate.binding(nonce), source, emptyList())
        if (!gate.allows(grant)) return LaunchResult.Unavailable
        return try {
            remove()
            // Record intent before inserting. A process death during approval leaves only a cleanup receipt.
            save(grant)
            var id = -1L
            check(gate.admit { gate.visible(source) && provider.create(grant.tag, source).also { id = it } >= 0 })
            val channel = provider.channels().single { it.tag == grant.tag && it.id == id }
            check(gate.allows(grant))
            pending = Pending(gate, id, items, grant)
            if (channel.browsable) finish(gate, id, true) else LaunchResult.Ask(id)
        } catch (_: Exception) {
            runCatching { remove() }
            LaunchResult.Unavailable
        }
    }

    fun finish(gate: LauncherGate?, id: Long, approved: Boolean): LaunchResult {
        val request = pending?.takeIf { it.channel == id && it.grant == read() } ?: return LaunchResult.Unavailable
        pending = null
        val result = try {
            when {
                !approved -> LaunchResult.Declined
                gate == null || !gate.allows(request.grant) || !request.gate.allows(request.grant) -> LaunchResult.Unavailable
                provider.channels().none { it.id == id && it.tag == request.grant.tag && it.browsable } -> LaunchResult.Declined
                else -> {
                    update(request.gate, request.grant, id, request.items)
                    LaunchResult.Pinned
                }
            }
        } catch (_: Exception) { LaunchResult.Unavailable }
        if (result != LaunchResult.Pinned) remove()
        return result
    }

    fun audit(gate: LauncherGate?) {
        val grant = read() ?: return remove()
        if (gate == null || !gate.allows(grant)) return remove()
        if (grant.ids.isEmpty()) {
            if (pending?.grant != grant) remove()
            return
        }
        val channels = provider.channels()
        if (channels.none { it.id == grant.channel && it.tag == grant.tag && it.browsable }) return remove()
        val extras = channels.filter { it.id != grant.channel }.map { it.id }
        val expected = grant.ids.mapTo(mutableSetOf(), grant::token)
        val stale = provider.programs().filter { it.channel != grant.channel || !expected.remove(it.token) }
        if (expected.size == grant.ids.size) return remove()
        if (extras.isNotEmpty() || stale.isNotEmpty()) provider.reconcile(extras, stale.map { it.id }, emptyList())
    }

    fun refresh(gate: LauncherGate?, state: CollectionsHubBrowseState) {
        val grant = read() ?: return
        if (gate == null || !gate.allows(grant)) return remove()
        if (grant.ids.isEmpty()) return
        val items = grant.source.items(state) ?: return
        if (items.isEmpty()) return remove()
        val id = channel(grant) ?: return remove()
        // A failed batch leaves the previous projection intact. A newly revoked grant cannot retain it.
        runCatching { update(gate, grant, id, items) }
        if (!gate.allows(grant)) remove()
    }

    private fun channel(grant: ListGrant): Long? =
        provider.channels().firstOrNull { it.id == grant.channel && it.browsable && it.tag == grant.tag }?.id

    private fun update(gate: LauncherGate, grant: ListGrant, channel: Long, items: List<MetaItem>) {
        val extraChannels = provider.channels().filter { it.id != channel }.map { it.id }
        val old = provider.programs().toMutableList()
        val writes = items.mapIndexedNotNull { index, item ->
            val token = grant.token(item.id)
            val keep = old.firstOrNull { it.channel == channel && it.token == token }?.also { old.remove(it) }
            val weight = items.size - index
            if (keep != null && keep.title == item.name && keep.poster == item.poster && keep.weight == weight) null
            else ListCard(keep?.id ?: -1L, channel, token, item.type, item.name, requireNotNull(item.poster), weight)
        }
        val updated = grant.copy(ids = items.map { it.id }, channel = channel)
        if (writes.isEmpty() && extraChannels.isEmpty() && old.isEmpty() && grant == updated) return
        check(gate.admit {
            if (!gate.visible(grant.source)) return@admit false
            provider.reconcile(extraChannels, old.map { it.id }, writes)
            true
        })
        check(gate.allows(grant))
        if (updated != grant) save(updated)
    }

    /** A card opens details only for its current owner and still-published membership. */
    fun resolve(gate: LauncherGate?, token: String): MetaItem? {
        val grant = read() ?: return null
        if (gate == null || !gate.allows(grant)) return null
        val id = grant.ids.singleOrNull { grant.source.validID(it) && grant.token(it) == token } ?: return null
        val channel = channel(grant) ?: return null
        val card = provider.programs().singleOrNull { it.channel == channel && it.token == token } ?: return null
        val item = MetaItem(id, grant.source.type, card.title ?: return null, poster = card.poster)
        return item.takeIf { grant.source.accepts(it) && gate.allows(grant) }
    }

    fun remove(expectedNonce: String? = null) {
        if (expectedNonce != null && read()?.nonce != expectedNonce) return
        pending = null
        // If the disk is full the launcher must still be asked to remove its copy.
        read()?.let { runCatching { save(it.copy(ids = emptyList(), channel = -1)) } }
        val channels = provider.channels().map { it.id }
        val programs = provider.programs().map { it.id }
        if (channels.isNotEmpty() || programs.isNotEmpty()) {
            provider.reconcile(channels, programs, emptyList())
            check(provider.channels().isEmpty() && provider.programs().isEmpty())
        }
        save(null)
    }
}
