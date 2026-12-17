package com.vortx.android.usenet

import com.vortx.android.config.RemoteConfig
import com.vortx.android.debrid.claimProviderPlay
import com.vortx.android.debrid.withProviderPlay
import kotlinx.coroutines.delay
import com.vortx.android.debrid.DebridAccountOwnerBinding
import com.vortx.android.debrid.DebridAccountOwnerState
import com.vortx.android.debrid.DebridCoordinator
import com.vortx.android.debrid.DebridKeyValueStore
import com.vortx.android.debrid.DebridKeys
import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.debrid.DebridStorageAvailability
import com.vortx.android.debrid.DebridStorageSnapshot
import com.vortx.android.debrid.LegacyOwnerReservation
import com.vortx.android.player.PlaybackOwnerEpoch
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import org.json.JSONObject
import com.vortx.android.engine.mediaAdmission
import com.vortx.android.model.Playable
import com.vortx.android.ui.viewmodel.Playback
import com.vortx.android.engine.OHJson
import com.vortx.android.usenet.ProtectedNzbCommands.Route
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.withTimeoutOrNull
import org.junit.Assert.*
import org.junit.Test
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/** Every command goes to a local fake. No library, HTTP listener, provider or app state is needed. */
class ProtectedNzbCommandsTest {
    private val runtime = "1".repeat(48)
    private val first = "1".repeat(16)
    private val second = "2".repeat(16)
    private val key = "a".repeat(32)
    private val body = """{"servers":["nntps://example.invalid:563"],"nzbUrls":["https://index.invalid/t"]}""".toByteArray()
    private val lookup = """{"nzbUrls":[],"postHashes":[],"servers":["nntps://example.invalid:563"]}""".toByteArray()
    private val capabilities = """{"version":1,"raw":true,"multipartYenc":true,"checksumsRequired":true,
        "archives":["rar4-store","rar5-store","7z-copy"],"diskPreload":true,"operationCancellation":true,
        "operationIdFormat":"uuid","segmentHealth":1,"selection":{"fileIdx":true,"fileMustInclude":true,
        "episode":true,"fileIdxOrder":"nzb-media-or-archive-entry-order","regexSyntax":"bare-or-js-ims"},
        "outcomes":{"version":2,"scope":"ownerMemory","postHash":"sha256-playable-first-segment-ids-v2",
        "deadIdentity":"sha256-playable-message-ids-v1","hint":"deadHint","missingCode":"missing_on_every_provider"}}"""
    private val opened = """{"kind":"reply","status":200,"body":{"key":"$key"}}"""

    private inner class Fake {
        val controls = java.util.concurrent.CopyOnWriteArrayList<OHJson.Obj>()
        val payloads = mutableListOf<ByteArray>()
        val ops get() = controls.map { it.text("op") }
        var generation = first
        val dropBeforeExecution = mutableListOf<String>()
        val executed = mutableListOf<String>()
        var abandoned: () -> String? = { """{"kind":"abandoned"}""" }
        var stopped: () -> String? = { """{"kind":"stopped"}""" }
        var retired: () -> Unit = {}
        var launch: (String) -> String = { it }
        var command: (String) -> String? = { opened }
        var repair: (ByteArray, ByteArray, ByteArray) -> ByteArray? = { _, _, _ -> error("Unexpected repair") }
        var support: () -> Boolean = { throw UnsatisfiedLinkError() }
        var solve: (ByteArray, Int, Int, Int) -> Boolean = { _, _, _, _ -> throw AssertionError("Unexpected file repair") }
        var limit: () -> Int = { throw UnsatisfiedLinkError() }
        var solveSet: (ByteArray, Int, IntArray, Int) -> Boolean = { _, _, _, _ -> throw AssertionError("Unexpected set") }
        var instant = 0L
        val caller = Thread.currentThread()
        fun adapter(pause: suspend () -> Unit = {}) = ProtectedNzbCommands({ control, body ->
            assertNotSame(caller, Thread.currentThread())
            val c = OHJson.Obj(control)
            controls += c
            payloads += body.copyOf()
            val op = c.text("op")
            if (op != "submit" && op != "lookup") assertEquals(0, body.size)
            if (op != "start" && op != "startRecovery") assertEquals(runtime, c.text("runtime"))
            if (dropBeforeExecution.remove(op)) null else when (op.also { executed += it }) {
                "startRecovery" -> {
                    val version = if ("downloadRecovery" in c.keys) {
                        assertEquals(setOf("op", "challenge", "version", "downloadRecovery"), c.keys)
                        assertEquals(2L, OHJson.integer(c.raw("downloadRecovery")))
                        2
                    } else {
                        assertEquals(setOf("op", "challenge", "version"), c.keys)
                        1
                    }
                    assertEquals(1L, OHJson.integer(c.raw("version")))
                    val challenge = c.text("challenge")
                    assertTrue(challenge.matches(Regex("[0-9a-f]{64}")) && challenge.any { it != '0' })
                    launch("""{"kind":"launched","challenge":"$challenge","runtime":"$runtime","version":1,"port":0,
                        "operations":["attach","retire","stop","submit","poll","abandon","cancel","remove"],
                        "capabilities":{"selectedGapBytes":1,"downloadRecovery":$version}}""")
                }
                "start" -> {
                    val challenge = c.text("challenge")
                    assertTrue(challenge.matches(Regex("[0-9a-f]{64}")) && challenge.any { it != '0' })
                    assertEquals("127.0.0.1", c.text("bind"))
                    launch("""{"kind":"launched","challenge":"$challenge","runtime":"$runtime","version":1,"port":37891,
                        "operations":["attach","retire","stop","submit","poll","abandon","cancel","remove","lookup","forgetMemory"],
                        "capabilities":$capabilities}""")
                }
                "attach" -> """{"kind":"attached","owner":"$generation"}"""
                "retire" -> { retired(); """{"kind":"retired"}""" }
                "stop" -> stopped()
                "remove" -> """{"kind":"removed"}"""
                "cancel" -> """{"kind":"cancelled"}"""
                "abandon" -> abandoned()
                else -> command(op)
            }
        }, { instant }, pause, nativeRecover = { control, original, parity -> repair(control, original, parity) },
            descriptorSupport = { support() }, nativeRecoverFiles = { c, original, parity, result -> solve(c, original, parity, result) },
            volumeLimit = { limit() }, nativeRecoverVolumes = { c, original, parts, result -> solveSet(c, original, parts, result) })
    }

    private suspend fun ProtectedNzbCommands.open(current: () -> Boolean = { true }) =
        start("/fixture/private", 134217728L, 35, isCurrent = current)

    private class Trial {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val account = DebridOwnerToken(DebridOwnerScope.Account("fixture"), 1)
        val urls = listOf("https://index.invalid/episode")
        val servers = listOf("nntps://user:password@news.invalid:563/4")
        @Volatile var enabled = true
        @Volatile var known = true
        @Volatile var confirmed = true
        @Volatile var limitsAllowed = true
        @Volatile var revision = 0L
        @Volatile var free = 10_000L
        var health = false
        val diagnostics = mutableListOf<String>()

        fun capture(): ProtectedNzbRuntime.Authority? {
            val epoch = PlaybackOwnerEpoch.capture() ?: return null
            val version = revision
            if (!known) return null
            return ProtectedNzbRuntime.Authority(epoch, account, version, { known && revision == version },
                { servers }, { UsenetDiskAllowance.bytes(-1L, free) to free }, confirmed = { confirmed })
        }

        fun runtime(factory: () -> ProtectedNzbCommands) = ProtectedNzbRuntime(
            home = { "/fixture/private" }, enabled = { enabled }, scope = scope,
            healthEnabled = { health }, logHealth = { diagnostics += it },
            capture = ::capture, factory = factory, permitsLimits = { _, _ -> limitsAllowed },
        )
    }

    @Test fun torrentProgressUsesTheSelectedFileOnTheSameVerifiedListenerOnly() = runBlocking {
        val trial = Trial()
        val fake = Fake()
        val runtime = trial.runtime { fake.adapter() }
        val hash = "8".repeat(40)
        val requests = mutableListOf<String>()
        var reply = """{"infoHash":"$hash","transferVersion":2,"downloaded":400,
            "fileIdx":0,"fileLength":99,"fileDownloaded":17,"contiguous":12}"""
        var duringRead: () -> Unit = {}
        val fixture = OkHttpClient.Builder().dns(object : okhttp3.Dns {
            override fun lookup(hostname: String) = error("No network")
        }).addInterceptor { chain ->
            val request = chain.request()
            requests.add(request.url.encodedQuery!!)
            assertEquals("GET", request.method)
            assertEquals("/$hash/stats.json", request.url.encodedPath)
            assertEquals(setOf("Accept-Encoding"), request.headers.names())
            duringRead()
            Response.Builder().request(request).protocol(Protocol.HTTP_1_1).message("synthetic")
                .code(200).body(reply.toResponseBody()).build()
        }.build()
        try {
            val session = checkNotNull(runtime.await())
            val url = "${session.origin}/$hash/0"
            var mounted = true
            fun grant(sourceIndex: Int?) = session.transferObservation(hash, 0, sourceIndex) { mounted }
            val file = checkNotNull(grant(0))
            assertTrue(file.permitsPreparedRead(url, session.origin))
            assertFalse(file.admitsFile(url, hash, 0, session.authority.epoch))
            assertNull(file.sample(url, { false }, fixture))
            assertNull(file.sample("${session.origin}/$hash/1", { true }, fixture))
            trial.confirmed = false
            assertNull(file.sample(url, { true }, fixture))
            assertTrue(requests.isEmpty())
            trial.confirmed = true
            val sample = checkNotNull(file.sample(url, { true }, fixture))
            assertEquals(17L, sample.selectedFile?.downloaded)
            assertEquals(12L, sample.selectedFile?.contiguous)
            assertEquals(listOf("view=transfer&fileIdx=0"), requests)
            reply = """{"infoHash":"$hash","transferVersion":1,"downloaded":400}"""
            val older = checkNotNull(file.sample(url, { true }, fixture))
            assertNull(older.selectedFile)
            assertEquals(400L, older.residentBytes)
            for (unverified in listOf(null, 1)) {
                assertEquals(older, checkNotNull(grant(unverified)).sample(url, { true }, fixture))
                assertEquals("view=transfer", requests.last())
            }
            assertEquals(4, requests.size)
            duringRead = { trial.confirmed = false }
            assertNull(file.sample(url, { true }, fixture))
            trial.confirmed = true
            duringRead = { mounted = false }
            assertNull(file.sample(url, { true }, fixture))
            assertNull(file.sample(url, { true }, fixture))
            assertEquals(6, requests.size)
            assertEquals(listOf("start", "attach"), fake.ops)
        } finally {
            runtime.stop()
            runtime.settle()
            trial.scope.cancel()
        }
    }

