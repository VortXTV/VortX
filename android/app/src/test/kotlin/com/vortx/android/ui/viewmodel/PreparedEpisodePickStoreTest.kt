package com.vortx.android.ui.viewmodel

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.profile.preparedProfileChanged
import com.vortx.android.sources.SeriesSourceSticky
import com.vortx.android.sources.SeriesSourceSticky.WatchedClass
import com.vortx.android.sync.VortXSyncManager
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * The next episode a profile's binge prepared is remembered on this device, so Continue Watching's Up next can
 * start that same source (Apple `PreparedEpisodePickStore`). It is kept per profile, read only by the account
 * that made it, never backed up or synced, and forgotten when that account signs out.
 */
class PreparedEpisodePickStoreTest {
    private class MemoryPersistence : PreparedEpisodePickPersistence {
        val values = linkedMapOf<String, String>()
        override fun read(key: String): String? = values[key]
        override fun write(key: String, value: String) { values[key] = value }
        override fun removeAll() = values.clear()
    }

    private val persistence = MemoryPersistence()
    private var profile = "profile-one"
    private fun store() = PreparedEpisodePickStore(persistence, activeProfileId = { profile })

    private val source = StreamSource("row-e2", "Cinema Add-on", "Show S01E02 1080p WEB", quality = "1080p",
        url = "https://addon.example/play/e2", bingeGroup = "cinema|1080p|web")

    @Test fun repeatedSelectionChangesDoNotRestartTheDeadlineForTheSamePress() {
        val item = com.vortx.android.model.MetaItem("tt100", com.vortx.android.model.MediaType.SERIES, "Show")
        var clock = 0L
        val budget = EpisodeResolutionBudget(nowMs = { clock })
        val start = com.vortx.android.ui.ContinueWatchingRequest(item, 7L, null, pick(), true, Any(), 8L, 9L, budget)
        clock = 52_000L
        val fresh = start.forLookup(9L, 9L)
        assertEquals(13_000L, fresh.remainingMs())
        clock += 13_001L
        assertEquals(0L, fresh.forLookup(10L, 12L).remainingMs())
    }

    @Test fun changedSelectionKeepsTheLocalPressButDropsTheOldPreparedFile() {
        val item = com.vortx.android.model.MetaItem("tt100", com.vortx.android.model.MediaType.SERIES, "Show")
        val start = com.vortx.android.ui.ContinueWatchingRequest(item, 7L, null, pick(), true, Any(), 8L, 9L)
        assertTrue(start.forLookup(8L, 9L) === start)
        for (lookup in listOf(start.forLookup(9L, 9L), start.forLookup(8L, 10L))) {
            assertTrue(lookup.matches(item, 7L))
            assertFalse(lookup.matches(item, 8L))
            assertNull(lookup.upNext)
            assertNull(lookup.forLookup(8L, 9L).upNext)
        }
        assertNotNull(start.upNext)
    }

    private fun pick(series: String = "tt100", origin: String = "tt100:1:1", video: String = "tt100:1:2",
                     at: Long = NOW, torrent: Boolean = false, kids: Boolean = false, row: StreamSource = source,
                     watchedClass: String? = "instant") =
        PreparedEpisodePick(seriesId = series, originVideoId = origin, videoId = video, season = 1, episode = 2,
            source = row, torrent = torrent, preparedAtMs = at, stickyAddon = "Cinema Add-on",
            stickyBingeGroup = "cinema|1080p|web", stickyResolution = 1080, watchedClass = watchedClass,
            preparedForKids = kids)

    private val sticky = SeriesSourceSticky.Preference("Cinema Add-on", "cinema|1080p|web", 1080, WatchedClass.INSTANT)

    @Before fun launch() = LastStreamStore.resetOwnerForTest()
    @After fun quit() = LastStreamStore.resetOwnerForTest()

