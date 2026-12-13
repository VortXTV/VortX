package com.vortx.android.usenet

import com.vortx.android.engine.OHJson
import com.vortx.android.usenet.ProtectedNzbCommands.Route
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Test
import java.util.UUID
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
        val controls = mutableListOf<OHJson.Obj>()
        val payloads = mutableListOf<ByteArray>()
        val ops get() = controls.map { it.text("op") }
        var generation = first
        val dropBeforeExecution = mutableListOf<String>()
        val executed = mutableListOf<String>()
        var abandoned: () -> String? = { """{"kind":"abandoned"}""" }
        var stopped: () -> String? = { """{"kind":"stopped"}""" }
        var launch: (String) -> String = { it }
        var command: (String) -> String? = { opened }
        var instant = 0L
        val caller = Thread.currentThread()
        fun adapter(pause: suspend () -> Unit = {}) = ProtectedNzbCommands({ control, body ->
            assertNotSame(caller, Thread.currentThread())
            val c = OHJson.Obj(control)
            controls += c
            payloads += body.copyOf()
            val op = c.text("op")
            if (op != "submit" && op != "lookup") assertEquals(0, body.size)
            if (op != "start") assertEquals(runtime, c.text("runtime"))
            if (dropBeforeExecution.remove(op)) null else when (op.also { executed += it }) {
                "start" -> {
                    val challenge = c.text("challenge")
                    assertTrue(challenge.matches(Regex("[0-9a-f]{64}")) && challenge.any { it != '0' })
                    assertEquals("127.0.0.1", c.text("bind"))
                    launch("""{"kind":"launched","challenge":"$challenge","runtime":"$runtime","version":1,"port":37891,
                        "operations":["attach","retire","stop","submit","poll","abandon","cancel","remove","lookup","forgetMemory"],
                        "capabilities":$capabilities}""")
                }
                "attach" -> """{"kind":"attached","owner":"$generation"}"""
                "retire" -> """{"kind":"retired"}"""
                "stop" -> stopped()
                "remove" -> """{"kind":"removed"}"""
                "cancel" -> """{"kind":"cancelled"}"""
                "abandon" -> abandoned()
                else -> command(op)
            }
        }, { instant }, pause)
    }

    private suspend fun ProtectedNzbCommands.open(current: () -> Boolean = { true }) =
        start("/fixture/private", 134217728L, 35, isCurrent = current)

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
        )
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
        assertFalse(result.toString().contains(key))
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
