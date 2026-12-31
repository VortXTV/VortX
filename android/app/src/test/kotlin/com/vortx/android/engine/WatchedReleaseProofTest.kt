package com.vortx.android.engine

import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.debrid.ProviderRenewal
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.ui.prefs.NetworkUse
import com.vortx.android.usenet.UsenetReleaseMemory
import org.junit.Assert.*
import org.junit.Test

class WatchedReleaseProofTest {
    private val installation = SourceInstallation()
    private val row = StreamSource("video#1", "Home", "Show 1080p WEB-DL English", url = "https://media.invalid/1",
        bingeGroup = "release", nativePlaybackToken = "live", sourceInstallation = installation,
        videoHash = "a".repeat(16), videoSize = 600_000L)
    private val group = StreamGroup("Home", listOf(row), "https://addon.invalid/key")
    private val mounted = Playable(row.url!!, "Show", watchPartyVideoId = "one")
    private fun capture(source: StreamSource = row, height: Int = 1080, audio: String? = "en") =
        WatchedRelease.capture(source, mounted, height, audio, 2L)

    @Test fun aRunningNumberRequiresTheFirstSeasonOnBothSidesOfAChange() {
        val first = (1..6).map { Episode("show:1:$it", "Episode $it", 1, it) }
        val later = Episode("show:2:6", "The Long Night", 2, 6)
        val detail = MetaDetail("show", MediaType.SERIES, "Show", videos = first + later)
        val target = first.last()
        for (name in listOf("[Team] Show - 06 [1080p][Multiple Subtitle].mkv", "Show - 06.mkv",
            "Show - 06 - The Long Night.mkv")) {
            val candidate = row.copy(filename = name, url = "https://media.invalid/file")
            assertTrue(name, WatchedRelease.permitsPickedMember(candidate, detail, target, from = first.first().id))
            assertFalse(name, WatchedRelease.permitsPickedMember(candidate, detail, target, from = later.id))
            assertFalse(name, WatchedRelease.permitsPickedMember(candidate, detail, later, from = target.id))
            assertFalse(name, WatchedRelease.permitsPickedMember(candidate, detail.copy(videos = listOf(target, later)), target))
            val isolated = WatchedRelease.Companion.EpisodeLabelCheck(detail, target,
                witnessRows = emptySet(), priorSeason = 2)
            assertFalse(name, isolated.forSource(candidate).agrees(name))
        }
    }

    @Test fun aRepeatedSpacedNameCannotSupplyItsOwnYearOrCountry() {
        val episode = Episode("show:4:6", "The Long Night", 4, 6)
        val detail = MetaDetail("show", MediaType.SERIES, "Dr. Stone", releaseInfo = "2019", videos = listOf(episode))
        fun agrees(title: String, catalogue: String = detail.name) =
            WatchedRelease.Companion.EpisodeLabelCheck(detail.copy(name = catalogue), episode,
                SourceTitleMatch.normalized(title)).agrees("[Group] $title S4 - 06 (1080p).mkv")
        assertTrue(agrees("Dr. Stone"))
        assertTrue(agrees("Dr. Stone (2019)"))
        assertTrue(agrees("Dr. Stone UK", "Dr. Stone UK"))
        assertFalse(agrees("Dr. Stone (1999)"))
        assertFalse(agrees("Dr. Stone UK"))
        assertFalse(agrees("Dr. Stone UK", "Dr. Stone US"))
    }

    @Test fun aPackMaySummarizeTheEditionButNeverContradictTheMember() {
        val episode = Episode("show:2:6", "The Long Night", 2, 6)
        val detail = MetaDetail("show", MediaType.SERIES, "Show", releaseInfo = "2019", videos = listOf(episode))
        val check = WatchedRelease.Companion.EpisodeLabelCheck(detail, episode)
        val file = "Show.S02E06.1080p.WEB-DL.H264-FLUX.mkv"
        fun agrees(tail: String) = check.agreesDisplay("Show S02E01-10 $tail", file)
        for (good in listOf("COMPLETE 1080p", "BluRay 1080p", "[1080p]", "1080p NF WEB-DL", "1080p ITA ENG"))
            assertTrue(good, agrees(good))
        for (bad in listOf("720p", "1080p 720p", "1080p Extras", "1080p OVA", "1080p UK", "1080p (1999)",
            "1080p E07", "1080p S02E07", "1080p 07", "1080p Digest", "1080p [Omake 06]"))
            assertFalse(bad, agrees(bad))
    }

