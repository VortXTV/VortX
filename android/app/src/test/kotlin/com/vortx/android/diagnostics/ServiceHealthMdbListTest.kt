package com.vortx.android.diagnostics

import com.vortx.android.imports.MdbListHttpResponse
import com.vortx.android.imports.MdbListRefreshHealth
import com.vortx.android.imports.MdbListResult
import com.vortx.android.imports.MdbListTransport
import com.vortx.android.imports.MdbListUserLists
import com.vortx.android.player.PlaybackOwnerToken
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ServiceHealthMdbListTest {
    private val viewer = HealthViewer(PlaybackOwnerToken(), Any())
    private var now = 1L
    private val history = ServiceHealthHistory({ viewer }, { 0L }, { now })
    private fun refresh() = MdbListRefreshHealth(history.permit(HealthService.MDBLIST))
    private fun status() = history.rows(viewer).getValue(HealthService.MDBLIST).status

    @Test fun clearDuringListsRejectsEveryLaterRowInThatRefreshWithoutAlteringRequests() = runBlocking {
        var calls = 0
        val transport = MdbListTransport {
            calls++
            if (calls == 1) {
                assertTrue(history.clear(viewer))
                MdbListHttpResponse(200, emptyMap(), "[]")
            } else MdbListHttpResponse(403, emptyMap(), "")
        }
        withContext(refresh()) {
            assertTrue(MdbListUserLists.fetchMyLists("fixture", transport) is MdbListResult.Success)
            assertTrue(MdbListUserLists.fetchItems(7, "fixture", 2, transport) is MdbListResult.Failure)
        }
        assertEquals(2, calls)
        assertEquals(HealthStatus.UNKNOWN, status())
        withContext(refresh()) { MdbListUserLists.fetchMyLists("fixture", transport) }
        assertEquals(HealthStatus.BLOCKED, status())
    }

    @Test fun confirmsTheDailyLimitOnlyFromTheExistingClassifierOrAnExplicitZero() = runBlocking {
        val replies = listOf(
            MdbListHttpResponse(429, emptyMap(), """{"error":"Too many requests"}""") to HealthStatus.RATE_LIMITED,
            MdbListHttpResponse(429, emptyMap(), """{"error":"Daily request limit exceeded"}""") to HealthStatus.QUOTA,
            MdbListHttpResponse(200, mapOf("X-RateLimit-Remaining" to "0"), "[]") to HealthStatus.QUOTA,
            MdbListHttpResponse(200, emptyMap(), "[]") to HealthStatus.REACHABLE,
        )
        for ((response, expected) in replies) {
            withContext(refresh()) {
                MdbListUserLists.fetchMyLists("fixture") { now += 33; response }
            }
            assertEquals(expected, status())
            assertEquals(33L, history.rows(viewer).getValue(HealthService.MDBLIST).durationMillis)
        }
    }
}
