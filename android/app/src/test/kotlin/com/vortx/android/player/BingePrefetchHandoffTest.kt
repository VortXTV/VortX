package com.vortx.android.player

import com.vortx.android.config.RemoteConfigDefaults
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The prefetch handoff of the next episode on Android (Apple `BingePrefetchHandoffTests`): the arm gate, the
 * arming and disarming command order, the replace handoff, the cap state machine, the end-of-file dedupe, the
 * frozen arm record and the handoff line's prefetch label. A fake records the libmpv commands in order.
 */
class BingePrefetchHandoffTest {
    private class FakeMpv : MpvPrefetchCommandSink {
        val commands = mutableListOf<String>()
        var nextEntryId = 7L
        var refuseOption: String? = null
        var refuseAppend = false

        override fun setPrefetchOption(name: String, value: String): Boolean {
            commands += "set $name=$value"
            return name != refuseOption
        }

        override fun appendPrefetchEntry(url: String): Long? {
            commands += "append $url"
            return if (refuseAppend) null else nextEntryId
        }

        override fun removePrefetchEntry(id: Long): Boolean {
            commands += "remove $id"
            return true
        }
    }

    private val next = "https://cdn.example.net/show/s01e02.mkv?token=abc"
    private val other = "https://cdn.example.net/show/s01e03.mkv"
    private val mib = 1_048_576L
    private val armSequence = listOf("set prefetch-playlist=yes", "set keep-open=always", "set keep-open-pause=no",
        "append $next")
    private val optionsOff = listOf("set keep-open=no", "set prefetch-playlist=no")

    @Test fun `one remote key, off on Android until a device check, with a 64 MiB cap`() {
        assertEquals("bingePrefetchHandoff", BingePrefetchConfig.REMOTE_CONFIG_KEY)
        assertFalse(RemoteConfigDefaults.FEATURE_BINGE_PREFETCH_HANDOFF)
        assertFalse(BingePrefetchConfig.isEnabled { _, fallback -> fallback })
        assertTrue(BingePrefetchConfig.isEnabled { key, fallback -> if (key == "bingePrefetchHandoff") true else fallback })
        assertEquals(64 * mib, BingePrefetchConfig.CAP_BYTES)
        assertEquals(1_500L, BingePrefetchConfig.USED_OPEN_CEILING_MS)
    }

    @Test fun `the arm window is the last 150 s of a file with a duration`() {
        assertTrue(BingePrefetchConfig.inArmWindow(positionMs = 1_350_000L, durationMs = 1_500_000L))
        assertFalse(BingePrefetchConfig.inArmWindow(positionMs = 1_349_999L, durationMs = 1_500_000L))
        assertTrue(BingePrefetchConfig.inArmWindow(positionMs = 1_500_000L, durationMs = 1_500_000L))
        assertFalse(BingePrefetchConfig.inArmWindow(positionMs = 10_000L, durationMs = 0L))
        assertFalse(BingePrefetchConfig.inArmWindow(positionMs = -1L, durationMs = 100_000L))
    }

    private val eligible = BingePrefetchArmCandidate(enabled = true, engineSupports = true, live = false,
        inArmWindow = true, autoplayAdvances = true, stillWatchingDue = false, advanceInFlight = false,
        transportSettled = true, url = next)

    @Test fun `the arm gate holds every branch that would not advance into this exact value`() {
        assertNull(BingePrefetchArmGate.hold(eligible))
        assertEquals(BingePrefetchHold.SWITCH_OFF, BingePrefetchArmGate.hold(eligible.copy(enabled = false)))
        assertEquals(BingePrefetchHold.ENGINE, BingePrefetchArmGate.hold(eligible.copy(engineSupports = false)))
        assertEquals(BingePrefetchHold.LIVE, BingePrefetchArmGate.hold(eligible.copy(live = true)))
        assertEquals(BingePrefetchHold.WINDOW, BingePrefetchArmGate.hold(eligible.copy(inArmWindow = false)))
        assertEquals(BingePrefetchHold.NO_ADVANCE, BingePrefetchArmGate.hold(eligible.copy(autoplayAdvances = false)))
        assertEquals(BingePrefetchHold.STILL_WATCHING, BingePrefetchArmGate.hold(eligible.copy(stillWatchingDue = true)))
        assertEquals(BingePrefetchHold.ADVANCING, BingePrefetchArmGate.hold(eligible.copy(advanceInFlight = true)))
        assertEquals(BingePrefetchHold.UNSETTLED, BingePrefetchArmGate.hold(eligible.copy(transportSettled = false)))
        assertEquals(BingePrefetchHold.NO_VALUE, BingePrefetchArmGate.hold(eligible.copy(url = null)))
        assertEquals(BingePrefetchHold.SCHEME, BingePrefetchArmGate.hold(eligible.copy(url = "ftp://cdn.example.net/a.mkv")))
        assertEquals(BingePrefetchHold.LOOPBACK, BingePrefetchArmGate.hold(eligible.copy(url = "http://127.0.0.1:11470/abc/0")))
        assertEquals(BingePrefetchHold.LOOPBACK, BingePrefetchArmGate.hold(eligible.copy(url = "http://localhost:8080/a.mkv")))
        assertEquals(BingePrefetchHold.LOOPBACK, BingePrefetchArmGate.hold(eligible.copy(url = "http://[::1]:8080/a.mkv")))
        assertEquals(BingePrefetchHold.LOOPBACK, BingePrefetchArmGate.hold(eligible.copy(url = "http://media.localhost/a.mkv")))
        assertNull(BingePrefetchArmGate.hold(eligible.copy(url = "https://example.net:443/a.mkv?x=1")))
    }