    @Test fun missingEvidenceCannotAuthorizeAnAutomaticReplacement() {
        assertNull(capture(height = 0))
        assertNull(capture(row.copy(bingeGroup = " ")))
        assertNull(capture(row.copy(sourceInstallation = null)))
        assertNull(capture(row.copy(nativePlaybackToken = null)))
        assertNull(capture(row.copy(title = "Show 1080p"), audio = null))
        assertNull(capture(row.copy(title = "Show 1080p French"), audio = "en"))
        assertNotNull(capture())
    }

    @Test fun aDatedSuccessorMustHaveAiredBeforeItCanBePreparedOrPlayed() {
        val now = java.time.Instant.parse("2027-02-03T00:00:00Z").toEpochMilli()
        val first = Episode("1", "A", 1, 1)
        for (next in listOf(Episode("2", "B", 1, 2), Episode("2", "B", 2, 1))) {
            val later = next.copy(id = "3", episode = next.episode + 1)
            fun successor(released: String?, clock: Long): Episode? =
                automaticSuccessor(listOf(later, first, next.copy(released = released)), "1", nowMs = clock)
            for (date in listOf("2027-02-03", "2027-02-02T19:00:00-05:00", "2027-02-03T05:30:00+05:30")) {
                assertNull(successor(date, now - 1))
                assertEquals("2", successor(date, now)?.id)
            }
            assertNull(successor("2027-02-03T00:00:00.500Z", now))
            assertEquals("2", successor("2027-02-03T00:00:00.500Z", now + 500)?.id)
            for (date in listOf("TBA", "2026-02-29", "2027-02-03T00:00:00", "2027-02-03T00:00:00Z trailing")) {
                assertNull(successor(date, now))
            }
            for (date in listOf(null, " ")) assertEquals("2", successor(date, now)?.id)
        }
    }

    @Test fun ambiguousOrIncompleteMetadataCannotAdvanceOrReuseTheSameTarget() {
        val first = Episode("1", "A", 1, 1)
        val second = Episode("2", "B", 1, 2)
        val special = Episode("0", "Special", 0, 1)
        val later = Episode("3", "C", 2, 1)
        assertEquals(second, automaticSuccessor(listOf(second, first, special), "1"))
        assertEquals(later, automaticSuccessor(listOf(later, first, second), "2"))
        for (bad in listOf(second.copy(id = first.id), second.copy(id = " "), second.copy(episode = 3),
            second.copy(episode = 0), second.copy(season = 2), second.copy(season = 3, episode = 1))) {
            assertNull(automaticSuccessor(listOf(first, bad), first.id))
        }
        assertNull(automaticSuccessor(listOf(first, second, second.copy(id = "alias")), first.id))
        assertNull(automaticSuccessor(listOf(first, second, first.copy(id = "alias")), first.id))
    }

    @Test fun onlyTheSameProvenFileCanRecoverAndFailuresExpireWithoutPoisoningAProvider() {
        val proof = requireNotNull(capture())
        val alternate = row.copy(id = "b", nativePlaybackToken = "new", url = "https://media.invalid/2")
        val ledger = FailedReleaseRows()
        fun choices(source: StreamSource, now: Long = 1L) =
            proof.eligible(listOf(group.copy(streams = listOf(source))), successor = null,
                cacheRevision = 2L, releases = UsenetReleaseMemory.Snapshot.EMPTY, failed = { ledger.contains("one", it, now) })
        assertEquals(listOf(alternate), choices(alternate).single().streams)
        assertTrue(choices(alternate.copy(videoSize = 5)).isEmpty())
        assertTrue(choices(alternate.copy(videoHash = "b".repeat(16))).isEmpty())
        assertTrue(choices(alternate.copy(videoHash = null, videoSize = null)).isEmpty())
        assertTrue(choices(alternate.copy(fileIdx = 1)).isEmpty())
        assertTrue(choices(alternate.copy(sourceInstallation = SourceInstallation())).isEmpty())
        ledger.record("one", alternate, 1L)
        assertTrue(choices(alternate).isEmpty())
        assertFalse(ledger.contains("two", alternate, 2L))
        assertFalse(ledger.contains("one", row, 2L))
        assertEquals(listOf(alternate), choices(alternate, 600_000L).single().streams)
    }

