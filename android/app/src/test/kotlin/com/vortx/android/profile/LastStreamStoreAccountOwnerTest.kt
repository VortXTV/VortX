package com.vortx.android.profile

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.WatchedRelease
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaRef
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Playable
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePinOrigin
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.sources.SourceRequestFence
import com.vortx.android.sync.RevisionContext
import com.vortx.android.ui.viewmodel.EpisodeSourceSettlement
import com.vortx.android.ui.viewmodel.SourceIndexPublicationBridge
import com.vortx.android.ui.viewmodel.awaitRememberedPublication
import com.vortx.android.ui.viewmodel.continueWatchingSources
import com.vortx.android.ui.viewmodel.currentRememberedSource
import com.vortx.android.ui.viewmodel.missingDirectRelease
import com.vortx.android.ui.viewmodel.movieAlternates
import com.vortx.android.ui.viewmodel.orderedForUpNext
import com.vortx.android.ui.viewmodel.renewedDirectSource
import java.io.File
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.yield
import org.json.JSONObject
import org.junit.After
import org.junit.Before
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Each presented title retains release evidence for one confirmed viewer. Neither a new
 * request nor another account can recover a prior transport from these device hints.
 */
class LastStreamStoreAccountOwnerTest {
    private val context = RevisionContext()
    private val prefs: SharedPreferences = context.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)
    private var profile = UserProfile.OWNER_ID
    private fun store() = LastStreamStore(context) { profile }
    private val ownerKey = "stremiox.profiles.lastStream.${UserProfile.OWNER_ID}"

    // A new process: nobody is confirmed as the owner yet.
    @Before fun launch() = LastStreamStore.resetOwnerForTest()
    @After fun quit() = LastStreamStore.resetOwnerForTest()

    @Test fun upNextUsesThePresentedEditionAcrossSignedUrlRenewalWithoutReplayingTheOldLink() {
        LastStreamStore.activateAccount("account-a")
        val base = "https://addon.invalid/manifest.json?config=fixture-a"
        val before = "tt0001:1:1"
        val episode = Episode("tt0001:1:2", "Two", 1, 2)
        val installed = SourceInstallation()
        fun group(rows: List<StreamSource>, configured: String = base): StreamGroup {
            val descriptor = JSONObject().put("transportUrl", configured).put("manifest", JSONObject().put("name", "Same"))
            val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(configured)
            return StreamGroup("Same", rows, configured, origin)
        }
        fun row(n: Int, team: String, key: String, tags: String = "1080p.WEB-DL", text: String? = null): StreamSource {
            val name = "Show.S01E0$n.$tags.DDP5.1.H.264-$team.mkv"
            val expires = if (n == 1) 1L else 4_102_444_800L
            return StreamSource(key, "Same", "[TB+] " + tags.substringBefore('.'), description = text,
                filename = name, bingeGroup = "addon.id|1080p|WEB-DL", sourceInstallation = installed,
                url = "https://media.invalid/api/v1/debrid/playback/$key/-/stamp/opaque/$name?sig=secret-$key&expires=$expires",
                nativePlaybackToken = "current-$key")
        }
        fun present(team: String) {
            val previous = row(1, team, "previous")
            val played = Playable(previous.url!!, "Show", watchPartyVideoId = before,
                mediaRef = MediaRef(true, "tt0001", season = 1, episode = 1))
            store().saveReady("tt0001", MediaType.SERIES, played, previous, null, null, "presented",
                listOf(group(listOf(previous))))
        }
        present("NTb")
        val exact = row(2, "NTb", "fresh")
        fun choose(vararg rows: StreamSource, owner: String = before, configured: String = base,
                   pin: Boolean = false, reading: SourcePrefsSnapshot = SourcePrefsSnapshot.DEFAULT): List<StreamSource> {
            val prior = store().load("tt0001", MediaType.SERIES)
            val choices = continueWatchingSources(null, rows.first(), rows.toList(), 1080, episode)
            return choices.orderedForUpNext(prior, owner, episode, listOf(group(rows.toList(), configured)), profile, reading, pin)
        }
        for (rival in listOf(row(2, "FLUX", "different"), row(2, "FLUX", "higher", "2160p.WEB-DL"),
            row(2, "Rival", "disc", "1080p.BluRay.REMUX"), row(2, "FLUX", "atmos", "1080p.WEB-DL.Atmos")))
            assertEquals(exact, choose(rival, exact).first())
        val rival = row(2, "FLUX", "rival")
        val proxy = exact.copy(url = exact.url!!.replace("/debrid/playback/", "/proxy/"))
        assertEquals(proxy, choose(rival, proxy).first())
        val resume = store().load("tt0001", MediaType.SERIES)
        val replacement = exact.copy(sourceInstallation = SourceInstallation())
        val installations = listOf(group(listOf(exact)), group(listOf(replacement), base + "-changed"))
        assertEquals(LastStreamStore.UpNextMatch.TEAM,
            resume!!.upNextMatch(exact, installations, profile, episode.season, episode.episode))
        assertEquals(LastStreamStore.UpNextMatch.OTHER,
            resume.upNextMatch(replacement, installations, profile, episode.season, episode.episode))
        assertEquals(rival, listOf(rival, exact).orderedForUpNext(resume, null, episode,
            listOf(group(listOf(rival, exact))), profile, SourcePrefsSnapshot.DEFAULT, false).first())
        assertEquals(rival, choose(rival, exact, pin = true).first())
        assertEquals(rival, choose(rival, exact, reading = SourcePrefsSnapshot.DEFAULT.copy(useAddonOrder = true)).first())
        assertEquals(rival, choose(rival, exact, owner = episode.id).first())
        assertEquals(rival, choose(rival, exact, owner = "other").first())
        assertEquals(rival, choose(rival, exact, configured = base + "-changed").first())
        assertEquals(rival, choose(rival, exact.copy(sourceInstallation = null)).first())
        assertEquals(listOf(rival), choose(rival, exact.copy(url = exact.url + "&episode=3")))
        assertEquals(listOf(rival), choose(rival, row(2, "NTb", "low", "720p.WEB-DL")))
        val torrent = exact.copy(isTorrent = true, url = null, infoHash = "a".repeat(40))
        assertEquals(listOf(rival), choose(rival, torrent.copy(title = "P2P 1080p")))
        assertEquals(rival, choose(rival, torrent).first())
        assertEquals(listOf(rival), choose(rival, exact.copy(url = exact.url!!.replace("4102444800", "1"))))
        val english = row(2, "NTb", "english", text = "Audio: English")
        val french = row(2, "NTb", "french", text = "Audio: French")
        val preferred = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))
        fun checkVoices(heard: Boolean) {
            val failures = mutableListOf<String>()
            for (word in listOf("German", "French", "Italian", "Hindi")) {
                val foreign = row(2, "NTb", "foreign", text = "Audio: $word")
                val otherForeign = row(2, "FLUX", "other", text = "Audio: $word")
                val suitable = listOf(rival, rival.copy(description = "Audio: English"), rival.copy(description = "MULTi"))
                for (candidate in suitable) {
                    if (choose(foreign, candidate, reading = preferred).firstOrNull() != candidate) failures += "$word first"
                    if (choose(otherForeign, foreign, candidate, reading = preferred).firstOrNull() != candidate)
                        failures += "$word budget"
                }
                if (choose(otherForeign, foreign, reading = preferred) != listOf(foreign)) failures += "$word fallback"
                if (choose(otherForeign, reading = preferred).isNotEmpty()) failures += "$word alternate"
                if (choose(otherForeign, reading = preferred, pin = true).isNotEmpty()) failures += "$word pinned"
                if (choose(otherForeign, foreign, rival, reading = preferred.copy(preferredAudioOnly = true)) != listOf(rival))
                    failures += "$word strict"
            }
            val unlabelled = rival.copy(filename = null, url = "https://media.invalid/download/opaque")
            val keep = preferred.copy(preferredAudioOnly = true)
            if (choose(unlabelled, french, reading = keep) != listOf(unlabelled)) failures += "unknown without filename"
            if (choose(unlabelled.copy(description = "Audio: French"), exact, reading = keep) != listOf(exact))
                failures += "foreign without filename"
            val voice = row(2, "FLUX", "fitting", text = "Audio: English")
            val mixed = row(2, "NTb", "mixed", text = "MULTi")
            val order = listOf(english, exact, mixed, voice, rival, french)
            val shuffled = listOf(french, rival, voice, exact, mixed, english)
            if (choose(*shuffled.toTypedArray(), reading = preferred) != order) failures += "five ranks"
            if (choose(french, voice, exact, reading = preferred).firstOrNull() != exact) failures += "watched before other"
            if (choose(french, voice, rival, reading = preferred.copy(audioLanguages = listOf("fr"))).firstOrNull() !=
                (if (heard) voice else french)) failures += "active preference"
            assertTrue("heard=$heard $failures", failures.isEmpty())
        }
        checkVoices(false)
        store().saveProgress("tt0001", "presented", 15_000L, true, "eng")
        store().saveProgress("tt0001", "retired", 16_000L, true, "fr")
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("account-a")
        checkVoices(true)
        assertEquals(listOf(english, exact, french), choose(french, exact, english))
        val strict = SourcePrefsSnapshot.DEFAULT.copy(preferredAudioOnly = true, audioLanguages = listOf("en"))
        assertEquals(listOf(rival), choose(french, rival, reading = strict))
        assertEquals(emptyList<StreamSource>(), choose(french, reading = strict))
        assertEquals(french, choose(french).single())
        val raw = prefs.all.values.joinToString()
        assertFalse(raw.contains("secret-previous") || raw.contains("current-previous") ||
            raw.contains("fixture-a") || raw.contains("Show.S01E01"))
        LastStreamStore.activateAccount("account-b")
        assertEquals(rival, choose(rival, exact).first())
        LastStreamStore.activateAccount("account-a")
        profile = "child"
        assertEquals(rival, choose(rival, exact).first())
        profile = UserProfile.OWNER_ID
        val viewer = ContinueWatchingOwner(profile, "slot", "account.account-a", true, 1)
        val stale = requireNotNull(store().observeMembership(viewer))
        present("FLUX")
        stale(emptyList())
        assertEquals(rival, choose(exact, rival).first())
        assertEquals(rival, choose(rival).single())
        requireNotNull(store().observeMembership(viewer))(listOf(MetaItem("tt0001", MediaType.SERIES, "Show")))
        requireNotNull(store().observeMembership(viewer))(emptyList())
        assertNull(store().load("tt0001", MediaType.SERIES))
        assertEquals(exact, choose(exact, rival).first())
    }

    @Test fun upNextRemembersTheTeamAndProvenFormatAcrossSparseLabelsAndRestart() {
        LastStreamStore.activateAccount("account-a")
        val base = "https://addon.invalid/manifest.json?config=fixture-a"
        val descriptor = JSONObject().put("transportUrl", base).put("manifest", JSONObject().put("name", "Same"))
        val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(base)
        val installed = SourceInstallation()
        val before = "tt0001:1:1"
        val target = Episode("tt0001:1:2", "Two", 1, 2)
        val preferred = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))
        val strict = preferred.copy(preferredAudioOnly = true)
        fun group(rows: List<StreamSource>) = StreamGroup("Same", rows, base, origin)
        fun row(key: String, file: String, badge: String = "[TB+]", family: String? = "fixed") =
            StreamSource(key, "Same", "$badge 1080p", filename = file, bingeGroup = family, sourceInstallation = installed,
                url = "https://media.invalid/files/$file?sig=private-$key", nativePlaybackToken = "current-$key")
        fun watch(file: String, badge: String = "[TB+]", year: Int? = null, family: String? = "fixed") {
            val previous = row("watched", file, badge, family)
            val played = Playable(previous.url!!, "Show", watchPartyVideoId = before,
                mediaRef = MediaRef(true, "tt0001", season = 1, episode = 1, year = year))
            store().saveReady("tt0001", MediaType.SERIES, played, previous, null, null, "mounted",
                listOf(group(listOf(previous))), dialogue = "eng")
            LastStreamStore.resetOwnerForTest()
            LastStreamStore.activateAccount("account-a")
        }
        fun order(vararg rows: StreamSource, reading: SourcePrefsSnapshot = preferred): List<String> {
            val prior = store().load("tt0001", MediaType.SERIES)
            return continueWatchingSources(null, rows.first(), rows.toList(), null, target)
                .orderedForUpNext(prior, before, target, listOf(group(rows.toList())), profile, reading, false)
                .map { it.id }
        }

        for ((mode, other) in listOf("" to "HDR10.", "HDR10." to "", "DV.HDR10." to "HDR10.", "HDR10." to "DV.HDR10.")) {
            fun file(n: Int, picture: String, speech: String = "") = "Show.S01E0$n.${speech}1080p.WEB-DL.${picture}x265-NTb.mkv"
            watch(file(1, mode))
            val same = row("same", file(2, mode))
            val changed = row("changed", file(2, other))
            assertEquals(listOf("same", "changed"), order(changed, same))
            assertEquals(listOf("same", "changed"), order(same, changed))
            assertEquals(listOf("changed"), order(changed))
            assertEquals(listOf("changed", "same"), order(changed, same, reading = preferred.copy(useAddonOrder = true)))
            assertEquals(listOf("heard", "dub"), order(row("dub", file(2, mode, "GERMAN.")), row("heard", file(2, other, "ENGLISH."))))
            val saved = requireNotNull(store().load("tt0001", MediaType.SERIES))
            val legacy = saved.copy(format = saved.format?.copy(picture = null))
            val offered = listOf(changed, same)
            assertEquals(offered, offered.orderedForUpNext(legacy, before, target, listOf(group(offered)), profile, preferred, false))
            assertEquals(offered, offered.orderedForUpNext(saved, before, target, listOf(group(offered)), profile, preferred, true))
            // Resuming the same episode still requires the recorded member.
            val current = row("watched", file(1, mode))
            val alternate = row("alternate", file(1, other))
            assertNull(currentRememberedSource(listOf(group(listOf(alternate))), saved, profile))
            assertEquals(current, currentRememberedSource(listOf(group(listOf(alternate, current))), saved, profile))
            assertFalse(prefs.all.values.joinToString().contains("Show.S01E01"))
        }

        val first = "Show.S01E01.1080p.WEB-DL.x265-NTb.mkv"
        val next = first.replace("E01", "E02")
        val exact = row("team", next)
        val rival = row("rival", next.replace("NTb", "FLUX"))
        val failures = mutableListOf<String>()
        for (pair in listOf(
            "Show.S01E01.1080p.HEVC.x265-MeGusta.mkv" to "Show.S01E02.1080p.HEVC.x265-MeGusta.mkv",
            "Show.S01E01.HEVC.x265-ELiTE.mkv" to "Show.S01E02.HEVC.x265-ELiTE.mkv",
            "Show.S01E01 (1080p WEB-DL x265 Ghost).mkv" to "Show.S01E02 (1080p WEB-DL x265 Ghost).mkv",
            "[SubsPlease] Show - 01 (1080p) [12ABCD34].mkv" to "[SubsPlease] Show - 02 (1080p) [ABCDEF12].mkv",
            first to next.replace(".mkv", "[TGx].mkv"), first.replace(".mkv", "[rartv].mkv") to next,
            first to next.replace("1080p.", ""), first.replace("WEB-DL.", "") to next,
            first to next.replace("Show.", "Show.2022."), first.replace("Show.", "Show.2022.") to next,
        )) {
            watch(pair.first)
            val team = row("team", pair.second)
            if (order(rival, team).firstOrNull() != "team" || order(rival, team, reading = strict).firstOrNull() != "team")
                failures += pair.first + " -> " + pair.second
        }
        watch(first, badge = "")
        if (order(rival, exact).firstOrNull() != "team") failures += "missing first badge"
        watch(first)
        if (order(rival, exact.copy(title = "1080p")).firstOrNull() != "team") failures += "missing next badge"
        if (order(rival, exact.copy(bingeGroup = null)).firstOrNull() != "team") failures += "missing next group"
        watch(first, family = null)
        if (order(rival, exact).firstOrNull() != "team") failures += "missing watched group"
        assertTrue(failures.toString(), failures.isEmpty())

        watch(first, year = 2022)
        val foreign = exact.copy(description = "Audio: French")
        val taller = row("taller", next.replace("1080p", "2160p").replace("NTb", "FLUX"))
        val broadcast = row("broadcast", next.replace("WEB-DL", "HDTV").replace("NTb", "FLUX"))
        // Legacy Android digest for Same/fixed/Show/1080/WEB-DL/NTb/TorBox.
        val legacy = requireNotNull(store().load()).copy(format = null,
            editionKey = "6b6ae6f86c76f110089804cef7dd1e731689dbdc85f53d6bb74cb927f2f93f9e")
        val choices = listOf(taller, foreign, rival)
        assertEquals(listOf(rival, foreign, taller), choices.orderedForUpNext(legacy, before, target,
            listOf(group(choices)), profile, preferred, false))
        assertEquals(listOf("rival", "team", "taller", "broadcast"), order(taller, broadcast, foreign, rival))
        assertEquals(listOf("rival", "taller", "broadcast"), order(taller, broadcast, rival))
        assertEquals(listOf("team"), order(foreign))
        for (language in listOf("FRENCH", "ITALIAN", "GERMAN", "iTA", "SPANISH", "HINDI", "RUS")) {
            for (file in listOf(next.replace("1080p", "$language.1080p"), next.replace("-NTb", ".$language-NTb"))) {
                val other = row("team", file)
                if (order(other, rival) != listOf("rival", "team") || order(other, rival, reading = strict) != listOf("rival") ||
                    order(taller, other) != listOf("team", "taller")) failures += file
            }
        }
        for (line in listOf("French", "Audio: German", "🇮🇹")) {
            val other = exact.copy(description = line)
            if (order(other, rival) != listOf("rival", "team") || order(other, reading = strict).isNotEmpty())
                failures += line
        }
        val frenchOnly = strict.copy(audioLanguages = listOf("fr"))
        if (order(rival, foreign, reading = frenchOnly) != listOf("team", "rival")) failures += "strict change"
        assertTrue(failures.toString(), failures.isEmpty())
        assertEquals(emptyList<String>(), order(foreign, reading = strict))
        assertEquals(listOf("team", "rival"), order(rival, row("team", next.replace("Show.", "Show.2023."))))
        assertEquals(listOf("team", "rival"), order(rival, exact.copy(description = "Show (2022-2025) S01")))
        for (bad in listOf(exact.copy(title = "[RD+] 1080p"), exact.copy(title = "[TB+] [AD+] 1080p"),
            exact.copy(description = "Show UK S01"), exact.copy(description = "Show (1998) S01E02"),
            row("wrong", next.replace("Show.", "Show.1998.")), row("wrong", next.replace("Show.", "Show.UK."))))
            assertEquals(listOf("rival"), order(bad, rival))
        watch(first, year = 2024)
        // A series beginning in 2022 is not the 2024 series, even if still airing then.
        assertEquals(listOf("rival"), order(rival, exact.copy(description = "Show (2022-2025) S01")))
        assertEquals(listOf("team", "rival"), order(rival, exact.copy(description = "Show (2024-2025) S01")))
        watch(first.replace("Show.", "Show.US.2022."))
        assertTrue(order(exact).isEmpty())
        assertTrue(order(rival).isEmpty())
        assertEquals(listOf("team"), order(row("wrong", next.replace("Show.", "Show.UK.2022.")),
            row("wrong-year", next.replace("Show.", "Show.US.1998.")),
            row("team", next.replace("Show.", "Show.US."))))
        val raw = prefs.all.values.joinToString()
        assertFalse(raw.contains("current-watched") || raw.contains("private-watched") || raw.contains("Show.US.") ||
            raw.contains("NTb") || raw.contains("fixture-a"))
    }

    @Test fun retainedTitlesSurviveRestartInterveningPlaysAndAccountSwitches() {
        LastStreamStore.activateAccount("account-a")
        val first = store()
        play(first, "first", "mount-a")
        first.saveProgress("first", "mount-a", 12000, force = true)
        play(store(), "another", "mount-b")
        first.saveProgress("first", "mount-a", 77000, force = true)
        LastStreamStore.resetOwnerForTest()
        assertNull(store().load("first", MediaType.MOVIE))
        LastStreamStore.activateAccount("account-b")
        assertNull(store().load("first", MediaType.MOVIE))
        play(store(), "first")
        LastStreamStore.activateAccount("account-a")
        assertEquals(12000L, store().load("first", MediaType.MOVIE)?.positionMs)
        assertNull(store().load("first", MediaType.SERIES))
        assertEquals("another", store().load()?.mediaId)
        profile = "child"
        assertNull(store().load("first", MediaType.MOVIE))
    }

    @Test fun ownerBoundLegacyRecordIsMigratedBeforeAnotherTitlePlays() {
        saveWithoutOwner("older")
        val legacy = JSONObject(prefs.getString(ownerKey, null)!!).put("owner", "account-a")
        prefs.edit().putString(ownerKey, legacy.toString()).apply()
        LastStreamStore.activateAccount("account-b")
        play(store(), "new")
        assertEquals(legacy.toString(), prefs.getString(ownerKey, null))
        LastStreamStore.activateAccount("account-a")
        play(store(), "replacement")
        assertEquals(60000L, store().load("older", MediaType.MOVIE)?.positionMs)
        assertFalse(prefs.contains(ownerKey))
        assertFalse(prefs.all.toString().contains("token=signed"))
    }

    @Test fun confirmedMembershipRetiresOnlyDepartedTitlesAndRejectsStaleOrForeignReads() {
        LastStreamStore.activateAccount("account-a")
        val viewer = ContinueWatchingOwner(profile, "slot", "account.account-a", true, 1)
        val first = MetaItem("first", MediaType.MOVIE, "Title")
        val second = first.copy(id = "other")
        val local = store()
        fun publish(rows: List<MetaItem>) = requireNotNull(local.observeMembership(viewer))(rows)
        play(local, first.id)
        publish(emptyList()) // Presentation may precede the first progress projection.
        assertEquals("first", local.load("first", MediaType.MOVIE)?.mediaId)
        publish(listOf(first))
        val stale = requireNotNull(local.observeMembership(viewer))
        play(local, second.id)
        stale(emptyList())
        assertEquals("first", local.load("first", MediaType.MOVIE)?.mediaId)
        assertNull(local.observeMembership(viewer.copy(principal = "account.account-b")))
        publish(listOf(first, second))
        publish(listOf(second))
        assertNull(local.load(first.id, first.type))
        assertEquals("other", local.load(second.id, second.type)?.mediaId)
    }

    @Test fun aFreshListingCanResumeOnlyThePresentedMovieAcrossChangingBadgesAndSignatures() {
        LastStreamStore.activateAccount("account-a")
        val base = "https://addon.invalid/manifest.json"
        val member = "Night.Harbour.2024.1080p.BluRay.x264-CREW.mkv"
        fun groups(vararg rows: StreamSource, configured: String = base): List<StreamGroup> {
            val descriptor = JSONObject().put("transportUrl", configured).put("manifest", JSONObject().put("name", "Same"))
            val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(configured)
            return listOf(StreamGroup("Same", rows.toList(), configured, origin))
        }
        for (kind in listOf("grouped", "direct", "nzb")) {
            val news = kind == "nzb"
            val before = "https://media.invalid/d/one/$member?sig=fixture-before"
            val after = "https://other.invalid/d/two/$member?sig=fixture-after"
            val file = StreamSource("one", "Same", "[RD download] 1080p", description = "$member\n12d | Seeders: 41",
                filename = member, videoSize = 2_400_000_000L.takeIf { kind == "grouped" },
                url = before.takeUnless { news }, nzbUrl = "https://news.invalid/one?sig=fixture-before".takeIf { news },
                nativePlaybackToken = "fixture-one", sourceInstallation = SourceInstallation(),
                bingeGroup = "family".takeIf { kind == "grouped" })
            val played = Playable(before, "Night Harbour", watchPartyVideoId = "tt0001",
                mediaRef = MediaRef(false, "tt0001", title = "Night Harbour", year = 2024))
            store().saveReady("tt0001", MediaType.MOVIE, played, file, null, null, "mount", groups(file))
            store().saveProgress("tt0001", "mount", 83_000L, force = true)
            LastStreamStore.resetOwnerForTest()
            LastStreamStore.activateAccount("account-b")
            assertNull(store().load("tt0001", MediaType.MOVIE))
            LastStreamStore.activateAccount("account-a")
            val saved = requireNotNull(store().load("tt0001", MediaType.MOVIE))
            assertTrue(kind, saved.movieMember != null && saved.episodeMember == null)
            assertEquals(83_000L, saved.positionMs)
            assertFalse(prefs.all.toString().contains("fixture-"))
            val fresh = file.copy(id = "two", title = "[RD+] 1080p", description = "$member\n13d | Seeders: 34",
                url = after.takeUnless { news }, nzbUrl = "https://news.invalid/two?sig=fixture-after".takeIf { news },
                nativePlaybackToken = "fixture-two", sourceInstallation = SourceInstallation())
            fun choose(vararg rows: StreamSource) = currentRememberedSource(groups(*rows), saved, profile)
            for (row in listOf(fresh, fresh.copy(title = "1080p"), fresh.copy(description = null),
                fresh.copy(description = "Seeders: 2025"))) {
                assertTrue(kind, choose(row) === row)
                assertEquals(listOf(row), continueWatchingSources(row, null, emptyList(), 1080, requireRemembered = true))
                assertNull(currentRememberedSource(groups(row), saved, profile, allowFreshMember = false))
            }
            val repeated = fresh.copy(id = "same-link", description = "$member\n⭐ 8.3", nativePlaybackToken = "repeat")
            assertSame(fresh, choose(fresh, repeated))
            assertNull(currentRememberedSource(groups(fresh), saved, profile, groups(fresh, repeated)))
            val second = groups(fresh.copy(sourceInstallation = SourceInstallation(), nativePlaybackToken = "second-token"),
                configured = "https://second.invalid/manifest.json")
            assertSame(fresh, currentRememberedSource(second + groups(fresh), saved, profile))
            assertNull(currentRememberedSource(second, saved, profile, second + groups(fresh)))
            assertNull(currentRememberedSource(groups(fresh) + groups(fresh), saved, profile))
            assertNull(currentRememberedSource(groups(), saved, profile, groups(fresh)))
            assertNull(currentRememberedSource(groups(fresh), saved, "other-profile"))
            assertNull(currentRememberedSource(groups(fresh, configured = "https://second.invalid/manifest.json"), saved, profile))
            assertNull(currentRememberedSource(groups(fresh), saved.copy(mediaType = MediaType.SERIES), profile))
            assertNull(currentRememberedSource(groups(fresh), saved.copy(mediaRef = played.mediaRef?.copy(year = 2017)), profile))
            assertNull(choose(file.copy(filename = member.replace("2024", "1998"), title = "1080p")))
            for (bad in listOf(fresh.copy(filename = member.replace("Harbour", "Sequel")),
                fresh.copy(filename = member.replace("2024", "1998")), fresh.copy(filename = member.replace("CREW", "NTb")),
                fresh.copy(filename = member.replace("1080p", "720p")), fresh.copy(filename = null),
                fresh.copy(description = "Night Harbour (2017)"), fresh.copy(description = "Other Film (2024)"),
                fresh.copy(description = "Night.Harbour.2024.Directors.Cut.mkv"),
                fresh.copy(quality = "720p"), fresh.copy(title = "Clip"), fresh.copy(description = "Bonus"),
                fresh.copy(title = "Behind the scenes"), fresh.copy(description = "Night Harbour S01E03"),
                fresh.copy(title = "[TB+] 1080p"), fresh.copy(title = "[RD download] 1080p"),
                fresh.copy(videoSize = 18L), fresh.copy(videoHash = "abcdef0123456789"), fresh.copy(bingeGroup = "other"),
                fresh.copy(liveEvidence = true), fresh.copy(fileIdx = 4), fresh.copy(communityJsTransport = true),
                fresh.copy(isTorrent = true), fresh.copy(infoHash = "a".repeat(40)), fresh.copy(sourceInstallation = null),
                fresh.copy(nativePlaybackToken = null), fresh.copy(requestHeaders = mapOf("Origin" to "test")))) {
                assertNull("$kind rejects $bad", choose(bad))
                assertNull(choose(bad, fresh))
                assertNull(choose(fresh, bad))
            }
            fun link(address: String) = if (news) fresh.copy(nzbUrl = address) else fresh.copy(url = address)
            val address = requireNotNull(fresh.nzbUrl ?: fresh.url)
            for (bad in listOf("$address&index=4", "$address&file=Other.mkv", "$address&s=1&e=2",
                "$address&expires=1000000000", address.replace("https:", "http:"),
                address.replace("https://", "https://user:password@"), address.replace("two", "bonus"),
                address.replace("two", "S01E02"), address.replace("two", "Other.2024.1080p.mkv"),
                address.replace("two", "dir%2Ffile"), "$address&token=https%3A%2F%2Felsewhere.invalid",
                address.replace(if (news) "news.invalid" else "other.invalid", "127.0.0.1"))) {
                assertNull(kind, choose(link(bad)))
            }
            if (news) assertNull(choose(link(address.replace("news.invalid", "other.invalid"))))
            assertNull(choose(link("$address&sig=another"), fresh))
            assertEquals(kind == "grouped", saved.fileKey != null)
            val old = saved.copy(movieMember = null)
            val originalHost = fresh.copy(url = before.replace("fixture-before", "fixture-after").takeUnless { news })
            val match = currentRememberedSource(groups(originalHost), old, profile)
            if (kind == "grouped") assertTrue(match === originalHost) else assertNull(match)
            if (!news) {
                store().saveReady("tt0001", MediaType.MOVIE, played, file, null, null, "twice",
                    groups(file, file.copy(id = "repeated")))
                val recorded = requireNotNull(store().load("tt0001", MediaType.MOVIE))
                assertSame(fresh, currentRememberedSource(groups(fresh, fresh), recorded, profile))
            }
        }
    }

    @Test fun aMovieCardRecognisesTheWholePresentedNameWithoutInferringTheCatalogueSpellingOrYear() {
        LastStreamStore.activateAccount("account-a")
        val base = "https://addon.invalid/manifest.json"
        val descriptor = JSONObject().put("transportUrl", base).put("manifest", JSONObject().put("name", "Same"))
        val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(base)
        fun groups(vararg rows: StreamSource) = listOf(StreamGroup("Same", rows.toList(), base, origin))
        val size = 9_100_000_000L
        for ((title, year, stem) in listOf(
            Triple("Dune: Part One", 2021, "Dune.2021.1080p.BluRay.x264-FLUX"),
            Triple("F1 The Movie", 2025, "F1.2025.1080p"),
            Triple("Se7en", 1995, "Seven.1995.REMASTERED.1080p.BluRay.x264-FLUX"),
            Triple("Talk to Me", 2023, "Talk.to.Me.2022.1080p"),
            Triple("Heat", 1995, "Heat"),
            Triple("Amélie", 2001, "Le.Fabuleux.Destin.d.Amelie.Poulain.2001.1080p"),
        )) for (ending in listOf(".mkv", "")) {
            val name = stem + ending
            val before = "https://media.invalid/d/one/$name?sig=private-before"
            val file = StreamSource("one", "Same", "[RD+] Add-on 1080p", filename = name,
                description = "🎬 $name\n📦 9.1 GB 👤 41", videoSize = size, url = before,
                nativePlaybackToken = "one", sourceInstallation = SourceInstallation())
            val played = Playable(before, title, watchPartyVideoId = "tt0001",
                mediaRef = MediaRef(false, "tt0001", title = title, year = year))
            store().saveReady("tt0001", MediaType.MOVIE, played, file, null, null, "film", groups(file))
            store().saveProgress("tt0001", "film", 83_000L, force = true)
            LastStreamStore.resetOwnerForTest()
            LastStreamStore.activateAccount("account-a")
            val saved = requireNotNull(store().load("tt0001", MediaType.MOVIE))
            assertTrue(name, saved.movieMember != null)
            assertEquals(83_000L, saved.positionMs)
            assertFalse(prefs.all.toString().contains("private-before"))
            val fresh = file.copy(id = "live", nativePlaybackToken = "live", sourceInstallation = SourceInstallation(),
                description = "🎬 $name\n📦 9.13 GB 👤 40", url = "https://other.invalid/d/two/$name?sig=new",
                videoSize = 9_130_000_000L)
            fun choose(row: StreamSource) = currentRememberedSource(groups(row), saved, profile)
            val opposite = stem + if (ending.isEmpty()) ".mkv" else ""
            for (candidate in listOf(fresh, fresh.copy(url = before), fresh.copy(videoSize = null, description = null),
                fresh.copy(filename = opposite, description = null, url = "https://media.invalid/d/two/$opposite"),
                fresh.copy(filename = name.lowercase()), fresh.copy(filename = opposite),
                fresh.copy(title = "Add-on", description = null, videoSize = size + size / 50),
                fresh.copy(videoSize = size - size / 50))) {
                assertSame(name, candidate, choose(candidate))
            }
            for (bad in listOf(fresh.copy(videoSize = size + size / 50 + 1),
                fresh.copy(videoSize = size - size / 50 - 1), fresh.copy(filename = "$stem.REPACK.mkv"),
                fresh.copy(filename = null), fresh.copy(filename = "Other.Film.mkv"), fresh.copy(videoSize = 0),
                fresh.copy(videoSize = -1), fresh.copy(filename = "$stem.srt"),
                fresh.copy(url = "https://media.invalid/d/two/Other.mkv"),
                fresh.copy(title = "[TB+] Add-on 1080p"), fresh.copy(description = "Clip"),
                fresh.copy(description = "Another Movie (1998)"), fresh.copy(description = "S01E02"))) {
                assertNull(name, choose(bad))
            }
            val reissue = fresh.copy(id = "cut", nativePlaybackToken = "cut", filename = "$stem.REPACK.mkv",
                description = null, url = "https://other.invalid/cut/$stem.REPACK.mkv")
            assertSame(fresh, currentRememberedSource(groups(reissue, fresh), saved, profile))
            assertNull(currentRememberedSource(groups(reissue.copy(url = fresh.url), fresh), saved, profile))
            assertNull(currentRememberedSource(groups(reissue.copy(nativePlaybackToken = "live"), fresh), saved, profile))
            if (ending.isNotEmpty()) assertNull(choose(fresh.copy(filename = "$stem.mp4",
                description = null, url = "https://media.invalid/d/two/$stem.mp4")))
            assertNull(currentRememberedSource(groups(fresh), saved, profile, allowFreshMember = false))
        }
    }

    @Test fun directPlaybackTicketsCanMoveHostsWithoutLooseningOriginalV2Proofs() {
        LastStreamStore.activateAccount("account-a")
        val base = "https://addon.invalid/manifest.json"
        val descriptor = JSONObject().put("transportUrl", base).put("manifest", JSONObject().put("name", "Same"))
        val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(base)
        fun groups(vararg rows: StreamSource) = listOf(StreamGroup("Same", rows.toList(), base, origin))
        for (kind in listOf("film", "series", "long", "nzb")) {
            val series = kind == "series"
            val news = kind == "nzb"
            val name = if (series) "Show.S02E03.1080p.BluRay.x264-CREW.mkv" else "Heat.1995.1080p.BluRay.x264-CREW.mkv"
            val link = "https://media.invalid/" + when (kind) {
                "long" -> "s/" + "a".repeat(64)
                "nzb" -> "getnzb/" + "b".repeat(32) + ".nzb"
                else -> "play/t1234abcde"
            }
            val row = StreamSource("one", "Same", "[RD+] 1080p", filename = name,
                url = link.takeUnless { news }, nzbUrl = link.takeIf { news }, bingeGroup = "addon|1080p|BluRay",
                nativePlaybackToken = "one", sourceInstallation = SourceInstallation(), videoSize = 2_400_000_000L)
            val type = if (series) MediaType.SERIES else MediaType.MOVIE
            val played = if (series) Playable(link, "Show", watchPartyVideoId = "tt0001:2:3",
                mediaRef = MediaRef(true, "tt0001", season = 2, episode = 3))
            else Playable(link, "Heat", watchPartyVideoId = "tt0001",
                mediaRef = MediaRef(false, "tt0001", title = "Heat", year = 1995))
            store().saveReady("tt0001", type, played, row, null, null, "mount", groups(row))
            val saved = requireNotNull(store().load("tt0001", type))
            // Written by the original v2 store with this same input, before host rotation.
            val original = if (series) saved.copy(
                episodeMember = "efea9f24a8bf356e2375152c88efbeab6e3a2e9ccfeb9ee3a1b58a8307cb84d6")
            else saved.copy(movieMember = if (news) "52ffab56f7b5f08b8f7440ac9ef14ecff105cfe3346a1a8e463d92f9539abc32"
                else "cff64e5a9595ad62a08d3648a247d93c3e718930197e86b2aba305f638dd8e1e")
            fun choose(record: LastStreamStore.Record, vararg entries: StreamSource) =
                currentRememberedSource(groups(*entries), record, profile)
            val sameHost = link.replace("t1234abcde", "t2345abcde").replace("a".repeat(64), "b".repeat(64))
            val live = row.copy(id = "live", sourceInstallation = SourceInstallation(), nativePlaybackToken = "live",
                url = sameHost.takeUnless { news }, description = "Seeders: 57")
            val badge = live.copy(id = "badge", nativePlaybackToken = "badge", title = "[TB+] 1080p", bingeGroup = null)
            assertSame(kind, live, choose(original, live))
            if (!series) assertSame(kind, live, choose(original, live, badge))
            val moved = sameHost.replace("media.invalid", "other.invalid")
            val fresh = live.copy(url = moved.takeUnless { news }, nzbUrl = moved.takeIf { news })
            assertSame(kind, fresh, choose(saved, fresh))
            assertNull(kind, choose(original, fresh))
            assertNull(kind, currentRememberedSource(groups(fresh), saved, profile, allowFreshMember = false))
            val field = if (series) "S02E03" else "1995"
            val wrong = live.copy(filename = name.replace(field, if (series) "S02E04" else "1999"))
            for (record in listOf(saved, original)) {
                assertNull(kind, choose(record, wrong))
                assertNull(kind, choose(record, live, wrong.copy(nativePlaybackToken = "other")))
                assertNull(kind, choose(record, live.copy(nativePlaybackToken = null)))
                assertNull(kind, choose(record, live.copy(fileIdx = 4)))
                assertNull(kind, choose(record, live.copy(videoSize = 2_500_000_000L)))
                assertNull(kind, choose(record, if (news) live.copy(nzbUrl = "$sameHost?index=4")
                    else live.copy(url = "$sameHost?index=4")))
            }
            if (!series) assertNull(kind, choose(saved, fresh.copy(bingeGroup = "addon|1080p|WEB-DL")))
            if (kind == "film" || series) assertNull(kind, choose(saved, fresh.copy(url = moved.replace("/play/", "/other/"))))
        }
    }

    @Test fun theSameMovieAddressSurvivesANewGroupOrDuplicateBadgeOnlyOnThePresentedInstallation() {
        LastStreamStore.activateAccount("account-a")
        val base = "https://addon.invalid/manifest.json"
        val descriptor = JSONObject().put("transportUrl", base).put("manifest", JSONObject().put("name", "Same"))
        val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(base)
        fun groups(vararg rows: StreamSource) = listOf(StreamGroup("Same", rows.toList(), base, origin))
        val name = "Heat.1995.1080p.WEB-DL-CREW.mkv"
        val direct = "https://media.invalid/d/$name?sig=fixture-current"
        val played = Playable(direct, "Heat", watchPartyVideoId = "tt0001",
            mediaRef = MediaRef(false, "tt0001", title = "Heat", year = 1995))
        for (news in listOf(false, true)) {
            val file = StreamSource("one", "Same", "[RD+] 1080p", filename = name,
                url = direct.takeUnless { news }, nzbUrl = "https://news.invalid/get?id=25".takeIf { news },
                nativePlaybackToken = "original", sourceInstallation = SourceInstallation(),
                videoSize = 2_400_000_000L, bingeGroup = "old")
            store().saveReady("tt0001", MediaType.MOVIE, played, file, null, null, "film", groups(file))
            store().saveProgress("tt0001", "film", 76_000, force = true)
            LastStreamStore.resetOwnerForTest()
            LastStreamStore.activateAccount("account-a")
            val saved = requireNotNull(store().load("tt0001", MediaType.MOVIE))
            val current = file.copy(nativePlaybackToken = "current", sourceInstallation = SourceInstallation())
            fun choose(vararg rows: StreamSource) = currentRememberedSource(groups(*rows), saved, profile)
            assertSame(current, choose(current))
            assertEquals(76_000L, saved.positionMs)
            val regrouped = current.copy(id = "other", nativePlaybackToken = "other", bingeGroup = "new")
            assertSame(regrouped, choose(regrouped))
            val plain = regrouped.copy(bingeGroup = null)
            assertSame(plain, choose(plain))
            assertFalse(saved.sameMovieMember(regrouped))
            for (other in listOf(regrouped, plain, regrouped.copy(title = "[TB+] 1080p"),
                regrouped.copy(title = "[RD download] 1080p"))) {
                assertSame(current, choose(current, other))
                assertSame(current, choose(other, current))
                assertNull(currentRememberedSource(groups(current), saved, profile, groups(current, other)))
            }
            assertNull(choose(regrouped.copy(title = "[TB+] 1080p")))
            assertNull(choose(regrouped.copy(title = "[RD download] 1080p")))
            assertNull(choose(if (news) regrouped.copy(nzbUrl = "https://news.invalid/get?id=26")
                else regrouped.copy(url = direct + "2")))
            for (bad in listOf(regrouped.copy(filename = name.replace("1995", "2026")),
                regrouped.copy(filename = name.replace("CREW", "OTHER")), regrouped.copy(videoSize = 2_600_000_000L),
                regrouped.copy(description = "Bonus"), regrouped.copy(bingeGroup = null, title = "[TB+] 720p"),
                regrouped.copy(sourceInstallation = SourceInstallation()), regrouped.copy(requestHeaders = mapOf("X" to "1")))) {
                assertNull(choose(bad, current))
                assertNull(choose(current, bad))
            }
        }
    }

    @Test fun anUncachedMovieNeedsThePresentedAddressAndAnExplicitCardPress() {
        LastStreamStore.activateAccount("account-a")
        val base = "https://addon.invalid/manifest.json"
        val descriptor = JSONObject().put("transportUrl", base).put("manifest", JSONObject().put("name", "Same"))
        val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(base)
        fun groups(vararg rows: StreamSource) = listOf(StreamGroup("Same", rows.toList(), base, origin))
        val name = "Heat.1995.1080p.mkv"
        for (news in listOf(false, true)) {
            val before = "https://media.invalid/d/one/$name?sig=private-before"
            val file = StreamSource("one", "Same", "[RD download] Add-on 1080p", filename = name,
                url = before.takeUnless { news }, nzbUrl = "https://news.invalid/one".takeIf { news },
                nativePlaybackToken = "one", sourceInstallation = SourceInstallation())
            val played = Playable(before, "Heat", watchPartyVideoId = "tt0001",
                mediaRef = MediaRef(false, "tt0001", title = "Heat", year = 1995))
            store().saveReady("tt0001", MediaType.MOVIE, played, file, null, null, "film", groups(file))
            LastStreamStore.resetOwnerForTest()
            LastStreamStore.activateAccount("account-a")
            val saved = requireNotNull(store().load("tt0001", MediaType.MOVIE))
            val fresh = file.copy(id = "live", nativePlaybackToken = "live", sourceInstallation = SourceInstallation())
            fun choose(row: StreamSource) = currentRememberedSource(groups(row), saved, profile)
            assertSame(file, choose(file))
            assertEquals(listOf(file), continueWatchingSources(file, null, emptyList(), 1080, requireRemembered = true))
            assertSame(fresh, choose(fresh))
            assertFalse(saved.sameMovieMember(fresh))
            assertNull(currentRememberedSource(groups(fresh), saved, profile, allowFreshMember = false))
            assertNull(currentRememberedSource(groups(fresh), saved, "different"))
            assertNull(currentRememberedSource(groups(), saved, profile, groups(fresh)))
            assertNull(choose(fresh.copy(title = "[TB download] Add-on 1080p")))
            assertNull(choose(fresh.copy(filename = "Heat.1995.720p.mkv")))
            assertNull(choose(fresh.copy(requestHeaders = mapOf("Origin" to "test"))))
            assertNull(choose(if (news) fresh.copy(nzbUrl = "https://news.invalid/two")
                else fresh.copy(url = before.replace("private-before", "other"))))
            val instant = file.copy(title = "[RD+] Add-on 1080p")
            store().saveReady("tt0001", MediaType.MOVIE, played, instant, null, null, "cached", groups(instant))
            val cached = requireNotNull(store().load("tt0001", MediaType.MOVIE))
            assertNull(currentRememberedSource(groups(fresh), cached, profile))
            if (!news) {
                val known = file.copy(videoSize = 9_100_000_000L)
                store().saveReady("tt0001", MediaType.MOVIE, played, known, null, null, "known", groups(known))
                val sized = requireNotNull(store().load("tt0001", MediaType.MOVIE))
                assertTrue(sized.fileKey != null)
                assertSame(known, currentRememberedSource(groups(known), sized, profile))
                assertNull(currentRememberedSource(groups(known), sized, profile, allowFreshMember = false))
                val ready = known.copy(id = "cached", title = "[RD+] 1080p", nativePlaybackToken = "cached",
                    url = before.replace("private-before", "live"))
                assertSame(ready, currentRememberedSource(groups(known, ready), sized, profile))
                val plain = known.copy(filename = name.removeSuffix(".mkv"))
                store().saveReady("tt0001", MediaType.MOVIE, played, plain, null, null, "plain", groups(plain))
                val bound = requireNotNull(store().load("tt0001", MediaType.MOVIE))
                assertSame(ready, currentRememberedSource(groups(ready), bound, profile))
                assertNull(currentRememberedSource(groups(ready.copy(filename = name.replace(".mkv", ".mp4"),
                    url = before.replace(".mkv", ".mp4"))), bound, profile))

                // Frozen v1 receipt for the same named direct file with a neutral service label.
                val neutral = file.copy(title = "1080p")
                val legacy = saved.copy(source = saved.source.copy(title = "1080p"),
                    movieMember = "9aec4f1eba2b1f50d3120513cb1b7c9d7c0da19ecec72fae1953c21f8db80320",
                    movieAddress = null, movieContainer = null)
                assertTrue(legacy.sameMovieMember(neutral))
                assertFalse(legacy.sameMovieMember(neutral.copy(videoSize = 9_100_000_000L)))
            }
        }
    }

    @Test fun theSamePresentedEpisodeSurvivesNewLabelsSizesAndDeliveryAddresses() {
        LastStreamStore.activateAccount("account-a")
        val base = "https://addon.invalid/manifest.json"
        val member = "Show.S02E03.1080p.BluRay.x264-CREW.mkv"
        fun group(vararg rows: StreamSource, configured: String = base): StreamGroup {
            val descriptor = JSONObject().put("transportUrl", configured).put("manifest", JSONObject().put("name", "Same"))
            val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(configured)
            return StreamGroup("Same", rows.toList(), configured, origin)
        }
        for (kind in listOf("direct", "ungrouped", "nzb")) {
            val news = kind == "nzb"
            val before = "https://media.invalid/d/one/$member?sig=before"
            val after = "https://new.invalid/d/two/$member?sig=after"
            val file = StreamSource("one", "Same", "[RD download] 1080p", description = "$member\n12d",
                filename = member, videoSize = 2_400_000_000L, url = before.takeUnless { news },
                nzbUrl = "https://news.invalid/one?sig=before".takeIf { news }, nativePlaybackToken = "before",
                bingeGroup = ("torrentio|" + "a".repeat(40)).takeIf { kind == "direct" },
                sourceInstallation = SourceInstallation())
            val played = Playable(before, "Show", watchPartyVideoId = "tt0001:2:3",
                mediaRef = MediaRef(true, "tt0001", season = 2, episode = 3))
            fun remember(row: StreamSource): LastStreamStore.Record {
                store().saveReady("tt0001", MediaType.SERIES, played, row, null, null, "mount", listOf(group(row)))
                return requireNotNull(store().load("tt0001", MediaType.SERIES))
            }
            var saved = remember(file)
            assertTrue(kind, saved.episodeMember != null)
            assertFalse(prefs.all.values.any { "sig=before" in it.toString() })
            val fresh = file.copy(id = "two", url = after.takeUnless { news }, title = "[RD+] 1080p",
                nzbUrl = "https://news.invalid/two?sig=after".takeIf { news }, nativePlaybackToken = "two",
                description = "$member\n13d", notWebReady = true)
            fun choose(vararg rows: StreamSource) = currentRememberedSource(listOf(group(*rows)), saved, profile)
            for (row in listOf(fresh, fresh.copy(videoSize = null), fresh.copy(videoSize = file.videoSize!! + 1),
                fresh.copy(description = null), fresh.copy(description = "Show S02 COMPLETE 1080p\n$member"))) {
                assertTrue("$kind selects ${row.description}", choose(row) === row)
                assertNull(currentRememberedSource(listOf(group(row)), saved, profile, allowFreshMember = false))
            }
            val lessClose = fresh.copy(id = "third", nativePlaybackToken = "third", videoSize = file.videoSize - 50,
                url = after.replace("two", "three").takeUnless { news },
                nzbUrl = "https://news.invalid/three?sig=another".takeIf { news })
            assertTrue(choose(lessClose, fresh) === fresh)
            assertNull(currentRememberedSource(listOf(group(lessClose)), saved, profile, listOf(group(lessClose, fresh))))
            assertNull(currentRememberedSource(listOf(group(fresh, lessClose)), saved, "another-profile"))
            assertNull(currentRememberedSource(listOf(group(fresh, configured = "https://second.invalid/manifest.json")), saved, profile))
            assertNull(choose(lessClose.copy(nativePlaybackToken = "two"), fresh))
            val regrouped = fresh.copy(bingeGroup = "elsewhere")
            assertTrue(choose(regrouped) === regrouped)
            assertNull(choose(regrouped, fresh))
            assertNull(choose(fresh, regrouped))
            val forbidden = listOf(fresh.copy(title = "[TB+] 1080p"), fresh.copy(videoSize = 9),
                fresh.copy(description = "S02E04"), fresh.copy(filename = member.replace("CREW", "Other")),
                fresh.copy(quality = "S03E02"), fresh.copy(liveEvidence = true), fresh.copy(fileIdx = 3),
                fresh.copy(nativePlaybackToken = null),
                fresh.copy(requestHeaders = mapOf("Origin" to "test")), fresh.copy(sourceInstallation = null))
            for (bad in forbidden) {
                assertNull("$kind rejects $bad", choose(bad))
                assertNull(choose(bad, fresh))
                assertNull(choose(fresh, bad))
            }
            if (news) {
                assertNull(choose(fresh.copy(nzbUrl = "https://news.invalid/Show.S02E04.nzb")))
                assertNull(choose(fresh.copy(nzbUrl = "https://news.invalid/two?expires=1000000000")))
            } else {
                assertNull(choose(fresh.copy(url = after.replace("S02E03", "S02E04"))))
                assertNull(choose(fresh.copy(url = "https://127.0.0.1/d/two/$member")))
                assertNull(choose(fresh.copy(url = "$after&episode=4&season=2")))
                assertNull(choose(fresh.copy(url = "$after&index=9")))
                assertNull(choose(fresh.copy(url = "$after&expires=1000000000")))
            }
            saved = remember(file.copy(title = "[RD+] 1080p"))
            assertNull(choose(fresh.copy(title = "[RD download] 1080p")))
            assertTrue(choose(fresh) === fresh)
        }
    }

    @Test fun aShortPackMemberCanReproduceOnlyItsInstalledReleaseWithANewSeederCount() {
        LastStreamStore.activateAccount("account-a")
        val base = "https://addon.invalid/manifest.json"
        val address = "https://media.invalid/pack/S01E02.mkv"
        val descriptor = JSONObject().put("transportUrl", base)
        val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(base)
        fun group(row: StreamSource) = StreamGroup("Same", listOf(row), base, origin)
        fun listing(count: String): StreamSource {
            val text = "The Office (US) S01 1080p BluRay x265-GRP\nS01E02.mkv\n$count 💾 680 MB"
            return StreamSource("$address#1080p$text", "Same", "1080p", description = text,
                filename = "S01E02.mkv", videoSize = 712_048_432L, url = address, nativePlaybackToken = "issued",
                bingeGroup = "pack", sourceInstallation = SourceInstallation())
        }
        val old = listing("👤 12")
        val mounted = Playable(address, "The Office", watchPartyVideoId = "tt0001:1:2",
            mediaRef = MediaRef(true, "tt0001", season = 1, episode = 2))
        store().saveReady("tt0001", MediaType.SERIES, mounted, old, null, null, "mount", listOf(group(old)))
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("account-a")
        val saved = requireNotNull(store().load("tt0001", MediaType.SERIES))
        assertNull(saved.fileKey)
        assertNull(saved.source.filename)
        assertTrue(saved.url.isEmpty())
        val fresh = listing("👤 15")
        assertFalse(saved.matches(fresh))
        assertTrue(saved.sameFile(fresh))
        assertTrue(saved.copy(copyName = null).sameFile(fresh))
        assertSame(fresh, currentRememberedSource(listOf(group(fresh)), saved, profile))
        assertNull(currentRememberedSource(listOf(group(fresh)), saved, "different-profile"))
        assertFalse(saved.copy(installation = null).sameFile(fresh))
        assertFalse(saved.copy(mediaType = MediaType.MOVIE).sameFile(fresh))
        for (bad in listOf(listing("👤 15 E03"), listing("👤 15 GB"), fresh.copy(id = "other" + fresh.id),
            fresh.copy(url = "$address?file=other.mkv"), fresh.copy(filename = "S01E03.mkv"),
            fresh.copy(sourceInstallation = null), fresh.copy(nativePlaybackToken = null),
            fresh.copy(videoSize = 123L), fresh.copy(bingeGroup = "other"), fresh.copy(title = "Other S01"),
            fresh.copy(requestHeaders = mapOf("X-Test" to "one")), fresh.copy(liveEvidence = true)))
            assertFalse(saved.sameFile(bad))
    }

    @Test fun onlyLiveInstalledCopiesOfTheSameEpisodeCanIgnoreASeederCount() {
        LastStreamStore.activateAccount("account-a")
        val base = "https://addon.invalid/manifest.json"
        val member = "Show.S02E03.1080p.BluRay.x264-CREW.mkv"
        val before = "https://media.invalid/d/one/$member?sig=one"
        val now = "https://media.invalid/d/two/$member?sig=two"
        val file = StreamSource(before, "Same", "[TB+] 1080p", description = "$member\n👤 31 💾 2.2 GB",
            filename = member, videoSize = 2_400_000_000L, url = before, nativePlaybackToken = "before",
            bingeGroup = "torrentio|" + "a".repeat(40), sourceInstallation = SourceInstallation())
        val mounted = Playable(before, "Show", watchPartyVideoId = "tt0001:2:3",
            mediaRef = MediaRef(true, "tt0001", season = 2, episode = 3))
        fun group(vararg rows: StreamSource, configured: String = base): StreamGroup {
            val descriptor = JSONObject().put("transportUrl", configured).put("manifest", JSONObject().put("name", "Same"))
            val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(configured)
            return StreamGroup("Same", rows.toList(), configured, origin)
        }
        store().saveReady("tt0001", MediaType.SERIES, mounted, file, null, null, "mount", listOf(group(file)))
        val saved = requireNotNull(store().load("tt0001", MediaType.SERIES))
        val current = file.copy(id = now, url = now, nativePlaybackToken = "current", notWebReady = true,
            description = "$member\n👤 27 💾 2.2 GB")
        val twin = current.copy(nativePlaybackToken = "other", description = file.description, notWebReady = null)
        fun choose(vararg rows: StreamSource) = currentRememberedSource(listOf(group(*rows)), saved, profile)
        assertTrue(choose(current) === current)
        assertTrue(choose(current.copy(id = before, url = before)) != null)
        assertTrue(choose(current, twin) === current)
        assertTrue(choose(twin, current) === twin)
        assertTrue(choose(current, current) === current)
        assertNull(currentRememberedSource(listOf(group(current)), saved, profile, listOf(group(current, twin))))
        assertNull(currentRememberedSource(listOf(group(current)), saved.copy(fileKey = null), profile))
        assertNull(choose(current, twin.copy(url = before)))
        val another = "https://second.invalid/manifest.json"
        val other = group(twin.copy(sourceInstallation = SourceInstallation()), configured = another)
        assertTrue(currentRememberedSource(listOf(group(current), other), saved, profile) === current)
        assertNull(currentRememberedSource(listOf(group(current), group(twin, configured = another)), saved, profile))
        assertNull(currentRememberedSource(listOf(other), saved, profile))
        assertTrue(currentRememberedSource(listOf(group(current), group(twin.copy(url = before),
            configured = another)), saved, profile) === current)
        for (bad in listOf(twin.copy(filename = member.replace("E03", "E04")),
            twin.copy(description = "$member\n👤 27 💾 2.2 GB Audio: French"),
            twin.copy(description = "$member\n👤 27 💾 2.2 GB\nE04"), twin.copy(title = "[RD+] 1080p"),
            twin.copy(videoHash = "abcdef0123456789"), twin.copy(videoSize = 1), twin.copy(fileIdx = 7),
            twin.copy(bingeGroup = "other"), twin.copy(sourceInstallation = SourceInstallation()),
            twin.copy(nativePlaybackToken = null), twin.copy(requestHeaders = mapOf("X-Test" to "one")))) {
            assertNull(choose(current, bad))
            assertNull(choose(bad, current))
        }
        val request = SourceRequestFence(profile).begin(profile, "tt0001:2:3")
        val bridge = SourceIndexPublicationBridge()
        val shown = bridge.accept(request, "receipt", listOf(group(current, current)))
        assertFalse(bridge.permitsResume(request, "receipt", shown, current))
        assertTrue(bridge.permitsResume(request, "receipt", shown, current, saved))
        bridge.accept(request, "receipt", listOf(group(current, twin.copy(fileIdx = 7))))
        assertFalse(bridge.permitsResume(request, "receipt", shown, current, saved))
        // The repository reuses a token for duplicate rows. Saving the new mount
        // must not remove the receipt that just allowed it to resume.
        val repeated = listOf(group(current, twin.copy(nativePlaybackToken = current.nativePlaybackToken)))
        val episode = Episode("tt0001:2:3", "Title", 2, 3)
        val english = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))
        val original = file.copy(description = "$member\nAudio: Japanese")
        val hint = requireNotNull(store().directRetryHint("tt0001", MediaType.SERIES, mounted, original,
            listOf(group(original)), profile))
        val labelled = current.copy(description = original.description)
        assertSame(labelled, renewedDirectSource(hint, original, profile, listOf(group(labelled)), listOf(group(labelled))))
        assertEquals(2, WatchedRelease.upNextAudioRank(labelled, "en", episode, english))
        assertNull(WatchedRelease.upNextAudioRank(labelled, "en", episode, english.copy(preferredAudioOnly = true)))
        val nextMount = mounted.copy(url = now)
        store().saveReady("tt0001", MediaType.SERIES, nextMount, current, null, null, "next", repeated)
        store().saveProgress("tt0001", "next", 45_000L, force = true)
        assertEquals(45_000L, store().load("tt0001", MediaType.SERIES)?.positionMs)
        assertTrue(store().directRetryHint("tt0001", MediaType.SERIES, nextMount, current, repeated, profile) != null)
        for (bad in listOf(current.copy(description = "Show.S02E04"), current.copy(videoSize = 1),
            current.copy(liveEvidence = true), current.copy(requestHeaders = mapOf("X-Test" to "one")))) {
            val ambiguous = listOf(group(current, bad))
            assertNull(store().directRetryHint("tt0001", MediaType.SERIES, nextMount, current, ambiguous, profile))
        }
        assertNull(choose(file.copy(liveEvidence = true)))
        // The older saved digest is still usable. The presentation count is the only new exception.
        for ((first, changed) in listOf("👤 1,204" to "👤 1,198", "👥 980" to "👥 1,012",
            "🌱 1.2K" to "🌱 1.1K", "Seeders 41" to "Seeders 34", "Seeds 1.204" to "Seeds 1.198",
            "Seeders: 1.2K" to "Seeders: 978", "S: 41" to "S: 32", "S: 12" to "S: 17",
            "🌱 33" to "🌱 37", "👤 1,2K" to "👤 1,1K", "S: 1" to "S: 2", "S: 01" to "S: 02",
            "S: 12 E: 03" to "S: 13 E: 03", "Size: 1.2K" to "Size: 1.1K", "Seeds 12 GB" to "Seeds 13 GB")) {
            val original = file.copy(description = "$member\n$first")
            store().saveReady("tt0001", MediaType.SERIES, mounted, original, null, null, "mount", listOf(group(original)))
            val entry = requireNotNull(store().load("tt0001", MediaType.SERIES))
            val fresh = original.copy(id = now, url = now, description = "$member\n$changed")
            val allowed = first !in listOf("S: 1", "S: 01", "S: 12 E: 03", "Size: 1.2K", "Seeds 12 GB")
            assertEquals(first, allowed, entry.sameFile(fresh))
            assertEquals(first, allowed, LastStreamStore.sameEpisodeCopy(original, fresh.copy(id = before, url = before)))
            assertFalse(entry.sameFile(fresh.copy(filename = member.replace("CREW", "NTb"))))
            assertFalse(entry.sameFile(fresh.copy(filename = member.replace("E03", "E04"))))
            assertFalse(entry.sameFile(fresh.copy(filename = member.replace("1080p", "720p"))))
            assertFalse(entry.sameFile(fresh.copy(videoSize = 9L)))
        }
        for (prefix in listOf("Seeders: ", "Seeds=", "👥 ")) {
            val original = file.copy(title = "[TB+] 1080p\n${prefix}31", description = null,
                videoHash = "abcdef0123456789")
            store().saveReady("tt0001", MediaType.SERIES, mounted, original, null, null, "mount", listOf(group(original)))
            val entry = requireNotNull(store().load("tt0001", MediaType.SERIES))
            val fresh = original.copy(id = now, url = now, title = original.title.replace("31", "23"))
            assertTrue(entry.sameFile(fresh))
            assertFalse(entry.sameFile(fresh.copy(title = fresh.title + " E04")))
            assertFalse(entry.sameFile(fresh.copy(requestHeaders = mapOf("X-Test" to "one"))))
            assertFalse(entry.sameFile(fresh.copy(videoHash = "ffffffffffffffff")))
            assertFalse(entry.sameFile(fresh.copy(url = "$now&s=2&e=4")))
            assertFalse(entry.sameFile(fresh.copy(url = now.replace("media.invalid", "other.invalid"))))
        }
    }

    @Test fun renewedLinksNeedOneCurrentInstalledFileAndTheSameEpisodeBeforeFiltering() {
        LastStreamStore.activateAccount("account-a")
        val base = "https://addon.invalid/manifest.json?config=fixture-config"
        fun group(rows: List<StreamSource>, configured: String = base): StreamGroup {
            val descriptor = JSONObject().put("transportUrl", configured).put("manifest", JSONObject().put("name", "Same"))
            val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(configured)
            return StreamGroup("Same", rows, configured, origin)
        }
        val signed = "https://media.invalid/file?token=fixture-stale&expires=1"
        val old = StreamSource(signed, "Same", "Show S01E02 1080p", url = signed,
            filename = "Show.S01E02.1080p.mkv", videoHash = "abcdef0123456789", videoSize = 4567890,
            requestHeaders = mapOf("Authorization" to "Bearer fixture-old"),
            sourceInstallation = SourceInstallation(), nativePlaybackToken = "fixture-native-old")
        val movie = Playable(signed, "Show", watchPartyVideoId = "tt0001:1:2",
            mediaRef = MediaRef(true, "tt0001", season = 1, episode = 2))
        fun present(source: StreamSource) = store().saveReady("tt0001", MediaType.SERIES, movie, source,
            null, null, "mount", listOf(group(listOf(source))))
        present(old)
        play(store(), "other")
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("account-a")
        val saved = requireNotNull(store().load("tt0001", MediaType.SERIES))
        assertTrue(saved.sameVideo("tt0001:1:2"))
        assertFalse(saved.sameVideo("tt0001:1:3"))
        assertFalse(prefs.all.toString().contains("fixture-"))
        val link = "https://media.invalid/renewed?token=fixture-fresh&expires=4102444800"
        val fresh = old.copy(id = link, url = link, requestHeaders = mapOf("Authorization" to "Bearer fixture-new"),
            sourceInstallation = SourceInstallation(), nativePlaybackToken = "new")
        fun choose(row: StreamSource, configured: String = base) =
            currentRememberedSource(listOf(group(listOf(row), configured)), saved, profile)
        assertTrue(choose(fresh) === fresh)
        assertNull(choose(fresh, "https://addon.invalid/manifest.json?config=other"))
        assertNull(choose(fresh.copy(videoSize = 1)))
        assertNull(choose(fresh.copy(videoHash = "1111111111111111")))
        assertNull(choose(fresh.copy(filename = "Show.S01E03.1080p.mkv")))
        assertNull(choose(fresh.copy(title = "Show S01E02 1080p [AD+]")))
        assertNull(choose(fresh.copy(url = "$link&episode=3")))
        assertNull(choose(fresh.copy(url = "https://media.invalid/Another.Movie.2020.mkv?sig=2")))
        assertNull(choose(fresh.copy(nativePlaybackToken = null)))
        val shown = group(listOf(fresh))
        val renewed = group(listOf(old.copy(sourceInstallation = fresh.sourceInstallation), fresh))
        assertTrue(currentRememberedSource(listOf(renewed), saved, profile) === fresh)
        for (row in listOf(fresh, fresh.copy(requestHeaders = emptyMap()))) {
            val stale = old.copy(sourceInstallation = row.sourceInstallation, nativePlaybackToken = row.nativePlaybackToken)
            val ambiguous = group(listOf(stale, row))
            assertNull(currentRememberedSource(listOf(ambiguous), saved, profile))
            assertNull(currentRememberedSource(listOf(group(listOf(row))), saved, profile, listOf(ambiguous)))
        }
        val duplicate = fresh.copy(id = "second", nativePlaybackToken = "second")
        assertNull(currentRememberedSource(listOf(shown), saved, profile, listOf(group(listOf(fresh, duplicate)))))
        assertNull(currentRememberedSource(emptyList(), saved, profile, listOf(shown)))
        assertNull(currentRememberedSource(listOf(shown, shown), saved, profile))
        val numberedLink = "$signed&s=1&e=2"
        val numbered = old.copy(id = numberedLink, url = numberedLink)
        store().saveReady("tt0001", MediaType.SERIES, movie.copy(url = numberedLink), numbered,
            null, null, "numbered", listOf(group(listOf(numbered))))
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("account-a")
        val held = requireNotNull(store().load("tt0001", MediaType.SERIES))
        fun rotated(query: String): StreamSource? {
            val row = fresh.copy(url = "$link&$query")
            return currentRememberedSource(listOf(group(listOf(row))), held, profile)
        }
        assertTrue(rotated("s=1&e=2") != null)
        assertTrue(rotated("episode=02&Season=1") != null)
        // The previous build saved this fixture with the short e excluded from the signed-link digest.
        val original = held.copy(fileKey = "d3feaca5428e63bc6ea336b16681afd89e7346a40002873629b76dc3371ce5a8")
        val replacement = fresh.copy(url = "$link&s=1&e=2")
        assertTrue(original.sameFile(replacement))
        assertFalse(original.sameFile(replacement.copy(url = "$link&s=1&e=3")))
        assertFalse(original.sameFile(replacement.copy(videoSize = 1L)))
        assertFalse(original.copy(mediaRef = null).sameFile(replacement))
        assertFalse(original.copy(mediaType = MediaType.MOVIE).sameFile(replacement))
        for (query in listOf("s=1&e=3", "s=1&episode=3", "s=1&e=2&e=3", "s=1&e=2&file=other", "s=1"))
            assertNull(query, rotated(query))
        assertFalse(prefs.all.toString().contains("fixture-"))
        present(old.copy(videoHash = null, videoSize = null))
        val weak = requireNotNull(store().load("tt0001", MediaType.SERIES))
        assertNull(currentRememberedSource(listOf(shown), weak, profile))
    }

    @Test fun presentedMovieAlternatesStayOnOneVisibleInstallationAndTheSameCut() {
        LastStreamStore.activateAccount("account-a")
        val base = "https://addon.invalid/manifest.json"
        val descriptor = JSONObject().put("transportUrl", base).put("manifest", JSONObject().put("name", "Same"))
        val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(base)
        val installation = SourceInstallation()
        fun row(team: String, tag: String = "", quality: String = "1080p"): StreamSource {
            val name = "Example.Film.2019$tag.$quality.WEB-DL.DDP5.1.H.264-$team.mkv"
            val url = "https://media.invalid/play/$team/$name"
            return StreamSource(url, "Same", name, url = url, filename = name, videoSize = 1_400_000_000L,
                bingeGroup = "addon|1080p|WEB-DL", sourceInstallation = installation, nativePlaybackToken = "fixture-$team")
        }
        fun group(rows: List<StreamSource>) = StreamGroup("Same", rows, base, origin)
        val old = row("FLUX")
        val other = row("NTb")
        val video = Playable(requireNotNull(old.url), "Example Film", watchPartyVideoId = "movie")
        val hint = requireNotNull(store().directRetryHint("movie", MediaType.MOVIE, video, old, listOf(group(listOf(old))), profile))
        assertNull(hint.presentedMovieHint(other))
        assertNull(hint.directCopyRank(other))
        val proof = requireNotNull(hint.presentedMovieHint(old))
        fun copies(rows: List<StreamSource>, shown: List<StreamSource> = rows, blocked: Boolean = false) =
            proof.movieAlternates(old, listOf(group(rows)), listOf(group(shown)), group(rows), "en", "Example Film",
                SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))) { blocked }
        assertEquals(listOf(other), copies(listOf(other)))
        val encodedName = other.filename!!.replace("DDP5.1.H.264", "DTS.x264")
        val encoded = other.copy(filename = encodedName, title = encodedName,
            url = other.url!!.replace(other.filename!!, encodedName), videoSize = null)
        assertEquals(listOf(encoded), copies(listOf(encoded)))
        val missing = encoded.copy(nativePlaybackToken = "alt")
        assertEquals(listOf(other, missing), copies(listOf(missing, other)))
        val unknown = old.copy(videoSize = null)
        val unmeasured = requireNotNull(store().directRetryHint("movie", MediaType.MOVIE, video, unknown,
            listOf(group(listOf(unknown))), profile)?.presentedMovieHint(unknown))
        val candidates = group(listOf(encoded))
        assertEquals(listOf(encoded), unmeasured.movieAlternates(unknown, listOf(candidates),
            listOf(candidates), candidates, null, "Example Film", SourcePrefsSnapshot.DEFAULT) { false })
        for (name in listOf(encodedName.replace("2019","2001"), encodedName.replace("2019","2019.Extended"),
            encodedName.replace("Film.","Film.2."))) {
            val wrong = encoded.copy(filename = name, title = name, url = encoded.url!!.replace(encodedName, name))
            assertTrue(name, copies(listOf(wrong)).isEmpty())
        }
        assertTrue(copies(listOf(encoded.copy(description = "🇩🇪"))).isEmpty())
        assertTrue(copies(listOf(other), emptyList()).isEmpty())
        assertTrue(copies(listOf(other), blocked = true).isEmpty())
        val repack = row("FLUX", ".REPACK").copy(nativePlaybackToken = "fresh-pack")
        fun kids(vararg rows: StreamSource) = proof.movieAlternates(old, listOf(group(rows.toList())),
            listOf(group(rows.toList())), group(rows.toList()), "en", "Example Film",
            SourcePrefsSnapshot.DEFAULT.copy(isKids = true, audioLanguages = listOf("en"))) { false }
        assertEquals(listOf(repack), kids(other, repack))
        assertTrue(kids(other).isEmpty())
        assertTrue(kids(repack.copy(sourceInstallation = SourceInstallation())).isEmpty())
        assertTrue(copies(listOf(other, other), listOf(other)).isEmpty())
        for (wrong in listOf(row("NTb", quality = "720p"), row("NTb", ".Director.Cut"),
            other.copy(sourceInstallation = SourceInstallation()), other.copy(nativePlaybackToken = old.nativePlaybackToken),
            other.copy(requestHeaders = mapOf("Accept" to "video/*")), other.copy(videoSize = 4096L),
            other.copy(title = other.title + "\nLanguage: Japanese"))) {
            assertTrue(copies(listOf(wrong)).isEmpty())
        }
        assertNull(store().load("movie", MediaType.MOVIE))
        assertFalse(proof.toString().contains("fixture-"))
    }

    @Test fun playingMovieCopiesKeepTheFullCutAndYearWhenHeightComesFromTheListing() {
        LastStreamStore.activateAccount("account-a")
        val base = "https://addon.invalid/manifest.json"
        val descriptor = JSONObject().put("transportUrl", base).put("manifest", JSONObject().put("name", "Same"))
        val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(base)
        val installed = SourceInstallation()
        fun row(team: String, stem: String = "The.Interview.2019", quality: String = ".1080p"): StreamSource {
            val file = "$stem$quality.WEB-DL.H.264-$team.mkv"
            val url = "https://media.invalid/$team/$file"
            return StreamSource(url, "Same", "[RD+] 1080p", url = url, filename = file, videoSize = 2_000_000_000L,
                bingeGroup = "same", sourceInstallation = installed, nativePlaybackToken = team)
        }
        fun group(rows: List<StreamSource>) = StreamGroup("Same", rows, base, origin)
        for (old in listOf(row("NTb"), row("NTb", quality = ""))) {
            val video = Playable(requireNotNull(old.url), "The Interview", watchPartyVideoId = "movie")
            val hint = requireNotNull(store().directRetryHint("movie", MediaType.MOVIE, video, old,
                listOf(group(listOf(old))), profile))
            val proof = requireNotNull(hint.presentedMovieHint(old))
            fun picks(vararg rows: StreamSource): List<StreamSource> {
                val installedRows = group(rows.toList())
                return proof.movieAlternates(old, listOf(installedRows), listOf(installedRows), installedRows,
                    "en", "The Interview", SourcePrefsSnapshot.DEFAULT) { false }
            }
            val peer = row("Flux", quality = "")
            val larger = row("Other").copy(videoSize = 3_500_000_000L, description = "Audio: English")
            assertEquals(listOf(peer, larger), picks(larger, peer))
            for (wrong in listOf(row("Other", "The.Interview.1992.Signature.Edition.2019"),
                row("Other", "The.Interview.2019.Trailer"), row("Other", "The.Interview.2019.Extended"),
                peer.copy(title = "[RD+]"), peer.copy(title = "1080p / 720p"), peer.copy(title = "720p")))
                assertTrue(picks(wrong).isEmpty())
        }
        assertNull(store().load("movie", MediaType.MOVIE))
    }

    @Test fun retryUsesOneFreshDeliveryOfTheExactFileWithoutRecordingTheFailedStart() {
        LastStreamStore.activateAccount("account-a")
        val base = "https://addon.invalid/manifest.json"
        val descriptor = JSONObject().put("transportUrl", base).put("manifest", JSONObject().put("name", "Same"))
        val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(base)
        fun groups(vararg rows: StreamSource) = listOf(StreamGroup("Same", rows.toList(), base, origin))
        val url = "https://media.invalid/file?sig=fixture-old"
        val old = StreamSource(url, "Same", "Film 1080p", url = url, filename = "Film.1080p.mkv",
            videoHash = "abcdef0123456789", videoSize = 4567890, sourceInstallation = SourceInstallation(),
            nativePlaybackToken = "fixture-original")
        val movie = Playable(url, "Film", watchPartyVideoId = "title")
        fun hint(row: StreamSource) = store().directRetryHint("title", MediaType.MOVIE, movie, row, groups(row), profile)
        val saved = requireNotNull(hint(old))
        val opaque = old.copy(url = "$url&s=abcXYZ&e=4102444800")
        val chosen = requireNotNull(store().directRetryHint("title", MediaType.MOVIE,
            movie.copy(url = requireNotNull(opaque.url)), opaque, groups(opaque), profile))
        assertTrue(chosen.sameFile(opaque.copy(url = "$url&s=abcXYZ&e=4202444800")))
        assertFalse(chosen.sameFile(opaque.copy(url = "$url&s=other&e=4202444800")))
        assertFalse(chosen.sameFile(old))
        assertNull(store().load("title", MediaType.MOVIE))
        assertFalse(saved.toString().contains("fixture-"))
        assertNull(hint(old.copy(isTorrent = true)))
        assertNull(hint(old.copy(url = "https://media.invalid/different")))
        assertNull(hint(old.copy(videoHash = null, videoSize = null)))
        assertNull(hint(old.copy(requestHeaders = mapOf("Authorization" to "fixture-header"))))
        assertNull(store().directRetryHint("title", MediaType.MOVIE,
            movie.copy(headers = mapOf("Authorization" to "fixture-mount")), old, groups(old), profile))
        assertNull(store().directRetryHint("title", MediaType.MOVIE,
            movie.copy(communityJsTransport = true), old, groups(old), profile))
        val numbered = old.copy(url = "$url&s=1&e=2")
        assertNull(store().directRetryHint("title", MediaType.MOVIE, movie.copy(url = requireNotNull(numbered.url)),
            numbered, groups(numbered), profile))
        val fresh = old.copy(id = "new", url = "https://media.invalid/file?sig=fixture-new",
            nativePlaybackToken = "fixture-next")
        val expired = fresh.copy(url = "https://media.invalid/file?exp=1")
        val sibling = fresh.copy(videoSize = 4567891)
        fun pick(row: StreamSource, raw: List<StreamGroup> = groups(row)) =
            renewedDirectSource(saved, old, profile, groups(row), raw)
        assertTrue(pick(fresh) === fresh)
        assertTrue(pick(fresh, groups(expired, fresh)) === fresh)
        val stable = fresh.copy(url = old.url)
        assertSame(stable, pick(stable))
        assertNull(pick(stable.copy(nativePlaybackToken = old.nativePlaybackToken)))
        assertNull(pick(stable.copy(videoSize = sibling.videoSize)))
        assertNull(pick(old))
        assertNull(pick(expired))
        assertNull(pick(sibling))
        assertNull(pick(fresh.copy(sourceInstallation = SourceInstallation())))
        assertNull(pick(fresh.copy(nativePlaybackToken = old.nativePlaybackToken)))
        assertNull(pick(fresh.copy(url = "https://media.invalid/file?sig=next&file=other")))
        assertNull(pick(fresh.copy(url = "https://different.invalid/file?sig=next")))
        assertNull(pick(fresh.copy(url = "https://127.0.0.1/file?sig=next")))
        assertNull(pick(fresh.copy(filename = "Film.480p.mkv")))
        assertNull(pick(fresh.copy(isMediaServer = true)))
        assertNull(pick(fresh.copy(communityJsTransport = true)))
        assertNull(pick(fresh.copy(nzbUrl = "https://other.invalid/release.nzb")))
        assertNull(pick(fresh.copy(requestHeaders = mapOf("Authorization" to "fixture-late"))))
        assertNull(pick(fresh, groups(fresh, fresh.copy(nativePlaybackToken = "other"))))
        assertNull(renewedDirectSource(saved, old, profile, groups(sibling), groups(fresh, sibling)))
        assertTrue(missingDirectRelease(saved, profile, groups(expired)))
        assertTrue(missingDirectRelease(saved, profile, groups(sibling)))
        assertFalse(missingDirectRelease(saved, profile, groups(fresh)))
        assertFalse(missingDirectRelease(saved, profile, groups(old, fresh)))
        assertFalse(missingDirectRelease(saved, profile, groups(expired) + groups(expired)))
        assertFalse(missingDirectRelease(saved.copy(fileKey = null), profile, groups(expired)))
    }

    @Test fun privateRequestsStayOutOfPreferencesEvenAfterProgressAndRestart() {
        LastStreamStore.activateAccount("account-a")
        val signed = "https://cdn.example.invalid/video.mp4?token=fixture-secret"
        val media = MediaRef(isSeries = true, imdb = "tt0001", season = 2, episode = 3, title = "Series")
        val source = StreamSource(id = signed, addon = "Addon", title = "English", quality = "1080p",
            url = signed, requestHeaders = mapOf("Authorization" to "Bearer fixture-key"),
            nzbUrl = "https://indexer.example.invalid/get?key=fixture-key", bingeGroup = "release-a")
        val current = store()
        current.saveReady("tt0001", MediaType.SERIES, Playable(signed, "Series", mediaRef = media), source, null, null, "mount")
        current.saveProgress("tt0001", "mount", 83_000, force = true)
        assertFalse(prefs.all.toString().contains("fixture-"))
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("account-a")
        val restored = requireNotNull(store().load())
        assertEquals(media, restored.mediaRef)
        assertEquals(83_000L, restored.positionMs)
        assertEquals("release-a", restored.source.bingeGroup)
        assertEquals("1080p", restored.source.quality)
        assertEquals("English", restored.source.title)
        assertTrue(restored.url.isEmpty())
        assertTrue(restored.source.url.isNullOrEmpty() && restored.source.nzbUrl.isNullOrEmpty())
        assertFalse(restored.source.id.contains("fixture-"))
    }

    @Test fun freshResolutionAcceptsOnlyTheSameReleaseAndNeverReplaysOldHeaders() {
        LastStreamStore.activateAccount("account-a")
        val signed = "https://cdn.example.invalid/video.mp4?token=fixture-secret"
        val source = StreamSource(signed, "Addon", "Episode", url = signed,
            requestHeaders = mapOf("Authorization" to "Bearer fixture-old"))
        store().saveReady("tt0001", MediaType.MOVIE, Playable(signed, "Movie"), source, null, null, "mount")
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("account-a")
        val saved = requireNotNull(store().load())
        val current = source.copy(requestHeaders = mapOf("Authorization" to "Bearer fixture-new"))
        val group = StreamGroup("Addon", listOf(current), base = "https://example.invalid/config")
        assertTrue(currentRememberedSource(listOf(group), saved) === current)
        assertNull(currentRememberedSource(listOf(group.copy(streams = listOf(current.copy(url = "other")))), saved))
        assertNull(currentRememberedSource(listOf(group.copy(streams = listOf(current, current))), saved))
        assertNull(currentRememberedSource(listOf(group, group.copy(base = "other")), saved))
        assertNull(currentRememberedSource(listOf(group.copy(base = "")), saved))
        assertNull(currentRememberedSource(listOf(group.copy(streams = listOf(current.copy(isMediaServer = true)))), saved))
    }

    @Test fun resumeWaitsForTheSlowAddonAndRejectsALateDuplicate() = runTest {
        LastStreamStore.activateAccount("account-a")
        val url = "https://cdn.example.invalid/movie.mp4"
        val movie = StreamSource("release", "Saved", "Movie", url = url)
        store().saveReady("tt0001", MediaType.MOVIE, Playable(url, "Movie"), movie, null, null, "mount")
        val saved = requireNotNull(store().load())
        val match = StreamGroup("Saved", listOf(movie), base = "https://saved.example.invalid")
        val unrelated = StreamGroup("Fast", listOf(movie.copy(addon = "Fast")), base = "https://fast.example.invalid")
        val duplicate = match.copy(base = "https://second.example.invalid")
        for ((fast, late) in listOf(unrelated to match, match to duplicate)) {
            val fence = SourceRequestFence("owner")
            val request = fence.begin("owner", null)
            val requests = MutableStateFlow(EpisodeSourceSettlement(request, settled = true))
            val completed = MutableStateFlow<SourceRequestFence.Token?>(null)
            var published = listOf(fast)
            val result = async(start = CoroutineStart.UNDISPATCHED) {
                val ready = awaitRememberedPublication(request, requests, completed, { fence.accepts(it, "owner") }) {
                    published
                }
                ready?.let { currentRememberedSource(it.second, saved) }
            }
            yield()
            assertFalse(result.isCompleted)
            published = listOf(fast, late)
            completed.value = request
            if (late === match) assertTrue(result.await() === movie) else assertNull(result.await())
        }
    }

    @Test fun rememberedPublicationRequiresOneCurrentRequestAndABoundedCompleteResponse() = runTest {
        val fence = SourceRequestFence("owner")
        val first = fence.begin("owner", null)
        val requests = MutableStateFlow(EpisodeSourceSettlement())
        val completed = MutableStateFlow<SourceRequestFence.Token?>(null)
        val beforeLoad = async(start = CoroutineStart.UNDISPATCHED) {
            awaitRememberedPublication(null, requests, completed, { fence.accepts(it, "owner") }) { "ready" }
        }
        requests.value = EpisodeSourceSettlement(first, settled = true)
        completed.value = first
        assertEquals(first to "ready", beforeLoad.await())
        completed.value = null
        val stale = async(start = CoroutineStart.UNDISPATCHED) {
            awaitRememberedPublication(first, requests, completed, { fence.accepts(it, "owner") }) { "stale" }
        }
        val replacement = fence.begin("owner", null)
        requests.value = EpisodeSourceSettlement(replacement, settled = true)
        completed.value = replacement
        assertNull(stale.await())
        var owns = true
        assertNull(awaitRememberedPublication(replacement, requests, completed, { owns }) {
            owns = false
            "superseded during assembly"
        })
        completed.value = null
        assertNull(awaitRememberedPublication(replacement, requests, completed, { true }) { "partial" })
    }

    @Test fun cachedMovieMatchesItsRawRowWithoutConflatingOtherIdsOrFiles() {
        LastStreamStore.activateAccount("account-a")
        val url = "https://cdn.example.invalid/movie.mp4"
        val raw = StreamSource("release#1", "Saved", "Movie", infoHash = "a".repeat(40), fileIdx = 1, isTorrent = true)
        val cached = raw.copy(id = raw.id + "\u0000cached", description = "⚡ Cached")
        for ((played, fresh) in listOf(cached to raw, raw to cached)) {
            store().saveReady("tt0001", MediaType.MOVIE, Playable(url, "Movie"), played, null, null, "mount")
            val saved = requireNotNull(store().load())
            assertTrue(saved.matches(fresh))
            assertFalse(saved.matches(raw.copy(id = raw.id + "\u0000cached-extra")))
            assertFalse(saved.matches(raw.copy(id = "release#2")))
            assertFalse(saved.matches(raw.copy(fileIdx = 2)))
        }
    }

    @Test fun legacyOwnerMigrationPreservesPositionWithoutRetainingRequestOrRawUrlId() {
        saveWithoutOwner("tt0001")
        val legacy = JSONObject(prefs.getString(ownerKey, null)!!).put("owner", "account-a")
        val signed = legacy.getString("url")
        legacy.getJSONObject("source").put("id", signed).put("url", signed).put("nzbUrl", signed)
            .put("description", signed).put("bingeGroup", "release-b")
        prefs.edit().putString(ownerKey, legacy.toString()).apply()
        LastStreamStore.activateAccount("account-b")
        assertNull(store().load())
        assertEquals(legacy.toString(), prefs.getString(ownerKey, null))
        LastStreamStore.activateAccount("account-a")
        val migrated = requireNotNull(store().load())
        assertEquals(60_000L, migrated.positionMs)
        assertEquals("release-b", migrated.source.bingeGroup)
        assertTrue(migrated.url.isEmpty())
        assertFalse(prefs.all.toString().contains("token=signed"))
        assertEquals(migrated, store().load())
    }

    @Test fun publicLookingPrivateRoutesDoNotBecomeReusableAndTrailersDoNotReplaceProgress() {
        LastStreamStore.activateAccount("account-a")
        val file = "https://cdn.example.com/movie.mp4"
        val source = StreamSource("source", "Addon", "HD", url = file)
        val guarded = listOf(source.copy(requestHeaders = mapOf("Authorization" to "Bearer fixture-key")),
            source.copy(communityJsTransport = true), source.copy(notWebReady = true),
            source.copy(url = "https://library.local/movie.mp4"),
            source.copy(url = "https://cdn.example.com/token/private/movie.mp4"))
        for (row in guarded) {
            store().saveReady("tt0001", MediaType.MOVIE, Playable(row.url!!, "Movie", startPositionMs = 5600),
                row, null, null, "mount")
            assertTrue(store().load()?.url.isNullOrEmpty())
            assertFalse(prefs.all.toString().contains("movie.mp4"))
        }
        store().saveReady("tt0002", MediaType.MOVIE, Playable(file, "Trailer", isTrailer = true),
            source, null, null, "trailer")
        assertEquals("tt0001", store().load()?.mediaId)
        assertEquals(5600L, store().load()?.positionMs)
    }

    @Test fun evenPlainPublicLinksResumeByDigestWithoutPersistingAnAddress() {
        val direct = "https://cdn.example.invalid/movie.mp4"
        LastStreamStore.activateAccount("account-a")
        store().saveReady("tt0001", MediaType.MOVIE, Playable(direct, "Movie"),
            StreamSource("source-1", "Addon", "English", url = direct), null, null, "mount")
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("account-a")
        val restored = requireNotNull(store().load("tt0001", MediaType.MOVIE))
        assertTrue(restored.matches(StreamSource("source-1", "Addon", "English", url = direct)))
        assertTrue(restored.url.isEmpty())
        assertNull(restored.source.url)
        assertFalse(prefs.all.toString().contains(direct))
    }

    @Test fun closeOfAnEarlierPlayerCannotReplaceALaterEpisodesPositionForTheSameSeries() {
        LastStreamStore.activateAccount("account-a")
        val previous = store()
        val current = store()
        play(previous, "series", "old")
        play(current, "series", "new")
        current.saveProgress("series", "new", positionMs = 42_000L, force = true)
        previous.saveProgress("series", "old", positionMs = 510_000L, force = true)
        assertEquals(42_000L, current.load()?.positionMs)
    }

    @Test fun sameScreenLateFlushAndOwnerRoundTripCannotReviveAnOldMount() {
        LastStreamStore.activateAccount(null)
        val current = store()
        play(current, "series", "first")
        play(current, "series", "second")
        current.saveProgress("series", "first", 180_000L, force = true)
        assertEquals(60_000L, current.load()?.positionMs)
        current.saveProgress("series", "second", 70_000L, force = true)
        assertEquals(70_000L, current.load()?.positionMs)
        LastStreamStore.activateAccount("different")
        LastStreamStore.activateAccount(null)
        current.saveProgress("series", "second", 191_000L, force = true)
        assertEquals(70_000L, current.load()?.positionMs)
        assertFalse(prefs.all.toString().contains("second"))
    }

    @Test fun opaqueServerPlaybackDoesNotExposeAnUnresumableLastStream() {
        LastStreamStore.activateAccount("account-a")
        val source = StreamSource("server-private", "Server", "Private", isMediaServer = true)
        store().saveReady("item", MediaType.MOVIE, Playable("https://example.invalid/item", "old"),
            source.copy(isMediaServer = false), null, null, "direct")
        assertEquals("item", store().load()?.mediaId)
        store().saveReady("item", MediaType.MOVIE, Playable("vortx-server://media/opaque", "Private"), source, null, null, "server")
        assertNull(store().load())
        assertNull(store().load("item", MediaType.MOVIE))
    }

    /** A source as the build before the update saved it: no owner. */
    private fun saveWithoutOwner(mediaId: String, profileKey: String = ownerKey) {
        val legacy = JSONObject()
            .put("mediaId", mediaId)
            .put("mediaType", MediaType.MOVIE.id)
            .put("title", mediaId)
            .put("url", "https://cdn.example.invalid/$mediaId.mkv?token=signed")
            .put("positionMs", 60_000L)
            .put("timestampMs", 1_000L)
            .put("source", JSONObject().put("id", "source-$mediaId").put("addon", "Addon").put("title", "1080p").put("isTorrent", false))
        prefs.edit().putString(profileKey, legacy.toString()).apply()
    }

    private fun play(store: LastStreamStore, mediaId: String, mount: String = "test") = store.saveReady(
        mediaId = mediaId,
        mediaType = MediaType.MOVIE,
        playable = Playable(url = "https://cdn.example.invalid/$mediaId.mkv?token=signed", title = mediaId, startPositionMs = 60_000L),
        source = StreamSource(id = "source-$mediaId", addon = "Addon", title = "1080p", url = "https://addon.example.invalid/$mediaId"),
        ref = null,
        linkSavedAtMs = 1_000L,
        progressOwner = mount,
    )

    @Test fun `the account that saved a source reads it back, also after a restart`() {
        LastStreamStore.activateAccount("account-a")
        play(store(), "tt0001")
        assertEquals("tt0001", store().load()?.mediaId)
        // A new process binds the same saved account again before anything reads the store.
        LastStreamStore.activateAccount(null)
        LastStreamStore.activateAccount("account-a")
        assertEquals("tt0001", store().load()?.mediaId)
        assertEquals(60_000L, store().load()?.positionMs)
        assertTrue(store().load()?.url.isNullOrEmpty())
        assertFalse(prefs.all.toString().contains("token=signed"))
    }

    @Test fun `a signed-out device does not read what an account saved`() {
        LastStreamStore.activateAccount("account-a")
        play(store(), "tt0001")
        LastStreamStore.activateAccount(null)
        assertNull(store().load())
    }

    @Test fun `the next account on the same owner profile does not read or extend the previous account's source`() {
        LastStreamStore.activateAccount("account-a")
        play(store(), "tt0001")
        val saved = prefs.all
        LastStreamStore.activateAccount("account-b")
        val next = store()
        assertNull(next.load())
        next.saveProgress("tt0001", "test", positionMs = 120_000L, force = true)
        assertEquals("a progress tick of another account must not rewrite the saved source", saved, prefs.all)
        play(next, "tt0002")
        assertEquals("tt0002", next.load()?.mediaId)
        LastStreamStore.activateAccount("account-a")
        assertEquals("tt0001", store().load()?.mediaId)
        assertNull(store().load("tt0002", MediaType.MOVIE))
    }

    @Test fun `an account does not read what was saved while no account was signed in`() {
        LastStreamStore.activateAccount(null)
        play(store(), "tt0001")
        assertEquals("a signed-out device keeps its own direct resume", "tt0001", store().load()?.mediaId)
        LastStreamStore.activateAccount("account-b")
        assertNull(store().load())
    }

    private val unrecordedOwnerKey = "stremiox.profiles.lastStreamUnrecordedOwner"

    @Test fun `a source saved before owners were recorded is offered to nobody and is deleted`() {
        // The account whose session is saved, the signed-out device, and an account signing in later.
        for (owner in listOf("account-a", null, "account-b")) {
            LastStreamStore.resetOwnerForTest()
            saveWithoutOwner("tt0001")
            LastStreamStore.activateAccount(owner)
            val store = store()
            assertNull("no owner reads a source that names nobody ($owner)", store.load())
            assertFalse("it is deleted the first time the store sees it ($owner)", prefs.contains(ownerKey))
            store.saveProgress("tt0001", "test", positionMs = 120_000L, force = true)
            assertFalse("a progress tick does not bring it back ($owner)", prefs.contains(ownerKey))
            assertFalse("no owner is recorded for sources from before the update ($owner)", prefs.contains(unrecordedOwnerKey))
        }
    }

    @Test fun `a source from before the update stays unread until an owner is confirmed, then is deleted`() {
        saveWithoutOwner("tt0001")
        val early = store()
        assertNull(early.load())
        assertTrue("nothing is written, a deletion included, before an owner is confirmed", prefs.contains(ownerKey))
        LastStreamStore.activateAccount(null, confirmed = false)
        assertNull(store().load())
        assertTrue("nor while the saved session cannot be read", prefs.contains(ownerKey))
        LastStreamStore.activateAccount("account-a")
        assertNull(store().load())
        assertFalse(prefs.contains(ownerKey))
        // Later owners and later processes find nothing.
        LastStreamStore.activateAccount("account-b")
        assertNull(store().load())
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("account-a")
        assertNull(store().load())
    }

    @Test fun `a source from before the update under another profile is deleted when that profile is read`() {
        saveWithoutOwner("tt0002", profileKey = "stremiox.profiles.lastStream.profile-two")
        LastStreamStore.activateAccount("account-a")
        play(store(), "tt0001")
        profile = "profile-two"
        assertNull(store().load())
        assertFalse(prefs.contains("stremiox.profiles.lastStream.profile-two"))
        profile = UserProfile.OWNER_ID
        assertEquals("the owner's own source stays", "tt0001", store().load()?.mediaId)
        play(store(), "tt0003")
        assertEquals("tt0003", store().load()?.mediaId)
        assertFalse(prefs.contains(unrecordedOwnerKey))
    }

    @Test fun `before the session manager confirms an owner nothing is read or written`() {
        LastStreamStore.activateAccount(null)
        play(store(), "tt0001")
        LastStreamStore.resetOwnerForTest()
        val saved = prefs.all
        val early = store()
        assertNull("a cold start does not read the signed-out device's source before the session is read", early.load())
        play(early, "tt0002")
        early.saveProgress("tt0001", "test", positionMs = 120_000L, force = true)
        assertEquals("nothing is saved under an owner nobody confirmed", saved, prefs.all)
    }

    @Test fun `while the saved session cannot be read nothing is read or written`() {
        LastStreamStore.activateAccount("account-a")
        play(store(), "tt0001")
        val saved = prefs.all
        LastStreamStore.activateAccount(null, confirmed = false)
        assertNull(store().load())
        play(store(), "tt0002")
        assertEquals(saved, prefs.all)
        LastStreamStore.activateAccount(null)
        LastStreamStore.ownerUnknown()
        assertNull("an unreadable session is not the signed-out device", store().load())
        // The session is read again and names the same account.
        LastStreamStore.activateAccount("account-a")
        assertEquals("tt0001", store().load()?.mediaId)
    }

    @Test fun `profiles of one account still keep separate sources`() {
        LastStreamStore.activateAccount("account-a")
        play(store(), "tt0001")
        profile = "profile-two"
        assertNull(store().load())
        play(store(), "tt0002")
        profile = UserProfile.OWNER_ID
        assertEquals("tt0001", store().load()?.mediaId)
    }

    @Test fun `a removed profile's source is forgotten and nothing else is touched`() {
        LastStreamStore.activateAccount("account-a")
        play(store(), "tt0001")
        profile = "profile-two"
        play(store(), "tt0002")
        prefs.edit().putString("stremiox.autoSkip", "kept").apply()
        LastStreamStore.forget(prefs, "profile-two")
        assertFalse(prefs.contains("stremiox.profiles.lastStream.profile-two"))
        assertNull(store().load())
        profile = UserProfile.OWNER_ID
        assertEquals("tt0001", store().load()?.mediaId)
        assertEquals("kept", prefs.getString("stremiox.autoSkip", null))
    }

    private fun read(relative: String): String = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
        .first(File::isFile).readText()
    private val main = "src/main/kotlin/com/vortx/android/"

    @Test fun `the session manager binds the store to the account wherever it binds the other account stores`() {
        val sync = read(main + "sync/VortXSyncManager.kt")
        val bound = Regex("""AddonPrefsStore\.activateAccount\(([^\n]*)\)\n\s*com\.vortx\.android\.profile\.LastStreamStore\.activateAccount\(([^\n]*)\)\n""")
            .findAll(sync).toList()
        assertEquals(Regex("""AddonPrefsStore\.activateAccount\(""").findAll(sync).count(), bound.size)
        assertEquals(6, bound.size)
        val confirmedAtLaunch = ", confirmed = initialSessionLoad is SessionLoad.Available"
        assertTrue(bound.all { it.groupValues[1] == it.groupValues[2].removeSuffix(confirmedAtLaunch) })
        assertEquals("only the launch can bind an owner it has not confirmed", 1, bound.count { it.groupValues[2].endsWith(confirmedAtLaunch) })
        assertEquals(bound.size, Regex("""LastStreamStore\.activateAccount\(""").findAll(sync).count())
    }

    @Test fun `the store knows no owner wherever the session manager publishes that it cannot tell`() {
        val sync = read(main + "sync/VortXSyncManager.kt")
        val unknown = Regex("""com\.vortx\.android\.profile\.LastStreamStore\.ownerUnknown\(\)\n\s*publishSessionUiState\(SessionUiState\.UnknownOrUnavailable\)""")
        assertEquals(2, Regex("""publishSessionUiState\(SessionUiState\.UnknownOrUnavailable\)""").findAll(sync).count())
        assertEquals(2, unknown.findAll(sync).count())
        assertEquals(2, Regex("""LastStreamStore\.ownerUnknown\(""").findAll(sync).count())
    }

    @Test fun `an acknowledged profile removal forgets that profile's source`() {
        val profiles = read(main + "profile/ProfileStore.kt")
        val from = profiles.indexOf("    fun remove(profile: UserProfile): SwitchOutcome? = withDirectProfileWrite {")
        val body = profiles.substring(from, profiles.indexOf("\n    }\n", from))
        val applied = body.indexOf("applyNativeProjection(checkNotNull(nativeGateway).remove(profile.id))")
        val forgotten = body.indexOf("LastStreamStore.forget(prefs, profile.id)")
        assertTrue(applied >= 0 && forgotten > applied)
    }
}
