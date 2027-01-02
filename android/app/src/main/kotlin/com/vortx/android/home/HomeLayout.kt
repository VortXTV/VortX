package com.vortx.android.home

import java.security.MessageDigest
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject

/** A local arrangement over the profile's admitted Home catalogues. IDs are opaque on disk and in UI keys. */
internal data class HomeLayout(
    val folders: List<Folder> = emptyList(),
    val order: List<String> = emptyList(),
    val pinned: Set<String> = emptySet(),
    val hidden: Set<String> = emptySet(),
    val watch: HomeWatchOptions = HomeWatchOptions(),
    /** Row -> digest of its exact installation, manifest and selected option. Never persist manifest text. */
    val genres: Map<String, String> = emptyMap(),
    val releaseSources: Set<String> = emptySet(),
    val rowStyles: Map<String, HomeRowStyle> = emptyMap(),
    val hideRepeats: Boolean = true,
    val automaticReleases: Boolean = releaseSources.isEmpty(),
) {
    val releasesEnabled get() = automaticReleases || releaseSources.isNotEmpty()

    data class Folder(val id: String, val name: String, val members: List<String>)
    data class Section<T>(val id: String, val folder: Folder?, val rows: List<T>)

    /** Reuses original rows (including pagination leases). Unavailable members stay saved, never manufactured. */
    fun <T> sections(rows: List<T>, editor: Boolean = false, key: (T) -> String): List<Section<T>> {
        val byId = linkedMapOf<String, T>()
        rows.forEach { row -> byId.putIfAbsent(key(row), row) }
        val membership = folders.flatMap { folder -> folder.members.map { it to folder } }.toMap()
        val ranks = order.withIndex().associate { it.value to it.index }
        val seen = hashSetOf<String>()
        val result = buildList<Section<T>> {
            for ((id, row) in byId) {
                val folder = membership[id]
                val root = folder?.id ?: id
                if (!seen.add(root) || !editor && root in hidden) continue
                if (folder == null) {
                    add(Section(root, null, listOf(row)))
                } else {
                    val members = folder.members.filter { editor || it !in hidden }
                        .sortedByDescending { it in pinned }.mapNotNull(byId::get)
                    if (members.isNotEmpty()) add(Section(root, folder, members))
                }
            }
            if (editor) folders.filter { it.id !in seen }.forEach { add(Section(it.id, it, emptyList())) }
        }
        return result.sortedWith(compareByDescending<Section<T>> { it.id in pinned }.thenBy { ranks[it.id] ?: Int.MAX_VALUE })
    }

    fun resetLayout() = HomeLayout(releaseSources = releaseSources, automaticReleases = automaticReleases)
    fun resetRowStyles() = copy(rowStyles = emptyMap(), hideRepeats = true)
    fun setRowStyle(id: String, style: HomeRowStyle): HomeLayout {
        val next = if (style == HomeRowStyle()) rowStyles - id else rowStyles + (id to style)
        return copy(rowStyles = next).validatedOr(this)
    }

    fun toggleReleaseSource(id: String) =
        copy(releaseSources = releaseSources.toggled(id), automaticReleases = false).validatedOr(this)

    fun selectGenre(row: String, option: String?): HomeLayout =
        copy(genres = if (option == null) genres - row else genres + (row to option)).validatedOr(this)

    fun toggleHidden(id: String) = copy(hidden = hidden.toggled(id)).validatedOr(this)
    fun togglePin(id: String) = copy(pinned = pinned.toggled(id)).validatedOr(this)
    private fun Set<String>.toggled(id: String) = if (id in this) this - id else this + id

    /** Siblings come from the displayed list, so a move cannot jump a pin boundary or drop unseen entries. */
    fun move(siblings: List<String>, id: String, delta: Int): HomeLayout {
        val from = siblings.indexOf(id)
        val to = from + delta
        if (from < 0 || delta !in listOf(-1, 1) || to !in siblings.indices ||
            (id in pinned) != (siblings[to] in pinned)) return this
        val moved = siblings.toMutableList().apply { add(to, removeAt(from)) }
        val listed = moved.toHashSet()
        val parent = folders.firstOrNull { id in it.members }
        if (parent != null) {
            if (!parent.members.containsAll(siblings)) return this
            return copy(folders = folders.map {
                if (it === parent) it.copy(members = moved + it.members.filterNot(listed::contains)) else it
            }).validatedOr(this)
        }
        return copy(order = moved + order.filterNot(listed::contains)).validatedOr(this)
    }

    /** One row has one Home location. Regrouping it only removes the old folder if its last member leaves. */
    fun group(id: String, name: String, members: List<String>): HomeLayout {
        val title = name.trim()
        if (!validName(title) || !folderId.matches(id) || members.isEmpty() || members.size > MAX_ROWS) return this
        val target = folders.firstOrNull { it.id == id }
        val adding = members.toSet()
        val next = Folder(id, title, (target?.members.orEmpty() + adding).distinct())
        val updated = folders.mapNotNull { folder ->
            if (folder.id == id) next
            else folder.copy(members = folder.members.filterNot(adding::contains)).takeIf { it.members.isNotEmpty() }
        } + if (target == null) listOf(next) else emptyList()
        val first = order.indexOfFirst { it in adding }
        val placement = if (first >= 0 && target == null) order.toMutableList().apply { add(first, id) } else order
        return copy(folders = updated, order = placement).cleaned().validatedOr(this)
    }

    fun assign(row: String, folder: String?): HomeLayout {
        if (folder != null) {
            val target = folders.singleOrNull { it.id == folder } ?: return this
            return group(folder, target.name, listOf(row))
        }
        return copy(folders = folders.mapNotNull {
            it.copy(members = it.members - row).takeIf { remaining -> remaining.members.isNotEmpty() }
        }).cleaned()
    }

    fun rename(id: String, name: String): HomeLayout {
        val title = name.trim()
        if (!validName(title)) return this
        return copy(folders = folders.map { if (it.id == id) it.copy(name = title) else it })
    }

    fun remove(id: String): HomeLayout {
        val folder = folders.singleOrNull { it.id == id } ?: return this
        val next = if (id in order) order.filterNot { it in folder.members }
            .flatMap { if (it == id) folder.members else listOf(it) } else order
        return copy(folders = folders - folder, order = next).cleaned().validatedOr(this)
    }

    /** Keep unrelated local choices. Imported members move as a unit in the original collection order. */
    fun importFolders(incoming: List<Folder>, pins: Set<String>, filters: Map<String, String> = emptyMap()): HomeLayout? {
        if (incoming.isEmpty()) return this
        val ids = incoming.mapTo(linkedSetOf()) { it.id }
        val moved = incoming.flatMapTo(hashSetOf()) { it.members }
        val others = folders.filterNot { it.id in ids }.mapNotNull { folder ->
            folder.copy(members = folder.members.filterNot(moved::contains)).takeIf { it.members.isNotEmpty() }
        }
        return copy(folders = incoming + others, order = ids.toList() + order.filterNot(ids::contains),
            pinned = (pinned - ids) + pins, genres = (genres - moved) + filters.filterKeys { it in moved }).cleaned().takeIf { it.valid() }
    }

    private fun cleaned(): HomeLayout {
        val remaining = folders.mapTo(hashSetOf()) { it.id }
        fun keep(id: String) = !id.startsWith("f:") || id in remaining
        return copy(order = order.filter(::keep), pinned = pinned.filterTo(hashSetOf(), ::keep),
            hidden = hidden.filterTo(hashSetOf(), ::keep))
    }

    private fun valid(): Boolean {
        if (folders.size > MAX_FOLDERS || listOf(order.size, hidden.size, pinned.size).any { it > MAX_KEYS }) return false
        if (rowStyles.size > MAX_ROWS || rowStyles.keys.any { !rowId.matches(it) }) return false
        if (releaseSources.size > MAX_RELEASE_SOURCES || releaseSources.any { !rowId.matches(it) }) return false
        if (genres.size > MAX_GENRES || genres.any { !rowId.matches(it.key) || !genreId.matches(it.value) }) return false
        val ids = hashSetOf<String>()
        val members = hashSetOf<String>()
        for (folder in folders) {
            if (!folderId.matches(folder.id) || !ids.add(folder.id) || !validName(folder.name) ||
                folder.members.isEmpty() || folder.members.size > MAX_ROWS - members.size ||
                folder.members.any { !rowId.matches(it) || !members.add(it) }) return false
        }
        fun known(id: String) = id in ids || rowId.matches(id)
        return order.distinct().size == order.size && order.all(::known) && hidden.all(::known) && pinned.all(::known)
    }
    private fun validatedOr(previous: HomeLayout) = if (valid()) this else previous

    fun encode(): String {
        require(valid())
        val groups = JSONArray()
        folders.forEach { folder ->
            groups.put(JSONObject().put("id", folder.id).put("name", folder.name).put("rows", JSONArray(folder.members)))
        }
        return JSONObject().put("version", 1).put("folders", groups).put("order", JSONArray(order))
            .put("pinned", JSONArray(pinned.toList())).put("hidden", JSONArray(hidden.toList()))
            .apply { if (releaseSources.isNotEmpty()) put("releaseSources", JSONArray(releaseSources.toList())) }
            .apply { if (watch != HomeWatchOptions()) put("watch", watch.encode()) }
            .apply {
                put("hideRepeats", hideRepeats)
                put("automaticReleases", automaticReleases)
                if (rowStyles.isNotEmpty()) put("rowStyles", JSONObject().also { styles ->
                    rowStyles.forEach { (key, style) -> styles.put(key, style.encode()) }
                })
            }
            .apply { if (genres.isNotEmpty()) put("genres", JSONObject(genres)) }.toString()
    }

    companion object {
        const val MAX_ROWS = 4096
        const val MAX_RELEASE_SOURCES = 128
        const val MAX_FOLDERS = 100
        const val MAX_GENRES = 512
        private val genreId = Regex("g:[a-f0-9]{64}")
        const val NAME_LIMIT = 60
        private const val MAX_KEYS = MAX_ROWS + MAX_FOLDERS
        const val MAX_CHARS = 1_300_000
        private val rowId = Regex("r:[a-f0-9]{64}")
        private val folderId = Regex("f:[a-f0-9]{64}")
        private val secret = Regex("://|(?:^|[?&\\s])(token|key|api[_-]?key|auth|password)=|/manifest\\.json", RegexOption.IGNORE_CASE)
        fun validLabel(value: String): Boolean = value.isNotBlank() && value.length <= 1024 &&
            value.none(Char::isISOControl) && !secret.containsMatchIn(value)
        private val unsafeName = Regex(
            """[\u202a-\u202e\u2066-\u2069]|www\.|(?:auth(?:orization)?|access|session|cookie|token|password|secret|api[_-]?key|key|credentials?)\s*[:=]|bearer\s+|[a-z0-9_-]{32,}""",
            RegexOption.IGNORE_CASE,
        )
        fun validDisplayName(value: String): Boolean = value == value.trim() &&
            validLabel(value) && !unsafeName.containsMatchIn(value)
        fun validName(value: String): Boolean = value.length <= NAME_LIMIT && validDisplayName(value)
        private fun hash(value: String) = MessageDigest.getInstance("SHA-256").digest(value.toByteArray()).toHexString()
        fun rowKey(key: String) = "r:" + hash(key)
        fun genreKey(row: String, manifest: String, value: String) = "g:" + hash("$row:${manifest.length}:$manifest:$value")
        fun folderKey(seed: String) = "f:" + hash(seed)
        fun ownerKey(account: String, profile: String) = hash("layout:${account.length}:$account:$profile")
        val bingeCat = folderKey("bingecat")

        fun decode(raw: String?): HomeLayout {
            if (raw.isNullOrEmpty() || raw.length > MAX_CHARS || !raw.startsWith('{')) return HomeLayout()
            // The stored schema is shallow. Reject pathological nesting before entering org.json.
            var depth = 0
            var quoted = false
            var escaped = false
            for (char in raw) {
                if (escaped) { escaped = false; continue }
                if (quoted && char == '\\') { escaped = true; continue }
                if (char == '"') quoted = !quoted
                if (!quoted && (char == '[' || char == '{') && ++depth > 4) return HomeLayout()
                if (!quoted && (char == ']' || char == '}') && --depth < 0) return HomeLayout()
            }
            if (quoted || depth != 0) return HomeLayout()
            return try {
                val value = JSONObject(raw)
                if (value.opt("version") != 1) return HomeLayout()
                fun JSONArray.strings(): List<String> {
                    require(length() <= MAX_KEYS)
                    return List(length()) { get(it) as String }
                }
                val saved = value.optJSONArray("releaseSources")
                val releases = if (saved == null || saved.length() > MAX_RELEASE_SOURCES) emptySet() else {
                    List(saved.length()) { saved.opt(it) as? String ?: "" }
                        .takeIf { it.all(rowId::matches) }?.toSet().orEmpty()
                }
                val styles = buildMap {
                    val entries = value.optJSONObject("rowStyles") ?: return@buildMap
                    if (entries.length() > MAX_ROWS) return@buildMap
                    for (key in entries.keys()) {
                        if (!rowId.matches(key)) continue
                        val style = HomeRowStyle.decode(entries.optJSONObject(key) ?: continue)
                        if (style != HomeRowStyle()) put(key, style)
                    }
                }
                val folders = value.getJSONArray("folders")
                require(folders.length() <= MAX_FOLDERS)
                val genres = if (!value.has("genres")) emptyMap() else value.getJSONObject("genres").let { saved ->
                    require(saved.length() <= MAX_GENRES)
                    saved.keys().asSequence().associateWith { saved.get(it) as String }
                }
                HomeLayout(List(folders.length()) { index ->
                    val item = folders.getJSONObject(index)
                    Folder(item.get("id") as String, item.get("name") as String, item.getJSONArray("rows").strings())
                }, value.getJSONArray("order").strings(), value.getJSONArray("pinned").strings().toSet(),
                    value.getJSONArray("hidden").strings().toSet(),
                    HomeWatchOptions.decode(value.optJSONObject("watch")), genres, releaseSources = releases,
                    // Older custom layouts omitted both preferences when the shelves and deduplication were off.
                    rowStyles = styles, hideRepeats = value.opt("hideRepeats") == true,
                    automaticReleases = saved == null && value.opt("automaticReleases") == true).validatedOr(HomeLayout())
            } catch (_: Exception) { HomeLayout() }
        }
    }
}

