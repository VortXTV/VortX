package com.vortx.android.usenet

import com.vortx.android.engine.OHJson
import com.vortx.android.engine.OHJson.Obj
import com.vortx.android.engine.VortxServer
import java.security.SecureRandom
import java.util.UUID
import java.util.concurrent.Semaphore
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/**
 * One private embedded runtime. No endpoint discovery, HTTP fallback or implicit restart.
 * The caller supplies trusted route and storage measurements separately from the provider data.
 * Only a single JNI exchange holds [gate]. No poll delay can block retirement or cancellation.
 */
internal class ProtectedNzbCommands(
    private val native: (ByteArray, ByteArray) -> String? = { control, body ->
        if (VortxServer.isAvailable()) VortxServer.nativeProtectedV1(control, body) else null
    },
    private val nowMs: () -> Long = { System.nanoTime() / 1_000_000L },
    private val pause: suspend () -> Unit = { delay(150L) },
    private val nativeRecover: (ByteArray, ByteArray, ByteArray) -> ByteArray? = { control, original, parity ->
        VortxServer.nativeRecoverV1(control, original, parity)
    },
    private val descriptorSupport: () -> Boolean = {
        VortxServer.isAvailable() && VortxServer.nativeDescriptorRecoveryAvailableV2()
    },
    private val nativeRecoverFiles: (ByteArray, Int, Int, Int) -> Boolean = { control, original, parity, output ->
        VortxServer.nativeRecoverDescriptorsV2(control, original, parity, output)
    },
    private val volumeLimit: () -> Int = { VortxServer.nativeRecoveryVolumeLimitV2() },
    private val nativeRecoverVolumes: (ByteArray, Int, IntArray, Int) -> Boolean = { control, original, parity, output ->
        VortxServer.nativeRecoverVolumesV2(control, original, parity, output)
    },
) {
    enum class Route(internal val wire: String) { SAVED("saved"), ADDON("addon") }

    class Launch(
        val runtime: String, val port: Int, private val savedEligibility: Boolean,
        private val savedBackup: Boolean, val selectedGapBytes: Boolean, val preparationBudgetMs: Boolean,
        val recoveryVersion: Long = 0, val volumeLimit: Int = 1,
    ) {
        val downloadRecovery get() = recoveryVersion == 1L || recoveryVersion == 2L
        fun permits(policy: NativeNzbInputs.RestrictedSaved): Boolean = savedEligibility &&
            (UsenetAutomaticUse.BACKUP !in policy.usage || savedBackup)
    }

    class Owner internal constructor(
        internal val launch: Launch,
        internal val token: String,
        internal val isCurrent: () -> Boolean,
    ) {
        internal val runtime get() = launch.runtime
        val port get() = launch.port
        internal val stopIdentity = Any()
        internal val slots = Semaphore(8)
        internal val tickets = java.util.Collections.synchronizedSet(mutableSetOf<String>())
    }

    class Reply internal constructor(val status: Int, val body: ByteArray, val lease: Lease?, val selectedGapBytes: Long? = null)
    class Lease internal constructor(internal val operationId: String, private val finish: suspend (Boolean) -> Boolean) {
        suspend fun cancel(): Boolean = finish(false)
        suspend fun remove(): Boolean = finish(true)
    }

    private class PendingStop(val runtime: String, val ownerIdentity: Any?)
    private enum class Cleanup { CANCEL, REMOVE, SETTLED }

    private class Operation(val owner: Owner) {
        val id by lazy { UUID.randomUUID().toString() }
        var sent = false
        var started = 0L
        var ticket: String? = null
        var key: String? = null
        var cancelConfirmed = false
        var cleanup: Cleanup? = null
    }

    private val gate = Mutex()
    private val generations = mutableSetOf<String>()
    private val pendingCancellations = mutableSetOf<Operation>()
    private var pendingStop: PendingStop? = null
    @Volatile private var active: Owner? = null
    private var retired: Owner? = null
    private var stopped = false

    internal val closed get() = stopped
    internal val stopPending get() = pendingStop != null

    suspend fun start(
        serverHome: String,
        cacheSize: Long,
        btMaxConnections: Int,
        port: Int = 0,
        isCurrent: () -> Boolean,
    ): Owner? = acquire(null, isCurrent) {
        require(serverHome.isNotBlank() && serverHome.length <= MAX_CONTROL && '\u0000' !in serverHome)
        require(port in 0..65535 && btMaxConnections > 0)
        val bytes = ByteArray(32).also(SecureRandom()::nextBytes)
        require(bytes.any { it != 0.toByte() })
        val challenge = bytes.joinToString("") { "%02x".format(it) }
        val receipt = exchange(command("start").number("version", 1).field("challenge", challenge)
            .field("serverHome", serverHome).field("bind", "127.0.0.1").number("port", port.toLong())
            .number("cacheSize", cacheSize).number("btMaxConnections", btMaxConnections.toLong()))
        require(receipt.keys == setOf("kind", "version", "challenge", "runtime", "port", "operations", "capabilities"))
        require(receipt.text("kind") == "launched" && receipt.integer("version") == 1L &&
            receipt.text("challenge") == challenge)
        val runtime = receipt.identifier("runtime", 48)
        val bound = receipt.integer("port")
        require(bound in 1L..65535L && (port == 0 || bound == port.toLong()))
        val operations = receipt.strings("operations")
        require(operations.size == OPERATIONS.size && operations.toSet() == OPERATIONS)
        val caps = receipt.obj("capabilities")
        verifyCapabilities(caps)
        Launch(runtime, bound.toInt(),
            attempt { caps.integer("savedProviderEligibility") } == 1L,
            attempt { caps.integer("savedProviderBackup") } == 1L,
            attempt { caps.integer("selectedGapBytes") } == 1L,
            attempt { caps.integer("preparationBudgetMs") } == 1L,
            if (attempt { caps.integer("downloadRecovery") } == 1L) 1L else 0L)
    }

    /** Dedicated Android capability. No bind address, server home, player endpoint or fallback. */
    suspend fun startRecovery(isCurrent: () -> Boolean): Owner? = acquire(null, isCurrent) {
        val bytes = ByteArray(32).also(SecureRandom()::nextBytes)
        require(bytes.any { it != 0.toByte() })
        val challenge = bytes.joinToString("") { "%02x".format(it) }
        // Only an absent capability symbol identifies the old buffer-only ABI. Never
        // retry a disabled, malformed or refused file operation with a different version.
        val version = try {
            require(descriptorSupport())
            2L
        } catch (_: UnsatisfiedLinkError) {
            1L
        }
        val request = command("startRecovery").number("version", 1).field("challenge", challenge)
        if (version == 2L) request.number("downloadRecovery", version)
        val receipt = exchange(request)
        require(receipt.text("kind") == "launched" && receipt.integer("version") == 1L &&
            receipt.text("challenge") == challenge && receipt.integer("port") == 0L)
        val runtime = receipt.identifier("runtime", 48)
        // A matching, fresh no-listener receipt owns this shutdown, even if its advertised
        // operations are incompatible. A foreign or missing receipt gives us no such authority.
        try {
            require(receipt.keys == setOf("kind", "version", "challenge", "runtime", "port", "operations", "capabilities"))
            val operations = receipt.strings("operations")
            val expected = setOf("attach", "retire", "stop", "submit", "poll", "abandon", "cancel", "remove")
            require(operations.size == expected.size && operations.toSet() == expected)
            val caps = receipt.obj("capabilities")
            require(caps.keys == setOf("downloadRecovery", "selectedGapBytes") &&
                caps.integer("downloadRecovery") == version && caps.integer("selectedGapBytes") == 1L)
            val limit = if (version == 2L && attempt(volumeLimit) == RecoveryFiles.MAX_VOLUMES)
                RecoveryFiles.MAX_VOLUMES else 1
            Launch(runtime, 0, false, false, true, false, version, limit)
        } catch (failure: Throwable) {
            stopLocked(runtime, null)
            throw failure
        }
    }

    suspend fun attach(after: Owner, isCurrent: () -> Boolean): Owner? =
        acquire(after, isCurrent) { after.launch }

    private suspend fun acquire(
        after: Owner?,
        isCurrent: () -> Boolean,
        verifiedRuntime: () -> Launch,
    ): Owner? {
        var acquired: Owner? = null
        var delivered = false
        try {
            val owner = attempt {
                withContext(Dispatchers.IO) {
                    gate.withLock {
                        require(!stopped && active == null && retired === after && isCurrent())
                        currentCoroutineContext().ensureActive()
                        val launch = verifiedRuntime()
                        val runtime = launch.runtime
                        // Only a fully verified launch receipt can authorise a compensating stop.
                        try {
                            require(isCurrent())
                            currentCoroutineContext().ensureActive()
                            val ack = exchange(command("attach").field("runtime", runtime)
                                .field("expectedOwner", after?.token ?: "0"))
                            require(ack.keys == setOf("kind", "owner") && ack.text("kind") == "attached")
                            val token = ack.identifier("owner", 16)
                            require(generations.add(token) && isCurrent())
                            Owner(launch, token, isCurrent).also {
                                acquired = it
                                active = it
                                retired = null
                            }
                        } finally {
                            if (acquired == null) stopLocked(runtime, after)
                        }
                    }
                }
            } ?: return null
            if (!current(owner)) return null
            currentCoroutineContext().ensureActive()
            delivered = true
            return owner
        } finally {
            if (!delivered) acquired?.let { stop(it) }
        }
    }

    suspend fun retire(owner: Owner): Boolean = withContext(NonCancellable + Dispatchers.IO) {
        gate.withLock {
            if (active !== owner) return@withLock false
            revoke()
            if (acknowledged(command("retire", owner), "retired")) {
                retired = owner
                true
            } else {
                stopLocked(owner.runtime, owner)
                false
            }
        }
    }

    suspend fun stop(owner: Owner): Boolean = withContext(NonCancellable + Dispatchers.IO) {
        gate.withLock {
            if (active === owner || retired === owner) stopLocked(owner.runtime, owner)
            else pendingStop?.ownerIdentity === owner.stopIdentity && retryStopLocked()
        }
    }

    /** A verified launch may fail before the caller receives an owner. Never stop a live successor. */
    suspend fun retryStop(): Boolean = withContext(NonCancellable + Dispatchers.IO) {
        gate.withLock { retryStopLocked() }
    }

    private fun revoke() {
        active = null
        pendingCancellations.forEach { it.owner.slots.release() }
        pendingCancellations.clear()
    }

    private fun stopLocked(runtime: String, owner: Owner?): Boolean {
        stopped = true
        revoke()
        retired = null
        generations.clear()
        pendingStop = PendingStop(runtime, owner?.stopIdentity)
        return retryStopLocked()
    }

    private fun retryStopLocked(): Boolean {
        val stop = pendingStop ?: return false
        val gone = attempt {
            val result = exchange(command("stop").field("runtime", stop.runtime))
            // If the reply was lost after stopping, the exact runtime is already gone.
            (result.keys == setOf("kind") && result.text("kind") == "stopped") ||
                (result.keys == setOf("kind", "code") && result.text("kind") == "error" && result.text("code") == "retired")
        }
        if (gone != true) return false
        pendingStop = null
        return true
    }

    /** The operation UUID is generated here. Neither body nor route can override runtime authority. */
    suspend fun submit(
        owner: Owner,
        route: Route,
        body: ByteArray,
        requestedBytes: Long? = null,
        freeBytes: () -> Long? = { null },
        disk: (() -> Pair<Long?, Long?>)? = null,
        restricted: NativeNzbInputs.RestrictedSaved? = null,
        budget: NativeNzbRouting.LocalBudget = NativeNzbRouting.LocalBudget(),
        isCurrent: () -> Boolean = { true },
    ): Reply? = submitOperation(owner, route, body, requestedBytes, freeBytes, disk, restricted, budget, false, isCurrent)

    private suspend fun submitOperation(
        owner: Owner, route: Route, body: ByteArray, requestedBytes: Long?, freeBytes: () -> Long?,
        disk: (() -> Pair<Long?, Long?>)?, restricted: NativeNzbInputs.RestrictedSaved?,
        budget: NativeNzbRouting.LocalBudget, recovery: Boolean, isCurrent: () -> Boolean,
    ): Reply? {
        if (body.size > MAX_BODY || !owner.slots.tryAcquire()) return null
        val operation = Operation(owner)
        var delivered = false
        fun admitted() = active === owner && attempt(isCurrent) == true && current(owner) &&
            budget.remainingMs() > 0 && (!operation.sent || nowMs() - operation.started in 0L until DEADLINE_MS)
        val input = body.copyOf()
        try {
            val reply = attempt {
                withTimeoutOrNull(DEADLINE_MS) {
                    withContext(Dispatchers.IO) {
                        val create = Obj(input)
                        require(create.keys.all { it in CREATE_FIELDS } && "servers" in create.keys)
                        require(recovery == (owner.port == 0))
                        if (recovery) {
                            require(owner.launch.downloadRecovery && owner.launch.selectedGapBytes &&
                                route == Route.SAVED && restricted == null && requestedBytes == 0L && disk == null &&
                                "nzbUrl" in create.keys && "nzbUrls" !in create.keys && create.enabled("segmentHealth"))
                            create.number("downloadRecovery", owner.launch.recoveryVersion)
                        }
                        if (restricted != null) {
                            require(route == Route.SAVED && owner.launch.permits(restricted) &&
                                create.strings("servers") == restricted.servers && restricted.servers.size == restricted.usage.size)
                            val policy = Obj().number("version", 1)
                                .set("byOrdinal", OHJson.array(restricted.usage.map { OHJson.quote(it.wire) }))
                            create.set("savedProviderEligibility", policy.encoded())
                        }
                        create.field("operationId", operation.id)
                        var response = gate.withLock {
                            require(admitted())
                            val control = command("submit", owner).field("route", route.wire)
                            val (requested, free) = disk?.invoke() ?: (requestedBytes to freeBytes())
                            requested?.let { control.number("requestedBytes", it) }
                            free?.let { control.number("freeBytes", it) }
                            operation.started = nowMs()
                            require(admitted())
                            // Charge gate contention, owner checks and disk admission to the same route.
                            if (owner.launch.preparationBudgetMs) {
                                val left = budget.remainingMs()
                                require(left > 0)
                                create.number("preparationBudgetMs", minOf(left, 30_000L))
                            }
                            val payload = create.encoded()
                            val initial = try {
                                require(payload.size <= MAX_BODY && budget.remainingMs() > 0)
                                currentCoroutineContext().ensureActive()
                                operation.sent = true
                                exchange(control, payload)
                            } finally {
                                if (!operation.sent) payload.fill(0)
                            }
                            // Only these exact initial rejections prove no operation was admitted.
                            // Cancelling a never-admitted UUID consumes a native tombstone.
                            if (initial.keys == setOf("kind", "code") && initial.text("kind") == "error" &&
                                initial.text("code") in setOf("invalid", "capacity")) {
                                operation.sent = false
                                return@withContext null
                            }
                            initial
                        }
                        while (response.text("kind") == "pending") {
                            require(response.keys == setOf("kind", "ticket"))
                            val ticket = response.identifier("ticket", 16)
                            if (operation.ticket == null) require(owner.tickets.add(ticket))
                            else require(operation.ticket == ticket)
                            operation.ticket = ticket
                            require(admitted())
                            pause()
                            response = gate.withLock {
                                require(admitted())
                                currentCoroutineContext().ensureActive()
                                exchange(command("poll", owner).field("ticket", ticket))
                            }
                        }
                        require(admitted())
                        val (status, result) = response.reply()
                        val lease = if (status == 200) {
                            require("error" !in result.keys)
                            operation.key = result.text("key").also { require(KEY.matches(it)) }
                            Lease(operation.id) { remove -> finish(operation, remove) }
                        } else null
                        // Keep optional numbers out of platform JSON. Even an overflowing exponent
                        // must leave the key and structural report usable.
                        val gap = if (lease != null && restricted == null && owner.launch.selectedGapBytes &&
                            "segmentHealth" in create.keys && create.enabled("segmentHealth")) {
                            attempt { result.integer("selectedGapBytes") }?.takeIf { it > 0 }
                        } else null
                        Reply(status, result.remove("selectedGapBytes").encoded(), lease, gap)
                    }
                }
            } ?: return null
            if (!admitted()) return null
            currentCoroutineContext().ensureActive()
            operation.ticket = null // The terminal reply has consumed its ticket.
            delivered = true
            return reply
        } finally {
            input.fill(0)
            if (!delivered && operation.sent) compensate(operation) else owner.slots.release()
        }
    }

    /** Always acquire a fresh saved-provider operation. No playback handle is accepted.
     * The session owns cleanup, including cancellation while the JNI call is busy. */
    suspend fun recover(
        owner: Owner, body: ByteArray, read: RecoveryDocuments, disk: () -> Pair<Long?, Long?>,
        bind: (Lease?) -> Unit, files: RecoveryFiles? = null, permitted: () -> Boolean,
    ): RecoveryCopy? {
        fun allowed() = owner.port == 0 && owner.launch.downloadRecovery && owner.launch.selectedGapBytes &&
            current(owner) && permitted()
        if (!allowed()) return null
        // An explicit set cannot be retried as a single volume or as a legacy buffered repair.
        if (files != null && files.volumeCount !in 1..owner.launch.volumeLimit) return null
        val selected = if (owner.launch.recoveryVersion == 2L) files ?: return null else null
        fun grant(length: Long) = if (selected != null) RecoveryFiles.allowance(length, disk())
            else RecoveryInput.allowance(length, disk())
        if (!allowed() || grant(12) == null) return null
        val reply = submitOperation(owner, Route.SAVED, body, 0L, { null }, null, null,
            NativeNzbRouting.LocalBudget(), true, ::allowed) ?: return null
        bind(reply.lease)
        return try {
            val lease = reply.lease ?: return null
            val result = Obj(reply.body)
            val gap = reply.selectedGapBytes ?: return null
            if (result.keys != setOf("key", "postHash", "segmentHealth") ||
                gap !in 1L until (if (selected != null) RecoveryFiles.MAX_VIDEO else RecoveryInput.LIMIT.toLong()) ||
                NativeNzbTransport.selectedMissingParts(reply.body.toString(Charsets.UTF_8)) == null) return null
            val post = attempt { result.identifier("postHash", 64) } ?: return null
            val key = attempt { result.identifier("key", 32) } ?: return null
            fun accepts(length: Long) = length > gap && allowed() && grant(length) != null
            if (!accepts(maxOf(12L, gap + 1))) return null
            fun proof(version: Long, digest: String, requested: Long, free: Long) =
                Obj().number("version", version).field("runtime", owner.runtime).field("owner", owner.token)
                    .field("operationId", lease.operationId).field("key", key).field("postHash", post)
                    .field("sha256", digest).number("requestedBytes", requested).number("freeBytes", free).encoded()
            if (selected != null) {
                currentCoroutineContext().ensureActive()
                return attempt {
                    selected.recover(::accepts) solve@{ length, original, parity, output ->
                        val (requested, free) = grant(length) ?: return@solve false
                        val control = proof(2, selected.digest, requested, free)
                        try {
                            // As with the bounded ABI, retirement must work during a native call.
                            if (control.size > MAX_CONTROL || !allowed()) return@solve false
                            val solved = if (parity.size == 1) {
                                nativeRecoverFiles(control, original, parity.single(), output)
                            } else {
                                nativeRecoverVolumes(control, original, parity, output)
                            }
                            solved && allowed()
                        } finally {
                            control.fill(0)
                        }
                    }
                }
            }
            // A healthy or unselected file must never cause a document open. Repeat the
            // space check against the exact original before reading and before the solver.
            val documents = attempt { read(::accepts) } ?: return null
            documents.use { input ->
                if (!allowed() || !input.valid() || gap >= input.original.size) return null
                val (requested, free) = input.allowance(disk()) ?: return null
                val control = proof(1, input.digest, requested, free)
                try {
                    currentCoroutineContext().ensureActive()
                    if (!allowed() || control.size > MAX_CONTROL) return null
                    // Do not hold the control mutex across verification. The cancellation watcher
                    // can retire this exact owner while native code is running.
                    val output = attempt { nativeRecover(control, input.original, input.parity) } ?: return null
                    var handedOff = false
                    try {
                        if (!allowed()) return null
                        val container = input.verifiedContainer(output) ?: return null
                        RecoveryInput.Verified(output, container, input.digest).also { handedOff = true }
                    } finally {
                        if (!handedOff) output.fill(0)
                    }
                } finally {
                    control.fill(0)
                }
            }
        } finally {
            reply.body.fill(0)
        }
    }

    /** A lost handoff has no caller-held lease. Retain its permit until cleanup or revocation. */
    private suspend fun compensate(op: Operation) = withContext(NonCancellable + Dispatchers.IO) {
        gate.withLock<Unit> {
            if (active !== op.owner) return@withLock op.owner.slots.release()
            pendingCancellations.add(op)
            if (!finishLocked(op, remove = false)) finishLocked(op, remove = false)
        }
    }

    /** At most eight unresolved cancellations, all fenced to this exact owner. */
    suspend fun retryCleanup(owner: Owner): Boolean = withContext(NonCancellable + Dispatchers.IO) {
        gate.withLock {
            if (active !== owner || pendingCancellations.isEmpty()) return@withLock false
            pendingCancellations.toList().forEach { finishLocked(it, remove = false) }
            pendingCancellations.isEmpty()
        }
    }

    /** A dropped handoff can still cancel its own old operation, never a successor's. */
    private suspend fun finish(op: Operation, remove: Boolean): Boolean =
        withContext(NonCancellable + Dispatchers.IO) {
            gate.withLock { finishLocked(op, remove) }
        }

    private fun finishLocked(op: Operation, remove: Boolean): Boolean {
        val action = if (remove) Cleanup.REMOVE else Cleanup.CANCEL
        if (active !== op.owner || (op.cleanup != null && op.cleanup != action)) return false
        op.cleanup = action
        val confirmed = if (remove) {
            val key = op.key ?: return false
            acknowledged(command("remove", op.owner).field("operationId", op.id).field("key", key), "removed")
        } else {
            // Cancelling an operation does not remove its native ticket. Retry only missing receipts.
            op.ticket?.let { if (abandon(op.owner, it)) op.ticket = null }
            if (!op.cancelConfirmed) {
                op.cancelConfirmed = acknowledged(command("cancel", op.owner).field("operationId", op.id), "cancelled")
            }
            op.ticket == null && op.cancelConfirmed
        }
        if (confirmed) {
            op.cleanup = Cleanup.SETTLED
            if (pendingCancellations.remove(op)) op.owner.slots.release()
        }
        return confirmed
    }

    private fun abandon(owner: Owner, ticket: String) = attempt {
        val result = exchange(command("abandon", owner).field("ticket", ticket))
        // A terminal poll or a lost abandon reply can leave the original ticket already gone.
        (result.keys == setOf("kind") && result.text("kind") == "abandoned") ||
            (result.keys == setOf("kind", "code") && result.text("kind") == "error" &&
                result.text("code") == "ticket_missing")
    } == true

    suspend fun lookup(owner: Owner, route: Route, body: ByteArray, isCurrent: () -> Boolean = { true }): Reply? {
        if (body.size > MAX_BODY) return null
        val input = body.copyOf()
        return try {
            owned(owner) {
                val request = Obj(input)
                require(request.keys.all { it == "servers" || it == "nzbUrls" || it == "postHashes" })
                require(isCurrent())
                val (status, result) = exchange(command("lookup", owner).field("route", route.wire), input).reply()
                if (status == 200) {
                    require(result.keys == setOf("links", "posts"))
                    require(OHJson.array(result.raw("links")).size == request["nzbUrls"]?.let(OHJson::array).orEmpty().size)
                    require(OHJson.array(result.raw("posts")).size == request["postHashes"]?.let(OHJson::array).orEmpty().size)
                }
                Reply(status, result.encoded(), null)
            }
        } finally {
            input.fill(0)
        }
    }

    /** Acknowledges only this runtime's memory. It never acknowledges durable or legacy deletion. */
    suspend fun forgetMemory(owner: Owner, isCurrent: () -> Boolean = { true }): Boolean = owned(owner) {
        require(isCurrent())
        val ack = exchange(command("forgetMemory", owner))
        ack.keys == setOf("kind", "scope") && ack.text("kind") == "forgotten" && ack.text("scope") == "ownerMemory"
    } == true

    private suspend fun <T> owned(owner: Owner, block: () -> T): T? = attempt {
        withContext(Dispatchers.IO) {
            gate.withLock {
                require(current(owner))
                currentCoroutineContext().ensureActive()
                block()
            }
        }.takeIf { current(owner) }.also { currentCoroutineContext().ensureActive() }
    }

    private fun current(owner: Owner) = active === owner && attempt(owner.isCurrent) == true && active === owner

    private fun exchange(control: Obj, body: ByteArray = ByteArray(0)): Obj {
        val packet = control.encoded()
        require(packet.size <= MAX_CONTROL && body.size <= MAX_BODY)
        val raw = try {
            requireNotNull(native(packet, body))
        } finally {
            packet.fill(0)
            body.fill(0)
        }
        require(raw.length <= MAX_REPLY)
        val bytes = raw.toByteArray(Charsets.UTF_8)
        require(bytes.size <= MAX_REPLY && OHJson.utf8(bytes) == raw)
        return Obj(bytes)
    }

    private fun acknowledged(control: Obj, kind: String) = attempt {
        val result = exchange(control)
        result.keys == setOf("kind") && result.text("kind") == kind
    } == true

    private fun Obj.reply(): Pair<Int, Obj> {
        require(keys == setOf("kind", "status", "body") && text("kind") == "reply")
        val status = integer("status")
        val body = obj("body")
        require(status == 200L || (status in 400L..599L && body.text("error").isNotBlank() && "key" !in body.keys))
        return status.toInt() to body
    }

    private fun verifyCapabilities(caps: Obj) {
        require(caps.integer("version") == 1L && caps.integer("segmentHealth") == 1L &&
            caps.text("operationIdFormat") == "uuid")
        for (flag in listOf("raw", "multipartYenc", "checksumsRequired", "operationCancellation", "diskPreload")) {
            require(caps.enabled(flag))
        }
        val archives = caps.strings("archives")
        require(archives.distinct().size == archives.size && archives.containsAll(listOf("rar4-store", "rar5-store", "7z-copy")))
        val selection = caps.obj("selection")
        require(selection.enabled("fileIdx") && selection.enabled("fileMustInclude") && selection.enabled("episode") &&
            selection.text("fileIdxOrder") == "nzb-media-or-archive-entry-order" && selection.text("regexSyntax") == "bare-or-js-ims")
        val outcomes = caps.obj("outcomes")
        require(outcomes.integer("version") == 2L && outcomes.text("scope") == "ownerMemory" &&
            "lookup" !in outcomes.keys && "forget" !in outcomes.keys &&
            outcomes.text("postHash") == "sha256-playable-first-segment-ids-v2" &&
            outcomes.text("deadIdentity") == "sha256-playable-message-ids-v1" &&
            outcomes.text("hint") == "deadHint" && outcomes.text("missingCode") == "missing_on_every_provider")
    }

    private fun command(op: String, owner: Owner? = null): Obj = Obj().field("op", op).apply {
        if (owner != null) field("runtime", owner.runtime).field("owner", owner.token)
    }
    private fun Obj.field(key: String, value: String) = set(key, OHJson.quote(value))
    private fun Obj.number(key: String, value: Long) = set(key, OHJson.literal(value.also { require(it >= 0) }.toString()))
    private fun Obj.integer(key: String) = OHJson.integer(raw(key))
    private fun Obj.enabled(key: String) = OHJson.utf8(raw(key)) == "true"
    private fun Obj.strings(key: String) = OHJson.array(raw(key)).map(OHJson::text)
    private fun Obj.identifier(key: String, length: Int): String = text(key).also { token ->
        require(token.length == length && token.all { it in "0123456789abcdef" } && token.any { it != '0' })
    }

    private inline fun <T> attempt(block: () -> T): T? = try {
        block()
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: LinkageError) {
        null
    } catch (_: Exception) {
        null
    }

    private companion object {
        const val MAX_CONTROL = 16 * 1024
        const val MAX_BODY = 2 * 1024 * 1024
        const val MAX_REPLY = MAX_BODY + MAX_CONTROL
        const val DEADLINE_MS = 45_000L
        val KEY = Regex("[0-9a-f]{32}")
        val OPERATIONS = setOf("attach", "retire", "stop", "submit", "poll", "abandon", "cancel", "remove", "lookup", "forgetMemory")
        val CREATE_FIELDS = setOf("servers", "nzbUrls", "nzbUrl", "fileIdx", "fileMustInclude", "episode", "segmentHealth")
    }
}
