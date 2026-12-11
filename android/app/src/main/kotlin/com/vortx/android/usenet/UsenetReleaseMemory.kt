package com.vortx.android.usenet

import android.content.SharedPreferences
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject
import java.security.MessageDigest

/**
 * What this device remembers about usenet releases it tried: a release whose articles were missing on every
 * provider (dead, for 30 days) and a release that played (for 14 days). The ranker lists known-dead rows last
 * and labels both kinds; nothing is ever hidden.
 *
 * A release is one post, however many NZB links reach it. An engine that advertises release outcomes returns
 * the post's hash with every create, so a second indexer's link to the same post shares the verdict once the
 * engine has read it. Without a hash a verdict is kept for the link alone.
 *
 * Per device, never synced. Only digests are saved: an NZB link can carry an indexer API key, so neither a
 * link nor its host is ever written. Dead verdicts are cleared when a usenet provider is added or changed (a
 * new provider may carry what the old ones lost). Thread-safe; reads never touch storage. Mirrors the Apple
 * `UsenetReleaseMemory`.
 *
 * The memory belongs to one owner: the signed-in account, or the signed-out device ([activateAccount]). Only
 * that owner reads it. Another account on the device sees an empty memory, because a played mark is viewing
 * history and a dead verdict was found on providers the next account may not share, and its first outcome
 * replaces the previous owner's memory. This is the Android form of the Apple purge at every account boundary,
 * shaped like the last played source ([com.vortx.android.profile.LastStreamStore]): nothing is erased by the
 * boundary itself, so an account that signs back in before anyone else remembered anything finds its own again.
 */
