package com.vortx.android.mediaserver

import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.profile.ProfileStore
import java.util.UUID

internal data class ServerCreditId(val type: MediaType, val id: String) {
    fun matches(item: MetaItem) = item.type == type && item.id == id
}

/** Anonymous lifetime markers only. A newly approved viewer cannot inherit earlier title evidence. */
internal class ServerCreditScope(
    private val owner: Any,
    private val profile: Any,
    private val roster: Any,
    private val boundary: Long,
) {
    fun matches(other: ServerCreditScope?) = other != null && owner === other.owner &&
        profile === other.profile && roster === other.roster && boundary == other.boundary

    companion object {
        fun current(): ServerCreditScope? {
            val store = ProfileStore.sharedOrNull() ?: return null
            val owner = MediaServerRepository.viewer() ?: return null
            val profile = store.preparedPlaybackAccess ?: return null
            val roster = store.pickerRoster.value ?: return null
            val publication = roster.comparisonAccess(store.profiles, store.active, store.needsPicker, roster.activeID)
                ?: return null
            val boundary = MediaServerRepository.configurationBoundary.value
            if (owner !== MediaServerRepository.viewer() || profile !== store.preparedPlaybackAccess ||
                roster !== store.pickerRoster.value) return null
            return ServerCreditScope(owner, profile, publication, boundary)
        }
    }
}

/** A bounded, process-only index. Retain no titles, paths, server objects, search terms or history. */
internal class ServerCreditIndex {
    private data class Page(val server: UUID, val shelf: String, val offset: Int)
    private val pages = linkedMapOf<Page, Set<ServerCreditId>>()
    private var scope: ServerCreditScope? = null

    @Synchronized
    fun record(viewer: ServerCreditScope, server: UUID, shelf: String, offset: Int, ids: Set<ServerCreditId>) {
        if (!viewer.matches(scope)) {
            pages.clear()
            scope = viewer
        }
        val page = Page(server, shelf, offset)
        pages.remove(page)
        if (ids.isNotEmpty()) pages[page] = ids
        if (pages.size > SERVER_BROWSE_PAGE_LIMIT) pages.remove(pages.keys.first())
    }

    @Synchronized
    fun known(viewer: ServerCreditScope, server: UUID): Set<ServerCreditId> {
        if (!viewer.matches(scope)) return emptySet()
        return pages.filterKeys { it.server == server }.values.flatten().toSet()
    }

    companion object {
        val shared = ServerCreditIndex()
    }
}

internal class ServerCreditChoice(
    val label: String,
    private val ids: Set<ServerCreditId>,
    val current: () -> Boolean,
) {
    fun filter(credits: List<MetaItem>): List<MetaItem> =
        if (!current()) emptyList() else credits.filter { ServerCreditId(it.type, it.id) in ids }

    fun accepts(item: MetaItem) = current() && ids.any { it.matches(item) }
}