    @Test fun providerRetryRequiresTheSameAcceptedTransferAndFileReceipt() {
        val hash = "a".repeat(40)
        val torrent = row.copy(isTorrent = true, infoHash = hash, url = null, fileIdx = 1)
        fun receipt(fileId: Int) = ProviderRenewal(
            DebridOwnerToken(DebridOwnerScope.SignedOutLocal, 1L), 2L, "viewer", false,
            hash, null, 1, null, 11, DebridResolver.DebridFile(fileId, "file.mkv", "file.mkv", 600_000L))
        val original = mounted.copy(providerRenewal = receipt(3))
        val proof = requireNotNull(WatchedRelease.capture(torrent, original, 1080, "en", 2L))
        assertEquals(listOf(torrent), proof.eligible(listOf(group.copy(streams = listOf(torrent))),
            null, 2L, UsenetReleaseMemory.Snapshot.EMPTY) { false }.single().streams)
        assertTrue(proof.permits(original.copy(url = "https://media.invalid/refreshed")))
        assertFalse(proof.permits(original.copy(providerRenewal = receipt(4))))
        assertFalse(proof.permits(original.copy(providerRenewal = null)))
        assertFalse(proof.permits(original.copy(isTorrent = true)))
        assertFalse(proof.permits(original.copy(providerAdmission = { false })))
    }

    @Test fun opaqueLinksAndCacheLabelsDoNotProveInstantTransport() {
        assertNull(capture(row.copy(url = "opaque")))
        val labelled = row.copy(title = "Show 1080p WEB-DL English [TB+]", isTorrent = true, infoHash = "a".repeat(40))
        assertNull(capture(labelled))
        assertNull(capture(labelled.copy(url = null, accountConfirmedCacheRevision = 1L)))
        val confirmed = labelled.copy(url = null, accountConfirmedCacheRevision = 2L)
        assertNotNull(capture(confirmed))
    }

    @Test fun anExplicitSingleAudioCodeCanCarryTheLanguageButACaptionOrMixedRowCannot() {
        assertNotNull(capture(row.copy(title = "Show 1080p WEB-DL Audio: ENG")))
        assertNotNull(capture(row.copy(title = "Show 1080p English Audio: ENG", filename = "Show.S01E01.1080p.mkv")))
        assertNotNull(capture(row.copy(title = "Show 1080p ENGLISH Audio AAC")))
        assertNull(capture(row.copy(title = "Show 1080p Audio: UND", description = "Audio: ENG"), audio = null))
        assertNull(capture(row.copy(title = "Show 1080p Audio: TAM", description = "Audio: ENG"), audio = null))
        for (conflict in listOf("Audio: [JPN]", "Audio:\tJPN", "Audio: (TAM)", "Audio: [ENG] / [JPN]")) {
            assertNull(conflict, capture(row.copy(title = "Show 1080p Audio: ENG", description = conflict), audio = null))
        }
        assertNotNull(capture(row.copy(title = "Show 1080p WEB-DL Audio: JPN"), audio = "ja"))
        for (label in listOf("ENG", "Audio: JPN + ENG", "Audio: ENG / JPN", "Audio: JPN Subs ENG",
            "Audio: TAM; Audio: ENG", "Audio: UND\nAudio: ENG", "Audio: ENG; JPN",
            "Audio: ENG / TAM", "Audio: ENG / UND", "Audio: ENG-JPN", "Audio: ENG JPN", "Audio: ENG / French",
            "Audio: ENG Subtitles", "Audio: ENGdub", "French Audio: ENG"))
            assertNull(label, capture(row.copy(title = "Show 1080p WEB-DL $label"), audio = null))
    }

