package com.vortx.android.iptv

import com.vortx.android.home.GroupPreview
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Catalog
import com.vortx.android.model.LiveTypes
import com.vortx.android.model.MediaRelation
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.DiscoverFilters
import com.vortx.android.model.DiscoverResult
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject

/** Preserve provider evidence before event and sports types fall back to the film enum. */
internal fun JSONObject.liveEvidence(): Boolean = liveEvidence(null)
internal fun JSONObject.liveTitleEvidence(): Boolean = liveEvidence(episodeCalendarHints())

private fun JSONObject.liveEvidence(calendar: JSONObject?): Boolean {
    fun JSONObject.flagged() = optBoolean("isLive") || optBoolean("live") ||
        this !== calendar && optBoolean("hasScheduledVideos") ||
        optBoolean("isScheduled") || optBoolean("scheduled") || optBoolean("is_live") ||
        optBoolean("is_scheduled") || optBoolean("has_scheduled_videos")
    return LiveTypes.contains(optString("type").trim()) || flagged() ||
        GroupPreview.hintKeys.any { optJSONObject(it)?.flagged() == true }
}

/** Stable within a playlist even if a provider changes a station's type or publishes it in several groups. */
private fun liveIdentity(id: String) = guideDigest("live-id:$id")

/** Keep secondary identities even when the UI omits a video, merges a duplicate or
 * chooses a different playback hint. No provider values are written to the lock file. */
internal fun JSONObject.liveAliases(): Set<String> {
    var ids: MutableSet<String>? = null
    fun addId(value: Any?) {
        if (value is String && value.isNotBlank()) {
            val aliases = ids ?: mutableSetOf<String>().also { ids = it }
            aliases.add(liveIdentity(value))
        }
    }
    fun collect(value: JSONObject?) {
        if (value == null) return
        addId(value.opt("videoId"))
        addId(value.opt("video_id"))
        addId(value.opt("resumeId"))
        addId(value.opt("defaultVideoId"))
        addId(value.opt("default_video_id"))
    }
    collect(this)
    collect(optJSONObject("state"))
    GroupPreview.hintKeys.forEach { collect(optJSONObject(it)) }
    if (has("_id") && opt("_id") != opt("id")) {
        addId(opt("id"))
        addId(opt("_id"))
    }
    optJSONArray("videos")?.let { videos ->
        for (i in 0 until videos.length()) {
            val video = videos.optJSONObject(i) ?: continue
            addId(video.opt("id"))
            collect(video)
        }
    }
    return ids.orEmpty()
}

private fun MutableSet<String>.addStation(item: MetaItem) {
    add(liveIdentity(item.id))
    addAll(item.liveAliases)
}

/** A movie incorrectly listed under a channel group is never a station. Preserve its identity
 * when the user locks that group, even after the group disappears from a later publication. */
internal fun LiveStationBoard.Rail.liveListings(): LiveStationBoard.Rail {
    if (items.all { it.item.liveEvidence }) return this
    val aliases = lockAliases.toMutableSet()
    val visible = items.filter { entry ->
        if (!entry.item.liveEvidence) aliases.addStation(entry.item)
        entry.item.liveEvidence
    }
    return copy(items = visible, lockAliases = aliases)
}

internal data class LivePlaylistLocks(
    val groups: Map<String, Set<String>> = emptyMap(),
    val channels: Set<String> = emptySet(),
) {
    val empty get() = groups.isEmpty() && channels.isEmpty()

    fun toggleGroup(group: LiveStationBoard.Rail) = copy(groups = if (group.id in groups) groups - group.id
        else groups + (group.id to buildSet {
            addAll(group.lockAliases)
            group.items.forEach { addStation(it.item) }
        }))

    fun locked(channel: LiveGuideChannel) = liveIdentity(channel.id) in channels

    fun toggleChannel(channel: LiveGuideChannel): LivePlaylistLocks {
        val id = liveIdentity(channel.id)
        return copy(channels = if (id in channels) channels - id else channels + id)
    }
}

/** Only a successfully admitted Home publication supplies membership. Search results,
 * filtered rails and earlier mounts are never evidence that a group is complete. */