    @Test fun `the still-watching count mirrors the end-of-episode branch, this advance counted first`() {
        assertTrue(BingePrefetchArmGate.stillWatchingDue(promptEnabled = true, consecutiveAutoAdvances = 3, after = 4))
        assertFalse(BingePrefetchArmGate.stillWatchingDue(promptEnabled = true, consecutiveAutoAdvances = 2, after = 4))
        assertFalse(BingePrefetchArmGate.stillWatchingDue(promptEnabled = false, consecutiveAutoAdvances = 9, after = 4))
        assertTrue(BingePrefetchArmGate.stillWatchingDue(promptEnabled = true, consecutiveAutoAdvances = 0, after = 0))
    }

    @Test fun `arming sets the options in order, then appends, once per file, with a frozen URL`() {
        val fake = FakeMpv()
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        assertTrue(machine.canArm(1))
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Armed(7L), machine.arm(1, next, requestIdentityMatches = true, sink = fake))
        assertFalse(machine.canArm(1) || machine.canArm(2))
        assertEquals(armSequence, fake.commands)
        assertEquals(MpvPrefetchHandoff.Armed(1, next, 7L), machine.armed)
        assertTrue(machine.keepsOpen(1))
        assertFalse(machine.keepsOpen(2))
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Refused("armed"), machine.arm(1, other, true, fake))
        assertEquals(armSequence, fake.commands)
        assertEquals(next, machine.armed?.url)
    }

    @Test fun `different request headers refuse without spending the file's arm`() {
        val fake = FakeMpv()
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Refused("headers"), machine.arm(1, next, false, fake))
        assertTrue(fake.commands.isEmpty())
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Armed(7L), machine.arm(1, next, true, fake))
    }

    @Test fun `a refused append rolls the options back and spends the arm`() {
        val fake = FakeMpv().apply { refuseAppend = true }
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Refused("append"), machine.arm(1, next, true, fake))
        assertEquals(armSequence + optionsOff, fake.commands)
        assertNull(machine.armed)
        fake.refuseAppend = false
        fake.commands.clear()
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Refused("once"), machine.arm(1, next, true, fake))
        assertTrue(fake.commands.isEmpty())
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Armed(7L), machine.arm(2, next, true, fake))
    }

    @Test fun `a refused option never appends and rolls back`() {
        val fake = FakeMpv().apply { refuseOption = "keep-open" }
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Refused("option"), machine.arm(1, next, true, fake))
        assertFalse(fake.commands.any { it.startsWith("append") })
        assertEquals(optionsOff, fake.commands.takeLast(2))
    }

    @Test fun `the same-URL replace comes first, then keep-open and the playlist prefetch go off`() {
        val fake = FakeMpv()
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        machine.arm(1, next, true, fake)
        assertEquals(MpvPrefetchHandoff.CapChange.LOWER, machine.observeCache(1, demuxerEof = true))
        fake.commands.clear()
        assertEquals(MpvPrefetchReplaceOutcome.Matched(prefetchStarted = true), machine.completeReplace(next, fake))
        assertEquals(optionsOff, fake.commands)
        assertTrue(machine.armed == null && !machine.capLowered)
        assertEquals(256 * mib, machine.clamp(256 * mib))
    }

    @Test fun `a replace before the cache end matches without a started prefetch, another URL mismatches`() {
        val fake = FakeMpv()
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        machine.arm(1, next, true, fake)
        assertEquals(MpvPrefetchReplaceOutcome.Matched(prefetchStarted = false), machine.completeReplace(next, fake))
        val second = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        second.arm(1, next, true, fake)
        fake.commands.clear()
        assertEquals(MpvPrefetchReplaceOutcome.Mismatched, second.completeReplace(other, fake))
        assertEquals(optionsOff, fake.commands)
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Armed(7L), second.arm(2, next, true, fake))
        val unarmed = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        fake.commands.clear()
        assertEquals(MpvPrefetchReplaceOutcome.NotArmed, unarmed.completeReplace(next, fake))
        assertTrue(fake.commands.isEmpty())
    }

    @Test fun `a non-advance disarm removes the entry FIRST, then turns the options off`() {
        val fake = FakeMpv()
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        machine.arm(1, next, true, fake)
        fake.commands.clear()
        assertFalse(machine.disarm(2, fake))
        assertTrue(fake.commands.isEmpty())
        assertTrue(machine.disarm(1, fake))
        assertEquals(listOf("remove 7") + optionsOff, fake.commands)
        assertNull(machine.armed)
        assertFalse(machine.disarm(null, fake))
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Refused("once"), machine.arm(1, next, true, fake))
    }

    @Test fun `a disarm after the prefetch started keeps the clamp until the next replace`() {
        val fake = FakeMpv()
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        machine.arm(1, next, true, fake)
        machine.observeCache(1, demuxerEof = true)
        machine.disarm(1, fake)
        assertTrue(machine.capLowered)
        assertEquals(64 * mib, machine.clamp(256 * mib))
        fake.commands.clear()
        assertEquals(MpvPrefetchReplaceOutcome.Matched(prefetchStarted = true), machine.completeReplace(next, fake))
        assertTrue(fake.commands.isEmpty())
        assertFalse(machine.capLowered)
    }

    @Test fun `the cap lowers once at the cache end and a seek out of cache restores it`() {
        val fake = FakeMpv()
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        assertNull(machine.observeCache(1, demuxerEof = true))
        machine.arm(1, next, true, fake)
        assertNull(machine.observeCache(1, demuxerEof = false))
        assertNull(machine.observeCache(2, demuxerEof = true))
        assertEquals(256 * mib, machine.clamp(256 * mib))
        assertEquals(MpvPrefetchHandoff.CapChange.LOWER, machine.observeCache(1, demuxerEof = true))
        assertNull(machine.observeCache(1, demuxerEof = true))
        assertEquals(64 * mib, machine.clamp(256 * mib))
        assertEquals(48 * mib, machine.clamp(48 * mib))
        assertEquals(MpvPrefetchHandoff.CapChange.RESTORE, machine.observeSeekOutOfCache())
        assertEquals(256 * mib, machine.clamp(256 * mib))
        assertNull(machine.observeSeekOutOfCache())
        assertEquals(MpvPrefetchHandoff.CapChange.LOWER, machine.observeCache(1, demuxerEof = true))
        assertEquals(next, machine.prefetchedUrl)
        machine.reset()
        assertTrue(machine.armed == null && !machine.capLowered && machine.prefetchedUrl == null)
    }

    @Test fun `mpv starting the appended entry by itself ends the arm`() {
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        machine.arm(1, next, true, FakeMpv())
        assertNull(machine.unexpectedAdvance(3L))
        assertEquals(7L, machine.unexpectedAdvance(7L))
        assertNull(machine.armed)
    }

    @Test fun `one end of file per load, synthesized only for the kept-open file`() {
        val dedupe = MpvEofDedupe<Int>()
        assertTrue(dedupe.claim(1))
        assertFalse(dedupe.claim(1))
        assertTrue(dedupe.claim(2))
        assertFalse(dedupe.claim(2))
        assertTrue(MpvEofDedupe.synthesizes(eofReached = true, keptOpenOwner = 1, owner = 1))
        assertFalse(MpvEofDedupe.synthesizes(eofReached = false, keptOpenOwner = 1, owner = 1))
        assertFalse(MpvEofDedupe.synthesizes(eofReached = true, keptOpenOwner = null, owner = 1))
        assertFalse(MpvEofDedupe.synthesizes(eofReached = true, keptOpenOwner = 2, owner = 1))
    }

    @Test fun `the demuxer cache state answers its end and its seekable start`() {
        val state = "{\"bof-cached\":false,\"eof\":true,\"seekable-start\":1325.5,\"debug-byte-level-seeks\":3}"
        assertTrue(MpvDemuxerCacheState.atEof(state))
        assertEquals(1325.5, MpvDemuxerCacheState.seekableStart(state) ?: -1.0, 0.0)
        assertFalse(MpvDemuxerCacheState.atEof("{\"eof\":false}"))
        assertFalse(MpvDemuxerCacheState.atEof(null))
        assertNull(MpvDemuxerCacheState.seekableStart("{\"eof\":false}"))
    }

    @Test fun `the prefetch label claims used only for a started prefetch that opened fast`() {
        val ceiling = BingePrefetchConfig.USED_OPEN_CEILING_MS
        assertEquals(BingeHandoffPrefetch.NOT_ARMED, BingePrefetchLabel.label(MpvPrefetchReplaceOutcome.NotArmed, 10L))
        assertEquals(BingeHandoffPrefetch.MISSED, BingePrefetchLabel.label(MpvPrefetchReplaceOutcome.Mismatched, 10L))
        assertEquals(BingeHandoffPrefetch.MISSED, BingePrefetchLabel.label(MpvPrefetchReplaceOutcome.Matched(false), 10L))
        assertEquals(BingeHandoffPrefetch.USED, BingePrefetchLabel.label(MpvPrefetchReplaceOutcome.Matched(true), ceiling))
        assertEquals(BingeHandoffPrefetch.MISSED, BingePrefetchLabel.label(MpvPrefetchReplaceOutcome.Matched(true), ceiling + 1))
        assertEquals(BingeHandoffPrefetch.MISSED, BingePrefetchLabel.label(MpvPrefetchReplaceOutcome.Matched(true), null))
    }

    @Test fun `the frozen arm record opens the armed URL for the armed episode and link only`() {
        val addon = "https://addon.example.net/resolve/abc"
        val final = "https://cdn.example.net/final.mkv?sig=1"
        val record = BingePrefetchArmRecord(episodeId = "tt1:1:2", sourceUrl = addon, armedUrl = final)
        assertEquals(final, record.target("tt1:1:2", addon) { "https://cdn.example.net/refreshed.mkv" })
        assertEquals("open", record.target("tt1:1:3", addon) { "open" })
        assertEquals("open", record.target("tt1:1:2", final) { "open" })
        val addonOnly = BingePrefetchArmRecord(episodeId = "tt1:1:2", sourceUrl = addon, armedUrl = addon)
        assertEquals(addon, addonOnly.target("tt1:1:2", addon) { final })
        assertTrue(record.opensFinal && !addonOnly.opensFinal)
    }

    @Test fun `the handoff line carries the prefetch label of its own load and a new end resets it`() {
        val lines = mutableListOf<String>()
        var clock = 1_000L
        val recorder = BingeHandoffRecorder<Int>(nowMs = { clock }, label = { "t$it" }, emit = { lines += it })
        recorder.armAtEof()
        clock = 1_100L
        recorder.mark(BingeHandoffMark.LOADFILE, 5)
        recorder.bind(5, BingeHandoffTransport.FINAL)
        recorder.notePrefetch(BingeHandoffPrefetch.USED, 5)
        recorder.notePrefetch(BingeHandoffPrefetch.MISSED, 6)
        clock = 1_200L
        recorder.mark(BingeHandoffMark.FRAME, 5)
        recorder.mark(BingeHandoffMark.AUDIO, 5)
        assertEquals(1, lines.size)
        assertTrue(lines[0], lines[0].contains("prefetch=used transport=final"))
        recorder.armAtEof()
        recorder.bind(8)
        recorder.mark(BingeHandoffMark.FRAME, 8)
        recorder.mark(BingeHandoffMark.AUDIO, 8)
        assertEquals(2, lines.size)
        assertTrue(lines[1], lines[1].contains("prefetch=not-armed"))
    }

    @Test fun `the ledger times the open from loadfile for the prefetch label`() {
        var now = 100L
        val ledger = PlayerLoadTimingLedger { now }
        assertNull(ledger.sinceIssueMs())
        ledger.begin(1L, "https://addon.example/e2", 0L)
        now = 350L
        assertEquals(250L, ledger.sinceIssueMs())
        ledger.clear()
        assertNull(ledger.sinceIssueMs())
    }

    @Test fun `a verdict noted before the bind is kept for the staged load`() {
        val lines = mutableListOf<String>()
        val recorder = BingeHandoffRecorder<Int>(nowMs = { 1_000L }, label = { "t$it" }, emit = { lines += it })
        recorder.armAtEof()
        recorder.mark(BingeHandoffMark.LOADFILE, 5)
        recorder.notePrefetch(BingeHandoffPrefetch.USED, 5)
        recorder.bind(5)
        recorder.mark(BingeHandoffMark.FRAME, 5)
        recorder.mark(BingeHandoffMark.AUDIO, 5)
        assertTrue(lines.single(), lines.single().contains("prefetch=used"))
    }
}