    @Test fun stoppingUnpublishesBeforeDrainingAnInFlightTorrentReadAndReusingThePort() = runBlocking {
        val trial = Trial()
        val fake = Fake()
        val runtime = trial.runtime { fake.adapter() }
        val hash = "9".repeat(40)
        val started = CompletableDeferred<Unit>()
        val release = CountDownLatch(1)
        var requests = 0
        val fixture = OkHttpClient.Builder().dns(object : okhttp3.Dns {
            override fun lookup(hostname: String) = error("No network")
        }).addInterceptor { chain ->
            requests++
            started.complete(Unit)
            check(release.await(5, TimeUnit.SECONDS))
            val reply = """{"infoHash":"$hash","transferVersion":1,"downloaded":17}"""
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).message("synthetic")
                .code(200).body(reply.toResponseBody()).build()
        }.build()
        try {
            val original = checkNotNull(runtime.await())
            val url = "${original.origin}/$hash/2"
            val grant = checkNotNull(original.transferObservation(hash, 2, 2) { true })
            val pending = async { grant.sample(url, { true }, fixture) }
            withTimeout(2_000) { started.await() }
            runtime.stop()
            assertFalse(grant.admits(url))
            assertNull(runtime.current())
            assertNull(withTimeoutOrNull(100) { runtime.settle() })
            assertFalse("stop" in fake.ops)
            release.countDown()
            assertNull(pending.await())
            withTimeout(2_000) { runtime.settle() }
            assertEquals(1, fake.ops.count { it == "stop" })
            val next = checkNotNull(runtime.await())
            assertEquals(original.origin, next.origin)
            assertNull(grant.sample(url, { true }, fixture))
            val current = checkNotNull(next.transferObservation(hash, 2, 2) { true })
            assertEquals(17L, current.sample(url, { true }, fixture)?.residentBytes)
            PlaybackOwnerEpoch.invalidate()
            assertNull(current.sample(url, { true }, fixture))
            assertEquals(2, requests)
        } finally {
            release.countDown()
            runtime.stop()
            runtime.settle()
            trial.scope.cancel()
        }
    }

    @Test fun sessionOptInChecksOnlyTheIsolatedRecoveryCapabilityAndStopsIt() = runBlocking {
        for (mode in listOf("ready", "disabled", "older", "incomplete", "refusedStop")) {
            val fake = Fake()
            if (mode == "older") fake.dropBeforeExecution += "startRecovery"
            if (mode == "incomplete") fake.launch = { it.replace("downloadRecovery", "other") }
            if (mode == "refusedStop") fake.stopped = { null }
            val runtime = DownloadRecoveryRuntime { fake.adapter() }
            assertEquals(mode, mode == "ready", runtime.support { mode != "disabled" } != null)
            assertTrue(fake.ops.none { it in setOf("start", "submit", "lookup") })
            if (mode == "ready") assertEquals(listOf("startRecovery", "attach", "retire", "stop"), fake.ops)
            if (mode == "disabled") assertTrue(fake.ops.isEmpty())
            if (mode == "refusedStop") {
                assertNull(runtime.support { true })
                assertEquals(1, fake.ops.count { it == "startRecovery" })
            }
        }
    }

    @Test fun recoveryRequiresAnExactIsolatedLaunchBeforeAnyProviderRequest() = runBlocking {
        for (version in listOf("true", "1.0", "1e0", "\"1\"", "2", "null")) {
            val fake = Fake()
            fake.launch = { it.replace("\"downloadRecovery\":1", "\"downloadRecovery\":" + version) }
            assertNull(fake.adapter().startRecovery { true })
            assertEquals(listOf("startRecovery", "stop"), fake.ops)
        }
        for (substitution in listOf("\"port\":0" to "\"port\":11470", "\"remove\"" to "\"lookup\"",
            "\"selectedGapBytes\":1" to "\"selectedGapBytes\":true",
            "\"remove\"" to "\"remove\",\"remove\"", "\"remove\"" to "\"remove\",\"forgetMemory\"")) {
            val fake = Fake()
            fake.launch = { it.replace(substitution.first, substitution.second) }
            assertNull(fake.adapter().startRecovery { true })
            assertFalse(fake.ops.any { it in setOf("attach", "start", "submit") })
        }
        val detached = Fake().apply { dropBeforeExecution += "startRecovery" }
        assertNull(detached.adapter().startRecovery { true })
        assertEquals(listOf("startRecovery"), detached.ops)
    }

    @Test fun returnTheExactLimitOnlyAfterAConfirmedProbeShutdown() = runBlocking {
        for (mode in listOf("absent", "enabled", "disabled", "unconfirmed")) {
            val fake = Fake()
            if (mode != "absent") fake.support = { mode != "disabled" }
            if (mode == "unconfirmed") fake.stopped = { null }
            val version = DownloadRecoveryRuntime { fake.adapter() }.support { true }?.version
            assertEquals(mode, when (mode) {
                "absent" -> 1L
                "enabled" -> 2L
                else -> null
            }, version)
            assertTrue(fake.ops.none { it in setOf("submit", "lookup", "start") })
            if (version != null) assertEquals(listOf("startRecovery", "attach", "retire", "stop"), fake.ops)
        }
    }

    @Test fun onlyTheExactRequestedDescriptorVersionMayAttachAndNoProbeStartsOnRefusal() = runBlocking {
        for (receipt in listOf("2", "1", "true", "2.0", "2e0", "\"2\"", "0", "3", "null")) {
            val fake = Fake()
            var calls = 0
            fake.support = { calls++; true }
            fake.launch = { it.replace("\"downloadRecovery\":2", "\"downloadRecovery\":" + receipt) }
            assertEquals(receipt, receipt == "2", DownloadRecoveryRuntime { fake.adapter() }.support { true } != null)
            assertEquals(1, calls)
            assertEquals(2L, OHJson.integer(fake.controls.first().raw("downloadRecovery")))
            assertEquals(receipt == "2", "attach" in fake.ops)
            assertFalse("submit" in fake.ops || "start" in fake.ops)
            assertEquals("stop", fake.ops.last())
        }
        val refused = Fake().apply { support = { false } }
        assertNull(DownloadRecoveryRuntime { refused.adapter() }.support { true })
        assertTrue(refused.ops.isEmpty())
    }

    @Test fun onlyTheExactVolumeCapabilityEnablesThePickerAndAConfirmedSetNeverFallsBack() = runBlocking {
        val post = "b".repeat(64)
        val unsupported = setOf("legacy", "missing", "less", "more", "failed")
        for (mode in unsupported + listOf("success", "healthy", "wrong", "refused", "disappeared", "revoke", "stale")) {
            val trial = Trial()
            val fake = Fake()
            val files = RecoveryFileFixture()
            val extra = files.extra()
            val retired = CountDownLatch(1)
            fake.retired = { retired.countDown() }
            if (mode != "legacy") fake.support = { true }
            fake.limit = {
                when (mode) {
                    "legacy" -> throw AssertionError("Legacy engine must not need volume support")
                    "missing" -> throw UnsatisfiedLinkError()
                    "less" -> 31
                    "more" -> 33
                    "failed" -> throw IllegalStateException()
                    else -> 32
                }
            }
            val probe = Fake().apply { support = fake.support; limit = fake.limit }
            val support = checkNotNull(DownloadRecoveryRuntime { probe.adapter() }.support { true })
            assertEquals(mode, if (mode in unsupported) 1 else 32, support.volumeLimit)
            assertEquals(listOf("startRecovery", "attach", "retire", "stop"), probe.ops)
            val gap = if (mode == "healthy") 0 else 1
            fake.command = {
                """{"kind":"reply","status":200,"body":{"key":"$key","postHash":"$post","segmentHealth":{"missingParts":$gap},"selectedGapBytes":$gap}}"""
            }
            var runs = 0
            var receipt: ByteArray? = null
            fake.solveSet = { control, original, parity, output ->
                runs++
                receipt = control
                assertEquals(31, original)
                assertEquals(33, output)
                assertArrayEquals(intArrayOf(32, 34), parity)
                val proof = OHJson.Obj(control)
                assertEquals(2L, OHJson.integer(proof.raw("version")))
                assertEquals(files.expected, proof.text("sha256"))
                assertEquals(OHJson.Obj(fake.payloads[fake.ops.indexOf("submit")]).text("operationId"),
                    proof.text("operationId"))
                assertEquals(files.length, OHJson.integer(proof.raw("requestedBytes")))
                files.solved()
                when (mode) {
                    "disappeared" -> throw UnsatisfiedLinkError()
                    "wrong" -> files.output.prefix[9] = 0
                    "stale" -> trial.revision++
                    "revoke" -> {
                        trial.confirmed = false
                        assertTrue(retired.await(4, TimeUnit.SECONDS))
                        assertEquals(0, files.original.closed + files.parity.closed + extra.closed + files.output.closed)
                    }
                }
                mode != "refused"
            }
            files.afterPrepare = { assertEquals("stop", fake.ops.last()) }
            try {
                val runtime = DownloadRecoveryRuntime { fake.adapter() }
                val saved = runtime.repair(checkNotNull(trial.capture()), trial.urls.single(), NativeNzbTransport.Selection(1),
                    { throw AssertionError("unexpected legacy read") }, { true }, files.inputs(listOf(files.parity, extra))) {
                        _, _, _, _ -> throw AssertionError("legacy publish")
                    }
                assertEquals(mode, mode == "success", saved)
                assertEquals(mode, if (saved) 1 else 0, files.publications)
                assertEquals(mode, if (mode in unsupported) 0 else 1, fake.ops.count { it == "submit" })
                assertEquals("stop", fake.ops.last())
                if (mode in unsupported || mode == "healthy") {
                    assertEquals(0, runs)
                    assertEquals(0, files.original.closed + files.parity.closed + extra.closed + files.allocations)
                } else {
                    assertEquals(mode, 1, runs)
                    assertEquals(1, extra.closed)
                    files.closed()
                    assertTrue(checkNotNull(receipt).all { it == 0.toByte() })
                }
            } finally {
                trial.scope.cancel()
            }
        }
    }

    @Test fun descriptorRepairOwnsOneOperationAndNeverDowngradesAfterAnExplicitRefusal() = runBlocking {
        val post = "b".repeat(64)
        for (mode in listOf("accepted", "absent", "denied", "brokenProbe", "solverFalse", "solverMissing",
            "noStop", "noRemove", "noRetire", "expired", "revoked", "changedDuringStop", "noDisk",
            "largeGap", "overLimit", "staleBeforeSave", "badReadback")) {
            val fake = Fake()
            val trial = Trial()
            val file = NativeNzbTransport.Selection(1)
            val repair = DownloadRecoveryRuntime { fake.adapter() }
            val length = if (mode == "accepted" || mode == "largeGap") RecoveryInput.LIMIT + 7L else 128L
            val files = RecoveryFileFixture(length)
            trial.free = if (mode == "noDisk") 2 * length - 1 else 2 * length
            var legacyReads = 0
            var legacyCalls = 0
            var solves = 0
            var captured: ByteArray? = null
            fake.support = {
                when (mode) {
                    "absent" -> throw UnsatisfiedLinkError()
                    "brokenProbe" -> throw IllegalStateException()
                    "denied" -> false
                    else -> true
                }
            }
            fake.command = {
                assertEquals("submit", it)
                val gap = when (mode) {
                    "largeGap" -> RecoveryInput.LIMIT.toLong()
                    "overLimit" -> 16L shl 30
                    else -> 1L
                }
                """{"kind":"reply","status":200,"body":{"key":"$key","postHash":"$post","segmentHealth":{"missingParts":1},"selectedGapBytes":$gap}}"""
            }
            if (mode == "absent") trial.free = 10_000L
            if (mode == "noRemove") fake.dropBeforeExecution += "remove"
            if (mode == "noRetire") fake.dropBeforeExecution += "retire"
            if (mode == "noStop") fake.stopped = { null }
            if (mode == "changedDuringStop") fake.stopped = {
                files.original.info = files.original.info.copy(changeNanos = 10)
                """{"kind":"stopped"}"""
            }
            if (mode == "staleBeforeSave") files.beforePublish = { trial.revision++ }
            files.afterPrepare = { assertEquals("stop", fake.ops.last()) }
            fake.repair = { _, _, _ ->
                legacyCalls++
                files.output.prefix.copyOf(length.toInt())
            }
            fake.solve = { control, original, parity, output ->
                solves++
                captured = control
                assertTrue(control.size in 1..16384)
                assertEquals(listOf(31, 32, 33), listOf(original, parity, output))
                val proof = OHJson.Obj(control)
                val create = OHJson.Obj(fake.payloads[fake.ops.indexOf("submit")])
                val submit = fake.controls.single { it.text("op") == "submit" }
                assertEquals("saved", submit.text("route"))
                assertEquals(2L, OHJson.integer(create.raw("downloadRecovery")))
                assertEquals(2L, OHJson.integer(fake.controls.first().raw("downloadRecovery")))
                assertEquals(0L, OHJson.integer(submit.raw("requestedBytes")))
                assertEquals(1L, OHJson.integer(create.raw("fileIdx")))
                assertEquals(create.text("operationId"), proof.text("operationId"))
                assertEquals(UUID.fromString(proof.text("operationId")).toString(), proof.text("operationId"))
                assertNotEquals(UUID(0L, 0L).toString(), proof.text("operationId"))
                assertEquals(setOf("version", "runtime", "owner", "operationId", "key", "postHash", "sha256",
                    "requestedBytes", "freeBytes"), proof.keys)
                assertEquals(2L, OHJson.integer(proof.raw("version")))
                assertEquals(runtime, proof.text("runtime"))
                assertEquals(first, proof.text("owner"))
                assertEquals(key, proof.text("key"))
                assertEquals(post, proof.text("postHash"))
                assertEquals(files.expected, proof.text("sha256"))
                assertEquals(length, OHJson.integer(proof.raw("requestedBytes")))
                assertEquals(trial.free, OHJson.integer(proof.raw("freeBytes")))
                assertEquals(0, files.original.closed + files.parity.closed + files.output.closed)
                files.solved()
                when (mode) {
                    "expired" -> trial.revision++
                    "revoked" -> trial.confirmed = false
                    "solverMissing" -> throw UnsatisfiedLinkError()
                    "badReadback" -> files.output.prefix[9] = 0
                }
                mode != "solverFalse"
            }
            try {
                val saved = repair.repair(checkNotNull(trial.capture()), trial.urls.single(), file,
                    {
                        legacyReads++
                        RecoveryInput(ByteArray(128), files.parity.prefix.copyOf(64), files.expected)
                    }, { true }, files.inputs()) { _, _, _, live ->
                    assertEquals("absent", mode)
                    live()
                }
                assertEquals(mode, mode in setOf("accepted", "largeGap", "absent"), saved)
                assertEquals(mode, if (mode == "absent") 1 else 0, legacyReads)
                assertEquals(mode, legacyReads, legacyCalls)
                val expected = mode !in setOf("absent", "denied", "brokenProbe", "noDisk", "overLimit")
                assertEquals(mode, if (expected) 1 else 0, solves)
                if (expected) {
                    files.closed()
                    assertTrue(checkNotNull(captured).all { it == 0.toByte() })
                }
                if (mode in setOf("denied", "brokenProbe")) assertFalse("submit" in fake.ops)
                if (mode in setOf("noStop", "noRemove", "noRetire", "expired", "revoked")) assertEquals(0, files.reads)
                assertEquals(mode, if (saved && mode != "absent") 1 else 0, files.publications)
                if (mode in setOf("denied", "brokenProbe")) assertTrue(fake.ops.isEmpty())
                else {
                    assertTrue(mode, fake.ops.count { it == "startRecovery" } == 1 && "start" !in fake.ops)
                    assertTrue(mode, fake.ops.last() == "stop")
                }
            } finally {
                trial.scope.cancel()
            }
        }
    }

    @Test fun revokingTheViewerDuringDescriptorWorkRetiresTheEngineBeforeClosingItsFiles() = runBlocking {
        val trial = Trial()
        val fake = Fake()
        val retired = CountDownLatch(1)
        val files = RecoveryFileFixture()
        val post = "b".repeat(64)
        fake.support = { true }
        fake.command = {
            """{"kind":"reply","status":200,"body":{"key":"$key","postHash":"$post","segmentHealth":{"missingParts":1},"selectedGapBytes":1}}"""
        }
        fake.retired = { retired.countDown() }
        fake.solve = { _, _, _, _ ->
            trial.confirmed = false
            assertTrue(retired.await(4, TimeUnit.SECONDS))
            assertEquals(0, files.original.closed + files.parity.closed + files.output.closed)
            files.solved()
            true
        }
        try {
            val repair = DownloadRecoveryRuntime { fake.adapter() }
            assertFalse(repair.repair(checkNotNull(trial.capture()), trial.urls.single(), NativeNzbTransport.Selection(1),
                { throw AssertionError("unexpected legacy read") }, { true }, files.inputs()) { _, _, _, _ -> false })
            assertEquals(0L, retired.count)
            assertEquals("stop", fake.ops.last())
            assertEquals(0, files.publications)
            files.closed()
        } finally {
            trial.scope.cancel()
        }
    }

    @Test fun isolatedRecoveryStopsBeforePublicationAndRefusesAnUnconfirmedStopOrReplacement() = runBlocking {
        val expected = "0000ftypmp42fixture".toByteArray()
        val hash = java.security.MessageDigest.getInstance("SHA-256").digest(expected).joinToString("") { "%02x".format(it) }
        val packets = "PAR2\u0000PKT".toByteArray().copyOf(128)
        val file = NativeNzbTransport.Selection(2, null, 1, 3)
        for (mode in listOf("accept", "old", "noStop", "noRetire", "noRemove", "replaced", "forgotten", "missing", "noConsent", "busy")) {
            val fake = Fake()
            val trial = Trial()
            val runtime = DownloadRecoveryRuntime { fake.adapter() }
            val authority = checkNotNull(trial.capture())
            val consent = AtomicBoolean(mode != "noConsent")
            var copies = 0
            var reads = 0
            var result: ByteArray? = null
            val input = RecoveryInput(expected.copyOf().also { it[12] = 0 }, packets.copyOf(), hash)
            if (mode == "old") fake.dropBeforeExecution += "startRecovery"
            if (mode == "noStop") fake.stopped = { null }
            if (mode == "noRemove") fake.dropBeforeExecution += "remove"
            if (mode == "noRetire") fake.dropBeforeExecution += "retire"
            if (mode == "missing") fake.launch = { it.replace("\"selectedGapBytes\":1", "\"unexpected\":1") }
            fake.command = { op ->
                assertEquals("submit", op)
                val c = fake.controls.single { it.text("op") == "submit" }
                assertEquals("saved", c.text("route"))
                assertEquals(0L, OHJson.integer(c.raw("requestedBytes")))
                assertFalse("freeBytes" in c.keys)
                val create = OHJson.Obj(fake.payloads[fake.ops.indexOf("submit")])
                assertEquals(1L, OHJson.integer(create.raw("downloadRecovery")))
                assertTrue("segmentHealth" in create.keys && "nzbUrl" in create.keys && "nzbUrls" !in create.keys)
                val post = "b".repeat(64)
                """{"kind":"reply","status":200,"body":{"key":"$key","postHash":"$post","segmentHealth":{"missingParts":1},"selectedGapBytes":1}}"""
            }
            fake.repair = { _, _, _ ->
                when (mode) {
                    "replaced" -> trial.revision++
                    "forgotten" -> consent.set(false)
                    "busy" -> runBlocking {
                        assertFalse(runtime.repair(authority, trial.urls.single(), file, { error("second read") },
                            { true }) { _, _, _, _ -> error("second publication") })
                    }
                }
                expected.copyOf().also { result = it }
            }
            try {
                val saved = runtime.repair(authority, trial.urls.single(), file, {
                    assertTrue(consent.get())
                    reads++
                    input
                }, consent::get) { bytes, extension, digest, live ->
                    assertTrue(live())
                    assertEquals("stop", fake.ops.last())
                    assertEquals("mp4", extension)
                    assertEquals(hash, digest)
                    assertArrayEquals(expected, bytes)
                    copies++
                    true
                }
                val ok = mode in setOf("accept", "busy")
                assertEquals(mode, ok, saved)
                assertEquals(if (ok) 1 else 0, copies)
                assertTrue(fake.ops.none { it in setOf("start", "forgetMemory", "lookup") })
                if (mode == "noConsent") assertTrue(fake.ops.isEmpty())
                else {
                    if (mode == "old" || mode == "missing") {
                        assertFalse("submit" in fake.ops)
                        assertEquals("An unsupported engine cannot open either document", 0, reads)
                    } else {
                        assertEquals(1, reads)
                        assertTrue(input.original.all { it == 0.toByte() } && input.parity.all { it == 0.toByte() })
                        assertEquals(1, fake.ops.count { it == "submit" })
                        assertTrue("retire" in fake.ops && "stop" in fake.ops)
                    }
                }
                assertTrue(result?.all { it == 0.toByte() } != false)
                if (mode == "noStop") {
                    assertFalse(runtime.repair(authority, trial.urls.single(), file, { error("quarantined") },
                        { true }) { _, _, _, _ -> error("quarantined") })
                    assertEquals(1, fake.ops.count { it == "startRecovery" })
                }
            } finally {
                input.close()
                trial.scope.cancel()
            }
        }
    }

    @Test fun deniedLengthOrFileFailureRetiresTheExactOperationWithoutRepair() = runBlocking {
        for (mode in listOf("tooLarge", "tooSmall", "shortOnSpace", "failed", "expired")) {
            val fake = Fake()
            val trial = Trial()
            val runtime = DownloadRecoveryRuntime { fake.adapter() }
            fake.command = {
                val post = "c".repeat(64)
                """{"kind":"reply","status":200,"body":{"key":"$key","postHash":"$post","segmentHealth":{"missingParts":1},"selectedGapBytes":20}}"""
            }
            try {
                var opens = 0
                val saved = runtime.repair(checkNotNull(trial.capture()), trial.urls.single(), NativeNzbTransport.Selection(1),
                    { accepts ->
                        assertEquals("submit", fake.ops.last())
                        opens++
                        if (mode == "failed") throw java.io.IOException()
                        if (mode == "expired") trial.revision++
                        assertFalse(accepts(when (mode) {
                            "tooLarge" -> RecoveryInput.LIMIT + 1L
                            "tooSmall" -> 20L
                            "shortOnSpace" -> 3000L
                            else -> 100L
                        }))
                        null
                    }, { true }) { _, _, _, _ -> error("No output expected") }
                assertFalse(saved)
                assertEquals(1, opens)
                assertEquals(listOf("remove", "retire", "stop"), fake.ops.takeLast(3))
            } finally { trial.scope.cancel() }
        }
    }

    @Test fun callerCancellationRetiresTheOneShotOwnerDuringNativeVerification() = runBlocking {
        val trial = Trial()
        val fake = Fake()
        val started = CompletableDeferred<Unit>()
        val retired = java.util.concurrent.CountDownLatch(1)
        val bytes = "0000ftypmp42fixture".toByteArray()
        val hash = java.security.MessageDigest.getInstance("SHA-256").digest(bytes).joinToString("") { "%02x".format(it) }
        val input = RecoveryInput(bytes.copyOf(), "PAR2\u0000PKT".toByteArray().copyOf(100), hash)
        fake.command = {
            assertEquals("submit", it)
            val post = "b".repeat(64)
            """{"kind":"reply","status":200,"body":{"key":"$key","postHash":"$post","segmentHealth":{"missingParts":1},"selectedGapBytes":1}}"""
        }
        fake.retired = { retired.countDown() }
        fake.repair = { _, _, _ ->
            started.complete(Unit)
            assertTrue(retired.await(5, java.util.concurrent.TimeUnit.SECONDS))
            bytes
        }
        try {
            val runtime = DownloadRecoveryRuntime { fake.adapter() }
            val task = async(Dispatchers.IO) {
                runtime.repair(checkNotNull(trial.capture()), trial.urls.single(), NativeNzbTransport.Selection(1),
                    { input }, { true }) { _, _, _, _ -> error("published after cancellation") }
            }
            withTimeout(5_000L) { started.await() }
            task.cancelAndJoin()
            assertTrue("retire" in fake.ops && fake.ops.last() == "stop")
            assertTrue(bytes.all { it == 0.toByte() } && input.original.all { it == 0.toByte() })
        } finally {
            trial.scope.cancel()
        }
    }

    @Test fun recoveryUsesAFreshSavedOperationAndOnlyPublishesTheCurrentIndependentlyVerifiedFile() = runBlocking {
        val expected = "0000ftypmp42fixture".toByteArray()
        val hash = java.security.MessageDigest.getInstance("SHA-256").digest(expected).joinToString("") { "%02x".format(it) }
        val post = "c".repeat(64)
        val packets = "PAR2\u0000PKT".toByteArray().copyOf(128)
        val damaged = expected.copyOf().also { it[12] = 0 }
        suspend fun exercise(mode: String, advertised: String? = "1") {
            val fake = Fake()
            val trial = Trial()
            val runtime = DownloadRecoveryRuntime { fake.adapter() }
            var allowed = mode != "cancelled"
            var reads = 0
            var repairs = 0
            var publications = 0
            var encoded: ByteArray? = null
            var output: ByteArray? = null
            fake.launch = { it.replace(",\"downloadRecovery\":1",
                if (advertised == null) "" else ",\"downloadRecovery\":" + advertised) }
            fake.command = {
                assertEquals("submit", it)
                val hashField = if (mode == "missingPost") "" else ",\"postHash\":\"$post\""
                if (mode == "filled") trial.free = 1
                val gap = when (mode) {
                    "noGap" -> 0
                    "impossibleGap" -> RecoveryInput.LIMIT
                    else -> 1
                }
                val extra = if (mode == "conflict") ",\"selectedGapBytes\":0" else ""
                """{"kind":"reply","status":200,"body":{"key":"$key"$hashField,"segmentHealth":{"missingParts":1$extra},"selectedGapBytes":$gap}}"""
            }
            fake.repair = { control, original, parity ->
                repairs++
                encoded = control
                val proof = OHJson.Obj(control)
                val create = OHJson.Obj(fake.payloads[fake.ops.indexOf("submit")])
                val submit = fake.controls.single { it.text("op") == "submit" }
                assertEquals("saved", submit.text("route"))
                assertEquals(0L, OHJson.integer(submit.raw("requestedBytes")))
                assertEquals(1L, OHJson.integer(create.raw("downloadRecovery")))
                assertEquals("true", OHJson.utf8(create.raw("segmentHealth")))
                assertEquals(trial.urls.single(), create.text("nzbUrl"))
                assertFalse("nzbUrls" in create.keys)
                assertEquals(setOf("version", "runtime", "owner", "operationId", "key", "postHash", "sha256",
                    "requestedBytes", "freeBytes"), proof.keys)
                assertEquals(1L, OHJson.integer(proof.raw("version")))
                assertEquals(2L, OHJson.integer(create.raw("fileIdx")))
                assertEquals(1L, OHJson.integer(create.obj("episode").raw("season")))
                assertEquals(3L, OHJson.integer(create.obj("episode").raw("episode")))
                assertEquals(create.text("operationId"), proof.text("operationId"))
                assertEquals(submit.text("runtime"), proof.text("runtime"))
                assertEquals(submit.text("owner"), proof.text("owner"))
                assertEquals(key, proof.text("key"))
                assertEquals(post, proof.text("postHash"))
                assertEquals(hash, proof.text("sha256"))
                assertEquals(5_000L, OHJson.integer(proof.raw("requestedBytes")))
                assertEquals(10_000L, OHJson.integer(proof.raw("freeBytes")))
                assertArrayEquals(damaged, original)
                assertArrayEquals(packets, parity)
                when (mode) {
                    "stale" -> trial.revision++
                    "cancel" -> allowed = false
                    "oldSymbol" -> throw UnsatisfiedLinkError()
                }
                when (mode) {
                    "corrupt" -> damaged.copyOf()
                    "short" -> expected.copyOf(5)
                    "denied" -> null
                    else -> expected.copyOf()
                }.also { output = it }
            }
            try {
                val authority = checkNotNull(trial.capture())
                if (mode == "full") trial.free = 1L
                val input = RecoveryInput(damaged.copyOf(), packets.copyOf(), hash)
                val file = if (mode == "unselected") NativeNzbTransport.Selection()
                    else NativeNzbTransport.Selection(2, null, 1, 3)
                val saved = runtime.repair(authority, trial.urls.single(), file,
                    { reads++; input }, { allowed }) { bytes, container, digest, live ->
                    assertTrue(live())
                    assertEquals(hash, digest)
                    assertEquals("mp4", container)
                    assertArrayEquals(expected, bytes)
                    publications++
                    true
                }
                val success = mode == "confirm"
                assertEquals(mode, success, saved)
                assertEquals(mode, if (success) 1 else 0, publications)
                val submitted = mode !in setOf("full", "cancelled", "unsupported", "unselected")
                assertEquals(mode, if (submitted) 1 else 0, fake.ops.count { it == "submit" })
                val admitted = submitted && mode !in setOf("missingPost", "noGap", "conflict", "filled", "impossibleGap")
                assertEquals("document opens for $mode", if (admitted) 1 else 0, reads)
                assertEquals(mode, if (admitted) 1 else 0, repairs)
                if (mode in setOf("noGap", "filled", "impossibleGap", "missingPost")) {
                    assertEquals(listOf("remove", "retire", "stop"), fake.ops.takeLast(3))
                }
                if (submitted) assertTrue("remove" in fake.ops || "retire" in fake.ops)
                assertTrue(encoded?.all { it == 0.toByte() } != false)
                assertTrue(output?.all { it == 0.toByte() } != false)
                assertTrue(trial.diagnostics.isEmpty())
                if (success) {
                    assertEquals(listOf("startRecovery", "attach", "submit", "remove", "retire", "stop"), fake.ops)
                }
            } finally { trial.scope.cancel() }
        }
        for (version in listOf(null, "true", "1.0", "1e0", "\"1\"", "2")) exercise("unsupported", version)
        for (mode in listOf("confirm", "missingPost", "noGap", "filled", "impossibleGap", "unselected", "oldSymbol", "cancelled", "full", "corrupt",
            "short", "stale", "cancel", "denied", "conflict")) exercise(mode)
    }

    @Test fun localRepairIsDiscoverableUnlessAnyApplicableSwitchDeniesIt() {
        assertTrue(RepairOptIn.enabled(RemoteConfig.Snapshot.baked()))
        val validate = RemoteConfig::class.java.getDeclaredMethod("validate", JSONObject::class.java)
            .apply { isAccessible = true }
        val keys = listOf("protectedUsenetControl", "verifiedArchiveRepair", "usenetDownloadRepair")
        for (off in keys + listOf(null)) {
            val features = JSONObject()
            keys.forEach { features.put(it, it != off) }
            val config = validate.invoke(RemoteConfig, JSONObject().put("features", features)) as RemoteConfig.Snapshot
            assertEquals("disabled key $off", off == null, RepairOptIn.enabled(config))
        }
    }

    @Test fun optInIsVoluntaryAndARevokedPromptCannotBeRestoredByReenablingOrChangingViewer() {
        val account = DebridOwnerToken(DebridOwnerScope.Account("fixture"), 1)
        val epoch = checkNotNull(PlaybackOwnerEpoch.capture())
        val original = RepairOptIn.Grant(account, epoch, "first")
        var enabled = true
        val permission = RepairOptIn.Session { enabled && it.account == account && it.epoch === epoch && it.viewer == "first" }
        assertNull(permission.state.value)
        permission.change(null, RepairOptIn.Grant(account, epoch, "second"))
        assertNull(permission.state.value)
        val staleRequest = permission.revision()
        permission.revoke()
        permission.change(null, original, staleRequest)
        assertNull("A disabled check cannot later grant permission", permission.state.value)
        permission.change(null, original)
        assertTrue(permission.current(original))
        permission.revoke()
        assertFalse(permission.current(original))
        val replacement = RepairOptIn.Grant(account, epoch, "first")
        permission.change(null, replacement)
        assertTrue(permission.current(replacement))
        assertFalse(permission.current(original))
        permission.change(original, null)
        assertTrue(permission.current(replacement))
        enabled = false
        assertFalse(permission.current(replacement))
        permission.revoke()
        permission.change(null, original)
        assertNull(permission.state.value)
    }

    @Test fun ordinaryPlaybackLaunchCannotBeUsedForRepairEvenWithLegacyCapability() = runBlocking {
        val fake = Fake()
        fake.launch = { it.replace("\"raw\":true", "\"raw\":true,\"selectedGapBytes\":1,\"downloadRecovery\":1") }
        val commands = fake.adapter()
        val owner = requireNotNull(commands.open())
        val input = RecoveryInput(ByteArray(32), "PAR2\u0000PKT".toByteArray().copyOf(100), "b".repeat(64))
        try {
            assertTrue(owner.launch.downloadRecovery)
            assertNull(commands.recover(owner, body, { input }, { 2048L to 4096L }, { error("bound") }) { true })
            assertFalse("submit" in fake.ops)
        } finally {
            input.close()
            assertTrue(commands.stop(owner))
        }
    }

    @Test fun optionalGapNumberNeverReachesThePlatformJsonParser() = runBlocking {
        for (advertised in listOf(false, true)) {
            val f = Fake()
            if (advertised) f.launch = { it.replace("\"raw\":true", "\"raw\":true,\"selectedGapBytes\":1") }
            val adapter = f.adapter()
            val owner = requireNotNull(adapter.open())
            val request = OHJson.Obj(body).set("segmentHealth", OHJson.literal("true")).encoded()
            f.command = {
                """{"kind":"reply","status":200,"body":{"key":"$key","segmentHealth":{"missingParts":3},"selectedGapBytes":1e999}}"""
            }
            val reply = requireNotNull(adapter.submit(owner, Route.SAVED, request))
            val platformBody = OHJson.Obj(reply.body)
            assertFalse("selectedGapBytes" in platformBody.keys)
            assertEquals(key, platformBody.text("key"))
            assertEquals(3L, OHJson.integer(platformBody.obj("segmentHealth").raw("missingParts")))
            assertTrue(requireNotNull(reply.lease).remove())
            assertTrue(adapter.stop(owner))
        }
    }

    @Test fun protectedGapBytesRequireNegotiationPositiveIntegersAndCurrentCompleteHealth() = runBlocking {
        val positive = """{"missingParts":3}"""
        suspend fun checkReply(version: String?, bytes: String?, expected: String?, report: String = positive,
            modes: List<String> = listOf("legacy"), optedIn: Boolean = true, revoke: Boolean = false, stale: Boolean = false) {
            val trial = Trial().apply { health = optedIn }
            val f = Fake()
            val caps = version?.let { ""","selectedGapBytes":$it""" }.orEmpty()
            f.launch = { it.replace("\"raw\":true", """"raw":true,"savedProviderEligibility":1$caps""") }
            val control = trial.runtime { f.adapter() }
            try {
                f.command = {
                    val payload = OHJson.Obj(f.payloads.last())
                    assertEquals(optedIn, "segmentHealth" in payload.keys)
                    assertFalse("selectedGapBytes" in payload.keys)
                    if (revoke) trial.health = false
                    if (stale) trial.revision++
                    val field = bytes?.let { ""","selectedGapBytes":$it""" }.orEmpty()
                    """{"kind":"reply","status":200,"body":{"key":"$key","segmentHealth":$report$field}}"""
                }
                val source = DebridCoordinator.DebridCandidate(nzbUrls = trial.urls)
                var rendering: Thread? = null
                var workerPolls = 0
                val result = runCatching { trial.coordinator(modes, control).resolvePlaybackRef(source,
                    playbackLifetimeIsCurrent = NzbPlaybackLifetime({
                        if (Thread.currentThread() === rendering) workerPolls++
                        true
                    }) { true }) }
                if (stale) assertTrue(result.isFailure) else {
                    val ref = requireNotNull(result.getOrThrow())
                    val lease = requireNotNull(ref.progressiveSession)
                    try {
                        val calls = f.payloads.size
                        rendering = Thread.currentThread()
                        assertEquals(if (expected == null) null else 3, lease.selectedNzbMissingParts(ref.url))
                        assertEquals("Info must never poll the worker lifetime", 0, workerPolls)
                        assertNull(lease.selectedNzbMissingParts(ref.url + "other"))
                        trial.health = false
                        assertNull(lease.selectedNzbMissingParts(ref.url))
                        trial.health = true
                        trial.revision++
                        assertNull(lease.selectedNzbMissingParts(ref.url))
                        assertEquals(calls, f.payloads.size)
                    } finally { lease.close() }
                    assertNull(lease.selectedNzbMissingParts(ref.url))
                }
                assertEquals(listOfNotNull(expected), trial.diagnostics)
            } finally { control.stop(); control.settle(); trial.scope.cancel() }
        }
        val count = "selected_media missingParts=3"
        for (version in listOf(null, "true", "false", "2", "1.0", "\"1\"", "1e0", "null"))
            checkReply(version, "7", count)
        for (bytes in listOf(null, "true", "null", "\"7\"", "0", "-1", "2.0", "1e1", "1e999", "9223372036854775808"))
            checkReply("1", bytes, count)
        checkReply("1", "7", null, report = """{"missingParts":0}""")
        checkReply("1", "7", null, report = """{"missingParts":3,"selectedGapBytes":7}""")
        checkReply("1", "7", null, optedIn = false)
        checkReply("1", "7", null, revoke = true)
        checkReply("1", "7", null, stale = true)
        checkReply("1", "7", count, modes = listOf("metered", "legacy"))
        checkReply("1", "7", "$count selectedGapBytes=7")
        checkReply("1", "9223372036854775807", "$count selectedGapBytes=9223372036854775807")
    }

    private fun Trial.coordinator(
        modes: List<String>, control: ProtectedNzbRuntime?, native: Boolean = true, disabled: Set<Int> = emptySet(),
        nowNanos: () -> Long = System::nanoTime,
    ): DebridCoordinator {
        val keys = DebridKeys(object : DebridKeyValueStore {
            override fun snapshot(vararg keys: String) = DebridStorageSnapshot(DebridStorageAvailability.AVAILABLE,
                keys.associateWith { null })
            override fun write(values: Map<String, String?>) = true
            override fun legacyOwnerReservation() = LegacyOwnerReservation.Missing
            override fun claimLegacyOwner(owner: String) = true
        }, DebridAccountOwnerBinding().apply { bind { DebridAccountOwnerState.Account("fixture", 1) } })
        val rows = modes.mapIndexed { i, mode ->
            val row = UsenetProviderServer("row-$i", "Saved", "news.invalid", 563, "user", "password", 4, true, enabled = i !in disabled)
            val json = row.toJson()
            if (mode != "legacy") json.put("automaticUse", mode)
            requireNotNull(UsenetProviderServer.fromJson(json))
        }
        val store = object : UsenetPlaybackProviders {
            override fun snapshot(owner: DebridOwnerToken?): UsenetProviderRead =
                UsenetProviderRead.Available(requireNotNull(owner), UsenetProviderServerList(servers = rows), revision)
            override fun isCurrent(owner: DebridOwnerToken, expectedRevision: Long) =
                account == owner && revision == expectedRevision
        }
        return DebridCoordinator(DebridResolver(keys), keys, usenetProviderStore = store,
            protectedRuntime = control, nativeUsenetEnabled = native, usenetNowNanos = nowNanos,
            nzbTransport = NativeNzbTransport({ fail("No public control probes"); null }))
    }

    @Test fun startupAndBothSelectorsShareOneAllowanceButSavedStartsItsOwn() = runBlocking {
        val trial = Trial()
        val now = java.util.concurrent.atomic.AtomicLong(0)
        val f = Fake()
        f.launch = {
            now.set(6_000_000_001L)
            it.replace("\"raw\":true", "\"raw\":true,\"preparationBudgetMs\":1")
        }
        var sends = 0
        f.command = {
            assertEquals("submit", it)
            when (++sends) {
                1 -> {
                    now.set(31_234_000_001L)
                    """{"kind":"reply","status":422,"body":{"error":"selection_unmatched"}}"""
                }
                2 -> """{"kind":"reply","status":504,"body":{"error":"provider_timeout"}}"""
                else -> opened
            }
        }
        val control = trial.runtime { f.adapter() }
        try {
            val coordinator = trial.coordinator(listOf("legacy"), control, nowNanos = now::get)
            val source = DebridCoordinator.DebridCandidate(nzbUrls = trial.urls, fileIdx = 4,
                fileMustInclude = "episode", usenetServers = listOf("nntps://addon.invalid:563/4"))
            val ready = requireNotNull(coordinator.resolvePlaybackRef(source))
            assertEquals(3, sends)
            val controls = f.controls.filter { it.text("op") == "submit" }
            assertEquals(listOf("addon", "addon", "saved"), controls.map { it.text("route") })
            assertTrue(controls.none { "preparationBudgetMs" in it.keys })
            val requests = f.payloads.takeLast(3).map { OHJson.Obj(it) }
            assertEquals(listOf(28_999L, 3_765L, 30_000L), requests.map { OHJson.integer(it.raw("preparationBudgetMs")) })
            assertEquals(listOf(true, false, true), requests.map { "fileIdx" in it.keys })
            assertEquals(3, requests.map { it.text("operationId") }.distinct().size)
            ready.progressiveSession?.close()
            Unit
        } finally { control.stop(); control.settle(); trial.scope.cancel() }
    }

    @Test fun preparationBudgetIsExactOptionalAndSampledAfterDiskAdmission() = runBlocking {
        for (version in listOf(null, "false", "true", "null", "0", "2", "1.0", "1e0", "\"1\"", "{}", "[]", "1")) {
            val f = Fake()
            if (version != null) f.launch = { it.replace("\"raw\":true", "\"raw\":true,\"preparationBudgetMs\":$version") }
            val adapter = f.adapter()
            val owner = requireNotNull(adapter.open())
            var clock = 0L
            val budget = NativeNzbRouting.LocalBudget(100) { clock }
            val supplied = OHJson.Obj(body).set("preparationBudgetMs", OHJson.literal("1")).encoded()
            assertNull(adapter.submit(owner, Route.SAVED, supplied, budget = budget))
            val reply = requireNotNull(adapter.submit(owner, Route.SAVED, body, budget = budget,
                disk = { clock = 98_000_001L; 0L to 0L }))
            val sent = OHJson.Obj(f.payloads.last())
            if (version == "1") assertEquals(1L, OHJson.integer(sent.raw("preparationBudgetMs")))
            else assertFalse("preparationBudgetMs" in sent.keys)
            assertTrue(requireNotNull(reply.lease).remove())
            assertNull(adapter.submit(owner, Route.SAVED, body, budget = budget,
                disk = { clock = 99_000_001L; 0L to 0L }))
            assertEquals(listOf("start", "attach", "submit", "remove"), f.ops)
            assertEquals(8, owner.slots.availablePermits())
            assertTrue(adapter.stop(owner))
        }
    }

    @Test fun expiryDuringStartupOrPollingNeverSendsAnotherCreateOrPublishesALateLease() = runBlocking {
        for (phase in listOf("startup", "retry", "pending", "poll")) {
            val trial = Trial()
            val now = java.util.concurrent.atomic.AtomicLong(0)
            val f = Fake()
            f.launch = {
                if (phase == "startup") now.set(35_000_000_000L)
                it.replace("\"raw\":true", "\"raw\":true,\"preparationBudgetMs\":1")
            }
            f.command = { op ->
                when {
                    phase == "retry" -> {
                        now.set(35_000_000_000L)
                        """{"kind":"reply","status":422,"body":{"error":"selection_unmatched"}}"""
                    }
                    op == "submit" -> """{"kind":"pending","ticket":"$second"}"""
                    else -> { now.set(35_000_000_000L); opened }
                }
            }
            val control = trial.runtime { f.adapter { if (phase == "pending") now.set(35_000_000_000L) } }
            try {
                val coordinator = trial.coordinator(listOf("legacy"), control, nowNanos = now::get)
                val error = runCatching { coordinator.resolvePlaybackRef(DebridCoordinator.DebridCandidate(
                    nzbUrls = trial.urls, fileIdx = 4, fileMustInclude = "episode")) }.exceptionOrNull()
                assertTrue(error is NativeNzbTransport.Unavailable)
                assertNull((error as NativeNzbTransport.Unavailable).coveredPost)
                assertEquals(if (phase == "startup") 0 else 1, f.ops.count { it == "submit" })
                assertEquals(if (phase == "poll") 1 else 0, f.ops.count { it == "poll" })
                assertEquals(if (phase == "pending" || phase == "poll") 1 else 0, f.ops.count { it == "abandon" })
                assertEquals(if (phase == "startup") 0 else 1, f.ops.count { it == "cancel" })
            } finally { control.stop(); control.settle(); trial.scope.cancel() }
        }
    }

    @Test fun unsupportedRoutesNeverReceiveRestrictedSavedCredentials() = runBlocking {
        for (version in listOf(null, "false", "true", "null", "0", "2", "1.0", "1e0", "\"1\"", "{}", "[]")) {
            val trial = Trial()
            val f = Fake()
            if (version != null) f.launch = { it.replace("\"raw\":true", "\"raw\":true,\"savedProviderEligibility\":$version") }
            val control = trial.runtime { f.adapter() }
            try {
                val source = DebridCoordinator.DebridCandidate(nzbUrls = trial.urls, nzbUrl = trial.urls.single())
                for (mode in listOf("blocked", "metered", "backup")) {
                    val modes = listOf(mode, "legacy")
                    for (coordinator in listOf(trial.coordinator(modes, control),
                        trial.coordinator(modes, null), trial.coordinator(modes, null, native = false))) {
                        val error = runCatching { coordinator.resolvePlaybackRef(source) }.exceptionOrNull()
                        assertTrue(error is NativeNzbTransport.Unavailable)
                        assertTrue(UsenetFailureMessages.forFailure(error as NativeNzbTransport.Unavailable)?.contains("Settings") == true)
                        assertFalse("submit" in f.ops)
                    }
                }
                val old = requireNotNull(trial.coordinator(listOf("legacy"), control).resolvePlaybackRef(source))
                assertEquals(1, f.ops.count { it == "submit" })
                assertFalse("savedProviderEligibility" in OHJson.Obj(f.payloads.last()).keys)
                old.progressiveSession?.close()
            } finally { control.stop(); control.settle(); trial.scope.cancel() }
        }
    }

    @Test fun anEnabledBackupRequiresBothExactCapabilitiesBeforeAnySavedSubmit() = runBlocking {
        val eligibility = "savedProviderEligibility"
        val backup = "savedProviderBackup"
        for ((valid, other) in listOf(eligibility to backup, backup to eligibility)) {
            for (value in listOf(null, "false", "true", "null", "0", "2", "1.0", "1e0", "\"1\"", "{}", "[]")) {
                val trial = Trial()
                val f = Fake()
                val extra = value?.let { ",\"$other\":$it" }.orEmpty()
                f.launch = { it.replace("\"raw\":true", "\"raw\":true,\"$valid\":1$extra") }
                val control = trial.runtime { f.adapter() }
                try {
                    val source = DebridCoordinator.DebridCandidate(nzbUrls = trial.urls)
                    val modes = listOf("backup", "legacy")
                    val error = runCatching { trial.coordinator(modes, control).resolvePlaybackRef(source) }
                        .exceptionOrNull() as NativeNzbTransport.Unavailable
                    assertTrue(UsenetFailureMessages.forFailure(error)?.contains("Settings") == true)
                    assertFalse("submit" in f.ops)
                    assertTrue(f.payloads.all { it.isEmpty() })
                    val ready = requireNotNull(trial.coordinator(modes, control, disabled = setOf(0)).resolvePlaybackRef(source))
                    val sent = OHJson.Obj(f.payloads.last())
                    assertFalse(eligibility in sent.keys)
                    assertEquals(trial.servers, OHJson.array(sent.raw("servers")).map(OHJson::text))
                    ready.progressiveSession?.close()
                } finally { control.stop(); control.settle(); trial.scope.cancel() }
            }
        }
    }

    @Test fun backupsKeepSavedPriorityWithoutLeakingIntoAddonOrRunningWithoutAPrimary() = runBlocking {
        val trial = Trial()
        val f = Fake().apply {
            launch = { it.replace("\"raw\":true", "\"raw\":true,\"savedProviderEligibility\":1,\"savedProviderBackup\":1") }
        }
        val control = trial.runtime { f.adapter() }
        try {
            val modes = listOf("backup", "unmetered", "metered", "blocked", "backup", "unmetered")
            val noPrimary = trial.coordinator(modes, control, disabled = setOf(1, 5))
            val denied = runCatching { noPrimary.resolvePlaybackRef(DebridCoordinator.DebridCandidate(nzbUrls = trial.urls)) }
                .exceptionOrNull() as NativeNzbTransport.Unavailable
            assertTrue(UsenetFailureMessages.forFailure(denied)?.contains("Settings") == true)
            assertTrue(f.ops.isEmpty())
            val addon = listOf("nntps://addon.invalid:563/4")
            val independent = requireNotNull(noPrimary.resolvePlaybackRef(
                DebridCoordinator.DebridCandidate(nzbUrls = trial.urls, usenetServers = addon)))
            assertEquals("addon", f.controls.last().text("route"))
            val addonBody = OHJson.Obj(f.payloads.last())
            assertFalse("savedProviderEligibility" in addonBody.keys)
            assertEquals(addon, OHJson.array(addonBody.raw("servers")).map(OHJson::text))
            independent.progressiveSession?.close()
            control.settle()
            var submits = 0
            f.command = {
                assertEquals("submit", it)
                if (++submits == 1) """{"kind":"reply","status":422,"body":{"error":"selection_unmatched"}}""" else opened
            }
            val source = DebridCoordinator.DebridCandidate(nzbUrls = trial.urls, fileIdx = 4, fileMustInclude = "episode")
            val ready = requireNotNull(trial.coordinator(modes, control, disabled = setOf(3)).resolvePlaybackRef(source))
            assertEquals(2, submits)
            for (i in f.controls.indices.filter { f.ops[it] == "submit" }.takeLast(2)) {
                assertEquals("saved", f.controls[i].text("route"))
                val sent = OHJson.Obj(f.payloads[i])
                assertEquals(List(5) { trial.servers.single() }, OHJson.array(sent.raw("servers")).map(OHJson::text))
                val policy = sent.obj("savedProviderEligibility")
                assertEquals(1L, OHJson.integer(policy.raw("version")))
                assertEquals(listOf("backup", "unmetered", "metered", "backup", "unmetered"),
                    OHJson.array(policy.raw("byOrdinal")).map(OHJson::text))
            }
            ready.progressiveSession?.close()
            assertFalse("forgetMemory" in f.ops)
        } finally { control.stop(); control.settle(); trial.scope.cancel() }
    }

    @Test fun negotiatedSavedPolicyRetainsOriginalDuplicateOrdinalsAcrossRetriesAndReattachment() = runBlocking {
        val trial = Trial()
        val f = Fake().apply { launch = { it.replace("\"raw\":true", "\"raw\":true,\"savedProviderEligibility\":1") } }
        val commands = f.adapter()
        val control = trial.runtime { commands }
        try {
            val source = DebridCoordinator.DebridCandidate(nzbUrls = trial.urls, fileIdx = 4, fileMustInclude = "episode")
            for (modes in listOf(listOf("blocked", "unmetered", "metered"), listOf("unmetered", "blocked"))) {
                var count = 0
                f.command = {
                    assertEquals("submit", it)
                    if (++count == 1) """{"kind":"reply","status":422,"body":{"error":"selection_unmatched"}}""" else opened
                }
                val ready = requireNotNull(trial.coordinator(modes, control).resolvePlaybackRef(source))
                assertEquals(2, count)
                for (body in f.payloads.takeLast(2).map { OHJson.Obj(it) }) {
                    assertEquals(List(modes.size) { trial.servers.single() }, OHJson.array(body.raw("servers")).map(OHJson::text))
                    val policy = body.obj("savedProviderEligibility")
                    assertEquals(1L, OHJson.integer(policy.raw("version")))
                    assertEquals(modes, OHJson.array(policy.raw("byOrdinal")).map(OHJson::text))
                }
                ready.progressiveSession?.close()
                control.settle()
                if (trial.revision == 0L) {
                    trial.revision++
                    control.invalidate()
                    control.settle()
                    f.generation = second
                }
            }
            assertEquals(1, f.ops.count { it == "start" })
            assertEquals(2, f.ops.count { it == "attach" })
            assertFalse("forgetMemory" in f.ops)
        } finally { control.stop(); control.settle(); trial.scope.cancel() }
    }

    @Test fun nextLaunchRequestIsOneShotOpaqueLocalAndBoundToViewerAndOrderedPolicy() {
        val directory = kotlin.io.path.createTempDirectory("local-limits").toFile()
        val file = java.io.File(directory, "request")
        var now = 1_700_000_000_000L
        var capable = true
        val viewer = "a".repeat(64)
        val other = "b".repeat(64)
        val primary = UsenetProviderServer("a", "Saved", "news.invalid", 563, "name", "sample", 4, true)
        val backup = primary.copy(id = "b", host = "saved.invalid", automaticUse = UsenetAutomaticUse.BACKUP)
        fun policy(vararg rows: UsenetProviderServer) = requireNotNull(NativeNzbInputs.RestrictedSaved.from(rows.toList()))
        val selected = policy(backup, primary)
        fun holder() = ProtectedLaunchChoice(file, { capable }) { now }
        try {
            val time = now
            val grant = holder()
            assertNull(grant.consume())
            assertFalse(grant.request(viewer, selected) { false })
            capable = false
            assertFalse(grant.request(viewer, selected) { true })
            capable = true
            assertFalse(file.exists())
            assertTrue(grant.request(viewer, selected) { true })
            assertFalse(file.readText().let { "name" in it || "sample" in it || "invalid" in it })
            assertTrue(grant.queued(viewer, selected))
            assertFalse(grant.cancel(other, selected))
            assertTrue(grant.cancel(viewer, selected))
            assertNull(holder().consume())
            assertTrue(grant.request(viewer, selected) { true })
            val current = requireNotNull(holder().consume())
            assertTrue(current.matches(viewer, selected))
            assertFalse(current.matches(other, selected))
            assertFalse(current.matches(viewer, policy(primary, backup)))
            assertFalse(current.matches(viewer, policy(backup.copy(automaticUse = UsenetAutomaticUse.BLOCKED), primary)))
            assertFalse(current.matches(viewer, policy(backup.copy(host = "another.invalid"), primary)))
            assertNull(holder().consume())
            for (offset in listOf(-1L, 12L * 60 * 60 * 1000)) {
                now = time
                assertTrue(grant.request(viewer, selected) { true })
                now += offset
                assertNull(holder().consume())
                assertFalse(file.exists())
            }
            file.writeText("invalid")
            assertNull(holder().consume())
            assertTrue(grant.request(viewer, selected) { true })
            capable = false
            assertNull(holder().consume())
            capable = true
            assertNull(holder().consume())
        } finally {
            file.delete()
            assertTrue(directory.delete())
        }
    }

    @Test fun negotiatedFlagsAloneCannotAuthoriseAnUnapprovedSavedList() = runBlocking {
        val trial = Trial().apply { limitsAllowed = false }
        val f = Fake().apply { launch = { it.replace("\"raw\":true", "\"raw\":true,\"savedProviderEligibility\":1,\"savedProviderBackup\":1") } }
        val control = trial.runtime { f.adapter() }
        try {
            val coordinator = trial.coordinator(listOf("backup", "unmetered"), control)
            val request = DebridCoordinator.DebridCandidate(nzbUrls = trial.urls)
            val denied = runCatching { coordinator.resolvePlaybackRef(request) }
            assertTrue(denied.exceptionOrNull() is NativeNzbTransport.Unavailable)
            assertFalse("submit" in f.ops)
            trial.limitsAllowed = true
            val result = requireNotNull(coordinator.resolvePlaybackRef(request))
            assertEquals(1, f.ops.count { it == "submit" })
            result.progressiveSession?.close()
            Unit
        } finally { control.stop(); control.settle(); trial.scope.cancel() }
    }

    @Test fun restrictedSavedPolicyCannotBeInjectedIntoAnotherRouteOrAReorderedPayload() = runBlocking {
        val row = UsenetProviderServer("one", "One", "one.invalid", 563, "name", "pass", 4, true)
        val policy = requireNotNull(NativeNzbInputs.RestrictedSaved.from(listOf(
            row.copy(id = "disabled", enabled = false, automaticUse = UsenetAutomaticUse.METERED),
            row, row.copy(id = "two", host = "two.invalid", automaticUse = UsenetAutomaticUse.BLOCKED))))
        assertEquals(2, policy.servers.size)
        val f = Fake().apply { launch = { it.replace("\"raw\":true", "\"raw\":true,\"savedProviderEligibility\":1") } }
        val adapter = f.adapter()
        val owner = requireNotNull(adapter.open())
        fun input(values: List<String>) = OHJson.Obj(body).set("servers", OHJson.array(values.map(OHJson::quote))).encoded()
        val backup = requireNotNull(NativeNzbInputs.RestrictedSaved.from(listOf(
            row, row.copy(id = "backup", host = "backup.invalid", automaticUse = UsenetAutomaticUse.BACKUP))))
        assertNull(adapter.submit(owner, Route.SAVED, input(backup.servers), restricted = backup))
        assertNull(adapter.submit(owner, Route.ADDON, input(policy.servers), restricted = policy))
        assertNull(adapter.submit(owner, Route.SAVED, input(policy.servers.reversed()), restricted = policy))
        assertNull(adapter.submit(owner, Route.SAVED, input(policy.servers.drop(1)), restricted = policy))
        assertNull(adapter.submit(owner, Route.SAVED, OHJson.Obj(body).set("savedProviderEligibility",
            """{"version":1,"byOrdinal":["unmetered"]}""".toByteArray()).encoded()))
        assertFalse("submit" in f.ops)
        assertTrue(adapter.stop(owner))
    }

    @Test fun noEligibleSavedServerStillAllowsAnIndependentAddonWithoutSendingAPolicy() = runBlocking {
        val trial = Trial()
        val f = Fake().apply { launch = { it.replace("\"raw\":true", "\"raw\":true,\"savedProviderEligibility\":1") } }
        val control = trial.runtime { f.adapter() }
        try {
            val coordinator = trial.coordinator(listOf("metered", "blocked"), control)
            val error = runCatching { coordinator.resolvePlaybackRef(DebridCoordinator.DebridCandidate(nzbUrls = trial.urls)) }
                .exceptionOrNull() as NativeNzbTransport.Unavailable
            assertTrue(UsenetFailureMessages.forFailure(error)?.contains("Settings") == true)
            assertTrue(f.ops.isEmpty())
            val addon = listOf("nntps://addon.invalid:563/4")
            val ready = requireNotNull(coordinator.resolvePlaybackRef(
                DebridCoordinator.DebridCandidate(nzbUrls = trial.urls, usenetServers = addon)))
            assertEquals("addon", f.controls.last().text("route"))
            val sent = OHJson.Obj(f.payloads.last())
            assertFalse("savedProviderEligibility" in sent.keys)
            assertEquals(addon, OHJson.array(sent.raw("servers")).map(OHJson::text))
            ready.progressiveSession?.close()
            Unit
        } finally { control.stop(); control.settle(); trial.scope.cancel() }
    }

    @Test fun guardedRouteNeverUsesCloudOrPublicControlsWhenProofIsUnavailable() = runBlocking {
        val trial = Trial()
        val f = Fake()
        val trialRuntime = trial.runtime { f.adapter() }
        try {
            assertNull(trialRuntime.current())
            trial.enabled = false
            assertNull(trialRuntime.await())
            trial.enabled = true
            trial.known = false
            assertNull(trialRuntime.await())
            assertTrue(f.ops.isEmpty())
            for (saved in listOf(emptyList(), trial.servers)) {
                val error = runCatching {
                    NativeNzbRouting.resolve(trial.urls, trial.servers, saved, null, true, isCurrent = { true },
                        local = { _, _ -> throw NativeNzbRouting.ControlUnavailable() },
                        torBox = { _, _ -> fail("Control denial is not cloud authority"); null },
                        claimFallbackCreate = { fail("No claim for unproved control"); false })
                }.exceptionOrNull()
                assertTrue(error is NativeNzbTransport.Unavailable)
            }
            trial.known = true
            val unavailable = trial.runtime { ProtectedNzbCommands({ _, _ -> throw UnsatisfiedLinkError() }) }
            assertNull(unavailable.await())
            assertNull(unavailable.current())
        } finally { trial.scope.cancel() }
    }

    @Test fun sharedMediaOriginAndRouteStayPinnedAcrossTheCoordinatorsSelectionRetry() = runBlocking {
        for (torrentFirst in listOf(true, false)) {
            val trial = Trial()
            val f = Fake()
            val commands = f.adapter()
            val trialRuntime = trial.runtime { commands }
            val keys = DebridKeys(object : DebridKeyValueStore {
                override fun snapshot(vararg keys: String) = DebridStorageSnapshot(DebridStorageAvailability.AVAILABLE,
                    keys.associateWith { null })
                override fun write(values: Map<String, String?>) = true
                override fun legacyOwnerReservation() = LegacyOwnerReservation.Missing
                override fun claimLegacyOwner(owner: String) = true
            }, DebridAccountOwnerBinding().apply { bind { DebridAccountOwnerState.Account("fixture", 1) } })
            val coordinator = DebridCoordinator(DebridResolver(keys), keys, protectedRuntime = trialRuntime,
                nzbTransport = NativeNzbTransport({ fail("No public control probes"); null }))
            var submissions = 0
            f.command = {
                assertEquals("submit", it)
                if (++submissions == 1) {
                    trial.free = 120L
                    """{"kind":"reply","status":422,"body":{"error":"selection_unmatched"}}"""
                } else opened
            }
            try {
                if (torrentFirst) assertEquals("http://127.0.0.1:37891", trialRuntime.await()?.origin)
                val candidate = DebridCoordinator.DebridCandidate(nzbUrls = trial.urls, usenetServers = trial.servers,
                    fileIdx = 4, fileMustInclude = "episode")
                val result = requireNotNull(coordinator.resolvePlaybackRef(candidate))
                assertEquals("http://127.0.0.1:37891/nzb/stream?key=$key", result.url)
                assertEquals("http://127.0.0.1:37891", trialRuntime.await()?.origin)
                assertEquals(listOf("start", "attach", "submit", "submit"), f.ops)
                val requests = f.controls.takeLast(2)
                assertEquals(listOf("addon", "addon"), requests.map { it.text("route") })
                assertEquals(listOf(5000L, 60L), requests.map { OHJson.integer(it.raw("requestedBytes")) })
                assertEquals(listOf(10000L, 120L), requests.map { OHJson.integer(it.raw("freeBytes")) })
                val attempts = f.payloads.takeLast(2).map { OHJson.Obj(it) }
                assertTrue("fileIdx" in attempts.first().keys)
                assertFalse("fileIdx" in attempts.last().keys)
                assertEquals("episode", attempts.last().text("fileMustInclude"))
                assertNotEquals(attempts.first().text("operationId"), attempts.last().text("operationId"))
                var provider = true
                var lifetime = true
                val held = Playback.Ready(Playable(result.url, "episode", playbackLease = result.progressiveSession,
                    providerAdmission = mediaAdmission({ provider }, requireNotNull(result.localAdmission)) { lifetime }))
                val torrent = Playback.Ready(Playable("http://127.0.0.1:37891/test/0", "torrent",
                    providerAdmission = mediaAdmission(null, requireNotNull(trialRuntime.current())::mediaCurrent) { lifetime }))
                assertTrue(held.isAdmitted())
                assertTrue(torrent.isAdmitted())
                lifetime = false
                assertFalse(held.isAdmitted())
                assertFalse(torrent.isAdmitted())
                lifetime = true
                assertTrue(torrent.isAdmitted())
                provider = false
                assertFalse(held.isAdmitted())
                provider = true
                assertTrue(held.isAdmitted())
                val lease = requireNotNull(result.progressiveSession)
                if (!torrentFirst) {
                    lease.close()
                    lease.close()
                    trialRuntime.settle()
                    assertEquals(1, f.ops.count { it == "remove" })
                    assertEquals(attempts.last().text("operationId"), f.controls.last().text("operationId"))
                }
                trial.revision++
                assertFalse(held.isAdmitted())
                assertFalse(torrent.isAdmitted())
                f.generation = second
                assertNull(trialRuntime.current())
                assertEquals("http://127.0.0.1:37891", trialRuntime.await()?.origin)
                assertEquals(listOf("retire", "attach"), f.ops.takeLast(2))
                assertEquals(first, f.controls.last().text("expectedOwner"))
                assertEquals(1, f.ops.count { it == "start" })
                assertFalse(held.isAdmitted())
                assertFalse(torrent.isAdmitted())
                lease.close()
                val latest = Playback.Ready(Playable(torrent.playable.url, "torrent",
                    providerAdmission = requireNotNull(trialRuntime.current())::mediaCurrent))
                assertTrue(latest.isAdmitted())
                trial.enabled = false
                assertFalse(latest.isAdmitted())
                assertNull(trialRuntime.current())
                assertNull(trialRuntime.await())
            } finally { trialRuntime.stop(); trialRuntime.settle(); trial.scope.cancel() }
        }
    }

    @Test fun protectedLookupsAreIsolatedBatchedAndNeverPayLegacyDebt() = runBlocking {
        val trial = Trial()
        val f = Fake()
        val commands = f.adapter()
        val trialRuntime = trial.runtime { commands }
        val saved = object : UsenetReleaseMemory.Storage {
            var debt: String? = "earlier"
            override fun read(): String? = null
            override fun write(value: String?) = Unit
            override fun readForgetOwed() = debt
            override fun writeForgetOwed(token: String?) { debt = token }
            override fun readBookOwner(): String? = null
            override fun writeBookOwner(owner: String) = Unit
        }
        val memory = UsenetReleaseMemory(saved, owner = { "account:fixture" }, now = { 1_000L })
        val lookups = UsenetOutcomeLookups(memory, UsenetOutcomeEngine { error("No public lookup") },
            { error("Use the captured providers") }, protectedRuntime = trialRuntime)
        val urls = List(280) { "https://index.invalid/$it/" + "a".repeat(8000) }
        val received = mutableListOf<String>()
        val hash = "e".repeat(64)
        f.command = { op ->
            assertEquals("lookup", op)
            val body = f.payloads.last()
            assertTrue(body.size <= 2 * 1024 * 1024)
            val payload = JSONObject(body.toString(Charsets.UTF_8))
            assertEquals("nntps://news.invalid:563/1", payload.getJSONArray("servers").getString(0))
            assertEquals("saved", f.controls.last().text("route"))
            val links = payload.getJSONArray("nzbUrls")
            repeat(links.length()) { received += links.getString(it) }
            val marks = List(links.length()) { """{"postHash":"$hash","outcome":"dead","at":1,"expires":100}""" }
            """{"kind":"reply","status":200,"body":{"links":[${marks.joinToString()}],"posts":[]}}"""
        }
        try {
            assertNull(lookups.ask(urls, "list", this))
            assertTrue(f.ops.isEmpty())
            val session = requireNotNull(trialRuntime.await())
            requireNotNull(lookups.ask(urls, "list", this)).join()
            assertTrue(f.ops.count { it == "lookup" } > 1)
            assertEquals(urls, received)
            assertEquals(UsenetReleaseMemory.Verdict.DEAD, memory.verdict(urls.take(1)))
            assertTrue(memory.engineMarksMissing)
            val before = memory.engineGeneration
            f.command = { null }
            requireNotNull(lookups.captureForget(trial.account, trial.revision)?.invoke(this)).join()
            assertNull(lookups.ask(urls, "next", this))
            assertFalse(session.readable())
            f.command = { """{"kind":"forgotten","scope":"ownerMemory"}""" }
            requireNotNull(lookups.captureForget(trial.account, trial.revision)?.invoke(this)).join()
            assertTrue(session.readable())
            assertEquals("earlier", saved.debt)
            assertTrue(memory.engineForgetOwed)
            memory.rememberProtected(session, before, urls.take(1),
                listOf(NativeNzbTransport.ReleaseReport(hash, false, true)), true)
            assertNull(memory.knownPostHashes(urls.take(1)).single())
            assertTrue(memory.applyProtected(session, memory.engineGeneration,
                listOf(UsenetReleaseMemory.EngineAnswer(urls.first(), hash, UsenetReleaseMemory.Verdict.DEAD, 1, 100))))
            val held = memory.snapshot()
            assertEquals(UsenetReleaseMemory.Verdict.DEAD, held.verdict(urls.take(1)))
            val queued = requireNotNull(lookups.captureForget(trial.account, trial.revision))
            PlaybackOwnerEpoch.invalidate()
            assertNull(held.verdict(urls.take(1)))
            assertNull(memory.verdict(urls.take(1)))
            memory.recordPlayed(urls.take(1), null)
            val forgetCount = f.ops.count { it == "forgetMemory" }
            assertNull(queued(this))
            assertEquals(forgetCount, f.ops.count { it == "forgetMemory" })
            assertEquals(UsenetReleaseMemory.Verdict.PLAYED, memory.verdict(urls.take(1)))
            assertFalse(memory.engineMarksMissing)
            assertTrue(UsenetReleaseMemory(saved).engineForgetOwed)
        } finally { trialRuntime.stop(); trialRuntime.settle(); trial.scope.cancel() }
    }

    @Test fun aProviderOrProfileChangeDuringLookupPublishesNoMarksAndNeverAttachesFromAList() = runBlocking {
        for (profile in listOf(false, true)) {
            val trial = Trial()
            val f = Fake()
            val commands = f.adapter()
            val trialRuntime = trial.runtime { commands }
            val memory = UsenetReleaseMemory(object : UsenetReleaseMemory.Storage {
                override fun read(): String? = null
                override fun write(value: String?) = Unit
                override fun readForgetOwed(): String? = null
                override fun writeForgetOwed(token: String?) = Unit
                override fun readBookOwner(): String? = null
                override fun writeBookOwner(owner: String) = Unit
            }, owner = { "account:fixture" })
            val lookups = UsenetOutcomeLookups(memory, UsenetOutcomeEngine { error("no public controls") },
                { emptyList() }, protectedRuntime = trialRuntime)
            f.command = {
                if (profile) PlaybackOwnerEpoch.invalidate() else trial.revision++
                """{"kind":"reply","status":200,"body":{"links":[null],"posts":[]}}"""
            }
            try {
                requireNotNull(trialRuntime.await())
                requireNotNull(lookups.ask(trial.urls, "list", this)).join()
                assertFalse(memory.engineMarksMissing)
                assertNull(lookups.ask(trial.urls, "next", this))
                assertNull(trialRuntime.current())
                assertEquals(1, f.ops.count { it == "lookup" })
                assertEquals(1, f.ops.count { it == "attach" })
            } finally { trialRuntime.stop(); trialRuntime.settle(); trial.scope.cancel() }
        }
    }

    @Test fun canceledWaitersDoNotShareAStaleLaunchAfterStopOrPortReuse() = runBlocking {
        val trial = Trial()
        val f = Fake()
        val entered = CompletableDeferred<Unit>()
        val proceed = java.util.concurrent.CountDownLatch(1)
        f.launch = { value ->
            entered.complete(Unit)
            check(proceed.await(5, java.util.concurrent.TimeUnit.SECONDS))
            value
        }
        val runtime = trial.runtime { f.adapter() }
        try {
            val first = async { runtime.await() }
            withTimeout(5_000) { entered.await() }
            val waiter = async(start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED) { runtime.await() }
            waiter.cancelAndJoin()
            assertEquals(listOf("start"), f.ops)
            runtime.stop()
            proceed.countDown()
            assertNull(withTimeout(5_000) { first.await() })
            runtime.settle()
            assertNull(runtime.current())
            assertEquals(listOf("start", "stop"), f.ops)
            assertEquals("http://127.0.0.1:37891", runtime.await()?.origin)
            assertEquals(listOf("start", "stop", "start", "attach"), f.ops)
        } finally {
            proceed.countDown()
            runtime.stop()
            runtime.settle()
            trial.scope.cancel()
        }
    }

    @Test fun identicalProviderListsRetainProvenanceAndNoControlGrantCanCreateAJob() = runBlocking {
        val trial = Trial()
        try {
            val routes = mutableListOf<Route>()
            val playback = NativeNzbRouting.resolve(trial.urls, trial.servers, trial.servers, null, true,
                protectedLocal = true, isCurrent = { true }, local = { _, _ ->
                    routes += this
                    if (this == Route.ADDON) throw NativeNzbTransport.Unavailable("provider_timeout")
                    NativeNzbPlayback("local", AutoCloseable {})
                }, torBox = { _, _ -> error("both local routes must run first") })
            assertEquals(listOf(Route.ADDON, Route.SAVED), routes)
            assertEquals("local", playback?.url)
            val denied = runCatching {
                NativeNzbRouting.resolve(trial.urls, trial.servers, emptyList(), null, true,
                    protectedLocal = true, isCurrent = { true },
                    local = { _, _ -> throw NativeNzbTransport.Unavailable("provider_timeout") },
                    torBox = { _, grant -> assertFalse(grant); null },
                    claimFallbackCreate = { fail("No saved providers to justify a recovery claim"); false })
            }.exceptionOrNull()
            assertTrue(denied is NativeNzbTransport.Unavailable)
        } finally { trial.scope.cancel() }
    }

    @Test fun onlyTheExactAuthorisedSavedListCanSupplyAProtectedFailureReceipt() = runBlocking {
        val trial = Trial()
        val fake = Fake()
        val runtime = trial.runtime { fake.adapter() }
        val hash = "a".repeat(64)
        try {
            val session = requireNotNull(runtime.await())
            fake.command = { """{"kind":"reply","status":502,"body":{"error":"missing_on_every_provider","postHash":"$hash"}}""" }
            for (servers in listOf(trial.servers + trial.servers, listOf("nntps://other.invalid:563/4"), trial.servers)) {
                val heard = mutableListOf<NativeNzbTransport.ReleaseReport>()
                val failure = runCatching {
                    session.create(Route.SAVED, trial.urls, servers, NativeNzbTransport.Selection(),
                        { true }, { heard += it }, { true }, 5_000)
                }.exceptionOrNull() as NativeNzbTransport.Unavailable
                val exact = servers == trial.servers
                assertEquals(if (exact) hash else null, failure.coveredPost)
                assertEquals(exact, heard.singleOrNull()?.missingOnEveryProvider == true)
            }
        } finally { runtime.stop(); runtime.settle(); trial.scope.cancel() }
    }

    @Test fun disablingTheGateBeforeAReplySuppressesBothMediaAndReleaseEvidence() = runBlocking {
        val trial = Trial()
        val f = Fake()
        val commands = f.adapter()
        val runtime = trial.runtime { commands }
        try {
            val session = requireNotNull(runtime.await())
            f.command = { trial.enabled = false; opened }
            val failure = runCatching {
                session.create(Route.SAVED, trial.urls, trial.servers, NativeNzbTransport.Selection(),
                    { true }, { fail("A retired operation cannot report") }, { true }, 5_000)
            }.exceptionOrNull()
            assertTrue(failure is NativeNzbRouting.ControlUnavailable)
            assertNull(runtime.current())
            assertNull(runtime.await())
            runtime.settle()
            assertTrue("cancel" in f.ops || "retire" in f.ops)
            assertEquals(1, f.ops.count { it == "submit" })
        } finally { runtime.stop(); runtime.settle(); trial.scope.cancel() }
    }

    @Test fun failedRemovalRetiresOnlyItsExactSessionAfterOtherStreamsDrain() = runBlocking {
        val trial = Trial()
        val f = Fake()
        val commands = f.adapter()
        val runtime = trial.runtime { commands }
        try {
            val old = requireNotNull(runtime.await())
            suspend fun open() = old.create(Route.SAVED, trial.urls, trial.servers,
                NativeNzbTransport.Selection(), { true }, {}, { true }, 5_000L)
            val first = open()
            val secondStream = open()
            f.dropBeforeExecution.addAll(List(3) { "remove" })
            first.lease.close()
            withTimeout(5_000) {
                while (f.ops.count { it == "remove" } < 3) delay(20)
            }
            runtime.settle()
            assertNull(runtime.await())
            assertTrue(old.valid())
            assertFalse("retire" in f.ops)
            secondStream.lease.close()
            withTimeout(5_000) { while (old.valid()) delay(20) }
            runtime.settle()
            f.generation = second
            val successor = requireNotNull(runtime.await())
            assertNotSame(old, successor)
            val count = f.ops.size
            first.lease.close()
            runtime.settle()
            assertEquals(count, f.ops.size)
            assertTrue(successor.valid())
        } finally { runtime.stop(); runtime.settle(); trial.scope.cancel() }
    }

    @Test fun aRecoveryGrantIsStillNarrowedWhenAuthorityChangesDuringTheCloudRead() = runBlocking {
        val trial = Trial()
        var attempts = 0
        var claims = 0
        var releases = 0
        try {
            val failure = runCatching {
                withProviderPlay({ true }) {
                    NativeNzbRouting.resolve(trial.urls, emptyList(), trial.servers, null, true,
                        protectedLocal = true, isCurrent = { trial.enabled },
                        local = { _, _ -> throw NativeNzbTransport.engineFailure(502,
                            JSONObject().put("error", "missing_on_every_provider").put("postHash", "a".repeat(64)), true) },
                        claimFallbackCreate = { claims++; true }, releaseFallbackCreate = { releases++ },
                        torBox = { _, allowed ->
                            assertTrue(allowed)
                            trial.enabled = false // A synchronous existing-job miss beats the monitor.
                            if (claimProviderPlay()) attempts++
                            null
                        })
                }
            }.exceptionOrNull()
            assertTrue(failure is kotlinx.coroutines.CancellationException)
            assertEquals(1, claims)
            assertEquals(1, releases)
            assertEquals(0, attempts)
        } finally { trial.scope.cancel() }
    }

    @Test fun launchIsBoundToAnExactReceiptAndOldSymbolsStayUnavailable() = runBlocking {
        val bad = listOf(
            "\"version\":1" to "\"version\":1.0", "\"version\":1" to "\"version\":1e0",
            "\"version\":1" to "\"version\":true", "\"version\":2" to "\"version\":\"2\"",
            "\"port\":37891" to "\"port\":65536", "\"port\":37891" to "\"port\":0",
            "\"port\":37891" to "\"port\":37891,\"p\\u006frt\":37891",
            "\"challenge\":\"" to "\"challenge\":\"bad", runtime to "unverified",
            "\"cancel\"" to "\"poll\"", "\"raw\":true" to "\"raw\":1", "ownerMemory" to "device",
            "\"scope\":" to "\"lookup\":\"/control\",\"scope\":", "7z-copy" to "unknown",
            "\"segmentHealth\":1" to "\"segmentHealth\":1.00000000000000000001",
            "\"episode\":true" to "\"episode\":\"true\"", "uuid" to "any", "deadHint" to "weak"
        ) + listOf("checksumsRequired", "multipartYenc").flatMap { key ->
            listOf("", "\"$key\":false,", "\"$key\":1,", "\"$key\":\"true\",").map { "\"$key\":true," to it }
        }
        for ((before, replacement) in bad) {
            val fake = Fake().apply { launch = { it.replace(before, replacement) } }
            assertNull(before, fake.adapter().open())
            assertEquals(listOf("start"), fake.ops)
        }
        assertNull(ProtectedNzbCommands({ _, _ -> throw UnsatisfiedLinkError("unavailable") }).open())
        assertNull(ProtectedNzbCommands({ _, _ -> null }).open())
        val fake = Fake().apply { generation = "invalid" }
        assertNull(fake.adapter().open())
        assertEquals(listOf("start", "attach", "stop"), fake.ops)
    }

    @Test fun originBudgetAndAbortAreHostOwnedAndOnlyTheSameKeyCanBeRemoved() = runBlocking {
        val f = Fake()
        val adapter = f.adapter()
        val owner = requireNotNull(adapter.open())
        assertEquals(37891, owner.port)
        assertEquals("0", f.controls.last().text("expectedOwner"))
        for (extra in listOf("operationId", "ticket", "owner", "freeBytes", "route", "runtime")) {
            assertNull(adapter.submit(owner, Route.ADDON, OHJson.Obj(body).set(extra, OHJson.quote("bad")).encoded()))
        }
        assertNull(adapter.submit(owner, Route.ADDON, body, requestedBytes = -1))
        assertNull(adapter.submit(owner, Route.ADDON, body, freeBytes = { -1L }))
        assertNull(adapter.submit(owner, Route.ADDON, ByteArray(2 * 1024 * 1024 + 1)))
        assertNull(adapter.submit(owner, Route.ADDON, byteArrayOf(0xc3.toByte())))
        assertEquals(listOf("start", "attach"), f.ops)
        val result = requireNotNull(adapter.submit(owner, Route.SAVED, body, 0, { 10_000_000_000L }))
        val request = f.controls.last()
        assertEquals("saved", request.text("route"))
        assertEquals(0L, OHJson.integer(request.raw("requestedBytes")))
        assertEquals(10_000_000_000L, OHJson.integer(request.raw("freeBytes")))
        val payload = OHJson.Obj(f.payloads.last())
        assertEquals(setOf("servers", "nzbUrls", "operationId"), payload.keys)
        val id = UUID.fromString(payload.text("operationId")).toString()
        assertFalse(java.util.Objects.toString(result).contains(key))
        val lease = requireNotNull(result.lease)
        assertTrue(lease.remove())
        assertEquals(key, f.controls.last().text("key"))
        assertEquals(id, f.controls.last().text("operationId"))
        lease.cancel()
        assertEquals(1, f.ops.count { it == "remove" || it == "cancel" })
        val memory = requireNotNull(adapter.submit(owner, Route.ADDON, body))
        assertEquals(setOf("op", "runtime", "owner", "route"), f.controls.last().keys)
        assertEquals("addon", f.controls.last().text("route"))
        assertTrue(requireNotNull(memory.lease).cancel())
        assertTrue(adapter.stop(owner))
    }

    @Test fun retiredOwnersCannotConsumeRepliesIssueCommandsOrStopSuccessors() = runBlocking {
        val f = Fake()
        val adapter = f.adapter()
        var owner = requireNotNull(adapter.open())
        repeat(100) { round ->
            val prior = owner
            val lease = requireNotNull(adapter.submit(prior, Route.ADDON, body)?.lease)
            assertTrue(adapter.retire(prior))
            val retired = f.generation
            f.generation = (round + 2L).toString(16).padStart(16, '0')
            owner = requireNotNull(adapter.attach(prior) { true })
            assertEquals(retired, f.controls.last().text("expectedOwner"))
            val count = f.ops.size
            assertNull(adapter.lookup(prior, Route.SAVED, lookup))
            assertFalse(adapter.forgetMemory(prior))
            assertFalse(adapter.stop(prior))
            assertFalse(adapter.retire(prior))
            assertNull(adapter.submit(prior, Route.ADDON, body))
            lease.cancel()
            assertEquals(count, f.ops.size)
        }
        val current = owner
        assertTrue(adapter.retire(current))
        assertNull(adapter.attach(current) { true })
        assertEquals("stop", f.ops.last())
    }

    @Test fun rejectedSubmissionsDoNotSpendCancellationSlots() = runBlocking {
        val f = Fake()
        val adapter = f.adapter()
        val owner = requireNotNull(adapter.open())
        repeat(257) { index ->
            val code = if (index % 2 == 0) "invalid" else "capacity"
            f.command = { """{"kind":"error","code":"$code"}""" }
            assertNull(adapter.submit(owner, Route.ADDON, body))
        }
        f.command = { opened }
        val lease = requireNotNull(adapter.submit(owner, Route.SAVED, body)?.lease)
        assertEquals(258, f.ops.count { it == "submit" })
        assertFalse("a rejected submit has no operation to cancel", "cancel" in f.ops)
        assertTrue(lease.remove())
        assertTrue(adapter.stop(owner))
    }

    @Test fun ambiguousSubmitsAndErrorsAfterPendingStillCancelTheirOwnOperation() = runBlocking {
        val rejected = """{"kind":"error","code":"invalid"}"""
        for (reply in listOf(null, """{"kind":"error","code":"unavailable"}""",
            """{"kind":"error","code":"invalid","extra":true}""", """{"kind":"pending","ticket":"$second"}""")) {
            val f = Fake()
            f.command = { if (it == "submit") reply else rejected }
            val adapter = f.adapter()
            val owner = requireNotNull(adapter.open())
            assertNull(adapter.submit(owner, Route.ADDON, body))
            assertEquals(1, f.ops.count { it == "cancel" })
            assertEquals("cancel", f.ops.last())
            assertEquals(first, f.controls.last().text("owner"))
            assertEquals(OHJson.Obj(f.payloads[2]).text("operationId"), f.controls.last().text("operationId"))
            if (reply?.contains("pending") == true) {
                assertEquals(listOf("poll", "abandon", "cancel"), f.ops.takeLast(3))
                assertEquals(second, f.controls[f.controls.lastIndex - 1].text("ticket"))
            }
            assertTrue(adapter.stop(owner))
        }
    }

    @Test fun lostStopReceiptOnlyAcceptsExactProofThatTheRuntimeIsGone() = runBlocking {
        val f = Fake()
        val adapter = f.adapter()
        val owner = requireNotNull(adapter.open())
        f.stopped = { null }
        assertFalse(adapter.stop(owner))
        for (bad in listOf("""{"kind":"error","code":"operation_mismatch"}""",
                """{"kind":"error","code":"retired","other":true}""", """{"kind":"retired"}""")) {
            f.stopped = { bad }
            assertFalse(adapter.retryStop())
        }
        f.stopped = { """{"kind":"error","code":"retired"}""" }
        assertTrue(adapter.retryStop())
        assertFalse(adapter.retryStop())
        assertTrue(f.controls.drop(2).all { it.text("runtime") == runtime && it.text("op") == "stop" })
    }

    @Test fun cancellationDuringTheFinalCheckPreventsSubmission() = runBlocking {
        val f = Fake()
        val adapter = f.adapter()
        val owner = requireNotNull(adapter.open())
        var checks = 0
        val job = async {
            val me = requireNotNull(coroutineContext[kotlinx.coroutines.Job])
            adapter.submit(owner, Route.SAVED, body, isCurrent = {
                if (++checks == 2) me.cancel()
                true
            })
        }
        job.join()
        assertTrue(job.isCancelled)
        assertEquals(listOf("start", "attach"), f.ops)
        assertTrue(adapter.stop(owner))
    }

    @Test fun failedStopLeavesOnlyTheOriginalRuntimeAvailableForStop() = runBlocking {
        val f = Fake()
        val adapter = f.adapter()
        val old = requireNotNull(adapter.open())
        assertTrue(adapter.retire(old))
        f.generation = second
        val owner = requireNotNull(adapter.attach(old) { true })
        val lease = requireNotNull(adapter.submit(owner, Route.ADDON, body)?.lease)
        f.dropBeforeExecution += "stop"
        assertFalse(adapter.stop(owner))
        assertFalse("stop" in f.executed)
        val count = f.ops.size
        assertNull(adapter.open())
        assertNull(adapter.attach(owner) { true })
        assertNull(adapter.submit(owner, Route.ADDON, body))
        assertNull(adapter.lookup(owner, Route.SAVED, lookup))
        assertFalse(adapter.forgetMemory(owner))
        assertFalse(adapter.retire(owner))
        assertFalse(lease.cancel())
        assertFalse(adapter.stop(old))
        assertEquals(count, f.ops.size)
        assertTrue(adapter.stop(owner))
        assertFalse(adapter.stop(owner))
        assertNull(adapter.open())
        assertEquals(listOf("stop", "stop"), f.ops.takeLast(2))
        assertEquals(1, f.executed.count { it == "stop" })
        assertEquals(listOf(runtime, runtime), f.controls.takeLast(2).map { it.text("runtime") })
    }

    @Test fun failedCleanupCanOnlyRetryTheSameActionAndCannotCrossToASuccessor() = runBlocking {
        for (op in listOf("remove", "cancel")) {
            val f = Fake()
            val adapter = f.adapter()
            val owner = requireNotNull(adapter.open())
            suspend fun finish(lease: ProtectedNzbCommands.Lease) =
                if (op == "remove") lease.remove() else lease.cancel()
            val lease = requireNotNull(adapter.submit(owner, Route.ADDON, body)?.lease)
            val id = OHJson.Obj(f.payloads.last()).text("operationId")
            f.dropBeforeExecution += op
            assertFalse(finish(lease))
            val count = f.ops.size
            assertFalse(if (op == "remove") lease.cancel() else lease.remove())
            assertEquals(count, f.ops.size)
            assertTrue(finish(lease))
            assertFalse(finish(lease))
            assertEquals(listOf(op, op), f.ops.takeLast(2))
            assertEquals(1, f.executed.count { it == op })
            for (control in f.controls.takeLast(2)) {
                assertEquals(first, control.text("owner"))
                assertEquals(id, control.text("operationId"))
                if (op == "remove") assertEquals(key, control.text("key"))
            }
            val stale = requireNotNull(adapter.submit(owner, Route.SAVED, body)?.lease)
            f.dropBeforeExecution += op
            assertFalse(finish(stale))
            assertTrue(adapter.retire(owner))
            f.generation = second
            val next = requireNotNull(adapter.attach(owner) { true })
            val current = requireNotNull(adapter.submit(next, Route.ADDON, body)?.lease)
            val size = f.ops.size
            assertFalse(finish(stale))
            assertEquals(size, f.ops.size)
            assertTrue(finish(current))
            assertEquals(second, f.controls.last().text("owner"))
            assertTrue(adapter.stop(next))
        }
    }

    @Test fun aLostCompensatingCancelRetriesOnceWithoutStoppingOtherWork() = runBlocking {
        val f = Fake()
        val adapter = f.adapter()
        val owner = requireNotNull(adapter.open())
        val live = requireNotNull(adapter.submit(owner, Route.ADDON, body)?.lease)
        f.dropBeforeExecution += "cancel"
        f.command = { null }
        assertNull(adapter.submit(owner, Route.SAVED, body))
        val id = OHJson.Obj(f.payloads[3]).text("operationId")
        assertEquals(listOf("submit", "cancel", "cancel"), f.ops.takeLast(3))
        assertEquals(listOf(id, id), f.controls.takeLast(2).map { it.text("operationId") })
        assertTrue(live.remove())
        assertTrue(adapter.stop(owner))
    }

    @Test fun undeliveredLaunchCanRetryOnlyItsVerifiedStop() = runBlocking {
        val f = Fake().apply { generation = "invalid" }
        val adapter = f.adapter()
        assertFalse(adapter.retryStop())
        f.dropBeforeExecution += "stop"
        assertNull(adapter.open())
        assertFalse("stop" in f.executed)
        assertNull(adapter.open())
        assertTrue(adapter.retryStop())
        assertFalse(adapter.retryStop())
        assertNull(adapter.open())
        assertEquals(listOf("start", "attach", "stop", "stop"), f.ops)
        assertEquals(listOf(runtime, runtime), f.controls.takeLast(2).map { it.text("runtime") })
        val unverified = Fake().apply { launch = { it.replace(runtime, "invalid") } }
        val other = unverified.adapter()
        assertNull(other.open())
        assertFalse(other.retryStop())
        assertEquals(listOf("start"), unverified.ops)
    }

    @Test fun unresolvedCompensationIsBoundedAndCannotFollowAnOwnerChange() = runBlocking {
        val f = Fake()
        val adapter = f.adapter()
        val owner = requireNotNull(adapter.open())
        f.command = { null }
        repeat(8) {
            f.dropBeforeExecution.addAll(listOf("cancel", "cancel"))
            assertNull(adapter.submit(owner, Route.ADDON, body))
        }
        val ids = f.payloads.filter { it.isNotEmpty() }.map { OHJson.Obj(it).text("operationId") }
        assertEquals(8, ids.toSet().size)
        assertEquals(16, f.ops.count { it == "cancel" })
        val count = f.ops.size
        assertNull(adapter.submit(owner, Route.ADDON, body))
        assertEquals(count, f.ops.size)
        assertTrue(adapter.retryCleanup(owner))
        assertFalse(adapter.retryCleanup(owner))
        assertEquals(ids.toSet(), f.controls.takeLast(8).map { it.text("operationId") }.toSet())
        assertEquals(8, f.executed.count { it == "cancel" })
        f.dropBeforeExecution.addAll(listOf("cancel", "cancel"))
        assertNull(adapter.submit(owner, Route.SAVED, body))
        assertEquals(9, f.ops.count { it == "submit" })
        assertTrue(adapter.retire(owner))
        f.generation = second
        val next = requireNotNull(adapter.attach(owner) { true })
        val size = f.ops.size
        assertFalse(adapter.retryCleanup(owner))
        assertFalse(adapter.retryCleanup(next))
        assertEquals(size, f.ops.size)
        assertTrue(adapter.stop(next))
    }

    @Test fun cancelledOperationsStillHoldTheirPermitsUntilTheirTicketsAreGone() = runBlocking {
        val f = Fake()
        val adapter = f.adapter()
        val owner = requireNotNull(adapter.open())
        var number = 0
        f.command = { op ->
            if (op == "submit") """{"kind":"pending","ticket":"${(++number).toString(16).padStart(16, '0')}"}"""
            else null
        }
        suspend fun loseAbandons() {
            f.dropBeforeExecution.addAll(listOf("abandon", "abandon"))
            assertNull(adapter.submit(owner, Route.ADDON, body))
            assertEquals(listOf("abandon", "cancel", "abandon"), f.ops.takeLast(3))
        }
        repeat(8) { loseAbandons() }
        assertEquals(8, f.executed.count { it == "cancel" })
        assertFalse("abandon" in f.executed)
        val tickets = f.controls.filter { it.text("op") == "poll" }.map { it.text("ticket") }
        assertEquals(8, tickets.toSet().size)
        val count = f.ops.size
        assertNull(adapter.submit(owner, Route.ADDON, body))
        assertEquals(count, f.ops.size)
        assertTrue(adapter.retryCleanup(owner))
        assertEquals(8, owner.slots.availablePermits())
        assertEquals(List(8) { "abandon" }, f.ops.takeLast(8))
        assertEquals(tickets.toSet(), f.controls.takeLast(8).map { it.text("ticket") }.toSet())
        assertTrue(f.controls.takeLast(8).all { it.text("owner") == first })
        assertFalse(adapter.retryCleanup(owner))
        loseAbandons()
        assertTrue(adapter.retire(owner))
        f.generation = second
        val next = requireNotNull(adapter.attach(owner) { true })
        val size = f.ops.size
        assertFalse(adapter.retryCleanup(owner))
        assertFalse(adapter.retryCleanup(next))
        assertEquals(size, f.ops.size)
        assertTrue(adapter.stop(next))
    }

    @Test fun onlyExactAbandonOrMissingTicketAcknowledgementsReleaseThePermit() = runBlocking {
        val missing = """{"kind":"error","code":"ticket_missing"}"""
        val f = Fake()
        val adapter = f.adapter()
        val owner = requireNotNull(adapter.open())
        f.command = { if (it == "submit") """{"kind":"pending","ticket":"$second"}""" else null }
        f.abandoned = { null } // Execution succeeded but the reply was lost.
        assertNull(adapter.submit(owner, Route.ADDON, body))
        assertEquals(7, owner.slots.availablePermits())
        for (bad in listOf("""{"kind":"error","code":"busy"}""", """{"kind":"abandoned","extra":1}""",
            """{"kind":"error","code":"ticket_missing","extra":1}""", """{"kind":"ticket_missing"}""", "{")) {
            f.abandoned = { bad }
            assertFalse(adapter.retryCleanup(owner))
            assertEquals(7, owner.slots.availablePermits())
        }
        f.abandoned = { missing }
        assertTrue(adapter.retryCleanup(owner))
        assertFalse(adapter.retryCleanup(owner))
        assertEquals(8, owner.slots.availablePermits())
        assertEquals(1, f.ops.count { it == "cancel" })
        assertTrue(f.controls.filter { it.text("op") == "abandon" }.all { it.text("ticket") == second })
        assertTrue(adapter.stop(owner))
    }

    @Test fun aConfirmedTicketCleanupIsNotRepeatedWhenOnlyCancellationFailed() = runBlocking {
        val f = Fake()
        val adapter = f.adapter()
        val owner = requireNotNull(adapter.open())
        f.command = { if (it == "submit") """{"kind":"pending","ticket":"$second"}""" else null }
        f.dropBeforeExecution.addAll(listOf("cancel", "cancel"))
        assertNull(adapter.submit(owner, Route.ADDON, body))
        assertEquals(7, owner.slots.availablePermits())
        assertTrue(adapter.retryCleanup(owner))
        assertEquals(listOf("abandon", "cancel", "cancel", "cancel"), f.ops.takeLast(4))
        assertEquals(8, owner.slots.availablePermits())
        assertTrue(adapter.stop(owner))
    }

    @Test fun oneTicketCannotMoveToAnotherPollOrExtendItsBudget() = runBlocking {
        val pending = """{"kind":"pending","ticket":"$first"}"""
        for (failure in listOf("ticket", "late", "malformed", "revoked", "good")) {
            val f = Fake()
            var current = true
            f.command = { op ->
                if (op == "submit") pending else when (failure) {
                    "ticket" -> pending.replace(first, second)
                    "late" -> { f.instant = 45_000L; opened }
                    "revoked" -> { current = false; opened }
                    "malformed" -> opened.replace("200", "200.0")
                    else -> opened
                }
            }
            val adapter = f.adapter { f.instant = 44_999L }
            val owner = requireNotNull(adapter.open())
            val result = adapter.submit(owner, Route.ADDON, body, isCurrent = { current })
            assertEquals(1, f.ops.count { it == "poll" })
            if (failure == "good") {
                assertEquals(200, requireNotNull(result).status)
                assertTrue(requireNotNull(result.lease).cancel())
            } else {
                assertNull(result)
                assertEquals(1, f.ops.count { it == "cancel" })
                assertEquals(first, f.controls.first { it.text("op") == "abandon" }.text("ticket"))
            }
            assertTrue(adapter.stop(owner))
        }
    }

    @Test fun cancellationAbandonsTheCapturedOperationAndNeverPollsAReplacement() = runBlocking {
        val f = Fake()
        val suspended = CompletableDeferred<Unit>()
        f.command = { """{"kind":"pending","ticket":"$second"}""" }
        val adapter = f.adapter { suspended.complete(Unit); awaitCancellation() }
        val owner = requireNotNull(adapter.open())
        val job = async { adapter.submit(owner, Route.SAVED, body) }
        withTimeout(5_000) { suspended.await() }
        job.cancelAndJoin()
        assertEquals(listOf("start", "attach", "submit", "abandon", "cancel"), f.ops)
        assertEquals(OHJson.Obj(f.payloads[2]).text("operationId"), f.controls.last().text("operationId"))
        assertTrue(adapter.stop(owner))
    }

    @Test fun eightOutstandingTicketsReserveSpaceForRetirementWithoutWaitingForAPoll() = runBlocking {
        val f = Fake()
        var count = 0
        f.command = { """{"kind":"pending","ticket":"${(++count).toString(16).padStart(16, '0')}"}""" }
        val ready = CompletableDeferred<Unit>()
        val active = java.util.concurrent.atomic.AtomicInteger()
        val adapter = f.adapter {
            if (active.incrementAndGet() == 8) ready.complete(Unit)
            awaitCancellation()
        }
        val owner = requireNotNull(adapter.open())
        val jobs = List(8) { async { adapter.submit(owner, Route.SAVED, body) } }
        withTimeout(5_000) { ready.await() }
        assertNull(withTimeout(5_000) { adapter.submit(owner, Route.SAVED, body) })
        assertEquals(8, f.ops.count { it == "submit" })
        assertTrue(withTimeout(5_000) { adapter.retire(owner) })
        f.generation = second
        val next = requireNotNull(adapter.attach(owner) { true })
        val countAtAttach = f.ops.size
        jobs.forEach { it.cancelAndJoin() }
        assertEquals(countAtAttach, f.ops.size)
        assertTrue(adapter.stop(next))
    }

    @Test fun forgetIsMemoryOnlyAndLateLookupsCannotEscapeTheViewerFence() = runBlocking {
        val f = Fake()
        val current = AtomicBoolean(true)
        val adapter = f.adapter()
        val owner = requireNotNull(adapter.open { current.get() })
        for (scope in listOf("device", "ownerMemory")) {
            f.command = { """{"kind":"forgotten","scope":"$scope"}""" }
            assertEquals(scope == "ownerMemory", adapter.forgetMemory(owner))
        }
        f.command = { """{"kind":"reply","status":200,"body":{"links":[],"posts":[]}}""" }
        assertEquals(200, adapter.lookup(owner, Route.SAVED, lookup)?.status)
        f.command = { current.set(false); """{"kind":"reply","status":200,"body":{"links":[],"posts":[]}}""" }
        assertNull(adapter.lookup(owner, Route.ADDON, lookup))
        assertFalse(adapter.forgetMemory(owner))
        assertTrue(adapter.retire(owner))
        assertTrue(adapter.stop(owner))
    }
}