/** Captures both the account mount and profile access. A stale callback never adopts a replacement viewer. */
internal class HomeLayoutStore(
    private val current: () -> Owner?,
    private val load: (String) -> String?,
    private val persist: (String, String?) -> Unit,
) {
    data class Owner(val account: String, val profile: String, val mount: Any, val access: Any) {
        val key = HomeLayout.ownerKey(account, profile)
        fun admitsNative(principal: String, profileId: String) =
            principal.equals("account.$account", ignoreCase = true) && profileId == profile
        override fun toString() = "HomeLayoutOwner"
    }
    private var cached: Pair<Owner, HomeLayout>? = null
    private val changes = MutableStateFlow(0L)
    val revision = changes.asStateFlow()
    // Release and row presentation choices only project published rows. Keep the visit and its page grants.
    private val releaseChanges = MutableStateFlow(0L)
    val releaseRevision = releaseChanges.asStateFlow()
    fun owner(): Owner? = current()
    fun isCurrent(owner: Owner) = owner == current()
    @Synchronized fun read(owner: Owner): HomeLayout {
        if (!isCurrent(owner)) return HomeLayout()
        cached?.takeIf { it.first == owner }?.let { return it.second }
        val layout = HomeLayout.decode(load(owner.key))
        cached = owner to layout
        return if (isCurrent(owner)) layout else HomeLayout()
    }
    @Synchronized fun forget(account: String, profile: String) {
        val key = HomeLayout.ownerKey(account, profile)
        persist(key, null)
        if (cached?.first?.key == key) cached = null
        changes.value++
    }

    fun save(
        owner: Owner, layout: HomeLayout, expectedRevision: Long = changes.value,
        expectedReleaseRevision: Long = releaseChanges.value,
    ): Boolean = prepare(owner, layout, expectedRevision, expectedReleaseRevision).invoke()

    /** Encoding is done outside the import gateway's short final publication admission. */
    fun prepare(
        owner: Owner, layout: HomeLayout, expectedRevision: Long, expectedReleaseRevision: Long = releaseChanges.value,
    ): () -> Boolean {
        val previous = read(owner)
        val presentationOnly = previous != layout && previous.copy(
            releaseSources = layout.releaseSources, automaticReleases = layout.automaticReleases,
            rowStyles = layout.rowStyles, hideRepeats = layout.hideRepeats,
        ) == layout
        val raw = if (layout == HomeLayout()) null else layout.encode()
        return {
            synchronized(this) {
                if ((raw?.length ?: 0) > HomeLayout.MAX_CHARS || expectedRevision != changes.value ||
                    expectedReleaseRevision != releaseChanges.value || !isCurrent(owner)) false
                else {
                    persist(owner.key, raw)
                    cached = owner to layout
                    if (presentationOnly) releaseChanges.value++ else changes.value++
                    true
                }
            }
        }
    }
}