internal class LiveGroupPublication(
    session: Any, private val viewer: ContinueWatchingOwner, private val update: Long,
    private val rows: List<Catalog>,
    private val previous: LiveLockRules? = null,
) {
    private val mount = java.lang.ref.WeakReference(session)
    @Volatile private var cached: Pair<LiveLockRules, LiveLockRules>? = null

    fun policy(rules: LiveLockRules, session: Any?, owner: ContinueWatchingOwner, revision: Long): LiveLockRules {
        if (!rules.protected) return rules
        if (session == null || mount.get() !== session || viewer != owner) return rules.pending
        val known = cached?.takeIf { it.first === rules }?.second
            ?: rules.onBoard(rows, previous).also { cached = rules to it }
        // A progress update invalidates membership evidence, never a known denial.
        return if (revision == update) known else known.awaitingRefresh
    }
}

internal data class LiveGroupAccess(val ids: Set<String>, val incomplete: Boolean)

/** Locks are local to one Main account, including the profiles sharing its installations.
 * Ordinary layout reset and missing catalogues cannot remove them. */
internal data class LiveLockRules(
    val settings: Boolean = false,
    val playlists: Map<String, LivePlaylistLocks> = emptyMap(),
    val unavailable: Boolean = false,
    private val current: Map<String, LiveGroupAccess>? = null,
) {
    val protected get() = unavailable || playlists.isNotEmpty()
    private val bySource = current ?: playlists.mapValues { (_, list) ->
        val ids = buildSet {
            addAll(list.channels)
            list.groups.values.forEach(::addAll)
        }
        LiveGroupAccess(ids, list.groups.isNotEmpty())
    }
    private val ids = bySource.values.flatMapTo(mutableSetOf()) { it.ids }
    private val unresolved = current != null && bySource.values.any { it.incomplete }
    val pending: LiveLockRules by lazy { if (bySource.values.none { it.incomplete }) this else copy(current = bySource) }

    internal val awaitingRefresh by lazy {
        copy(current = bySource.mapValues { (source, access) ->
            access.copy(incomplete = access.incomplete || playlists.getValue(source).groups.isNotEmpty())
        })
    }

    fun withPlaylist(source: String, changes: LivePlaylistLocks) =
        copy(playlists = if (changes.empty) playlists - source else playlists + (source to changes), current = null)

    /** Merge every occurrence before filtering. A station may have different video IDs in
     * other groups and a film may point back to any one of them. Walk those edges once. */
    fun onBoard(rows: List<Catalog>, previous: LiveLockRules? = null): LiveLockRules {
        if (playlists.isEmpty()) return this
        val installed = rows.groupBy { LiveGuidePolicy.listingBase(it)?.let(::guideDigest) }
        return copy(current = playlists.mapValues { (source, list) ->
            val denied = bySource.getValue(source).ids.toMutableSet()
            val missing = list.groups.keys.toMutableSet()
            val links = mutableMapOf<String, MutableSet<String>>()
            var incomplete = false
            for (row in installed[source].orEmpty()) {
                val key = guideDigest(row.id)
                val locked = key in list.groups
                if (locked) {
                    missing.remove(key)
                    if (row.pageLoading || row.hasNextPage || row.pagePrompt != null || row.items.isEmpty() ||
                        row.type?.let(LiveTypes::contains) != true) incomplete = true
                }
                for (item in row.items) {
                    if (locked) {
                        if (item.id.isBlank() || item.liveSource != null && item.liveSource != source) incomplete = true
                        denied.addStation(item)
                    }
                    if (item.liveAliases.isEmpty()) continue
                    val id = liveIdentity(item.id)
                    for (alias in item.liveAliases) {
                        links.getOrPut(id) { mutableSetOf() }.add(alias)
                        links.getOrPut(alias) { mutableSetOf() }.add(id)
                    }
                }
            }
            // A fresh partial page can add blocked IDs but cannot clear the last observed ones.
            // No prior publication can grant access or cross a viewer or lock change.
            if ((incomplete || missing.isNotEmpty() || source !in installed) && previous?.playlists?.get(source) == list) {
                denied.addAll(previous.bySource[source]?.ids.orEmpty())
            }
            if (links.isNotEmpty()) {
                val pending = ArrayDeque(denied)
                while (pending.isNotEmpty()) {
                    for (alias in links[pending.removeFirst()].orEmpty()) if (denied.add(alias)) pending.addLast(alias)
                }
            }
            LiveGroupAccess(denied, incomplete || missing.isNotEmpty())
        })
    }

    /** An unbound save or deep link cannot identify a different installation by itself. */
    fun allowsGeneral(type: MediaType, id: String): Boolean = !protected ||
        (!unavailable && !unresolved && !LiveTypes.contains(type.id) && liveIdentity(id) !in ids)

    fun allowsSource(source: String): Boolean = !unavailable && bySource[source]?.incomplete != true

    fun allowsStation(source: String, id: String): Boolean = allowsSource(source) &&
        bySource[source]?.ids?.contains(liveIdentity(id)) != true

    fun allowsMetadata(source: String, meta: JSONObject): Boolean {
        val access = bySource[source] ?: return !unavailable
        return !access.incomplete && !meta.liveTitleEvidence() && liveIdentity(meta.optString("id")) !in access.ids &&
            meta.liveAliases().none(access.ids::contains)
    }

    private fun allows(source: String?, type: MediaType, id: String, aliases: Set<String>, video: String? = null): Boolean {
        if (!protected) return true
        if (unavailable || LiveTypes.contains(type.id)) return false
        val denied = if (source == null) {
            if (unresolved) return false
            ids
        } else {
            val known = bySource[source] ?: return true
            if (known.incomplete) return false
            known.ids
        }
        return liveIdentity(id) !in denied && aliases.none { it in denied } &&
            (video == null || liveIdentity(video) !in denied)
    }

    fun <T> generalProviders(
        enabled: List<T>, type: MediaType, id: String, video: String? = null, source: (T) -> String,
    ): List<T> = if (!protected) enabled else enabled.filter { allows(source(it), type, id, emptySet(), video) }

    fun allowsGeneral(item: MetaItem, source: String? = item.liveSource): Boolean = !protected ||
        !item.liveEvidence && (item.liveSource == null || item.liveSource == source) &&
            allows(source, item.type, item.id, item.liveAliases, item.preferredEpisode?.videoIdentity)

    fun allowsGeneral(detail: MetaDetail): Boolean = !protected ||
        !detail.liveEvidence && allows(detail.liveSource, detail.type, detail.id, detail.liveAliases, detail.movieVideoId) &&
        detail.videos.none { !allows(detail.liveSource, detail.type, it.id, emptySet()) } &&
        detail.libraryItem?.videoId?.let { allows(null, detail.type, it, emptySet()) } != false

    fun generalStreams(rows: List<StreamGroup>): List<StreamGroup> = if (!protected) rows else rows.mapNotNull { group ->
        val source = group.base.takeIf { it.isNotBlank() }?.let(::guideDigest)
        if (source == null && unresolved || source != null && !allowsSource(source)) return@mapNotNull null
        val denied = if (source == null) ids else bySource[source]?.ids.orEmpty()
        val sources = group.streams.filterNot { it.liveEvidence || it.liveAliases.any(denied::contains) }
        if (sources.isEmpty()) null else group.copy(streams = sources)
    }

    fun generalDiscover(result: DiscoverResult): DiscoverResult {
        if (!protected) return result
        val types = result.filters.types.filterNot { LiveTypes.contains(it.label) }
        if (result.filters.types.any { it.selected && LiveTypes.contains(it.label) }) {
            return DiscoverResult(filters = DiscoverFilters(types = types), owner = result.owner)
        }
        return result.copy(items = generalItems(result.items), filters = result.filters.copy(types = types))
    }

    fun generalRelations(items: List<MediaRelation>) =
        if (!protected) items else items.filter { allowsGeneral(it.item) }

    /** The general Add-ons route cannot expose a protected endpoint or replace it via QR. */
    fun protectsSource(addon: InstalledAddon): Boolean {
        if (!settings && playlists.isEmpty()) return false
        return try {
            protectsManifest(addon.transportUrl, JSONObject(addon.rawDescriptorJson).getJSONObject("manifest"))
        } catch (_: Exception) {
            settings || guideDigest(addon.transportUrl) in playlists
        }
    }

    fun protectsManifest(url: String, manifest: JSONObject): Boolean {
        if (playlists.isNotEmpty() && guideDigest(url) in playlists) return true
        if (!settings) return false
        if (url.startsWith("https://iptv.vortx.tv/", ignoreCase = true)) return true
        for (key in listOf("types", "catalogs", "resources")) {
            val list = manifest.optJSONArray(key) ?: continue
            for (index in 0 until list.length()) {
                val entry = list.optJSONObject(index)
                if (LiveTypes.contains(entry?.optString("type") ?: list.optString(index))) return true
                val types = entry?.optJSONArray("types") ?: continue
                if ((0 until types.length()).any { LiveTypes.contains(types.optString(it)) }) return true
            }
        }
        return false
    }

    // Saved library rows have no installation handle. Filter the IDs we can establish
    // without hiding the entire library because an unrelated provider is offline.
    // This projection never grants a metadata, source or playback request.
    fun storedItems(items: List<MetaItem>) = when {
        !protected -> items
        unavailable -> emptyList()
        else -> items.filter { item ->
            if (item.liveSource != null) allowsGeneral(item)
            else !item.liveEvidence && (item.type == MediaType.MOVIE || item.type == MediaType.SERIES) &&
                liveIdentity(item.id) !in ids && item.liveAliases.none(ids::contains) &&
                item.preferredEpisode?.videoIdentity?.let { liveIdentity(it) !in ids } != false
        }
    }

    fun generalItems(items: List<MetaItem>) =
        if (!protected) items else items.filter { allowsGeneral(it) }

    fun generalRows(rows: List<Catalog>): List<Catalog> = if (!protected) rows else rows.mapNotNull { row ->
        if (row.type?.let(LiveTypes::contains) == true) return@mapNotNull null
        val source = LiveGuidePolicy.listingBase(row)?.let(::guideDigest)
        if (source != null && !allowsSource(source)) return@mapNotNull null
        val items = if (source == null) generalItems(row.items) else row.items.filter { allowsGeneral(it, source) }
        if (items.isEmpty() && row.items.isNotEmpty()) null else row.copy(items = items)
    }

    /** Keep both the saved membership and new arrivals out of every alias. Unknown lists and
     * incomplete protected groups cannot establish that another row is safe for this viewer. */
    class Projection(val rows: List<LiveStationBoard.Rail>, val incomplete: Boolean)

    fun visible(rows: List<LiveStationBoard.Rail>): Projection {
        if (!protected) return Projection(rows, false)
        if (unavailable) return Projection(emptyList(), false)
        val visible = rows.mapNotNull { row ->
            val source = row.source ?: return@mapNotNull null
            val list = playlists[source] ?: return@mapNotNull row
            val access = bySource.getValue(source)
            if (access.incomplete || row.id in list.groups) return@mapNotNull null
            val items = row.items.filterNot { liveIdentity(it.item.id) in access.ids || it.item.liveAliases.any(access.ids::contains) }
            if (items.isEmpty() && row.items.isNotEmpty()) null else row.copy(items = items)
        }
        return Projection(visible, bySource.values.any { it.incomplete })
    }

    /** Versioned and bounded. Only opaque playlist, group and station digests are written. */
    fun encode(): String {
        require(!unavailable && current == null)
        val lists = JSONObject()
        for ((source, value) in playlists) {
            val groups = JSONObject()
            value.groups.forEach { (key, ids) -> groups.put(checked(key), array(ids)) }
            lists.put(checked(source), JSONObject().put("groups", groups).put("channels", array(value.channels)))
        }
        return JSONObject().put("version", 1).put("settings", settings).put("lists", lists).toString()
            .also { require(it.length <= MAX_LENGTH) }
    }

    companion object {
        val denied = LiveLockRules(settings = true, unavailable = true)
        private const val MAX_LENGTH = 4_000_000
        private val digest = Regex("[0-9a-f]{64}")
        private fun checked(key: String) = key.also { require(digest.matches(it)) }
        private fun array(ids: Set<String>) = JSONArray().apply { ids.forEach { put(checked(it)) } }

        fun decode(text: String?): LiveLockRules {
            if (text == null) return LiveLockRules()
            if (text.length > MAX_LENGTH || !text.endsWith('}')) return denied
            return try {
                fun ids(array: JSONArray) = List(array.length()) { checked(array.get(it) as String) }.toSet()
                val input = org.json.JSONTokener(text)
                val data = input.nextValue() as JSONObject
                require(input.nextClean() == '\u0000')
                require(data.opt("version") == 1 && data.length() == 3)
                val lists = data.getJSONObject("lists")
                val rules = LiveLockRules(data.get("settings") as Boolean, lists.keys().asSequence().associate { source ->
                    val list = lists.getJSONObject(source)
                    require(list.length() == 2)
                    val groups = list.getJSONObject("groups")
                    checked(source) to LivePlaylistLocks(groups.keys().asSequence().associate {
                        checked(it) to ids(groups.getJSONArray(it))
                    }, ids(list.getJSONArray("channels"))).also { require(!it.empty) }
                })
                rules
            } catch (_: Exception) {
                denied
            }
        }
    }
}