    @Test fun `a recorded pick reads back for its series with every field`() {
        LastStreamStore.activateAccount("account-a")
        val recorded = pick()
        store().record(recorded)
        assertEquals(recorded, store().pick("tt100"))
        assertNull(store().pick("tt200"))
        assertTrue("one key per profile, as on Apple",
            persistence.values.keys.any { it == "stremiox.preparedEpisodePick.profile-one" })
    }

    @Test fun `only the selected profile and access policy changes revoke prepared playback`() {
        val original = UserProfile(name = "Example", avatar = "circle", pin = "first")
        for (next in listOf(original.copy(isKids = true), original.copy(pin = "second"), original.copy(pin = null),
            original.copy(id = "other"), null)) {
            assertTrue(preparedProfileChanged(original, next, false, false))
            assertTrue(preparedProfileChanged(next, original, false, false))
        }
        assertTrue(preparedProfileChanged(original, original, false, true))
        assertTrue(preparedProfileChanged(original, original, true, false))
        assertFalse(preparedProfileChanged(original, original.copy(name = "Other", avatar = "square"), false, false))
    }

    @Test fun `a revoked rank at the last write check cannot replace the stored pick`() {
        LastStreamStore.activateAccount("account-a")
        val saved = pick()
        store().record(saved)
        var checks = 0
        store().record(saved.copy(preparedForKids = true)) { ++checks == 1 }
        assertEquals(2, checks)
        assertEquals(saved, store().pick(saved.seriesId))
    }

    @Test fun `a change of watched class before presentation invalidates the prepared choice`() {
        val previous = sticky.copy(watchedClass = WatchedClass.PEER_TO_PEER)
        val access = PreparedEpisodeAccess(PlaybackOwnerToken(), Any(), false, false, previous)
        val promoted = access.copy(sticky = sticky)
        assertTrue(access.accepts(access))
        assertFalse(access.accepts(promoted))
        assertFalse(access.accepts(access.copy(sticky = sticky.copy(bingeGroup = "other"))))
        assertFalse(access.accepts(access.copy(profile = Any())))
        assertFalse(access.accepts(access.copy(kids = true)))
        assertFalse(access.accepts(access.copy(owner = PlaybackOwnerToken())))
        assertFalse(access.accepts(access.copy(directOnly = true)))
        assertFalse(access.accepts(null))
    }

    @Test fun `tap access never survives persistence`() {
        LastStreamStore.activateAccount("account-a")
        val access = PreparedEpisodeAccess(PlaybackOwnerToken(), Any(), false, false, sticky)
        store().record(pick().copy(access = access))
        assertEquals(pick(), store().pick("tt100"))
    }

    @Test fun `nothing is read or written until the device owner is confirmed`() {
        store().record(pick())
        assertTrue(persistence.values.isEmpty())
        LastStreamStore.activateAccount("account-a")
        store().record(pick())
        LastStreamStore.ownerUnknown()
        assertNull(store().pick("tt100"))
    }

    @Test fun `another account never reads a pick and its first use clears the device`() {
        LastStreamStore.activateAccount("account-a")
        store().record(pick())
        LastStreamStore.activateAccount("account-b")
        assertNull(store().pick("tt100"))
        LastStreamStore.activateAccount("account-a")
        assertNull("the other account's first use cleared it", store().pick("tt100"))
        assertFalse("no account id is stored", persistence.values.values.any { it.contains("account-a") })
    }

    @Test fun `each profile keeps its own picks`() {
        LastStreamStore.activateAccount("account-a")
        store().record(pick())
        profile = "profile-two"
        assertNull(store().pick("tt100"))
        store().record(pick(video = "tt100:1:3"))
        profile = "profile-one"
        assertEquals("tt100:1:2", store().pick("tt100")?.videoId)
    }

