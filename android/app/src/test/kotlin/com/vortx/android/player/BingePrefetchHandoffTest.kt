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

    @Test fun `Android's own remote key, off until a device check, with a 64 MiB cap`() {
        assertEquals("bingePrefetchHandoffAndroid", BingePrefetchConfig.REMOTE_CONFIG_KEY)
        assertFalse(RemoteConfigDefaults.FEATURE_BINGE_PREFETCH_HANDOFF)
        assertFalse(BingePrefetchConfig.isEnabled { _, fallback -> fallback })
        assertTrue(BingePrefetchConfig.isEnabled { key, fallback -> if (key == "bingePrefetchHandoffAndroid") true else fallback })
        // Apple's key turns Apple TV on remotely. Its controller keeps mpv's own end seek out of a kept-open file's
        // position; libmpv here does not yet, so that remote true must never turn Android on.
        assertFalse("the Apple remote switch never turns on Android",
            BingePrefetchConfig.isEnabled { key, fallback -> if (key == "bingePrefetchHandoff") true else fallback })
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
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Armed(7L), machine.arm(1, next, requestIdentityMatches = true, diskCacheArmed = false, sink = fake))
        assertFalse(machine.canArm(1) || machine.canArm(2))
        assertEquals(armSequence, fake.commands)
        assertEquals(MpvPrefetchHandoff.Armed(1, next, 7L), machine.armed)
        assertTrue(machine.keepsOpen(1))
        assertFalse(machine.keepsOpen(2))
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Refused("armed"), machine.arm(1, other, true, diskCacheArmed = false, sink = fake))
        assertEquals(armSequence, fake.commands)
        assertEquals(next, machine.armed?.url)
    }

    @Test fun `different request headers refuse without spending the file's arm`() {
        val fake = FakeMpv()
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Refused("headers"), machine.arm(1, next, false, diskCacheArmed = false, sink = fake))
        assertTrue(fake.commands.isEmpty())
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Armed(7L), machine.arm(1, next, true, diskCacheArmed = false, sink = fake))
    }

    @Test fun `a refused append rolls the options back and spends the arm`() {
        val fake = FakeMpv().apply { refuseAppend = true }
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Refused("append"), machine.arm(1, next, true, diskCacheArmed = false, sink = fake))
        assertEquals(armSequence + optionsOff, fake.commands)
        assertNull(machine.armed)
        fake.refuseAppend = false
        fake.commands.clear()
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Refused("once"), machine.arm(1, next, true, diskCacheArmed = false, sink = fake))
        assertTrue(fake.commands.isEmpty())
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Armed(7L), machine.arm(2, next, true, diskCacheArmed = false, sink = fake))
    }

    @Test fun `a refused option never appends and rolls back`() {
        val fake = FakeMpv().apply { refuseOption = "keep-open" }
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Refused("option"), machine.arm(1, next, true, diskCacheArmed = false, sink = fake))
        assertFalse(fake.commands.any { it.startsWith("append") })
        assertEquals(optionsOff, fake.commands.takeLast(2))
    }

    @Test fun `the same-URL replace comes first, then keep-open and the playlist prefetch go off`() {
        val fake = FakeMpv()
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        machine.arm(1, next, true, diskCacheArmed = false, sink = fake)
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
        machine.arm(1, next, true, diskCacheArmed = false, sink = fake)
        assertEquals(MpvPrefetchReplaceOutcome.Matched(prefetchStarted = false), machine.completeReplace(next, fake))
        val second = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        second.arm(1, next, true, diskCacheArmed = false, sink = fake)
        fake.commands.clear()
        assertEquals(MpvPrefetchReplaceOutcome.Mismatched, second.completeReplace(other, fake))
        assertEquals(optionsOff, fake.commands)
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Armed(7L), second.arm(2, next, true, diskCacheArmed = false, sink = fake))
        val unarmed = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        fake.commands.clear()
        assertEquals(MpvPrefetchReplaceOutcome.NotArmed, unarmed.completeReplace(next, fake))
        assertTrue(fake.commands.isEmpty())
    }

    @Test fun `a non-advance disarm removes the entry FIRST, then turns the options off`() {
        val fake = FakeMpv()
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        machine.arm(1, next, true, diskCacheArmed = false, sink = fake)
        fake.commands.clear()
        assertFalse(machine.disarm(2, fake))
        assertTrue(fake.commands.isEmpty())
        assertTrue(machine.disarm(1, fake))
        assertEquals(listOf("remove 7") + optionsOff, fake.commands)
        assertNull(machine.armed)
        assertFalse(machine.disarm(null, fake))
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Refused("once"), machine.arm(1, next, true, diskCacheArmed = false, sink = fake))
    }

    @Test fun `a core running the disk cache refuses to arm and spends the arm`() {
        val fake = FakeMpv()
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        assertEquals(MpvPrefetchHandoff.ArmOutcome.Refused("disk-cache"),
            machine.arm(1, next, requestIdentityMatches = true, diskCacheArmed = true, sink = fake))
        assertTrue("with cache-on-disk the byte cap counts only metadata, so nothing is sent", fake.commands.isEmpty())
        assertNull(machine.armed)
        assertFalse(machine.canArm(1))
        assertTrue(BingePrefetchConfig.diskCacheArmed(listOf("cache-on-disk" to "yes", "cache-dir" to "/data/c")))
        assertFalse(BingePrefetchConfig.diskCacheArmed(emptyList()))
        assertFalse(BingePrefetchConfig.diskCacheArmed(listOf("cache-on-disk" to "no")))
    }

    @Test fun `a disarm after the prefetch started keeps it bounded until the next replace`() {
        val fake = FakeMpv()
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        machine.arm(1, next, true, diskCacheArmed = false, sink = fake)
        machine.observeCache(1, demuxerEof = true)
        machine.disarm(1, fake)
        assertTrue(machine.capLowered)
        assertEquals(64 * mib, machine.clamp(256 * mib))
        fake.commands.clear()
        assertEquals(MpvPrefetchReplaceOutcome.Matched(prefetchStarted = true), machine.completeReplace(next, fake))
        assertTrue(fake.commands.isEmpty())
        assertFalse(machine.capLowered)
        assertEquals(256 * mib, machine.clamp(256 * mib))
    }

    @Test fun `a seek out of cache after the prefetch started shares the cap, never the full cap for both`() {
        val fake = FakeMpv()
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        machine.arm(1, next, true, diskCacheArmed = false, sink = fake)
        assertNull("no started prefetch, nothing to share", machine.observeSeek(1_300.0, cachedStart = 1_325.5))
        assertEquals(256 * mib, machine.clamp(256 * mib))
        assertEquals(MpvPrefetchHandoff.CapChange.LOWER, machine.observeCache(1, demuxerEof = true))
        assertEquals(MpvPrefetchHandoff.CapChange.SHARE, machine.observeSeek(1_300.0, cachedStart = 1_325.5))
        assertFalse(machine.capLowered)
        assertEquals("each demuxer gets half the request", 128 * mib, machine.clamp(256 * mib))
        assertEquals(192 * mib, machine.clamp(384 * mib))
        assertEquals("never under the prefetch cap", 64 * mib, machine.clamp(96 * mib))
        assertEquals(48 * mib, machine.clamp(48 * mib))
        for (baseline in listOf(48 * mib, 96 * mib, 256 * mib, 384 * mib, 1_024 * mib)) {
            assertTrue("$baseline", machine.clamp(baseline) <= maxOf(baseline / 2, 64 * mib))
            assertTrue("$baseline", 2 * machine.clamp(baseline) <= maxOf(baseline, 2 * 64 * mib))
        }
        assertNull(machine.observeSeek(10.0, cachedStart = null))
        machine.disarm(1, fake)
        assertEquals("a disarm while shared keeps the share", 128 * mib, machine.clamp(256 * mib))
        assertEquals(MpvPrefetchReplaceOutcome.Matched(prefetchStarted = true), machine.completeReplace(next, fake))
        assertEquals(256 * mib, machine.clamp(256 * mib))
    }

    @Test fun `the cap lowers once at the cache end and only a seek before the cache shares it`() {
        val fake = FakeMpv()
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        assertNull(machine.observeCache(1, demuxerEof = true))
        machine.arm(1, next, true, diskCacheArmed = false, sink = fake)
        assertNull(machine.observeCache(1, demuxerEof = false))
        assertNull(machine.observeCache(2, demuxerEof = true))
        assertEquals(256 * mib, machine.clamp(256 * mib))
        assertEquals(MpvPrefetchHandoff.CapChange.LOWER, machine.observeCache(1, demuxerEof = true))
        assertNull(machine.observeCache(1, demuxerEof = true))
        assertEquals(64 * mib, machine.clamp(256 * mib))
        assertEquals(48 * mib, machine.clamp(48 * mib))
        assertNull("a forward seek inside the cache reads nothing again", machine.observeSeek(1_400.0, cachedStart = 1_325.5))
        assertNull("the cache's own start is inside it", machine.observeSeek(1_325.5, cachedStart = 1_325.5))
        assertNull(machine.observeSeek(Double.NaN, cachedStart = 1_325.5))
        assertNull(machine.observeSeek(Double.NEGATIVE_INFINITY, cachedStart = 1_325.5))
        assertTrue(machine.capLowered)
        assertEquals(MpvPrefetchHandoff.CapChange.SHARE, machine.observeSeek(1_300.0, cachedStart = 1_325.5))
        assertNull(machine.observeSeek(10.0, cachedStart = 1_325.5))
        assertEquals(MpvPrefetchHandoff.CapChange.LOWER, machine.observeCache(1, demuxerEof = true))
        assertEquals(64 * mib, machine.clamp(256 * mib))
        assertEquals(next, machine.prefetchedUrl)
        machine.reset()
        assertTrue(machine.armed == null && !machine.capLowered && machine.prefetchedUrl == null)
        assertEquals(256 * mib, machine.clamp(256 * mib))
        assertTrue("a destroyed core forgets the spent arm", machine.canArm(1))
    }

    @Test fun `with no cached range reported every seek leaves the cache`() {
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        machine.arm(1, next, true, diskCacheArmed = false, sink = FakeMpv())
        machine.observeCache(1, demuxerEof = true)
        assertEquals(MpvPrefetchHandoff.CapChange.SHARE, machine.observeSeek(0.0, cachedStart = null))
    }

    @Test fun `mpv starting the appended entry by itself ends the arm`() {
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        machine.arm(1, next, true, diskCacheArmed = false, sink = FakeMpv())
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
        val kept = MpvEofDedupe<Int>()
        assertFalse("eof-reached cleared (a seek back from the end) is no end",
            kept.keptOpenEnd(eofReached = false, keptOpenOwner = 1, owner = 1))
        assertFalse(kept.keptOpenEnd(eofReached = true, keptOpenOwner = null, owner = 1))
        assertFalse(kept.keptOpenEnd(eofReached = true, keptOpenOwner = 2, owner = 1))
        assertNull("nothing ignored claims the load", kept.claimed)
        assertTrue(kept.keptOpenEnd(eofReached = true, keptOpenOwner = 1, owner = 1))
        assertFalse("a second eof-reached of the same load is not a second end",
            kept.keptOpenEnd(eofReached = true, keptOpenOwner = 1, owner = 1))
        assertTrue(kept.keptOpenEnd(eofReached = true, keptOpenOwner = 3, owner = 3))
    }

    @Test fun `a real end of file after the synthesized one is swallowed, nothing else is`() {
        val dedupe = MpvEofDedupe<Int>()
        assertFalse(dedupe.swallowsTerminal(isEof = true, owner = 1))
        assertTrue(dedupe.keptOpenEnd(eofReached = true, keptOpenOwner = 1, owner = 1))
        assertTrue(dedupe.swallowsTerminal(isEof = true, owner = 1))
        assertFalse("an error end of the same load still runs", dedupe.swallowsTerminal(isEof = false, owner = 1))
        assertFalse("the next load's end still runs", dedupe.swallowsTerminal(isEof = true, owner = 2))
    }

    @Test fun `the demuxer cache state answers its end and the earliest start of its seekable ranges`() {
        // Shaped as mpv's own node-to-string output: `seekable-ranges` holds the cached spans; there is no top
        // level seekable start.
        val state = "{\"seekable-ranges\":[{\"start\":1325.500000,\"end\":1410.000000}],\"bof-cached\":false," +
            "\"eof-cached\":true,\"fw-bytes\":52428800,\"file-cache-bytes\":0,\"cache-end\":1410.000000," +
            "\"reader-pts\":1400.000000,\"cache-duration\":10.000000,\"eof\":true,\"underrun\":false," +
            "\"idle\":true,\"total-bytes\":104857600,\"debug-low-level-seeks\":0,\"debug-byte-level-seeks\":3," +
            "\"ts-per-stream\":[{\"type\":\"video\",\"cache-duration\":10.000000,\"reader-pts\":1400.000000," +
            "\"cache-end\":1410.000000}]}"
        assertTrue(MpvDemuxerCacheState.atEof(state))
        val start = MpvDemuxerCacheState.seekableStart(state)
        assertEquals(1325.5, start ?: -1.0, 0.0)
        val two = "{\"seekable-ranges\":[{\"start\":1325.5,\"end\":1410.0},{\"start\":12.25,\"end\":60.0}],\"eof\":true}"
        assertEquals(12.25, MpvDemuxerCacheState.seekableStart(two) ?: -1.0, 0.0)
        assertNull(MpvDemuxerCacheState.seekableStart("{\"seekable-ranges\":[],\"eof\":false}"))
        assertNull("a top-level key mpv never sends is not read",
            MpvDemuxerCacheState.seekableStart("{\"seekable-start\":1325.5,\"eof\":true}"))
        assertFalse(MpvDemuxerCacheState.atEof("{\"eof\":false}"))
        assertFalse(MpvDemuxerCacheState.atEof(null))
        assertNull(MpvDemuxerCacheState.seekableStart(null))
        val machine = MpvPrefetchHandoff<Int>(capBytes = 64 * mib)
        machine.arm(1, next, true, diskCacheArmed = false, sink = FakeMpv())
        machine.observeCache(1, MpvDemuxerCacheState.atEof(state))
        assertNull("a forward seek inside the parsed cache keeps the cap", machine.observeSeek(1_400.0, start))
        assertEquals(MpvPrefetchHandoff.CapChange.SHARE, machine.observeSeek(1_200.0, start))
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

    @Test fun `the frozen arm record opens the armed URL only while mpv can reuse it and it is fresh`() {
        val addon = "https://addon.example.net/resolve/abc"
        val final = "https://cdn.example.net/final.mkv?sig=1"
        val resolvedAt = 50_000L
        val maxAge = com.vortx.android.player.warm.PreparedTransportPolicy.MAX_AGE_MS
        val record = BingePrefetchArmRecord(episodeId = "tt1:1:2", sourceUrl = addon, armedUrl = final,
            resolvedAtMs = resolvedAt)
        fun target(rec: BingePrefetchArmRecord, episode: String = "tt1:1:2", source: String = addon,
                   reusable: String? = rec.armedUrl, now: Long = resolvedAt + 1_000L) =
            rec.target(episode, source, reusable, now) { "open" }
        assertEquals(final, target(record))
        assertEquals(final, target(record, now = resolvedAt + maxAge - 1))
        assertTrue(record.adopts("tt1:1:2", addon, final, resolvedAt + 1_000L))
        assertEquals("past the age limit a long pause or prompt opens fresh", "open", target(record, now = resolvedAt + maxAge))
        assertFalse(record.adopts("tt1:1:2", addon, final, resolvedAt + maxAge))
        assertEquals("a clock that moved backwards", "open", target(record, now = resolvedAt - 1))
        assertEquals("open", target(record, episode = "tt1:1:3"))
        assertEquals("open", target(record, source = final))
        assertFalse(record.adopts("tt1:1:3", addon, final, resolvedAt + 1_000L))
        assertEquals("no open to reuse", "open", target(record, reusable = null))
        assertFalse(record.adopts("tt1:1:2", addon, null, resolvedAt + 1_000L))
        assertEquals("another reusable URL", "open", target(record, reusable = "https://cdn.example.net/other.mkv"))
        assertFalse(record.adopts("tt1:1:2", addon, "https://cdn.example.net/other.mkv", resolvedAt + 1_000L))
        val undated = record.copy(resolvedAtMs = null)
        assertEquals("an undated final URL is never trusted", "open", target(undated))
        val addonOnly = BingePrefetchArmRecord(episodeId = "tt1:1:2", sourceUrl = addon, armedUrl = addon, resolvedAtMs = null)
        assertEquals("an add-on link arm keeps its link at any age", addon, target(addonOnly, now = resolvedAt + 10 * maxAge))
        assertTrue(addonOnly.adopts("tt1:1:2", addon, addon, resolvedAt + 10 * maxAge))
        assertTrue(record.opensFinal && !addonOnly.opensFinal)
        assertFalse("the record prints its host only", record.toString().contains("sig=1"))
    }

    @Test fun `the engine arms only a different file once its own first frame played`() {
        val playing = "https://addon.example.net/resolve/e1"
        assertTrue(BingePrefetchArmGate.engineAdmits(released = false, playbackStarted = true, playingUrl = playing, nextUrl = next))
        assertFalse(BingePrefetchArmGate.engineAdmits(released = true, playbackStarted = true, playingUrl = playing, nextUrl = next))
        assertFalse(BingePrefetchArmGate.engineAdmits(released = false, playbackStarted = false, playingUrl = playing, nextUrl = next))
        assertFalse(BingePrefetchArmGate.engineAdmits(released = false, playbackStarted = true, playingUrl = null, nextUrl = next))
        assertFalse("the playing file is never appended to itself",
            BingePrefetchArmGate.engineAdmits(released = false, playbackStarted = true, playingUrl = next, nextUrl = next))
    }

    @Test fun `the arm's advance input is the end-of-episode branch's own way out`() {
        fun advances(sleep: Boolean = false, local: Boolean = false, trailer: Boolean = false, cast: Boolean = false,
                     runtime: Boolean = false, audio: Boolean = false, quality: Boolean = false, error: Boolean = false) =
            BingePrefetchArmTick.autoplayAdvances(sleepAtEpisodeEnd = sleep, localSession = local, trailer = trailer,
                castOwned = cast, runtimeMismatch = runtime, knownAudioMismatch = audio, qualityMismatch = quality,
                hasError = error)
        assertTrue(advances())
        assertFalse("the end-of-episode sleep timer stops", advances(sleep = true))
        assertFalse("a downloaded episode finishes through its own path", advances(local = true))
        assertFalse(advances(trailer = true))
        assertFalse("a cast session advances on the receiver", advances(cast = true))
        assertFalse(advances(runtime = true))
        assertFalse(advances(audio = true))
        assertFalse(advances(quality = true))
        assertFalse(advances(error = true))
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
        assertNull(ledger.currentOwner(1L)?.elapsedMs)
        ledger.begin(1L, "https://addon.example/e2", 0L)
        now = 350L
        assertEquals(250L, ledger.currentOwner(1L)?.elapsedMs)
        ledger.clear()
        assertNull(ledger.currentOwner(1L)?.elapsedMs)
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
