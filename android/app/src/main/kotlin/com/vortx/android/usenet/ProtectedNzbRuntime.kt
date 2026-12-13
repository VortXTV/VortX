package com.vortx.android.usenet

import com.vortx.android.config.RemoteConfig
import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.engine.VortxServerStartup
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONArray
import org.json.JSONObject

/** One process-owned server. Only a verified media origin can be shared with torrent playback. */
internal class ProtectedNzbRuntime(
    private val home: () -> String,
    private val enabled: () -> Boolean,
    private val capture: () -> Authority?,
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
    private val healthEnabled: () -> Boolean = { RemoteConfig.isFeatureOn("usenetSegmentHealth", false) },
    private val logHealth: (String) -> Unit = { com.vortx.android.diagnostics.DiagnosticsLog.log("usenet", it) },
    private val factory: () -> ProtectedNzbCommands = { ProtectedNzbCommands() },
) {
    class Authority(
        val epoch: PlaybackOwnerToken,
        val account: DebridOwnerToken,
        val revision: Long,
        val valid: () -> Boolean,
        val saved: () -> List<String>,
        val disk: () -> Pair<Long?, Long?>,
        val confirmed: () -> Boolean = { true },
    ) {
        val memoryOwner = UsenetReleaseMemory.ownerOf((account.scope as? DebridOwnerScope.Account)?.id)
    }

    private val startup = VortxServerStartup(scope)
    private val serial = Mutex()
    private val state = Any()
    private val work = mutableSetOf<Job>()
    @Volatile private var generation = 0L
    @Volatile private var published: Session? = null
    // Only the serial worker touches an unpublished owner or a pending shutdown.
    private var controller: ProtectedNzbCommands? = null
    private var attached: ProtectedNzbCommands.Owner? = null
    private var retired: ProtectedNzbCommands.Owner? = null
    @Volatile private var stopping = false

    fun current(): Session? = published?.takeIf { it.valid() }

    suspend fun await(): Session? {
        published?.let { previous ->
            if (previous.admitted()) return previous.takeUnless { it.quarantined }
            invalidate(previous)
        }
        if (!enabled()) return null
        val version = generation
        startup.await(version, { generation }) {
            serial.withLock {
                if (!drain() || version != generation || !enabled()) return@withLock null
                val proof = capture() ?: return@withLock null
                val permitted = { version == generation && enabled() && PlaybackOwnerEpoch.isCurrent(proof.epoch) &&
                    proof.valid() && proof.confirmed() && version == generation }
                if (!permitted()) return@withLock null
                val commands = controller ?: factory().also { controller = it }
                val previous = retired
                val owner = if (previous == null) commands.start(home(), 134_217_728L, 35, isCurrent = permitted)
                    else commands.attach(previous, permitted)
                if (owner == null) {
                    // A failed attach may have closed the runtime, or left an exact stop to retry.
                    if (commands.closed) {
                        retired = null
                        if (!commands.stopPending) controller = null
                    }
                    return@withLock null
                }
                attached = owner
                retired = null
                val session = Session(version, proof, commands, owner)
                if (session.admitted() && synchronized(state) {
                        if (generation == version) { published = session; true } else false
                    }) {
                    session.observe()
                    session.origin
                } else {
                    drain()
                    null
                }
            }
        } ?: return null
        return current()?.takeIf { it.version == version && it.admitted() }
    }

    fun invalidate(expected: Session? = null, stop: Boolean = false) {
        synchronized(state) {
            if (expected != null && published !== expected) return
            published = null
            generation++
            if (stop) stopping = true
        }
        UsenetReleaseMemory.installed()?.protectedOwnerChanged()
        register {
            serial.withLock {
                if (!drain() && controller?.stopPending == true) drain()
            }
        }.start()
    }

    fun stop() = invalidate(stop = true)

    private suspend fun drain(): Boolean {
        if (published != null) return true
        val commands = controller
        if (commands == null) {
            stopping = false
            return true
        }
        val owner = attached ?: retired
        if (commands.stopPending || stopping) {
            val stopped = if (commands.stopPending) commands.retryStop() else owner == null || commands.stop(owner)
            if (!stopped) return false
            attached = null
            retired = null
            controller = null
            stopping = false
        } else if (attached != null && owner != null) {
            val accepted = commands.retire(owner)
            attached = null
            if (!accepted) {
                if (!commands.stopPending) controller = null
                return false
            }
            retired = owner
        }
        return true
    }

    private fun register(action: suspend () -> Unit): Job {
        val job = scope.launch(start = CoroutineStart.LAZY) { action() }
        synchronized(state) { work += job }
        job.invokeOnCompletion { synchronized(state) { work -= job } }
        return job
    }

    suspend fun settle() {
        for (job in synchronized(state) { work.toList() }) job.join()
    }

    inner class Session(
        val version: Long,
        val authority: Authority,
        private val commands: ProtectedNzbCommands,
        private val owner: ProtectedNzbCommands.Owner,
    ) {
        val origin = "http://127.0.0.1:${owner.port}"
        private val leases = mutableSetOf<Operation>()
        @Volatile var quarantined = false
            private set
        @Volatile private var forgetting: Any? = null

        fun valid() = version == generation && enabled() && PlaybackOwnerEpoch.isCurrent(authority.epoch) &&
            runCatching(authority.valid).getOrDefault(false) && version == generation
        fun admitted() = valid() && runCatching(authority.confirmed).getOrDefault(false) && valid()
        fun mediaCurrent() = published === this && valid()
        fun readable() = !quarantined && forgetting == null && mediaCurrent()

        @Volatile private var recoveryEpoch = Any()
        fun recoveryWitness(): () -> Boolean {
            val stamp = recoveryEpoch
            return { recoveryEpoch === stamp && owner.launch.downloadRecovery && owner.launch.selectedGapBytes &&
                readable() && admitted() && recoveryEpoch === stamp }
        }

        /** One strict selection on the complete saved, unmetered TLS list. No cloud,
         * add-on provider, alternate mirror, pattern retry or playback fallback. */
        suspend fun recover(
            url: String, selection: NativeNzbTransport.Selection, input: RecoveryInput,
            current: () -> Boolean,
            publish: (ByteArray, String, () -> Boolean) -> Boolean,
        ): Boolean {
            val job = currentCoroutineContext()
            val witness = recoveryWitness()
            fun allowed() = job.isActive && witness() && current()
            if (!allowed() || !input.valid() || selection.fileIdx == null && selection.fileMustInclude.isNullOrBlank() &&
                selection.episode == null) return false
            val servers = authority.saved()
            if (servers.isEmpty() || servers.any { !it.startsWith("nntps://") } ||
                NativeNzbInputs.eligibleServers(servers) != servers) return false
            val link = java.net.URI(NativeNzbInputs.mirrors(url, emptyList()).single())
            if (link.scheme != "https" || !NativeNzbInputs.permittedHost(link.host)) return false
            val payload = selection.appendTo(JSONObject().put("servers", JSONArray(servers))
                .put("nzbUrl", url).put("segmentHealth", true)).toString().toByteArray()
            val operation = Operation(::allowed)
            var bound = false
            try {
                val bytes = commands.recover(owner, payload, input, authority.disk, {
                    operation.bind(it)
                    bound = true
                }, ::allowed) ?: return false
                try {
                    fun live() = operation.open() && allowed()
                    if (!live()) return false
                    val container = input.verifiedContainer(bytes) ?: return false
                    return live() && publish(bytes, container, ::live)
                } finally {
                    bytes.fill(0)
                }
            } finally {
                payload.fill(0)
                if (!bound) operation.bind(null)
                operation.close()
            }
        }

        fun observe() {
            scope.launch {
                while (isActive && published === this@Session) {
                    delay(150)
                    if (!valid() || (quarantined && synchronized(state) { leases.isEmpty() })) {
                        invalidate(this@Session)
                        break
                    }
                    for (operation in synchronized(state) { leases.toList() }) operation.refresh()
                }
            }
        }

        /** Register before submit and retain until native removal or exact owner retirement. */
        private inner class Operation(val live: () -> Boolean) : AutoCloseable {
            private var lease: ProtectedNzbCommands.Lease? = null
            private var closed = false
            private var removing = false
            private var attempts = 0

            init { synchronized(state) { leases += this } }

            fun open() = synchronized(state) { !closed && lease != null }

            fun bind(value: ProtectedNzbCommands.Lease?) {
                synchronized(state) {
                    lease = value
                    if (value == null) leases -= this
                }
                refresh()
            }

            fun refresh() {
                if (synchronized(state) { closed } || !runCatching(live).getOrDefault(false)) close()
            }

            override fun close() {
                val job = synchronized(state) {
                    closed = true
                    if (removing || attempts >= 3) return
                    val bound = lease ?: return
                    removing = true
                    attempts++
                    register {
                        val removed = bound.remove()
                        synchronized(state) {
                            if (removed || attempts >= 3) {
                                // A failed close cannot be treated as settled. Refuse new use and retire
                                // this owner once its other streams have finished.
                                if (!removed) quarantined = true
                                lease = null
                                leases -= this@Operation
                            }
                            removing = false
                        }
                    }
                }
                job.start()
            }
        }

        suspend fun create(
            route: ProtectedNzbCommands.Route, mirrors: List<String>, providers: List<String>,
            selection: NativeNzbTransport.Selection, lifetime: () -> Boolean,
            report: (NativeNzbTransport.ReleaseReport) -> Unit, current: () -> Boolean, timeoutMs: Long,
            restricted: NativeNzbInputs.RestrictedSaved? = null,
            completeSet: Boolean = true,
            budget: NativeNzbRouting.LocalBudget = NativeNzbRouting.LocalBudget(timeoutMs),
        ): NativeNzbPlayback {
            if (restricted != null && (!owner.launch.permits(restricted) || route != ProtectedNzbCommands.Route.SAVED ||
                    restricted.servers != providers)) throw NativeNzbTransport.Unavailable(UsenetLoginBlock.RESTRICTED.reason)
            val allowed = { admitted() && current() && lifetime() && budget.remainingMs() > 0 }
            val operation = Operation(lifetime)
            var missingParts: Int? = null
            var gapBytes: Long? = null
            var received = false
            var delivered = false
            try {
                val playback = withTimeout(timeoutMs) {
                    if (quarantined || !allowed()) throw NativeNzbRouting.ControlUnavailable()
                    commands.retryCleanup(owner)
                    val servers = NativeNzbInputs.eligibleServers(providers)
                    val urls = NativeNzbInputs.mirrors(null, mirrors)
                    require(servers.isNotEmpty() && servers.size == providers.size && urls.isNotEmpty())
                    val payload = selection.appendTo(JSONObject().put("servers", JSONArray(servers)).put("nzbUrls", JSONArray(urls)))
                    val health = healthEnabled()
                    if (health) payload.put("segmentHealth", true)
                    val response = commands.submit(owner, route, payload.toString().toByteArray(),
                        disk = authority.disk, restricted = restricted, budget = budget, isCurrent = allowed) ?: throw NativeNzbRouting.ControlUnavailable()
                    operation.bind(response.lease)
                    received = true
                    if (!allowed()) throw NativeNzbRouting.ControlUnavailable()
                    val raw = response.body.toString(Charsets.UTF_8)
                    val result = JSONObject(raw)
                    val covered = restricted == null && readable() && (route != ProtectedNzbCommands.Route.SAVED ||
                        runCatching(authority.saved).getOrNull() == servers) && allowed()
                    if (covered) report(NativeNzbTransport.releaseReport(response.status, raw))
                    if (response.status == 422 && result.opt("error") == "selection_unmatched")
                        throw NativeNzbTransport.SelectionUnmatched()
                    if (response.status != 200) throw NativeNzbTransport.engineFailure(response.status, result, covered)
                    if (health) missingParts = NativeNzbTransport.selectedMissingParts(raw)
                    if (missingParts != null && completeSet && covered) gapBytes = response.selectedGapBytes
                    checkNotNull(response.lease)
                    NativeNzbPlayback("$origin/nzb/stream?key=${result.getString("key")}", operation,
                        localAdmission = { mediaCurrent() && operation.open() })
                }
                if (!allowed() || !operation.open()) throw NativeNzbRouting.ControlUnavailable()
                currentCoroutineContext().ensureActive()
                if (missingParts != null && healthEnabled() && allowed() && operation.open()) {
                    val bytes = gapBytes?.takeIf { readable() }?.let { " selectedGapBytes=$it" }.orEmpty()
                    logHealth("selected_media missingParts=$missingParts$bytes")
                }
                delivered = true
                return playback
            } catch (_: TimeoutCancellationException) {
                currentCoroutineContext().ensureActive()
                throw NativeNzbRouting.ControlUnavailable()
            } finally {
                if (!received) operation.bind(null)
                if (!delivered) operation.close()
            }
        }

        suspend fun lookup(memory: UsenetReleaseMemory, generation: Long, urls: List<String>): UsenetOutcomeEngine.Answer {
            val denied = UsenetOutcomeEngine.Answer.Unreachable
            val allowed = { readable() && admitted() && memory.accepts(this, generation) }
            if (!allowed()) return denied
            val saved = runCatching(authority.saved).getOrNull() ?: return denied
            if (saved.isEmpty() || !allowed()) return denied
            val answers = mutableListOf<UsenetReleaseMemory.EngineAnswer>()
            val batches = ArrayDeque(urls.chunked(NativeNzbTransport.OUTCOME_LOOKUP_LIMIT))
            while (batches.isNotEmpty()) {
                val batch = batches.removeFirst()
                val known = memory.knownPostHashes(batch).filterNotNull().distinct()
                val request = NativeNzbTransport.outcomeLookup(batch, known, saved)
                if (request.servers.isEmpty()) return denied
                if (request.nzbUrls.isEmpty()) continue
                val payload = NativeNzbTransport.outcomeLookupBody(request).toByteArray()
                if (payload.size > 2 * 1024 * 1024) {
                    if (batch.size == 1) return denied
                    val half = batch.size / 2
                    batches.addFirst(batch.drop(half))
                    batches.addFirst(batch.take(half))
                    continue
                }
                val reply = commands.lookup(owner, ProtectedNzbCommands.Route.SAVED, payload, allowed) ?: return denied
                if (!allowed()) return denied
                val outcomes = NativeNzbTransport.releaseOutcomes(reply.status, reply.body.toString(Charsets.UTF_8), request)
                    ?: return denied
                answers += UsenetReleaseOutcomes.engineAnswers(request.nzbUrls, memory.knownPostHashes(request.nzbUrls),
                    outcomes, request.postHashes)
            }
            if (!allowed() || answers.isEmpty() || !memory.applyProtected(this, generation, answers)) return denied
            return UsenetOutcomeEngine.Answer.Answered(ReleaseOutcomes(emptyList(), emptyList()))
        }

        fun beginForget(): suspend () -> Unit {
            val token = Any()
            synchronized(state) {
                forgetting = token
                recoveryEpoch = token
            }
            return {
                if (forgetting === token && admitted() && commands.forgetMemory(owner) { forgetting === token }) {
                    synchronized(state) { if (forgetting === token) forgetting = null }
                }
            }
        }
    }
}
