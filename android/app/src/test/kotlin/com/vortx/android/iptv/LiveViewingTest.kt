package com.vortx.android.iptv

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerState
import org.junit.Assert.*
import org.junit.Test

class LiveViewingTest {
    private val viewer = ContinueWatchingOwner("profile-a", "private-slot", "account.alpha", true, 8)
    private val channel = LiveGuideChannel("station-token", "tv", "Night News", null, "https://test.invalid/hidden").stationKey
    private val other = guideDigest("two")
    private val day = 20_000L
    private val midnight = day * 86_400_000L
    private val playing = PlayerState(positionMs = 20_000L, startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME)

    @Test fun onlyObservedPlaybackAdvancesTheMonotonicClockAndMidnightSplitsExactly() {
        val clock = LiveViewingClock()
        clock.tick(500, midnight - 375, playing, true)
        clock.tick(1_500, midnight + 625, playing.copy(positionMs = 21_005), true)
        assertEquals(mapOf(day - 1 to 375L, day to 625L), clock.drain())
        assertTrue(clock.drain().isEmpty())
        clock.tick(2_500, midnight + 1_635, playing.copy(positionMs = 23_000), true)
        assertEquals(mapOf(day to 1_000L), clock.drain())
    }

    @Test fun noPrerollPauseSeekErrorDroppedOwnershipFrozenClockOrWallClockLeap() {
        for (state in listOf(playing.copy(isPaused = true), playing.copy(isBuffering = true),
            playing.copy(hasError = true), playing.copy(hasEnded = true), playing.copy(seekPending = true),
            playing.copy(seekLoad = 32), playing.copy(seekRevision = 9),
            playing.copy(startupEvidence = PlaybackStartupEvidence.UNAVAILABLE),
            playing.copy(startupEvidence = PlaybackStartupEvidence.AWAITING))) {
            val clock = LiveViewingClock()
            clock.tick(100, midnight, playing, true)
            clock.tick(600, midnight + 500, state.copy(positionMs = 20_500), true)
            clock.tick(1_100, midnight + 1_000, playing.copy(positionMs = 21_000), true)
            assertEquals(state.toString(), 0L, clock.pending)
        }
        for ((elapsed, utc, position) in listOf(Triple(500L, 500L, 20_000L), Triple(500L, 500L, 10_000L),
            Triple(500L, 500L, 90_000L), Triple(500L, -10L, 20_500L), Triple(5_000L, 5_000L, 25_000L), Triple(-25L, 50L, 20_100L),
            Triple(1_000L, 60_000L, 21_000L), Triple(1_000L, -60_000L, 21_000L))) {
            val clock = LiveViewingClock()
            clock.tick(100, midnight, playing, true)
            clock.tick(100 + elapsed, midnight + utc, playing.copy(positionMs = position), true)
            assertTrue(clock.drain().isEmpty())
        }
        val clock = LiveViewingClock()
        clock.tick(100, midnight, playing, true)
        clock.tick(600, midnight + 500, playing.copy(positionMs = 20_500), false)
        clock.tick(1_100, midnight + 1_000, playing.copy(positionMs = 21_000), true)
        assertTrue(clock.drain().isEmpty())
    }

    @Test fun retainedDaysHaveExactBoundsAndOnlyAdmittedChannelsContributeToTotalsAndRanks() {
        val ledger = LiveViewing.fresh().adding(channel, mapOf(day - 30 to 1L, day - 29 to 2L, day - 7 to 4L,
            day - 6 to 8L, day to 16L, day + 1 to 32L))!!.adding(other, mapOf(day to 30L))!!
        fun total(range: ViewingRange) = ledger.summary(day, range, setOf(channel)).totalMs
        assertEquals(16L, total(ViewingRange.TODAY))
        assertEquals(24L, total(ViewingRange.WEEK))
        assertEquals(30L, total(ViewingRange.MONTH))
        assertEquals(31L, total(ViewingRange.ALL))
        assertEquals(0L, ledger.summary(day, ViewingRange.ALL, emptySet()).totalMs)
        val summary = ledger.summary(day, ViewingRange.ALL, setOf(channel, other))
        assertEquals(61L, summary.totalMs)
        assertEquals(listOf(channel to 31L, other to 30L), summary.top)
        assertEquals(listOf(other to 30L, channel to 16L), ledger.summary(day, ViewingRange.TODAY, setOf(channel, other)).top)
    }