    @Test fun explicitTrackAndSeasonPackNeedTheExactMemberAndAnUnambiguousLanguage() {
        val member = "Show.S01E02.2160p.WEB-DL.mkv"
        val pack = "Show.S01E01-E10"
        val proof = requireNotNull(capture(row.copy(title = "Show 2160p WEB-DL English"), height = 2160))
        fun eligible(label: String, file: String = member, title: String = "2160p WEB-DL"): Boolean {
            val next = row.copy(id = "two", nativePlaybackToken = "next", url = "https://media.invalid/2",
                title = title, filename = file, description = label, videoHash = null)
            return proof.eligible(listOf(group.copy(streams = listOf(next))), Episode("2", "Second", 1, 2), 2L,
                UsenetReleaseMemory.Snapshot.EMPTY) { false }.singleOrNull()?.streams == listOf(next)
        }
        val labelOnly = "Audio: English\n$pack\n$member"
        assertTrue("no add-on name", eligible(labelOnly, title = labelOnly))
        for (conflict in listOf("Show S01E03", "🎧 Audio: Japanese / ENG", "Show • Audio: Japanese",
            "Audio - Japanese / ENG", "Audio — Japanese / ENG", "Audio Japanese / ENG", "Audio: AAC 5.1 / JPN")) {
            assertFalse(conflict, eligible(labelOnly, title = conflict))
        }
        for (track in listOf("Audio: ENG", "Audio: English", "Audio: 🇬🇧")) {
            for (lines in listOf(listOf(track, pack, member), listOf(pack, track, member), listOf(pack, member, track))) {
                val label = lines.joinToString("\n")
                assertTrue(label, eligible(label))
            }
        }
        for (bad in listOf("Subtitles: English", "Audio: JPN", "Audio: Japanese / ENG", "Audio: ENG / UND",
            "Audio: ENG.mkv", "Audio: ENG / S01E03", "Audio: English Commentary", "Audio: ENG\nS02E02")) {
            assertFalse(bad, eligible("$bad\n$pack\n$member"))
        }
        for (bad in listOf("Show.S02E01-E10", "Show.S01E03-E10", "Show.S01E01-E02-E04", "Show.S01E03/$pack")) {
            assertFalse(bad, eligible("Audio: ENG\n$bad\n$member"))
        }
        assertFalse(eligible("Audio: ENG\n$pack\nOther.S01E02.2160p.mkv"))
        assertFalse(eligible("Audio: ENG\n$pack\n$member", "Other.S01E03.mkv"))
        assertFalse(eligible("Audio: ENG\n$pack\nShow.2160p.mkv", "Show.2160p.mkv"))
    }

    @Test fun aCompleteAudioFieldCannotOverrideAnUnknownOrConflictingFieldBeforeTheResolution() {
        val member = "Show.S01E02.2160p.mkv"
        for (single in listOf("Audio: [ENG]", "Audio: (ENG)")) {
            assertNotNull(single, capture(row.copy(title = "Show 2160p", description = single), height = 2160))
        }
        for (codec in listOf("Audio: AAC", "Audio: AAC 5.1", "Audio - AC3 2.0", "Audio: DTS 7.1")) {
            assertNotNull(codec, capture(row.copy(description = codec)))
        }
        assertNull(capture(row.copy(description = "Audio: AAC 5.1 / JPN")))
        for (title in listOf("🎧 Audio: Japanese / ENG", "Show • Audio: Japanese", "Audio: JPN / English")) {
            assertNull(title, capture(row.copy(title = title, description = "Audio: English\n$member", filename = member),
                height = 2160))
        }
        for (conflict in listOf("Audio: Japanese / ENG", "Audio: English CC", "Audio: ENG / UND",
            "Audio: Japanese", "Audio: UND", "Audio: Englishman", "Audio: ENG Commentary")) {
            val mixed = row.copy(title = "Show 2160p", description = "Audio: English\n$conflict\n$member", filename = member)
            assertNull(conflict, capture(mixed, height = 2160))
        }
        assertNotNull(capture(row.copy(title = "Show 2160p", description = "Audio: English\n$member", filename = member),
            height = 2160))
    }

    @Test fun subtitleContextDoesNotProveAudioAtCaptureOrAdvance() {
        val proof = requireNotNull(capture())
        for (tags in listOf("French audio English subtitles", "English Subs", "Subs: English", "English.cc",
            "Englishman", "French dub with English hard-subs", "English / French", "VOSTFR English")) {
            val mixed = row.copy(title = "Show 1080p WEB-DL $tags")
            assertNull(tags, capture(mixed, audio = "en"))
            assertNull(tags, capture(mixed, audio = null))
            val alternate = mixed.copy(id = "another", nativePlaybackToken = "next", videoHash = null,
                url = "https://media.invalid/next")
            assertTrue(tags, proof.eligible(listOf(group.copy(streams = listOf(alternate))), Episode("2", "Second", 1, 2), 2L,
                UsenetReleaseMemory.Snapshot.EMPTY) { false }.isEmpty())
        }
        assertNotNull(capture(row.copy(title = "Show 1080p WEB-DL English Audio")))
    }