class UsenetReleaseMemory(
    private val storage: Storage,
    /** Who reads and writes the memory, as [ownerOf] names it. The session manager sets it in the app. */
    private val owner: () -> String = { activeOwner() },
    private val now: () -> Long = System::currentTimeMillis,
) {
    enum class Verdict(val wire: String) { DEAD("dead"), PLAYED("played") }

    /** Where the memory's one JSON value lives. Null clears it. */
    interface Storage {
        fun read(): String?
        fun write(value: String?)
    }

    /** The device store, one private preferences key. */
    class PreferencesStorage(private val preferences: SharedPreferences) : Storage {
        override fun read(): String? = preferences.getString(STORE_KEY, null)
        override fun write(value: String?) {
            preferences.edit().apply { if (value == null) remove(STORE_KEY) else putString(STORE_KEY, value) }.apply()
        }
    }

    internal data class Record(val verdict: Verdict, val at: Long)
    private data class Link(val post: String, val at: Long)
    /** [owner] is the digest of the owner that saved the memory ([ownerKey]); null when nothing names one. */
    private data class State(
        val links: Map<String, Link> = emptyMap(),
        val releases: Map<String, Record> = emptyMap(),
        val owner: String? = null,
    )

    /** A captured, immutable view for ranking work off the main thread. */
    class Snapshot internal constructor(
        val revision: Long,
        internal val owner: String?,
        private val links: Map<String, String>,
        private val releases: Map<String, Record>,
        private val clock: () -> Long,
    ) {
        val isEmpty: Boolean get() = releases.isEmpty()

        fun verdict(urls: List<String>): Verdict? =
            if (releases.isEmpty()) null else verdict(links, releases, urls.map(::linkKey), clock())

        companion object {
            val EMPTY = Snapshot(0, null, emptyMap(), emptyMap()) { 0L }
        }
    }

    /**
     * The release report each own-provider route attempt ended with. A route can create twice (the add-on's
     * own file pattern after a strict selection matched nothing); only its last report counts.
     */
    internal class Attempts {
        private val values = ArrayList<NativeNzbTransport.ReleaseReport?>()
        val reports: List<NativeNzbTransport.ReleaseReport?> get() = synchronized(values) { values.toList() }
        fun begin() = synchronized(values) { values += null }
        fun heard(report: NativeNzbTransport.ReleaseReport) = synchronized(values) {
            if (values.isEmpty()) values += report else values[values.lastIndex] = report
        }
    }

    private val lock = Any()
    private var state: State = load()
    private var changes = 0L
    private var captured: Snapshot? = null
    private val revisions = MutableStateFlow(0L)

    /** Advances after every change, for a source list to rebuild its ranking. */
    val changesFlow: StateFlow<Long> = revisions.asStateFlow()
    val revision: Long get() = synchronized(lock) { changes }
    val recordCount: Int get() = synchronized(lock) { visible().releases.size }

    fun snapshot(): Snapshot = synchronized(lock) {
        val current = visible()
        captured?.takeIf { it.owner == current.owner }
            ?: Snapshot(changes, current.owner, current.links.mapValues { it.value.post }, current.releases, now)
                .also { captured = it }
    }

    /**
     * The owner changed (the session manager calls this through [activateAccount]). Open source lists rebuild
     * with what the new owner remembers, and a list state ranked with the old owner's memory is no longer equal.
     */
    internal fun ownerChanged() {
        synchronized(lock) {
            changes += 1
            captured = null
        }
        revisions.value = revision
    }

    /** The memory as the current owner sees it: its own, or an empty one when another owner saved it. Under [lock]. */
    private fun visible(): State {
        val current = ownerKey(owner())
        return if (state.owner == current) state else State(owner = current)
    }

    fun verdict(urls: List<String>): Verdict? = snapshot().verdict(urls)

    /** Every attempt reached providers and the release's articles were missing on all of them. */
    fun recordDead(urls: List<String>, postHash: String?) = record(Verdict.DEAD, urls, postHash)

    /** The release played on this device. */
    fun recordPlayed(urls: List<String>, postHash: String?) = record(Verdict.PLAYED, urls, postHash)

    /** The release opened: tie its links to the post, and a dead verdict for it no longer holds. */
    fun recordOpened(urls: List<String>, postHash: String?) = mutate { current, at ->
        val (next, keys) = attach(current, urls.map(::linkKey), postHash, at)
        next.copy(releases = next.releases.filterNot { (key, record) -> key in keys && record.verdict == Verdict.DEAD })
    }

    /** Tie the links to the post the engine read, without an outcome of their own. */
    fun link(urls: List<String>, postHash: String) = mutate { current, at ->
        attach(current, urls.map(::linkKey), postHash, at).first
    }

    /** A usenet provider was added or changed: what was missing everywhere may be found now. */
    fun clearDead() = mutate { current, _ ->
        current.copy(releases = current.releases.filterValues { it.verdict != Verdict.DEAD })
    }

    /** The viewer's "Forget remembered releases". */
    fun forgetAll() = mutate { current, _ -> State(owner = current.owner) }

    /**
     * What one routed resolve teaches: an open ties the links to the post and clears a dead verdict (and keeps
     * a played verdict the engine reports); a failure is dead only when every own-provider attempt reported
     * the release missing on all providers. A timeout, an indexer refusal or an older engine teaches nothing.
     */
    internal fun remember(urls: List<String>, attempts: List<NativeNzbTransport.ReleaseReport?>, opened: Boolean) {
        val hash = attempts.mapNotNull { it?.postHash }.lastOrNull()
        if (opened) {
            val report = attempts.lastOrNull() ?: return
            if (!report.opened) return
            recordOpened(urls, report.postHash)
            if (report.remembered == Verdict.PLAYED) recordPlayed(urls, report.postHash)
        } else if (attempts.isNotEmpty() && attempts.all { it?.missingOnAllProviders == true }) {
            recordDead(urls, hash)
        } else if (hash != null) {
            link(urls, hash)
        }
    }

    private fun record(verdict: Verdict, urls: List<String>, postHash: String?) = mutate { current, at ->
        val (next, keys) = attach(current, urls.map(::linkKey), postHash, at)
        next.copy(releases = next.releases + keys.associateWith { Record(verdict, at) })
    }

    /**
     * Applies [change] to the current owner's memory. A change that changes nothing for that owner writes nothing,
     * so it never drops another owner's memory; any other change replaces it.
     */
    private fun mutate(change: (State, Long) -> State) {
        val changed = synchronized(lock) {
            val at = now()
            val current = visible()
            val next = pruned(change(current, at), at)
            if (next == current) return@synchronized false
            state = next
            changes += 1
            captured = null
            runCatching { storage.write(encode(next)) }
            true
        }
        if (changed) revisions.value = revision
    }

    private fun load(): State = runCatching { storage.read()?.let(::decode) }.getOrNull()?.let { pruned(it, now()) } ?: State()

    companion object {
        const val STORE_KEY = "vortx.usenetReleaseMemory.v1"
        const val PREFERENCES_FILE = "vortx_usenet_release_memory"
        const val DEAD_LIFETIME_MS = 30L * 86_400_000
        const val PLAYED_LIFETIME_MS = 14L * 86_400_000
        /** How many releases and how many links are kept, newest first. */
        const val CAPACITY = 600

        @Volatile private var installed: UsenetReleaseMemory? = null

        /** The process memory, installed once by the application. Null in plain unit tests. */
        fun installed(): UsenetReleaseMemory? = installed
        /** Installs the process memory; null removes it (unit tests). */
        fun install(memory: UsenetReleaseMemory?) { installed = memory }

        private const val SIGNED_OUT_OWNER = "signed-out"
        private val ownerLock = Any()
        @Volatile private var activeAccountScope: String? = null

        /**
         * The account boundary. VortXSyncManager is the sole source of account ownership and calls this wherever it
         * binds the other account stores; null (or blank) means no account is signed in. A change re-ranks open
         * source lists with the new owner's memory.
         */
        fun activateAccount(accountId: String?) {
            val next = accountId?.takeIf { it.isNotBlank() }
            synchronized(ownerLock) {
                if (next == activeAccountScope) return
                activeAccountScope = next
            }
            installed?.ownerChanged()
        }

        private fun activeOwner(): String = ownerOf(activeAccountScope)

        /** The owner name for an account id, or for the signed-out device. The two can never collide. */
        internal fun ownerOf(accountId: String?): String = accountId?.let { "account:$it" } ?: SIGNED_OUT_OWNER

        /** The saved form of an owner: a digest, so the account id is never written in the clear. */
        private fun ownerKey(owner: String): String = "o" + digest(owner)

        private fun digest(value: String): String =
            MessageDigest.getInstance("SHA-256").digest(value.toByteArray()).take(16).joinToString("") { "%02x".format(it) }

        /** One enabled provider as the memory compares it: host (trimmed, case-insensitive), port, user, TLS. */
        fun providerIdentity(host: String, port: Int, username: String, useSSL: Boolean): String =
            listOf(host.trim().lowercase(), port.toString(), username, if (useSSL) "tls" else "plain")
                .joinToString("") { "${it.toByteArray().size}:$it" }

        /**
         * True when [current] holds a provider [previous] did not: an added, edited or re-enabled one. Removing
         * or reordering providers cannot make a missing release appear.
         */
        fun providersAddedOrChanged(previous: List<String>, current: List<String>): Boolean =
            !previous.toSet().containsAll(current.toSet())

        private val digests = object : LinkedHashMap<String, String>(256, 0.75f, true) {
            override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, String>?) = size > 4_096
        }

        /** The saved form of an NZB link: a digest, never the link. Recent digests are cached, never saved. */
        internal fun linkKey(url: String): String {
            synchronized(digests) { digests[url] }?.let { return it }
            val key = digest(url)
            synchronized(digests) { digests[url] = key }
            return key
        }

        private val postHashFormat = Regex("[0-9a-f]{64}")

        /** A valid engine post hash, or null. */
        internal fun validPostHash(hash: String?): String? = hash?.takeIf { postHashFormat.matches(it) }

        private fun postKey(hash: String?): String? = validPostHash(hash)?.let { "p" + it.take(32) }

        /**
         * The release keys these links reach after tying them to [postHash] when it is a valid hash. A link
         * already tied to a post keeps reaching it; a link-only outcome moves to the post once it is known.
         */
        private fun attach(state: State, links: List<String>, postHash: String?, at: Long): Pair<State, Set<String>> {
            val post = postKey(postHash)
            val nextLinks = state.links.toMutableMap()
            val nextReleases = state.releases.toMutableMap()
            val keys = HashSet<String>()
            for (link in links) {
                if (post != null) {
                    nextLinks[link] = Link(post, at)
                    val linkOnly = nextReleases.remove("l$link")
                    if (linkOnly != null && linkOnly.at > (nextReleases[post]?.at ?: Long.MIN_VALUE)) {
                        nextReleases[post] = linkOnly
                    }
                    keys += post
                } else {
                    keys += nextLinks[link]?.post ?: "l$link"
                }
            }
            return state.copy(links = nextLinks, releases = nextReleases) to keys
        }

        private fun verdict(links: Map<String, String>, releases: Map<String, Record>, keys: List<String>, at: Long): Verdict? {
            var newest: Record? = null
            for (link in keys) {
                for (key in listOfNotNull(links[link], "l$link")) {
                    val record = releases[key] ?: continue
                    if (!isLive(record, at)) continue
                    if (record.at > (newest?.at ?: Long.MIN_VALUE)) newest = record
                }
            }
            return newest?.verdict
        }

        private fun isLive(record: Record, at: Long): Boolean =
            at - record.at < if (record.verdict == Verdict.DEAD) DEAD_LIFETIME_MS else PLAYED_LIFETIME_MS

        /** Drops expired outcomes and links, then keeps the newest [CAPACITY] of each. */
        private fun pruned(state: State, at: Long): State {
            var releases = state.releases.filterValues { isLive(it, maxOf(at, it.at)) }
            var links = state.links.filterValues { at - it.at < DEAD_LIFETIME_MS || it.at > at }
            if (releases.size > CAPACITY) {
                releases = releases.entries.sortedByDescending { it.value.at }.take(CAPACITY).associate { it.key to it.value }
            }
            if (links.size > CAPACITY) {
                links = links.entries.sortedByDescending { it.value.at }.take(CAPACITY).associate { it.key to it.value }
            }
            return state.copy(links = links, releases = releases)
        }

        private fun encode(state: State): String? {
            if (state.links.isEmpty() && state.releases.isEmpty()) return null
            val links = JSONObject()
            state.links.forEach { (key, link) -> links.put(key, JSONObject().put("post", link.post).put("at", link.at)) }
            val releases = JSONObject()
            state.releases.forEach { (key, record) ->
                releases.put(key, JSONObject().put("verdict", record.verdict.wire).put("at", record.at))
            }
            return JSONObject().put("owner", state.owner).put("links", links).put("releases", releases).toString()
        }

        private fun decode(raw: String): State {
            val value = JSONObject(raw)
            val links = HashMap<String, Link>()
            value.optJSONObject("links")?.let { all ->
                all.keys().forEach { key ->
                    val link = all.optJSONObject(key) ?: return@forEach
                    val post = link.optString("post")
                    if (post.startsWith("p") && link.has("at")) links[key] = Link(post, link.optLong("at"))
                }
            }
            val releases = HashMap<String, Record>()
            value.optJSONObject("releases")?.let { all ->
                all.keys().forEach { key ->
                    val record = all.optJSONObject(key) ?: return@forEach
                    val verdict = Verdict.entries.firstOrNull { it.wire == record.optString("verdict") } ?: return@forEach
                    if (record.has("at")) releases[key] = Record(verdict, record.optLong("at"))
                }
            }
            val owner = value.optString("owner").takeIf { it.startsWith("o") }
            return State(links, releases, owner)
        }
    }
}