    @Test fun stableTiesAreCappedAfterSummingEveryEligibleStationOnce() {
        val channels = (1..20).map { guideDigest(it.toString()) }
        var ledger = LiveViewing.fresh()
        for (id in channels.reversed()) {
            ledger = ledger.adding(id, mapOf(day - 1 to 1_000L))!!.adding(id, mapOf(day to 2_000L))!!
        }
        val summary = ledger.summary(day, ViewingRange.WEEK, channels.toSet())
        assertEquals(60_000L, summary.totalMs)
        assertEquals(channels.sorted().take(8), summary.top.map { it.first })
        assertEquals(summary, LiveViewing.decode(ledger.encode())!!.summary(day, ViewingRange.WEEK, channels.toSet()))
    }

    @Test fun storageIsBoundedAndRejectsRawIdsCorruptionAndImpossibleDayTotals() {
        val before = LiveViewing.fresh().adding(channel, mapOf(day to 86_400_000L))!!
        assertNull(before.adding(other, mapOf(day to 1L)))
        assertNull(before.adding("A station", mapOf(day to 1L)))
        assertNull(before.adding(channel, mapOf(day - 1 to Long.MAX_VALUE)))
        assertNull(before.adding(channel, mapOf(day - 1 to -5L)))
        assertNull(LiveViewing.decode("x".repeat(500_000)))
        assertNull(LiveViewing.decode(before.encode()!!.replace(channel, "Night News")))
        assertNull(LiveViewing.decode(before.encode()!!.replace("86400000", "86400001")))
        assertNull(LiveViewing.decode(before.encode()!! + "\n" + before.encode()!!.substringAfter('\n')))
        var ledger = LiveViewing.fresh()
        repeat(LiveViewing.LIMIT + 1) { index -> ledger = ledger.adding(channel, mapOf(day + index to 23L))!! }
        assertEquals(0L, ledger.summary(day, ViewingRange.TODAY, setOf(channel)).totalMs)
        assertEquals(LiveViewing.LIMIT * 23L, LiveViewing.decode(ledger.encode())!!
            .summary(day + LiveViewing.LIMIT, ViewingRange.ALL, setOf(channel)).totalMs)
    }

    private class Storage : LiveTVStorage {
        val values = mutableMapOf<String, String>()
        var fail = false
        override fun read(key: String) = values[key]
        override fun keys(prefix: String) = values.keys.filterTo(mutableSetOf()) { it.startsWith(prefix) }
        override fun write(key: String, value: String?) {
            if (value == null) values.remove(key) else values[key] = value
        }
        override fun writeStationChanges(changes: Map<String, String?>): Boolean =
            !fail && super.writeStationChanges(changes)
        override fun clear() = values.clear()
    }