    @Test fun hashCaseCannotDisguiseTheSameFileAsANewEpisode() {
        val torrentHash = "e".repeat(40)
        for (source in listOf(row, row.copy(infoHash = torrentHash, fileIdx = 3, videoHash = null,
            url = null, isTorrent = true, accountConfirmedCacheRevision = 2L))) {
            val proof = requireNotNull(capture(source))
            val repeated = source.copy(id = "another", nativePlaybackToken = "next",
                url = source.url?.let { "https://media.invalid/rotated" },
                videoHash = source.videoHash?.uppercase(), infoHash = source.infoHash?.uppercase())
            fun admits(item: StreamSource) = proof.eligible(listOf(group.copy(streams = listOf(item))),
                Episode("2", "Second", 1, 2), 2L, UsenetReleaseMemory.Snapshot.EMPTY) { false }.isNotEmpty()
            assertFalse(admits(repeated))
            if (source.fileIdx != null) assertTrue(admits(repeated.copy(fileIdx = 4)))
        }
    }

    @Test fun measuredClassSurvivesFreshPlaybackAndEachKindOfAutomaticRetry() {
        val vm = java.io.File("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt").readText()
        assertTrue(vm.contains("BingeQualityAdmission.decodedResolutionClass(width, height)"))
        assertTrue(vm.contains("mount.decodedClass != measuredClass"))
        assertEquals(4, vm.split("selection?.qualityFloor(").size - 1)
        assertEquals(4, vm.split("inheritedAudioIntent = selection?.inheritedAudioIntent").size - 1)
    }

    @Test fun aMeteringChangeDoesNotRevokeTheViewerOrAudioIntent() {
        val owner = Any()
        val access = AutomaticAccess(owner, 3L, "en", 10L)
        val wifi = NetworkUse.Cost.from(validated = true, cellular = false, metered = false, limited = false)
        val mobile = NetworkUse.Cost.from(validated = true, cellular = true, metered = true, limited = false)
        for (mode in NetworkUse.Mode.entries) {
            val route = listOf(wifi, mobile, NetworkUse.Cost.OFFLINE, mobile, wifi, NetworkUse.Cost.UNKNOWN, wifi)
            val admission = route.map { cost -> access.acceptsOnline(access.copy(), NetworkUse(mode, cost).online) }
            assertEquals(listOf(true, true, false, true, true, false, true), admission)
        }
        assertTrue(access.sameOwner(access.copy(audioRevision = 4L)))
        assertFalse(access.sameOwner(access.copy(profile = Any())))
        assertFalse(access.sameOwner(access.copy(credentialRevision = 11L)))
        assertFalse(access.accepts(access.copy(profile = Any())))
        assertFalse(access.accepts(access.copy(audioRevision = 4L)))
        assertFalse(access.accepts(access.copy(language = "fr")))
        assertFalse(access.accepts(access.copy(credentialRevision = 11L)))
        assertFalse(access.accepts(null))
    }

    @Test fun mountedPlaybackNeverRequiresTheOriginalNetworkCost() {
        val vm = java.io.File("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt").readText()
        val choice = vm.substringAfter("private fun automaticChoice(").substringBefore("private fun automaticChoiceForAdvance(")
        val retry = vm.substringAfter("fun retryDirectSource(").substringBefore("fun retrySameSource(")
        val party = vm.substringAfter("fun partyAutoAllowed(").substringBefore("private fun playAutomatically(")
        for (entry in listOf(choice, retry, party)) {
            assertFalse("network price cannot own playback", ".metered" in entry)
            assertTrue("keep ownership checks", ".sameOwner(" in entry)
        }
        val pending = vm.substringAfter("private inner class AutomaticChoice(").substringBefore("fun eligible(")
        for (entry in listOf(pending, retry)) assertTrue("access.acceptsOnline(automaticAccess(), playbackOnline())" in entry)
        assertTrue("autoPickEnabled && playbackOnline()" in party)
        assertFalse(vm.contains("isActiveNetworkMetered"))
    }
}
