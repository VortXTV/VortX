package com.vortx.android.diagnostics

import com.vortx.android.player.PlaybackOwnerToken
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import kotlinx.coroutines.CancellationException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ServiceHealthTest {
    private var now = 100L
    private var viewer: HealthViewer? = HealthViewer(PlaybackOwnerToken(), Any())
    private var credentials = 5L
    private val history = ServiceHealthHistory({ viewer }, { credentials }, { now })
    private val person = checkNotNull(viewer)
    private fun start(service: HealthService = HealthService.TRAKT) = checkNotNull(history.begin(service))
    private fun reading(service: HealthService = HealthService.TRAKT) =
        history.rows(checkNotNull(viewer)).getValue(service)

    @Test fun statusRequiresConcreteEvidence() {
        assertEquals(HealthStatus.REACHABLE, healthReply(204))
        assertEquals(HealthStatus.REDIRECT, healthReply(302))
        assertEquals(HealthStatus.AUTH_REQUIRED, healthReply(401))
        assertEquals(HealthStatus.BLOCKED, healthReply(403))
        assertEquals(HealthStatus.REQUEST_FAILED, healthReply(404))
        assertEquals(HealthStatus.TIMED_OUT, healthReply(408))
        assertEquals(HealthStatus.RATE_LIMITED, healthReply(429))
        assertEquals(HealthStatus.QUOTA, healthReply(429, dailyLimit = true))
        assertEquals(HealthStatus.QUOTA, healthReply(200, dailyLimit = true))
        assertEquals(HealthStatus.SERVER_ERROR, healthReply(500))
        assertEquals(HealthStatus.UNAVAILABLE, healthReply(503))
        assertEquals(HealthStatus.TIMED_OUT, healthReply(504))
        assertNull(healthReply(0))
        assertNull(healthReply(600))
        assertEquals(HealthStatus.TIMED_OUT, healthTransportFailure(SocketTimeoutException()))
        assertEquals(HealthStatus.NO_RESPONSE, healthTransportFailure(UnknownHostException("hidden")))
        assertNull(healthTransportFailure(CancellationException()))
        assertNull(healthTransportFailure(IllegalStateException("HTTP 503")))
    }

    @Test fun aLocalAdmissionFailureOrCancellationIsNeverAProviderResult() {
        val local = IllegalStateException("local", SocketTimeoutException())
        assertNull(healthExchangeResult(false, local, null))
        assertNull(healthExchangeResult(true, CancellationException(), HealthStatus.REACHABLE))
        assertEquals(HealthStatus.TIMED_OUT, healthExchangeResult(true, local, null))
        assertEquals(HealthStatus.BLOCKED, healthExchangeResult(true, IllegalStateException(), HealthStatus.BLOCKED))
    }

    @Test fun localCredentialEvidenceDoesNotImplyReachability() {
        assertEquals(HealthStatus.SIGNED_OUT, healthCredential(false, null, 123))
        assertEquals(HealthStatus.ACCESS_EXPIRED, healthCredential(true, 123, 123))
        assertNull(healthCredential(true, 0, 123))
        assertNull(healthCredential(true, 124, 123))
        assertNull(healthCredential(true, null, 123))
        start().finish(HealthStatus.ACCESS_EXPIRED, timed = false)
        assertEquals(HealthStatus.ACCESS_EXPIRED, reading().status)
        assertNull(reading().durationMillis)
        assertEquals(HealthStatus.UNSUPPORTED, reading().ifSupported(false).status)
        assertNull(reading().ifSupported(false).ageMinutes)
    }

    @Test fun measuredObservationsExpireAtFifteenMinutesWithoutMoreTraffic() {
        assertEquals(HealthStatus.UNKNOWN, reading().status)
        val pending = start()
        now += 37
        pending.finish(HealthStatus.REACHABLE)
        assertEquals(37L, reading().durationMillis)
        assertEquals(0, reading().ageMinutes)
        now += 899_999
        assertEquals(14, reading().ageMinutes)
        now++
        assertEquals(HealthStatus.STALE, reading().status)
        assertNull(reading().durationMillis)
        assertNull(reading().ageMinutes)
        assertTrue(history.clear(person))
        assertEquals(HealthStatus.UNKNOWN, reading().status)
    }

    @Test fun clearRejectsEvenPreviouslyUnreportedWorkAndCannotClearASuccessor() {
        val pending = start()
        assertTrue(history.clear(person))
        pending.finish(HealthStatus.REACHABLE)
        assertEquals(HealthStatus.UNKNOWN, reading().status)
        viewer = HealthViewer(PlaybackOwnerToken(), Any())
        start().finish(HealthStatus.TIMED_OUT)
        assertFalse(history.clear(person))
        assertEquals(HealthStatus.TIMED_OUT, reading().status)
        assertTrue(history.rows(person).isEmpty())
    }

    @Test fun staleCredentialAndProfileResultsNeverReappear() {
        val pending = start()
        start(HealthService.SIMKL).finish(HealthStatus.REACHABLE)
        credentials++
        pending.finish(HealthStatus.AUTH_REQUIRED)
        assertEquals(HealthStatus.UNKNOWN, reading().status)
        assertEquals(HealthStatus.UNKNOWN, reading(HealthService.SIMKL).status)
        val old = start()
        viewer = HealthViewer(person.session, Any())
        old.finish(HealthStatus.REACHABLE)
        assertEquals(HealthStatus.UNKNOWN, reading().status)
        val next = start()
        viewer = null
        next.finish(HealthStatus.BLOCKED)
        assertNull(history.begin(HealthService.ADDONS))
        assertTrue(history.rows(person).isEmpty())
        viewer = person
        person.session.retire()
        assertNull(history.begin(HealthService.TRAKT))
        assertTrue(history.rows(person).isEmpty())
    }

    @Test fun laterChunksCannotAcquireASuccessorAfterClearProfileOrCredentialChanges() {
        val original = checkNotNull(history.permit(HealthService.TOR_BOX))
        now += 1_000
        val first = checkNotNull(original.begin())
        now += 20
        first.finish(HealthStatus.REACHABLE)
        assertEquals(20L, reading(HealthService.TOR_BOX).durationMillis)
        val inFlight = checkNotNull(original.begin())
        assertTrue(history.clear(person))
        inFlight.finish(HealthStatus.AUTH_REQUIRED)
        assertNull(original.begin())
        assertEquals(HealthStatus.UNKNOWN, reading(HealthService.TOR_BOX).status)
        val second = checkNotNull(history.permit(HealthService.MDBLIST))
        credentials++
        assertNull(second.begin())
        val third = checkNotNull(history.permit(HealthService.REAL_DEBRID))
        viewer = HealthViewer(PlaybackOwnerToken(), Any())
        assertNull(third.begin())
        assertEquals(HealthStatus.UNKNOWN, reading(HealthService.REAL_DEBRID).status)
    }

    @Test fun aRefreshableTraktGrantIsNeverLabelledSignedOutAtHardExpiry() {
        assertNull(healthCredential(true, 101, 100))
        assertEquals(HealthStatus.ACCESS_EXPIRED, healthCredential(true, 101, 101))
    }

    @Test fun boundedLastObservationAndDelayedCompletion() {
        val earlier = start()
        now++
        repeat(100) { start().finish(HealthStatus.REACHABLE) }
        earlier.finish(HealthStatus.SERVER_ERROR)
        assertEquals(HealthStatus.REACHABLE, reading().status)
        assertEquals(HealthService.entries.size, history.rows(person).size)
        assertEquals(HealthStatus.UNKNOWN, reading(HealthService.TOR_BOX).status)
    }

    @Test fun mixedAddonBatchExposesCountsAndSlowestResponseOnly() {
        start(HealthService.ADDONS).addons(total = 4, responding = 3, slow = 1, longestMillis = 2050L)
        val row = reading(HealthService.ADDONS)
        assertEquals(HealthStatus.PARTIAL, row.status)
        assertEquals(3, row.responding)
        assertEquals(4, row.total)
        assertEquals(1, row.slow)
        assertEquals(2050L, row.durationMillis)
        start(HealthService.ADDONS).addons(1, 1, 1, 2100)
        assertEquals(HealthStatus.SLOW, reading(HealthService.ADDONS).status)
        start(HealthService.ADDONS).addons(2, 0, 0, null)
        assertEquals(HealthStatus.CHECK_FAILED, reading(HealthService.ADDONS).status)
        start(HealthService.ADDONS).addons(0, 0, 0, null)
        assertEquals(HealthStatus.NO_ADDONS, reading(HealthService.ADDONS).status)
        assertNull(reading(HealthService.ADDONS).durationMillis)
    }
}
