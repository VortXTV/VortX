package com.vortx.android.usenet

import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.player.PlaybackOwnerEpoch
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import java.net.URI
import java.util.UUID

/**
 * What the on-device engine remembers about one link or post (`POST /nzb/outcomes`). A dead verdict comes only
 * from a link whose NZB lists the very articles found missing; a dead hint says another NZB of the same post was
 * dead, and is never shown or ranked as dead. Times are the engine's Unix seconds. Mirrors the Apple
 * `UsenetNodeClient.ReleaseOutcome`.
 */
sealed class ReleaseOutcome {
    abstract val postHash: String

    /** A link or post the engine knows, with no verdict standing. */
    data class Known(override val postHash: String) : ReleaseOutcome()
    data class Dead(override val postHash: String, val at: Long, val expires: Long) : ReleaseOutcome()
    data class Played(override val postHash: String, val at: Long, val expires: Long) : ReleaseOutcome()
    data class DeadHint(override val postHash: String, val at: Long, val expires: Long) : ReleaseOutcome()
}

/** The engine's answer, entry for entry in request order (null: nothing known). */
data class ReleaseOutcomes(val links: List<ReleaseOutcome?>, val posts: List<ReleaseOutcome?>)

/** The local engine as the source list asks it. Production asks [NativeNzbTransport.lookUpReleaseOutcomes]. */
internal fun interface UsenetOutcomeEngine {
    suspend fun lookUp(request: NativeNzbTransport.OutcomeLookup): Answer

    /** True while a local engine runs that may hold a book of releases (never starts one). */
    fun isAvailable(): Boolean = false

    /** Asks the engine to forget every release it remembers; true when it did. */
    suspend fun forget(): Boolean = false

    /** The account boundary: closes every create and stream of this process before anything else changes. */
    fun retireOperations() = Unit

    /** Returns once the engine took every cancel those closes sent, or each gave up. */
    suspend fun settleOperations() = Unit

    sealed interface Answer {
        /** No local engine runs, or it gave no usable answer: nothing was learned. */
        data object Unreachable : Answer
        /** The engine does not advertise release outcomes: it is never asked for them. */
        data object NotAdvertised : Answer
        data class Answered(val outcomes: ReleaseOutcomes) : Answer
    }
}

/** Ties the engine's release outcomes to this device's release memory. Mirrors the Apple `UsenetReleaseOutcomes`. */
internal object UsenetReleaseOutcomes {
    /** Dead must be direct. Only an unknown link in legacy mode can inherit a positive from its post. */
    fun engineAnswers(
        urls: List<String>,
        knownPostHashes: List<String?>,
        outcomes: ReleaseOutcomes,
        postHashes: List<String>,
        releaseOutcomes: Boolean = false,
    ): List<UsenetReleaseMemory.EngineAnswer> {
        val posts = postHashes.withIndex()
            .mapNotNull { (index, hash) -> outcomes.posts.getOrNull(index)?.let { hash to it } }
            .toMap()
        return urls.mapIndexed { index, url ->
            val link = outcomes.links.getOrNull(index)
            val hash = link?.postHash ?: knownPostHashes.getOrNull(index)
            val post = hash?.let(posts::get)
            when {
                link is ReleaseOutcome.Dead ->
                    UsenetReleaseMemory.EngineAnswer(url, link.postHash, UsenetReleaseMemory.Verdict.DEAD, link.at, link.expires)
                link is ReleaseOutcome.Played ->
                    UsenetReleaseMemory.EngineAnswer(url, link.postHash, UsenetReleaseMemory.Verdict.PLAYED, link.at, link.expires)
                !releaseOutcomes && link == null && post is ReleaseOutcome.Played ->
                    UsenetReleaseMemory.EngineAnswer(url, post.postHash, UsenetReleaseMemory.Verdict.PLAYED, post.at, post.expires)
                else -> UsenetReleaseMemory.EngineAnswer(url, hash, null, 0, 0)
            }
        }
    }

    /**
     * The links of a list's rows (each row's NZB links with its add-on servers) the engine can judge. A row that
     * carries its own add-on servers is created on those first, and a lookup judges by the viewer's saved
     * providers only, so such a row is never asked about.
     */
    fun judgedLinks(rows: List<Pair<List<String>, List<String>>>): List<String> =
        rows.filter { it.second.isEmpty() }.flatMap { it.first }

    /** The links a lookup may name: http(s) NZB links without credentials, as the routed resolver accepts them. */
    fun lookupLinks(urls: List<String>): List<String> = urls.filter { value ->
        val uri = runCatching { URI(value) }.getOrNull() ?: return@filter false
        uri.scheme?.lowercase() in setOf("http", "https") && !uri.host.isNullOrEmpty() && uri.rawUserInfo == null
    }
}

