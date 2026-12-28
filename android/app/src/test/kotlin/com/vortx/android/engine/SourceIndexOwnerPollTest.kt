package com.vortx.android.engine

import com.vortx.android.singularity.SourceIndexLifecycle
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlinx.coroutines.*
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class SourceIndexOwnerPollTest {
    private fun session(reads: AtomicInteger, accountCurrent: () -> Boolean = { true }): VortxNativeSession {
        val backend = NativeSearchBatchTest.Runtime()
        val counting = object : VortxRuntimeBindings by backend {
            override fun state(handle: Long): String? {
                reads.incrementAndGet()
                return backend.state(handle)
            }
        }
        val transport = object : VortxResourceTransport {
            override fun makeCancellation(): VortxResourceCancellation = error("No network request")
            override fun load(requestJson: String, cancellation: VortxResourceCancellation): String = error("No network request")
        }
        return VortxNativeSession.open(VortxAccountScope("poll-fixture", "owner"), "Owner", counting,
            NativeSearchBatchTest.Store(), transport, true, isAccountCurrent = accountCurrent)
    }

    @Test fun repeatedSourceOwnerChecksKeepMountAndAccountGatesWithoutRebuildingTheLibrary() {
        val reads = AtomicInteger()
        session(reads).use { session ->
            val owner = session.read().owner
            reads.set(0)
            var polls = 0
            var account = true
            val permit = checkNotNull(SourceIndexLifecycle.issue({
                session.sourceIndexAllowed(owner) {
                    assertTrue(Thread.holdsLock(session))
                    polls++
                    account
                }
            }, { error("No token lookup") }))
            try {
                repeat(12) { assertTrue(permit.isCurrent()) }
                assertEquals(13, polls)
                assertEquals(0, reads.get())
                account = false
                assertFalse(permit.isCurrent())
                account = true
                assertFalse(permit.isCurrent())
                assertEquals(14, polls)
            } finally { permit.close() }
        }
    }

    @Test fun anOwnerTransitionInsideThePredicateOrBeforeAnotherPollFailsClosed() {
        val session = session(AtomicInteger())
        session.use {
            val owner = session.read().owner
            fun accepted(action: () -> Boolean) = runCatching { session.sourceIndexAllowed(owner, action) }.getOrDefault(false)
            assertFalse(accepted {
                for (target in listOf("guest", "owner"))
                    session.dispatch(listOf(JSONObject().put("type", "switch_profile").put("id", target)))
                true
            })
            var called = false
            assertFalse(accepted { called = true; true })
            assertFalse(called)
            val current = session.read().owner
            assertTrue(session.sourceIndexAllowed(current) { true })
            session.close()
            assertFalse(runCatching { session.sourceIndexAllowed(current) { called = true; true } }.getOrDefault(false))
            assertFalse(called)
        }
    }

    @Test fun accountRevocationInsideAdmissionRejectsTheIssuedLeaseWithoutAnotherLibraryRead() {
        val reads = AtomicInteger()
        val account = AtomicBoolean(true)
        session(reads, account::get).use { session ->
            val owner = session.read().owner
            reads.set(0)
            val permit = SourceIndexLifecycle.issue({
                session.sourceIndexAllowed(owner) {
                    account.set(false)
                    true
                }
            }, { error("No token lookup") })
            assertNull(permit)
            assertEquals(0, reads.get())
        }
    }

    @Test fun revokingAnInFlightAuthorizationDoesNotWaitForTheAdmissionOrPublishAStaleYes() = runBlocking {
        session(AtomicInteger()).use { session ->
            val owner = session.read().owner
            val inside = CountDownLatch(1)
            val release = CountDownLatch(1)
            val blocking = AtomicBoolean(false)
            val permit = checkNotNull(SourceIndexLifecycle.issue({
                session.sourceIndexAllowed(owner) {
                    if (blocking.get()) {
                        inside.countDown()
                        check(release.await(4, TimeUnit.SECONDS))
                    }
                    true
                }
            }, { error("No token lookup") }))
            val revoked = CountDownLatch(1)
            val callback = permit.onRevoked { revoked.countDown() }
            try {
                blocking.set(true)
                val poll = async(Dispatchers.Default) { permit.isCurrent() }
                assertTrue(inside.await(2, TimeUnit.SECONDS))
                withTimeout(2_000) { async(Dispatchers.IO) { SourceIndexLifecycle.invalidateDeferred() }.await() }
                assertTrue(revoked.await(2, TimeUnit.SECONDS))
                assertTrue(permit.isRetired())
                release.countDown()
                assertFalse(poll.await())
            } finally {
                release.countDown()
                callback.close()
                permit.close()
            }
        }
    }
}