    @Test fun `a newer pick replaces the series and only the newest forty series are kept`() {
        LastStreamStore.activateAccount("account-a")
        val store = store()
        for (index in 0 until 45) store.record(pick(series = "tt$index", origin = "tt$index:1:1",
            video = "tt$index:1:2", at = NOW + index))
        assertNull(store.pick("tt0"))
        assertNull(store.pick("tt4"))
        assertNotNull(store.pick("tt5"))
        assertNotNull(store.pick("tt44"))
        store.record(pick(series = "tt44", origin = "tt44:1:2", video = "tt44:1:3", at = NOW + 100))
        assertEquals("tt44:1:3", store.pick("tt44")?.videoId)
        val saved = JSONObject(persistence.values.getValue("stremiox.preparedEpisodePick.profile-one"))
        assertEquals(PreparedEpisodePickStore.MAX_SERIES, saved.getJSONArray("picks").length())
    }

    @Test fun `an unreadable saved blob reads as empty and the next pick replaces it`() {
        LastStreamStore.activateAccount("account-a")
        store().record(pick())
        persistence.values["stremiox.preparedEpisodePick.profile-one"] = "{not json"
        assertNull(store().pick("tt100"))
        store().record(pick(series = "tt200", origin = "tt200:1:1", video = "tt200:1:2"))
        assertNotNull(store().pick("tt200"))
    }

    @Test fun `the picks live in their own file, kept out of Android's backup and transfer`() {
        // CredentialBackupRulesTest holds the same file name against backup_rules.xml and data_extraction_rules.xml.
        assertEquals("vortx_prepared_episode_picks", PreparedEpisodePickStore.PREFS_FILE)
        assertEquals("stremiox.preparedEpisodePick.profile-one", PreparedEpisodePickStore.storageKey("profile-one"))
    }

    @Test fun `forgetting removes every pick on the device`() {
        LastStreamStore.activateAccount("account-a")
        store().record(pick())
        store().forgetAll()
        assertTrue(persistence.values.isEmpty())
        assertNull(store().pick("tt100"))
    }

    @Test fun `signing out or switching account forgets the picks, nothing else does`() {
        var purges = 0
        val purge = PreparedEpisodePickSignOutPurge { purges += 1 }
        val account = VortXSyncManager.Account("account-a", "a@example.com", "a", false)
        purge.observe(VortXSyncManager.SessionUiState.SignedOut)
        purge.observe(VortXSyncManager.SessionUiState.SignedIn(account))
        purge.observe(VortXSyncManager.SessionUiState.SignedIn(account))
        purge.observe(VortXSyncManager.SessionUiState.UnknownOrUnavailable)
        assertEquals("a launch or an unreadable session forgets nothing", 0, purges)
        purge.observe(VortXSyncManager.SessionUiState.SignedOut)
        assertEquals(1, purges)
        purge.observe(VortXSyncManager.SessionUiState.SignedOut)
        purge.observe(VortXSyncManager.SessionUiState.SignedIn(account))
        purge.observe(VortXSyncManager.SessionUiState.SignedIn(account.copy(id = "account-b")))
        assertEquals("a different account forgets too", 2, purges)
    }

    @Test fun `Up next starts a pick that still matches what the binge would choose`() {
        val decision = decide(pick())
        assertTrue(decision.reason, decision.start)
        assertEquals("upNextPrepared", decision.reason)
        assertSame(decision.pick, decision.pick?.takeIf { decision.start })
    }