/**
 * Asks the local engine about one source list's usenet rows, so a known-dead row is listed last and a played one
 * is labelled before anything plays. Each link is asked once per list; a link a play attempt may have changed is
 * asked again, and so is every link after the memory dropped the engine's answers (a provider change, an account
 * change). Nothing is learned while no local engine runs, so the next rebuild asks again; an engine without
 * release outcomes is checked once per list and never asked. Mirrors the Apple `UsenetReleaseLookups`.
 */
internal class UsenetOutcomeLookups(
    private val memory: UsenetReleaseMemory,
    private val engine: UsenetOutcomeEngine,
    /** The viewer's saved providers; read on a worker thread, and only their endpoints are sent. */
    private val servers: () -> List<String>,
    /** Where the account boundary asks the engine to forget its book (the application scope). */
    private val boundary: CoroutineScope? = null,
    private val protectedRuntime: ProtectedNzbRuntime? = null,
) {
    private val lock = Any()
    private var list: Any? = null
    private var generation = 0L
    /** Link digests asked (or being asked) for the current list. */
    private val asked = HashSet<String>()
    private var notAdvertised = false

    /** Ask about the links of [list] not asked yet for it, or that a play attempt may have changed. */
    fun ask(urls: List<String>, list: Any, scope: CoroutineScope): Job? {
        val session = protectedRuntime?.current()
        if (protectedRuntime != null && session?.readable() != true) return null
        val generation = memory.engineGeneration
        val stale = memory.staleEngineLinks()
        val candidates = UsenetReleaseOutcomes.lookupLinks(urls).associateBy(UsenetReleaseMemory::linkKey)
        val keys = synchronized(lock) {
            if (list != this.list || generation != this.generation) {
                this.list = list
                this.generation = generation
                asked.clear()
                notAdvertised = false
            }
            if (notAdvertised) return null
            candidates.keys.filterTo(linkedSetOf()) { it !in asked || it in stale }
        }
        if (keys.isEmpty()) return null
        val id = UUID.randomUUID()
        val granted = memory.beginLookup(keys, generation, id)
        if (granted.isEmpty()) return null
        val wanted = granted.mapNotNull(candidates::get)
        synchronized(lock) { if (list == this.list && generation == this.generation) asked += granted }
        var answer: UsenetOutcomeEngine.Answer = UsenetOutcomeEngine.Answer.Unreachable
        return scope.launch(Dispatchers.IO) {
            answer = if (session != null) session.lookup(memory, generation, wanted, id) else lookUp(wanted, generation, id)
        }.also { job ->
            // This also runs when the scope is cancelled before the coroutine ever enters its body.
            job.invokeOnCompletion { finished(memory.finishLookup(granted, id), answer, list, generation) }
        }
    }

    /** A local engine runs that may remember releases this screen cannot count. */
    val engineMayRemember: Boolean get() = if (protectedRuntime != null) protectedRuntime.current() != null
        else runCatching(engine::isAvailable).getOrDefault(false)

    /** Capture at render, not when a queued callback finally reaches the worker. */
    fun captureForget(owner: DebridOwnerToken?, revision: Long): ((CoroutineScope) -> Job?)? {
        val runtime = protectedRuntime ?: return null
        val epoch = PlaybackOwnerEpoch.capture() ?: return null
        owner ?: return null
        val generation = memory.engineGeneration
        val expected = UsenetReleaseMemory.ownerOf((owner.scope as? DebridOwnerScope.Account)?.id)
        val session = runtime.current()
        if (session != null && (session.authority.account != owner || session.authority.epoch !== epoch ||
                session.authority.revision != revision)) return null
        return action@{ scope ->
            var forget: (suspend () -> Unit)? = null
            val accepted = memory.forgetProtected(expected, generation,
                admit = { PlaybackOwnerEpoch.isCurrent(epoch) && runtime.current() === session },
                fence = { forget = session?.beginForget() })
            if (!accepted) return@action null
            scope.launch(Dispatchers.IO) { forget?.invoke() }
        }
    }

    /**
     * The viewer's "Forget remembered releases", for the engine's own book: once it forgot, whatever the open
     * lists learned from it meanwhile is dropped too, so they ask again. It pays a forget owed before it was asked,
     * without waiting for the cancels of the creates and streams that account boundary closed: it relies on the
     * engine's outcome epoch, under which the engine records nothing after a forget for a create admitted before
     * it or for that create's stream.
     */
    fun forgetOnEngine(scope: CoroutineScope): Job {
        check(protectedRuntime == null)
        return scope.launch(Dispatchers.IO) {
            val owed = memory.owedEngineForget
            if (askEngineToForget()) {
                owed?.let(memory::engineForgot)
                memory.forgetAll()
            }
        }
    }

    /**
     * The account boundary ([UsenetReleaseMemory.activateAccount]), before it owes the forget: every create and
     * stream of the previous owner is closed, so none of them is still running when the engine forgets.
     */
    fun retireOperations() {
        if (protectedRuntime != null) protectedRuntime.invalidate()
        else runCatching { engine.retireOperations() }
    }

    /**
     * The account boundary ([UsenetReleaseMemory.activateAccount], which owed the forget first): the engine
     * forgets its device-wide book, so the next owner never reads what the previous one played or lost. Until an
     * engine confirms, the forget stays owed (saved too) and the next lookup asks for it first.
     */
    fun forgetAtAccountBoundary(): Job? = boundary?.launch(Dispatchers.IO) { payEngineForget() }

    /**
     * Asks the engine to forget the book owed now, once it took the cancels of the creates and streams the
     * boundary closed. The debt is read before that wait and before the engine is asked, so only a forget asked
     * after that account boundary pays it. The boundary and a lookup ([lookUp]) wait for those cancels first; the
     * viewer's forget ([forgetOnEngine]) pays it without waiting and relies on the engine's outcome epoch instead:
     * a forget starts a new one, and the engine records nothing after it for a create admitted before it or for
     * that create's stream. Returns whether nothing is owed now.
     */
    private suspend fun payEngineForget(): Boolean {
        if (protectedRuntime != null) return false
        val owed = memory.owedEngineForget ?: return true
        settleOperations()
        // A newer account boundary may owe another forget: that one stays owed.
        return askEngineToForget() && memory.engineForgot(owed)
    }

    /** A failed wait still lets the forget go: the engine keeps nothing a create or stream from before it finds. */
    private suspend fun settleOperations() {
        try {
            engine.settleOperations()
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Exception) {
            Unit
        }
    }

    /** True once the engine confirmed it forgot. A cancelled caller stays cancelled. */
    private suspend fun askEngineToForget(): Boolean = try {
        engine.forget()
    } catch (cancel: CancellationException) {
        throw cancel
    } catch (_: Exception) {
        false
    }

    /**
     * Asks in batches the engine accepts; the first answer that is not a full one ends the lookup. With no saved
     * provider the engine is never asked: it would judge by the providers it last used, which may be another
     * account's, so nothing is learned and the list does not ask again until the providers change.
     */
    private suspend fun lookUp(urls: List<String>, generation: Long, id: UUID): UsenetOutcomeEngine.Answer {
        val saved = runCatching(servers).getOrDefault(emptyList())
        if (NativeNzbTransport.outcomeLookup(emptyList(), emptyList(), saved).servers.isEmpty()) {
            return UsenetOutcomeEngine.Answer.Answered(ReleaseOutcomes(emptyList(), emptyList()))
        }
        // The engine may still hold the previous account's book: it forgets first, or nothing is asked and nothing
        // is taken (with no engine running, an engine without release outcomes, or a failed forget alike).
        if (!payEngineForget()) return UsenetOutcomeEngine.Answer.Unreachable
        var answer: UsenetOutcomeEngine.Answer = UsenetOutcomeEngine.Answer.Unreachable
        for (chunk in urls.chunked(NativeNzbTransport.OUTCOME_LOOKUP_LIMIT)) {
            val batch = chunk.filter { memory.isPending(it, id) }
            if (batch.isEmpty()) continue
            val known = memory.knownPostHashes(batch).filterNotNull().distinct()
            val request = NativeNzbTransport.outcomeLookup(batch, known, saved)
            if (request.nzbUrls.isEmpty()) continue
            answer = engine.lookUp(request)
            if (batch.none { memory.isPending(it, id) }) continue
            if (answer == UsenetOutcomeEngine.Answer.NotAdvertised) memory.noteEngineMarksMissing(false)
            if (answer !is UsenetOutcomeEngine.Answer.Answered) return answer
            memory.noteEngineMarksMissing(true)
            memory.applyEngineAnswers(UsenetReleaseOutcomes.engineAnswers(request.nzbUrls,
                memory.knownPostHashes(request.nzbUrls), answer.outcomes, request.postHashes, memory.releaseOutcomes), generation, id)
        }
        return answer
    }

    private fun finished(keys: Set<String>, answer: UsenetOutcomeEngine.Answer, list: Any, generation: Long) =
        synchronized(lock) {
            if (keys.isEmpty() || list != this.list || generation != this.generation) return@synchronized
            when (answer) {
                is UsenetOutcomeEngine.Answer.Answered -> Unit
                UsenetOutcomeEngine.Answer.NotAdvertised -> notAdvertised = true
                // Nothing was learned: the next rebuild of this list asks again.
                UsenetOutcomeEngine.Answer.Unreachable -> asked -= keys
            }
        }

    companion object {
        @Volatile private var installed: UsenetOutcomeLookups? = null

        /** The process lookups, installed once by the application. Null in plain unit tests. */
        fun installed(): UsenetOutcomeLookups? = installed
        /** Installs the process lookups; null removes them (unit tests). */
        fun install(lookups: UsenetOutcomeLookups?) { installed = lookups }
    }
}