internal class HomeLayoutAccess(
    private val store: HomeLayoutStore,
    val owner: HomeLayoutStore.Owner,
    private val revision: Long,
    val syncedHidden: Set<String> = emptySet(),
    private val mounted: Any? = null,
    private val unchanged: () -> Boolean = { true },
) {
    val releaseRevision = store.releaseRevision
    private val releasesAtOpen = releaseRevision.value
    val layout = store.read(owner)
    val hiddenRowsAndFolders = syncedHidden + layout.hidden + layout.folders.filter { it.id in layout.hidden }.flatMap { it.members }
    fun visible(row: String) = row !in hiddenRowsAndFolders
    fun isCurrent() = store.isCurrent(owner)
    fun isSnapshotCurrent() = isCurrent() && revision == store.revision.value && unchanged()
    fun admits(mount: Any, profile: String) = mounted === mount && owner.profile == profile && isSnapshotCurrent()
    fun isReleaseCurrent() = isSnapshotCurrent() && releasesAtOpen == releaseRevision.value
    fun forReleases() = if (releasesAtOpen == releaseRevision.value) this
        else HomeLayoutAccess(store, owner, revision, syncedHidden, mounted, unchanged)

    // All writers replace the entire document, including delayed folder imports.
    fun save(next: HomeLayout) = isReleaseCurrent() && store.save(owner, next, revision, releasesAtOpen)
    fun prepare(next: HomeLayout): () -> Boolean {
        val write = store.prepare(owner, next, revision, releasesAtOpen)
        return { isReleaseCurrent() && write() }
    }
}