/** One system credential result for one explicitly opened editing route. No playback permission. */
internal class LiveLockChallenge(
    private val owner: ContinueWatchingOwner, private val source: String?, private val route: Any,
    private val current: () -> Boolean, private val elapsed: () -> Long,
) {
    private val launched = elapsed()
    @Volatile private var closed = false
    private var answered = false
    @Volatile private var approved: Grant? = null

    @Synchronized
    fun finish(confirmed: Boolean): Grant? {
        if (answered || closed) return null
        answered = true
        val now = elapsed()
        return if (confirmed && now - launched in 0 until WINDOW && current()) Grant(now).also { approved = it } else null
    }

    fun close() { closed = true; approved = null }

    inner class Grant internal constructor(private val issued: Long) {
        fun permits(viewer: ContinueWatchingOwner, playlist: String?, screen: Any): Boolean {
            if (approved !== this || closed || viewer != owner || playlist != source || screen !== route) return false
            if (elapsed() - issued !in 0 until WINDOW || !current()) {
                close()
                return false
            }
            return !closed
        }
    }

    companion object { const val WINDOW = 120_000L }
}

/** A failed read can never be treated as a missing lock. Stored separately from the clearable
 * Live TV layout so signing out cannot reset another account's family controls. */
internal class LiveLockStore(private val directory: File) {
    internal class Snapshot(val slot: String, val rules: LiveLockRules)
    private val cache = mutableMapOf<String, Snapshot>()
    // Credential editors depend on saved rules only. A programme refresh must retire a
    // stale board without tearing down an authorised playlist transaction in progress.
    private val saved = MutableStateFlow(Any())
    val savedChanges = saved.asStateFlow()
    private val publication = MutableStateFlow(Any())
    val changes = publication.asStateFlow()
    private val content = MutableStateFlow(Any())
    val contentChanges = content.asStateFlow()
    fun membershipChanged() {
        publication.value = Any()
        content.value = Any()
    }

