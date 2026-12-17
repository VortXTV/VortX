package com.vortx.android.usenet

import android.content.SharedPreferences
import com.vortx.android.config.RemoteConfig
import com.vortx.android.engine.VortxServer
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject
import java.security.MessageDigest
import java.util.UUID

/**
 * A direct missing verdict can retire a playback mark. A hint about another listing never does.
 * The legacy memory shares marks by post. When releaseOutcomes is enabled, the engine can only say
 * that a listing opened. Playback started requires a rendered frame for the exact indexed native create.
 * Only a matching row can read the proof. Every mirror must be missing to sink that row.
 *
 * Per device, never synced. Only digests are saved: an NZB link can carry an indexer API key, so neither a
 * link nor its host is ever written. Dead verdicts are cleared when a usenet provider is added or changed (a
 * new provider may carry what the old ones lost). Thread-safe; reads never touch storage. Mirrors the Apple
 * `UsenetReleaseMemory`.
 *
 * Every owner change owes the engine's forget of its device-wide book ([activateAccount]), and so does a launch
 * whose first owner is not the one the book was last left by: the device records that owner, and only once the
 * debt for it is on disk. The debt is saved before the engine is asked and stays owed across a quit until an
 * engine confirms it; meanwhile nothing the engine answers is taken, and every lookup asks the engine to forget
 * first ([UsenetOutcomeLookups]).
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
    nativeFeatures: Int? = if (storage is PreferencesStorage) VortxServer.protectedFeatures else null,
    private val now: () -> Long = System::currentTimeMillis,
) {
    enum class Verdict(val wire: String) { DEAD("dead"), PLAYED("played"), OPENED("opened") }

    /**
     * Where the memory's one JSON value lives, and apart from it the engine forget owed and the owner the engine's
     * book was last left by. Null clears a value.
     */
    interface Storage {
        fun read(): String?
        fun write(value: String?)
        /** The token of the account boundary whose engine forget no engine confirmed yet. */
        fun readForgetOwed(): String?
        /** Written before the engine is asked, and on disk before it returns; throws when it is not on disk. */
        fun writeForgetOwed(token: String?)
        /** The owner ([ownerKey]) whose releases the engine's book may hold since its last owed forget. */
        fun readBookOwner(): String?
        /** On disk before it returns; throws when it is not. */
        fun writeBookOwner(owner: String)
    }

    /** The device store: private preferences keys. */
    class PreferencesStorage(private val preferences: SharedPreferences) : Storage {
        override fun read(): String? = preferences.getString(STORE_KEY, null)
        override fun write(value: String?) {
            preferences.edit().apply { if (value == null) remove(STORE_KEY) else putString(STORE_KEY, value) }.apply()
        }
        override fun readForgetOwed(): String? = preferences.getString(FORGET_OWED_KEY, null)
        override fun writeForgetOwed(token: String?) = commit {
            if (token == null) remove(FORGET_OWED_KEY) else putString(FORGET_OWED_KEY, token)
        }
        override fun readBookOwner(): String? = preferences.getString(BOOK_OWNER_KEY, null)
        override fun writeBookOwner(owner: String) = commit { putString(BOOK_OWNER_KEY, owner) }

        /** Committed, not applied: a crash right after the account boundary must still find it. */
        private fun commit(change: SharedPreferences.Editor.() -> Unit) {
            check(preferences.edit().apply(change).commit()) { "The usenet release memory was not saved" }
        }
    }

    internal data class Record(val verdict: Verdict, val at: Long, val bindings: Map<String, String>? = null) {
        // Only frame records have these link digest -> post digest pairs. Empty means unidentified.
        fun contradictedBy(posts: Map<String, String>, gaps: Map<String, Long> = emptyMap()): Boolean =
            bindings?.any { (key, post) ->
                posts[key]?.let { it != post } == true || (gaps[key] ?: Long.MIN_VALUE) >= at / 1000
            } == true
    }

    /**
     * What the on-device engine answered for one listed NZB link. [verdict] is null when the engine holds nothing
     * standing for it (no entry, a known link, or a dead hint). [at] and [expires] are the engine's Unix seconds.
     */
    data class EngineAnswer(val url: String, val postHash: String?, val verdict: Verdict?, val at: Long, val expires: Long) {
        override fun toString(): String = "EngineAnswer(<NZB link>, verdict=$verdict)"
    }

    /** One engine verdict, in milliseconds like the rest of the memory. */
    internal data class EngineVerdict(val verdict: Verdict, val at: Long, val expires: Long)

    /** The engine's answers, in memory only, keyed by link digest like the saved memory. */
    private data class Engine(
        val session: java.lang.ref.WeakReference<ProtectedNzbRuntime.Session>? = null,
        /** Every link the engine answered for; a null value when it holds no verdict for it. */
        val answers: Map<String, EngineVerdict?> = emptyMap(),
        /** Links a play attempt may have changed in the engine's book: asked again, not trusted meanwhile. */
        val stale: Set<String> = emptySet(),
        /** Link digest to the full post hash, for lookups by post. Learned from creates and answers. */
        val posts: Map<String, String> = emptyMap(),
        /** Advances when every answer is dropped (a provider or account change), so lists ask again. */
        val generation: Long = 0,
    )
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
        private val engine: Map<String, EngineVerdict?>,
        private val active: () -> Boolean = { true },
        private val current: () -> Boolean = { true },
        val releaseOutcomes: Boolean = false,
        private val clock: () -> Long,
    ) {
        val isEmpty: Boolean get() = !current() || (releases.isEmpty() && (!active() || engine.values.all { it == null }))

        fun verdict(urls: List<String>, fileIdx: Int? = null, includesMissing: Boolean = true): Verdict? {
            if (isEmpty) return null
            val answers = if (active()) engine else emptyMap()
            val keys = urls.map(::linkKey)
            return if (releaseOutcomes) scopedVerdict(releases, answers, keys.toSet(), fileIdx, clock(), includesMissing)
                else verdict(links, releases, answers, keys, clock())
        }

        companion object {
            val EMPTY = Snapshot(0, null, emptyMap(), emptyMap(), emptyMap()) { 0L }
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
    /** Never saved. Guarded by [lock]. */
    private var engine = Engine()
    /** Whether the engine last asked marks releases missing on every provider (it advertises release outcomes). */
    @Volatile private var marksMissing = false
    /**
     * The token of the account boundary whose engine forget no engine confirmed yet, saved too ([Storage]); null
     * when none is owed. Written only under [lock], with the saved value, so the two never disagree. A value that
     * cannot be read is owed: one more forget costs less than taking a stale book.
     */
    @Volatile private var forgetOwed: String? = runCatching { storage.readForgetOwed() }.getOrElse { "unreadable" }
    /**
     * The owner ([ownerKey]) whose releases the engine's book may hold: the last owner adopted in this process, or
     * the one saved. Null when none is known (a new install, an unreadable value), which never matches an owner.
     * Guarded by [lock].
     */
    private var bookOwner: String? = runCatching { storage.readBookOwner() }.getOrNull()
    private var changes = 0L
    private var captured: Snapshot? = null
    // Standalone memories opt in explicitly. Production also negotiates the response format on each create.
    private val canScope = nativeFeatures == null || (nativeFeatures in 0..7 && (nativeFeatures and 1) == 1)
    private var scoped = nativeFeatures != null && canScope && RemoteConfig.isFeatureOn("releaseOutcomes", true)
    // The digest binds an indexed native create to the exact mount. Never store the playback URL.
    private data class FrameAdmission(
        val key: String, val owner: String?, val generation: Long, val bindings: Map<String, String>,
    )
    private val frameAdmissions = mutableMapOf<String, FrameAdmission>()
    private val pending = mutableMapOf<String, UUID>()
    val releaseOutcomes: Boolean get() = synchronized(lock) { scoped }

    fun setReleaseOutcomes(requested: Boolean) = changeEngine { engine ->
        val enabled = requested && canScope
        if (scoped == enabled) return@changeEngine engine
        scoped = enabled
        engine.copy(answers = emptyMap(), stale = emptySet(), generation = engine.generation + 1)
    }
    private val revisions = MutableStateFlow(0L)

    /** Advances after every change, for a source list to rebuild its ranking. */
    val changesFlow: StateFlow<Long> = revisions.asStateFlow()
    val revision: Long get() = synchronized(lock) { changes }
    /** This device's own marks plus the engine verdicts the open lists were told about. */
    private fun Engine.live() = session == null || session.get()?.readable() == true
    val recordCount: Int get() = synchronized(lock) {
        visible().releases.size + if (engine.live()) engine.answers.values.count { it != null } else 0
    }

    fun snapshot(): Snapshot = synchronized(lock) {
        val reader = owner()
        val current = visible(reader)
        captured?.takeIf { it.owner == current.owner } ?: run {
            val proof = engine.session
            val generation = engine.generation
            Snapshot(changes, current.owner, current.links.mapValues { it.value.post }, current.releases, engine.answers,
                { proof == null || proof.get()?.readable() == true },
                { owner() == reader && engineGeneration == generation }, scoped, now)
                .also { captured = it }
        }
    }

    /**
     * The owner changed (the session manager calls this through [activateAccount]). Open source lists rebuild
     * with what the new owner remembers, and a list state ranked with the old owner's memory is no longer equal.
     */
    internal fun ownerChanged() {
        synchronized(lock) {
            engine = Engine(generation = engine.generation + 1)
            frameAdmissions.clear()
            pending.clear()
            // The engine's device-wide book is asked to forget by the lookups (see [activateAccount]).
            changes += 1
            captured = null
        }
        revisions.value = revision
    }

    /** The memory as the current owner sees it: its own, or an empty one when another owner saved it. Under [lock]. */
    private fun visible(reader: String = owner()): State {
        val current = ownerKey(reader)
        return if (state.owner == current) state else State(owner = current)
    }

    fun verdict(urls: List<String>): Verdict? = snapshot().verdict(urls)

    /** Every attempt reached providers and the release's articles were missing on all of them. */
    fun recordDead(urls: List<String>, postHash: String?) = record(Verdict.DEAD, urls, postHash)

    private fun frameBindings(keys: Set<String>, current: State): Map<String, String> =
        keys.associateWith { key -> postKey(engine.posts[key]) ?: current.links[key]?.post.orEmpty() }

    fun admitFirstFrame(playbackUrl: String, urls: List<String>, fileIdx: Int?, generation: Long) {
        if (playbackUrl.isEmpty() || !releaseOutcomes) return
        val mount = digest(playbackUrl)
        val keys = urls.map(::linkKey).toSet()
        synchronized(lock) {
            if (!scoped || engine.generation != generation) return
            if (frameAdmissions.size >= 32) frameAdmissions.clear()
            frameAdmissions.remove(mount)
            val current = visible()
            frameKey(keys, fileIdx)?.let {
                frameAdmissions[mount] = FrameAdmission(it, current.owner, generation, frameBindings(keys, current))
            }
        }
    }

    fun recordFirstFrame(playbackUrl: String, urls: List<String>, fileIdx: Int?) = synchronized(ownerLock) {
        val mount = digest(playbackUrl)
        val keys = urls.map(::linkKey).toSet()
        mutate { current, at ->
            val admission = frameAdmissions.remove(mount) ?: return@mutate current
            if (!scoped || admission.owner != current.owner || admission.generation != engine.generation ||
                admission.key != frameKey(keys, fileIdx) || admission.bindings != frameBindings(keys, current)) return@mutate current
            // Engine timestamps have second precision. A gap in that second wins in either delivery order.
            for (key in keys) {
                val entry = engine.answers[key] ?: continue
                if (entry.verdict == Verdict.DEAD && at < entry.expires && entry.at / 1000 >= at / 1000) return@mutate current
            }
            current.copy(releases = current.releases + (admission.key to Record(Verdict.PLAYED, at, admission.bindings)))
        }
    }

    /** Legacy playback evidence has no selected-file or first-frame guarantee. */
    fun recordPlayed(urls: List<String>, postHash: String?) = record(Verdict.PLAYED, urls, postHash)

    /** The release opened: tie its links to the post, and a dead verdict for it no longer holds. */
    fun recordOpened(urls: List<String>, postHash: String?) {
        learnPost(urls, postHash)
        mutate { current, at ->
            if (scoped && urls.toSet().size != 1) return@mutate current
            val (next, keys) = attach(current, urls.map(::linkKey), postHash, at)
            if (scoped) return@mutate next
            next.copy(releases = next.releases.filterNot { (key, record) -> key in keys && record.verdict == Verdict.DEAD })
        }
    }

    /** Tie the links to the post the engine read, without an outcome of their own. */
    fun link(urls: List<String>, postHash: String) {
        learnPost(urls, postHash)
        mutate { current, at ->
            if (scoped && urls.toSet().size != 1) current else attach(current, urls.map(::linkKey), postHash, at).first
        }
    }

    /**
     * A usenet provider was added or changed: what was missing everywhere may be found now. The engine judges its
     * own book against the new providers, so every list asks it again.
     */
    fun clearDead() = synchronized(lock) {
        // An inline collector may capture a snapshot at either publication. Retire local rows
        // before advancing the generation so no retained snapshot combines new scope with old rows.
        mutate { current, _ -> current.copy(releases = current.releases.filterValues { it.verdict != Verdict.DEAD }) }
        dropEngineAnswers()
    }

    /** The viewer's "Forget remembered releases". */
    fun forgetAll() = synchronized(lock) {
        RepairOptIn.local.revoke()
        mutate { current, _ -> State(owner = current.owner) }
        changeEngine { Engine(generation = it.generation + 1) }
    }

    /**
     * What one routed resolve teaches. Only an engine that advertises release outcomes sends reports, so an older
     * engine teaches nothing. Such an engine keeps the dead and played book itself (dead only for the very
     * articles found missing on every provider), so the memory never records dead from a report: it ties the
     * links to the post the engine read and asks the engine about these links again, which marks the row in
     * every open list.
     */
    internal fun remember(urls: List<String>, attempts: List<NativeNzbTransport.ReleaseReport?>, opened: Boolean) {
        val last = attempts.lastOrNull() ?: return
        val hash = validPostHash(last.postHash) ?: return
        // A stream key alone says nothing about the post. A failed subset may not associate
        // this link with a different post's verdict, even when the last route reported missing.
        if (opened) {
            if (!last.opened) return
        } else if (attempts.any { it == null || !it.missingOnEveryProvider || it.postHash != hash }) return
        engineAnswersStale(urls)
        if (opened) recordOpened(urls, hash) else link(urls, hash)
    }

    internal fun rememberProtected(session: ProtectedNzbRuntime.Session, generation: Long, urls: List<String>,
        attempts: List<NativeNzbTransport.ReleaseReport?>, opened: Boolean) = synchronized(ownerLock) {
        synchronized(lock) {
            if (accepts(session, generation)) remember(urls, attempts, opened)
        }
    }

    internal fun rememberCurrent(expectedOwner: String, generation: Long, urls: List<String>,
        attempts: List<NativeNzbTransport.ReleaseReport?>, opened: Boolean) = synchronized(ownerLock) {
        synchronized(lock) {
            if (owner() == expectedOwner && engine.generation == generation) remember(urls, attempts, opened)
        }
    }

    // ---- Engine answers (in memory only) ----

    // Share the publishing lock with owner changes and creates. An obsolete response or completion
    // must never publish into a newer read of the same listing.
    internal fun beginLookup(keys: Set<String>, generation: Long, id: UUID): Set<String> = synchronized(lock) {
        if (generation != engine.generation) return@synchronized emptySet()
        (keys - pending.keys).also { granted -> granted.forEach { pending[it] = id } }
    }

    internal fun finishLookup(keys: Set<String>, id: UUID): Set<String> = synchronized(lock) {
        keys.filterTo(mutableSetOf()) { pending[it] == id }.also { it.forEach(pending::remove) }
    }

    internal fun isPending(url: String, id: UUID): Boolean = synchronized(lock) { pending[linkKey(url)] == id }

    /**
     * Take the engine's answers for listed links, never while a forget is owed ([engineForgetOwed]). A link answered
     * again replaces its earlier answer; a link the engine judged with no verdict standing stays answered. With
     * [generation], the answers are taken only while no forget, provider or account change came after the lookup
     * was asked ([engineGeneration] when it was), so an answer about the previous account's book is dropped. A link
     * the engine names another post for than this device tied it to is no longer tied to that post.
     */
    fun applyEngineAnswers(answers: List<EngineAnswer>, generation: Long? = null, lookup: UUID? = null) {
        applyAnswers(answers, generation, null, lookup)
    }

    internal fun forgetProtected(expected: String, generation: Long, admit: () -> Boolean, fence: () -> Unit): Boolean =
        synchronized(ownerLock) {
            synchronized(lock) {
                if (owner() != expected || engine.generation != generation || !admit()) return false
                // A later legacy launch must not bring the device-wide book back after an explicit forget.
                if (forgetOwed == null) {
                    val debt = UUID.randomUUID().toString()
                    if (runCatching { storage.writeForgetOwed(debt) }.isFailure) return false
                    forgetOwed = debt
                }
                fence()
                forgetAll()
                protectedOwnerChanged()
                true
            }
        }

    internal fun protectedOwnerChanged() {
        marksMissing = false
        ownerChanged()
    }

    internal fun accepts(session: ProtectedNzbRuntime.Session, generation: Long): Boolean = synchronized(lock) {
        session.readable() && session.authority.memoryOwner == owner() && engine.generation == generation
    }

    internal fun applyProtected(session: ProtectedNzbRuntime.Session, generation: Long,
        answers: List<EngineAnswer>, lookup: UUID? = null): Boolean = synchronized(ownerLock) {
        synchronized(lock) {
            if (!accepts(session, generation)) return false
            // This fresh, owner-isolated book cannot discharge an older, durable forget obligation.
            applyAnswers(answers, generation, session, lookup)
            if (!accepts(session, generation)) return false
            marksMissing = true
            true
        }
    }

    private fun applyAnswers(answers: List<EngineAnswer>, generation: Long?, session: ProtectedNzbRuntime.Session?, lookup: UUID?) {
        val changed = synchronized(lock) {
            if ((session == null && forgetOwed != null) || (generation != null && generation != engine.generation)) return
            val current = answers.filter { lookup == null || pending[linkKey(it.url)] == lookup }
            if (current.isEmpty()) return
            val next = if (engine.answers.size + current.size > ENGINE_CAPACITY) HashMap() else HashMap(engine.answers)
            val posts = HashMap(engine.posts)
            val stale = HashSet(engine.stale)
            val named = mutableMapOf<String, String>()
            val gaps = mutableMapOf<String, Long>()
            for (answer in current) {
                val key = linkKey(answer.url)
                stale -= key
                val hash = validPostHash(answer.postHash)
                val prior = engine.answers[key]
                if (scoped && prior?.verdict == Verdict.DEAD && hash == engine.posts[key] &&
                    answer.at * 1000 <= prior.at && answer.verdict != null) {
                    next[key] = prior
                    continue
                }
                hash?.let { posts[key] = it }
                postKey(hash)?.let { named[key] = it }
                if (answer.verdict == Verdict.DEAD) gaps[key] = answer.at
                next[key] = answer.verdict?.let { EngineVerdict(it, answer.at * 1000, answer.expires * 1000) }
            }
            frameAdmissions.entries.removeAll { (_, admission) ->
                admission.bindings.any { (key, old) -> named[key]?.let { it != old } == true }
            }
            val visible = visible()
            val links = visible.links.filter { (key, link) -> named[key]?.let { it == link.post } != false }
            val releases = visible.releases.filterValues { !it.contradictedBy(named, gaps) }
            val save = links.size != visible.links.size || releases.size != visible.releases.size
            val notify = save || engine.answers != next || session !== engine.session?.get()
            engine = engine.copy(session = session?.let { java.lang.ref.WeakReference(it) }, answers = next, stale = stale,
                posts = if (posts.size > ENGINE_CAPACITY) emptyMap() else posts)
            if (save) {
                state = visible.copy(links = links, releases = releases)
                runCatching { storage.write(encode(state)) }
            }
            if (notify) {
                changes++
                captured = null
            }
            notify
        }
        if (changed) revisions.value = revision
    }

    /** Whether the local engine last asked marks releases missing on every provider. */
    val engineMarksMissing: Boolean get() = synchronized(lock) { marksMissing && engine.live() }

    /** What the local engine said about release outcomes: it answered (true) or does not advertise them. */
    fun noteEngineMarksMissing(marks: Boolean) { marksMissing = marks }

    /**
     * The previous account's book may still be in the engine. Until an engine confirms it forgot, nothing it answers
     * is taken ([applyEngineAnswers]), and a lookup asks it to forget first.
     */
    val engineForgetOwed: Boolean get() = forgetOwed != null

    /** The debt owed now, null when none. Read it before asking the engine to forget, then pass it to [engineForgot]. */
    internal val owedEngineForget: String? get() = forgetOwed

    /**
     * [owner] ([ownerOf]) is now the owner ([activateAccount]). When the engine's book may hold another owner's
     * releases, its forget is owed: the last owner differs, [changed] says the owner changed before this memory was
     * installed, or no owner is known. The debt is saved before anything else and every answer the engine gave is
     * dropped, so the open lists ask again. The new owner is saved only once the debt is on disk: a debt that was
     * not saved is owed again at the next launch. Returns whether a forget is owed for this change.
     */
    internal fun adoptOwner(owner: String, changed: Boolean): Boolean {
        val key = ownerKey(owner)
        synchronized(lock) {
            if (!changed && bookOwner == key) return false
            frameAdmissions.clear()
            pending.clear()
            bookOwner = key
            val token = UUID.randomUUID().toString()
            val saved = runCatching { storage.writeForgetOwed(token) }.isSuccess
            forgetOwed = token
            if (saved) runCatching { storage.writeBookOwner(key) }
            engine = engine.copy(answers = emptyMap(), stale = emptySet(), generation = engine.generation + 1)
            changes += 1
            captured = null
        }
        revisions.value = revision
        return true
    }

    /**
     * An engine confirmed a forget asked after [owed] was read. That debt is paid unless a newer account boundary owes
     * another; the first confirmation clears it, saved too, and any later one changes nothing. Returns whether nothing
     * is owed now.
     */
    internal fun engineForgot(owed: String): Boolean {
        synchronized(lock) {
            if (forgetOwed != owed) return forgetOwed == null
            runCatching { storage.writeForgetOwed(null) }
            forgetOwed = null
            // The lists rebuild, and a lookup that found the forget owed asks again.
            changes += 1
            captured = null
        }
        revisions.value = revision
        return true
    }

    /** A play attempt may have changed what the engine remembers for these links: drop their answers, ask again. */
    fun engineAnswersStale(urls: List<String>) = changeEngine { engine ->
        val keys = urls.map(::linkKey)
        keys.forEach(pending::remove)
        val retired = keys.filterNot { scoped && engine.answers[it]?.verdict == Verdict.DEAD }.toSet()
        engine.copy(answers = engine.answers - retired, stale = engine.stale + keys)
    }

    /** Links to ask the engine about again, by link digest. */
    fun staleEngineLinks(): Set<String> = synchronized(lock) { engine.stale }

    /** Advances whenever every engine answer was dropped; a list that saw another value asks again. */
    val engineGeneration: Long get() = synchronized(lock) { engine.generation }

    /** The full post hash each link is known to reach, in order, for a lookup by post. */
    fun knownPostHashes(urls: List<String>): List<String?> {
        val keys = urls.map(::linkKey)
        return synchronized(lock) { keys.map { if (engine.live()) engine.posts[it] else null } }
    }

    private fun dropEngineAnswers() = changeEngine { engine ->
        engine.copy(answers = emptyMap(), stale = emptySet(), generation = engine.generation + 1)
    }

    private fun learnPost(urls: List<String>, postHash: String?) {
        val hash = validPostHash(postHash) ?: return
        val keys = urls.map(::linkKey)
        changeEngine { engine ->
            if (scoped && keys.toSet().size != 1) return@changeEngine engine
            val redirected = keys.filter { scoped && engine.posts[it] != hash }.toSet()
            val posts = if (engine.posts.size + keys.size > ENGINE_CAPACITY) HashMap() else HashMap(engine.posts)
            keys.forEach { posts[it] = hash }
            engine.copy(posts = posts, answers = engine.answers - redirected)
        }
    }

    /** Engine answers are never saved, so a change only advances the revision and tells the lists. */
    private fun changeEngine(change: (Engine) -> Engine) {
        val changed = synchronized(lock) {
            val next = change(engine)
            val visible = next.answers != engine.answers || next.generation != engine.generation ||
                !engine.stale.containsAll(next.stale)
            if (next.generation != engine.generation) {
                frameAdmissions.clear()
                pending.clear()
            }
            engine = next
            if (visible) {
                changes += 1
                captured = null
            }
            visible
        }
        if (changed) revisions.value = revision
    }

    private fun record(verdict: Verdict, urls: List<String>, postHash: String?) = mutate { current, at ->
        if (scoped && verdict == Verdict.PLAYED) return@mutate current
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
        /** How many engine answers and post hashes are held in memory before they are dropped and asked again. */
        private const val ENGINE_CAPACITY = 4_096

        const val FORGET_OWED_KEY = "vortx.usenetReleaseMemory.engineForgetOwed"
        /** The owner the engine's book was last left by, saved as a digest ([ownerKey]). */
        const val BOOK_OWNER_KEY = "vortx.usenetReleaseMemory.engineBookOwner"

        @Volatile private var installed: UsenetReleaseMemory? = null
        /** The owner changed before the memory was installed: the memory installed next owes the forget. */
        private var ownerChangedBeforeInstall = false

        /** The process memory, installed once by the application. Null in plain unit tests. */
        fun installed(): UsenetReleaseMemory? = installed

        /**
         * Installs the process memory. Once an owner is active, the memory adopts it ([adoptOwner]): an owner change
         * before it was installed (the memory loads off the main thread), or an owner that is not the one the
         * engine's book was last left by, leaves the forget owed on it, before any lookup can use it. Null removes
         * the memory and that pending change (unit tests).
         */
        fun install(memory: UsenetReleaseMemory?) = synchronized(ownerLock) {
            activeOwnerName?.let { owner -> memory?.adoptOwner(owner, ownerChangedBeforeInstall) }
            ownerChangedBeforeInstall = false
            installed = memory
        }

        private const val SIGNED_OUT_OWNER = "signed-out"
        private val ownerLock = Any()
        /** The owner the session manager last activated ([ownerOf]); null until it first did in this process. */
        @Volatile private var activeOwnerName: String? = null

        /** A new process, for tests: no owner activated yet and no memory installed. */
        internal fun relaunchForTests() = synchronized(ownerLock) {
            activeOwnerName = null
            installed = null
            ownerChangedBeforeInstall = false
        }

        /**
         * The account boundary. VortXSyncManager is the sole source of account ownership and calls this wherever it
         * binds the other account stores, the restore at launch included; null (or blank) means no account is
         * signed in. A change re-ranks open source lists with the new owner's memory.
         *
         * The engine's device-wide book of releases goes at every owner change (signing out, another account,
         * signing in on the signed-out device), so the next owner never reads what the previous one played or lost.
         * The forget is owed (and saved) before the next owner is visible and before the engine is asked. The first
         * owner of a launch owes it too when the book was last left by another one ([adoptOwner]): a process that
         * died between saving a session and owing the forget, or a session that could not be read at launch.
         */
        fun activateAccount(accountId: String?) {
            val next = ownerOf(accountId?.takeIf { it.isNotBlank() })
            var owed = false
            val memory = synchronized(ownerLock) {
                val previous = activeOwnerName
                if (next == previous) return
                // Every create and stream of the previous owner ends before the forget is owed, and the engine is
                // asked to forget only once it took their cancels ([UsenetOutcomeLookups]).
                UsenetOutcomeLookups.installed()?.retireOperations()
                activeOwnerName = next
                val current = installed
                if (current != null) owed = current.adoptOwner(next, changed = false)
                else if (previous != null) ownerChangedBeforeInstall = true
                current
            }
            memory?.ownerChanged()
            if (owed) UsenetOutcomeLookups.installed()?.forgetAtAccountBoundary()
        }

        /**
         * The settings note: what this device remembers. Missing releases are promised only where the local
         * engine marks them; an engine without release outcomes remembers played releases only.
         */
        fun rememberedReleasesNote(marksMissing: Boolean): String =
            if (marksMissing) {
                "This device remembers openings for 14 days. Playback started means a first frame was shown. Releases " +
                    "missing on all your providers are listed last and marked Unavailable for 30 days, while your " +
                    "providers stay the same."
            } else {
                "This device remembers openings for 14 days. Playback started means a first frame was shown."
            }

        private fun activeOwner(): String = activeOwnerName ?: SIGNED_OUT_OWNER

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
            if (post != null) {
                val named = links.associateWith { post }
                nextReleases.entries.removeAll { it.value.contradictedBy(named) }
            }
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

        private fun frameKey(keys: Set<String>, fileIdx: Int?): String? {
            if (fileIdx == null || fileIdx < 0 || keys.size !in 1..32) return null
            return "f" + linkKey("$fileIdx|" + keys.sorted().joinToString(","))
        }

        // A frame proves this file in one exact row. A successful create does not name a winning
        // mirror, so the frame is never copied to its post or to a sibling listing.
        private fun scopedVerdict(
            releases: Map<String, Record>, engine: Map<String, EngineVerdict?>,
            keys: Set<String>, fileIdx: Int?, at: Long, includesMissing: Boolean,
        ): Verdict? {
            if (keys.isEmpty()) return null
            var missing = 0
            var lastGap = Long.MIN_VALUE
            var opened = false
            for (key in keys) {
                val entry = engine[key] ?: continue
                if (entry.at > at || at >= entry.expires) continue
                if (entry.verdict == Verdict.DEAD) {
                    if (includesMissing) {
                        missing += 1
                        lastGap = maxOf(lastGap, entry.at)
                    }
                } else opened = true
            }
            val frame = if (releases.isEmpty()) null else frameKey(keys, fileIdx)?.let(releases::get)
            if (frame?.verdict == Verdict.PLAYED && frame.bindings?.keys == keys && frame.at <= at &&
                isLive(frame, at) && frame.at / 1000 > lastGap / 1000) {
                return Verdict.PLAYED
            }
            if (missing == keys.size) return Verdict.DEAD
            return if (missing == 0 && opened) Verdict.OPENED else null
        }

        private fun verdict(
            links: Map<String, String>, releases: Map<String, Record>, engine: Map<String, EngineVerdict?>,
            keys: List<String>, at: Long,
        ): Verdict? {
            var answered = 0
            var dead = 0
            var newestDead = Long.MIN_VALUE
            for (key in keys) {
                if (!engine.containsKey(key)) continue
                answered += 1
                val answer = engine[key] ?: continue
                if (at >= answer.expires) continue
                when (answer.verdict) {
                    Verdict.PLAYED, Verdict.OPENED -> return Verdict.PLAYED
                    Verdict.DEAD -> {
                        dead += 1
                        newestDead = maxOf(newestDead, answer.at)
                    }
                }
            }
            val own = if (releases.isEmpty()) null else newestRecord(links, releases, engine, keys, at)
            if (answered > 0 && dead == answered) {
                return if (own?.verdict == Verdict.PLAYED && own.at > newestDead) Verdict.PLAYED else Verdict.DEAD
            }
            return own?.verdict
        }

        private fun newestRecord(links: Map<String, String>, releases: Map<String, Record>, engine: Map<String, EngineVerdict?>, keys: List<String>, at: Long): Record? {
            var newest: Record? = null
            for (link in keys) {
                for (key in listOfNotNull(links[link], "l$link")) {
                    val record = releases[key] ?: continue
                    if (!isLive(record, at)) continue
                    if (key.startsWith("p") && record.verdict == Verdict.PLAYED && engine.containsKey(link) && engine[link] == null) continue
                    if (record.at > (newest?.at ?: Long.MIN_VALUE)) newest = record
                }
            }
            return newest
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
                val entry = JSONObject().put("verdict", record.verdict.wire).put("at", record.at)
                record.bindings?.let { entry.put("bindings", JSONObject(it)) }
                releases.put(key, entry)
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
                    val bindings = record.optJSONObject("bindings")?.takeIf { it.length() in 1..32 }?.let { hashes ->
                        hashes.keys().asSequence().associateWith { hashes.optString(it) }
                    }
                    if (record.has("at")) releases[key] = Record(verdict, record.optLong("at"), bindings)
                }
            }
            val owner = value.optString("owner").takeIf { it.startsWith("o") }
            return State(links, releases, owner)
        }
    }
}
