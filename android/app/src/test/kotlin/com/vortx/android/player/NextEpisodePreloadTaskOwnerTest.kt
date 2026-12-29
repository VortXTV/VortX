package com.vortx.android.player

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.advanceTimeBy
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NextEpisodePreloadTaskOwnerTest {
    private val target = NextEpisodePreloadPolicy.Target("episode-2", generation = 1L)

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun `going offline cancels only background work and keeps a committed Next`() = kotlinx.coroutines.test.runTest {
        for (joined in listOf(false, true)) {
            val owner = NextEpisodePreloadTaskOwner(this) { testScheduler.currentTime }
            val policy = NextEpisodePreloadPolicy()
            val attempt = requireNotNull(policy.evaluate(target, 400_000, 1_000_000, testScheduler.currentTime))
            val publication = CompletableDeferred<Unit>()
            var cancelled = false
            owner.launch(target, prepare = {
                try { delay(100); publication.complete(Unit); true }
                catch (e: CancellationException) { cancelled = true; throw e }
            }, onComplete = { policy.complete(attempt, it, testScheduler.currentTime) }, attempt = attempt)
            runCurrent()
            val next = if (joined) async { owner.handoff(policy, target, publication, 5_000) { true } } else null
            runCurrent()
            owner.pauseSpeculation(policy)
            runCurrent()
            assertEquals(!joined, cancelled)
            if (next != null) {
                assertTrue(next.await())
                assertTrue(publication.isCompleted)
            } else {
                assertEquals(null, policy.activeAttempt)
                assertEquals(null, policy.evaluate(target, 500_000, 1_000_000, testScheduler.currentTime))
                assertTrue(policy.evaluate(target, 500_000, 1_000_000, testScheduler.currentTime + 60_000) != null)
            }
        }
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun `a withdrawn Next retires only its own deferred network work`() = kotlinx.coroutines.test.runTest {
        for (action in listOf("cancel", "withdraw", "replace")) {
            val owner = NextEpisodePreloadTaskOwner(this) { testScheduler.currentTime }
            val policy = NextEpisodePreloadPolicy()
            val attempt = requireNotNull(policy.evaluate(target, 400_000, 1_000_000, testScheduler.currentTime))
            val release = CompletableDeferred<Unit>()
            var continued = false
            var admitted = true
            var replacement = false
            owner.launch(target, prepare = { release.await(); continued = true; true },
                onComplete = { policy.complete(attempt, it, testScheduler.currentTime) }, attempt = attempt)
            runCurrent()
            val next = async { owner.handoff(policy, target, CompletableDeferred(), 5_000) { admitted } }
            runCurrent()
            owner.pauseSpeculation(policy)
            when (action) {
                "cancel" -> next.cancel()
                "withdraw" -> { admitted = false; advanceTimeBy(350) }
                else -> {
                    policy.invalidate()
                    owner.launch(target, prepare = { release.await(); true }, onComplete = { replacement = it })
                }
            }
            runCurrent()
            assertTrue(action, next.isCompleted)
            if (!next.isCancelled) assertFalse(action, next.await())
            release.complete(Unit)
            runCurrent()
            assertFalse(action, continued)
            assertFalse(action, policy.isReady(target))
            assertEquals(action, action == "replace", replacement)
            owner.cancel()
        }
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun `failed warm and exhausted budgets fall back once without restarting the clock`() = kotlinx.coroutines.test.runTest {
        for ((sourceBudget, attemptBudget, expected) in listOf(
            Triple(5_000L, 5_000L, 75L), Triple(40L, 5_000L, 40L), Triple(5_000L, 30L, 30L),
            Triple(5_000L, 5_000L, 350L),
        )) {
            val owner = NextEpisodePreloadTaskOwner(this) { testScheduler.currentTime }
            val policy = NextEpisodePreloadPolicy()
            val start = testScheduler.currentTime
            val attempt = requireNotNull(policy.evaluate(target, 400_000, 1_000_000, start, attemptBudget))
            var attempts = 0
            var stopped = false
            owner.launch(target, prepare = {
                attempts++
                try { delay(if (expected == 350L) 5_000L else 75L); false } finally { stopped = true }
            }, onComplete = { policy.complete(attempt, it, testScheduler.currentTime) }, attempt = attempt)
            runCurrent()
            assertTrue(owner.handoff(policy, target, CompletableDeferred(), sourceBudget) { true })
            runCurrent()
            assertEquals(expected, testScheduler.currentTime - start)
            assertEquals(1, attempts)
            assertTrue(stopped)
            assertTrue(policy.activeAttempt == null)
        }
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun `Back and owner changes abort the handoff and cannot cancel a newer lease`() = kotlinx.coroutines.test.runTest {
        for (scenario in listOf("back", "caller cancelled", "admission lost", "same target", "new revision")) {
            val owner = NextEpisodePreloadTaskOwner(this) { testScheduler.currentTime }
            val policy = NextEpisodePreloadPolicy()
            val publication = CompletableDeferred<Unit>()
            var admitted = true
            var replacementReady = false
            fun start(next: NextEpisodePreloadPolicy.Target, replacement: Boolean) {
                val attempt = requireNotNull(policy.evaluate(next, 400_000, 1_000_000, testScheduler.currentTime))
                owner.launch(next, prepare = { delay(200); true }, onComplete = {
                    policy.complete(attempt, it, testScheduler.currentTime)
                    if (replacement) replacementReady = it
                }, attempt = attempt)
            }
            start(target, false)
            runCurrent()
            val switch = async { owner.handoff(policy, target, publication, 20_000) { admitted } }
            runCurrent()
            assertFalse(switch.isCompleted)
            when (scenario) {
                "back" -> owner.cancel()
                "caller cancelled" -> switch.cancel()
                "admission lost" -> { admitted = false; publication.complete(Unit) }
                else -> {
                    policy.invalidate()
                    start(if (scenario == "same target") target else target.copy(generation = 2), true)
                }
            }
            runCurrent()
            assertTrue(scenario, switch.isCompleted)
            if (!switch.isCancelled) assertFalse(scenario, switch.await())
            advanceTimeBy(200)
            runCurrent()
            assertEquals(scenario, scenario == "same target" || scenario == "new revision", replacementReady)
            owner.cancel()
        }
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun `already ready rewarm expired manual and unrelated targets never wait`() = kotlinx.coroutines.test.runTest {
        for (scenario in listOf("finished", "producer stopped", "ready", "rewarm", "expired", "manual", "other episode", "old revision")) {
            var now = 0L
            val owner = NextEpisodePreloadTaskOwner(this) { now }
            val policy = NextEpisodePreloadPolicy()
            var attempt = requireNotNull(policy.evaluate(target, 400_000, 1_000_000, now))
            if (scenario == "rewarm") {
                policy.complete(attempt, true, now)
                now = 300_000
                attempt = requireNotNull(policy.evaluate(target, 910_000, 1_000_000, now,
                    retained = NextEpisodePreloadPolicy.Retained.TRANSPORT))
                assertEquals(NextEpisodePreloadPolicy.AttemptKind.REWARM, attempt.kind)
            }
            val publication = CompletableDeferred<Unit>()
            if (scenario == "ready") publication.complete(Unit)
            owner.launch(target, prepare = {
                if (scenario == "producer stopped") throw CancellationException("Producer stopped")
                if (scenario != "finished") delay(2_000)
                true
            }, onComplete = { policy.complete(attempt, it, now) }, attempt = attempt)
            runCurrent()
            if (scenario == "expired") now = attempt.deadlineMs
            val requested = when (scenario) {
                "other episode" -> target.copy(episodeId = "episode-4")
                "old revision" -> target.copy(generation = 0)
                else -> target
            }
            val start = testScheduler.currentTime
            val accepted = owner.handoff(policy, requested, publication.takeUnless { scenario == "manual" }, 20_000) { true }
            assertEquals(scenario, scenario != "old revision", accepted)
            assertEquals(scenario, start, testScheduler.currentTime)
            owner.cancel()
        }
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun `dispatch queue cannot restart an already elapsed attempt deadline`() = kotlinx.coroutines.test.runTest {
        var now = 100L
        val owner = NextEpisodePreloadTaskOwner(this, nowMs = { now })
        var preparations = 0
        val outcomes = mutableListOf<Boolean>()
        owner.launch(target, prepare = { preparations++; true }, onComplete = { outcomes += it }, timeoutMs = 10)
        now = 111L
        runCurrent()
        assertEquals(0, preparations)
        assertEquals(listOf(false), outcomes)
    }

    @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
    @Test fun `real task deadline completes failure without further playback ticks`() = kotlinx.coroutines.test.runTest {
        val owner = NextEpisodePreloadTaskOwner(this)
        var stopped = false
        val outcomes = mutableListOf<Boolean>()
        owner.launch(target, prepare = {
            try { kotlinx.coroutines.awaitCancellation() } finally { stopped = true }
        }, onComplete = { outcomes += it })
        runCurrent()
        advanceTimeBy(15_000L)
        runCurrent()
        try {
            assertTrue(stopped)
            assertEquals(listOf(false), outcomes)
        } finally { owner.cancel() }
    }

    @Test fun `phone and TV advance enter the acknowledged player handoff not ordinary playback flow`() {
        val root = generateSequence(java.io.File(System.getProperty("user.dir"))) { it.parentFile }
            .first { java.io.File(it, "src/main/kotlin/com/vortx/android/ui/VortXApp.kt").isFile }
        for (relative in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            val source = java.io.File(root, "src/main/kotlin/com/vortx/android/$relative").readText()
            assertTrue(relative, source.contains("episodeHandoffRequest ="))
            org.junit.Assert.assertFalse(relative, source.contains(".playNextEpisode()"))
        }
    }

    @Test
    fun `cancelling mounted playback stops preparation and rejects its late completion`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val owner = NextEpisodePreloadTaskOwner(scope)
        val started = CompletableDeferred<Unit>()
        val cancelled = CompletableDeferred<Unit>()
        var completions = 0

        owner.launch(
            target = target,
            prepare = {
                started.complete(Unit)
                try {
                    CompletableDeferred<Unit>().await()
                    true
                } catch (error: CancellationException) {
                    cancelled.complete(Unit)
                    throw error
                }
            },
            onComplete = { completions++ },
        )
        withTimeout(5_000L) { started.await() }

        owner.cancel()

        withTimeout(5_000L) { cancelled.await() }
        assertEquals(0, completions)
        scope.cancel()
    }

    @Test
    fun `new target cancels old preparation and only current target completes`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val owner = NextEpisodePreloadTaskOwner(scope)
        val firstStarted = CompletableDeferred<Unit>()
        val firstCancelled = CompletableDeferred<Unit>()
        val completed = mutableListOf<String>()

        owner.launch(
            target = target,
            prepare = {
                firstStarted.complete(Unit)
                try {
                    CompletableDeferred<Unit>().await()
                    false
                } catch (error: CancellationException) {
                    firstCancelled.complete(Unit)
                    throw error
                }
            },
            onComplete = { completed += "old" },
        )
        withTimeout(5_000L) { firstStarted.await() }

        owner.launch(
            target = target.copy(episodeId = "episode-3"),
            prepare = { true },
            onComplete = { completed += "new" },
        )

        withTimeout(5_000L) { firstCancelled.await() }
        withTimeout(5_000L) {
            while (completed.isEmpty()) delay(10L)
        }
        assertEquals(listOf("new"), completed)
        assertTrue(completed.none { it == "old" })
        scope.cancel()
    }

    @Test
    fun `late completion from cancellation-ignoring preparation cannot mark successor ready`() = runBlocking {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
        val owner = NextEpisodePreloadTaskOwner(scope)
        val firstStarted = CompletableDeferred<Unit>()
        val releaseFirst = CompletableDeferred<Unit>()
        val firstFinished = CompletableDeferred<Unit>()
        val completed = mutableListOf<String>()

        owner.launch(
            target = target,
            prepare = {
                withContext(NonCancellable) {
                    firstStarted.complete(Unit)
                    releaseFirst.await()
                    true
                }.also { firstFinished.complete(Unit) }
            },
            onComplete = { completed += "old" },
        )
        withTimeout(5_000L) { firstStarted.await() }

        owner.launch(
            target = target.copy(episodeId = "episode-3"),
            prepare = { true },
            onComplete = { completed += "new" },
        )
        releaseFirst.complete(Unit)

        withTimeout(5_000L) { firstFinished.await() }
        withTimeout(5_000L) {
            while (completed.none { it == "new" }) delay(10L)
        }
        assertEquals(listOf("new"), completed)
        scope.cancel()
    }
}