    private fun path(slot: String) = File(directory, "live-locks-$slot")

    @Synchronized
    fun read(slot: String): Snapshot = cache.getOrPut(slot) {
        val rules = try {
            require(slot.length == 64 && slot.all { it in '0'..'9' || it in 'a'..'f' })
            val file = path(slot)
            if (Files.notExists(file.toPath())) LiveLockRules()
            else if (!file.isFile || file.length() !in 1..4_000_000) LiveLockRules.denied
            else LiveLockRules.decode(file.readText())
        } catch (_: Exception) { LiveLockRules.denied }
        Snapshot(slot, rules)
    }

    // Owner admission may need the session monitor. Never call it while holding the read-cache lock.
    private val writer = Any()
    fun save(
        expected: Snapshot, owner: ContinueWatchingOwner, source: String?, route: Any,
        grant: LiveLockChallenge.Grant, playlist: LivePlaylistLocks? = null, settings: Boolean? = null,
    ): Boolean = synchronized(writer) {
        fun current() = expected.slot == owner.accountSlot && read(expected.slot) === expected &&
            grant.permits(owner, source, route)
        if (!current() || expected.rules.unavailable) return false
        val next = when {
            source != null && playlist != null && settings == null -> expected.rules.withPlaylist(source, playlist)
            source == null && settings != null && playlist == null -> expected.rules.copy(settings = settings)
            else -> return false
        }
        val target = path(expected.slot)
        val pending = File(directory, target.name + ".pending")
        try {
            pending.writeText(next.encode())
            if (!current()) return false
            synchronized(this) {
                Files.move(pending.toPath(), target.toPath(), StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
                cache[expected.slot] = Snapshot(expected.slot, next)
            }
            saved.value = Any()
            publication.value = Any()
            if (expected.rules.playlists != next.playlists) content.value = Any()
            true
        } catch (_: Exception) {
            false
        } finally {
            pending.delete()
        }
    }
}