    @Test fun optInNeverFollowsAnotherViewerAndLateFlushesCannotUndoEraseOrOptOut() {
        val store = Storage()
        var account = "alpha"
        fun open() = LiveTVPreferences(store, viewer.profileId, owner = { account })
        val live = open()
        val expected = live.state.value
        fun read() = live.readViewing(expected, viewer) { true }!!
        val off = read()
        assertNull(off.token)
        assertFalse(live.resetViewing(expected, viewer, off, true) { false })
        assertTrue(live.resetViewing(expected, viewer, off, true) { true })
        val token = read().token!!
        fun add() = live.appendViewing(expected, viewer, token, channel, mapOf(day to 250L)) { true }
        assertTrue(add())
        assertTrue(add())
        assertEquals(500L, read().summary(day, ViewingRange.TODAY, setOf(channel)).totalMs)
        val reopened = open()
        assertEquals(token, reopened.readViewing(reopened.state.value, viewer) { true }!!.token)
        assertNull(live.readViewing(expected, viewer.copy(profileId = "profile-b")) { true })
        assertNull(live.readViewing(expected, viewer.copy(principal = "account.beta")) { true })
        assertNull(live.readViewing(expected, viewer.copy(usesEngineHistory = false)) { true })
        assertNull(live.readViewing(expected, viewer.copy(accountSlot = "other")) { true }!!.token)
        assertNull(live.readViewing(expected, viewer) { false })
        assertFalse(live.appendViewing(expected, viewer, token, channel, mapOf(day to 300L)) { false })
        for (literal in listOf("Night News", "station-token", "profile-a", "private-slot", "test.invalid", "alpha")) {
            assertFalse(literal, literal in store.values.toString())
        }
        val enabled = read()
        store.fail = true
        assertFalse(live.resetViewing(expected, viewer, enabled, false) { true })
        assertEquals(enabled.token, read().token)
        store.fail = false
        assertTrue(live.resetViewing(expected, viewer, enabled, true) { true })
        assertFalse(add())
        assertFalse(live.resetViewing(expected, viewer, enabled, false) { true })
        assertNotEquals(token, read().token)
        assertEquals(0L, read().summary(day, ViewingRange.ALL, setOf(channel)).totalMs)
        assertTrue(live.resetViewing(expected, viewer, read(), false) { true })
        assertNull(read().token)
        assertFalse(add())
        assertTrue(live.resetViewing(expected, viewer, read(), true) { true })
        assertFalse(add())
        live.bind("different")
        live.bind(viewer.profileId)
        assertNull(live.readViewing(expected, viewer) { true })
        live.retireFixtures(account, viewer.profileId)
        assertNull(live.readViewing(live.state.value, viewer) { true }!!.token)
        val last = live.state.value
        assertTrue(live.resetViewing(last, viewer, live.readViewing(last, viewer) { true }, true) { true })
        account = "beta"
        assertNull(live.readViewing(last, viewer) { true })
        live.refresh()
        assertNull(live.readViewing(live.state.value, viewer.copy(principal = "account.beta")) { true }!!.token)
    }

    @Test fun firstOptInDoesNotEraseAnotherSlotButExplicitErasureCoversTheProfile() {
        val live = LiveTVPreferences(Storage(), viewer.profileId, owner = { "alpha" })
        val expected = live.state.value
        val second = viewer.copy(accountSlot = "other")
        fun read(who: ContinueWatchingOwner) = live.readViewing(expected, who) { true }!!
        assertTrue(live.resetViewing(expected, viewer, read(viewer), true) { true })
        val token = read(viewer).token!!
        assertTrue(live.appendViewing(expected, viewer, token, channel, mapOf(day to 500L)) { true })
        assertTrue(live.resetViewing(expected, second, read(second), true) { true })
        assertEquals(500L, read(viewer).summary(day, ViewingRange.ALL, setOf(channel)).totalMs)
        assertTrue(live.resetViewing(expected, second, read(second), false) { true })
        assertNull(read(viewer).token)
        assertNull(read(second).token)
    }

    @Test fun channelHistoryDisableAndClearRevokeConsentAndDelayedCheckpoints() {
        for (enabled in listOf(true, false)) {
            val store = Storage()
            val live = LiveTVPreferences(store, viewer.profileId, owner = { "alpha" })
            val first = live.state.value
            fun read() = live.readViewing(live.state.value, viewer) { true }!!
            assertTrue(live.resetViewing(first, viewer, read(), true) { true })
            val token = read().token!!
            assertTrue(live.appendViewing(first, viewer, token, channel, mapOf(day to 100L)) { true })
            assertTrue(live.setChannelHistory(first, viewer, enabled) { true })
            assertFalse(store.values.keys.any { it.endsWith(".viewing") })
            assertNull(read().token)
            if (!enabled) {
                assertFalse(live.resetViewing(live.state.value, viewer, read(), true) { true })
                assertTrue(live.setChannelHistory(live.state.value, viewer, true) { true })
            }
            assertFalse(live.resetViewing(first, viewer, read(), true) { true })
            assertFalse(live.appendViewing(first, viewer, token, channel, mapOf(day to 100L)) { true })
            assertNull(read().token)
        }
    }
}