    @Test fun `every changed condition leaves Detail open as before, naming why`() {
        assertEquals("noPick", decide(null).reason)
        assertEquals("series", decide(pick(series = "tt999")).reason)
        assertEquals("episodeMoved", decide(pick(origin = "tt100:1:2", video = "tt100:1:3")).reason)
        assertEquals("episodeMoved", decide(pick(origin = "tt100:1:1", video = "tt100:1:1")).reason)
        assertEquals("badSource", decide(pick(row = source.copy(url = null))).reason)
        assertEquals("badSource", decide(pick(row = source.copy(url = "file:///sdcard/e2.mkv"))).reason)
        assertEquals("torrentDisabled", decide(pick(torrent = true, watchedClass = "peerToPeer",
            row = source.copy(isTorrent = true, infoHash = "a".repeat(40))), torrentsDisabled = true,
            current = sticky.copy(watchedClass = WatchedClass.PEER_TO_PEER)).reason)
        assertEquals("kidsChanged", decide(pick(), kids = true).reason)
        assertEquals("kidsChanged", decide(pick(kids = true)).reason)
        assertEquals("stickyChanged", decide(pick(), current = sticky.copy(addon = "Other Add-on")).reason)
        assertEquals("stickyChanged", decide(pick(), current = sticky.copy(bingeGroup = "other")).reason)
        assertEquals("stickyChanged", decide(pick(), current = sticky.copy(resolution = 2160)).reason)
        assertEquals("stickyChanged", decide(pick(), current = sticky.copy(watchedClass = WatchedClass.PEER_TO_PEER)).reason)
        assertEquals("stickyChanged", decide(pick(), current = null).reason)
        assertEquals("an instant binge never starts a raw torrent", "stickyChanged",
            decide(pick(torrent = true, row = source.copy(isTorrent = true, infoHash = "b".repeat(40)))).reason)
        assertEquals("stickyChanged", decide(pick(row = source.copy(addon = " "))).reason)
        assertEquals("stale", decide(pick(at = (NOW - PreparedEpisodePickPolicy.MAX_AGE_MS) - 1L)).reason)
        assertEquals("stale", decide(pick(at = NOW + 10L * 60_000L)).reason)
        assertTrue(decide(pick(at = (NOW - PreparedEpisodePickPolicy.MAX_AGE_MS) + 1L)).start)
    }

    @Test fun `the same row cannot revive a changed or forgotten sticky choice while waiting`() {
        val groups = listOf(StreamGroup("Cinema Add-on", listOf(source), base = "https://addon.example"))
        assertNull(PreparedEpisodePickPolicy.sourceToStart(groups, pick(), sticky.copy(bingeGroup = "other")))
        assertNull(PreparedEpisodePickPolicy.sourceToStart(groups, pick(), null))
    }

    @Test fun `the started source is the exact prepared row in the fresh list, under the keep source rule`() {
        val other = source.copy(id = "row-other", url = "https://addon.example/play/other")
        val group = StreamGroup("Cinema Add-on", listOf(other, source), base = "https://addon.example")
        assertEquals(source, PreparedEpisodePickPolicy.sourceToStart(listOf(group), pick(), sticky))
        assertNull("not listed any more", PreparedEpisodePickPolicy.sourceToStart(
            listOf(group.copy(streams = listOf(other))), pick(), sticky))
        // Its own row id: the ranking caches a row's text by id.
        val lower = source.copy(id = "row-e2-720", title = "Show S01E02 720p WEB", quality = "720p")
        assertNull("never a lower real resolution", PreparedEpisodePickPolicy.sourceToStart(
            listOf(group.copy(streams = listOf(lower))), pick(row = lower), sticky))
        // A hash the preparation resolved through a debrid account is found again as the same hash row; it starts
        // through the binge transport, which refuses a raw swarm. A raw swarm pick never gets here (stickyChanged).
        val hash = source.copy(url = null, isTorrent = true, infoHash = "c".repeat(40))
        assertEquals(hash, PreparedEpisodePickPolicy.sourceToStart(
            listOf(group.copy(streams = listOf(hash))), pick(row = hash), sticky))
    }

    private fun decide(pick: PreparedEpisodePick?, current: SeriesSourceSticky.Preference? = sticky,
                       torrentsDisabled: Boolean = false, kids: Boolean = false) =
        PreparedEpisodePickPolicy.upNextDecision(pick, seriesId = "tt100", finishedVideoId = "tt100:1:1",
            sticky = current, torrentsDisabled = torrentsDisabled, kids = kids, nowMs = NOW)

    private companion object {
        const val NOW = 1_800_000_000_000L
    }
}
