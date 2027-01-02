package com.vortx.android.engine

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.debrid.claimProviderPlay
import com.vortx.android.player.PlayerSourceSwitchCommitGate
import com.vortx.android.player.PlayerSourceSwitchCoordinator
import com.vortx.android.player.PlayerSourceSwitchResolution
import com.vortx.android.player.PlayerSourceSwitchState
import com.vortx.android.player.beginPlayerEpisodeSwitch
import com.vortx.android.player.resolveAndApplyPlayerEpisodeSwitch
import com.vortx.android.ui.episodes.EpisodeAdvance
import com.vortx.android.ui.episodes.EpisodeBook
import com.vortx.android.ui.episodes.EpisodeIndex
import com.vortx.android.ui.episodes.EpisodeRule
import com.vortx.android.ui.episodes.WholeKind
import com.vortx.android.ui.viewmodel.resolvePlaybackChoice
import com.vortx.android.model.Episode
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.player.PlaybackAudioIntent
import com.vortx.android.player.PlaybackMetadata
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerState
import com.vortx.android.player.PlayerTrack
import com.vortx.android.sources.ResolvedPin
import com.vortx.android.sources.SourcePin
import com.vortx.android.sources.SourcePinOrigin
import com.vortx.android.sources.SourcePinScope
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.ui.viewmodel.EpisodeResolutionBudget
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.UsenetReleaseMemory
import org.junit.Assert.*
import org.junit.Test

class ColdEpisodeAdvanceTest {
    private val first = Episode("series:1:1", "First", 1, 1)
    private val next = Episode("series:1:2", "Second", 1, 2)
    private val watched = StreamSource("first", "Torrentio", "[RD+] Torrentio\n4K",
        description = "Test Series S01E01 Pilot (2160p x265 10bit Joy).mkv\n👤 27 💾 1.41 GB ⚙️ Index",
        url = "https://media.invalid/first", bingeGroup = "torrentio|" + "a".repeat(40),
        nativePlaybackToken = "seen", sourceInstallation = SourceInstallation())
    private val video = Playable(watched.url!!, "Series", watchPartyVideoId = first.id, mountIdentity = Any())
    private val candidate = watched.copy(id = "next", nativePlaybackToken = "next", url = "https://media.invalid/next",
        description = "Test Series S01E02 Cat's in the Bag... (2160p x265 10bit Joy).mkv\n👤 27 💾 1.41 GB ⚙️ Index",
        bingeGroup = "torrentio|" + "b".repeat(40))
    private fun group(vararg rows: StreamSource) = StreamGroup("Torrentio", rows.toList(), "https://addon.invalid")
    private val releases = UsenetReleaseMemory.Snapshot.EMPTY

    private val detail = MetaDetail("series", MediaType.SERIES, "Test Series", videos = listOf(first, next))
    private val prefs = SourcePrefsSnapshot.DEFAULT

    private fun fresh(
        vararg raw: StreamSource, source: StreamSource = watched, visible: List<StreamSource> = raw.toList(),
        selected: Episode = next, meta: MetaDetail = detail, current: Boolean = true,
        reading: SourcePrefsSnapshot = prefs, language: String? = "en", failed: (StreamSource) -> Boolean = { false },
        picked: ManualEpisodeTarget? = null,
    ): List<StreamSource> {
        val mounted = video.copy(url = source.url ?: return emptyList(), headers = source.requestHeaders)
        val proof = WatchedRelease.capture(source, mounted, 2160, language, 2L, observedEnglish = current)
            ?: return emptyList()
        val allowed = proof.freshEpisode(listOf(group(*raw)), listOf(group(*visible.toTypedArray())),
            meta, selected, reading, current, releases, picked, EpisodePlaybackAccess(), failed = failed)
        return StreamRanking.rankedCandidates(allowed, StreamRanking.signature(source), source.bingeGroup,
            prefs = reading, automaticBinge = true)
    }

    @Test fun mountedProviderFilesUseThePresentedTeamAndVoiceOnlyOnAnAuthorizedLiveReply() {
        val viewer = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val account = com.vortx.android.debrid.DebridOwnerToken(
            com.vortx.android.debrid.DebridOwnerScope.SignedOutLocal, 1L)
        fun context(ep: Episode) = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, ep.id, detail.type.id,
            1, ep.episode, detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), viewer.revision)
        var route = true
        val intent = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN)
        val live = EpisodePlaybackAccess(mainAudio = intent, cloud = { route && it.isTorrent },
            confirmedProvider = { route && it.accountConfirmedCacheRevision == 3L },
            owns = { it.owner == account && it.profile == "p" && it.revision == 3L })
        for (news in listOf(false, true)) for (family in listOf(null, "team", "hash"))
            for (badge in listOf("4K", "[TB+] 4K")) {
                fun member(n: Int, key: String, voice: String = "", team: String = "-Group"): StreamSource {
                    val hash = key.repeat(40)
                    val file = direct(n, "2160p.WEB-DL$voice", badge = badge, team = team)
                    return file.copy(id = key, nativePlaybackToken = key, url = null,
                        bingeGroup = if (family == "hash") "torrentio|$hash" else family,
                        infoHash = hash.takeUnless { news }, isTorrent = !news,
                        nzbUrl = if (news) "https://news.invalid/item/$key.nzb" else null)
                }
                val watched = member(1, "a")
                val mounted = video.copy(url = "https://media.invalid/one", playbackContext = context(first))
                val proof = requireNotNull(WatchedRelease.capture(watched, mounted, 2160, "en", 1L))
                assertTrue(proof.providerEpisode)
                val explicit = mounted.copy(userForcedSource = true)
                // A hand-picked file is evidence for another episode, never an automatic retry permit.
                assertFalse(WatchedRelease.capture(watched, explicit, 2160, "en", 1L)?.providerEpisode == true)
                assertFalse(WatchedRelease.capture(watched, explicit, 2160, "en", 1L,
                    advancingTo = first.id)?.providerEpisode == true)
                val selected = requireNotNull(WatchedRelease.capture(watched, explicit, 2160, "en", 1L,
                    advancingTo = next.id))
                assertTrue(selected.providerEpisode)
                val quiet = member(2, "b")
                val quietName = requireNotNull(quiet.filename)
                val wrong = member(2, "c", ".German")
                val best = member(2, "d", ".English")
                val other = member(2, "e", ".English", "-Other")
                fun choose(vararg rows: StreamSource, reading: SourcePrefsSnapshot = prefs,
                           open: EpisodePlaybackAccess? = live, manual: Boolean = false,
                           visible: List<StreamSource> = rows.toList(), evidence: WatchedRelease = proof): List<StreamSource> {
                    val raw = listOf(group(*rows))
                    return evidence.freshEpisode(raw, listOf(group(*visible.toTypedArray())), detail, next,
                        reading, false, releases, if (manual) ManualEpisodeTarget(next) { true } else null, open) { false }
                        .flatMap { it.streams }
                }
                for (pick in listOf(false, true)) {
                    if (!news) {
                        val cached = best.copy(accountConfirmedCacheRevision = 3L)
                        assertEquals(listOf(best), choose(best, manual = pick, visible = listOf(cached)))
                        assertTrue(choose(best, manual = pick, visible = listOf(cached.copy(accountConfirmedCacheRevision = 2L))).isEmpty())
                        assertTrue(choose(best, manual = pick, visible = listOf(cached), open = EpisodePlaybackAccess(
                            cloud = { true }, held = { true })).isEmpty())
                        assertTrue(choose(best, manual = pick, visible = listOf(cached.copy(nativePlaybackToken = "rotated"))).isEmpty())
                        assertTrue(choose(best, manual = pick, visible = listOf(cached.copy(fileIdx = 99))).isEmpty())
                    }
                    val alternate = other.takeIf { family == "team" }
                    if (family == "team") {
                        val sibling = member(2, "f", team = "-Other")
                        for (label in listOf("Sprache: de", "Lang: de", "Lang: it", "Langue: fr", "Idioma: es", "Lingua: it",
                            "Sprache: Deutsch", "Langue: français", "Idioma: español", "Lingua: italiano")) {
                            assertTrue(label, choose(sibling.copy(description = label), manual = pick).isEmpty())
                            val same = quiet.copy(description = label)
                            assertEquals(label, listOf(same), choose(same, manual = pick))
                        }
                        val english = sibling.copy(description = "Lang: en")
                        assertEquals(listOf(english), choose(english, manual = pick))
                    }
                    assertEquals(listOfNotNull(best, quiet, alternate, wrong), choose(other, wrong, quiet, best, manual = pick))
                    assertEquals(listOfNotNull(alternate), choose(other, manual = pick))
                    assertEquals(listOfNotNull(alternate, wrong), choose(wrong, other, manual = pick))
                    assertEquals(listOf(quiet, wrong), choose(wrong, quiet, manual = pick))
                    assertEquals(listOf(quiet, wrong), choose(wrong, quiet, manual = pick, evidence = selected))
                    assertTrue(choose(wrong, manual = pick, reading = prefs.copy(preferredAudioOnly = true),
                        evidence = selected).isEmpty())
                    assertEquals(listOf(wrong), choose(wrong, manual = pick))
                    assertTrue(choose(wrong, manual = pick,
                        reading = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf("en"))).isEmpty())
                }
                assertTrue(choose(best, visible = emptyList()).isEmpty())
                assertTrue(choose(best, open = null).isEmpty())
                val kids = prefs.copy(isKids = true)
                assertTrue(choose(quiet, reading = kids).isEmpty())
                fun child(owner: ContinueWatchingOwner = viewer) = EpisodePlaybackAccess(
                    mainAudio = intent, cloud = { route && it.isTorrent }, providerOwner = owner)
                for (pick in listOf(false, true)) {
                    val admitted = choose(quiet, reading = kids, open = child(), manual = pick)
                    if (family == "team") assertEquals(listOf(quiet), admitted) else assertTrue(admitted.isEmpty())
                    for (owner in listOf(viewer.copy(revision = 9L), viewer.copy(profileId = "another"),
                        viewer.copy(usesEngineHistory = false)))
                        assertTrue(choose(quiet, reading = kids, open = child(owner), manual = pick).isEmpty())
                    for (bad in listOf(wrong, other, quiet.copy(title = "4K NSFW"), quiet.copy(title = "4K CAM"),
                        quiet.copy(bingeGroup = "another"), quiet.copy(sourceInstallation = SourceInstallation())))
                        assertTrue(choose(bad, reading = kids, open = child(), manual = pick).isEmpty())
                    for (settings in listOf(kids.copy(maxResolution = 1080), kids.copy(excludeTerms = listOf("hevc"),
                        avoidBehavior = "rank")))
                        assertTrue(choose(quiet, reading = settings, open = child(), manual = pick).isEmpty())
                }
                assertTrue(proof.eligible(listOf(group(best)), next, 1L, releases) { false }.isEmpty())
                for (bad in listOf(other.copy(bingeGroup = "another"), member(3, "f"),
                    quiet.copy(filename = "Test.Series.2160p.WEB-DL.HEVC-Group.mkv"),
                    quiet.copy(sourceInstallation = SourceInstallation()), quiet.copy(nativePlaybackToken = null),
                    quiet.copy(nativePlaybackToken = watched.nativePlaybackToken),
                    quiet.copy(filename = quietName.replace("Test", "Another")),
                    quiet.copy(filename = quietName.replace(".HEVC", ".Sample.HEVC")),
                    quiet.copy(title = "Another.Show.S01E02.2160p.WEB-DL.HEVC-Group.mkv"),
                    quiet.copy(title = "[RD+] [TB+]"), quiet.copy(title = "4K [TB download]"),
                    quiet.copy(filename = quietName.replace("2160p", "1080p")))) assertTrue(choose(bad).isEmpty())
                assertTrue(choose(best, best.copy(filename = watched.filename), visible = listOf(best)).isEmpty())
                val receipt = com.vortx.android.debrid.ProviderRenewal(account, 3L, "p", news,
                    if (news) "d".repeat(32) else best.infoHash!!, com.vortx.android.debrid.DebridResolver.Episode(1, 2),
                    null, null, 7, com.vortx.android.debrid.DebridResolver.DebridFile(2, best.filename!!, requireNotNull(best.filename), 50_000_000L))
                val incoming = Playable("https://cdn.invalid/307", "4K", playbackContext = context(next),
                    providerRenewal = receipt)
                fun admits(candidate: Playable) = proof.matchesResolvedEpisode(candidate, best, next, detail, viewer, live)
                assertTrue(admits(incoming))
                assertFalse(admits(incoming.copy(isTorrent = true, viaStreamingServer = true)))
                assertFalse(admits(incoming.copy(providerAdmission = { false })))
                assertFalse(admits(incoming.copy(playbackContext = context(first))))
                assertFalse(admits(incoming.copy(url = "https://cdn.invalid/Test.Series.S01E03.mkv")))
                assertFalse(admits(incoming.copy(url = "https://cdn.invalid/307?episode=3")))
                assertFalse(admits(incoming.copy(url = "http://127.0.0.1:9234/nzb/stream?key=x")))
                if (!news) {
                    assertFalse(admits(incoming.copy(providerRenewal = null)))
                    route = false
                    assertTrue(choose(best).isEmpty())
                    assertFalse(admits(incoming))
                    route = true
                }
            }
    }

    @Test fun aChangedLanguageLabelDoesNotUndoTheMainTrackOfTheExactPlayingFile() {
        val context = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, first.id, detail.type.id,
            1, 1, detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), 8L)
        val old = direct(1).copy(bingeGroup = "addon|2160p|WEB-DL", videoSize = 1_500_123_456, description = "Language: English")
        val proof = requireNotNull(WatchedRelease.capture(old, video.copy(url = old.url!!, playbackContext = context),
            2160, "en", 1L))
        val fresh = old.copy(id = "fresh", nativePlaybackToken = "fresh", description = "Language: Japanese",
            url = "https://media.invalid/new/" + old.filename)
        for (strict in listOf(false, true)) {
            val filter = prefs.copy(preferredAudioOnly = strict, audioLanguages = listOf("en"))
            fun choices(row: StreamSource) = proof.playingCopies(listOf(group(row)), listOf(group(row)),
                detail, first, filter, "en") { false }
            assertEquals(listOf(fresh), choices(fresh))
            val relabelled = fresh.copy(bingeGroup = old.bingeGroup + "|Japanese")
            assertEquals(listOf(relabelled), choices(relabelled))
            assertTrue(choices(fresh.copy(bingeGroup = old.bingeGroup + "|Remux")).isEmpty())
            for (rejected in listOf(fresh.copy(videoSize = old.videoSize!! - 1),
                fresh.copy(url = "https://elsewhere.invalid/new/" + old.filename),
                fresh.copy(description = "Language: Japanese\nCommentary"),
                fresh.copy(filename = old.filename!!.replace("E01", "E02")),
                fresh.copy(requestHeaders = mapOf("Test" to "test")),
                fresh.copy(bingeGroup = "a different family"),
                fresh.copy(sourceInstallation = SourceInstallation()))) {
                assertTrue(rejected.id, choices(rejected).isEmpty())
            }
        }
    }

    @Test fun aPlayingCopyPrefersTheClosestPictureAndSizeWithinTheWatchedTeam() {
        val show = detail.copy(name = "The Interview")
        val context = PlaybackContext(PlaybackContext.Owner("p", true), show.id, first.id, show.type.id,
            1, 1, show.name, null, PlaybackContext.Provenance(null, null, false, null, null), 8L)
        fun row(team: String, tags: String = "1080p.WEB-DL", badge: String = "[RD+] 1080p",
                bytes: Long = 2_000_000_000L, text: String? = null) =
            direct(1, tags, "The.Interview", badge, "-$team").copy(id = team, nativePlaybackToken = "$team-$tags",
                videoSize = bytes, description = text)
        val old = row("Group")
        val proof = requireNotNull(WatchedRelease.capture(old, video.copy(url = old.url!!, playbackContext = context),
            1080, "en", 1L))
        fun picks(vararg rows: StreamSource): List<StreamSource> {
            val groups = listOf(group(*rows))
            return proof.playingCopies(groups, groups, show, first, prefs, "en") { false }
        }
        val peer = row("Flux")
        val same = row("Group", "2160p.WEB-DL", "[RD+] 4K", 7_000_000_000L)
        assertEquals(listOf(same, peer), picks(peer, same))
        for (tag in listOf("Audio: English", "MULTi", "DUAL")) {
            val big = row("Other", "2160p.WEB-DL", "[RD+] 4K", 60_000_000_000L, tag)
            val larger = row("Other", bytes = 3_500_000_000L, text = tag)
            for (alternate in listOf(big, larger)) {
                assertEquals(listOf(peer, alternate), picks(alternate, peer))
                assertEquals(listOf(peer, alternate), picks(peer, alternate))
            }
        }
        val label = row("Other", "WEB-DL", "[RD+]", text = "1080p")
        assertEquals(listOf(label), picks(label))
        for (wrong in listOf(label.copy(description = "720p"), label.copy(description = null),
            label.copy(description = "1080p / 720p"), row("Other", "Clip.1080p.WEB-DL"),
            row("Other", "Featurette.1080p.WEB-DL"))) assertEquals(listOf(peer), picks(wrong, peer))
    }

    @Test fun aStoppedEpisodeTriesVerifiedFreshCopiesInOrderAcrossServiceAndLinkChanges() = runBlocking {
        val context = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, first.id, detail.type.id,
            1, 1, detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), 8L)
        val owner = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        for (route in listOf("plain", "signed", "query")) {
            fun row(key: String, team: String = "-Group", badge: String = "[RD+] 4K") =
                direct(1, team = team, badge = badge).let { file ->
                    val address = when (route) {
                        "plain" -> "https://media.invalid/$key/" + file.filename
                        "signed" -> file.url + "?token=" + key.repeat(24)
                        else -> "https://media.invalid/$key?season=1&episode=1"
                    }
                    file.copy(id = "shared#$key", nativePlaybackToken = key, url = address)
                }
            val old = row("old")
            val mount = video.copy(url = old.url!!, playbackContext = context)
            val proof = requireNotNull(WatchedRelease.capture(old, mount, 2160, "en", 1L))
            val fresh = row("fresh")
            val second = row("copy", badge = "[TB+] 4K")
            val sibling = row("sibling", team = "-Other")
            fun choices(vararg rows: StreamSource, settings: SourcePrefsSnapshot = prefs, heard: String? = "en",
                        shown: List<StreamSource> = rows.toList(), failed: StreamSource? = null) =
                proof.playingCopies(listOf(group(*rows)), listOf(group(*shown.toTypedArray())),
                    detail, first, settings, heard) { it == failed }
            val ranked = choices(old, sibling, fresh, second)
            assertEquals(route, listOf(fresh, second, sibling), ranked)
            assertEquals(route, listOf(sibling), choices(sibling))
            assertEquals(route, listOf(sibling), choices(sibling, heard = null))
            assertNull(old.videoSize)
            val sameAddress = old.copy(nativePlaybackToken = "new")
            assertEquals(route, listOf(fresh, sameAddress, sibling), choices(sibling, sameAddress, fresh))
            assertEquals(route, listOf(second, sibling), choices(sibling, fresh, second, failed = fresh))
            assertEquals(route, listOf(fresh, second), choices(fresh, fresh.copy(id = "duplicate"), second))
            val attempted = mutableListOf<StreamSource>()
            val pick = BingeCandidates.firstVerified(ranked, { candidate, played ->
                played.matchesDirectEpisode(candidate, first, detail, owner)
            }) { candidate ->
                attempted += candidate
                if (candidate == fresh) Result.failure(IllegalStateException("Expired"))
                else Result.success(mount.copy(url = candidate.url!!))
            }
            assertEquals(listOf(fresh, second), attempted)
            assertEquals(second, pick?.first)
            val deliveries = EpisodeDeliveries("reply", ranked)
            val visible = listOf(group(*ranked.toTypedArray()))
            assertEquals(listOf(sibling), deliveries.next(second, "reply", visible) { false }.single().streams)
            assertTrue(deliveries.next(second, "changed", visible) { false }.isEmpty())
            assertTrue(deliveries.next(sibling, "reply", visible) { false }.isEmpty())
            for (bad in listOf(old, sibling.copy(nativePlaybackToken = old.nativePlaybackToken),
                sibling.copy(sourceInstallation = SourceInstallation()), sibling.copy(bingeGroup = "another"),
                sibling.copy(description = "Lang: de"), sibling.copy(filename = sibling.filename!!.replace("E01", "E02")),
                sibling.copy(url = "https://media.invalid/files?season=1&episode=2"),
                sibling.copy(url = "https://127.0.0.1/files"), sibling.copy(requestHeaders = mapOf("X-Test" to "no")),
                sibling.copy(filename = sibling.filename!!.replace("2160p", "720p")),
                sibling.copy(filename = sibling.filename!!.replace("Test.Series", "Other.Series"))))
                assertTrue("$route $bad", choices(bad).isEmpty())
            assertTrue(choices(fresh, fresh.copy(fileIdx = 2)).isEmpty())
            assertTrue(choices(fresh, heard = "de").isEmpty())
            assertTrue(choices(fresh, shown = emptyList()).isEmpty())
            val kid = prefs.copy(isKids = true)
            val stable = old.copy(nativePlaybackToken = "confirmed")
            assertEquals(route, listOf(stable, sibling), choices(sibling, stable))
            assertEquals(route, listOf(stable), choices(sibling, stable, settings = kid))
            assertEquals(route, listOf(fresh), choices(sibling, fresh, settings = kid))
            val repack = row("repacked").let {
                it.copy(filename = it.filename!!.replace("2160p", "REPACK.2160p"),
                    url = it.url!!.replace("2160p", "REPACK.2160p"))
            }
            assertEquals(route, listOf(repack), choices(sibling, repack, settings = kid))
            assertTrue(choices(sibling, settings = kid).isEmpty())
            assertTrue(choices(fresh.copy(sourceInstallation = SourceInstallation()), settings = kid).isEmpty())
            assertTrue(choices(sibling.copy(url = old.url)).isEmpty())
            assertTrue(choices(stable, failed = stable).isEmpty())
            assertTrue(choices(stable.copy(filename = sibling.filename)).isEmpty())
            assertTrue(choices(fresh, settings = prefs.copy(maxResolution = 1080)).isEmpty())
        }
    }

    @Test fun aProviderMayCreditTheTeamAfterTheEncoderInParentheses() {
        val live = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN),
            cloud = { it.isTorrent }, held = { it.isTorrent })
        val context = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, first.id, detail.type.id,
            first.season, first.episode, detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), 8L)
        for (route in listOf("news", "TB", "RD")) for (bits in listOf("", " 10bit")) {
            fun row(n: Int, name: String = "Test Series") = direct(n).copy(
                title = if (route == "news") "1080p" else "[$route+] 1080p",
                filename = "$name - S01E0$n - Title (1080p WEB-DL x265$bits Silence).mkv",
                url = null, isTorrent = route != "news",
                infoHash = if (route == "news") null else n.toString().repeat(40),
                nzbUrl = if (route == "news") "https://news.invalid/episode/$n.nzb" else null)
            val origin = row(1)
            val offered = row(2)
            for (stem in listOf("Test.Series.2025.S01E01.Title", "Test Series - S01E01", "Test Series - S01E01 - Title")) {
                val member = origin.copy(filename = "$stem (1080p WEB-DL x265$bits Silence).mkv")
                assertEquals("silence", StreamRanking.episodeFile(member).team)
            }
            val mounted = video.copy(url = "https://media.invalid/first", playbackContext = context)
            val proof = requireNotNull(WatchedRelease.capture(origin, mounted, 1080, "en", 2L))
            for (manual in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun choose(row: StreamSource): List<StreamSource> {
                    val groups = listOf(group(row))
                    return proof.freshEpisode(groups, groups, detail, next, prefs, false, releases, manual, live) { false }
                        .flatMap { it.streams }
                }
                assertEquals("$route $bits", listOf(offered), choose(offered))
                for (bad in listOf(row(3), row(2, "Another Series"), offered.copy(sourceInstallation = SourceInstallation()),
                    offered.copy(filename = offered.filename!!.replace("1080p", "720p"))))
                    assertTrue(choose(bad).isEmpty())
            }
        }
    }

    @Test fun aRenamedSingleUsenetVideoCanWitnessTheWatchedEpisodeAndItsVerifiedNext() {
        val owner = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val account = com.vortx.android.debrid.DebridOwnerToken(
            com.vortx.android.debrid.DebridOwnerScope.SignedOutLocal, 1L)
        val open = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN),
            owns = { it.owner == account && it.revision == 3L })
        val start = Episode("series:2:6", "Six", 2, 6)
        val target = Episode("series:2:7", "Seven", 2, 7)
        val meta = detail.copy(name = "Show", videos = listOf(start, target), releaseInfo = "2020-")
        fun row(n: Int): StreamSource {
            val name = "Show.S02E0$n.1080p.WEB-DL.DDP5.1.H.264-NTb.mkv"
            return watched.copy(id = "row-$n", title = "⚡ 1080p", filename = name, description = "$name\n1.4 GB",
                url = null, nzbUrl = "https://news.invalid/article/$n.nzb", nativePlaybackToken = "token-$n",
                videoSize = 1_400_000_000L, bingeGroup = "agg|1080p|WEB-DL|English")
        }
        fun playing(ep: Episode, leaf: String, single: Boolean = true, profile: String = "p",
                    tapped: Boolean = false): Playable {
            val n = ep.episode
            val context = PlaybackContext(PlaybackContext.Owner("p", true), meta.id, ep.id, meta.type.id,
                2, n, meta.name, null, PlaybackContext.Provenance(null, null, false, null, null), owner.revision)
            val receipt = com.vortx.android.debrid.ProviderRenewal(account, 3L, profile, true, "$n".repeat(32),
                com.vortx.android.debrid.DebridResolver.Episode(2, n), null, null, n,
                com.vortx.android.debrid.DebridResolver.DebridFile(2, "Folder/$leaf", leaf, 1_400_000_000L),
                soleArticleVideo = single, tappedArticle = tapped)
            return video.copy(url = "https://cdn.debrid.example/dl/9f8e7d6c5b4a39281706", title = "x",
                watchPartyVideoId = ep.id, episodeTitle = ep.title, playbackContext = context, providerRenewal = receipt)
        }
        val card = com.vortx.android.ui.viewmodel.EpisodePickAdmission(
            current = { true }, member = { WatchedRelease.permitsPickedMember(it, meta, target) },
            watchedPeer = false, peerGrant = { null }, accountCurrent = { true }, plan = { null })
        val alternate = "Serie.Original.S02E07.mkv"
        val chosen = playing(target, alternate)
        assertTrue(card.accepts(row(7), chosen))
        assertTrue("exact article file on a card", card.accepts(row(7), chosen.copy(title = alternate, url = episodeUrl(alternate))))
        assertFalse(card.accepts(row(7), chosen.copy(url = episodeUrl("Serie.Original.S02E08.mkv"))))
        assertFalse(card.accepts(row(7), chosen.copy(title = "Different.S02E07.mkv")))
        val posted = requireNotNull(row(6).filename)
        val members = listOf(posted, posted.replace("-NTb", ""), "s02e06.mkv", "ntb-show.s02e06.1080p.mkv",
            "show.206.1080p.web.h264-ntb.mkv", "9f86d081884c7d659a2feaa0c55ad006.mkv",
            "Show (2020) - S02E06.mkv", posted.replace("NTb", "FLUX"), "show.s02e06.1080p.web.h264-ntb.mkv",
            "Show - S02E06 - Title WEBDL-1080p.mkv", "Show.S02E06.1080p.BluRay.x264-NTb.mkv")
        for (member in members) for (place in listOf("watched", "next", "both")) for (voice in listOf("", "|English")) {
            val label = "$member $place $voice"
            fun publication(n: Int) = row(n).copy(bingeGroup = "agg|1080p|WEB-DL$voice")
            val incoming = publication(7)
            val list = listOf(group(publication(8), incoming))
            val seen = playing(start, if (place == "next") posted else member)
            val proof = requireNotNull(WatchedRelease.capture(publication(6), seen, 1080, "en", 2L)) { label }
            assertEquals(label, listOf(incoming), proof.freshEpisode(list, list, meta, target,
                prefs, false, releases, open = open) { false }.flatMap { it.streams })
            val resolved = playing(target, (if (place == "watched") posted else member).replace("06", "07"))
            assertTrue(label, proof.matchesResolvedEpisode(resolved, incoming, target, meta, owner, open))
        }
        val origin = row(6)
        val after = row(7)
        val groups = listOf(group(row(8), after))
        for (leaf in listOf("Serie.Original.S02E06.mkv", "06.mkv", "E06.mkv", "206.mkv", "s02e06.mkv", "ntb-show.s02e06.1080p.mkv",
            "show.206.1080p.web.h264-ntb.mkv",
            "Show (2020) - S02E06.mkv", "9f86d081884c7d659a2feaa0c55ad006.mkv")) {
            val mounted = playing(start, leaf)
            val proof = requireNotNull(WatchedRelease.capture(origin, mounted, 1080, "en", 2L)) { leaf }
            assertTrue(leaf, proof.providerEpisode)
            assertEquals(leaf, listOf(after), proof.freshEpisode(groups, groups, meta, target,
                prefs, false, releases, open = open) { false }.flatMap { it.streams })
            val nextLeaf = leaf.replace("06", "07")
            val resolved = playing(target, nextLeaf)
            fun accepts(member: Playable) = proof.matchesResolvedEpisode(member, after, target, meta, owner, open)
            assertTrue(leaf, accepts(resolved))
            assertTrue(leaf, accepts(resolved.copy(url = episodeUrl(nextLeaf))))
            assertTrue(leaf, accepts(resolved.copy(title = nextLeaf)))
            assertFalse(leaf, accepts(resolved.copy(title = "Other.S02E07.mkv")))
            assertFalse(leaf, accepts(resolved.copy(url = episodeUrl(nextLeaf) + "?episode=8")))
            assertFalse(leaf, accepts(resolved.copy(url = episodeUrl("Other.S02E07.mkv"))))
            assertFalse(leaf, accepts(playing(target, nextLeaf, single = false)))
            assertFalse(leaf, accepts(playing(target, nextLeaf, profile = "other")))
        }
        for (member in listOf("Alt.UK.S02E06.mkv", "Alt.2006.S02E06.mkv")) {
            val tapped = playing(start, member, tapped = true).copy(userForcedSource = true)
            val proof = requireNotNull(WatchedRelease.capture(origin, tapped, 1080, "en", 2L,
                advancingTo = target.id)) { member }
            assertEquals(member, start, proof.mountedEpisode(meta))
            assertEquals(member, listOf(after), proof.freshEpisode(groups, groups, meta, target,
                prefs, false, releases, open = open) { false }.flatMap { it.streams })
            assertFalse(member, proof.matchesResolvedEpisode(playing(target, member.replace("06.mkv", "07.mkv"),
                tapped = true), after, target, meta, owner, open))
        }
        val known = requireNotNull(WatchedRelease.capture(origin, playing(start, posted), 1080, "en", 2L))
        for (bad in listOf("08.mkv", "E08.mkv", "208.mkv",
            "Show.UK.S02E07.mkv", "Show.2006.S02E07.mkv", "Movie.2024.1080p.BluRay.x264-Team.mkv",
            "Interview.mkv", "Show.S02E07E08.mkv")) {
            assertFalse(bad, known.matchesResolvedEpisode(playing(target, bad), after, target, meta, owner, open))
        }
        val wrongYear = playing(start, "Show.2006.S02E06.mkv")
        assertNull(WatchedRelease.capture(origin, wrongYear.copy(mediaRef =
            com.vortx.android.model.MediaRef(true, season = 2, episode = 6, year = 2020)), 1080, "en", 2L))
        val unconfirmed = WatchedRelease.capture(origin, wrongYear, 1080, "en", 2L)
        assertNull(unconfirmed?.mountedEpisode(meta))
        assertFalse(unconfirmed?.matchesResolvedEpisode(playing(target, "S02E07.mkv"),
            after, target, meta, owner, open) == true)
        assertFalse(known.matchesResolvedEpisode(playing(target, "Show.2020.S02E07.mkv"),
            after, target, meta.copy(releaseInfo = null), owner, open))
        for (bad in listOf("s02e08.mkv", "ntb-show.s03e06.1080p.mkv", "show.208.1080p.web.h264-ntb.mkv",
            "Show (2020) - S02E06.Sample.mkv", "Other.S02E08.mkv")) {
            assertNull(bad, WatchedRelease.capture(origin, playing(start, bad), 1080, "en", 2L))
        }
    }

    @Test fun completeReleaseNamesAndBracketedResolutionsKeepTheActualMemberThroughNextAndTheDrawer() {
        val viewer = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val account = com.vortx.android.debrid.DebridOwnerToken(
            com.vortx.android.debrid.DebridOwnerScope.SignedOutLocal, 1L)
        val live = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN),
            cloud = { it.isTorrent }, held = { it.isTorrent }, owns = { it.owner == account && it.revision == 3L })
        val missed = mutableListOf<String>()
        for (kind in listOf("opaque", "direct", "ungrouped", "news", "held")) {
            val cloud = kind == "news" || kind == "held"
            for (format in listOf("neither", "before", "after", "bracket")) {
                val bracket = format == "bracket"
                val season = if (bracket) 4 else 2
                val show = if (bracket) "Dr. Stone" else "Severance"
                val start = Episode("series:$season:5", "Start", season, 5)
                val target = Episode("series:$season:6", "Finish", season, 6)
                val meta = detail.copy(name = show, videos = listOf(start, target))
                fun context(ep: Episode) = PlaybackContext(PlaybackContext.Owner("p", true), meta.id, ep.id, meta.type.id,
                    season, ep.episode, show, null, PlaybackContext.Provenance(null, null, false, null, null), viewer.revision)
                fun name(n: Int) = if (bracket) "[Team] Dr. Stone S4 - 0$n [1080p][AB12CD3$n].mkv"
                    else "Severance.S02E0$n.1080p.AMZN.WEB-DL.DDP5.1.H.264-NTb" +
                        if (format == (if (n == 5) "before" else "after")) ".mkv" else ""
                fun row(n: Int, file: String = name(n)) = watched.copy(id = "row-$n", title = "⚡ 1080p",
                    description = "$file\n⚡ 1.4 GB | English", filename = file, nativePlaybackToken = "token-$n",
                    bingeGroup = if (kind == "ungrouped" || bracket) null else "agg|1080p|WEB-DL|English",
                    url = when { cloud -> null; kind == "direct" -> episodeUrl(file); else -> "https://media.invalid/play/handout-$n" },
                    nzbUrl = if (kind == "news") "https://news.invalid/article/$n.nzb" else null,
                    infoHash = if (kind == "held") n.toString().repeat(40) else null, isTorrent = kind == "held")
                if (bracket && !cloud) continue
                val source = row(5)
                val mounted = video.copy(url = source.url ?: "https://cdn.invalid/first",
                    playbackContext = context(start), watchPartyVideoId = start.id)
                val proof = WatchedRelease.capture(source, mounted, 1080, "en", 2L)
                val label = "$kind/$format"
                if (proof == null) {
                    missed += "$label capture"
                    continue
                }
                val after = row(6)
                for (pick in listOf(null, ManualEpisodeTarget(target) { true })) {
                    fun choose(candidate: StreamSource): Boolean {
                        val raw = listOf(group(candidate))
                        val reading = prefs.copy(audioLanguages = listOf("en"), preferredAudioOnly = true)
                        return proof.freshEpisode(raw, StreamRanking.applyUserFilters(raw, reading), meta, target,
                            reading, false, releases, pick, live) { false }.flatMap { it.streams }.singleOrNull() === candidate
                    }
                    if (!choose(after)) missed += "$label pick=${pick != null}"
                    if (!bracket && kind != "ungrouped" && !choose(after.copy(description = "🗣️ English · Japanese")))
                        missed += "$label spoken list"
                    val file = name(6)
                    for (bad in listOf(row(7), row(6, file.replace(show, "Other Show")), row(6, file.replace("1080p", "720p")),
                        row(6, file.replace("1080p", "Sample.1080p")), row(6, file + ".exe"),
                        row(6, file.replace("1080p", "E07.1080p")), row(6, file.replace("1080p", "07.1080p")),
                        after.copy(sourceInstallation = SourceInstallation()),
                        after.copy(description = "Audio: French")))
                        if (choose(bad)) missed += "$label admitted ${bad.filename} ${bad.description}"
                }
                if (!cloud) continue
                val listed = name(6)
                val actual = if (listed.endsWith(".mkv")) listed else "$listed.mkv"
                fun admits(file: String, alias: String = file, single: Boolean = false): Boolean {
                    val receipt = com.vortx.android.debrid.ProviderRenewal(account, 3L, "p", kind == "news",
                        after.infoHash ?: "b".repeat(32), com.vortx.android.debrid.DebridResolver.Episode(season, 6),
                        null, null, 7, com.vortx.android.debrid.DebridResolver.DebridFile(2, file, alias, 500_000_000L),
                        soleArticleVideo = single)
                    val incoming = Playable("https://cdn.invalid/two", "1080p", playbackContext = context(target),
                        providerRenewal = receipt)
                    return proof.matchesResolvedEpisode(incoming, after, target, meta, viewer, live)
                }
                if (!admits(actual)) missed += "$label receipt"
                if (kind == "news") {
                    val renamed = actual.replace("NTb", "Other").replace("[Team]", "[Other]")
                    if (!admits(renamed, single = true) || !admits(renamed.replace("1080p", "720p"), single = true) ||
                        !admits("video.mkv", single = true) || admits("S02E08.mkv", single = true) ||
                        admits("Sample.mkv", single = true) || admits("video.mkv") ||
                        admits(renamed + ".exe", single = true)) missed += "$label single video"
                }
                if (admits(actual.replace("1080p", "720p")) || admits(actual + ".exe") ||
                    admits(actual.replace("NTb", "Other").replace("[Team]", "[Other]"))) missed += "$label wrong receipt"
                if (!listed.endsWith(".mkv") && (admits(listed) || admits("$listed.mp4", actual))) missed += "$label alias"
            }
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun pairedProviderMembersCanBothLackAReleaseTagButMustStillProveTheExactEdition() {
        val viewer = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val account = com.vortx.android.debrid.DebridOwnerToken(
            com.vortx.android.debrid.DebridOwnerScope.SignedOutLocal, 1L)
        val live = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN),
            cloud = { it.isTorrent }, owns = { it.owner == account && it.revision == 3L })
        for (news in listOf(true, false)) for ((show, season, name) in listOf(
            Triple("Dr. Stone", 4, "[SubsPlease] Dr. Stone - S04E05 (1080p) [AB12CD34].mkv"),
            Triple("Severance", 2, "Severance.S02E05.MULTi.1080p.WEB.H264-FW.mkv"),
            Triple("Severance", 2, "Severance S02E05 1080p WEB-DL.mkv"),
        )) {
            val start = Episode("series:$season:5", "Start", season, 5)
            val target = Episode("series:$season:6", "Finish", season, 6)
            val meta = detail.copy(name = show, videos = listOf(start, target))
            fun context(ep: Episode) = PlaybackContext(PlaybackContext.Owner("p", true), meta.id, ep.id, meta.type.id,
                season, ep.episode, show, null, PlaybackContext.Provenance(null, null, false, null, null), viewer.revision)
            val after = name.replace("E05", "E06").replace("AB12CD34", "BE56DE78")
            fun member(key: String, file: String = after) = watched.copy(id = key, title = "1080p", description = null,
                filename = file, nativePlaybackToken = key, url = null, bingeGroup = null,
                isTorrent = !news, infoHash = key.repeat(40).takeUnless { news },
                nzbUrl = if (news) "https://news.invalid/item/$key.nzb" else null)
            val origin = member("a", name).copy(videoSize = 1_400_000_000L)
            val mounted = video.copy(watchPartyVideoId = start.id, url = "https://cdn.invalid/one",
                playbackContext = context(start))
            val quiet = member("b").copy(title = "1080p [TB+]")
            val best = member("c").copy(description = "Audio: English")
            val wrong = member("d").copy(description = "Audio: German")
            val receipt = com.vortx.android.debrid.ProviderRenewal(account, 3L, "p", news,
                if (news) "b".repeat(32) else quiet.infoHash!!,
                com.vortx.android.debrid.DebridResolver.Episode(season, 6), null, null, 7,
                com.vortx.android.debrid.DebridResolver.DebridFile(2, after, after, 500_000_000L))
            val incoming = Playable("https://cdn.invalid/two", "1080p", playbackContext = context(target),
                providerRenewal = receipt)
            val mismatch = when {
                season == 4 -> after.replace("SubsPlease", "OtherSubs")
                "-FW" in after -> after.replace("-FW", "-FX")
                else -> after.replace(".mkv", ".H264-FLUX.mkv")
            }
            for (language in listOf("en", null)) {
                val proof = requireNotNull(WatchedRelease.capture(origin, mounted, 1080, language, 1L)) { name }
                assertTrue(name, proof.providerEpisode)
                assertTrue(name, proof.matchesResolvedEpisode(incoming, quiet, target, meta, viewer, live))
                assertFalse(proof.matchesResolvedEpisode(incoming.copy(playbackContext = context(start)),
                    quiet, target, meta, viewer, live))
                assertTrue(proof.eligible(listOf(group(quiet)), target, 1L, releases) { false }.isEmpty())
                for (pick in listOf(null, ManualEpisodeTarget(target) { true })) {
                    fun choose(vararg rows: StreamSource, reading: SourcePrefsSnapshot = prefs,
                               open: EpisodePlaybackAccess? = live): List<StreamSource> {
                        val raw = listOf(group(*rows))
                        return proof.freshEpisode(raw, raw, meta, target, reading, false, releases, pick, open) { false }
                            .flatMap { it.streams }
                    }
                    assertEquals(name, listOf(best, quiet, wrong), choose(wrong, quiet, best))
                    val full = best.copy(videoSize = 1_400_000_000L)
                    val tiny = quiet.copy(videoSize = 60_000_000L, description = "Audio: English")
                    assertTrue(name, choose(tiny).isEmpty())
                    assertEquals(name, listOf(full), choose(tiny, full))
                    if ("-FW" in after) {
                        val recap = tiny.copy(filename = after.replace(".MULTi", ".Recap.MULTi"))
                        assertEquals(name, listOf(full), choose(recap, full))
                    }
                    assertEquals(name, listOf(quiet), choose(quiet))
                    val unlabelled = member("f", after.replace(".MULTi.", "."))
                    assertEquals(name, listOf(unlabelled), choose(unlabelled))
                    assertEquals(name, listOf(wrong), choose(wrong))
                    assertTrue(choose(wrong, reading = prefs.copy(preferredAudioOnly = true,
                        audioLanguages = listOf("en"))).isEmpty())
                    assertTrue(choose(quiet, open = null).isEmpty())
                    if (!news) assertTrue(choose(quiet, open = EpisodePlaybackAccess(peerPlay = { true })).isEmpty())
                    for (bad in listOf(member("e", mismatch), member("e", after.replace("E06", "E07")),
                        member("e", after.replace("1080p", "720p")), member("e", after.replace("1080p", "Sample.1080p")),
                        member("e", after.replace(show, "Wrong Show")), quiet.copy(title = "[TB download]"),
                        quiet.copy(title = "[TB+] [RD+] 1080p"), quiet.copy(description = "S0${season}E07"),
                        quiet.copy(sourceInstallation = SourceInstallation()))) {
                        assertTrue(bad.filename, choose(bad).isEmpty())
                    }
                }
            }
        }
    }

    @Test fun providerFallbackKeepsTheVerifiedFamilyAndVoiceThroughResolution() {
        val viewer = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val account = com.vortx.android.debrid.DebridOwnerToken(
            com.vortx.android.debrid.DebridOwnerScope.SignedOutLocal, 1L)
        val intent = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN)
        val live = EpisodePlaybackAccess(mainAudio = intent, cloud = { it.isTorrent },
            owns = { it.owner == account && it.profile == "p" && it.revision == 3L })
        val locked = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf("en"))
        fun context(ep: Episode) = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, ep.id, detail.type.id,
            1, ep.episode, detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), viewer.revision)
        val base = "agg|2160p|WEB-DL"
        for (news in listOf(false, true)) for (indexed in listOf(false, true)) {
            if (news && indexed) continue
            fun member(n: Int, key: String, team: String, suffix: String = ""): StreamSource {
                val item = direct(n, badge = "4K", team = team).copy(id = key, nativePlaybackToken = key, url = null,
                    bingeGroup = if (indexed) null else base + suffix, infoHash = key.repeat(40).takeUnless { news },
                    isTorrent = !news, fileIdx = if (indexed) 3 else null,
                    usenetKnownHash = if (news) key.repeat(32) else null,
                    nzbUrl = if (news) "https://news.invalid/item/$key.nzb" else null)
                return if (indexed) item.withDeclaredIndex(3) else item
            }
            val origin = member(1, "a", "-NTb", "|English")
            val proof = requireNotNull(WatchedRelease.capture(origin, video.copy(url = "https://cdn.invalid/one",
                playbackContext = context(first)), 2160, "en", 1L))
            val other = member(2, "b", "-FLUX")
            val heard = member(2, "c", "-FLUX", "|English").let {
                if (indexed) it.copy(description = "Audio: English").withDeclaredIndex(3) else it
            }
            val quiet = member(2, "d", "-NTb", "|Multi")
            val foreign = member(2, "e", "-NTb", "|French").let {
                if (indexed) it.copy(description = "Audio: French").withDeclaredIndex(3) else it
            }
            val otherName = requireNotNull(other.filename)
            val receipt = com.vortx.android.debrid.ProviderRenewal(account, 3L, "p", news,
                if (news) "b".repeat(32) else other.infoHash!!, com.vortx.android.debrid.DebridResolver.Episode(1, 2),
                other.fileIdx, null, 7, com.vortx.android.debrid.DebridResolver.DebridFile(2, otherName, otherName, 500_000_000L))
            val incoming = Playable("https://cdn.invalid/two", "4K", playbackContext = context(next), providerRenewal = receipt)
            assertTrue(proof.matchesResolvedEpisode(incoming, other, next, detail, viewer, live))
            assertFalse(proof.matchesResolvedEpisode(incoming.copy(playbackContext = context(first)), other, next, detail, viewer, live))
            assertFalse(proof.matchesResolvedEpisode(incoming, heard, next, detail, viewer, live))
            assertFalse(proof.namedEpisode(other, next))
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun choose(vararg rows: StreamSource, reading: SourcePrefsSnapshot = prefs,
                           deliberate: Boolean = true, hidden: StreamSource? = null): List<StreamSource> {
                    val raw = listOf(group(*rows))
                    val shown = listOf(group(*rows.filterNot { it === hidden }.toTypedArray()))
                    return proof.freshEpisode(raw, shown, detail, next, reading, false, releases, pick, live,
                        deliberate = deliberate) { false }.flatMap { it.streams }
                }
                assertEquals(listOf(heard, foreign), choose(foreign, heard))
                for (line in listOf("Test Series UK, 1.4 GB", "Test Series | Test Series UK")) {
                    val conflict = quiet.copy(description = line + "\n" + quiet.filename)
                        .let { if (indexed) it.withDeclaredIndex(3) else it }
                    assertTrue("$news $indexed $line", choose(conflict).isEmpty())
                }
                for (note in listingNotes) {
                    fun StreamSource.withNote() = copy(description = filename + "\n" + note)
                        .let { if (indexed) it.withDeclaredIndex(3) else it }
                    val played = origin.withNote()
                    val row = quiet.withNote()
                    val saved = WatchedRelease.capture(played, video.copy(url = "https://cdn.invalid/one",
                        playbackContext = context(first)), 2160, "en", 1L)
                    val groups = listOf(group(row))
                    val chosen = saved?.freshEpisode(groups, groups, detail, next, prefs, false, releases,
                        pick, live, deliberate = true) { false }?.flatMap { it.streams }
                    assertEquals("$news $indexed $note", listOf(row), chosen)
                }
                val voiceInFile = foreign.copy(filename = foreign.filename!!.replace("2160p", "GERMAN.2160p"),
                    bingeGroup = if (indexed) null else "$base|German", description = "Audio: German")
                    .let { if (indexed) it.withDeclaredIndex(3) else it }
                assertEquals(listOf(heard, voiceInFile), choose(voiceInFile, heard))
                assertEquals(listOf(quiet, heard, other, foreign), choose(foreign, other, heard, quiet))
                assertEquals(listOf(quiet, heard, other), choose(foreign, other, heard, quiet, reading = locked))
                assertEquals(listOf(other), choose(other))
                if (pick == null) assertEquals(listOfNotNull(other.takeUnless { indexed }), choose(other, deliberate = false))
                assertTrue(choose(other, hidden = other).isEmpty())
                assertTrue(choose(other, reading = prefs.copy(isKids = true)).isEmpty())
                if (indexed) assertTrue(choose(other.copy()).isEmpty())
                for (bad in listOf(member(3, "f", "-FLUX"), other.copy(bingeGroup = "unrelated"),
                    other.copy(sourceInstallation = SourceInstallation()), other.copy(description = "Audio: French"),
                    other.copy(filename = otherName.replace("2160p", "1080p")),
                    other.copy(filename = otherName.replace("WEB-DL", "WEBRip")),
                    other.copy(filename = otherName.replace("Test.Series", "Another.Show")),
                    other.copy(filename = otherName.replace("2160p", "Recap.2160p")))) {
                    assertTrue(choose(if (indexed) bad.withDeclaredIndex(3) else bad).isEmpty())
                }
            }
        }
    }

    @Test fun providerOrdinalsNeedTwoFirstSeasonMembersAndAnUnambiguousCatalogue() {
        val access = EpisodePlaybackAccess(cloud = { it.isTorrent })
        val context = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, first.id, detail.type.id,
            1, 1, detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), 8L)
        for (news in listOf(true, false)) for (credit in listOf("[SubsPlease] ", "")) {
            fun member(n: Int, key: String): StreamSource {
                val file = "${credit}Test Series - 0$n (2160p).mkv"
                return direct(n, badge = "4K").copy(filename = file, url = null, bingeGroup = null,
                    infoHash = key.repeat(40).takeUnless { news }, isTorrent = !news,
                    nzbUrl = if (news) "https://news.invalid/$key.nzb" else null)
            }
            val origin = member(1, "a")
            val row = member(2, "b")
            val proof = requireNotNull(WatchedRelease.capture(origin, video.copy(url = "https://cdn.invalid/one",
                playbackContext = context), 2160, "en", 1L))
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun choose(file: StreamSource): List<StreamSource> {
                    val raw = listOf(group(file))
                    return proof.freshEpisode(raw, raw, detail, next, prefs, false, releases, pick, access) { false }
                        .flatMap { it.streams }
                }
                assertEquals(listOf(row), choose(row))
                for (bad in listOf(member(3, "c"), row.copy(filename = "Another Series - 02 (2160p).mkv"),
                    row.copy(filename = "${credit}Test Series - 02-03 (2160p).mkv"),
                    row.copy(filename = "${credit}Test Series - 02 (2160p) [Bonus].mkv"),
                    row.copy(filename = "${credit}Test Series - S01E02 (2160p).mkv"),
                    row.copy(description = "Test Series S02E02"))) assertTrue(choose(bad).isEmpty())
            }
        }
    }

    @Test fun aDirectFileCanReadOnlyAnIndependentlyMarkedAndAuthorizedCloudSibling() {
        val origin = direct(1, badge = "4K")
        val mounted = video.copy(url = origin.url!!)
        val proof = requireNotNull(WatchedRelease.capture(origin, mounted, 2160, "en", 2L))
        val row = direct(2, badge = "[TB+] 4K").copy(url = null, isTorrent = true, infoHash = "b".repeat(40))
        val live = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN),
            cloud = { true })
        for (picked in listOf(null, ManualEpisodeTarget(next) { true })) {
            fun select(vararg rows: StreamSource, open: EpisodePlaybackAccess? = live): List<StreamSource> {
                val published = listOf(group(*rows))
                return proof.freshEpisode(published, published, detail, next, prefs, false, releases, picked, open) { false }
                    .flatMap { it.streams }
            }
            assertEquals(listOf(row), select(row))
            assertTrue(select(row, open = EpisodePlaybackAccess(peerPlay = { true })).isEmpty())
            assertTrue(select(row, open = null).isEmpty())
            for (bad in listOf(row.copy(title = "4K"), row.copy(title = "[TB]"), row.copy(title = "[TB download]"),
                row.copy(filename = origin.filename), row.copy(infoHash = null), row.copy(sourceInstallation = SourceInstallation()),
                row.copy(filename = row.filename!!.replace("-Group", "-Other")))) assertTrue(select(bad).isEmpty())
        }
    }

    @Test fun compareFullEpisodesAcrossApprovedCloudAndDirectChoices() {
        val open = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN,
            allowOtherMain = true), cloud = { true })
        val failures = mutableListOf<String>()
        for (size in listOf(null, 1_400_000_000L)) for (manual in listOf(false, true)) {
            val origin = direct(1, badge = "4K").copy(videoSize = size)
            val proof = requireNotNull(WatchedRelease.capture(origin, video.copy(url = origin.url!!), 2160, "en", 2L))
            val cloud = direct(2, badge = "[TB+] 4K").copy(id = "cloud", nativePlaybackToken = "cloud",
                url = null, isTorrent = true, infoHash = "b".repeat(40), videoSize = 1_400_000_000L)
            val extra = cloud.copy(filename = cloud.filename!!.replace(".2160p", ".Recap.2160p"), videoSize = 60_000_000L)
            val clip = direct(2, "Recap.2160p.WEB-DL", badge = "4K").copy(videoSize = 60_000_000L)
            val other = direct(2, team = "-Other", badge = "4K").copy(videoSize = 1_500_000_000L, description = "Audio: English")
            fun select(vararg files: StreamSource, hidden: StreamSource? = null, failed: StreamSource? = null,
                       episode: Episode = next): StreamSource? {
                val rows = listOf(group(*files))
                val visible = listOf(group(*files.filterNot { it == hidden }.toTypedArray()))
                val meta = detail.copy(videos = listOf(first, episode))
                return proof.freshEpisode(rows, visible, meta, episode, prefs, false, releases,
                    if (manual) ManualEpisodeTarget(episode) { true } else null, open) { it == failed }
                    .flatMap { it.streams }.firstOrNull()
            }
            val case = "watched=$size manual=$manual"
            if (select(other) != other) failures += "alternative alone $case"
            if (select(extra) != null) failures += "recap $case"
            val cloudRecap = extra.copy(videoSize = null)
            val directRecap = clip.copy(videoSize = null)
            if (select(cloudRecap, other) != other || select(other, cloudRecap) != other)
                failures += "unmeasured cloud recap $case"
            if (select(directRecap, cloud) != cloud || select(cloud, directRecap) != cloud)
                failures += "unmeasured direct recap $case"
            if (select(cloudRecap, other, episode = next.copy(title = "Recap")) != cloudRecap)
                failures += "real unmeasured caption $case"
            if (size != null) {
                val shorter = extra.copy(videoSize = 400_000_000L)
                if (select(shorter, other) != other || select(other, shorter) != other)
                    failures += "known shorter recap $case"
            }
            val translated = extra.copy(videoSize = 1_400_000_000L)
            if (select(translated, other) != other || select(translated) != null) failures += "full recap $case"
            if (select(translated, other, episode = next.copy(title = "Recap")) != translated)
                failures += "full confirmed caption $case"
            if (select(extra, episode = next.copy(title = "Recap")) != extra) failures += "actual caption $case"
            for (alternative in listOf(clip, other)) {
                if (select(alternative, cloud) != cloud || select(cloud, alternative) != cloud)
                    failures += "cloud vs " + alternative.filename + " $case"
            }
            val foreign = cloud.copy(description = "Audio: German")
            if (select(foreign, other) != other) failures += "preferred audio $case"
            if (select(cloud, other, hidden = cloud) != other) failures += "hidden $case"
            if (select(cloud, other, failed = cloud) != other) failures += "failed $case"
        }
        assertTrue(failures.toString(), failures.isEmpty())
    }

    @Test fun grouplessIndexedPeersStillNeedALivePeerGesture() {
        fun member(n: Int, key: String) = direct(n, badge = "4K").copy(url = null, isTorrent = true,
            infoHash = key.repeat(40), fileIdx = 1, bingeGroup = null).withDeclaredIndex(1)
        val origin = member(1, "a")
        val row = member(2, "b")
        val mounted = video.copy(isTorrent = true, viaStreamingServer = true,
            url = "http://127.0.0.1:11470/${origin.infoHash}/1")
        assertTrue(WatchedRelease.supportsEpisodePick(origin, servedPeer = true))
        val proof = requireNotNull(WatchedRelease.capture(origin, mounted, 2160, "en", 2L))
        var tapped = true
        val live = EpisodePlaybackAccess(peerPlay = { tapped })
        for (picked in listOf(null, ManualEpisodeTarget(next) { tapped })) {
            fun offer(item: StreamSource): List<StreamSource> {
                val groups = listOf(group(item))
                return proof.freshEpisode(groups, groups, detail, next, prefs, false, releases, picked, live) { false }
                    .flatMap { it.streams }
            }
            assertEquals(listOf(row), offer(row))
            assertTrue(offer(row.copy()).isEmpty())
            assertTrue(offer(row.copy(filename = row.filename!!.replace("-Group", "-Other")).withDeclaredIndex(1)).isEmpty())
            assertTrue(offer(member(3, "c")).isEmpty())
            tapped = false
            assertTrue(offer(row).isEmpty())
            tapped = true
        }
    }

    @Test fun anExplicitUngroupedPeerPickKeepsTheWatchedReleaseBeforeACompatibleFallback() {
        val failures = mutableListOf<String>()
        for (anonymous in listOf(false, true)) {
            fun member(n: Int, key: String, team: String = "-NTb", extra: String = ""): StreamSource {
                val name = if (anonymous) "Test.Series - S01E0$n - Title $n (2160p WEB-DL x265 10bit$extra Silence).mkv"
                    else "Test.Series.S01E0$n.2160p.WEB-DL.x265$extra$team.mkv"
                return direct(n, badge = "4K").copy(id = key, nativePlaybackToken = key,
                    url = null, isTorrent = true, filename = name, infoHash = key.repeat(40), fileIdx = 3,
                    bingeGroup = null).withDeclaredIndex(3)
            }
            val origin = member(1, "a")
            val row = member(2, "b")
            val mounted = video.copy(isTorrent = true, viaStreamingServer = true,
                url = "http://127.0.0.1:11470/" + origin.infoHash + "/3")
            val proof = WatchedRelease.capture(origin, mounted, 2160, "en", 2L)
            if (proof == null) {
                failures += "no mount anonymous=$anonymous"
                continue
            }
            var tapped = true
            val access = EpisodePlaybackAccess(peerPlay = { tapped },
                mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN))
            for (picked in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun offer(vararg files: StreamSource): List<StreamSource> {
                    val groups = listOf(group(*files))
                    return proof.freshEpisode(groups, groups, detail, next, prefs, false, releases, picked, access) { false }
                        .flatMap { it.streams }
                }
                val case = "anonymous=$anonymous manual=" + (picked != null)
                if (offer(row) != listOf(row)) failures += "same $case"
                if (anonymous) {
                    fun withoutTrack(file: StreamSource): List<StreamSource> {
                        val rows = listOf(group(file))
                        return proof.freshEpisode(rows, rows, detail, next, prefs.copy(preferredAudioOnly = true),
                            false, releases, picked, EpisodePlaybackAccess(peerPlay = { tapped })) { false }
                            .flatMap { it.streams }
                    }
                    if (withoutTrack(row) != listOf(row)) failures += "no language tag $case"
                    if (withoutTrack(member(2, "d", extra = " German")).isNotEmpty()) failures += "different voice $case"
                    if (offer(member(2, "c", extra = " Edition")).isNotEmpty()) failures += "changed $case"
                } else {
                    val sibling = member(2, "c", "-FLUX")
                    if (offer(sibling) != listOf(sibling)) failures += "fallback $case"
                    if (offer(sibling, row) != listOf(row)) failures += "order $case"
                    if (offer(member(2, "c", "-FLUX", ".German")).isNotEmpty()) failures += "voice $case"
                    if (offer(sibling.copy(sourceInstallation = SourceInstallation()).withDeclaredIndex(3)).isNotEmpty())
                        failures += "owner $case"
                }
                if (offer(member(3, "c")).isNotEmpty()) failures += "episode $case"
                tapped = false
                if (offer(row, member(2, "c", "-FLUX")).isNotEmpty()) failures += "no tap $case"
                tapped = true
            }
        }
        assertEquals(emptyList<String>(), failures)
    }

    @Test fun plainIndexedPeersCanFollowOnlyTheSameVerifiedPeerClassOnAnExplicitEpisodePick() {
        val owner = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val context = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, next.id, detail.type.id, 1, 2,
            "Series", null, PlaybackContext.Provenance(null, null, false, null, null), owner.revision)
        val server = "http://127.0.0.1:11470"
        for (label in listOf(".English", "")) for (myAudio in listOf(true, false)) {
            fun peer(source: StreamSource, episode: Int, hash: String) = source.copy(
                title = "4K", description = null, url = null, isTorrent = true, infoHash = hash.repeat(40), fileIdx = 0,
                bingeGroup = "watched", filename = "Test.Series.S01E0$episode.2160p.WEB-DL$label.HEVC-Group.mkv"
            ).withDeclaredIndex(0)
            val origin = peer(watched, 1, "a")
            val row = peer(candidate, 2, "b")
            val mounted = video.copy(isTorrent = true, viaStreamingServer = true, url = "$server/${origin.infoHash}/0")
            val resolved = mounted.copy(url = "$server/${row.infoHash}/0", playbackContext = context)
            assertFalse(WatchedRelease.supportsEpisodePick(origin))
            assertTrue(WatchedRelease.supportsEpisodePick(origin, servedPeer = true))
            val proof = requireNotNull(WatchedRelease.capture(origin, mounted, 2160, null, 2L))
            val reading = prefs.copy(preferredAudioOnly = myAudio)
            fun choose(vararg rows: StreamSource, tapped: Boolean = true, manual: Boolean = false) =
                proof.freshEpisode(listOf(group(*rows)), listOf(group(*rows)), detail, next, reading, false, releases,
                    if (manual) ManualEpisodeTarget(next) { tapped } else null, open = EpisodePlaybackAccess(peerPlay = { tapped })) { false }.flatMap { it.streams }
            assertTrue(proof.stablePeerGroup)
            assertTrue(choose(row, tapped = false).isEmpty())
            assertTrue(proof.freshEpisode(listOf(group(row)), listOf(group(row)), detail, next, reading, false,
                releases) { false }.isEmpty())
            val tap = EpisodePlaybackAccess(peerPlay = { true })
            assertTrue(proof.matchesResolvedEpisode(resolved, row, next, detail, owner, tap))
            assertFalse(proof.matchesResolvedEpisode(resolved, row, next, detail, owner, EpisodePlaybackAccess()))
            for (wrong in listOf(resolved.copy(url = mounted.url), resolved.copy(url = "$server/${row.infoHash}/1"),
                resolved.copy(url = "http://elsewhere.invalid/${row.infoHash}/0"),
                resolved.copy(playbackContext = context.copy(videoId = first.id)), resolved.copy(isTorrent = false),
                resolved.copy(viaStreamingServer = false), resolved.copy(providerAdmission = { false }))) {
                assertFalse(proof.matchesResolvedEpisode(wrong, row, next, detail, owner, tap))
            }
            assertEquals(listOf(row), choose(row))
            assertEquals(listOf(row), choose(row, manual = true))
            assertTrue(choose(row, tapped = false, manual = true).isEmpty())
            assertTrue(proof.eligible(listOf(group(row)), next, 2L, releases) { false }.isEmpty())
            assertFalse(proof.permits(resolved.copy(isTorrent = false)))
            assertFalse(StreamRanking.admitsBingeSource(row, null, keepInstantSource = true))
            assertTrue(StreamRanking.admitsBingeSource(row, null, keepInstantSource = false))
            assertTrue(choose(row.copy()).isEmpty()) // Index was not witnessed as an integer.
            for (wrong in listOf(row.copy(infoHash = origin.infoHash), row.copy(fileIdx = null),
                row.copy(sourceInstallation = SourceInstallation()), row.copy(bingeGroup = "another"),
                row.copy(addon = "another"), row.copy(title = "[RD+] 4K"), row.copy(accountConfirmedCacheRevision = 2L),
                row.copy(filename = origin.filename), row.copy(filename = row.filename?.replace("Group", "Wrong")),
                row.copy(filename = row.filename?.replace("2160p", "1080p")), row.copy(url = candidate.url),
                row.copy(liveEvidence = true), row.copy(communityJsTransport = true), row.copy(infoHash = "invalid"))) {
                assertTrue(choose(wrong.withDeclaredIndex(0)).isEmpty())
            }
            assertTrue(choose(row, row.copy(filename = origin.filename).withDeclaredIndex(0)).isEmpty())
            val samePack = row.copy(infoHash = origin.infoHash, fileIdx = 2).withDeclaredIndex(2)
            assertEquals(listOf(samePack), choose(samePack))
        }
    }

    @Test fun directResolutionMustStillMatchTheEpisodeFileAndOwner() {
        val owner = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val context = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, next.id, detail.type.id, 1, 2,
            "Series", null, PlaybackContext.Provenance(null, null, false, null, null), owner.revision)
        val resolved = Playable(requireNotNull(candidate.url), "Second", playbackContext = context)
        fun accepts(media: Playable) = media.matchesDirectEpisode(candidate, next, detail, owner)
        assertTrue(accepts(resolved))
        for (other in listOf(context.copy(videoId = first.id), context.copy(episode = 1), context.copy(season = 2),
            context.copy(contentId = "other"), context.copy(type = "movie"), context.copy(nativeSessionRevision = 9L),
            context.copy(owner = context.owner.copy(profileId = "other")),
            context.copy(owner = context.owner.copy(usesEngineHistory = false)))) {
            assertFalse(accepts(resolved.copy(playbackContext = other)))
        }
        assertFalse(accepts(resolved.copy(playbackContext = null)))
        assertFalse(accepts(resolved.copy(url = video.url)))
        assertFalse(accepts(resolved.copy(transportUrl = video.url)))
        assertFalse(accepts(resolved.copy(viaStreamingServer = true)))
        assertFalse(accepts(resolved.copy(audioUrl = video.url)))
        assertFalse(accepts(resolved.copy(isLive = true)))
        assertFalse(accepts(resolved.copy(isTorrent = true)))
        assertFalse(accepts(resolved.copy(userForcedSource = true)))
        assertFalse(accepts(resolved.copy(headers = mapOf("Referer" to "invalid"))))
    }

    @Test fun unlabelledWatchedAndNextCanContinueOnlyAfterConfirmedPlaybackAndRefind() = runBlocking {
        assertTrue(WatchedRelease.observeEpisodeAudio(watched))
        assertFalse(WatchedRelease.observeEpisodeAudio(watched.copy(sourceInstallation = null)))
        assertFalse(WatchedRelease.observeEpisodeAudio(watched.copy(nativePlaybackToken = null)))
        assertFalse(WatchedRelease.observeEpisodeAudio(watched.copy(isTorrent = true)))
        assertNull(WatchedRelease.capture(watched, video, 2160, "en", 2L))
        val proof = requireNotNull(WatchedRelease.capture(watched, video, 2160, "en", 2L, observedEnglish = true))
        val old = candidate.copy(url = "https://media.invalid/stale", nativePlaybackToken = "old")
        var refreshes = 0
        var attempts = 0
        var misses = 0
        var row = old
        val actual = EpisodeResolutionBudget().collectRanked(true, { true }, {
            refreshes++
            row = candidate
            true
        }, afterFreshMiss = {
            misses++
            fresh(row)
        }) {
            attempts++
            proof.eligible(listOf(group(row)), next, 2L, releases) { false }.flatMap { it.streams }
        }
        assertEquals(listOf(candidate), actual)
        assertEquals(1, refreshes)
        assertEquals(2, attempts)
        assertEquals(1, misses)
        assertEquals(listOf(candidate), fresh(candidate))
        val same = candidate.copy(bingeGroup = watched.bingeGroup)
        assertEquals(listOf(same), fresh(same))
        val labelled = candidate.copy(title = candidate.title + "\nAudio: ENG")
        val labelledOrigin = watched.copy(title = watched.title + "\nAudio: ENG")
        assertEquals("en", StreamRanking.continuityLanguage(labelledOrigin))
        assertEquals("en", StreamRanking.continuityLanguage(labelled))
        assertEquals(listOf(labelled), fresh(labelled, source = labelledOrigin))
        assertTrue(fresh(labelled.copy(bingeGroup = watched.bingeGroup), source = labelledOrigin).isEmpty())
        assertTrue(fresh(candidate, source = watched.copy(addon = "Elsewhere")).isEmpty())
        assertTrue(fresh(candidate, current = false).isEmpty())
        assertTrue(fresh(candidate, visible = listOf(old)).isEmpty())
        assertTrue(fresh(candidate, failed = { true }).isEmpty())
        assertTrue(fresh(candidate, reading = prefs.copy(isKids = true)).isEmpty())
        assertTrue(fresh(candidate, reading = prefs.copy(preferredAudioOnly = true)).isEmpty())
        assertTrue(fresh(candidate, reading = prefs.copy(maxResolution = 1080)).isEmpty())
    }

    @Test fun aProvenStableDirectGroupDoesNotRequireALanguageLabel() {
        val origin = watched.copy(addon = "Fixture", title = "Easynews 2160p", description = null,
            filename = "Test.Series.S01E01.2160p.WEB-DL.x265-FLUX.mkv", bingeGroup = "stable")
        val row = candidate.copy(addon = origin.addon, title = origin.title, description = null,
            filename = "Test.Series.S01E02.2160p.WEB-DL.x265-FLUX.mkv", bingeGroup = origin.bingeGroup)
        val played = video.copy(userForcedSource = true)
        assertTrue(WatchedRelease.observeEpisodeAudio(origin))
        val unknown = requireNotNull(WatchedRelease.capture(origin, played, 2160, null, 2L))
        assertNull(unknown.language)
        val same = listOf(StreamGroup(origin.addon, listOf(origin), "https://addon.invalid"))
        assertEquals(listOf(origin), unknown.eligible(same, null, 2L, releases) { false }.flatMap { it.streams })
        assertTrue(unknown.eligible(same, next, 2L, releases) { false }.isEmpty())
        assertNull(WatchedRelease.capture(origin, played, 2160, "fr", 2L, observedEnglish = true))
        fun match(vararg rows: StreamSource, source: StreamSource = origin, heard: Boolean = true,
                  reading: SourcePrefsSnapshot = prefs, meta: MetaDetail = detail, visible: List<StreamSource> = rows.toList()
        ): List<StreamSource> {
            val proof = WatchedRelease.capture(source, played, 2160, "en", 2L, observedEnglish = heard) ?: return emptyList()
            assertTrue(proof.stableDirectGroup)
            fun grouped(items: List<StreamSource>) = listOf(StreamGroup(source.addon, items, "https://addon.invalid"))
            return proof.freshEpisode(grouped(rows.toList()), grouped(visible), meta, next, reading, heard, releases) { false }
                .flatMap { it.streams }
        }
        val file = requireNotNull(row.filename)
        val otherTeam = row.copy(filename = file.replace("FLUX", "OTHER"), url = "https://media.invalid/other",
            nativePlaybackToken = "other")
        assertEquals(listOf(row), match(row, otherTeam))
        val caption = row.copy(title = "Easynews 2160p English Subs")
        assertEquals(listOf(caption), match(caption))
        val labelled = origin.copy(title = origin.title + "\nAudio: ENG")
        assertEquals(listOf(row), match(row, source = labelled))
        assertEquals(listOf(row), match(row, source = labelled, heard = false))
        assertEquals(listOf(row), match(row, heard = false))
        for (preferredOnly in listOf(false, true)) {
            val reading = prefs.copy(preferredAudioOnly = preferredOnly, audioLanguages = listOf("en"))
            for (value in listOf("und", "Unknown", "UND", "MULTI", "Dual Audio", "EN/FR", "MULTi VFF", "AAC 5.1")) {
                val noLabel = row.copy(title = row.title + "\nAudio: $value")
                assertEquals(value, listOf(noLabel), match(noLabel, source = origin.copy(title = noLabel.title),
                    heard = false, reading = reading))
            }
            assertEquals(listOf(row), match(row, reading = reading))
            assertEquals(listOf(row), match(row, source = labelled, heard = false, reading = reading))
            assertTrue(match(row.copy(title = row.title + "\nAudio: French"), reading = reading).isEmpty())
            assertTrue(match(row, reading = reading.copy(maxResolution = 1080)).isEmpty())
            assertTrue(match(row, reading = reading.copy(excludeTerms = listOf("easynews"))).isEmpty())
        }
        assertTrue(match(row, reading = prefs.copy(isKids = true)).isEmpty())
        assertTrue(match(row, meta = detail.copy(id = "other")).isEmpty())
        assertTrue(match(row, visible = emptyList()).isEmpty())
        assertEquals(listOf(row), match(row, row.copy(nativePlaybackToken = "other", url = "https://media.invalid/duplicate"),
            visible = listOf(row)))
        for (refused in listOf(otherTeam, row.copy(sourceInstallation = SourceInstallation()), row.copy(nativePlaybackToken = null),
            row.copy(bingeGroup = "another"), row.copy(filename = file.replace("2160p", "1080p")),
            row.copy(filename = file.replace("WEB-DL", "BluRay")),
            row.copy(filename = file.replace("S01E02", "S01E03")), row.copy(filename = file.replace("Test", "Other")),
            row.copy(filename = origin.filename), row.copy(url = origin.url), row.copy(url = origin.url + "?token=signed"),
            row.copy(filename = file.replace("S01E02", "S01E02-E03")), row.copy(filename = file.replace("S01E02", "S01")),
            row.copy(filename = file.replace("S01E02", "S01E02.S02E02")), row.copy(description = "Test Series S01E03"),
            row.copy(title = "Real Debrid 2160p"), row.copy(url = "https://127.0.0.1/next"),
            row.copy(title = "Easynews 2160p BluRay"), row.copy(title = "Easynews 1080p"),
            row.copy(title = "Easynews 2160p French"),
            row.copy(title = "Easynews 2160p English Subs | Audio: French"), row.copy(url = "https://other.invalid/next"),
            row.copy(url = "https://media.invalid/next?file=other"), row.copy(url = "https://media.invalid/next?exp=1"),
            row.copy(url = "https://media.invalid/Test.Series.S01E02.French.2160p.WEB-DL.x265-FLUX.mkv"),
            row.copy(url = "https://user@media.invalid/next"), row.copy(requestHeaders = mapOf("Referer" to "invalid")),
            row.copy(communityJsTransport = true), row.copy(isTorrent = true), row.copy(isMediaServer = true))) {
            assertTrue(refused.toString(), match(refused).isEmpty())
            assertTrue(refused.toString(), match(refused, heard = false).isEmpty())
        }
    }

    @Test fun aCompleteBatchCanOfferSeveralDeliveriesOfOneProvenEpisode() {
        val firstName = "Test.Series.S01E01.2160p.WEB-DL.DV.x265-FLUX.mkv"
        val nextName = firstName.replace("S01E01", "S01E02")
        val origin = watched.copy(title = "Easynews 2160p", description = null, filename = firstName,
            url = "https://media.invalid/first/$firstName", bingeGroup = "stable")
        fun row(index: Int, file: String = nextName) = origin.copy(id = "row-$index", filename = file,
            nativePlaybackToken = "token-$index", url = "https://media.invalid/$index/$file", videoSize = 12_000_000L)
        for ((total, count) in listOf(85 to 1, 85 to 5, 92 to 6, 90 to 7, 97 to 9, 105 to 8, 101 to 6)) {
            val exact = List(count) { row(it) }
            val others = List(total - count) { row(it + count, nextName.replace("FLUX", "OTHER$it")) }
            val raw = others.take(20) + exact + others.drop(20)
            val survivors = fresh(*raw.toTypedArray(), source = origin)
            val room = (BingeCandidates.LIMIT - count).coerceAtLeast(0)
            val expected = exact + others.take(room)
            assertEquals("batch of $total with $count exact matches", expected, survivors)
            assertEquals(exact.reversed() + others.reversed().take(room),
                fresh(*raw.reversed().toTypedArray(), source = origin))
            assertEquals(expected, fresh(*raw.toTypedArray(), source = origin, current = false, language = null))
            assertEquals(expected, fresh(*raw.toTypedArray(), source = origin, current = false, language = "fr"))
            if (total > 100) {
                val variants = List(count) { index ->
                    row(index, nextName.replace(".2160p.", ".2160p.v$index.")).copy(videoSize = 13_000_000L + index)
                }
                val all = others + variants
                assertEquals(variants, fresh(*all.toTypedArray(), source = origin, language = null, current = false))
                val retry = fresh(*all.toTypedArray(), source = origin, language = null, current = false,
                    failed = { it == variants.first() })
                assertEquals(variants.drop(1), retry)
                assertEquals(variants, fresh(*all.toTypedArray(), source = origin, language = null, current = false,
                    reading = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf("en"))))
            }
            assertTrue(fresh(*raw.toTypedArray(), source = origin, language = "fr").isEmpty())
            assertEquals(expected, fresh(*raw.toTypedArray(), source = origin,
                reading = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf("en"))))
            if (count == 9) {
                val foreign = exact.map { it.copy(title = "Easynews 2160p\nAudio: French") }
                assertTrue(fresh(*foreign.toTypedArray(), source = origin).isEmpty())
                assertEquals(others.take(3), fresh(*(others + foreign).toTypedArray(), source = origin))
                val mixed = others + foreign.dropLast(1) + exact.last()
                assertEquals(listOf(exact.last()) + others.take(2), fresh(*mixed.toTypedArray(), source = origin))
            }
        }
        val first = row(1)
        val second = row(2)
        val firstHash = first.copy(videoHash = "a".repeat(16))
        val secondHash = second.copy(videoHash = "A".repeat(16))
        assertEquals(listOf(firstHash, secondHash), fresh(firstHash, secondHash, source = origin))
        assertEquals(listOf(secondHash), fresh(firstHash, secondHash, source = origin, failed = { it == firstHash }))
        assertEquals(listOf(secondHash), fresh(firstHash.copy(url = firstHash.url + "?exp=1"), secondHash,
            source = origin))
        assertEquals(listOf(second), fresh(first, second, visible = listOf(second), source = origin))
        val distinct = secondHash.copy(videoHash = "b".repeat(16), videoSize = 11_000_000L)
        assertEquals(listOf(firstHash, distinct), fresh(firstHash, distinct, source = origin))
        assertEquals(listOf(firstHash, second), fresh(firstHash, second, source = origin))
        val conflict = row(3, nextName.replace("S01E02", "S01E03")).copy(videoHash = firstHash.videoHash)
        assertTrue(fresh(firstHash, secondHash, conflict, source = origin).isEmpty())
        assertEquals(listOf(distinct), fresh(firstHash, distinct, conflict, source = origin))
        val noSize = first.copy(videoSize = null)
        assertEquals(listOf(noSize, second), fresh(noSize, second, source = origin))
        val otherFile = row(3, nextName.replace("x265", "x264"))
        assertEquals(listOf(first, otherFile), fresh(first, otherFile, source = origin))
        assertEquals(listOf(first, second), fresh(first, first, second, source = origin))
        assertEquals(listOf(first), fresh(first, second.copy(nativePlaybackToken = first.nativePlaybackToken), source = origin))
        assertEquals(listOf(first), fresh(first, second.copy(url = first.url), source = origin))
        val opaque = second.copy(url = "https://media.invalid/opaque")
        assertEquals(listOf(first, opaque), fresh(first, opaque, source = origin))
        assertTrue(fresh(first, second, visible = emptyList(), source = origin).isEmpty())
        val collision = conflict.copy(url = first.url)
        assertEquals(listOf(second), fresh(first, second, collision, source = origin))
        assertTrue(fresh(firstHash, secondHash.copy(url = first.url, videoHash = distinct.videoHash), source = origin).isEmpty())
        val weaker = row(3, nextName.replace("2160p", "1080p"))
        assertTrue(fresh(weaker, weaker.copy(id = "four"), source = origin).isEmpty())
    }

    private fun direct(number: Int, tags: String = "2160p.WEB-DL", series: String = "Test.Series",
                       badge: String = "[RD+] 4K", team: String = "-Group", host: String = "https://media.invalid") =
        watched.copy(id = "file-$number", title = badge, description = null, nativePlaybackToken = "file-$number",
            filename = "$series.S01E0$number.$tags.HEVC$team.mkv", bingeGroup = "watched",
            url = "$host/m/$series.S01E0$number.$tags.HEVC$team.mkv")

    private val listingNotes = listOf("Audio: Atmos", "Audio: DD+ 5.1", "MultiSubs", "12 days left", "Audio: DDP5.1",
            "Audio: E-AC-3 5.1", "Audio: Dolby Digital Plus • 5.1")

    @Test fun listingNotesAreNotAConflictWithTheHeardLanguage() {
        val missed = mutableListOf<String>()
        for (note in listingNotes) {
            val old = direct(1).let { it.copy(description = it.filename + "\n" + note) }
            val later = direct(2).let { it.copy(description = it.filename + "\n" + note) }
            if (WatchedRelease.capture(old, video.copy(url = old.url!!), 2160, "en", 2L) == null)
                missed += "capture $note"
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
                if (fresh(later, source = old, picked = pick).isEmpty()) missed += "next=${pick == null} $note"
            }
        }
        val english = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf("en"))
        val foreign = direct(2).let { it.copy(description = it.filename + "\nAudio: DD+ 5.1\nAudio: German") }
        assertTrue(fresh(foreign, source = direct(1), reading = english).isEmpty())
        assertEquals(emptyList<String>(), missed)
    }

    @Test fun aTorrentSynopsisWithNoSingleLanguageDoesNotOverrideTheHeardTrack() {
        val missed = mutableListOf<String>()
        fun offer(n: Int, suffix: String) = direct(n, team = "-NTb").let {
            val title = "Test Series S01E0$n 2160p ATVP WEB-DL DDP5 1 Atmos H 264-FLUX $suffix"
            it.copy(description = "$title\n${it.filename}", bingeGroup = "agg|2160p|WEB-DL|English")
        }
        for (note in listOf("MultiSubs", "MultiSub", "MULTISUBS", "ENG ITA", "Hindi English")) {
            val old = offer(1, note)
            val later = offer(2, note)
            if (WatchedRelease.capture(old, video.copy(url = old.url!!), 2160, "en", 2L) == null)
                missed += "capture $note"
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
                if (fresh(later, source = old, picked = pick).isEmpty()) missed += "next=${pick == null} $note"
            }
        }
        val only = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf("en"))
        for (bad in listOf("German", "Audio: French", "MultiSubs\nAudio: German", "Hindi English\nNo English"))
            assertTrue(bad, fresh(offer(2, bad), source = direct(1).copy(bingeGroup = "agg|2160p|WEB-DL|English"),
                reading = only).isEmpty())
        assertEquals(emptyList<String>(), missed)
    }

    @Test fun aFixedGroupCannotAutoplayAClipOrPreferATinyFileToTheFullEpisode() {
        fun item(n: Int, key: String, prefix: String = "", tag: String = "", size: Long = 1_430_000_000L) =
            direct(n, tags = "${tag}2160p.10bit.WEBRip.6CH.x265", team = "-PSA",
                series = prefix + "Test.Series", badge = "[RD+] 4K WEB-DL\nAudio: ENG")
                .copy(id = key, nativePlaybackToken = key, bingeGroup = "agg|2160p|WEB-DL|English", videoSize = size,
                    url = "https://media.invalid/stream/$key")
        val origin = item(1, "old")
        val proof = requireNotNull(WatchedRelease.capture(origin,
            video.copy(url = origin.url!!, mountIdentity = null), 2160, "en", 2L))
        assertFalse(proof.verifiedEpisodeGroup)
        fun choose(vararg rows: StreamSource) =
            proof.eligible(listOf(group(*rows)), next, 2L, releases) { false }.flatMap { it.streams }
        val full = item(2, "full", tag = "Second.")
        val tiny = item(2, "tiny", size = 40_000_000L)
        assertEquals(listOf(full), choose(full))
        val missed = mutableListOf<String>()
        for (word in listOf("sample", "TRAILER", "Preview")) {
            val clip = item(2, word, prefix = "$word-", size = 40_000_000L)
            val namedLink = full.copy(url = "https://media.invalid/stream/" + clip.filename)
            if (choose(namedLink).isNotEmpty()) missed += "link $word"
            for (bad in listOf(clip, clip.copy(videoSize = full.videoSize), item(2, word, tag = "$word."))) {
                if (choose(bad).isNotEmpty()) missed += "lone $word"
                if (choose(bad, full) != listOf(full)) missed += "beside $word"
            }
        }
        if (choose(tiny, full) != listOf(full)) missed += "tiny"
        assertEquals(emptyList<String>(), missed)
    }

    @Test fun aCompleteMemberCannotHideAClipBehindASeasonPackOrAYearRange() {
        val from = direct(1).copy(videoSize = 1_430_000_000L)
        val errors = mutableListOf<String>()
        for (line in listOf("Test Series S01+S02 (Batch)", "Test Series (2022-2025) 2160p WEB-DL")) {
            fun offer(tag: String) = direct(2, "$tag.2160p.WEB-DL").let {
                it.copy(description = "$line\n${it.filename}", videoSize = from.videoSize)
            }
            for (word in listOf("Recap", "Extras", "Bloopers", "Clip", "Sample", "Preview", "Trailer")) {
                val candidate = offer(word)
                for (valid in listOf(false, true)) {
                    val episode = if (valid) next.copy(title = word) else next
                    val meta = detail.copy(releaseInfo = "2022", videos = listOf(first, episode))
                    for (pick in listOf(null, ManualEpisodeTarget(episode) { true })) {
                        val played = fresh(candidate, source = from, meta = meta, selected = episode, picked = pick)
                        if (played.isNotEmpty() != valid) errors += "$word $valid $line next=${pick == null}"
                    }
                    val hash = candidate.copy(url = null, isTorrent = true, infoHash = "b".repeat(40))
                    if (WatchedRelease.permitsPickedMember(hash, meta, episode) != valid) errors += "hash $word $valid"
                }
            }
        }
        assertEquals(emptyList<String>(), errors)
    }

    @Test fun aDownloadBadgeDoesNotChangeTheSourceOfTwoCompleteMembers() {
        val missed = mutableListOf<String>()
        for (kind in listOf("WEBRip", "BluRay")) for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
            fun file(n: Int) = direct(n, tags = "2160p.$kind", badge = "[RD+] 4K WEB-DL English")
                .copy(bingeGroup = "agg|2160p|WEB-DL|English")
            val old = file(1)
            val row = file(2)
            if (fresh(row, source = old, picked = pick) != listOf(row)) missed += "$kind next=${pick == null}"
            val clip = row.copy(filename = "sample-" + row.filename, nativePlaybackToken = "clip",
                url = "https://media.invalid/clip", videoSize = 40_000_000L)
            val other = row.copy(filename = row.filename!!.replace("-Group", "-Another"),
                url = "https://media.invalid/other", nativePlaybackToken = "other", videoSize = 1_430_000_000L)
            val full = old.copy(videoSize = 1_430_000_000L)
            if (fresh(clip, other, source = full, picked = pick) != listOf(other)) missed += "sample $kind"
            for (bad in listOf(row.copy(title = "[RD+] 720p WEB-DL English"),
                row.copy(filename = row.filename!!.replace("E02", "E03")),
                row.copy(filename = row.filename!!.replace("2160p", "720p"))))
                assertTrue(fresh(bad, source = old, picked = pick).isEmpty())
        }
        assertEquals(emptyList<String>(), missed)
    }

    @Test fun aMultiSeasonHeadingCannotReplaceOrContradictAnIndependentlyNumberedMember() {
        val missed = mutableListOf<String>()
        val start = first.copy(id = "series:2:5", season = 2, episode = 5)
        val target = next.copy(id = "series:2:6", season = 2, episode = 6)
        val show = detail.copy(name = "Severance", releaseInfo = "2022", videos = listOf(start, target))
        fun row(n: Int, heading: String) = direct(n, badge = "1080p").let {
            val file = "Severance.S02E0$n.1080p.WEB-DL.DDP5.1.H.264-NTb.mkv"
            it.copy(filename = file, url = episodeUrl(file), description = "Severance $heading\n$file",
                bingeGroup = "agg|1080p|WEB-DL|English")
        }
        val headings = listOf("S01+S02+Extras 1080p WEB-DL", "S01 + S02 + Extras", "S01 S02 + Extras",
            "S01 + S02 1080p WEB-DL (Batch)", "S1+S2 (Batch)", "S01, S02 (Batch)", "(Season 1+2)",
            "(Season 1 + 2)", "Season 1+2", "(Seasons 1+2+3)", "(Season 1+2+3+OVA)", "(S1+2)",
            "(2022-2025) 1080p WEB-DL", "S01+S03 (Batch)", "(Season 1+3)")
        for (heading in headings) {
            val old = row(5, heading)
            val later = row(6, heading)
            val proof = WatchedRelease.capture(old, video.copy(url = old.url!!, watchPartyVideoId = start.id), 1080, "en", 2L)
            val raw = listOf(group(later))
            for (pick in listOf(null, ManualEpisodeTarget(target) { true })) {
                val eligible = proof?.freshEpisode(raw, raw, show, target, prefs, false, releases, pick,
                    EpisodePlaybackAccess()) { false }
                if (eligible?.flatMap { it.streams } != listOf(later)) missed += "next=${pick == null} $heading"
            }
            for (provider in listOf(later.copy(url = null, nzbUrl = "https://news.invalid/item.nzb"),
                later.copy(url = null, isTorrent = true, infoHash = "6".repeat(40)))) {
                if (!WatchedRelease.permitsPickedMember(provider, show, target)) missed += "provider $heading"
                assertFalse(WatchedRelease.permitsPickedMember(provider.copy(filename = row(7, heading).filename), show, target))
            }
        }
        for (bad in listOf("(2006-2008) 1080p WEB-DL", "(2006-2025) 1080p WEB-DL",
            "S01+S02 720p (Batch)", "S01+S03 720p (Batch)", "S01+S03 Extras", "S03E06"))
            assertFalse(bad, WatchedRelease.permitsPickedMember(row(6, bad), show, target))
        assertEquals(emptyList<String>(), missed)
    }

    @Test fun aRunningCountInAHeadingNeedsTheMatchingShowAndACompleteSeasonFile() {
        val target = next.copy(id = "series:21:197", season = 21, episode = 197)
        val show = detail.copy(name = "One Piece", videos = listOf(target))
        val file = "One.Piece.S21E197.1080p.WEB-DL.H.264-NTb.mkv"
        val heading = "[SubsPlease] One Piece - 1086 (1080p)"
        fun permits(line: String, member: String) = WatchedRelease.permitsPickedMember(
            candidate.copy(title = "1080p", description = "$line\n$member", filename = member,
                url = null, isTorrent = true, infoHash = "e".repeat(40)), show, target)
        assertTrue(permits(heading, file))
        assertFalse(permits(heading, file.replace("197", "198")))
        assertFalse(permits(heading.replace("One Piece", "Another Show"), file))
        assertFalse(permits(heading.replace("1080p", "720p"), file))
        assertFalse(permits(heading.replace("1086", "S21E198"), file))
        assertFalse(permits(heading + ".mkv", file))
    }

    @Test fun aYearOrRegionBesideTheShowStillCountsBesideOtherListingFields() {
        val earlier = first.copy(id = "series:2:5", season = 2, episode = 5)
        val released = next.copy(id = "series:2:6", season = 2, episode = 6, released = "2024-09-02T00:00:00Z")
        val show = detail.copy(name = "Ghosts", releaseInfo = "2021", videos = listOf(earlier, released))
        val mistakes = mutableListOf<String>()
        for (voice in listOf("|English", "")) {
            fun offer(n: Int, heading: String) = direct(n, series = "Ghosts", team = "-NTb").let {
                val file = "Ghosts.S02E0${n + 4}.1080p.WEB-DL.DDP5.1.H.264-NTb.mkv"
                it.copy(title = "[RD+] 1080p", description = heading + "\n" + file, filename = file,
                    url = "https://media.invalid/m/$file", bingeGroup = "agg|1080p|WEB-DL$voice")
            }
            for (same in listOf("Ghosts FR | 1.4 GB", "Ghosts (2019) | 1.4 GB", "Ghosts UK | 1.4 GB",
                         "Ghosts DE | 1.4 GB", "Ghosts IT | 1.4 GB", "Ghosts ES | 1.4 GB",
                         "Ghosts FR", "Ghosts (2019)", "Ghosts (UK)")) {
                val seen = offer(1, same)
                val watched = requireNotNull(WatchedRelease.capture(seen,
                    video.copy(url = seen.url!!, watchPartyVideoId = earlier.id), 1080, "en", 2L))
                for (pick in listOf(null, ManualEpisodeTarget(released) { true })) {
                    for (label in listOf(same, "Ghosts CA | 1.4 GB", "Ghosts (2017) | 1.4 GB")) {
                        val result = listOf(group(offer(2, label)))
                        val visible = watched.freshEpisode(result, result, show, released, prefs, false, releases, pick,
                            EpisodePlaybackAccess()) { false }.any { it.streams.isNotEmpty() }
                        if (visible != (same == label)) mistakes += "$voice $same vs $label pick=${pick != null}"
                    }
                }
            }
            val old = offer(1, "Ghosts | 1.4 GB")
            val proof = requireNotNull(WatchedRelease.capture(old, video.copy(url = old.url!!, watchPartyVideoId = earlier.id), 1080, "en", 2L))
            val rejected = listOf("Ghosts [1080p] (2017)", "Ghosts [1080p] (2017) | 1.4 GB",
                "Ghosts (2006-2008) 1080p WEB-DL", "Ghosts (2006–2025) 1080p WEB-DL",
                "Ghosts UK | 1.4 GB", "Ghosts UK, 1.4 GB", "Ghosts | Ghosts UK",
                "Ghosts (UK)", "Ghosts NZ | 1.4 GB", "Ghosts CA | 1.4 GB", "Ghosts AU | 1.4 GB", "Ghosts UK (2019)", "Ghosts (2019) | 1.4 GB", "Ghosts 2018", "Ghosts • Ghosts US")
            val allowed = listOf("Ghosts [1080p] (2021)", "Ghosts [1080p] (2021-2025) | 1.4 GB",
                "Ghosts | 1.4 GB", "Ghosts (2020) | 1.4 GB", "Ghosts 2024",
                "Ghosts FR | 1.4 GB", "Ghosts DE | 1.4 GB", "Ghosts ES | 1.4 GB", "Ghosts IT | 1.4 GB",
                "Ghosts | Audio: English", "Ghosts | Subtitles: UK", "Ghosts | 2018 seeders")
            for (pick in listOf(null, ManualEpisodeTarget(released) { true })) for (line in rejected + allowed) {
                val groups = listOf(group(offer(2, line)))
                val rows = proof.freshEpisode(groups, groups, show, released, prefs, false, releases, pick,
                    EpisodePlaybackAccess()) { false }.flatMap { it.streams }
                if (rows.isEmpty() != (line in rejected)) mistakes += "$voice $line pick=${pick != null}"
            }
        }
        assertEquals(emptyList<String>(), mistakes)
    }

    @Test fun aLabelCannotExcuseAnIncorrectEpisodeFolderHeightOrTransport() {
        val good = direct(2, "2160p.WEB-DL.V2")
        val skips = mutableListOf<String>()
        for (language in listOf(null, "en")) for (preferred in listOf(false, true)) {
            val source = direct(1, "2160p.WEB-DL" + if (language == "en") ".English" else "")
            val labelled = direct(2, "2160p.WEB-DL.English").copy(nativePlaybackToken = "labelled")
            fun renaming(name: String) = labelled.copy(filename = name, url = "https://media.invalid/m/$name")
            val variants = listOf(
                renaming("Test.Series.S01.E03.2160p.WEB-DL.English.HEVC-Group.mkv"),
                renaming("Test.Series.S01EP03.2160p.WEB-DL.English.HEVC-Group.mkv"),
                renaming("Other.Show.S01E02.2160p.WEB-DL.English.HEVC-Group.mkv"),
                labelled.copy(description = "Test Series S1.EP3"),
                labelled.copy(url = "https://media.invalid/x/S01/E03.mkv"),
                labelled.copy(url = "https://media.invalid/x/S01/E03/" + labelled.filename),
                labelled.copy(url = "https://media.invalid/x/Test.Series.S01.E03.mkv"),
                labelled.copy(title = "[RD download] 4K"),
                labelled.copy(url = "http://127.0.0.1:11470/" + "c".repeat(40) + "/0"),
                renaming("Test.Series.S01E02.1080p60.WEB-DL.English.HEVC-Group.mkv").copy(title = "[RD+]"),
                renaming("Test.Series.S01E02.1080p60.WEB-DL.English.HEVC-Group.mkv"),
                labelled.copy(url = "https://media.invalid/m/Test.Series.S01E02.720p50.WEB-DL.HEVC-Group.mkv"),
            )
            val reading = prefs.copy(audioLanguages = listOf("en"), preferredAudioOnly = preferred)
            for ((i, bad) in variants.withIndex()) {
                val selected = fresh(bad, good, source = source, current = false, reading = reading, language = language)
                if (selected != listOf(good)) skips.add("case $i/$language/$preferred")
            }
        }
        assertTrue(skips.toString(), skips.isEmpty())
    }

    @Test fun groupedNumberedMembersReadListingTextAsPresentationAndSeparateSpokenTracksFromCaptions() {
        val misses = mutableListOf<String>()
        val context = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, first.id, detail.type.id, 1, 1,
            detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), 8L)
        val live = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN),
            cloud = { it.isTorrent })
        for (kind in listOf("direct", "opaque", "usenet", "hash")) {
            fun row(n: Int, text: String): StreamSource {
                val original = direct(n, team = "-FLUX", badge = "⚡ 4K")
                return original.copy(bingeGroup = "agg|2160p|WEB-DL|English",
                    description = "${original.filename}\n$text\n📦 1.4 GB",
                    url = when (kind) {
                        "direct" -> original.url
                        "opaque" -> "https://media.invalid/play/handout-$n"
                        else -> null
                    },
                    nzbUrl = if (kind == "usenet") "https://news.invalid/item$n.nzb" else null,
                    infoHash = if (kind == "hash") n.toString().repeat(40) else null, isTorrent = kind == "hash")
            }
            for (text in listOf("🗣️ English · Spanish", "EN • JA", "🔊️ ENG ⸱ ITA ∙ SPA",
                "Subs: English / German", "Subtitles: EN ・ DE ・ FR", "Audio: EN • DD+ 5.1",
                "🗣️ English\n💬 EN / DE", "in library", "Proxied: no", "No subs", "No seeders", "ID: 12", "Est. 3.8 Mbps")) {
                val before = row(1, text)
                val after = row(2, text)
                val mounted = video.copy(url = before.url ?: "https://media.invalid/one", playbackContext = context)
                val proof = WatchedRelease.capture(before, mounted, 2160, "en", 2L)
                if (proof == null) {
                    misses += "$kind capture $text"
                    continue
                }
                val raw = listOf(group(after))
                for (pick in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
                    val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
                    val chosen = proof.freshEpisode(raw, StreamRanking.applyUserFilters(raw, reading), detail, next,
                        reading, false, releases, pick, live) { false }.flatMap { it.streams }
                    if (chosen.singleOrNull() !== after) misses += "$kind pick=${pick != null} only=$only $text"
                }
            }
        }
        assertTrue(misses.toString(), misses.isEmpty())
    }

    @Test fun displayTextDoesNotMoveTheEpisodeOrOverrideVoiceAndRouteChecks() {
        val origin = direct(1)
        val prior = video.copy(url = requireNotNull(origin.url))
        val proof = requireNotNull(WatchedRelease.capture(origin, prior, 2160, "en", 2L))
        val wanted = direct(2)
        val live = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN))
        for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
            fun select(vararg rows: StreamSource, only: Boolean = true, meta: MetaDetail = detail): List<StreamSource> {
                val raw = listOf(group(*rows))
                val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
                return proof.freshEpisode(raw, StreamRanking.applyUserFilters(raw, reading), meta, next,
                    reading, false, releases, pick, live) { false }.flatMap { it.streams }
            }
            val plain = wanted.copy(description = "Proxied: no\nSubs: English / French")
            val dub = wanted.copy(description = "🔊️ FRA • DEU\nSubs: English / Spanish", nativePlaybackToken = "dub",
                url = wanted.url!!.replace("/m/", "/d/"))
            val english = wanted.copy(description = "🗣️ Japanese ⸱ English", nativePlaybackToken = "main",
                url = requireNotNull(wanted.url).replace("/m/", "/a/"))
            assertEquals(listOf(english, plain), select(dub, plain, english))
            assertEquals(listOf(english, plain, dub), select(dub, plain, english, only = false))
            assertEquals(listOf(dub), select(dub, only = false))
            for (bad in listOf("Subs: English / Spanish | Audio: French", "Audio: FR | Subs: English / German",
                "Language: JA", "Audio: NO", "English Subs | Audio: French", "French audio / English subtitles",
                "Audio: French | 🇬🇧 Subs", "Audio: French | English Subs", "Subs: English | FR dubbed",
                "🇬🇧 | Audio: French", "fr dubbed", "4K FR", "No English", "French only", "🇫🇷", "Audio: FR\n🗣️ English"))
                assertTrue(bad, select(plain.copy(description = bad)).isEmpty())
            for ((text, language) in listOf("Audio: FR • Proxied: no" to "no", "🗣️ FRA • ID: 12" to "id",
                "French • German | Proxied: no" to "no", "🇩🇪 | 🇫🇷 • ID: 12" to "id",
                "Audio: French • DTS-HD HR" to "hr")) {
                val reading = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf(language))
                assertNull(text, WatchedRelease.upNextAudioRank(plain.copy(description = text), language, next.title, reading))
            }
            assertTrue(select(plain.copy(description = "Test Series 1995 S01E02"), only = false,
                meta = detail.copy(releaseInfo = "2020")).isEmpty())
            for (bad in listOf(plain.copy(description = "Other Series S01E02"), plain.copy(description = "S01E03"),
                plain.copy(description = "Test Series UK S01E02"), plain.copy(title = "[TB+] 4K"),
                plain.copy(filename = direct(3).filename), plain.copy(url = wanted.url + "?episode=9"),
                plain.copy(sourceInstallation = SourceInstallation()), plain.copy(bingeGroup = "changed"),
                plain.copy(title = "Trailer"), plain.copy(url = origin.url)))
                assertTrue(select(bad, only = false).isEmpty())
        }
    }

    @Test fun labelledSubtitleAndTrackListsRespectTheLanguageActuallyHeard() {
        val missed = mutableSetOf<String>()
        fun check(from: StreamSource, row: StreamSource, tag: String, language: String? = "en") {
            for (only in listOf(false, true)) for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
                val selected = fresh(row, source = from, picked = pick, current = false, language = language,
                    reading = prefs.copy(audioLanguages = listOf(language ?: "en"), preferredAudioOnly = only))
                if (selected != listOf(row)) missed.add("$tag $language/$only")
            }
        }
        for (tag in listOf("🇬🇧", "🇬🇧 🇮🇹", "Multi Audio 🇬🇧 🇮🇹", "English + French", "English | French",
            "Subs: English", "Subs FR", "Subs: French", "Audio: ENG\nSubs: French", "Audio: ENG | Subtitles: French",
            "Audio: English + French", "Hindi.English", "iTA.ENG")) {
            check(direct(1).copy(description = tag), direct(2).copy(description = tag), tag)
        }
        for ((tag, lang) in listOf("Hindi.English" to "hi", "iTA.ENG" to "it", "English + French" to "fr")) {
            val item = direct(2, "2160p.WEB-DL.$tag").let { it.copy(url = episodeUrl(it.filename!!)) }
            check(direct(1), item, tag, lang)
            check(direct(1), item, tag)
        }
        for (tag in listOf("MULTi", "Dual", "Dual.Audio")) {
            val from = direct(1, "2160p.WEB-DL.$tag").copy(description = "Audio: ENG")
            val to = direct(2, "2160p.WEB-DL.$tag").copy(description = "Audio: ENG")
            check(from, to, tag)
            check(from, to, tag, null)
        }
        for (bad in listOf("Audio: French", "Subtitles: English | Audio: French", "Audio: French | Subs: English",
            "Subs: English\nAudio: French", "Audio: French\nSubs: English", "🇮🇹", "🇬🇧\nAudio: French",
            "French + German", "German | French", "MULTi\nAudio: French", "English + French\nAudio: French"))
            assertTrue(bad, fresh(direct(2).copy(description = bad), source = direct(1)).isEmpty())
        for (tag in listOf("English + French", "iTA.ENG", "🇬🇧 🇮🇹", "English + German"))
            assertTrue(tag, fresh(direct(2).copy(description = tag), source = direct(1), language = "ja").isEmpty())
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun ordinaryTechnicalTagsAndFolderNamesCannotInventAForeignVoice() {
        val missed = mutableSetOf<String>()
        fun check(a: StreamSource, b: StreamSource, tag: String) {
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
                val result = fresh(b, source = a, language = null, current = false, picked = pick,
                    reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en")))
                if (result != listOf(b)) missed.add("$tag $only")
            }
            assertTrue(tag, fresh(b.copy(description = "Audio: German"), source = direct(1)).isEmpty())
        }
        for (tag in listOf("DDP5.1.DV.H.265", "DDP5.1.DV.HDR.H.265", "DDP5.1.HDR.DV.H.265",
            "HDR.DV.HEVC", "DV.HDR10Plus.HEVC", "HEVC.DV", "H.265.DV.HDR", "DV.HDR.DDP5.1.H.265",
            "CR", "AE", "CC", "DTS-HD.HR"))
            check(direct(1, "2160p.WEB-DL.$tag"), direct(2, "2160p.WEB-DL.$tag"), tag)
        check(direct(1, "2160p.DV.WEB-DL"), direct(2, "2160p.DV.WEB-DL"), "DV.WEB-DL")
        for (tag in listOf("4K DV HDR", "4K HDR DV Atmos", "Audio: DDP 5.1", "Audio - 5.1"))
            check(direct(1).copy(description = tag), direct(2).copy(description = tag), tag)
        for (folder in listOf("fr", "id")) {
            fun link(number: Int) = direct(number).let { it.copy(url = "https://media.invalid/$folder/" + it.filename) }
            check(link(1), link(2), folder)
        }
        for (bad in listOf("Audio: dv", "Audio: FR", "Audio: CR", "Audio: AE", "Audio: HR"))
            assertTrue(bad, fresh(direct(2).copy(description = bad), source = direct(1)).isEmpty())
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun anEpisodeOrSeriesNameCanContainOrdinaryTrackAndClipWords() {
        val missed = mutableSetOf<String>()
        fun check(a: StreamSource, b: StreamSource, label: String, meta: MetaDetail = detail) {
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
                val target = if (pick == null) null else ManualEpisodeTarget(meta.videos.last()) { true }
                val result = fresh(b, source = a, meta = meta, selected = meta.videos.last(), language = null,
                    current = false, picked = target, reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en")))
                if (result != listOf(b)) missed.add("$label $only")
            }
        }
        for (title in listOf("Going to Town", "Road to Nowhere", "This is It", "The French Connection",
            "The Russian Job", "The Italian Job", "Lost in Translation", "Multiple Choice", "The Only Way",
            "To Be or Not", "The Way to Dusty Death", "The Trailer", "The Sample", "Preview of Coming Attractions", "Captions")) {
            val b = direct(2, title.replace(' ', '.') + ".2160p.WEB-DL")
            check(direct(1), b, title, detail.copy(videos = listOf(first, next.copy(title = title))))
            assertTrue(fresh(b.copy(description = "Audio: French"), source = direct(1)).isEmpty())
        }
        for (name in listOf("Trailer Park Boys", "Russian Doll", "Only Murders in the Building", "The Spanish Princess",
            "Dub Life")) {
            fun row(n: Int) = direct(n, series = name.replace(' ', '.')).let {
                it.copy(description = "$name S01E01-E10\n" + it.filename)
            }
            check(row(1), row(2), name, detail.copy(name = name))
        }
        for (bad in listOf("French", "German", "French.Only", "Audio.FR", "Trailer", "Sample", "Preview", "Featurette"))
            assertTrue(bad, fresh(direct(2, "$bad.2160p.WEB-DL"), source = direct(1)).isEmpty())
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun aShorterPartTitleNeedsTheNumberedEpisodeBeforeItCanMaskALanguage() {
        val only = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf("en"))
        val row = direct(2, "Going.Dutch.2160p.WEB-DL")
        val target = next.copy(title = "Going Dutch (1)")
        assertNull(WatchedRelease.upNextAudioRank(row, "en", target.title, only))
        assertNull(WatchedRelease.upNextAudioRank(row, "en", first.copy(title = target.title), only))
        assertNotNull(WatchedRelease.upNextAudioRank(row, "en", target, only))
        assertNull(WatchedRelease.upNextAudioRank(row.copy(description = "Audio: French"), "en", target, only))
    }

    @Test fun qualityLabelsPreserveConfirmedCaptionsAndStillCheckEveryAudioAndClipClaim() {
        val only = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf("en"))
        fun offer(title: String, row: StreamSource, source: StreamSource = direct(1), label: String = detail.name): Boolean {
            val target = next.copy(title = title)
            return fresh(row, source = source, selected = target, reading = only,
                meta = detail.copy(name = label, videos = listOf(first, target))) == listOf(row)
        }
        for ((title, tag) in listOf("Going Dutch (1)" to "Going.Dutch", "Going Dutch, Part 1" to "Going.Dutch",
            "Dutch" to "Dutch.PROPER", "Dutch" to "Dutch.REPACK")) {
            val row = direct(2, "$tag.2160p.WEB-DL")
            assertTrue(title, offer(title, row))
            assertFalse(offer("Second", row))
            assertFalse(offer(title, row.copy(description = "Audio: French")))
            assertFalse(offer(title, direct(2, "$tag.2160p.WEB-DL.French")))
        }
        fun named(n: Int) = direct(n, series = "French.Saunders").copy(description = "French & Saunders S01")
        assertTrue(offer("Second", named(2), named(1), "French & Saunders"))
        assertFalse(offer("Second", named(2).copy(description = "French & Saunders S01\nAudio: French"),
            named(1), "French & Saunders"))
        val full = direct(2).let { it.copy(description = "${it.filename}\nPreview available", videoSize = 1_400_000_000) }
        assertTrue(offer("Second", full))
        assertFalse(offer("Second", full.copy(videoSize = null)))
        assertFalse(offer("Second", full.copy(videoSize = 10_000_000)))
        assertFalse(offer("Second", full.copy(description = "Preview available")))
        assertFalse(offer("Second", full.copy(description = "${full.filename}\nPreview")))
        assertFalse(offer("Second", full.copy(description = "${full.description}\nAudio: French")))
    }

    @Test fun qualityLabelsOnTheCatalogueTitleDoNotTurnAnAiredEpisodeIntoARecap() {
        val target = next.copy(title = "Previously On")
        val cat = detail.copy(videos = listOf(first, target))
        val other = direct(2, team = "-Other").copy(id = "other", nativePlaybackToken = "other")
        fun picked(row: StreamSource) = fresh(other, row, source = direct(1), selected = target, meta = cat).firstOrNull()
        for (extra in listOf("2021", "DSNP.WEB-DL", "DV.HDR")) {
            val row = direct(2, "Previously.On.$extra.2160p.WEB-DL")
            assertEquals(extra, row, picked(row))
        }
        assertEquals(other, picked(direct(2, "Previously.On.Deleted.Scenes.2160p.WEB-DL")))
        assertEquals(other, picked(direct(2, "Previously.On.2021.2160p.WEB-DL.Sample")))
    }

    @Test fun qualityOfACreditedFileIsIndependentOfItsSeasonListing() {
        fun row(n: Int, season: String = "1, 2 & 3", series: String = "Test Series"): StreamSource {
            val file = "Test Series (2005) - S01E0$n - Chapter (2160p AMZN WEB-DL x265 Silence).mkv"
            val listing = "📂 $series - The Complete Series - Season $season ┈➤ $file"
            return direct(n).copy(filename = file, url = episodeUrl(file), description = listing)
        }
        val from = row(1)
        val to = row(2)
        assertEquals(listOf(to), fresh(to, source = from))
        val heading = to.copy(description = "Test Series (2005) S01-S03 2160p BluRay x265\n" + to.filename)
        assertEquals(listOf(heading), fresh(heading, source = from))
        val labelled = to.copy(description = "💾 1.4 GB 📦 12 GB (S02 + Extras)")
        assertEquals(listOf(labelled), fresh(labelled, source = from))
        for (bad in listOf(row(3), row(2, "2, 3 & 4"), row(2, series = "Other Series"),
            row(2, "1, 2 & 3 Deleted Scenes"), heading.copy(description = "Test Series S01-S03 1080p BluRay"),
            to.copy(description = "💾 1.4 GB 📦 12 GB (S02 + Extras) 720p"),
            to.copy(description = "💾 1.4 GB 📦 12 GB (S01 - 03)")))
            assertTrue(bad.description, fresh(bad, source = from).isEmpty())
    }

    @Test fun captionRecognitionNeverHidesAClipOrAnExplicitTrackDeclaration() {
        for (text in listOf("French Only", "Audio FR", "No English", "Trailer", "Featurette", "Preview", "Sample")) {
            val tagged = direct(2, text.replace(' ', '.') + ".2160p.WEB-DL")
            val episode = next.copy(title = text)
            assertTrue(text, fresh(tagged, source = direct(1), selected = episode,
                meta = detail.copy(videos = listOf(first, episode))).isEmpty())
        }
        val film = direct(1, "The.French.Connection.2160p.WEB-DL")
        assertTrue(WatchedRelease.observeEpisodeAudio(film, "The French Connection"))
        assertFalse(WatchedRelease.observeEpisodeAudio(film, "A different title"))
        val clip = direct(2, "The.Trailer.2160p.WEB-DL")
        assertTrue(fresh(clip, source = direct(1)).isEmpty())
        val title = next.copy(title = "The Trailer")
        for (bad in listOf(clip.copy(description = "Trailer"), clip.copy(title = "4K\nSample"),
            clip.copy(url = "https://media.invalid/preview/" + clip.filename),
            direct(2, "The.Trailer.2160p.WEB-DL.Trailer"), direct(2, "The.Trailer.2160p.WEB-DL.French")))
            assertTrue(fresh(bad, source = direct(1), selected = title,
                meta = detail.copy(videos = listOf(first, title))).isEmpty())
        for (tag in listOf("Road.to.Nowhere", "Going.to.Town", "Lost.in.Translation", "This.is.It")) {
            val from = direct(1, "$tag.2160p.WEB-DL")
            assertEquals(tag, listOf(direct(2)), fresh(direct(2), source = from))
        }
        for (tag in listOf("Audio.fr.only", "Movie.Title.fr", "English.only.fr", "French.No.English"))
            assertTrue(tag, fresh(direct(2, "$tag.2160p.WEB-DL"), source = direct(1)).isEmpty())
    }

    @Test fun nonDialogueLabelsAreNotSingleForeignAudioEvidence() {
        val missed = mutableListOf<String>()
        for (tags in listOf("2160p.iT.WEB-DL", "2160p.WEB-DL.SUBFRENCH", "2160p.WEB-DL.German.Subbed",
            "2160p.BluRay.with.French.Commentary", "2160p.WEB-DL.Spanish.Subtitles",
            "2160p.WEB-DL.with.Italian.Commentary")) {
            val row = direct(2, tags)
            val reading = prefs.copy(audioLanguages = listOf("en"), preferredAudioOnly = true)
            if (StreamRanking.applyUserFilters(listOf(group(row)), reading).isEmpty()) missed.add("hidden/$tags")
            if (fresh(row, source = direct(1, tags), current = false, reading = reading) != listOf(row)) missed.add("refused/$tags")
            val foreign = row.copy(description = "Audio: German")
            assertTrue(fresh(foreign, source = direct(1, tags), current = false, reading = reading).isEmpty())
        }
        for (tags in listOf("2160p.WEB-DL.German", "2160p.WEB-DL.French", "2160p.WEB-DL.Italian",
            "2160p.WEB-DL.Spanish")) {
            val row = direct(2, tags)
            val reading = prefs.copy(audioLanguages = listOf("en"), preferredAudioOnly = true)
            assertTrue(tags, StreamRanking.applyUserFilters(listOf(group(row)), reading).isEmpty())
            assertTrue(tags, fresh(row, source = direct(1), current = false).isEmpty())
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun ordinaryDuplicatesAndNamedEpisodeFoldersRemainPlayableWithAndWithoutMyAudio() {
        val missed = mutableListOf<String>()
        val a = direct(1)
        val b = direct(2)
        fun check(case: String, origin: StreamSource, vararg copies: StreamSource) {
            for (myAudio in listOf(true, false)) for (gesture in listOf(null, ManualEpisodeTarget(next) { true })) {
                val chosen = fresh(*copies, source = origin, current = false, language = null, picked = gesture,
                    reading = prefs.copy(audioLanguages = listOf("en"), preferredAudioOnly = myAudio))
                if (chosen.isEmpty() || chosen.any { it !in copies }) missed.add(case)
            }
        }
        fun duplicate(row: StreamSource, path: String) = row.copy(nativePlaybackToken = path,
            url = "https://media.invalid/$path/" + row.filename)
        check("same link, different labels", a, b, b.copy(title = "[RD+] 4K WEB", nativePlaybackToken = "mirror"))
        val noService = direct(2, badge = "4K")
        check("two copies, no service", direct(1, badge = "4K"), duplicate(noService, "a"), duplicate(noService, "b"))
        check("one copy missing the size", a, duplicate(b, "a").copy(videoSize = 3_000_000_000L), duplicate(b, "b"))
        check("two signed copies", a, b.copy(url = b.url + "?token=a"),
            b.copy(url = b.url + "?token=b", nativePlaybackToken = "mirror"))
        check("same key", a.copy(url = a.url + "?apikey=abc123"), b.copy(url = b.url + "?apikey=abc123"))
        check("2160p60", direct(1, "2160p60.WEB-DL"), direct(2, "2160p60.WEB-DL"))
        check("separated episode number", a, b.copy(filename = b.filename!!.replace("S01E02", "S01.E02")))
        check("episode folder", a, b.copy(url = "https://media.invalid/x/S01/E02.mkv"))
        check("storage id", a, b.copy(url = "https://media.invalid/s01/e9f3/" + b.filename))
        val pack = "Test Series S01E01-E10"
        check("pack listing", a.copy(description = pack), b.copy(description = pack))
        for (wrong in listOf("Test Series S02E01-E10", "Test Series S01E03-E10", "Other Series S01E01-E10",
            "Test Series S01E01-E02-E04")) assertTrue(wrong, fresh(b.copy(description = wrong), source = a).isEmpty())
        for (bad in listOf("s01/e03", "s02/e02", "s01/e02e03"))
            assertTrue(bad, fresh(b.copy(url = "https://media.invalid/$bad/" + b.filename), source = a).isEmpty())
        assertTrue(missed.distinct().toString(), missed.isEmpty())
    }

    @Test fun onlyTheCurrentManualEpisodeRequestCanSpendAPeerGrantAndCommitTheResolvedMember() = runBlocking {
        val owner = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val context = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, next.id, detail.type.id, 1, 2,
            "Series", null, PlaybackContext.Provenance(null, null, false, null, null), owner.revision)
        fun peer(number: Int, hash: String) = direct(number, badge = "4K").copy(
            url = null, isTorrent = true, infoHash = hash.repeat(40), fileIdx = 0).withDeclaredIndex(0)
        val from = peer(1, "a")
        val row = peer(2, "b")
        val server = "http://127.0.0.1:11470"
        val mounted = video.copy(isTorrent = true, viaStreamingServer = true, url = "$server/${from.infoHash}/0")
        val resolved = mounted.copy(url = "$server/${row.infoHash}/0", watchPartyVideoId = next.id,
            mountIdentity = Any(), playbackContext = context)
        val proof = requireNotNull(WatchedRelease.capture(from, mounted, 2160, null, 2L))
        val shown = listOf(group(row))
        assertTrue(fresh(row, source = direct(1), language = null, current = false).isEmpty())
        for (wrong in listOf(peer(3, "c"), row.copy(bingeGroup = "other"), row.copy(title = "4K French"),
            row.copy(filename = row.filename!!.replace("2160p", "1080p")), row.copy(infoHash = from.infoHash))) {
            val invalid = listOf(group(wrong.withDeclaredIndex(0)))
            assertTrue(proof.freshEpisode(invalid, invalid, detail, next, prefs, false, releases,
                open = EpisodePlaybackAccess(peerPlay = { true })) { false }.isEmpty())
        }
        for (action in listOf("next", "browser", "automatic", "retry", "expired", "wrong-file")) {
            val coordinator = PlayerSourceSwitchCoordinator()
            val session = coordinator.replaceOuterSession()
            val old = PlayerSourceSwitchState(session, mounted, from)
            val ticket = requireNotNull(coordinator.beginRequest(session))
            val request = when (action) {
                "automatic" -> beginPlayerEpisodeSwitch(old, next, ticket, automatic = true, advance = true)
                "retry" -> beginPlayerEpisodeSwitch(old, next, ticket, retry = true)
                else -> beginPlayerEpisodeSwitch(old, next, ticket, providerGesture = { action != "expired" },
                    advance = action != "browser")
            }
            val pending = requireNotNull(request.pendingEpisodeSwitch)
            var actual = request
            var grants = 0
            var commits = 0
            resolveAndApplyPlayerEpisodeSwitch(coordinator, pending, { episode ->
                val gesture = pending.providerGesture?.let { valid -> { coordinator.isCurrent(ticket) && valid() } }
                val manual = if (action == "browser") ManualEpisodeTarget(episode, requireNotNull(gesture)) else null
                val open = EpisodePlaybackAccess(gesture)
                val selected = proof.freshEpisode(shown, shown, detail, episode, prefs, false, releases, manual, open) { false }
                    .singleOrNull()?.streams?.singleOrNull() ?: return@resolveAndApplyPlayerEpisodeSwitch Result.failure(IllegalStateException())
                resolvePlaybackChoice(open.peerGrant(selected)) {
                    if (claimProviderPlay()) grants++
                    if (claimProviderPlay()) grants++
                    val opened = if (action == "wrong-file") resolved.copy(url = mounted.url) else resolved
                    if (!proof.permits(opened) || !proof.matchesResolvedEpisode(opened, selected, episode, detail, owner, open))
                        Result.failure(IllegalStateException())
                    else Result.success(PlayerSourceSwitchResolution(opened, selected, PlayerSourceSwitchCommitGate(),
                        { gesture?.invoke() == true }, { commits++ }))
                }
            }, { actual }) { replacement, acknowledge -> actual = replacement; acknowledge() }
            val accepted = action == "browser" || action == "next"
            assertEquals(action, if (accepted || action == "wrong-file") 1 else 0, grants)
            assertEquals(action, if (accepted) 1 else 0, commits)
            assertEquals(action, if (accepted) resolved.url else mounted.url, actual.playable.url)
            assertEquals(action, !accepted, pending.deniedAdvance(request, actual))
        }
    }

    @Test fun anExplicitDownloadOrCacheMissCannotTurnIntoAPlayOrARead() {
        val origin = direct(1)
        val ready = direct(2)
        val markers = listOf("[RD❌]", "[RD] Not Cached", "[RD] non-cached", "[RD] not instant",
            "[RD] not_available", "[RD] cached: false", "[RD download]", "🎟", "⬇", "⏳", "uncached")
        for (marker in markers) {
            val row = ready.copy(title = "[RD+] 4K $marker")
            assertFalse(marker, StreamRanking.isCachedSource(row))
            assertFalse(marker, StreamRanking.comparisonTokens(row, grades = true).second)
            assertTrue(marker, fresh(row, source = origin).isEmpty())
            assertTrue(marker, fresh(row, source = origin, picked = ManualEpisodeTarget(next) { true }).isEmpty())
            assertEquals(listOf(ready), fresh(ready, source = origin))
        }
    }

    @Test fun anOldAnonymousListAndConflictingShortEpisodeLinksCannotSubstituteAnotherFile() {
        fun bare(n: Int) = direct(n).copy(url = "https://media.invalid/play/key$n", filename = null)
        val origin = bare(1)
        val unknown = bare(2)
        val correct = bare(3).copy(url = "https://media.invalid/play/E02.mkv")
        val repeated = origin.copy(nativePlaybackToken = "new-handle")
        for (gesture in listOf(null, ManualEpisodeTarget(next) { true })) {
            fun offer(vararg rows: StreamSource) = fresh(*rows, source = origin, language = null, picked = gesture)
            assertEquals(listOf(unknown), offer(unknown))
            assertTrue(offer(repeated, unknown, bare(3)).isEmpty())
            assertTrue(offer(repeated.copy(url = origin.url + "?token=renewed"), unknown).isEmpty())
            assertEquals(correct, offer(unknown, correct).firstOrNull())
            assertEquals(listOf(correct), offer(repeated, unknown, correct))
            for (wrong in listOf("E03.mkv", "03.mkv", "ep3.mp4", "Example-3.mkv", "Example-03.mkv",
                "S01E02/E03.mkv", "tt7/1/3", "tt7:1:3", "tt7/2/2", "S02/02.mkv", "Show.1x03.mkv")) {
                val file = direct(2).copy(url = "https://media.invalid/play/$wrong")
                assertTrue(wrong, fresh(file, source = direct(1), picked = gesture).isEmpty())
            }
        }
    }

    @Test fun anEnglishLabelDoesNotOverruleAnotherNumberInALegacyFileName() {
        val suffix = "2160p.WEB-DL.HEVC-Group.mkv"
        val names = listOf<(Int) -> String>(
            { "[Crew]_Example_-_0${it}_[2160p][HEVC].mkv" }, { "Example.-.0$it.$suffix" },
            { "Example.10$it.$suffix" }, { "Example.Cap.10$it.$suffix" },
            { "Example 0$it 2160p WEB-DL HEVC-Group.mkv" }, { "[Crew][Example][0$it][2160p][HEVC].mkv" },
            { "[Crew] Example - 0${it}v2 [2160p][HEVC].mkv" }, { "Example.S01.0$it.$suffix" },
            { "Example.Folge.$it.$suffix" }, { "Example.Part.$it.$suffix" }, { "Example.0${it}of06.$suffix" },
        )
        val wrong = mutableListOf<Int>()
        for ((index, name) in names.withIndex()) {
            fun row(n: Int) = direct(n, badge = "[RD+] 4K\nAudio: ENG").copy(
                bingeGroup = "torrentio|" + "a".repeat(40), filename = name(n), url = "https://media.invalid/stream/key$n")
            val from = row(1)
            val proof = requireNotNull(WatchedRelease.capture(from, video.copy(url = from.url!!, mountIdentity = null), 2160, "en", 2L))
            fun selected(n: Int) = proof.eligible(listOf(group(row(n))), next, 2L, releases) { false }.flatMap { it.streams }
            if (selected(3).isNotEmpty()) wrong.add(index)
            assertEquals("matching ordinal $index", listOf(row(2)), selected(2))
        }
        assertTrue(wrong.toString(), wrong.isEmpty())
    }

    @Test fun severalOpaqueRepliesNeedTheSameMountedRouteAndNoContradictoryText() {
        fun bare(key: String, text: String? = null, badge: String = "Server 4K") =
            direct(if (key == "abc0") 1 else 2, badge = badge).copy(id = key, filename = null, nativePlaybackToken = key,
                url = "https://media.invalid/play/$key", description = text)
        val origin = bare("abc0")
        val a = bare("abcA")
        val b = bare("abcB")
        for (myAudio in listOf(false, true)) for (choice in listOf(null, ManualEpisodeTarget(next) { true })) {
            fun pick(watching: StreamSource, vararg rows: StreamSource) = fresh(*rows, source = watching,
                language = null, current = false, picked = choice, reading = prefs.copy(preferredAudioOnly = myAudio))
            assertEquals(listOf(a), pick(origin, a))
            assertEquals(listOf(a, b), pick(origin, a, b))
            val one = origin.copy(description = "Test Series S01E01 2160p")
            val both = listOf(a, b).map { it.copy(description = "Test Series S01E02 2160p") }
            assertEquals(both, pick(one, *both.toTypedArray()))
            for (wrong in listOf("Test Series S01E03 2160p", "Other Show S01E02 2160p", "Test Series S01E02 1080p",
                "Test Series S01E02 2160p French")) assertTrue(pick(one, a.copy(description = wrong), b.copy(description = wrong)).isEmpty())
            val named = direct(1, badge = "Server 4K").copy(url = origin.url)
            assertEquals(listOf(a, b), pick(named, a, b))
            assertTrue(pick(named, a.copy(url = "https://changed.invalid/play/abcA")).isEmpty())
            assertTrue(pick(named, b.copy(url = "https://media.invalid/other/abcB")).isEmpty())
        }
    }

    @Test fun aWitnessedPeerMayAdvanceToADirectMemberOrOwnedTransferButNeverCreateOrFallBack() {
        val owner = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val context = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, next.id, detail.type.id, 1, 2,
            "Series", null, PlaybackContext.Provenance(null, null, false, null, null), owner.revision)
        val origin = direct(1, badge = "4K").copy(url = null, isTorrent = true, infoHash = "a".repeat(40), fileIdx = 0).withDeclaredIndex(0)
        val mounted = video.copy(isTorrent = true, viaStreamingServer = true, url = "http://127.0.0.1:11470/${origin.infoHash}/0")
        val proof = requireNotNull(WatchedRelease.capture(origin, mounted, 2160, null, 2L))
        val immediate = direct(2)
        val held = direct(2, badge = "4K").copy(url = null, isTorrent = true, infoHash = "b".repeat(40), fileIdx = 0).withDeclaredIndex(0)
        val access = EpisodePlaybackAccess(owns = { it.revision == 2L && it.profile == "p" }, held = { it === held })
        fun pick(row: StreamSource, permitted: Boolean) =
            proof.freshEpisode(listOf(group(row)), listOf(group(row)), detail, next, prefs, false, releases,
                open = if (permitted) access else null) { false }.flatMap { it.streams }
        assertNull(access.peerGrant(held))
        assertNull(EpisodePlaybackAccess({ true }) { true }.peerGrant(held))
        assertTrue(pick(immediate, false).isEmpty())
        assertEquals(listOf(immediate), pick(immediate, true))
        assertEquals(listOf(held), pick(held, true))
        assertTrue(pick(held, false).isEmpty())
        assertTrue(pick(immediate.copy(filename = origin.filename), true).isEmpty())
        assertTrue(pick(immediate.copy(url = "https://192.168.0.12/private"), true).isEmpty())
        val cdn = Playable(immediate.url!!, "Series", playbackContext = context)
        assertTrue(proof.matchesResolvedEpisode(cdn, immediate, next, detail, owner, access))
        val file = held.filename!!
        fun receipt(name: String, hash: String = held.infoHash!!, number: Int = 2) = com.vortx.android.debrid.ProviderRenewal(
            com.vortx.android.debrid.DebridOwnerToken(com.vortx.android.debrid.DebridOwnerScope.SignedOutLocal, 1L),
            2L, "p", false, hash, com.vortx.android.debrid.DebridResolver.Episode(1, number), 0, null, 7,
            com.vortx.android.debrid.DebridResolver.DebridFile(3, name, name, 5_000_000L))
        val cached = cdn.copy(providerRenewal = receipt(file))
        assertTrue(proof.matchesResolvedEpisode(cached, held, next, detail, owner, access))
        assertFalse(proof.matchesResolvedEpisode(cached, held, next, detail, owner, EpisodePlaybackAccess()))
        assertFalse(proof.matchesResolvedEpisode(mounted.copy(playbackContext = context, url =
            "http://127.0.0.1:11470/${held.infoHash}/0"), held, next, detail, owner, access))
        for (bad in listOf(cached.copy(providerRenewal = null), cached.copy(providerRenewal = receipt(file, number = 3)),
            cached.copy(providerRenewal = receipt(file, "c".repeat(40))), cached.copy(providerRenewal = receipt(origin.filename!!)),
            cached.copy(providerRenewal = receipt(file.replace("2160p", "1080p"))), cached.copy(providerAdmission = { false }),
            cached.copy(url = "http://127.0.0.1:11470/other"))) {
            assertFalse(proof.matchesResolvedEpisode(bad, held, next, detail, owner, access))
        }
    }

    @Test fun playbackCoordinatesCanVetoANamedMemberWithoutTurningFileIndexesIntoEpisodes() {
        val hash = "aB".repeat(20)
        fun file(n: Int, path: String, named: Boolean = true) = direct(n).let {
            it.copy(url = "https://media.invalid/$path" + if (named) "/" + it.filename else "")
        }
        for (pick in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
            val reading = prefs.copy(audioLanguages = listOf("en"), preferredAudioOnly = only)
            for (named in listOf(false, true)) for ((start, end) in listOf(
                "cfg/playback/$hash/0/0" to "cfg/playback/$hash/0/1",
                "playback/realdebrid/$hash" to "playback/realdebrid/$hash", "tt1234" to "tt1234")) {
                val from = file(1, "$start/1/1", named)
                fun pickRow(pair: String, previous: StreamSource = from) = fresh(file(2, "$end/$pair", named),
                    source = previous, language = null, current = false, picked = pick, reading = reading)
                assertEquals(1, pickRow("01/02").size)
                for (bad in listOf("1/3", "2/2", "1/0")) assertTrue("$end/$bad $named", pickRow(bad).isEmpty())
                assertTrue(pickRow("1/2", file(1, "$start/1/3", named)).isEmpty())
            }
            for (path in listOf("realdebrid/$hash/1", "resolve/realdebrid/key/$hash/null/1",
                "playback/realdebrid/$hash/1", "static/$hash/1/3", "folder/1/3", "playback/static/$hash/1/3")) {
                val row = file(2, path)
                assertEquals(path, listOf(row), fresh(row, source = direct(1), language = null,
                    current = false, picked = pick, reading = reading))
            }
        }
    }

    @Test fun watchedEpisodeSupportsDirectAlternatesAndRejectsContradictionsOnEachPath() {
        val origin = direct(1)
        val two = direct(2)
        val host = "https://media.invalid"
        val file = requireNotNull(two.filename)
        val other = file.replace("S01E02", "S01E03")
        val errors = mutableListOf<String>()
        fun expect(label: String, allowed: Boolean, vararg candidates: StreamSource) {
            for (myAudio in listOf(true, false)) for (gesture in listOf(null, ManualEpisodeTarget(next) { true })) {
                val choice = fresh(*candidates, source = origin, current = false, language = null, picked = gesture,
                    reading = prefs.copy(audioLanguages = listOf("en"), preferredAudioOnly = myAudio))
                if (choice.isNotEmpty() != allowed) errors += label
            }
        }
        fun row(path: String, token: String = "next") = two.copy(url = path, nativePlaybackToken = token)
        val a = row("$host/d/A1/$file", "a").copy(videoSize = 3_000_000_000)
        val b = row("$host/d/B2/$file", "b").copy(videoSize = 3_100_000_000)
        expect("GA", true, a, b.copy(title = "[TB+] 4K"))
        expect("GB", true, row("https://sgp1.invalid/d/A1/$file", "a"), row("https://fra2.invalid/d/B2/$file", "b"))
        expect("GC", true, a, b)
        expect("GD nested credential", false, row("https://proxy.invalid/proxy/stream?d=https%3A%2F%2Fmedia.invalid%2Fd%2F$file&api_password=abc"))
        expect("GE", true, row("$host/d/A1/$file?download"))
        expect("GF", true, row("$host/d/A1/$file?name=&key=abc"))
        expect("GG", true, row("https://addon.invalid/play/98765432"))
        expect("GH", true, row("https://addon.invalid/resolve/abc/" + file.removeSuffix(".mkv")))
        expect("GI cleartext", false, row("http://cdn7.invalid/d/A1/$file"))
        expect("GJ", true, row("$host/v/abc/master.m3u8"))
        expect("GK unverified", false, row("https://addon.invalid/play/abcA", "a").copy(filename = null),
            row("https://addon.invalid/play/abcB", "b").copy(filename = null))
        expect("GL", true, row("https://addon.invalid/play/abcA/"))
        expect("GM", true, row("$host/d/A1?name=Test%20Series%20S01E02.mkv"))
        expect("GN", true, row("$host/d/A1/Test.Series.S01.2160p.WEB-DL.HEVC-Group/$file"))
        expect("GO", true, row("https://addon.invalid/play/abcA").copy(description = "Test.Series.S01.COMPLETE.2160p.WEB-DL.HEVC-Group\n$file"))
        val anon = row("$host/play/abcA").copy(filename = null)
        expect("WA", false, anon.copy(description = "Test Series S01E03 2160p"))
        expect("WB", false, anon.copy(description = "Other Show S01E02 2160p"))
        expect("WC", false, anon.copy(description = "WEB-DL 1080p"))
        expect("WD", false, anon.copy(title = "[RD download] 4K"))
        expect("WE", false, anon.copy(description = "2160p WEB-DL French"))
        expect("WF", false, row("$host/resolve/abc/3?token=1"))
        expect("WG", false, row("$host/Test.Series.S01E03.2160p/a/b/video.mkv"))
        expect("WH", false, row("$host/x/S01E02/E03.mkv"))
        expect("WI", false, row("$host/x/sample.mkv"))
        expect("WJ", false, row("$host/x/Test.Series.S01E02.2160p.zip"))
        expect("WK", false, row(origin.url!!))
        expect("WL", false, row("$host/d/A1/$other"))
        expect("WM", false, anon.copy(description = other))
        expect("WN", false, row("$host/d/A1/x.mkv").copy(filename = file.replace("WEB-DL", "WEB-DL.French.Dubbed")))
        expect("WO", false, row("$host/d/A1/x.mkv").copy(filename = file.replace("E02", "E02E03")))
        expect("WP", false, row("$host/Test.Series/Season%202/02.mkv").copy(filename = "02.mkv"))
        expect("WQ", false, row("$host/d/A1/x.mkv").copy(filename = file.replace("2160p", "720p")))
        expect("WR", false, row("$host/go?url=https%3A%2F%2Fmedia.invalid%2F$other"))
        expect("WS", false, row("$host/proxy/stream?d=https%3A%2F%2Fmedia.invalid%2Fd%2F$other&api_password=abc"))
        expect("wrong proxy name", false, row("$host/d/A1?name=Other%20Series%20S01E02.mkv"))
        expect("wrong name language", false, row("$host/d/A1?name=Test.Series.S01E02.French.mkv"))
        expect("wrong name grade", false, row("$host/d/A1?name=Test.Series.S01E02.720p.WEB-DL.mkv"))
        expect("unrelated query", false, row("$host/d/$file?download=alternate"))
        expect("two selectors", false, row("$host/d/$file?name=&Name=Other.Show.S01E02.mkv"))
        expect("expired", false, row("$host/d/$file?download&exp=1"))
        expect("trailing slash replay", false, row(origin.url + "/"))
        expect("short numbered root", false, row("$host/3"))
        expect("matching numeric leaf", true, row("$host/resolve/abc/2"))
        expect("matching short file", true, row("$host/v/S01E02/E02.mkv"))
        expect("wrong ordinal", false, row("$host/stream/0003"))
        expect("wrong short file", false, row("$host/v/S01E02/03.mkv"))
        expect("wrong season", false, row("$host/season%202/$file"))
        expect("new header", false, row("https://rotated.invalid/media/$file").copy(
            requestHeaders = mapOf("Referer" to "https://media.invalid")))
        for (changed in listOf("https://other.invalid:8443", "https://127.0.0.1", "https://10.0.0.1",
            "https://router", "https://router.lan", "https://host.internal", "https://box.local", "https://user@other.invalid"))
            expect("non-public or credentialed delivery", false, row("$changed/media/$file"))
        assertTrue(errors.distinct().toString(), errors.isEmpty())
    }

    @Test fun repeatedDeliveryNamesNeedTheWitnessedRouteAndIndependentFileEvidence() {
        val errors = mutableListOf<String>()
        fun check(label: String, a: StreamSource, b: StreamSource, allowed: Boolean = true) {
            for (picked in listOf(null, ManualEpisodeTarget(next) { true })) for (myAudio in listOf(false, true)) {
                val rows = fresh(b, source = a, language = null, current = false, picked = picked,
                    reading = prefs.copy(preferredAudioOnly = myAudio))
                if (rows != (if (allowed) listOf(b) else emptyList())) errors += label
            }
        }
        fun field(row: StreamSource, key: String, value: String) =
            row.copy(url = row.url + "?" + key + "=" + java.net.URLEncoder.encode(value, "UTF-8").replace("+", "%20"))
        val disposition = "response-content-disposition"
        fun attachment(row: StreamSource) = "attachment; filename=\"" + row.filename + "\""
        for (suffix in listOf("", ".English")) {
            val a = direct(1, "2160p.WEB-DL$suffix")
            val b = direct(2, "2160p.WEB-DL$suffix")
            for ((key, before, after) in listOf(
                Triple("name", "Test Series", "Test Series"),
                Triple(disposition, attachment(a), attachment(b)),
                Triple("fileIdx", "1", "2"),
            )) {
                val mounted = field(a, key, before)
                val current = field(b, key, after)
                check(key, mounted, current)
                check("unwitnessed $key", a, current, false)
                check("different host $key", mounted, current.copy(url = current.url!!.replace("media.", "another.")), false)
                check("duplicate $key", mounted, current.copy(url = current.url + "&" + key.uppercase() + "=b"), false)
                check("link alone $key", mounted, current.copy(filename = null), false)
                check("different $key", mounted, field(b, key, if (key == disposition) before else "Another Series"), false)
                for (extra in listOf(";action", "/file", "?id", "&id=2", "\r\n", "%3F", "#part")) {
                    check("nested $key", mounted, field(b, key, after + extra), false)
                }
                val proof = requireNotNull(WatchedRelease.capture(mounted, video.copy(url = mounted.url!!), 2160, null, 2L))
                assertTrue(proof.freshEpisode(listOf(group(current)), listOf(group(current)), detail, next, prefs,
                    false, releases, open = null) { false }.isEmpty())
            }
            val from = field(a, "fileIdx", "1")
            val to = field(b, "fileIdx", "2")
            for (wrong in listOf("1", "3", "02", "+2", "-2", "2.0", "2?file=other")) {
                check("other index", from, field(b, "fileIdx", wrong), false)
            }
            check("opposing typed index", from, to.copy(fileIdx = 7), false)
            check("unverified prior index", field(a, "fileIdx", "4"), to, false)
            check("other team", from, field(direct(2, team = "-Sibling"), "fileIdx", "2"), false)
            check("other selector", from, to.copy(url = to.url + "&sig=3"), false)
            for (key in listOf("id", "redirect", "source", "audio", "target", "url", "file", "path", "track", "action")) {
                check(key, field(a, key, "1"), field(b, key, "2"), false)
            }
        }
        assertTrue(errors.distinct().toString(), errors.isEmpty())
    }

    @Test fun aNamedMemberCanHavePunctuationAndMoveBetweenServersOfItsService() {
        val errors = mutableListOf<String>()
        fun check(label: String, a: StreamSource, b: StreamSource, allowed: Boolean = true) {
            for (picked in listOf(null, ManualEpisodeTarget(next) { true })) {
                val rows = fresh(b, source = a, current = false, language = null, picked = picked)
                if (rows != (if (allowed) listOf(b) else emptyList())) errors += label
            }
        }
        fun titled(n: Int, text: String) = direct(n, "$text.2160p.WEB-DL").let {
            it.copy(url = episodeUrl(it.filename!!))
        }
        for (text in listOf("What?", "Hit #1", "100%", "Who; Me", "Rock & Roll")) {
            val a = titled(1, text)
            val b = titled(2, text)
            check(text, a, b)
            check("wrong member", a, b.copy(url = titled(2, "Another?").url), false)
            check("wrong episode", a, b.copy(url = titled(3, text).url), false)
        }
        val a = direct(1)
        for (text in listOf("A/B", "A\\B", "Who?url=next", "Matter#t=1", "Other;url=next", "file%2Fpath",
            "Before?https:after", "Before?x%20y", "Before?\r\nAfter", "Before..%2e", "First?S01E03")) {
            check("route $text", a, titled(2, text), false)
        }
        val rd = direct(1, host = "https://sgp1-4.download.real-debrid.com")
        val tb = direct(1, badge = "[TB+] 4K", host = "https://store-01.tb-cdn.st")
        check("RD server", rd, direct(2, host = "https://fra2-4.download.real-debrid.com"))
        check("TB server", tb, direct(2, badge = "[TB+] 4K", host = "https://store-02.tb-cdn.st"))
        check("wrong TB", rd, direct(2, host = "https://store-02.tb-cdn.st"), false)
        check("wrong RD", tb, direct(2, badge = "[TB+] 4K", host = "https://fra2-4.download.real-debrid.com"), false)
        assertTrue(errors.distinct().toString(), errors.isEmpty())
    }

    @Test fun witnessedLinksDoNotDependOnOneRouteSpelling() {
        val missed = mutableListOf<String>()
        fun check(case: String, a: StreamSource, b: StreamSource) {
            for (gesture in listOf(null, ManualEpisodeTarget(next) { true })) {
                val reading = prefs.copy(audioLanguages = listOf("en"), preferredAudioOnly = true)
                if (fresh(b, source = a, current = false, language = null, picked = gesture) != listOf(b) ||
                    fresh(b, source = a, current = false, language = null, picked = gesture, reading = reading) != listOf(b)) missed += case
            }
        }
        val a = direct(1)
        val b = direct(2)
        val name = b.filename!!
        check("extension from link", a, b.copy(filename = name.removeSuffix(".mkv")))
        for (suffix in listOf("exe", "zip", "srt", "m3u8", "nzb")) {
            val other = name.removeSuffix(".mkv") + "." + suffix
            val row = b.copy(filename = other, url = episodeUrl("$other.mkv"))
            assertTrue(suffix, fresh(row, source = a).isEmpty())
        }
        check("name in text", a, b.copy(filename = null, description = name, url = "https://media.invalid/d/abc2.mkv"))
        check("same group different spelling", a, b.copy(filename = "Test Series S01E02 (2160p WEB-DL x265 Group).mkv",
            url = "https://media.invalid/m/Test.Series.S01E02.2160p.WEB-DL.x265.Group.mkv"))
        check("filename in link", a, b.copy(filename = null))
        for (host in listOf("https://media.invalid:8443", "http://192.168.1.5:3000", "http://nas.local:8096")) {
            for (route in listOf("install/p1ay", "play", "settings/PLAYBACK/rd", "streamcache/cached")) {
                val first = a.copy(url = "$host/$route/up1a6h7u8")
                val next = b.copy(url = "$host/$route/up2a6h7u8")
                check("$host/$route", first, next)
                check("folder per file", first.copy(url = first.url + "/" + a.filename),
                    next.copy(url = next.url + "/" + b.filename))
                assertTrue(fresh(next.copy(url = "http://elsewhere.local:8096/$route/other"), source = first,
                    current = false, language = null).isEmpty())
            }
        }
        for (key in listOf("apikey", "leaseTicket", "access_hash", "CDN.authority")) {
            check(key, a.copy(url = a.url + "?$key=abc123"), b.copy(url = b.url + "?$key=def456"))
            assertTrue(fresh(b.copy(url = b.url + "?$key=def456"), source = a, current = false, language = null).isEmpty())
        }
        for (field in listOf("path", "file", "episode", "filename", "redirect", "url", "source", "audio")) {
            assertTrue(fresh(b.copy(url = b.url + "?$field=other"), source = a.copy(url = a.url + "?$field=original"),
                current = false, language = null).isEmpty())
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun visualAndAudioMetadataDoesNotInventAHeightOrAnEpisode() {
        val missed = mutableListOf<String>()
        fun check(name: String, first: StreamSource, second: StreamSource) {
            for (gesture in listOf(null, ManualEpisodeTarget(next) { true })) {
                val reading = prefs.copy(audioLanguages = listOf("en"), preferredAudioOnly = true)
                if (fresh(second, source = first, reading = reading, language = "en", current = false, picked = gesture) != listOf(second))
                    missed += name
            }
        }
        for (description in listOf("4K Ultra HD, HDR10", "2160p, HD Audio 7.1", "4K | DTS:X HD MA")) {
            check(description, direct(1).copy(description = description), direct(2).copy(description = description))
        }
        fun withId(i: Int) = direct(i).let {
            it.copy(url = "https://media.invalid/d/3f2a91bc-e123-4c1d-9a7e-0b1c2d3e4f5$i/" + it.filename)
        }
        check("folder identifier", withId(1), withId(2))
        check("absolute", direct(1).copy(description = "S01E01 (E11)"), direct(2).copy(description = "S01E02 (E12)"))
        fun bare(i: Int, text: String) = direct(i).copy(filename = null, url = "https://media.invalid/d/abc$i.mkv", description = text)
        check("description only", bare(1, direct(1, "2160p.WEB-DL.English").filename!!),
            bare(2, direct(2, "2160p.WEB-DL.English").filename!!))
        val first = bare(1, "2160p WEB-DL English")
        val second = bare(2, "2160p WEB-DL English")
        check("label but no file name", first, second)
        for (wrong in listOf(second.copy(url = first.url), second.copy(bingeGroup = "other"),
            second.copy(sourceInstallation = SourceInstallation()), second.copy(description = "1080p WEB-DL English"),
            second.copy(description = "2160p WEB-DL English S01.E03"), second.copy(description = "Other.Show.S01E02.2160p.WEB-DL.English.mkv"),
            second.copy(description = "2160p WEB-DL French"), second.copy(url = "https://media.invalid/m/OtherMovie.mkv"))) {
            assertTrue(fresh(wrong, source = first, current = false).isEmpty())
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun theMountedPairIsStrongerThanADisplayNameOrMissingTechnicalLabel() {
        val misses = mutableListOf<String>()
        fun check(case: String, one: StreamSource, two: StreamSource, language: String? = "en", name: String = "Test Series") {
            for (gesture in listOf(null, ManualEpisodeTarget(next) { true })) {
                val found = fresh(two, source = one, meta = detail.copy(name = name), current = false, language = language,
                    reading = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf(language ?: "en")), picked = gesture)
                if (found != listOf(two)) misses += case + if (gesture == null) " auto" else " picked"
            }
        }
        for ((files, name) in listOf("Greys.Anatomy" to "Grey's Anatomy", "The.Office.US" to "The Office",
            "The.Flash.2014" to "The Flash", "Star.Trek.Discovery" to "Star Trek: Discovery",
            "Money.Heist" to "La Casa de Papel")) {
            check(files, direct(1, series = files), direct(2, series = files), name = name)
        }
        for (tags in listOf("2160p.60p.WEB-DL.English", "2160p.WEB-DL.Dual.Audio", "2160p.WEB-DL.MULTi.TRUEFRENCH",
            "2160p.WEB-DL.DUAL.Latino", "2160p.WEB-DL.MULTi.VFF", "2160p.WEB-DL.DUAL.VFF.ENG", "2160p.WEB-DL.Multi.Subs"))
            check(tags, direct(1, tags), direct(2, tags))
        for (title in listOf("Let.It.Go", "Ben", "The.Pack", "Da.Vinci")) {
            check(title, direct(1), direct(2, "$title.2160p.WEB-DL"))
            check("labelled $title", direct(1, "2160p.WEB-DL.English"), direct(2, "$title.2160p.WEB-DL.English"))
        }
        check("VOSTFR", direct(1, "2160p.WEB-DL.VOSTFR"), direct(2, "2160p.WEB-DL.VOSTFR"), "ja")
        val turkish = direct(1, "2160p.WEB-DL.Turkish")
        assertTrue(WatchedRelease.supportsEpisodePick(turkish))
        check("Turkish", turkish, direct(2, "2160p.WEB-DL.Turkish"), "tr")
        assertTrue(fresh(direct(2, "2160p.WEB-DL.English"), source = turkish, language = "tr", current = false).isEmpty())
        assertTrue(fresh(direct(2, "2160p.WEB-DL.French"), source = direct(1), current = false).isEmpty())
        check("previous unknown", direct(1), direct(2, "2160p.WEB-DL.MULTi.TRUEFRENCH"), language = null)
        check("labelled duplicate", direct(1, "2160p.WEB-DL.English"), direct(2, "2160p.WEB-DL.English"))
        val labelled = direct(1, "2160p.WEB-DL.English")
        val proof = requireNotNull(WatchedRelease.capture(labelled, video.copy(url = labelled.url!!), 2160, "en", 2L))
        val changed = direct(2, "2160p.WEB-DL.English", host = "https://untrusted.invalid")
        assertTrue(proof.eligible(listOf(group(changed)), next, 2L, releases) { false }.isEmpty())
        check("same service unknown", direct(1, badge = "[PKP+] 4K"), direct(2, badge = "[PKP+] 4K"))
        check("no service", direct(1, badge = "4K"), direct(2, badge = "4K"))
        check("no team", direct(1, team = ""), direct(2, team = ""))
        check("no grade", direct(1, "2160p", team = ""), direct(2, "2160p", team = ""))
        check("only title has quality", direct(1), direct(2, "WEB-DL.V2"))
        check("WebRip", direct(1), direct(2, "2160p.WEBRip"))
        check("description", direct(1).copy(description = "Test Series S01E01"), direct(2).copy(description = "Test Series S01E02"))
        check("repeated", direct(1).copy(description = direct(1).filename!!.removeSuffix(".mkv") + "\n3 GB"),
            direct(2).copy(description = direct(2).filename!!.removeSuffix(".mkv") + "\n3 GB"))
        assertTrue(misses.toString(), misses.isEmpty())
    }

    @Test fun witnessedOriginsPermitNamedMediaAndOpaqueDeliveryButNotNewTargetsOrCredentialHeaders() {
        val misses = mutableListOf<String>()
        for (host in listOf("https://media.invalid:8443", "http://192.168.1.5:3000", "https://media.invalid")) {
            val one = direct(1, host = host)
            val two = direct(2, host = host)
            fun accepts(name: String, a: StreamSource, b: StreamSource) {
                if (fresh(b, source = a, language = null, current = false) != listOf(b)) misses += "$name $host"
            }
            accepts("mounted", one, two)
            accepts("container", one, two.copy(url = two.url!!.removeSuffix(".mkv") + ".mp4"))
            if (host == "https://media.invalid") {
                accepts("named delivery", one.copy(url = one.url + "?key=abc123&d=77"), two.copy(url = two.url + "?key=def123&d=78"))
                accepts("referer", one, two.copy(requestHeaders = mapOf("Referer" to "https://example.org")))
                accepts("opaque", one, two.copy(url = "$host/playback/a1b2c3d4e2f"))
                accepts("resolve", one, two.copy(url = "$host/resolve/realdebrid/KEY/abc/null/0/" + two.filename))
            }
            for (bad in listOf(two.copy(url = two.url.replace(".mkv", ".rar")),
                two.copy(url = two.url + "?key=../other&d=2"), two.copy(url = "$host/opaque?key=a&d=9"),
                two.copy(url = "http://192.168.1.6:3000/m/" + two.filename),
                two.copy(url = "http://192.168.1.5:3001/m/" + two.filename),
                two.copy(requestHeaders = mapOf("Authorization" to "private")),
                two.copy(requestHeaders = mapOf("Referer" to "https://example.org/private"))))
                assertTrue(fresh(bad, source = one, current = false, language = null).isEmpty())
        }
        assertTrue(misses.toString(), misses.isEmpty())
    }

    @Test fun preferTheIdenticalEditionAndCollapseSignaturesWithoutDiscardingAValidSibling() {
        val one = direct(1)
        val two = direct(2)
        val rip = direct(2, "2160p.WEBRip").copy(nativePlaybackToken = "rip")
        val noTeam = direct(2, team = "").copy(nativePlaybackToken = "unmarked")
        val duplicate = two.copy(url = two.url + "?sig=b", nativePlaybackToken = "mirror")
        val rows = listOf(group(rip, noTeam, two, duplicate))
        val proof = requireNotNull(WatchedRelease.capture(one, video.copy(url = one.url!!), 2160, null, 2L))
        val selected = proof.freshEpisode(rows, rows, detail, next, prefs, false, releases) { false }.single().streams
        assertEquals(two, selected.first())
        assertEquals(setOf(rip, noTeam, two), selected.toSet())
    }

    @Test fun aManualEpisodePickCanSkipAheadButCannotAuthorizeAutoplayOrAnotherTarget() {
        val selected = Episode("series:1:7", "Seventh", 1, 7)
        val series = detail.copy(videos = detail.videos + selected)
        val origin = watched.copy(title = "Easynews 2160p", description = null, bingeGroup = "stable",
            filename = "Test.Series.S01E01.2160p.WEB-DL.x265-FLUX.mkv")
        val rows = List(91) { i ->
            val team = if (i < 85) "OTHER$i" else "FLUX"
            origin.copy(id = "candidate-$i", nativePlaybackToken = "token-$i", url = "https://media.invalid/sibling$i",
                filename = "Test.Series.S01E07.2160p.WEB-DL.x265-$team.mkv")
        }
        var current = true
        val pick = ManualEpisodeTarget(selected) { current }
        fun load(gesture: ManualEpisodeTarget?, reading: SourcePrefsSnapshot = prefs, meta: MetaDetail = series,
                 target: Episode = selected) = fresh(*rows.toTypedArray(), source = origin, meta = meta, selected = target,
            reading = reading, language = null, current = false, picked = gesture)
        for (preferred in listOf(true, false)) {
            val reading = prefs.copy(preferredAudioOnly = preferred, audioLanguages = listOf("en"))
            assertEquals(rows.takeLast(6), load(pick, reading))
            assertTrue(load(null, reading).isEmpty())
            assertTrue(load(ManualEpisodeTarget(next) { true }, reading).isEmpty())
            assertTrue(load(pick, reading, target = next).isEmpty())
            assertEquals(rows.takeLast(6), load(pick, reading.copy(isKids = true)))
            assertTrue(load(pick, reading.copy(maxResolution = 1080)).isEmpty())
            assertTrue(load(pick, reading, series.copy(videos = series.videos + selected.copy(id = "alias"))).isEmpty())
            assertTrue(load(pick, reading, series.copy(id = "other")).isEmpty())
            val locked = selected.copy(shuffleBlocked = true)
            assertTrue(load(ManualEpisodeTarget(locked) { true }, reading,
                series.copy(videos = detail.videos + locked), locked).isEmpty())
        }
        current = false
        assertTrue(load(pick).isEmpty())
    }

    @Test fun aLivePickCanUseUniqueSpecialsAndAliasedCatalogueIdsWithoutChangingAutoplay() {
        val misses = mutableSetOf<String>()
        for ((show, originId, episodeId) in listOf(
            Triple("series", "series:0:1", "series:0:2"),
            Triple("tmdb:99", "tt7:1:1", "tt7:1:2"),
            Triple("tv:program:9", "provider:program:4:1:1", "provider:program:4:1:2"),
            Triple("tv:program:9", "provider:part-alpha", "provider:part-beta"),
            Triple("kitsu:123", "kitsu:123:1", "kitsu:123:2"),
            Triple("series", first.id, next.id),
        )) {
            val season = if (":0:" in originId) 0 else 1
            val origin = first.copy(id = originId, season = season)
            val source = direct(1).let { it.copy(filename = it.filename!!.replace("S01", "S0$season"),
                url = it.url!!.replace("S01", "S0$season")) }
            val row = direct(2).let { it.copy(filename = it.filename!!.replace("S01", "S0$season"),
                url = it.url!!.replace("S01", "S0$season")) }
            val context = PlaybackContext(PlaybackContext.Owner("p", true), show, origin.id, detail.type.id,
                season, 1, detail.name, null, PlaybackContext.Provenance(null, null, false, null, null),
                hasExplicitSeason = true)
            for (release in listOf("2999-01-01", "2020", null)) {
                val target = next.copy(id = episodeId, season = season, released = release)
                val showDetail = detail.copy(id = show, videos = listOf(origin, target))
                var current = true
                val pick = ManualEpisodeTarget(target) { current }
                fun choose(gesture: ManualEpisodeTarget?, mount: PlaybackContext? = context,
                           meta: MetaDetail = showDetail, item: StreamSource = row): List<StreamSource> {
                    val media = video.copy(url = source.url!!, playbackContext = mount, watchPartyVideoId = origin.id)
                    val proof = requireNotNull(WatchedRelease.capture(source, media, 2160, null, 2L))
                    val rows = listOf(group(item))
                    return proof.freshEpisode(rows, rows, meta, target, prefs, false, releases,
                        gesture, EpisodePlaybackAccess()) { false }.flatMap { it.streams }
                }
                if (!pick.accepts(showDetail, origin.id, target.id) || choose(pick) != listOf(row)) misses.add("$episodeId/$release")
                if (season == 0 || release != null || showDetail.automaticEpisode(episodeId) == null)
                    assertTrue(choose(null).isEmpty())
                val stale = video.copy(url = source.url!!, watchPartyVideoId = origin.id,
                    playbackContext = context.copy(videoId = target.id))
                assertNull(WatchedRelease.capture(source, stale, 2160, null, 2L))
                assertTrue(choose(pick, context.copy(contentId = "other")).isEmpty())
                assertTrue(choose(pick, context.copy(episode = 3)).isEmpty())
                assertTrue(choose(pick, context.copy(hasExplicitSeason = false)).isEmpty())
                assertTrue(choose(pick, item = row.copy(filename = source.filename)).isEmpty())
                if (showDetail.automaticEpisode(episodeId) == null) assertTrue(choose(pick, null).isEmpty())
                for (wrong in listOf(target.copy(id = "different:1:3"), target.copy(hasExplicitSeason = false),
                    target.copy(hasExplicitEpisode = false), target.copy(queueBlocked = true), target.copy(shuffleBlocked = true))) {
                    val listing = showDetail.copy(videos = listOf(origin, wrong))
                    assertFalse(ManualEpisodeTarget(wrong) { true }.accepts(listing, origin.id, wrong.id))
                }
                val duplicate = showDetail.copy(videos = showDetail.videos + target.copy(id = "another"))
                assertTrue(choose(pick, meta = duplicate).isEmpty())
                current = false
                assertTrue(choose(pick).isEmpty())
            }
        }
        assertTrue(misses.toString(), misses.isEmpty())
    }

    @Test fun aLiveSkipPlanAuthorizesOnlyItsSelectedTargetAndNeverChangesAManualPick() {
        val series = "tt9100021"
        val rows = (1..4).map { Episode("$series:1:$it", "Episode $it", 1, it) }
        val show = detail.copy(id = series, videos = rows)
        val rules = requireNotNull(EpisodeIndex(series, rows, EpisodeBook()).edited(rows[1], WholeKind.RECAP))
            .copy(recap = EpisodeRule(omit = true))
        val plan = EpisodeAdvance(EpisodeIndex(series, rows, rules)) { true }
        val from = direct(1)
        val mount = video.copy(watchPartyVideoId = rows.first().id, url = from.url!!)
        val proof = requireNotNull(WatchedRelease.capture(from, mount, 2160, null, 2L))
        fun offer(number: Int, pick: ManualEpisodeTarget? = null, explicit: Boolean = false,
                  active: EpisodeAdvance? = plan, listing: MetaDetail = show, live: EpisodePlaybackAccess? = EpisodePlaybackAccess(),
                  source: StreamSource = direct(number)): List<StreamSource> {
            val groups = listOf(group(source))
            return proof.freshEpisode(groups, groups, listing, rows[number - 1], prefs, false, releases,
                pick, live, active, explicit) { false }.flatMap { it.streams }
        }
        assertEquals(listOf(direct(3)), offer(3))
        assertEquals(listOf(direct(3)), offer(3, live = null))
        assertTrue(offer(3, active = null).isEmpty())
        assertTrue(offer(2).isEmpty())
        assertTrue(offer(4, explicit = true).isEmpty())
        assertEquals(listOf(direct(2)), offer(2, explicit = true))
        assertTrue(offer(3, listing = show.copy(videos = rows.toList())).isEmpty())
        assertTrue(offer(3, source = direct(2)).isEmpty())
        val pick = ManualEpisodeTarget(rows[3]) { true }
        assertEquals(listOf(direct(4)), offer(4, pick))
        assertTrue(offer(3, pick).isEmpty())
        plan.retire()
        assertTrue(offer(3).isEmpty())
        assertEquals(listOf(direct(4)), offer(4, pick))
    }

    @Test fun aFailedEpisodePickKeepsItsReleaseAndCurrentRequestWithoutGrantingAnotherPlay() {
        val from = direct(1)
        val wanted = direct(2)
        val coordinator = PlayerSourceSwitchCoordinator()
        val session = coordinator.replaceOuterSession()
        val original = PlayerSourceSwitchState(session, video.copy(url = from.url!!), from)
        val ticket = requireNotNull(coordinator.beginEpisodeRequest(original, next))
        val request = beginPlayerEpisodeSwitch(original, next, ticket, providerGesture = { true })
        val pick = requireNotNull(request.pendingEpisodeSwitch)
        val failure = com.vortx.android.player.completePlayerEpisodeSwitch(request, pick,
            Result.failure(IllegalStateException()))
        val failed = com.vortx.android.player.applyPlayerEpisodeSwitchCompletion(request, pick, failure) { true }
        val again = requireNotNull(coordinator.beginEpisodeRequest(failed, next))
        val retry = beginPlayerEpisodeSwitch(failed, next, again, retry = true, providerGesture = { true })
        val pending = requireNotNull(retry.pendingEpisodeSwitch)
        assertTrue(pending.manualPick)
        assertNull(pending.providerGesture)
        val current = { coordinator.isCurrent(again) && retry.pendingEpisodeSwitch === pending }
        val target = ManualEpisodeTarget(pending.episode, current)
        fun offer(vararg rows: StreamSource, kids: Boolean) = fresh(*rows, source = from,
            reading = prefs.copy(isKids = kids), picked = target)
        for (kids in listOf(false, true)) {
            for (other in listOf(direct(3), direct(2, series = "Other.Show"), direct(2, tags = "720p.WEB-DL"))) {
                val wrong = other.copy(nativePlaybackToken = "other")
                assertTrue(offer(wrong, kids = kids).isEmpty())
                assertSame(wanted, offer(wrong, wanted, kids = kids).firstOrNull())
            }
            val alternate = direct(2, team = "-Other").copy(nativePlaybackToken = "other")
            assertSame(wanted, offer(alternate, wanted, kids = kids).firstOrNull())
            if (kids) assertTrue(offer(alternate, kids = true).isEmpty())
        }
        assertNotNull(coordinator.beginRequest(session))
        assertTrue(offer(wanted, kids = false).isEmpty())
        coordinator.replaceOuterSession()
        assertTrue(offer(wanted, kids = true).isEmpty())
    }

    @Test fun theSameTeamCanRotateDeliveryHostAsItsLanguageLabelComesAndGoesForAKid() {
        val family = "aggregate.example.org|2160p|WEB-DL"
        val kid = prefs.copy(isKids = true)
        val misses = mutableListOf<String>()
        for ((before, after) in listOf("" to "|English", "|English" to "")) {
            val source = direct(1).copy(bingeGroup = family + before)
            val copy = direct(2, host = "https://other.invalid").copy(bingeGroup = family + after)
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun offered(row: StreamSource, settings: SourcePrefsSnapshot = kid) =
                    fresh(row, source = source, reading = settings, picked = pick)
                assertEquals(listOf(copy), offered(copy, prefs))
                if (offered(copy) != listOf(copy)) misses += "$before->" + after + " pick=" + (pick != null)
                val other = direct(2, team = "-Other", host = "https://other.invalid").copy(bingeGroup = family + after)
                for (bad in listOf(other, copy.copy(title = "4K CAM"), copy.copy(title = "4K NSFW"),
                    copy.copy(sourceInstallation = SourceInstallation()), copy.copy(bingeGroup = "different"),
                    copy.copy(url = copy.url!!.replace("https:", "http:")),
                    copy.copy(url = copy.url!!.replace("other.invalid", "other.invalid:8443")),
                    copy.copy(url = copy.url!!.replace("other.invalid", "127.0.0.1")),
                    copy.copy(requestHeaders = mapOf("Test" to "no"))))
                    assertTrue(bad.id, offered(bad).isEmpty())
            }
        }
        assertTrue(misses.joinToString(), misses.isEmpty())
    }

    @Test fun aChildCanContinueOnlyTheSameAdmittedDirectReleaseAtPlay() {
        for (suffix in listOf(".English", "")) {
            val origin = direct(1, "2160p.WEB-DL$suffix")
            val wanted = direct(2, "2160p.WEB-DL$suffix")
            val kids = prefs.copy(isKids = true)
            fun offer(item: StreamSource, reading: SourcePrefsSnapshot = kids): List<StreamSource> {
                val manual = fresh(item, source = origin, reading = reading, picked = ManualEpisodeTarget(next) { true })
                return fresh(item, source = origin, reading = reading).also { assertEquals(it, manual) }
            }
            assertEquals(listOf(wanted), offer(wanted))
            assertTrue(offer(wanted.copy(title = "4K NSFW")).isEmpty())
            assertTrue(offer(wanted.copy(title = "4K CAM")).isEmpty())
            assertTrue(offer(wanted, kids.copy(excludeTerms = listOf("hevc"), avoidBehavior = "rank")).isEmpty())
            assertTrue(offer(wanted, kids.copy(maxResolution = 1080)).isEmpty())
            assertTrue(offer(direct(2, team = "-Others")).isEmpty())
            assertTrue(offer(direct(2, tags = "2160p.WEBRip")).isEmpty())
            val relay = direct(2, "2160p.WEB-DL$suffix", host = "https://other.invalid")
            assertEquals(listOf(relay), offer(relay))
            assertTrue(offer(relay.copy(sourceInstallation = SourceInstallation())).isEmpty())
            assertTrue(offer(direct(2, host = "https://127.0.0.1")).isEmpty())
            assertTrue(offer(direct(3)).isEmpty())
            assertTrue(fresh(wanted, source = origin, reading = kids, visible = emptyList()).isEmpty())
            assertTrue(fresh(wanted, source = origin, reading = kids, picked = ManualEpisodeTarget(next) { false }).isEmpty())
        }
    }

    @Test fun gesturesCanGoBackOrChangeSeasonWithoutMakingEitherAnAutomaticSuccessor() {
        val third = Episode("series:1:3", "Third", 1, 3)
        val later = Episode("series:2:4", "Other season", 2, 4)
        val series = detail.copy(videos = detail.videos + third + later)
        val playing = direct(2)
        val proof = requireNotNull(WatchedRelease.capture(playing,
            video.copy(url = playing.url!!, watchPartyVideoId = next.id), 2160, null, 2L))
        for ((target, row) in listOf(first to direct(1), third to direct(3), later to direct(4).let {
            it.copy(url = it.url!!.replace("S01", "S02"), filename = it.filename!!.replace("S01", "S02"))
        })) {
            val groups = listOf(group(row))
            fun match(pick: ManualEpisodeTarget?) = proof.freshEpisode(groups, groups, series, target,
                prefs, false, releases, pick) { false }.flatMap { it.streams }
            val pick = ManualEpisodeTarget(target) { true }
            assertEquals(listOf(row), match(pick))
            assertEquals(if (target == third) listOf(row) else emptyList(), match(null))
            for (open in listOf(null, EpisodePlaybackAccess())) {
                val kids = proof.freshEpisode(groups, groups, series, target, prefs.copy(isKids = true),
                    false, releases, pick, open) { false }.flatMap { it.streams }
                assertEquals(if (open == null) emptyList() else listOf(row), kids)
            }
        }
    }

    @Test fun rotatingDeliveryCodesCannotContradictOrProveAnEpisode() {
        val previous = direct(1)
        val member = direct(2)
        val stamp = "aY2elURIYQa8xZ2J_hGkta4X9-7I4SO3goUfHNnr3yyeLoUyEcXHmT6mJaJBqPwdgE6X5"
        fun route(row: StreamSource, value: String) = row.copy(url = "https://media.invalid/$value")
        val paths = listOf("api/v1/proxy/e.$stamp.$stamp/", "api/v1/debrid/playback/$stamp/-/$stamp/$stamp/", "dl/$stamp/")
        for (path in paths) {
            val origin = route(previous, path + previous.filename)
            val row = route(member, path + member.filename)
            assertEquals(listOf(row), fresh(row, source = origin, language = null))
            assertTrue(fresh(route(member, path + previous.filename), source = origin).isEmpty())
        }
        for (path in listOf("api/v1/engine/stream/$stamp", "dl/$stamp.mkv")) {
            val row = route(member, path)
            assertEquals(listOf(row), fresh(row, source = previous, language = null))
        }
        val wrong = listOf("dl/${stamp}S01E03/$stamp", "dl/${stamp}S01E03/$stamp.mkv",
            "dl/${stamp}9S01E03.mkv", "dl/${stamp}S01E02E03.mkv", "dl/${stamp}S01E02-03.mkv",
            "dl/$stamp/Show_1x03_Another_Story.mkv", "dl/$stamp/Show_Season1_1x03_The_Long_Story.mkv", "dl/$stamp/S01/E03/${member.filename}",
            "dl/$stamp/${member.filename}?episode=3&season=1", "dl/$stamp/trailer/${member.filename}",
            "dl/$stamp/720p/${member.filename}", "dl/$stamp/${member.filename}.zip")
        for ((index, path) in wrong.withIndex()) {
            assertTrue("negative route $index", fresh(route(member, path), source = previous).isEmpty())
        }
    }

    @Test fun aLanguageSuffixCanChangeOnlyWithinTheSameVerifiedFamily() {
        val base = "aggregate.example.org|1080p|WEB-DL"
        fun row(n: Int, suffix: String, team: String = "-Group", tags: String = "1080p.WEB-DL") =
            direct(n, tags, badge = "✅ • ${tags.take(5)}", team = team).copy(
                bingeGroup = base + suffix, nativePlaybackToken = "file-$n$team")
        for (only in listOf(false, true)) for (tap in listOf(null, ManualEpisodeTarget(next) { true })) {
            fun offer(before: String, vararg after: StreamSource, language: String? = null): List<StreamSource> {
                val source = row(1, before)
                val proof = requireNotNull(WatchedRelease.capture(source, video.copy(url = source.url!!), 1080, language, 2L))
                val rows = listOf(group(*after))
                val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf(language ?: "en"))
                return proof.freshEpisode(rows, rows, detail, next, reading, false, releases, tap,
                    EpisodePlaybackAccess()) { false }.flatMap { it.streams }
            }
            for ((before, after) in listOf("|English" to "", "" to "|English", "|English" to "|Multi",
                "|English" to "|Unknown", "|English" to "|English|French", "|English|French" to "|English",
                "|Multi" to "", "|Dual Audio" to "|English")) {
                val wanted = row(2, after)
                val sibling = row(2, after, "-Others")
                assertEquals(listOf(wanted, sibling), offer(before, sibling, wanted))
                assertEquals(listOf(sibling), offer(before, sibling))
                val rotated = wanted.copy(url = wanted.url!!.replace("media.invalid", "second.invalid"))
                assertEquals(listOf(rotated), offer(before, rotated))
            }
            val unknown = row(2, "")
            assertEquals(listOf(unknown), offer("|Japanese", unknown, language = "ja"))
            assertEquals(listOf(row(2, "|Group")), offer("|Group", row(2, "|Others", "-Others"), row(2, "|Group")))
            for (wrong in listOf(row(2, "|French"), row(2, "|French|Unknown"), row(2, "|Group"),
                row(2, "|1080p"), row(2, "|"), row(2, "|service"), row(2, "|French", "-Others"),
                row(2, "", tags = "1080p.WEBRip"), row(2, "", tags = "2160p.WEB-DL"),
                row(2, "", tags = "1080p.WEB-DL.French"), row(3, ""),
                unknown.copy(sourceInstallation = SourceInstallation()), unknown.copy(bingeGroup = "other|1080p|WEB-DL"),
                unknown.copy(bingeGroup = "aggregate.example.org|1080p|WEBRip"))) {
                assertTrue(offer("|English", wrong).isEmpty())
            }
        }
    }

    @Test fun changingTheLanguageSuffixWorksForNamedAndNamelessPlaybackRoutesOnlyAtLiveSelection() {
        val code = "aY2elURIYQa8xZ2J_hGkta4X9-7I4SO3goUfHNnr3yyeLoUyEcXHmT6mJaJBqPwdgE6X5"
        val home = "https://aggregate.example.org/api/v1"
        val routes = listOf<(Int, String) -> String>(
            { n, file -> "$home/debrid/playback/$code/-/$code$n/bWV0YQ$n/$file" },
            { n, file -> "$home/proxy/e.$code.$code$n/$file" },
            { n, _ -> "https://worker.example.workers.dev/dl/$code$n" },
            { n, _ -> "$home/debrid/playback/$code/-/$code$n/bWV0YQ$n/unknown" },
        )
        for ((index, link) in routes.withIndex()) {
            fun row(n: Int, suffix: String, team: String = "Group"): StreamSource {
                val name = "Test.Series.S01E0$n.1080p.WEB-DL.H.264-$team.mkv"
                val id = 10 * n + team.length
                return watched.copy(id = "file$id", nativePlaybackToken = "file$id",
                    title = "✅ • 1080p\n📦1.4 GB", description = null, url = link(id, name), filename = name,
                    videoSize = 1_400_000_000L, bingeGroup = "aggregate.example.org|1080p|WEB-DL$suffix")
            }
            for (before in listOf("|English", "")) for (after in listOf("|English", "", "|Multi")) {
                val from = row(1, before)
                val wanted = row(2, after)
                val proof = requireNotNull(WatchedRelease.capture(from, video.copy(url = from.url!!), 1080, null, 2L))
                for (only in listOf(false, true)) for (tap in listOf(null, ManualEpisodeTarget(next) { true })) {
                    fun select(rows: List<StreamSource>, open: EpisodePlaybackAccess? = EpisodePlaybackAccess()): StreamSource? {
                        val raw = listOf(StreamGroup("Torrentio", rows, "https://aggregate.example.org/configuration"))
                        return proof.freshEpisode(raw, raw, detail, next, prefs.copy(preferredAudioOnly = only),
                            false, releases, tap, open) { false }.flatMap { it.streams }.firstOrNull()
                    }
                    val sibling = row(2, after, "Others")
                    assertEquals("route $index", wanted, select(listOf(sibling, wanted)))
                    assertEquals("route $index", sibling, select(listOf(sibling)))
                    assertFalse(proof.namedEpisode(sibling, next))
                    assertNull(select(listOf(sibling), open = null))
                    assertNull(select(listOf(row(3, after))))
                    if (before != after) {
                        assertNull(select(listOf(wanted), open = null))
                        val rotated = wanted.copy(url = wanted.url!!.replace(".example.", ".other."))
                        assertEquals("route $index", rotated, select(listOf(rotated)))
                        assertNull(select(listOf(rotated.copy(sourceInstallation = SourceInstallation()))))
                        assertNull(select(listOf(rotated.copy(requestHeaders = mapOf("Referer" to home)))))
                    }
                }
            }
        }
    }

    @Test fun aCreditedFileWithoutASourceWordCanKeepTheSameGroupAcrossLanguageLabels() {
        val base = "aggregate.example.org|1080p|WEB-DL"
        fun row(n: Int, suffix: String, team: String = "SubsPlease"): StreamSource {
            val file = "[$team] Dr. Stone - S04E0$n (1080p) [AB12CD3$n].mkv"
            return direct(n, badge = "1080p").copy(filename = file, url = episodeUrl(file), bingeGroup = base + suffix)
        }
        val from = Episode("series:4:5", "Start", 4, 5)
        val target = Episode("series:4:6", "Finish", 4, 6)
        val meta = detail.copy(name = "Dr. Stone", videos = listOf(from, target))
        for ((before, after) in listOf("|English" to "", "" to "|English", "|English" to "|Multi",
            "|en" to "", "" to "|eng", "|eng" to "|English")) {
            val source = row(5, before)
            val proof = requireNotNull(WatchedRelease.capture(source, video.copy(url = source.url!!,
                watchPartyVideoId = from.id), 1080, "en", 2L))
            for (pick in listOf(null, ManualEpisodeTarget(target) { true })) {
                fun choose(file: StreamSource): List<StreamSource> {
                    val rows = listOf(group(file))
                    return proof.freshEpisode(rows, rows, meta, target, prefs, false, releases, pick,
                        EpisodePlaybackAccess()) { false }.flatMap { it.streams }
                }
                val preferred = row(6, after)
                assertEquals(listOf(preferred), choose(preferred))
                for (bad in listOf(row(7, after), row(6, after, "OtherSubs"), row(6, "|German"),
                    preferred.copy(bingeGroup = "another|1080p|WEB-DL"), preferred.copy(title = "720p"),
                    preferred.copy(bingeGroup = "aggregate.example.org|1080p|BluRay")))
                    assertTrue(choose(bad).isEmpty())
            }
        }
    }

    @Test fun onlyTheCurrentPlayerCanTryOtherGroupsAfterTheWatchedReleaseIsExhausted() = runBlocking {
        val viewer = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val base = "https://addon.invalid/manifest.json"
        val pinOrigin = SourcePinOrigin.installed("p", listOf(org.json.JSONObject().put("transportUrl", base))).getValue(base)
        fun context(ep: Episode) = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, ep.id,
            detail.type.id, ep.season, ep.episode, detail.name, null,
            PlaybackContext.Provenance(null, null, false, null, null), viewer.revision)
        fun row(id: String, episode: Int = 2, team: String = "NTb", release: String = "watched"): StreamSource {
            val name = "Test.Series.S01E0$episode.1080p.WEB-DL.DDP5.1.AV1-$team.mkv"
            return watched.copy(id = id, title = "1080p", description = name, filename = name,
                url = "https://media.invalid/play/$id/$name", nativePlaybackToken = id, bingeGroup = release,
                videoSize = 1_400_000_000L)
        }
        val origin = row("first", 1)
        val playing = video.copy(url = origin.url!!, playbackContext = context(first))
        val proof = requireNotNull(WatchedRelease.capture(origin, playing, 1080, "en", 2L))
        val live = EpisodePlaybackAccess(providerOwner = viewer, mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN))
        val copies = (1..116).map { row("alt$it", team = "FLUX", release = "group$it") }
        val wanted = copies.first()
        val pinned = copies[5]
        val pin = ResolvedPin(SourcePin(pinned.addon, "1080p", "WEB", pinned.bingeGroup, pinOrigin.token("p")),
            SourcePinScope.ENTRY, "p")
        fun order(rows: List<StreamSource>, mode: String = "auto", open: EpisodePlaybackAccess? = live,
                  reading: SourcePrefsSnapshot = prefs, bound: ResolvedPin? = null, visible: List<StreamSource> = rows,
                  failed: (StreamSource) -> Boolean = { false }): List<StreamSource> {
            val reply = group(*rows.toTypedArray()).copy(pinOrigin = pinOrigin)
            val panel = if (mode == "panel") ManualEpisodeTarget(next) { true } else null
            return proof.freshEpisode(listOf(reply), listOf(reply.copy(streams = visible)), detail, next,
                reading, false, releases, panel, open, deliberate = mode == "next", pin = bound,
                failed = failed).flatMap { it.streams }
        }
        val original = row("original")
        val wrong = row("wrong", 3)
        for (mode in listOf("auto", "next", "panel")) {
            for (invalid in listOf(wrong, original.copy(description = "Other Show S01E02.mkv"),
                original.copy(url = original.url + "?episode=3"), original.copy(title = "Trailer"),
                original.copy(title = "Not cached"))) {
                assertEquals("$mode ${invalid.id}", wanted, order(listOf(invalid) + copies, mode).firstOrNull())
            }
            assertEquals(wanted, order(copies, mode).firstOrNull())
            assertEquals(pinned, order(copies, mode, bound = pin).firstOrNull())
            assertEquals(original, order(copies + original, mode, bound = pin).firstOrNull())
            assertEquals(pinned, order(copies + original, mode, bound = pin) { it == original }.firstOrNull())
        }
        val attempts = mutableListOf<StreamSource>()
        val chosen = BingeCandidates.firstVerified(order(copies + original + row("second")),
            { item, result -> proof.matchesResolvedEpisode(result, item, next, detail, viewer, live) }) { item ->
            attempts += item
            if (item == wanted) Result.success(Playable(item.url!!, "x", playbackContext = context(next)))
            else Result.failure(IllegalStateException("dead"))
        }
        assertEquals(listOf(original, row("second"), wanted), attempts)
        assertEquals(wanted, chosen?.first)
        assertTrue(order(listOf(wanted), open = null).isEmpty())
        assertTrue(order(listOf(wanted), open = EpisodePlaybackAccess(providerOwner = viewer.copy(revision = 9L))).isEmpty())
        assertTrue(order(listOf(wanted), visible = emptyList()).isEmpty())
        assertTrue(order(listOf(wanted.copy(title = "French"))).isEmpty())
        assertTrue(order(listOf(wanted.copy(title = "French")), reading = prefs.copy(
            preferredAudioOnly = true, audioLanguages = listOf("en"))).isEmpty())
        val kids = prefs.copy(isKids = true)
        assertEquals(wanted, order(listOf(wanted), reading = kids).singleOrNull())
        assertTrue(order(listOf(wanted.copy(url = wanted.url!!.replace("media.invalid", "other.invalid"))),
            reading = kids).isEmpty())
        for ((index, denied) in listOf(wanted.copy(sourceInstallation = SourceInstallation()),
            wanted.copy(url = wanted.url + "?episode=3"), wanted.copy(title = "Not cached"),
            wanted.copy(url = null, isTorrent = true, infoHash = "a".repeat(40), fileIdx = 0),
            wanted.copy(filename = wanted.filename!!.replace("1080p", "720p")),
            wanted.copy(description = "Other Show S01E02.mkv"), wanted.copy(videoSize = 10_000_000L)).withIndex())
            assertTrue("excluded row $index", order(listOf(denied)).isEmpty())
    }

    @Test fun aFixedGroupMayUseAQualifiedSiblingAfterTheWatchedTeamButNeverBefore() {
        val teams = listOf("Group", "Others", "Third", "Fourth", "Fifth", "Sixth")
        fun code(n: Int, size: Int): String {
            val alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
            var seed = (n + 1).toULong() * 0x9E3779B97F4A7C15uL
            return buildString {
                repeat(size) {
                    seed = seed * 6364136223846793005uL + 1442695040888963407uL
                    append(alphabet[(seed shr 58).toInt()])
                }
            }
        }
        val routes = listOf("https://aggregate.example.org/api/v1/proxy",
            "https://aggregate.example.org/api/v1/debrid/playback",
            "https://worker.example.workers.dev/dl", "https://cdn.example.org/f")
        val misses = mutableSetOf<String>()
        for (route in routes) for (audio in listOf("", "Unknown", "English", "Multi", "Dual Audio", "English | French")) {
            val label = when (audio) { "English" -> "EN "; "English | French" -> "EN FR "; else -> "" }
            val language = if (audio.isEmpty()) "" else "\n🌐 $audio"
            val groupId = "aggregate.example.org|1080p|WEB-DL" + if (audio.isEmpty()) "" else "|" + audio.replace(" | ", "|")
            fun member(n: Int, team: String, tags: String = "1080p.WEB-DL"): StreamSource {
                val name = "Test.Series.S01E0$n.$tags.H.264-$team.mkv"
                val id = (n * 10 + teams.indexOf(team)).toString()
                val path = when {
                    route.endsWith("/proxy") -> "$route/e.${code(id.toInt(), 43)}.${code(id.toInt() + 200, 400)}"
                    route.endsWith("/playback") -> "$route/${code(1, 43)}/-/${code(id.toInt(), 86)}/${code(id.toInt() + 100, 22)}"
                    else -> "$route/a${id}b"
                }
                return watched.copy(id = id, nativePlaybackToken = id, title = "${label}✅ • ${tags.take(5)}\n📦1.4 GB$language",
                    filename = name, url = "$path/$name", description = "$name\n👤 120 💾 3 GB ⚙️ Tracker",
                    bingeGroup = groupId, videoSize = 1_400_000_000L)
            }
            val from = member(1, teams.first())
            val original = video.copy(url = from.url!!)
            val proof = WatchedRelease.capture(from, original, 1080, null, 2L)
            val all = teams.asReversed().map { member(2, it) }
            val tag = route.substringAfter("https://").substringBefore('/') + " " + audio
            if (proof == null) { misses += "origin $tag"; continue }
            for (only in listOf(false, true)) for (tap in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun offer(rows: List<StreamSource>, failures: Set<StreamSource> = emptySet()): List<StreamSource> {
                    val reply = listOf(StreamGroup("Torrentio", rows, "https://aggregate.example.org/configuration"))
                    return proof.freshEpisode(reply, reply, detail, next,
                        prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en")), false, releases, tap,
                        EpisodePlaybackAccess()) { it in failures }.flatMap { it.streams }
                }
                if (offer(all) != listOf(all.last()) + all.take(2)) misses += "preferred $tag"
                if (offer(all.dropLast(1)).firstOrNull() !in all.dropLast(1)) misses += "alternate $tag"
                if (offer(all, setOf(all.last())).firstOrNull() !in all.dropLast(1)) misses += "failover $tag"
                val sibling = all.first()
                val unsafe = listOf(member(3, "Others"), member(2, "Others", "720p.WEB-DL"),
                    member(2, "Others", "1080p.WEBRip"), sibling.copy(sourceInstallation = SourceInstallation()),
                    sibling.copy(bingeGroup = "another"), sibling.copy(title = "1080p\nAudio: French"),
                    sibling.copy(filename = from.filename), sibling.copy(url = from.url),
                    sibling.copy(url = sibling.url + "?url=https%3A%2F%2Felsewhere.invalid%2Fother"))
                if (offer(unsafe).isNotEmpty()) misses += "unsafe $tag"
                if (offer(listOf(member(2, "Others", "1080p.BluRay.REMUX"))).isEmpty()) misses += "higher $tag"
            }
        }
        assertTrue(misses.joinToString(), misses.isEmpty())
    }

    @Test fun anUncreditedNumberedPairCanChangeFileIdsOnlyOnTheWitnessedInstantService() {
        val third = Episode("series:1:3", "Third", 1, 3)
        val show = detail.copy(name = "Test Series (2004)", videos = listOf(first, next, third))
        val errors = mutableSetOf<String>()
        for ((addon, namespace) in listOf("Provider" to "provider", "AIOStreams" to "multisource|service",
            "Comet" to "comet|torbox", "Torrentio" to "torrentio", "Provider" to "torrentio")) {
            fun row(n: Int, key: String, tags: String = "2160p.WEB-DL", series: String = "Test.Series.2004"): StreamSource {
                val name = "$series.S01E0$n.$tags.mkv"
                return direct(n).copy(id = key, nativePlaybackToken = key, addon = addon, filename = name,
                    url = "https://media.invalid/m/$key/$name", bingeGroup = "$namespace|" + key.repeat(40))
            }
            val origin = row(1, "a")
            val wanted = row(2, "b")
            val alternative = row(2, "c")
            val voice = alternative.copy(description = "Audio: English")
            val dubbed = alternative.copy(description = "Audio: French")
            val mixed = row(2, "f").copy(description = "MULTi")
            val added = row(2, "d", "2160p.WEB-DL.English")
            val later = row(3, "e")
            val current = requireNotNull(WatchedRelease.capture(origin, video.copy(url = origin.url!!), 2160, "en", 2L))
            val intent = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true, allowOtherMain = true)
            assertTrue(current.namedEpisode(dubbed, next))
            assertFalse(current.namedEpisode(added, next))
            assertEquals(intent, current.retryIntent(dubbed, intent))
            assertFalse(current.retryIntent(added, intent)!!.mayUseOtherMain)
            assertFalse(current.permitsRetryAudio(row(2, "c", "2160p.WEB-DL.French"), next.title, prefs, intent))
            for (manual in listOf(false, true)) for (only in listOf(false, true)) {
                val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
                fun choose(vararg rows: StreamSource, from: StreamSource = origin, language: String? = null,
                           target: Episode = next, settings: SourcePrefsSnapshot = reading, live: Boolean = true,
                           shown: Boolean = true, failed: Boolean = false): List<StreamSource> {
                    val proof = WatchedRelease.capture(from, video.copy(url = from.url!!), 2160, language, 2L)
                        ?: return emptyList()
                    val raw = listOf(StreamGroup(addon, rows.toList(), "https://addon.invalid"))
                    val visible = if (shown) StreamRanking.applyUserFilters(raw, settings) else emptyList()
                    val pick = if (manual) ManualEpisodeTarget(target) { true } else null
                    val open = if (live) EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent(language,
                        PlaybackAudioIntent.Role.MAIN)) else null
                    return proof.freshEpisode(raw, visible, show, target, settings, false, releases, pick, open) { failed }
                        .flatMap { it.streams }
                }
                fun expect(label: String, actual: List<StreamSource>, first: StreamSource? = null) {
                    if (actual.firstOrNull() != first) errors += "$namespace $label"
                }
                expect("neither labelled", choose(wanted), wanted)
                expect("heard", choose(wanted, voice, language = "en"), voice)
                expect("same technical ending", choose(added, wanted, language = "en"), wanted)
                expect("mixed", choose(dubbed, mixed, language = "en"), mixed)
                expect("unknown", choose(dubbed, wanted, language = "en"), wanted)
                expect("last resort", choose(dubbed, language = "en"), dubbed.takeUnless { only })
                expect("different ending", choose(row(2, "c", "2160p.WEB-DL.French"), language = "en"))
                expect("pick", choose(later, target = third), later.takeIf { manual })
                expect("no publication", choose(wanted, live = false))
                expect("hidden", choose(wanted, shown = false))
                expect("failed", choose(wanted, failed = true))
                expect("max height", choose(wanted, settings = reading.copy(maxResolution = 1080)))
                expect("exclude", choose(wanted, settings = reading.copy(excludeTerms = listOf("web-dl"))))
                expect("Kids", choose(wanted, settings = reading.copy(isKids = true)))
                expect("no service", choose(wanted.copy(title = "4K"), from = origin.copy(title = "4K")))
                for ((i, bad) in listOf(later, row(2, "d", series = "Test.Series.1978"), row(2, "d", series = "Other"),
                    row(2, "d", "2160p.WEBRip"), row(2, "d", "2160p.BluRay.REMUX"), row(2, "d", "1080p.WEB-DL"),
                    row(2, "d", "2160p.WEB-DL.HEVC-Other"), wanted.copy(title = "[AD+] 4K"),
                    wanted.copy(title = "[RD+] [AD+] 4K"), wanted.copy(title = "4K"),
                    wanted.copy(sourceInstallation = SourceInstallation()), wanted.copy(addon = "Other"),
                    wanted.copy(bingeGroup = "another|" + "c".repeat(40)), wanted.copy(nativePlaybackToken = origin.nativePlaybackToken),
                    wanted.copy(url = origin.url), wanted.copy(url = "https://media.invalid/m/opaque"),
                    wanted.copy(url = wanted.url!!.replace("https:", "http:")), wanted.copy(url = wanted.url + "?episode=3"),
                    wanted.copy(requestHeaders = mapOf("Cookie" to "fixture")), wanted.copy(isTorrent = true),
                    wanted.copy(description = "Other Show S01 COMPLETE"), wanted.copy(description = "S01E03"),
                    wanted.copy(url = wanted.url + "?exp=1"), wanted.copy(infoHash = "c".repeat(40)),
                    wanted.copy(title = "4K uncached [RD+]")).withIndex()) {
                    expect("conflict $i", choose(bad))
                }
            }
        }
        assertTrue(errors.toString(), errors.isEmpty())
    }

    @Test fun perFilePinsAndExplicitOrderChooseOnlyAmongAlreadyVerifiedCopies() {
        val base = "https://addon.invalid/manifest.json"
        val descriptor = org.json.JSONObject().put("transportUrl", base)
        val installation = SourcePinOrigin.installed("viewer", listOf(descriptor)).getValue(base)
        for (team in listOf("", "-Group")) {
            fun row(n: Int, key: String, label: String? = null) = direct(n, team = team).let {
                it.copy(id = key, nativePlaybackToken = key, description = label, bingeGroup = "provider|" + key.repeat(40),
                    url = "https://media.invalid/media/$key/" + it.filename)
            }
            val origin = row(1, "a")
            val blank = row(2, "b")
            val voice = row(2, "c", "Audio: English")
            val different = row(2, "d", "Audio: French")
            val third = row(2, "e")
            val pin = ResolvedPin(SourcePin(blank.addon, "4K", "WEB", blank.bingeGroup, installation.token("viewer")),
                SourcePinScope.ENTRY, "viewer")
            val proof = requireNotNull(WatchedRelease.capture(origin, video.copy(url = origin.url!!), 2160, "en", 2L))
            val open = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN))
            fun choose(vararg rows: StreamSource, order: Boolean = false, only: Boolean = false, bound: ResolvedPin? = null,
                       failed: StreamSource? = null): List<StreamSource> {
                val raw = listOf(group(*rows).copy(pinOrigin = installation))
                val settings = prefs.copy(useAddonOrder = order, preferredAudioOnly = only, audioLanguages = listOf("en"))
                return proof.freshEpisode(raw, raw, detail, next, settings, false, releases, open = open, pin = bound) {
                    it == failed
                }.flatMap { it.streams }
            }
            assertEquals(listOf(voice, blank), choose(blank, voice))
            assertEquals(listOf(blank, voice), choose(blank, voice, order = true))
            assertEquals(listOf(blank, voice), choose(voice, blank, bound = pin))
            assertEquals(listOf(blank, voice), choose(voice, blank, bound = pin, order = true))
            assertEquals(listOf(voice), choose(voice, blank, bound = pin, failed = blank))
            assertEquals(listOf(voice, blank), choose(blank, voice, bound = pin.copy(profile = "elsewhere")))
            val other = pin.copy(pin = pin.pin.copy(bingeGroup = different.bingeGroup))
            assertEquals(listOf(voice), choose(different, voice, only = true, bound = other))
            val shown = listOf(group(voice, third, blank).copy(pinOrigin = installation))
            val deliveries = EpisodeDeliveries("batch", listOf(voice, third, blank))
            fun retry(live: ResolvedPin?, failed: StreamSource? = null) =
                deliveries.next(voice, "batch", shown, pin = live) { it == failed }.flatMap { it.streams }
            assertEquals(listOf(third), retry(null))
            assertEquals(listOf(blank), retry(pin))
            assertEquals(listOf(third), retry(pin, blank))
            assertTrue(deliveries.next(blank, "batch", shown, pin = pin) { false }.isEmpty())
        }
    }

    @Test fun aLanguageBetweenCodecAndTeamPreservesTheActualCreditInBothDirections() {
        val errors = mutableSetOf<String>()
        for (namespace in listOf("provider", "torrentio", "comet|torbox")) {
            fun row(n: Int, key: String, audio: String = "", group: String = "FLUX"): StreamSource {
                val file = "Test.Series.S01E0$n.1080p.WEB-DL.DDP5.1.H.264$audio-$group.mkv"
                return direct(n).copy(id = key, addon = "Provider", title = "[RD+] 1080p", nativePlaybackToken = key,
                    filename = file, url = "https://media.invalid/file/$key/$file", bingeGroup = "$namespace|" + key.repeat(40))
            }
            for (tag in listOf(".MULTi", ".DUAL", ".English", ".French")) for (reverse in listOf(false, true)) {
                val prior = if (reverse) tag else ""
                val offered = if (reverse) "" else tag
                val from = row(1, "a", prior)
                val to = row(2, "b", offered)
                val voice = if (prior == ".French") "fr" else "en"
                for (manual in listOf(false, true)) for (only in listOf(false, true)) for (heard in listOf(voice, null)) {
                    val prefs = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf(voice))
                    val proof = WatchedRelease.capture(from, video.copy(url = from.url!!), 1080, heard, 2L)
                    val access = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent(heard, PlaybackAudioIntent.Role.MAIN))
                    fun choose(vararg rows: StreamSource, live: Boolean = true): List<StreamSource> {
                        val raw = listOf(StreamGroup(from.addon, rows.toList(), "https://addon.invalid"))
                        return proof?.freshEpisode(raw, StreamRanking.applyUserFilters(raw, prefs), detail, next,
                            prefs, false, releases, if (manual) ManualEpisodeTarget(next) { true } else null,
                            access.takeIf { live }) { false }.orEmpty().flatMap { it.streams }
                    }
                    val allowed = !only || offered != ".French"
                    if (choose(to) != listOfNotNull(to.takeIf { allowed })) errors += "$namespace $tag $reverse $only"
                    if (choose(to, live = false).isNotEmpty()) errors += "warm $namespace $tag"
                    val other = row(2, "c")
                    if (offered == ".English" && choose(other, to).firstOrNull() != to) errors += "heard"
                    if (offered == ".French" && choose(to, other).firstOrNull() != other) errors += "dub"
                    for (bad in listOf(row(2, "c", offered, "OTHER"), row(3, "c", offered),
                        row(2, "c", ".UnknownFormat"), to.copy(title = "[TB+] 1080p"),
                        to.copy(url = "https://media.invalid/file/b/mislabelled.mkv"),
                        to.copy(sourceInstallation = SourceInstallation()))) {
                        if (choose(bad).isNotEmpty()) errors += "conflict $namespace $tag $reverse"
                    }
                }
            }
        }
        assertTrue(errors.toString(), errors.isEmpty())
    }

    @Test fun onlyTheMountedSeriesFolderCanCorroborateOpaqueIdsAndUngroupedHomeMembers() {
        val owner = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val context = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, next.id, detail.type.id, 1, 2,
            detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), owner.revision)
        val access = EpisodePlaybackAccess(permitsCleartext = { true })
        for (base in listOf("http://93.184.216.34", "http://192.168.1.4:8080", "http://100.64.10.8:3000",
            "https://cdn.invalid")) for (family in listOf(null, "watched")) for (numeric in listOf(false, true)) {
            fun file(n: Int, folder: String = "series/ita/synthetic") = direct(n).let { row ->
                val leaf = if (numeric) "100$n.mkv" else row.filename
                row.copy(url = "$base/$folder/$leaf", bingeGroup = family)
            }
            val origin = file(1)
            val second = file(2)
            val proof = requireNotNull(WatchedRelease.capture(origin, video.copy(url = origin.url!!), 2160, "en", 2L))
            val address = requireNotNull(second.url)
            val result = Playable(address, "4K", playbackContext = context)
            fun choose(row: StreamSource, live: EpisodePlaybackAccess? = access): List<StreamSource> {
                val listed = listOf(group(row))
                return proof.freshEpisode(listed, listed, detail, next, prefs, false, releases, open = live) { false }
                    .flatMap { it.streams }
            }
            assertEquals(listOf(second), choose(second))
            assertTrue(proof.matchesResolvedEpisode(result, second, next, detail, owner, access))
            assertTrue(choose(second, null).isEmpty())
            for (bad in listOf(file(3), file(2, "series/ita/changed"), file(2, "series/eng/synthetic"),
                second.copy(url = second.url + "?episode=3"), second.copy(url = "$base/series/ita/synthetic/03.mkv"),
                second.copy(url = address.replace(base, "http://127.0.0.1")),
                second.copy(url = address.replace("://", "://name@")), second.copy(filename = origin.filename),
                second.copy(filename = null), second.copy(sourceInstallation = SourceInstallation())))
                assertTrue(choose(bad).isEmpty())
        }
    }

    @Test fun plainHttpNeedsAnAdmittedPublicFileOnTheSameOriginAndCanNeverBeWarmed() {
        val base = "http://cdn.example.org"
        val live = EpisodePlaybackAccess(permitsCleartext = { it == "cdn.example.org" })
        for (audio in listOf("", ".English")) for (only in listOf(true, false)) {
            val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
            fun member(n: Int) = direct(n, "2160p.WEB-DL$audio", host = base)
            val origin = member(1)
            val wanted = member(2)
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun offered(row: StreamSource, from: StreamSource = origin, access: EpisodePlaybackAccess? = live,
                            headers: Map<String, String> = emptyMap()): List<StreamSource> {
                    val proof = WatchedRelease.capture(from, video.copy(url = from.url!!, headers = headers), 2160, "en", 2L)
                        ?: return emptyList()
                    val shown = listOf(group(row))
                    return proof.freshEpisode(shown, shown, detail, next, reading, false, releases, pick, access) { false }
                        .flatMap { it.streams }
                }
                assertEquals(listOf(wanted), offered(wanted))
                assertTrue(offered(wanted, access = null).isEmpty())
                assertTrue(offered(wanted, access = EpisodePlaybackAccess()).isEmpty())
                assertTrue(offered(wanted, from = direct(1)).isEmpty())
                val header = mapOf("Authorization" to "SYNTHETIC")
                assertTrue(offered(wanted, headers = header).isEmpty())
                assertTrue(offered(wanted, from = origin.copy(requestHeaders = header)).isEmpty())
                for (bad in listOf(member(3), direct(2, team = "-Other", host = base),
                    direct(2, tags = "1080p.WEB-DL", host = base), direct(2, tags = "2160p.WEBRip", host = base),
                    wanted.copy(url = wanted.url + "?key=SYNTHETIC"), wanted.copy(url = "$base/resolve/" + wanted.filename),
                    wanted.copy(url = "http://test@cdn.example.org/m/" + wanted.filename),
                    wanted.copy(requestHeaders = header), wanted.copy(sourceInstallation = SourceInstallation()),
                    wanted.copy(bingeGroup = "different"), wanted.copy(url = "$base:8080/m/" + wanted.filename),
                    wanted.copy(url = "http://other.example.org/m/" + wanted.filename),
                    wanted.copy(url = "http://127.0.0.1/m/" + wanted.filename))) assertTrue(offered(bad).isEmpty())
                for (host in listOf("http://localhost", "http://127.0.0.1", "http://169.254.1.1", "http://0.0.0.0")) {
                    assertTrue(offered(direct(2, host = host), from = direct(1, host = host),
                        access = EpisodePlaybackAccess(permitsCleartext = { true })).isEmpty())
                }
            }
        }
    }

    @Test fun aHomeProxyNeedsTheExactPlayingOriginAndAnUnambiguousMember() {
        val hosts = listOf("http://192.168.178.40:3000", "http://10.0.0.9:3000", "http://nas.local:3000",
            "https://192.168.178.40:8443")
        fun member(n: Int, host: String) = direct(n).let {
            it.copy(url = "$host/api/v1/proxy/e.SYNTHETIC$n/" + it.filename)
        }
        for (host in hosts) for (pick in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
            val origin = member(1, host)
            val wanted = member(2, host)
            fun offer(row: StreamSource, from: StreamSource = origin) = fresh(row, source = from, picked = pick,
                reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en")))
            assertEquals(listOf(wanted), offer(wanted))
            assertTrue(offer(member(3, host)).isEmpty())
            assertTrue(offer(wanted.copy(url = wanted.url + "?file=3")).isEmpty())
            assertTrue(offer(wanted.copy(filename = wanted.filename!!.replace("Test.Series", "Other.Show"))).isEmpty())
            assertTrue(offer(wanted.copy(requestHeaders = mapOf("Authorization" to "SYNTHETIC"))).isEmpty())
            for (other in hosts + listOf(host.substringBeforeLast(':') + ":9000", "https://cdn.example.org",
                "http://127.0.0.1:3000", "http://localhost:3000")) {
                if (other != host) assertTrue(offer(member(2, other)).isEmpty())
            }
        }
    }

    @Test fun onlyTwoLiveAndCorroboratedCachedTorBoxMembersCanRepeatAnInnerFilename() {
        val provider = "https://provider.example.org"
        val context = PlaybackContext(PlaybackContext.Owner("viewer", true), detail.id, first.id, detail.type.id, 1, 1,
            detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), 8L)
        val live = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN))
        fun member(n: Int, key: String, audio: String = "", team: String = "-Group", codec: String = "HEVC"): StreamSource {
            val file = direct(n, "2160p.WEB-DL$audio", badge = "[TB+] Torrentio\n2160p", team = team)
            val name = requireNotNull(file.filename).replace("HEVC", codec)
            val hash = key.repeat(40)
            return file.copy(id = key, nativePlaybackToken = key, bingeGroup = "torrentio|$hash", filename = name, description = name,
                url = "$provider/resolve/torbox/SYNTHETIC/$hash/$name/3/$name")
        }
        val origin = member(1, "a")
        val second = member(2, "b")
        val mixed = member(2, "c", ".MULTi")
        val french = member(2, "d", ".French")
        fun StreamSource.route(before: String, after: String) = copy(url = requireNotNull(url).replaceFirst(before, after))
        for (tap in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
            val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
            fun select(vararg rows: StreamSource, from: StreamSource = origin,
                       open: EpisodePlaybackAccess? = if (only) EpisodePlaybackAccess() else live,
                       base: String = provider, heard: String? = "en"): List<StreamSource> {
                val playback = video.copy(url = from.url!!, playbackContext = context)
                val proof = WatchedRelease.capture(from, playback, 2160, heard, 2L) ?: return emptyList()
                val raw = listOf(StreamGroup("Torrentio", rows.toList(), base))
                return proof.freshEpisode(raw, StreamRanking.applyUserFilters(raw, reading), detail, next, reading,
                    false, releases, tap, open) { false }.flatMap { it.streams }
            }
            assertEquals(listOf(second), select(second, heard = null))
            assertEquals(listOf(mixed), select(mixed))
            assertEquals(listOfNotNull(french.takeUnless { only }), select(french))
            assertSame(second, select(french, second).firstOrNull())
            assertTrue(select(second, open = null).isEmpty())
            if (!only) assertTrue(select(second, open = EpisodePlaybackAccess()).isEmpty())
            for (pack in listOf(false, true)) {
                val group = if (pack) origin.bingeGroup else "torrentio|2160p|WEB-DL|Group"
                val before = origin.copy(bingeGroup = group)
                val after = second.copy(bingeGroup = group).let {
                    if (pack) it.route("b".repeat(40), "a".repeat(40)) else it
                }
                // On this named TorBox route the same numeric index can accompany
                // different members. Only the two identical names identify each one.
                assertEquals(listOf(after), select(after, from = before))
                assertTrue(select(after, from = before, open = null).isEmpty())
                assertTrue(select(after.route("/3/", "/null/"), from = before).isEmpty())
                assertTrue(select(after.route("SYNTHETIC", "OTHER"), from = before).isEmpty())
                assertTrue(select(after.route("b".repeat(40), "invalid").route("a".repeat(40), "invalid"),
                    from = before).isEmpty())
                for ((label, replacement) in listOf("Test.Series" to "Different.Show",
                    "Test.Series" to "Other%2EShow", "-Group" to "-Different", "S01E0" to "S01E9")) {
                    assertTrue(select(after.route(label, replacement), from = before).isEmpty())
                    assertTrue(select(after, from = before.route(label, replacement)).isEmpty())
                }
                for (legacy in listOf("null", "123")) {
                    val old = before.route(before.filename!!, legacy)
                    val row = after.route(after.filename!!, legacy)
                    if (pack) {
                        assertTrue(select(row, from = old).isEmpty())
                        val nextIndex = row.route("/3/", "/4/")
                        assertEquals(listOf(nextIndex), select(nextIndex, from = old))
                    } else assertEquals(listOf(row), select(row, from = old))
                }
            }
            assertTrue(select(second, base = "https://different.example.org").isEmpty())
            assertTrue(select(second, from = origin.route("S01E01", "S01E03")).isEmpty())
            assertTrue(select(second.route("SYNTHETIC", "null"), from = origin.route("SYNTHETIC", "null")).isEmpty())
            assertTrue(select(second, from = origin.copy(title = "Torrentio\n2160p")).isEmpty())
            assertTrue(select(second, from = direct(1, badge = "[TB+] Torrentio\n2160p")).isEmpty())
            for (bad in listOf(second.route("S01E02", "S01E03"), second.route("Test.Series", "Other.Show"),
                second.route("/3/", "/pick/"), second.route("SYNTHETIC", "DIFFERENT"),
                second.route("b".repeat(40), "e".repeat(40)), second.route(provider, "https://elsewhere.example.org"),
                second.route("/resolve/", "/proxy/"), second.route("/torbox/", "/realdebrid/"),
                second.copy(url = second.url + "?redirect=true"), second.copy(title = "[TB] Torrentio\n2160p"),
                second.copy(sourceInstallation = SourceInstallation()), member(2, "e", team = "-Other"),
                member(2, "e", team = ""), member(2, "e", codec = "AV1"), member(2, "e", ".Sample"), member(3, "e"))) {
                assertTrue(select(bad).isEmpty())
            }
        }
    }

    @Test fun aFileHashMayRotateOnlyUnderTheSameVerifiedProviderAndEdition() {
        val third = Episode("series:1:3", "Third", 1, 3)
        val series = detail.copy(videos = listOf(first, next, third))
        for ((addon, prefix, badge) in listOf(Triple("Torrentio", "torrentio|", "[RD+] 4K"),
            Triple("Comet", "comet|torbox|", "[TB+] 4K"), Triple("Comet", "comet|torbox|", "[RD+] 4K"))) {
            fun row(n: Int) = direct(n, badge = badge).copy(addon = addon, bingeGroup = prefix + ('a' + n).toString().repeat(40))
            val origin = row(1)
            val tomorrow = row(3)
            val wanted = row(2)
            fun select(
                candidate: StreamSource, source: StreamSource = origin, target: Episode = next,
                tap: ManualEpisodeTarget? = null, reading: SourcePrefsSnapshot = prefs,
                language: String? = null, heard: Boolean = false, failed: Boolean = false, shown: Boolean = true,
                earlier: List<StreamSource> = emptyList(),
            ): List<StreamSource> {
                val mount = video.copy(url = source.url!!)
                val proof = WatchedRelease.capture(source, mount, 2160, language, 2L, observedEnglish = heard)
                    ?: return emptyList()
                val raw = listOf(StreamGroup(addon, earlier + candidate, "https://addon.invalid"))
                val admitted = proof.freshEpisode(raw, if (shown) raw else emptyList(), series, target,
                    reading, heard, releases, tap, EpisodePlaybackAccess()) { failed }
                return StreamRanking.rankedCandidates(admitted, StreamRanking.signature(source), source.bingeGroup,
                    prefs = reading, automaticBinge = true)
            }
            assertTrue(WatchedRelease.supportsEpisodePick(origin))
            assertTrue(WatchedRelease.supportsEpisodePick(origin.copy(filename = "video.mkv")))
            for (only in listOf(true, false)) {
                val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
                for (tap in listOf(null, ManualEpisodeTarget(next) { true })) {
                    for (label in listOf("", " MULTi", " Audio: UND", " English")) {
                        val candidate = wanted.copy(title = badge + label)
                        assertEquals("$addon $label $only", listOf(candidate),
                            select(candidate, tap = tap, reading = reading))
                        assertEquals(listOf(candidate),
                            select(candidate, origin.copy(title = badge + label), tap = tap, reading = reading,
                                language = "en", heard = true))
                    }
                    assertTrue(select(wanted.copy(title = "$badge Audio: French"), tap = tap, reading = reading).isEmpty())
                    for (spoken in listOf("", ".English")) {
                        fun edition(key: String, tags: String, team: String = "-Group") =
                            direct(2, tags + spoken, badge = badge, team = team).copy(addon = addon,
                                id = key, nativePlaybackToken = key, bingeGroup = prefix + key.repeat(40))
                        val otherTeam = edition("c", "2160p.WEB-DL", "-Others")
                        val remux = edition("d", "2160p.BluRay.REMUX")
                        val exact = edition("e", "2160p.WEB-DL")
                        val from = direct(1, "2160p.WEB-DL$spoken", badge = badge).copy(
                            addon = addon, bingeGroup = origin.bingeGroup)
                        assertTrue(select(remux, from, tap = tap, reading = reading).isEmpty())
                        assertTrue(select(otherTeam, from, tap = tap, reading = reading).isEmpty())
                        assertEquals(listOf(exact), select(exact, from, tap = tap, reading = reading,
                            earlier = listOf(otherTeam, remux)))
                    }
                }
                assertEquals(listOf(tomorrow), select(tomorrow, target = third, reading = reading,
                    tap = ManualEpisodeTarget(third) { true }))
                assertTrue(select(tomorrow, target = third, reading = reading).isEmpty())
                assertTrue(select(wanted, tap = ManualEpisodeTarget(next) { false }, reading = reading).isEmpty())
            }
            for (bad in listOf(
                tomorrow, wanted.copy(filename = origin.filename), wanted.copy(sourceInstallation = SourceInstallation()),
                wanted.copy(nativePlaybackToken = origin.nativePlaybackToken), wanted.copy(url = origin.url),
                wanted.copy(url = "https://media.invalid/Test.Series.S01E03.2160p.WEB-DL.HEVC-Group.mkv"),
                wanted.copy(bingeGroup = "other|" + "d".repeat(40)), wanted.copy(bingeGroup = prefix + "d".repeat(39)),
                wanted.copy(bingeGroup = prefix + "rd|" + "d".repeat(40)), wanted.copy(title = "[AD+] 4K"),
                wanted.copy(filename = "Test.Series.S01E02.2160p.WEBRip.HEVC-Group.mkv"),
                wanted.copy(filename = "Test.Series.S01E02.2160p.HEVC-Group.mkv"),
                wanted.copy(filename = "Test.Series.S01E02.2160p.WEB-DL.HEVC.mkv"),
                wanted.copy(filename = "Test.Series.S01E02.2160p.WEB-DL.HEVC-Other.mkv"),
                wanted.copy(filename = "Other.Series.S01E02.2160p.WEB-DL.HEVC-Group.mkv"),
                wanted.copy(filename = "Test.Series.S01E02.1080p.WEB-DL.HEVC-Group.mkv"),
                wanted.copy(url = "http://media.invalid/use-me"), wanted.copy(requestHeaders = mapOf("X-Name" to "other")),
            )) assertTrue("$addon " + bad.id + " " + bad.filename, select(bad).isEmpty())
            assertTrue(select(wanted, reading = prefs.copy(maxResolution = 1080)).isEmpty())
            assertTrue(select(wanted, reading = prefs.copy(isKids = true)).isEmpty())
            assertTrue(select(wanted, shown = false).isEmpty())
            assertTrue(select(wanted, failed = true).isEmpty())
        }
    }

    @Test fun aConflictingPeerBadgeCanNeverClaimInstantDelivery() {
        val from = direct(1)
        val chosen = direct(2)
        fun pick(next: StreamSource, previous: StreamSource = from) =
            fresh(next, source = previous, current = false, language = null)
        for (bad in listOf(chosen.copy(title = "[P2P] 4K"), chosen.copy(title = "[RD+] [P2P] 4K"),
            chosen.copy(description = "[p2p]"), chosen.copy(quality = "2160p [P2P]"),
            chosen.copy(filename = "Test.Series.S01E02.Trailer.2160p.WEB-DL.HEVC-Group.mkv", videoSize = 45_000_000L),
            chosen.copy(url = chosen.url + "?link=" + "b".repeat(40) + "&index=1")))
            assertTrue(bad.title, pick(bad).isEmpty())
        assertTrue(pick(chosen, from.copy(title = "[RD+] [P2P] 4K")).isEmpty())
        assertEquals(listOf(chosen), pick(chosen))
    }

    @Test fun showNamesAndPlainEpisodeLabelsCanCorroborateTheNamedMember() {
        for (series in listOf("It's Always Sunny", "La Casa de Papel")) {
            val origin = direct(1, series = series.replace(' ', '.')).copy(description = series)
            val chosen = direct(2, series = series.replace(' ', '.')).copy(description = series)
            for (only in listOf(true, false)) {
                fun pick(b: StreamSource) = fresh(b, source = origin, current = false, language = null,
                    reading = prefs.copy(preferredAudioOnly = only))
                assertEquals(series, listOf(chosen), pick(chosen))
                assertTrue(pick(chosen.copy(description = "$series\nAudio: German")).isEmpty())
                val labelled = chosen.copy(description = "Episode: S01E02")
                assertEquals(listOf(labelled), pick(labelled))
                assertTrue(pick(chosen.copy(description = "Episode: S01E03")).isEmpty())
                assertTrue(pick(chosen.copy(description = "Other Series S01E02")).isEmpty())
            }
        }
    }

    private fun episodeUrl(name: String) = "https://media.invalid/content/" +
        java.net.URLEncoder.encode(name, "UTF-8").replace("+", "%20")

    @Test fun anOmittedHeightCanOnlyDeferToTheMeasuredFloorForTheSameNamedEdition() {
        fun member(n: Int, label: String, format: String = "WEB-DL", team: String = "-Group") =
            direct(n, "$format$label", badge = "[RD+]", team = team)
        for (audio in listOf("", ".English")) {
            val a = member(1, audio)
            val b = member(2, audio)
            assertNull(StreamRanking.knownResolution(a))
            assertNull(StreamRanking.knownResolution(b))
            val context = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, first.id, detail.type.id,
                first.season, first.episode, "Test Series", null, PlaybackContext.Provenance(null, null, false, null, null))
            val mounted = video.copy(url = a.url!!, playbackContext = context)
            assertNull(WatchedRelease.capture(a, mounted, 0, null, 2L))
            val proof = requireNotNull(WatchedRelease.capture(a, mounted, 2160, null, 2L))
            assertEquals(listOf(a), proof.eligible(listOf(group(a)), null, 2L, releases) { false }.flatMap { it.streams })
            assertTrue(proof.eligible(listOf(group(b)), null, 2L, releases) { false }.isEmpty())
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(true, false)) {
                val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
                fun check(row: StreamSource, origin: StreamSource = a, filters: SourcePrefsSnapshot = reading) =
                    fresh(row, source = origin, picked = pick, current = false, language = null, reading = filters)
                assertEquals(listOf(b), check(b))
                assertEquals(listOf(b), check(b, direct(1)))
                assertEquals(listOf(direct(2)), check(direct(2)))
                assertTrue(check(b, filters = reading.copy(hideUnknownResolution = true)).isEmpty())
                assertTrue(check(b.copy(bingeGroup = "torrentio|" + "b".repeat(40)),
                    a.copy(bingeGroup = "torrentio|" + "a".repeat(40))).isEmpty())
                for (bad in listOf(member(3, audio), member(2, audio, "WEBRip"), member(2, audio, "BluRay"),
                    member(2, audio, team = "-Other"), member(2, audio, team = ""), member(2, ".French"),
                    member(2, audio, "1080p.WEB-DL"), b.copy(title = "[RD+] 720p"), b.copy(quality = "720p"),
                    b.copy(description = "720p"), b.copy(url = direct(2, "1080p.WEB-DL").url),
                    b.copy(url = "https://media.invalid/720p/" + b.filename),
                    b.copy(bingeGroup = "other"), b.copy(sourceInstallation = SourceInstallation()))) {
                    assertTrue(bad.filename, check(bad).isEmpty())
                }
            }
        }
        fun rejected(w: Int, h: Int) = com.vortx.android.player.BingeQualityAdmission.rejects(
            w, h, 2160, automatic = true, isLive = false, isTrailer = false, measuredHeight = 2160)
        assertTrue(rejected(0, 0))
        assertTrue(rejected(1920, 1080))
        assertFalse(rejected(3840, 2160))
    }

    @Test fun bracketedHeightIntroducesATeamButTrackLabelsDoNot() {
        assertEquals("teamone", WatchedRelease.endingTeam("Show - 029 [1080p]-TeamOne.mkv"))
        assertEquals("ntb", WatchedRelease.endingTeam("Show - 029 [720P]-NTb.mp4"))
        for (tail in listOf("[1080p]", "[1080p][ABCD1234]", "[1080p] [ENG]", "[Subtitles]-TeamOne",
            "[AAC]-TeamOne", "[2020]-TeamOne")) {
            assertNull(tail, WatchedRelease.endingTeam("Show - 029 $tail.mkv"))
        }
        assertNull(WatchedRelease.endingTeam("Show - 029 [1080p]-TeamOne.srt"))
        assertEquals("subsplease", WatchedRelease.endingTeam("Show - 029 [1080p]-SubsPlease.mkv"))
        assertEquals("horriblesubs", WatchedRelease.endingTeam("Show - 029 [1080p]-HorribleSubs.mkv"))
        for (tag in listOf("Dolby", "Stereo", "PGS", "EnglishSubs", "HardSub", "SubEng", "ENG", "English", "Japanese", "MultiSubs", "Subtitles", "EngSub", "SDH",
            "DualAudio", "Audio", "AAC", "DDP", "TrueHD", "Commentary", "Dubbed", "AV1", "HDR10", "ABCD1234")) {
            assertNull(tag, WatchedRelease.endingTeam("Show - 029 [1080p]-$tag.mkv"))
        }
    }

    @Test fun onlyTheMountedNeighbourCanTeachAnotherCountForTheRequestedEpisode() {
        val viewer = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val live = EpisodePlaybackAccess(providerOwner = viewer, mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN))
        val show = "Naruto Shippuden"
        fun ep(s: Int, n: Int) = Episode("series:$s:$n", "Episode $n", s, n)
        val first = ep(7, 1)
        val second = ep(7, 2)
        fun context(ep: Episode) = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, ep.id,
            detail.type.id, ep.season, ep.episode, show, null, PlaybackContext.Provenance(null, null, false, null, null),
            viewer.revision)
        fun row(name: String) = watched.copy(id = name, nativePlaybackToken = name, filename = name,
            url = "https://media.invalid/play/${name.hashCode().toUInt()}", title = "[TB+] 1080p", description = null,
            bingeGroup = "a|1080p|web|en", videoSize = 711_482_194L)
        fun choose(source: StreamSource, vararg rows: StreamSource, from: Episode = first, to: Episode = second,
                   mode: String = "auto", open: EpisodePlaybackAccess? = live, prefix: List<Episode> = emptyList(),
                   reading: SourcePrefsSnapshot = prefs, visible: List<StreamSource> = rows.toList()): StreamSource? {
            val meta = detail.copy(name = show, videos = prefix + listOf(from, to))
            val mounted = video.copy(url = source.url!!, playbackContext = context(from), watchPartyVideoId = from.id)
            val proof = WatchedRelease.capture(source, mounted, 1080, "en", 2L, advancingTo = to.id) ?: return null
            val manual = if (mode == "panel") ManualEpisodeTarget(to) { true } else null
            val selected = proof.freshEpisode(listOf(group(*rows)), listOf(group(*visible.toTypedArray())), meta, to,
                reading, false, releases, manual, open, deliberate = mode == "next") { false }
                .flatMap { it.streams }.firstOrNull() ?: return null
            val result = Playable(selected.url!!, "x", playbackContext = context(to))
            return selected.takeIf { open != null && proof.matchesResolvedEpisode(result, it, to, meta, viewer, open) }
        }
        val formats = listOf("[Team] Naruto Shippuden - 143 (1080p AV1).mkv",
            "Naruto.Shippuden.143.1080p.WEB-DL.AV1-Team.mkv", "Naruto Shippuden 143 1080p AV1 Opus.mkv",
            "[Team]_Naruto_Shippuden_143_[1080p].mkv", "Naruto.Shippuden.E143.1080p.AV1-Team.mkv",
            "Naruto Shippuden Ep 143 1080p AV1.mkv", "Naruto Shippuden Episode 143 [1080p].mkv",
            "143 - Naruto Shippuden [1080p AV1].mkv", "143.mkv", "Naruto.Shippuden.S07E143.1080p.WEB.AV1-Team.mkv",
            "Naruto.Shippuden.S01E143.1080p.WEB.AV1-Team.mkv")
        for (format in formats) {
            val seen = row(format)
            val good = row(format.replace("143", "144"))
            val wrong = row(format.replace("143", "145"))
            for (mode in listOf("next", "panel", "auto")) {
                assertEquals("$mode $format", good, choose(seen, wrong, seen, good, mode = mode))
                assertNull(choose(seen, wrong, mode = mode))
            }
        }
        val seen = row(formats.first())
        val good = row(formats.first().replace("143", "144"))
        val bad = row(formats.first().replace("143", "145"))
        val differentSeason = row("Naruto.Shippuden.S08E20.1080p.WEB.AV1-Team.mkv")
        val after = row(differentSeason.filename!!.replace("E20", "E21"))
        assertEquals(after, choose(differentSeason, after, from = ep(6, 31), to = first))
        fun named(item: StreamSource) = item.copy(url = "https://media.invalid/play/${item.filename}")
        assertEquals(named(after), choose(named(differentSeason), named(after)))
        assertNull(choose(seen, good, to = ep(7, 3), mode = "panel"))
        assertNull(choose(seen, good, open = null))
        assertNull(choose(seen, good, visible = emptyList()))
        assertNull(choose(seen, good, open = EpisodePlaybackAccess(providerOwner = viewer.copy(revision = 9L))))
        assertNull(choose(seen, good.copy(title = "French"), reading = prefs.copy(
            audioLanguages = listOf("en"), preferredAudioOnly = true)))
        for (invalid in listOf(good.copy(description = "Naruto Shippuden 145 1080p"),
            good.copy(url = good.url + "?episode=145"), good.copy(sourceInstallation = SourceInstallation()),
            good.copy(videoSize = 10_000_000L), good.copy(title = "Not cached"), good.copy(url = bad.url,
                filename = "Naruto.Shippuden.S08E21.mkv"), good.copy(bingeGroup = "another"),
            good.copy(url = null, infoHash = "a".repeat(40), fileIdx = 0, isTorrent = true)))
            assertNull(choose(seen, invalid))
        for (suffix in listOf("Trailer", "Movie", "Extras", "Part.2", "S07E03", "Episode.145"))
            assertNull(choose(seen, row(good.filename!!.replace(".mkv", ".$suffix.mkv"))))
        for (n in listOf(2021, 720, 1080, 2160)) assertNull(choose(row("Naruto.Shippuden.$n.1080p.mkv"),
            row("Naruto.Shippuden.${n + 1}.1080p.mkv")))
        fun bracketed(n: Int, team: String) = row("Naruto Shippuden - $n [1080p]-$team.mkv")
        val watchedTeam = bracketed(143, "TeamOne")
        val otherTeam = bracketed(144, "TeamTwo")
        val sameTeam = bracketed(144, "TEAMONE")
        for (mode in listOf("next", "panel", "auto")) {
            assertEquals(sameTeam, choose(watchedTeam, otherTeam, sameTeam, mode = mode))
            assertEquals(otherTeam, choose(watchedTeam, bracketed(145, "TeamOne"), otherTeam, mode = mode))
        }
        for (tail in listOf("WEBRip.AV1.10bit.Opus.2.0", "BluRay.x265.10bit.AAC.2.0")) {
            fun file(label: String, team: String = "TeamOne") =
                row("Naruto.Shippuden.$label.1080p.$tail-$team.mkv")
            val origin = file("S01E143")
            val nextFile = file("S01E144")
            assertEquals(nextFile, choose(origin, file("S07E02"), file("S01E144", "Other"), nextFile))
            val rival = file("S01E144", "Other")
            assertEquals(rival, choose(origin, rival))
            assertEquals(rival, choose(origin, nextFile.copy(videoSize = 1_000_000L), rival))
        }

        val hash = "a".repeat(40)
        for (pack in listOf(true, false)) {
            fun member(n: Int): StreamSource {
                val name = "[SubsPlease] Naruto Shippuden - $n (1080p) [ABCD12" + (n % 90) + "].mkv"
                val base = if (pack) "https://torrentio.strem.fun/resolve/realdebrid/KEY/$hash/null/$n/"
                    else "https://$n-4.download.real-debrid.com/d/ABCDEFGH$n/"
                return row(name).copy(title = "[RD+] 1080p", videoHash = "10abcdef00000$n",
                    url = base + java.net.URLEncoder.encode(name, "UTF-8").replace("+", "%20"),
                    bingeGroup = if (pack) "torrentio|$hash" else "x|1080p|web")
            }
            val origin = member(143)
            val right = member(144)
            val wrong = member(145)
            for (mode in listOf("next", "panel", "auto")) {
                assertEquals("pack=$pack $mode", right, choose(origin, wrong, right, origin, mode = mode))
                assertNull(choose(origin, wrong, mode = mode))
            }
            val address = right.url!!
            assertNull(choose(origin, right.copy(videoHash = origin.videoHash)))
            assertNull(choose(origin, right.copy(url = wrong.url)))
            assertNull(choose(origin, right.copy(url = address + "?episode=145")))
            assertNull(choose(origin, right.copy(url = address.replace("https://", "https://viewer@"))))
            assertNull(choose(origin, right.copy(requestHeaders = mapOf("X-Header" to "fixture"))))
            assertNull(choose(origin, right.copy(title = "[TB+] 1080p")))
            if (pack) {
                assertNull(choose(origin, right.copy(url = address.replace("/144/", "/143/"))))
                assertNull(choose(origin, right.copy(url = address.replace(hash, "b".repeat(40)))))
                assertNull(choose(origin, right.copy(url = address.replace("/KEY/", "/OTHER/"))))
            } else {
                assertNull(choose(origin, right.copy(url = address.replace("ABCDEFGH144", "ABCDEFGH143"))))
                assertNull(choose(origin, right.copy(url = address.replace(".com/", ".com.invalid/"))))
                assertEquals(right.copy(url = address.replace("144-4", "143-4")),
                    choose(origin, right.copy(url = address.replace("144-4", "143-4"))))
            }
        }

        val plain = row("Naruto.Shippuden.S07E01.1080p.WEB.AV1-Team.mkv")
        val running = row(formats.last().replace("143", "144"))
        assertEquals(good, choose(plain, good))
        assertNull(choose(plain, good, bad))
        assertNull(choose(plain, running))
        val earlier = (1..6).flatMap { season -> (1..if (season == 6) 22 else 24).map { ep(season, it) } }
        assertEquals(running, choose(plain, running, prefix = earlier))
        assertNull(choose(plain, running, prefix = earlier.dropLast(1)))
        assertNull(choose(plain, running, prefix = earlier.drop(1)))

        // Keep the catalogue coordinate in the resolver path and use the
        // adjacent number on the actual file. Refuse a replay of the same index.
        fun fromResolver(absolute: Int, episode: Int, index: Int, account: String = "viewer"): StreamSource {
            val name = "Naruto.Shippuden.$absolute.1080p.WEB.AV1-Team.mkv"
            return row(name).copy(url = "https://comet.invalid/$account/playback/$hash/0/$index/7/$episode/$name",
                description = "📄 $name\n💾 678.5 MB")
        }
        val started = fromResolver(143, 1, 33)
        val right = fromResolver(144, 2, 17)
        val stale = fromResolver(144, 2, 33)
        for (mode in listOf("auto", "next", "panel")) {
            assertEquals(mode, right, choose(started, fromResolver(145, 2, 19), right, mode = mode))
            for (invalid in listOf(stale, fromResolver(144, 3, 17), fromResolver(144, 2, 17, "other"),
                right.copy(description = "📄 Naruto.Shippuden.S07E03.1080p.WEB.AV1-Team.mkv"),
                right.copy(sourceInstallation = SourceInstallation()), right.copy(videoSize = 7000L))) {
                assertNull("$mode ${invalid.url}", choose(started, invalid, mode = mode))
            }
        }
        fun torrentio(label: String, index: Int, suffix: String = "1080p.AV1.Opus"): StreamSource {
            val name = "Naruto.Shippuden.$label.$suffix.mkv"
            return row(name).copy(title = "[TB+] Torrentio\n1080p", description =
                "Naruto Shippuden Complete 1080p WEB-DL\n$name\n👤 89 💾 678.5 MB ⚙️ Index",
                url = "https://torrentio.strem.fun/resolve/torbox/viewer/$hash/null/$index/$name",
                bingeGroup = "torrentio|$hash")
        }
        val base = torrentio("143", 33)
        val chosen = torrentio("144", 17)
        val canonical = torrentio("S07E01", 8, "1080p.WEB-DL.H264-Team")
        val following = torrentio("S07E02", 9, "1080p.WEB-DL.H264-Team")
        for (mode in listOf("auto", "next", "panel")) {
            assertEquals(mode, following, choose(canonical, following, mode = mode))
            assertEquals(mode, chosen, choose(base, torrentio("144", 18, "1080p.WEB-DL.H264-Other"),
                base, torrentio("145", 19), chosen, mode = mode))
            assertNull(mode, choose(base, torrentio("144", 33), mode = mode))
        }
        // If the original group has disappeared, check the file itself
        // before falling back to a different copy of the catalogue episode.
        val disc = torrentio("S07E02", 14, "1080p.BluRay.x264-Other")
        val alternate = disc.copy(bingeGroup = "torrentio|1080p|bluray", url =
            "https://torrentio.strem.fun/resolve/torbox/viewer/${"b".repeat(40)}/null/14/${disc.filename}")
        val runningCopy = canonical.copy(bingeGroup = "torrentio|1080p|web|en")
        assertEquals(alternate, choose(runningCopy, alternate))
        assertNull(choose(runningCopy, alternate.copy(nativePlaybackToken = runningCopy.nativePlaybackToken)))
        assertNull(choose(runningCopy, alternate.copy(sourceInstallation = SourceInstallation())))
    }

    @Test fun aParenthesizedAnimeResolutionDoesNotChangeTheAbsoluteEpisode() {
        for (space in listOf(" ", "_")) for (end in listOf("(2160p)", "(2160p) [HEVC]")) {
            fun row(n: Int, tail: String = end, team: String = "Crew"): StreamSource {
                val name = "[$team] Example - 0$n $tail.mkv".replace(" ", space)
                return direct(n).copy(filename = name, url = episodeUrl(name))
            }
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun offer(b: StreamSource, meta: MetaDetail = detail) = fresh(b, source = row(1), meta = meta,
                    current = false, language = null, picked = pick)
                assertEquals(listOf(row(2)), offer(row(2)))
                for (bad in listOf(row(3), row(2, "(2160p]"), row(2, "(1080p)"), row(2, team = "Other"),
                    row(2, "(2160p) [03]"), row(2).copy(url = row(3).url))) assertTrue(offer(bad).isEmpty())
                val mixed = detail.copy(videos = detail.videos + Episode("series:2:1", "E", 2, 1))
                assertEquals(listOf(row(2)), offer(row(2), mixed))
                assertTrue(offer(row(3), mixed).isEmpty())
            }
        }
    }

    @Test fun animeNumbersRequireTheSameCrewAndSeriesAndMayNeverCrossSeasons() {
        fun anime(n: Int, delimiter: String, crew: String = "Crew", name: String = "Test Series"): StreamSource {
            val member = "[$crew] $name - 0$n [2160p][HEVC].mkv".replace(" ", delimiter)
            return direct(n).copy(filename = member, url = episodeUrl(member), description = "$member\n👤 120 💾 3 GB ⚙️ Tracker")
        }
        for (space in listOf(" ", "_")) {
            val a = anime(1, space)
            val b = anime(2, space)
            val wrong = anime(3, space)
            for (tap in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun match(vararg rows: StreamSource, meta: MetaDetail = detail) = fresh(*rows, source = a,
                    meta = meta, current = false, language = null, picked = tap,
                    reading = prefs.copy(preferredAudioOnly = true))
                assertEquals(listOf(b), match(wrong, b))
                for (bad in listOf(wrong, anime(2, space, crew = "Other"), anime(2, space, name = "Other Series"),
                    b.copy(url = wrong.url), b.copy(filename = a.filename), b.copy(filename = b.filename!!.replace("02", "02-03")),
                    b.copy(filename = b.filename.replace("[HEVC]", "[03]")), b.copy(title = "[RD+] 4K French")))
                    assertTrue(bad.filename, match(bad).isEmpty())
                val mixed = detail.copy(videos = detail.videos + Episode("series:2:1", "Next", 2, 1))
                assertEquals(listOf(b), match(b, meta = mixed))
                assertTrue(match(wrong, meta = mixed).isEmpty())
            }
        }
    }

    @Test fun requestDownloadMayChangeOnlyItsFileOnAnActualAdvance() {
        val link = "https://api.example.org/v1/api/torrents/requestdl?token=k&torrent_id=77&file_id="
        val origin = direct(1).copy(url = link + "1")
        val nextRow = direct(2).copy(url = link + "2")
        val mounted = video.copy(url = origin.url!!)
        val proof = WatchedRelease.capture(origin, mounted, 2160, null, 2L)!!
        for (tap in listOf(null, ManualEpisodeTarget(next) { true })) {
            fun match(row: StreamSource, active: Boolean = true): List<StreamSource> {
                val rows = listOf(group(row))
                return proof.freshEpisode(rows, rows, detail, next, prefs, false, releases, tap,
                    EpisodePlaybackAccess().takeIf { active }) { false }.flatMap { it.streams }
            }
            assertTrue(match(nextRow, active = false).isEmpty())
            assertEquals(listOf(nextRow), match(nextRow))
            for (bad in listOf(link + "1", link + "01", link + "2&file_id=3", link + "2&link=other",
                link.replace("token=k", "token=other") + "2", link.replace("id=77", "id=88") + "2",
                link.replace("api.example", "elsewhere.example") + "2", link.replace("requestdl", "resolve") + "2",
                link + "-1", link + "https%3A%2F%2Felsewhere.example%2Fx"))
                assertTrue(match(nextRow.copy(url = bad)).isEmpty())
            assertTrue(match(nextRow.copy(filename = origin.filename)).isEmpty())
            assertTrue(match(nextRow.copy(filename = direct(3).filename)).isEmpty())
        }
    }

    @Test fun existingDownloadMembersRequireTheSameWitnessedEndpointAndExplicitFilePair() {
        fun file(episode: Int, folder: String, transfer: String, index: String, flag: String = ""): StreamSource {
            val key = if (folder == "torrents") "torrent_id" else "usenet_id"
            return direct(episode).copy(url = "https://api.example.org/v1/api/$folder/requestdl?" +
                "token=k&$key=$transfer&file_id=$index$flag")
        }
        for (folder in listOf("torrents", "usenet")) for (flag in listOf("", "&redirect=true")) {
            for (separate in listOf(false, true)) {
                val a = file(1, folder, "71", if (separate) "0" else "1", flag)
                val b = file(2, folder, if (separate) "72" else "71", if (separate) "0" else "2", flag)
                val proof = WatchedRelease.capture(a, video.copy(url = a.url!!), 2160, null, 2L)!!
                val raw = listOf(group(b))
                assertTrue(proof.freshEpisode(raw, raw, detail, next, prefs, false, releases) { false }.isEmpty())
                for (tap in listOf(null, ManualEpisodeTarget(next) { true })) {
                    fun pick(row: StreamSource) = fresh(row, source = a, language = null, current = false, picked = tap)
                    assertEquals("$folder $separate $flag", listOf(b), pick(b))
                    for (bad in listOf(b.copy(url = a.url), b.copy(url = b.url!!.replace("token=k", "token=z")),
                        b.copy(url = b.url + "&action=add"), b.copy(url = b.url + "&redirect=elsewhere"),
                        file(2, folder, "72", "2", flag), file(2, folder, "00", "0", flag),
                        b.copy(url = b.url.replace("api.example", "elsewhere.example")), b.copy(filename = a.filename)))
                        assertTrue(pick(bad).isEmpty())
                }
            }
        }
    }

    @Test fun filenameEchoesAndSeedCountsAreNotReleaseOrLanguageEvidence() {
        fun describe(row: StreamSource, form: Int): StreamSource {
            val stats = "👤 120 💾 3 GB ⚙️ Tracker"
            return row.copy(description = when (form) {
                1 -> row.filename + "\n" + stats
                2 -> stats
                else -> row.filename + "\n💾 3 GB"
            })
        }
        for (form in 1..3) for (hash in listOf(false, true)) for (label in listOf("", ".English")) {
            fun member(n: Int): StreamSource {
                val row = direct(n, "2160p.WEB-DL$label")
                return describe(if (hash) row.copy(bingeGroup = "torrentio|" + n.toString().repeat(40)) else row, form)
            }
            val from = member(1)
            val row = member(2)
            for (only in listOf(false, true)) for (tap in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun pick(vararg rows: StreamSource) = fresh(*rows, source = from, current = false, language = null,
                    picked = tap, reading = prefs.copy(preferredAudioOnly = only))
                assertEquals("form=$form hash=$hash", listOf(row), pick(member(3), row))
                assertTrue(pick(row.copy(description = member(3).filename + "\n👤 120 💾 3 GB")).isEmpty())
                assertTrue(pick(row.copy(description = row.description + "\nAudio: French")).isEmpty())
            }
        }
    }

    @Test fun onlyTheKnownDownloadEndpointCanRetainARedirectFlag() {
        fun flagged(n: Int) = direct(n).let { it.copy(url = it.url + "?redirect=true") }
        val source = flagged(1)
        val row = flagged(2)
        val proof = WatchedRelease.capture(source, video.copy(url = source.url!!), 2160, null, 2L)!!
        val raw = listOf(group(row))
        assertTrue(proof.freshEpisode(raw, raw, detail, next, prefs, false, releases) { false }.isEmpty())
        assertTrue(fresh(row, source = source, language = null, current = false).isEmpty())
        for (value in listOf("https%3A%2F%2Felsewhere.example%2Fa", "true&redirect=false", "other", "true%26file_id%3D1"))
            assertTrue(fresh(row.copy(url = row.url!!.replace("true", value)), source = source, language = null, current = false).isEmpty())
    }

    @Test fun aNumberInAnEpisodeTitleCannotAuthorizeARangeOrAnotherEpisode() {
        val origin = direct(1)
        fun pick(words: String): Boolean {
            val name = "Test Series - S01E02 - $words.2160p.WEB-DL.HEVC-Group.mkv"
            val chosen = direct(2).copy(filename = name, url = episodeUrl(name), description = "$name\n💾 3 GB")
            return fresh(chosen, source = origin, language = null, current = false).singleOrNull() == chosen
        }
        for (valid in listOf("3 Days", "012 - The Storm", "Let.It.Go")) assertTrue(valid, pick(valid))
        for (bad in listOf("03", "3", "03v2", "E03", "03 End", "03 - E04", "3 Episodes",
            "3 Days S01E03", "012 - S01E03", "3 and 4", "3+4")) assertFalse(bad, pick(bad))
    }

    @Test fun aDecoratedFilenameEchoCannotOverrideAnotherMemberOrItsIdentity() {
        val from = direct(1)
        val to = direct(2)
        val missed = mutableSetOf<String>()
        for (prefix in listOf("📄 ", "📁 ", "🎞️ ", "➡️ ", "Name: ", "File: ", "Filename: ", "• File: ")) {
            for (hint in listOf(false, true)) for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun display(row: StreamSource) = row.copy(description = "$prefix“${row.filename}”\n👤 17 💾 3 GB",
                    filename = row.filename.takeIf { hint })
                val a = display(from)
                val b = display(to)
                if (fresh(b, source = a, language = null, current = false, picked = pick) != listOf(b))
                    missed.add("$prefix $hint")
                for (bad in listOf("${b.description}\nFile: ${from.filename}", "Name: ${direct(3).filename}",
                    "Other.Series.S01E02.2160p.WEB-DL.HEVC-Group.mkv", "${b.description}\nFile: ${direct(2, team = "-Other").filename}"))
                    assertTrue(bad, fresh(b.copy(description = bad), source = from, picked = pick).isEmpty())
            }
        }
        val alias = to.copy(title = "[RD+] 4K WEB", nativePlaybackToken = "alias", description = "📄 " + to.filename)
        assertEquals(listOf(to), fresh(to, alias, source = from))
        val hashed = to.copy(videoHash = "a".repeat(16), videoSize = 1_234_567L)
        assertTrue(fresh(hashed, alias.copy(videoHash = hashed.videoHash, videoSize = 1_234_568L), source = from).isEmpty())
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun presentationFieldsCanRepeatButNeverChangeAnEpisodeOrItsSeasonFolder() {
        val missed = mutableSetOf<String>()
        val folder = "Test.Series.S01.2160p.WEB-DL"
        for (tag in listOf("", ".English")) {
            val from = direct(1, "2160p.WEB-DL$tag")
            val to = direct(2, "2160p.WEB-DL$tag")
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
                fun offer(row: StreamSource, origin: StreamSource = from) =
                    fresh(row, source = origin, picked = pick, language = "en".takeIf { tag.isNotEmpty() },
                        reading = prefs.copy(preferredAudioOnly = only), current = false)
                for (label in listOf("Folder: Test Series S01E0#", "Title: Test Series S01E0#", "File S01E0# 3 GB",
                    "$folder / FILE", "WEB-DL - 02 (GB)", "Test.Series.S01.1080p.WEB-DL / FILE",
                    "Test.Series.S01.2160p.WEBRip / FILE")) {
                    fun echo(row: StreamSource, n: Int) = row.copy(
                        description = label.replace("#", n.toString()).replace("FILE", row.filename!!) + "\n3 GB")
                    val one = echo(from, 1)
                    val two = echo(to, 2)
                    if (offer(two, one) != listOf(two) || offer(two) != listOf(two) || offer(to, one) != listOf(to))
                        missed.add(label)
                }
                for (bad in listOf("Folder: Test Series S01E03", "Title: Other S01E02", "File S01E03 3 GB",
                    "File Another S01E02 3 GB", "Folder: Test Series S01E02 Audio: French", "$folder / ${from.filename}",
                    "Other.S01.2160p.WEB-DL / ${to.filename}", "Test.Series.S02.2160p.WEB-DL / ${to.filename}",
                    "$folder / ${to.filename}\nFile: ${from.filename}", "$folder / ${direct(2, team = "-Other").filename}"))
                    assertTrue(bad, offer(to.copy(description = bad)).isEmpty())
            }
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun matchingShowVariantsStillRequireAnUncontradictedSeriesAndEpisode() {
        val missed = mutableSetOf<String>()
        val from = direct(1)
        val to = direct(2)
        fun offer(origin: StreamSource, row: StreamSource, label: String) {
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
                if (fresh(row, source = origin, picked = pick, language = null, current = false) != listOf(row))
                    missed.add(label)
            }
        }
        for (text in listOf("Test Series (2019) S01E02", "[Crew] Test Series S01E02", "Episode: S01E02",
            "Test.Series.S01E01-E10", "S01E02 - 3.1 GB", "S01E02 [E5B2C3D4]")) {
            offer(from, to.copy(description = text), text)
            offer(from, to.copy(title = to.title + "\n" + text), "title $text")
        }
        for ((left, right) in listOf("Test.Series" to "Test.Series.2019",
            "Law.&.Order" to "Law.and.Order", "S.W.A.T.2017" to "S.W.A.T")) {
            offer(direct(1, series = left), direct(2, series = right), left)
            offer(direct(1, series = right), direct(2, series = left), right)
        }
        for (bad in listOf("Other Series (2019) S01E02", "Test Series S01E03", "Test.Series.S01E03-E10",
            "Test.Series.S01E01-E10\nTest.Series.S01E03", "S01E02 - 3", "[Other] Another S01E02"))
            assertTrue(bad, fresh(to.copy(description = bad), source = from).isEmpty())
        for ((left, right) in listOf("Test.Series.2019" to "Test.Series.2020", "The.Office.US" to "The.Office.UK",
            "The.Office" to "The.Office.US", "The.Office.US" to "The.Office",
            "First.Name" to "Second.Name"))
            assertTrue(fresh(direct(2, series = right), source = direct(1, series = left)).isEmpty())
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun collectionHeadingsNeedTheRightFileAndSpecialsNeedAnExactCatalogueTitle() {
        val viewer = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val live = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN),
            cloud = { it.isTorrent }, held = { it.isTorrent })
        val failed = mutableSetOf<String>()
        for (news in listOf(false, true)) for (anime in listOf(false, true)) {
            val show = if (anime) "Dr. Stone" else "The Office (US)"
            val season = if (anime) 4 else 3
            fun episode(n: Int, title: String) = Episode("series:$season:$n", title, season, n)
            val start = episode(5, "Start")
            val end = episode(6, "Finish")
            fun name(n: Int, label: String = "") = if (anime)
                "[Erai-raws] Dr. Stone S4 - 0$n$label [1080p CR WEB-DL AVC AAC][MultiSub][AB12CD34].mkv"
                else "The.Office.US.S03E0$n$label.1080p.BluRay.DDP5.1.x265-TEAM.mkv"
            fun row(file: String, heading: String, n: Int) = watched.copy(id = "row-$n", title = "1080p",
                description = if (heading.isEmpty()) file else "$heading\n$file", filename = file,
                nativePlaybackToken = "id-$n", bingeGroup = if (news) null else "agg|1080p|English",
                url = if (news) null else episodeUrl(file),
                nzbUrl = if (news) "https://news.invalid/article/$n.nzb" else null)
            fun test(heading: String, good: Boolean, file: String = name(6), title: String = end.title) {
                val target = end.copy(title = title)
                val meta = detail.copy(name = show, videos = listOf(start, target), releaseInfo = if (anime) null else "2005-2013")
                val context = PlaybackContext(PlaybackContext.Owner("p", true), meta.id, start.id, meta.type.id,
                    season, start.episode, show, null, PlaybackContext.Provenance(null, null, false, null, null), viewer.revision)
                val source = row(name(5), if (good) heading.replace("S4 - 06 ", "S4 - 05 ") else "", 5)
                val mounted = video.copy(url = source.url ?: "https://cdn.invalid/first",
                    playbackContext = context, watchPartyVideoId = start.id)
                val proof = WatchedRelease.capture(source, mounted, 1080, "en", 2L)
                val nextRow = row(file, heading, 6)
                val raw = listOf(group(nextRow))
                val tag = "news=$news $heading $file $title"
                if (WatchedRelease.permitsPickedMember(nextRow, meta, target, source, start.id) != good)
                    failed += "panel $tag"
                for (pick in listOf(null, ManualEpisodeTarget(target) { true })) {
                    val offered = proof?.freshEpisode(raw, raw, meta, target, prefs, false, releases, pick, live) { false }
                        ?.flatMap { it.streams }?.singleOrNull()
                    if ((offered === nextRow) != good) failed += "next ${pick != null} $tag"
                }
            }
            test("", true)
            test("", false, name(7))
            test("", false, name(6, ".Sample"))
            val valid = if (anime) listOf("[Erai-raws] Dr. Stone S4 - 01 ~ 12 [1080p][Multiple Subtitle]",
                "Dr. Stone S4 - 01-12", "[EMBER] Dr. Stone S4 [1080p] [HEVC WEBRip] (Batch)",
                "[Erai-raws] Dr. Stone 4th Season - 01 ~ 12 [1080p CR WEB-DL AVC AAC][MultiSub]")
                else listOf("The Office US Season 1, 2 & 4", "The Office US S04-S09 (with Featurettes) 1080p",
                    "The Office US S01-S09 1080p BluRay x265", "The Office US S01-S09 + Extras 1080p",
                    "The Office US - The Complete Series - Season 1, 2, 3, 4, 5, 6, 7, 8 & 9",
                    "The Office US S01-S09 (with Featurettes) 1080p", "The Office US (2005-2013) S01-S09 1080p")
            for (heading in valid) {
                test(heading, true)
                test(heading, false, name(7))
                test("$heading\nOther S03E07", false)
            }
            val bad = if (anime) listOf("Other Show S4 - 01-12", "Dr. Stone S4 - 07-12", "Dr. Stone S4 - 01-05",
                "Dr. Stone S3 - 01-12", "Dr. Stone S4 - 12-01", "Dr. Stone S4 - 01-12 Extras",
                "Dr. Stone S4 - 01-12 Bloopers", "Dr. Stone S4 - 01-12 Deleted Scenes")
                else listOf("The Office UK Season 1, 2 & 4", "The Office UK Season 1, 2 & 3",
                    "Other Season 1, 2 & 3", "The Office US S04-S09 (with Featurettes) 720p")
            for (heading in bad) test(heading, false)
            if (!anime) {
                for (tail in listOf("Extras", "Bloopers", "Deleted Scenes"))
                    test("The Office US S01-S09 $tail", false)
                test("The Office US S01-S09 (with Featurettes) 720p", false)
                test("The Office US (2013-2005) S01-S09 1080p", false)
                test("The Office US (1992-1998) S01-S09 1080p", false)
                test("Other Show S01-S09 1080p", false)
            }
            for (label in listOf("Talk", "Movie", "Stage Event", "OAD", "Radio", "Creditless Opening", "Special", "Menu"))
                test("", false, name(6, if (anime) " ($label)" else "." + label.replace(' ', '.')))
            test("", false, name(6, ".5"))
            test("", false, name(6, if (anime) " Talk" else ".Event"))
            test("", false, name(6, if (anime) " OAV" else ".Radio.Drama"))
            test("", false, name(6).replace(".mkv", "[Stage Event].mkv"))
            test("", true, name(6, if (anime) " Talk" else ".Talk"), "Talk")
            if (anime) {
                test("", false, name(6).replace(" - 06 ", " - Talk 06 "))
                test("Dr. Stone S4 - 07 [1080p] (Batch)", false)
                test("Dr. Stone S4 - 07 [1080p]", false)
                test("Dr. Stone S4 - 06 [1080p]", true)
            } else {
                test("", true, name(6, ".5.Days"), "5 Days")
                test("", true, name(6, ".The.Special"), "The Special")
                test("", true, name(6, ".Special"), "Special")
                test("", true, name(6, ".Special"), "Episode 6")
                test("", false, name(6, ".Special.1"), "Episode 6")
                test("", true, name(6, ".9"), "9")
                test("The Office US S01-S09 + Movie + Extras 1080p", true)
                test("💾 1.4 GB 📦 12 GB (S03 + Extras)", true)
                test("The Office US Complete Series S01-S09 1080p", true,
                    name(6).replace(".US.", ".US.2005."))
                test("", true, name(6, ".We.Need.To.Talk"), "We Need To Talk")
            }
        }
        assertTrue(failed.joinToString("\n"), failed.isEmpty())
    }

    @Test fun extensionlessFansubRowsStillVetoTheWrongEpisodeWithoutChangingTheSentFilename() {
        for (season in listOf(1, 4)) {
            val base = "[SubsPlease] Dr. Stone" + if (season == 4) " S4" else ""
            val start = Episode("series:$season:5", "Start", season, 5)
            val target = Episode("series:$season:6", "Finish", season, 6)
            val meta = detail.copy(name = "Dr. Stone", videos = listOf(start, target))
            fun file(n: Int) = "$base - 0$n (1080p) [AB12CD34]"
            fun candidate(name: String) = watched.copy(filename = name, title = "1080p", description = name,
                url = episodeUrl(name), nativePlaybackToken = "new", bingeGroup = null)
            fun admits(name: String) = WatchedRelease.permitsPickedMember(candidate(name), meta, target,
                candidate(file(5)), start.id)
            assertTrue(file(6), admits(file(6)))
            assertFalse(file(7), admits(file(7)))
            assertFalse(admits(file(6).replace("Dr. Stone", "Another")))
            assertFalse(admits(file(6).replace(base, "[SubsPlease] Dr. Stone S3")))
            assertFalse(admits(file(6).replace("06 ", "06 (Talk) ")))
        }
    }

    @Test fun seasonRangesDescribeOnlyASeparatelyNamedEpisodeWithinThePack() {
        val missed = mutableSetOf<String>()
        val headings = listOf("Test Series S01 E01-E10 2160p", "Test.Series.S01.E01-E10.2160p.WEB-DL",
            "Test Series S01 E01 - E10", "Test Series S01EP01-EP10 2160p", "Test Series S01E01-E10 2160p",
            "Test Series S01E01-10 2160p", "Test Series S01E01-S01E10 2160p")
        val stats = "👤 89 💾 2.71 GB ⚙️ 1337x"
        for (pick in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
            val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
            fun row(n: Int, pack: String, lines: String? = null) = direct(n, "2160p.WEB-DL.English").let {
                it.copy(description = if (lines == null) pack else "$pack\n${it.filename}\n$lines")
            }
            fun offer(a: StreamSource, b: StreamSource) = fresh(b, source = a, picked = pick, reading = reading)
            for (pack in headings) {
                for (lines in listOf(null, stats)) {
                    val origin = row(1, pack, lines)
                    val chosen = row(2, pack, lines)
                    if (offer(origin, chosen) != listOf(chosen)) missed.add(pack)
                    assertTrue(offer(origin, row(3, pack, lines)).isEmpty())
                    assertTrue(offer(origin, chosen.copy(filename = "Test.Series.S01E01-E10.2160p.WEB-DL.mkv")).isEmpty())
                }
            }
            val first = headings.first()
            for (label in listOf("🎥 WEB-DL 🎞️ HEVC 📺 HDR10\n📦 2.7 GB ⏱️ 52m\n🌐 English", "3 GB · WEB-DL · HEVC",
                "Size: 2.7 GB", "🇬🇧 / 🇫🇷", "⚡ Ready 📦 2.7 GB 🔎 Site", "Indexed today")) {
                val chosen = row(2, "🎬 Test Series\n$first", label)
                if (offer(row(1, first, label), chosen) != listOf(chosen)) missed.add(label)
                for (conflict in listOf("Test Series S01E05", "Another S01E02", "Audio: French only", "1080p"))
                    assertTrue(offer(direct(1), chosen.copy(description = "${chosen.description}\n$conflict")).isEmpty())
            }
            for (summary in listOf("S01E01-S01E10 2160p", "S01 E01-E10 2160p.WEBRip", "S01E01-10 BluRay 2160p")) {
                val named = row(2, "Test Series $summary", stats)
                assertEquals(summary, listOf(named), offer(direct(1), named))
                assertTrue(summary, offer(direct(1), named.copy(filename = null)).isEmpty())
            }
            for (bad in listOf("S01E01-S01E10 1080p", "S01E01-E10 2160p Extras", "S01E01-E10 2160p OVA",
                "S01 E05-E10", "S02 E01-E10", "S01E01-S02E10", "S01E05-01", "S01E01-E05-E10",
                "S01E02 - 3"))
                assertTrue(bad, offer(direct(1), row(2, "Test Series $bad", stats)).isEmpty())
            for (suffix in listOf("/03", " / 03", "\\03", " / S01E03", " / 03\n$stats")) {
                val heading = "Test Series S01 E01-E10$suffix"
                assertTrue(suffix, offer(direct(1), row(2, heading)).isEmpty())
                assertTrue(suffix, offer(row(1, heading), direct(2)).isEmpty())
            }
            assertTrue(offer(direct(1), row(2, first).copy(filename = null)).isEmpty())
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun aTechnicalPackHeadingMayDescribeButNeverReplaceACorrectMember() {
        val origin = direct(1)
        val chosen = direct(2)
        fun caption(span: String, tags: String = "2160p.WEB-DL.HEVC-Group") =
            chosen.copy(description = "Test.Series.$span.$tags\n" + chosen.filename)
        fun pick(row: StreamSource) = fresh(row, source = origin, current = false, language = null)
        val valid = caption("S01E01-E10")
        assertEquals(listOf(valid), pick(valid))
        for (bad in listOf(caption("S01E03-E10"), caption("S02E01-E10"), caption("S01E01-E10", "1080p.WEB-DL.HEVC-Group"),
            caption("S01E01-E10", "2160p.WEB-DL.HEVC-Other"), valid.copy(filename = origin.filename),
            valid.copy(description = valid.description!!.lineSequence().first(), filename = null))) assertTrue(pick(bad).isEmpty())
    }

    @Test fun anEpisodeCacheWaitCannotStartOrCancelWorkOrSurviveTheViewer() = runBlocking {
        suspend fun await(check: kotlinx.coroutines.Job?, timeout: Long = 1_000L, current: () -> Boolean = { true }) =
            com.vortx.android.ui.viewmodel.awaitEpisodeCache(check, timeout, current)
        assertFalse(await(null))
        val pending = kotlinx.coroutines.CompletableDeferred<Unit>()
        assertFalse(await(pending, timeout = 0L))
        assertFalse(await(pending, timeout = 2L))
        assertTrue(pending.isActive)
        var live = true
        val watcher = async(start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED) { await(pending) { live } }
        live = false
        pending.complete(Unit)
        assertFalse(watcher.await())
        val dormant = async(start = kotlinx.coroutines.CoroutineStart.LAZY) { fail("must not start a cache check") }
        assertFalse(await(dormant))
        dormant.cancel()
        val check = kotlinx.coroutines.CompletableDeferred<Unit>()
        val active = async(start = kotlinx.coroutines.CoroutineStart.UNDISPATCHED) { await(check) }
        check.complete(Unit)
        assertTrue(active.await())
    }

    @Test fun indexedPeerAndHeldEpisodeFilesNeverBorrowAnAccountOrCreateATransfer() {
        val owner = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val account = com.vortx.android.debrid.DebridOwnerToken(
            com.vortx.android.debrid.DebridOwnerScope.SignedOutLocal, 1L)
        fun context(ep: Episode) = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, ep.id, detail.type.id,
            1, ep.episode, "Series", null, PlaybackContext.Provenance(null, null, false, null, null), owner.revision)
        val hashA = "ab".repeat(20)
        val hashB = "cd".repeat(20)
        val server = "http://127.0.0.1:11470"
        fun grant(row: StreamSource, ep: Episode, transfer: Int, file: Int = row.fileIdx!!, revision: Long = 2L,
                  generation: Long = 1L) = com.vortx.android.debrid.ProviderRenewal(
            account.copy(generation = generation), revision, "p", false, row.infoHash!!,
            com.vortx.android.debrid.DebridResolver.Episode(1, ep.episode), row.fileIdx, null, transfer,
            com.vortx.android.debrid.DebridResolver.DebridFile(file, row.filename!!, row.filename, 2_000_000_000L))
        for (suffix in listOf("", ".English")) for (only in listOf(false, true)) {
            fun member(ep: Int, hash: String, file: Int = 0, grade: String = "2160p.WEB-DL", team: String = "-Group") =
                direct(ep, grade + suffix, badge = "4K", team = team).copy(url = null, isTorrent = true, fileIdx = file,
                    infoHash = hash, bingeGroup = "torrentio|$hash").withDeclaredIndex(file)
            val origin = member(1, hashA)
            val second = member(2, hashB)
            val pack = member(2, hashA, 1)
            val mounted = video.copy(isTorrent = true, viaStreamingServer = true, url = "$server/$hashA/0",
                playbackContext = context(first))
            val prior = grant(origin, first, 7)
            val held = video.copy(url = "https://cdn.invalid/content/a", providerRenewal = prior,
                playbackContext = context(first), providerAdmission = { true })
            val fromPeer = WatchedRelease.capture(origin, mounted, 2160, null, 2L)!!
            fun display(row: StreamSource, confirmed: Boolean = true): StreamSource {
                val raw = listOf(group(row))
                val marker = "⚡ Cached"
                val suffix = "#cached"
                val shown = if (!confirmed) raw else listOf(group(row.copy(
                    id = row.id + suffix, description = row.description?.let { "$it · $marker" } ?: marker)))
                val tagged = com.vortx.android.sources.markAccountConfirmedCache(shown,
                    if (confirmed) setOf(hashA, hashB) else emptySet(), 2L)
                com.vortx.android.sources.retainIndexedTorrentEvidence(raw, tagged, marker, suffix)
                return tagged.single().streams.single()
            }
            val saved = display(origin)
            assertTrue(WatchedRelease.supportsEpisodePick(saved, held = true))
            assertEquals(0, saved.indexedTorrentEvidence)
            assertEquals(0, display(saved, confirmed = false).indexedTorrentEvidence)
            for (hint in listOf(null, "0", 0.0, 1)) {
                val unsafe = display(origin.copy().withDeclaredIndex(hint))
                assertNull(unsafe.indexedTorrentEvidence)
                assertTrue(WatchedRelease.capture(unsafe, held, 2160, null, 2L)?.stablePeerGroup != true)
            }
            val fromHeld = WatchedRelease.capture(saved, held, 2160, null, 2L)!!
            val reading = prefs.copy(preferredAudioOnly = only)
            for (tap in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun allow(vararg hashes: String) = EpisodePlaybackAccess(peerPlay = { true },
                    held = { it.infoHash in hashes }, owns = { it.owner == account && it.revision == 2L && it.profile == "p" })
                fun pick(proof: WatchedRelease, row: StreamSource, access: EpisodePlaybackAccess?): List<StreamSource> {
                    val visible = if (access?.held?.invoke(row) == true) display(row) else row
                    val published = listOf(group(visible))
                    return proof.freshEpisode(published, published, detail, next, reading, false, releases, tap,
                        access) { false }.flatMap { it.streams }.map { actual ->
                        assertSame(visible, actual)
                        row
                    }
                }
                val active = allow(hashA, hashB)
                val raw = allow()
                for (row in listOf(second, pack)) {
                    val transfer = if (row === pack) 7 else 8
                    assertEquals(listOf(row), pick(fromHeld, row, active))
                    assertEquals(listOf(row), pick(fromPeer, row, raw))
                    assertEquals(listOf(row), pick(fromPeer, row, active))
                    assertTrue(pick(fromHeld, row, raw).isEmpty())
                    assertTrue(pick(fromPeer, row, EpisodePlaybackAccess()).isEmpty())
                    assertTrue(pick(fromHeld, row, null).isEmpty())
                    assertTrue(pick(fromPeer, row, null).isEmpty())
                    val result = held.copy(url = "https://cdn.invalid/content/b", providerRenewal = grant(row, next, transfer),
                        playbackContext = context(next), watchPartyVideoId = next.id)
                    val fallback = mounted.copy(url = "$server/${row.infoHash}/${row.fileIdx}",
                        playbackContext = context(next), watchPartyVideoId = next.id)
                    assertTrue(fromPeer.matchesResolvedEpisode(fallback, row, next, detail, owner, raw))
                    assertTrue(fromPeer.matchesResolvedEpisode(result, row, next, detail, owner, active))
                    assertTrue(fromHeld.matchesResolvedEpisode(result, row, next, detail, owner, active))
                    assertFalse(fromHeld.matchesResolvedEpisode(fallback, row, next, detail, owner, raw))
                    assertFalse(fromHeld.matchesResolvedEpisode(result, row, next, detail, owner, raw))
                    for (bad in listOf(grant(row, next, transfer, revision = 3L), grant(row, next, transfer, generation = 2L),
                        grant(row, next, if (row === pack) 8 else 7), grant(row, first, transfer))) {
                        assertFalse(fromHeld.matchesResolvedEpisode(result.copy(providerRenewal = bad), row, next, detail, owner, active))
                    }
                    if (row === pack) assertFalse(fromHeld.matchesResolvedEpisode(
                        result.copy(providerRenewal = grant(row, next, transfer, file = 0)), row, next, detail, owner, active))
                }
                assertTrue(pick(fromHeld, second, allow(hashA)).isEmpty())
                assertTrue(pick(fromHeld, second, EpisodePlaybackAccess(held = { true })).isEmpty())
                for (wrong in listOf(member(2, hashB, team = "-Others"), member(3, hashB),
                    member(2, hashB, grade = "1080p.WEB-DL"), member(2, hashB, grade = "2160p.BluRay.REMUX"),
                    second.copy(bingeGroup = "torrentio|" + "f".repeat(40)), second.copy(fileIdx = null),
                    second.copy(fileIdx = 4), second.copy(sourceInstallation = SourceInstallation()))) {
                    assertTrue(pick(fromHeld, wrong, active).isEmpty())
                    assertTrue(pick(fromPeer, wrong, raw).isEmpty())
                }
            }
        }
    }

    @Test fun anUnprefixedOrdinalNeedsTheSameSeriesAndAKnownFirstSeasonNumber() {
        fun row(n: Int, series: String = "Test Series", height: Int = 2160): StreamSource {
            val file = "$series - 0$n (${height}p).mkv"
            return direct(n).copy(filename = file, url = episodeUrl(file))
        }
        val a = row(1)
        val b = row(2)
        for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
            fun choose(source: StreamSource, candidate: StreamSource, meta: MetaDetail = detail) =
                fresh(candidate, source = source, picked = pick, meta = meta, language = null, current = false)
            assertEquals(listOf(b), choose(a, b))
            for (wrong in listOf(row(3), row(2, "Other Series"), row(2, height = 1080), direct(2),
                b.copy(url = row(3).url), b.copy(sourceInstallation = SourceInstallation()),
                b.copy(filename = "Test Series - 02-03 (2160p).mkv"))) assertTrue(choose(a, wrong).isEmpty())
            assertTrue(choose(row(1, "Other Series"), row(2, "Other Series")).isEmpty())
            val mixed = detail.copy(videos = detail.videos + Episode("series:2:1", "Next", 2, 1))
            assertEquals(listOf(b), choose(a, b, mixed))
            assertTrue(choose(a, row(3), mixed).isEmpty())
        }
    }

    @Test fun onlyTheSameSimpleClientHeadersCanFollowTheFileAtActualAdvance() {
        val headers = mapOf("User-Agent" to "Player", "Accept" to "*/*")
        val a = direct(1).copy(requestHeaders = headers)
        val b = direct(2).copy(requestHeaders = headers)
        for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
            fun choose(source: StreamSource, candidate: StreamSource) =
                fresh(candidate, source = source, picked = pick, language = null, current = false)
            assertEquals(listOf(b), choose(a, b))
            assertTrue(choose(direct(1), b).isEmpty())
            assertTrue(choose(a, direct(2)).isEmpty())
            assertTrue(choose(a, b.copy(url = b.url!!.replace("media.", "other."))).isEmpty())
            assertTrue(choose(a, b.copy(url = b.url.replace("media.invalid", "media.invalid:8443"))).isEmpty())
            assertTrue(choose(a, b.copy(requestHeaders = headers + ("User-Agent" to "Another"))).isEmpty())
            for (bad in listOf(headers + ("Cookie" to "a=b"), mapOf("Cookie" to "a=b"),
                headers + ("Authorization" to "Bearer test"), headers + ("user-agent" to "Player"),
                headers + ("User-Agent" to "Player\r\nOther"), mapOf("Referer" to "http://media.invalid/"),
                mapOf("Referer" to "https://media.invalid/watch?id=1"))) {
                assertTrue(choose(a.copy(requestHeaders = bad), b.copy(requestHeaders = bad)).isEmpty())
            }
            fun route(n: Int, inner: Int) = direct(n).let {
                it.copy(url = "https://proxy.invalid/proxy/stream/" + it.filename +
                    "?d=https%3A%2F%2Fmedia.invalid%2F" + direct(inner).filename + "&api_password=test")
            }
            assertTrue(choose(route(1, 1), route(2, 2)).isEmpty())
            assertTrue(choose(route(1, 1), route(2, 3)).isEmpty())
        }
        assertNull(WatchedRelease.capture(a, video.copy(url = a.url!!), 2160, null, 2L))
        val proof = requireNotNull(WatchedRelease.capture(a, video.copy(url = a.url, headers = headers), 2160, null, 2L))
        assertTrue(proof.freshEpisode(listOf(group(b)), listOf(group(b)), detail, next, prefs,
            false, releases, open = null) { false }.isEmpty())
    }

    @Test fun aShowAndItsPackCanUseTrailerInTheTitleWithoutAdmittingAClip() {
        val title = "Trailer Park Boys"
        fun row(n: Int, more: String = "") = direct(n, series = title.replace(' ', '.')).let {
            it.copy(description = "$title S01 2160p WEB-DL$more\n" + it.filename)
        }
        for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
            fun choose(source: StreamSource, candidate: StreamSource, name: String = title) =
                fresh(candidate, source = source, picked = pick, meta = detail.copy(name = name), current = false, language = null)
            assertEquals(listOf(row(2)), choose(row(1), row(2)))
            for (bad in listOf(" Trailer", " Sample", " Audio: French", " S01E03"))
                assertTrue(choose(row(1), row(2, bad)).isEmpty())
            val feature = direct(2, "The.Trailer.English.2160p.WEB-DL").copy(videoSize = 3_000_000_000L)
            assertTrue(choose(direct(1), feature, detail.name).isEmpty())
            val named = next.copy(title = "The Trailer")
            assertEquals(listOf(feature), fresh(feature, source = direct(1), selected = named,
                picked = pick?.let { ManualEpisodeTarget(named) { true } }, meta = detail.copy(videos = listOf(first, named))))
            assertTrue(choose(direct(1), feature.copy(videoSize = 90_000_000L), detail.name).isEmpty())
            for (clip in listOf("Trailer", "Trailer.English", "The.Trailer.Sample", "Promo.Trailer")) {
                assertTrue(choose(direct(1), direct(2, "$clip.2160p.WEB-DL").copy(videoSize = feature.videoSize),
                    detail.name).isEmpty())
            }
        }
    }

    @Test fun aFixedGroupPrefersTheWatchedFileEndingEvenWhenTheTeamIsNotParsed() {
        val errors = mutableSetOf<String>()
        for (manual in listOf(false, true)) for (only in listOf(false, true)) {
            fun check(label: String, tail: String, other: String, four: Boolean = false, twice: Boolean = false,
                      extra: Boolean = false, spaced: Boolean = false) {
                val height = if (four) 2160 else 1080
                val size = if (four) 9_000_000_000L else 1_400_000_000L
                val grade = if ("BluRay" in tail) "BluRay" else "WEB-DL"
                fun row(n: Int, id: Int, suffix: String, bytes: Long): StreamSource {
                    val prefix = if (spaced && suffix == tail) "Example S01E0$n " else "Example.S01E0$n."
                    val name = "$prefix$suffix.mkv"
                    val path = java.net.URLEncoder.encode(name, "UTF-8").replace("+", "%20")
                    return direct(n).copy(id = "row$id", nativePlaybackToken = "row$id", title = if (four) "4K" else "1080p",
                        filename = name, url = "https://media.invalid/d/$id/$path", videoSize = bytes,
                        bingeGroup = "addon.id|" + height + "p|$grade")
                }
                val from = row(1, 1, tail, size)
                val wanted = row(2, 2, tail, size)
                val peer = row(2, 3, other, if (extra) 70_000_000L else if (four) 39_000_000_000L else size)
                val duplicate = row(2, 4, tail, size + 10_000_000L).takeIf { twice }
                val proof = WatchedRelease.capture(from, video.copy(url = from.url!!), height, null, 2L)
                val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
                val offered = listOfNotNull(peer, wanted, duplicate)
                for (rows in listOf(offered, offered.reversed())) {
                    val groups = listOf(group(*rows.toTypedArray()))
                    val selected = proof?.freshEpisode(groups, StreamRanking.applyUserFilters(groups, reading), detail, next,
                        reading, false, releases, if (manual) ManualEpisodeTarget(next) { true } else null,
                        EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent(null, PlaybackAudioIntent.Role.MAIN))) { false }
                        ?.flatMap { it.streams }?.firstOrNull()
                    if (selected == null || selected != wanted && selected != duplicate) errors += label
                }
            }
            val other = "1080p.WEB-DL.H.265.DDP5.1.Atmos-Other"
            val flux = "1080p.ATVP.WEB-DL.DDP5.1.H.264-FLUX"
            check("web", "1080p.WEB.H264-SuccessfulCrab", "1080p.ATVP.WEB-DL.H.264-CAKES[TGx]")
            check("4K", "2160p.ATVP.WEB-DL.DDP5.1.Atmos.DV.HDR.H.265-FLUX", other.replace("1080p", "2160p"), four = true)
            check("two uploads", flux, other, twice = true)
            check("DTS", "1080p.BluRay.x264.DTS-HD.MA.5.1-DON", other.replace("WEB-DL", "BluRay"))
            check("HDR", "1080p.WEB-DL.x265.10bit.HDR.DDP5.1-NTb", other)
            check("spaces", "1080p ATVP WEB-DL DDP5 1 H 264-NTb", other, spaced = true)
            check("site", "1080p.WEB.H264-ETHEL[EZTVx.to]", other)
            check("parentheses", "(1080p WEB-DL x265 Ghost)", other)
            for (word in listOf("Behind.the.Scenes", "Recap")) check(word, other, "$word.$flux", extra = true)
        }
        assertTrue(errors.toString(), errors.isEmpty())
    }

    @Test fun separateCopiesOfTheSameMemberPreferTheClosestSizeWithoutRemovingTheOtherUrls() {
        val tail = "2160p.ATVP.WEB-DL.DDP5.1.H.264-FLUX"
        fun file(n: Int, token: String, bytes: Long?, hash: String?) = direct(n, tail, team = "").let {
            it.copy(nativePlaybackToken = token, url = "https://media.invalid/$token/" + it.filename,
                videoSize = bytes, videoHash = hash)
        }
        for ((bytes, different) in listOf(1_400_000_000L to 1_360_000_000L, 300_000_000L to 340_000_000L,
            1_400_000_000L to 14_000_000_000L)) for (hash in listOf(null, "a".repeat(16))) {
            val source = file(1, "base", bytes, null)
            val proof = requireNotNull(WatchedRelease.capture(source, video.copy(url = source.url!!), 2160, null, 2L))
            val close = file(2, "near", bytes, hash)
            val far = file(2, "far", different, hash)
            val missing = file(2, "unknown", null, hash)
            for (tap in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
                fun choose(vararg rows: StreamSource): List<StreamSource> {
                    val groups = listOf(group(*rows))
                    return proof.freshEpisode(groups, groups, detail, next, prefs.copy(preferredAudioOnly = only),
                        false, releases, tap, EpisodePlaybackAccess()) { false }.flatMap { it.streams }
                }
                assertEquals(listOf(close, far, missing), choose(missing, far, close))
                assertEquals(listOf(close, far), choose(close, far))
                assertEquals(listOf(far), choose(far))
                assertTrue(choose(close, far.copy(url = close.url)).isEmpty())
                assertTrue(choose(close, far.copy(nativePlaybackToken = close.nativePlaybackToken)).isEmpty())
                if (hash != null) {
                    assertTrue(choose(close, far.copy(url = close.url, videoHash = "b".repeat(16))).isEmpty())
                    assertTrue(choose(close, far.copy(filename = direct(3).filename)).isEmpty())
                }
            }
        }
    }

    @Test fun explicitFolderSourceAndEpisodeContradictionsOutweighACleanBasename() {
        val errors = mutableSetOf<String>()
        val previous = direct(1)
        val nextFile = direct(2)
        for (manual in listOf(false, true)) for (only in listOf(false, true)) {
            val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
            fun test(name: String, row: StreamSource, allowed: Boolean = false, source: StreamSource = previous,
                     show: String = detail.name) {
                val proof = WatchedRelease.capture(source, video.copy(url = source.url!!), 2160, null, 2L)
                val batch = listOf(group(row))
                val selected = proof?.freshEpisode(batch, StreamRanking.applyUserFilters(batch, reading), detail.copy(name = show), next,
                    reading, false, releases, if (manual) ManualEpisodeTarget(next) { true } else null,
                    EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent(null, PlaybackAudioIntent.Role.MAIN))) { false }
                if (selected.orEmpty().flatMap { it.streams }.isNotEmpty() != allowed) errors += name
            }
            for (heading in listOf("Test Series UK S01 COMPLETE", "Test Series (UK) (2001) S01", "Other Show S01",
                "Test Series S02 COMPLETE", "Test Series US S01 COMPLETE", "Test Series S01 COMPLETE")) {
                test(heading, nextFile.copy(description = "$heading\n" + nextFile.filename),
                    heading == "Test Series US S01 COMPLETE",
                    direct(1, series = "Test.Series.US"))
            }
            test("catalogue region", nextFile.copy(description = "Test Series UK S01 COMPLETE\n" + nextFile.filename),
                show = "Test Series (US)")
            test("catalogue omission", nextFile, true, show = "Test Series (US)")
            for (heading in listOf("Test Series UK 2160p", "Test Series UK (2001) 2160p WEB-DL", "Title: Other Show",
                "Test Series US 2160p", "Title: Test Series", "Title: 2160p WEB-DL", "Tracker 2160p", "3 GB")) {
                val allowed = "UK" !in heading && "Other" !in heading
                test("description $heading", nextFile.copy(description = "$heading\n" + nextFile.filename),
                    allowed, show = "Test Series (US)")
                test("title $heading", nextFile.copy(title = heading), allowed,
                    previous.copy(title = "2160p"), show = "Test Series (US)")
            }
            val uk = nextFile.copy(description = "Test Series UK S01 COMPLETE 2160p\n" + nextFile.filename)
            val us = nextFile.copy(description = "Test Series US S01 COMPLETE 2160p\n" + nextFile.filename)
            val prior = previous.copy(description = "Test Series US S01 COMPLETE 2160p\n" + previous.filename)
            test("region only in new heading", uk)
            test("wrong heading vs watched heading", uk, source = prior)
            test("matching watched heading", us, true, prior)
            for (pack in listOf("Test Series Complete Series S01-S05 2160p WEB-DL x265", "Test Series Complete Season 1",
                "www.Site.org - Test Series S01 2160p", "Test Series The Complete First Season S01",
                "Test Series Serie Completa S01-S05", "P2P 3 GB")) {
                test(pack, nextFile.copy(description = "$pack\n" + nextFile.filename), true,
                    previous.copy(description = "$pack\n" + previous.filename))
            }
            for (peer in listOf("P2P 34 3 GB", "Type: P2P", "Source: P2P", "P2P | 34 seeders"))
                test(peer, nextFile.copy(description = peer))
            test("ordinary stats", nextFile.copy(description = "👤 89 💾 1.4 GB"), true)
            for (coordinates in listOf("S01.E02.03", "S01_E02_03", "S01.E02~E04", "S01.E02,E03",
                "S01 E02 (E03)", "S01 E02 03", "S01.E02")) {
                val name = nextFile.filename!!.replace("S01E02", coordinates)
                test(coordinates, nextFile.copy(filename = name, url = "https://media.invalid/f/" + name.replace(" ", "%20")),
                    coordinates == "S01.E02")
            }
            for (folder in listOf("Test Series Season 2", "Test Series S2", "Test Series 2nd Season",
                "Test Series Season 1", "Test Series S1")) {
                fun anime(n: Int, path: String) = direct(n).let {
                    val name = "Test Series - 0$n (2160p).mkv"
                    it.copy(filename = name, url = "https://media.invalid/" + "$path/$name".replace(" ", "%20"))
                }
                test(folder, anime(2, folder), folder.endsWith("1"), anime(1, "media"))
            }
            val from = direct(1, "2160p.WEB-DL.Regraded")
            test("regraded", direct(2, "2160p.WEB-DL.Regraded"), true, from)
            test("upscaled", direct(2, "2160p.WEB-DL.AI.Upscaled"), false, from)
            test("regular to AI", direct(2, "2160p.WEB-DL.AI.Upscaled"))
            test("plain upscale", direct(2, "2160p.WEB-DL.Upscaled"), false, from)
            test("AI enhanced", direct(2, "2160p.WEB-DL.AI.Enhanced"), false, direct(1, "2160p.WEB-DL.Upscaled"))
            test("same treatment", direct(2, "2160p.WEB-DL.AI.Upscaled"), true, direct(1, "2160p.WEB-DL.AI.Upscaled"))
            for (tag in listOf("3840x2160", "10bit")) test(tag, direct(2, "$tag.2160p.WEB-DL"), true)
        }
        assertTrue(errors.toString(), errors.isEmpty())
    }

    @Test fun aMainEpisodePrecedesShortExtrasAndRetainsTheWatchedEdition() {
        val a = direct(1)
        val intended = direct(2)
        for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
            fun select(vararg choices: StreamSource, origin: StreamSource = a, show: String = detail.name,
                       target: Episode = next): List<StreamSource> {
                val proof = requireNotNull(WatchedRelease.capture(origin, video.copy(url = origin.url!!), 2160, "en", 2L))
                val batch = listOf(group(*choices))
                return proof.freshEpisode(batch, batch, detail.copy(name = show, videos = listOf(first, target)), target,
                    prefs, false, releases, pick?.let { ManualEpisodeTarget(target) { true } }, EpisodePlaybackAccess()) {
                    false
                }.flatMap { it.streams }
            }
            for (words in listOf("Behind.the.Scenes", "Recap", "Promo", "Featurette")) {
                val extra = direct(2, "$words.2160p.WEB-DL").copy(videoSize = 90_000_000L, nativePlaybackToken = "short")
                assertEquals(intended, select(extra, intended).firstOrNull())
                if (words == "Recap") assertEquals(extra, select(extra, target = next.copy(title = "Recap")).firstOrNull())
            }
            val full = direct(2, team = "-Other").copy(id = "full", nativePlaybackToken = "full")
            for (label in listOf("Interview", "Omake", "Digest", "Commentary", "OVA")) {
                val extra = direct(2, "$label.2160p.WEB-DL").copy(videoSize = 1_400_000_000L)
                assertTrue(label, WatchedRelease.supplement(extra, next.title))
                assertFalse(label, WatchedRelease.supplement(extra, label))
                assertEquals(label, if (label == "Interview") extra else full, select(extra, full).firstOrNull())
                assertEquals(label, extra, select(full, extra, target = next.copy(title = label)).firstOrNull())
            }
            val interview = direct(2, "The.Interview.REPACK.2160p.WEB-DL")
                .copy(id = "caption", nativePlaybackToken = "caption")
            val translated = next.copy(title = "Das Interview")
            assertEquals(interview, select(full, interview, target = translated).firstOrNull())
            assertEquals(full, select(interview, full, target = next.copy(title = "The Return")).firstOrNull())
            assertEquals(intended, select(interview, intended, target = translated).firstOrNull())
            for (tags in listOf("The.Interview.Extra.2160p.WEB-DL",
                "The.Interview.2160p.Interview.WEB-DL", "2160p.Interview.WEB-DL")) {
                assertEquals(tags, full, select(direct(2, tags), full, target = translated).firstOrNull())
            }
            for ((long, short) in listOf("The.Office.US" to "The.Office", "Star.Wars.Andor" to "Andor",
                "La.Casa.de.Papel" to "Money.Heist", "Doctor.Who.2005" to "Doctor.Who.1963")) {
                val from = direct(1, series = long)
                val wanted = direct(2, series = long)
                val other = direct(2, series = short, team = "").copy(nativePlaybackToken = "other")
                assertEquals(wanted, select(other, wanted, origin = from, show = short.replace('.', ' ')).firstOrNull())
                if (long == "Doctor.Who.2005") assertTrue(select(other, origin = from, show = "Doctor Who").isEmpty())
            }
        }
    }

    @Test fun aPlainEpisodePrecedesAnUnmeasuredInterviewAcrossBothNextAndTheDrawer() {
        val origin = direct(1)
        val proof = requireNotNull(WatchedRelease.capture(origin, video.copy(url = origin.url!!), 2160, "en", 2L))
        val whole = direct(2)
        for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
            for (name in listOf("Interview", "Promo", "Previously.On", "Inside.the.Episode")) {
                val clip = direct(2, "$name.2160p.WEB-DL").copy(id = name, nativePlaybackToken = name)
                val batches = listOf(group(clip, whole))
                val chosen = proof.freshEpisode(batches, batches, detail, next, prefs, false,
                    releases, pick, EpisodePlaybackAccess()) { false }.flatMap { it.streams }
                assertEquals(name, whole, chosen.firstOrNull())
                assertEquals(name, whole, StreamRanking.rankedCandidates(
                    listOf(group(*chosen.toTypedArray())), StreamRanking.signature(origin), origin.bingeGroup,
                    prefs = prefs, automaticBinge = true).firstOrNull())
            }
        }
    }

    @Test fun translatedEpisodeTitlesKeepFullSizedReleasesButDoNotPromoteAnUnmeasuredClip() {
        val previous = first.copy(id = "series:1:7", episode = 7)
        val german = next.copy(id = "series:1:8", episode = 8, title = "Die Rückkehr")
        val meta = detail.copy(name = "WandaVision", videos = listOf(previous, german))
        fun item(id: String, label: String = "", team: String = "NTb", n: Int = 8): StreamSource {
            val file = "WandaVision.S01E0$n.${label}1080p.DSNP.WEB-DL.DDP5.1.Atmos.H.264-$team.mkv"
            return watched.copy(id = id, nativePlaybackToken = id, title = "[RD+] 1080p", description = null,
                filename = file, url = "https://media.invalid/m/$file", bingeGroup = "watched")
        }
        val origin = item("origin", n = 7).copy(videoSize = 2_000_000_001L)
        val mounted = video.copy(watchPartyVideoId = previous.id, url = origin.url!!)
        val proof = requireNotNull(WatchedRelease.capture(origin, mounted, 1080, "en", 2L))
        val other = item("other", team = "FLUX").copy(videoSize = 1_900_000_000L)
        val plain = item("plain").copy(videoSize = 1_900_000_000L)
        for (pick in listOf(null, ManualEpisodeTarget(german) { true })) {
            fun select(vararg rows: StreamSource): StreamSource? {
                val batch = listOf(group(*rows))
                return proof.freshEpisode(batch, batch, meta, german, prefs, false, releases, pick,
                    EpisodePlaybackAccess()) { false }.flatMap { it.streams }.firstOrNull()
            }
            for (title in listOf("Previously.On", "Interviews", "The.Promo", "Inside.The.Episode", "Interview")) {
                val unknown = item("episode", "$title.")
                val full = unknown.copy(videoSize = 1_000_000_001L)
                assertEquals(title, full, select(other, full))
                assertEquals(title, full, select(full, plain))
                assertEquals(title, other, select(full.copy(videoSize = 1_000_000_000L), other))
                assertEquals(title, other, select(other, unknown))
                assertEquals(title, other, select(unknown, other))
                assertEquals(title, plain, select(unknown, plain))
            }
            for (tag in listOf("Sample", "Trailer", "Behind.The.Scenes", "Deleted.Scene", "The.Interview.Extra")) {
                assertEquals(tag, other, select(item("clip", "$tag.").copy(videoSize = 1_900_000_000L), other))
            }
        }
    }

    @Test fun anUnlabelledPackNeedsAnExactEditionWhenItsHashChanges() {
        val group = "torrentio|" + "e".repeat(40)
        val first = watched.copy(title = "[RD+] Torrentio 2160p", description = null, bingeGroup = group,
            filename = "Test.Series.S01E01.2160p.WEB-DL.x265-FLUX.mkv")
        val second = candidate.copy(title = first.title, description = null, bingeGroup = group,
            filename = "Test.Series.S01E02.2160p.WEB-DL.x265-FLUX.mkv")
        fun pick(row: StreamSource) = fresh(row, source = first, current = false, language = null,
            reading = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf("en")))
        assertEquals(listOf(second), pick(second))
        val other = second.copy(bingeGroup = candidate.bingeGroup)
        assertEquals(listOf(other), pick(other))
        assertTrue(pick(other.copy(filename = "Test.Series.S01E02.2160p.WEB-DL.x265-Other.mkv")).isEmpty())
        assertTrue(pick(second.copy(filename = first.filename)).isEmpty())
        assertTrue(pick(second.copy(filename = "Test.Series.S01E01-E03.2160p.WEB-DL.x265-FLUX.mkv")).isEmpty())
    }

    @Test fun aRetryKeepsTheHeardLanguageOnlyOnTheSameEpisodeAndCurrentViewer() {
        val access = AutomaticAccess(Any(), 0L, "de", 2L)
        val prefs = com.vortx.android.ui.viewmodel.PlaybackBingeAudioPreference()
        val intent = requireNotNull(prefs.inherited("en", true))
        val row = direct(2)
        val opening = video.copy(url = row.url!!, inheritedAudioIntent = intent, watchPartyVideoId = next.id)
        for (state in listOf(PlayerState(hasError = true), PlayerState(hasError = true, hasEnded = true),
            PlayerState(hasEnded = true), PlayerState(isBuffering = true))) {
            val receipt = EpisodeAudioReceipt(opening)
            receipt.attach { state }
            receipt.observe(state)
            val heard = receipt.heardLanguage(opening)
            assertNull(heard)
            val wanted = heard ?: access.retryLanguage(access, next.id, opening) ?: access.language
            val proof = requireNotNull(WatchedRelease.capture(row, opening, 2160, wanted, 2L))
            assertEquals(intent, prefs.inherited(proof.language ?: wanted, true))
            receipt.detach()
        }
        for (stale in listOf(access.copy(profile = Any()), access.copy(audioRevision = 1L),
            access.copy(credentialRevision = 3L), access.copy(language = "ja"))) {
            assertNull(access.retryLanguage(stale, next.id, opening))
        }
        assertNull(access.retryLanguage(access, first.id, opening))
        assertNull(access.retryLanguage(access, next.id, opening.copy(inheritedAudioIntent = null)))
        assertNull(access.retryLanguage(access, next.id, opening.copy(inheritedAudioIntent = intent.copy(requireDecodedMain = false))))
    }

    @Test fun verifiedCopiesCanRetryWithinOnePublicationEvenWhenFileGroupsRotate() {
        fun member(n: Int, copy: Int, route: String, hash: Boolean, label: String): StreamSource {
            val row = direct(n, badge = "[TB+] 4K $label")
            val key = copy.toString(16)
            val code = "aY2elURIYQa8xZ2J_hGkta4X9-7I4SO3goUfHNnr3yyeLoUyEcXHmT6mJaJBqPwdgE6X5$key"
            val path = when (route) {
                "proxy" -> "api/v1/proxy/e.$code.$code/" + row.filename
                "stream" -> "api/v1/engine/stream/$code"
                "playback" -> "api/v1/debrid/playback/$code/-/$code/bWV0YQ$key/" + row.filename
                else -> "files/$key/" + row.filename
            }
            return row.copy(id = key, nativePlaybackToken = key, url = "https://aggregate.example.org/$path",
                bingeGroup = if (hash) "comet|torbox|" + key.repeat(40) else "fixed")
        }
        for (route in listOf("plain", "playback", "proxy", "stream")) for (rotate in listOf(false, true))
            for (language in listOf("", "English", "MULTi")) {
                val source = member(1, 0, route, rotate, language)
                for (count in listOf(1, 2, 3, 9)) {
                    val rows = (1..count).map { member(2, it, route, rotate, language) }
                    val shown = listOf(group(*rows.toTypedArray()))
                    val verified = fresh(*rows.toTypedArray(), source = source, language = "en")
                    assertEquals(rows, verified)
                    val attempts = EpisodeDeliveries("verified", verified)
                    val limit = rows.take(3)
                    for ((i, current) in limit.withIndex()) {
                        val retry = attempts.next(current, "verified", shown) { false }.flatMap { it.streams }
                        assertEquals(listOfNotNull(limit.getOrNull(i + 1)), retry)
                        assertTrue(attempts.next(current, "newer", shown) { false }.isEmpty())
                        assertTrue(attempts.next(current, "verified", shown) { true }.isEmpty())
                        for (candidate in rows) {
                            val later = candidate in limit.drop(i + 1)
                            assertEquals(later, attempts.continues(current, candidate, "verified"))
                            assertFalse(attempts.continues(current, candidate, "newer"))
                            assertFalse(attempts.continues(current, candidate.copy(sourceInstallation = SourceInstallation()), "verified"))
                        }
                    }
                }
            }
    }

    @Test fun aVerifiedGrouplessOpeningCarriesTheThirdLinkOnlyWithinTheSamePublication() {
        val requests = com.vortx.android.sources.SourceRequestFence("p")
        val token = requests.begin("p", next.id)
        val rows = List(4) { n ->
            direct(2, team = "-FLUX").copy(id = "row-$n", nativePlaybackToken = "row-$n", bingeGroup = null,
                url = "https://media.invalid/d/handout-$n?sig=fixture$n&expires=2200000000")
        }
        val (a, b, c, d) = rows
        val shown = listOf(group(*rows.toTypedArray()))
        val deliveries = EpisodeDeliveries("opening", rows, token)
        assertEquals(listOf(b), deliveries.next(a, "opening", shown) { false }.flatMap { it.streams })
        val second = requireNotNull(deliveries.carry(a, b, next.id, next.id, token, "opening"))
        assertEquals(listOf(c), second.next(b, "opening", shown) { false }.flatMap { it.streams })
        assertTrue(second.next(c, "opening", shown) { false }.isEmpty())
        assertNull(second.carry(c, d, next.id, next.id, token, "opening"))
        assertNull(second.carry(b, a, next.id, next.id, token, "opening"))
        assertNull(second.carry(b, c, first.id, next.id, token, "opening"))
        assertNull(second.carry(b, c, next.id, first.id, token, "opening"))
        assertNull(second.carry(b, c.copy(sourceInstallation = SourceInstallation()), next.id, next.id, token, "opening"))
        assertNull(second.carry(b, c, next.id, next.id, token, "new"))
        assertNull(second.carry(b, c, next.id, next.id, requests.begin("p", next.id), "opening"))
    }

    @Test fun preparedDirectRetryUsesOnlyTheAcceptedMountBeforeItsTransportWasAttached() {
        val requests = com.vortx.android.sources.SourceRequestFence("p")
        val token = requests.begin("p", next.id)
        val row = direct(2, team = "-FLUX").copy(bingeGroup = null,
            url = "https://media.invalid/d/handout-2?sig=fixture2&expires=2200000000")
        val other = row.copy(id = "other", nativePlaybackToken = "other", url = "https://media.invalid/d/other")
        val opening = video.copy(watchPartyVideoId = next.id, url = requireNotNull(row.url), mountIdentity = Any())
        val files = EpisodeDeliveries("batch", listOf(row, other), token, opening)
        val cdn = opening.copy(transportUrl = "https://cdn.invalid/video.mkv", transportResolvedAtMs = 42L)
        val buffered = cdn.copy(transportUrl = "http://127.0.0.1:1234/opening", playbackLease = AutoCloseable {})
        for (mounted in listOf(cdn, buffered)) {
            assertNull(WatchedRelease.capture(row, mounted, 2160, "en", 1L))
            val witness = requireNotNull(files.witness(row, mounted, token, "batch"))
            assertSame(opening, witness)
            assertTrue(requireNotNull(WatchedRelease.capture(row, witness, 2160, "en", 1L)).stableDirectGroup)
            assertNull(files.witness(row, mounted.copy(mountIdentity = Any()), token, "batch"))
            assertNull(files.witness(row, mounted.copy(watchPartyVideoId = first.id), token, "batch"))
            assertNull(files.witness(row, mounted.copy(headers = mapOf("X-Test" to "fixture")), token, "batch"))
            assertNull(files.witness(row, mounted, token, "other"))
            assertNull(files.witness(other, mounted, token, "batch"))
            assertNull(files.witness(row.copy(sourceInstallation = SourceInstallation()), mounted, token, "batch"))
        }
        assertNull(EpisodeDeliveries("batch", listOf(row, other), token).witness(row, cdn, token, "batch"))
        assertNull(files.witness(row, cdn, requests.begin("p", next.id), "batch"))
    }

    @Test fun thePlayerCanRetryOnlyTheRemainingFilesOfItsOwnVerifiedEpisode() {
        val source = watched.copy(title = "Easynews 2160p", description = null, bingeGroup = "stable",
            filename = "Test.Series.S01E01.2160p.WEB-DL.x265-FLUX.mkv")
        val rows = List(5) { n -> source.copy(id = "row-$n", nativePlaybackToken = "token-$n",
            url = "https://media.invalid/sibling$n", filename = "Test.Series.S01E02.2160p.WEB-DL.x265-FLUX.mkv") }
        val permitted = fresh(*rows.toTypedArray(), source = source, current = false, language = null)
        assertEquals(rows, permitted)
        val deliveries = EpisodeDeliveries("batch", permitted)
        assertTrue(deliveries.hasAlternates)
        assertFalse(EpisodeDeliveries("batch", permitted.take(1)).hasAlternates)
        fun retry(selected: StreamSource, visible: List<StreamSource> = rows, publication: String = "batch",
                  failed: Set<StreamSource> = emptySet()) = deliveries.next(selected, publication,
            listOf(group(*visible.toTypedArray()))) { it in failed }.flatMap { it.streams }
        assertEquals(listOf(rows[1]), retry(rows[0]))
        assertEquals(listOf(rows[2]), retry(rows[0], failed = setOf(rows[1])))
        assertEquals(listOf(rows[2]), retry(rows[1]))
        assertTrue(retry(rows[2]).isEmpty())
        assertTrue(retry(rows[0], publication = "changed").isEmpty())
        assertTrue(retry(rows[0], visible = listOf(rows.first(), rows[1].copy(url = source.url))).isEmpty())
        assertTrue(retry(rows[0].copy(sourceInstallation = SourceInstallation())).isEmpty())
        assertTrue(retry(rows[0], visible = rows.map { it.copy(sourceInstallation = SourceInstallation()) }).isEmpty())
        val labelled = rows.take(2).map { it.copy(title = it.title + " English") }
        assertEquals(labelled, fresh(*labelled.toTypedArray(), source = source.copy(title = source.title + " English")))
    }

    @Test fun preservesExactEditionAndDeniesContradictionsAcrossRawRows() {
        val another = candidate.copy(id = "other", url = "https://media.invalid/other", nativePlaybackToken = "other",
            bingeGroup = "torrentio|" + "c".repeat(40))
        val otherEpisode = another.copy(description = candidate.description!!.replace("S01E02", "S01E03"))
        for (clash in listOf(otherEpisode.copy(url = candidate.url), otherEpisode.copy(bingeGroup = candidate.bingeGroup),
            otherEpisode.copy(url = candidate.url + "?token=different"),
            otherEpisode.copy(infoHash = "B".repeat(40), isTorrent = true, url = null),
            otherEpisode.copy(nativePlaybackToken = candidate.nativePlaybackToken))) {
            assertTrue(fresh(candidate, clash, visible = listOf(candidate)).isEmpty())
            assertTrue(fresh(clash, candidate, visible = listOf(candidate)).isEmpty())
        }
        assertTrue(fresh(another, candidate).isEmpty())
        val expired = another.copy(url = "https://media.invalid/expired?exp=1")
        assertTrue(fresh(candidate.copy(url = watched.url + "?token=rotated")).isEmpty())
        val repeated = candidate.copy(videoHash = "a".repeat(16))
        assertTrue(fresh(repeated, otherEpisode.copy(videoHash = "A".repeat(16)), visible = listOf(repeated)).isEmpty())
        assertEquals(listOf(candidate), fresh(expired, candidate))
        val small = another.copy(description = candidate.description.replace("2160p", "1080p"))
        assertEquals(listOf(candidate), fresh(small, candidate))
        val titled = candidate.copy(filename = "Show.S01E02.2160p.BluRay.x265-TEAM.mkv", description = null)
        val origin = watched.copy(filename = "Show.S01E01.2160p.BluRay.x265-TEAM.mkv", description = null)
        assertEquals(listOf(titled), fresh(titled, source = origin))
        for (bad in listOf("Show.S01E02.2160p.WEB-DL.x265-TEAM.mkv", "Show.S01E02.2160p.BluRay.x265-Else.mkv",
            "Show.S01E02.2160p.BluRay.x265.mkv", "Show.S01E02.1080p.BluRay.x265-TEAM.mkv"))
            assertTrue(bad, fresh(titled.copy(filename = bad), source = origin).isEmpty())
    }

    @Test fun refusesWrongUnknownAndUnplayableFiles() {
        for (bad in listOf(
            candidate.copy(url = watched.url), candidate.copy(nativePlaybackToken = watched.nativePlaybackToken),
            candidate.copy(sourceInstallation = SourceInstallation()), candidate.copy(addon = "other"),
            candidate.copy(url = "http://media.invalid/2"), candidate.copy(url = "https://127.0.0.1/2"),
            candidate.copy(url = "https://media.invalid/next?exp=1"), candidate.copy(url = "https://media.invalid/next?e=oops"),
            candidate.copy(url = "https://media.invalid/S01E01.mkv"), candidate.copy(url = "https://media.invalid/next?filename=show.S01E03.mkv"),
            candidate.copy(url = "https://media.invalid/next.m3u8"), candidate.copy(url = "https://user@media.invalid/next"),
            candidate.copy(isTorrent = true), candidate.copy(infoHash = "d".repeat(40)), candidate.copy(isMediaServer = true),
            candidate.copy(communityJsTransport = true), candidate.copy(externalUrl = "https://media.invalid/other"),
            candidate.copy(description = "Different Series S01E02 (2160p x265 10bit Joy).mkv"),
            candidate.copy(quality = "720p"), candidate.copy(url = "https://media.invalid/Show.S01E02.French.2160p.mkv"),
            candidate.copy(url = "https://media.invalid/redirect?url=https%3A%2F%2Fmedia.invalid%2F1"),
            candidate.copy(title = "[AD+] Torrentio 2160p"), candidate.copy(title = "[RD+] Torrentio 4K uncached"),
            candidate.copy(filename = "Show.S01E01.mkv"), candidate.copy(filename = "video.mkv"),
            candidate.copy(description = "Show S01E02 2160p"), candidate.copy(description = "Show 2160p.mkv"),
            candidate.copy(description = "Show S01E02-E03 2160p.mkv"), candidate.copy(description = "Show S01E02 sample 2160p.mkv"),
            candidate.copy(description = candidate.description!!.replace("Joy", "Other")),
            candidate.copy(title = "[RD+] Torrentio S01E03 4K"), candidate.copy(quality = "Show S02E02"),
            candidate.copy(bingeGroup = "Torrentio|" + "b".repeat(40)), candidate.copy(bingeGroup = "torrentio|" + "b".repeat(39)),
            candidate.copy(bingeGroup = "torrentio|" + "ｂ".repeat(40)), candidate.copy(bingeGroup = "torrentio|" + "b".repeat(40) + " "),
        )) assertTrue(fresh(bad).isEmpty())
        for (tag in listOf("fr", "de", "es", "French", "JPN", "Polish", "DE", "SV", "ita", "Swedish", "Audio: UND", "Japanese only", "Dual Audio", "🇩🇪", "English Subs", "ITA")) {
            assertTrue(tag, fresh(candidate.copy(title = candidate.title + " " + tag)).isEmpty())
            assertTrue(tag, fresh(candidate.copy(description = candidate.description + "\n" + tag)).isEmpty())
            assertTrue(tag, fresh(candidate, source = watched.copy(title = watched.title + " " + tag)).isEmpty())
        }
        val later = next.copy(id = "series:1:3", episode = 3)
        assertTrue(fresh(candidate, selected = later, meta = detail.copy(videos = listOf(first, next, later))).isEmpty())
        assertTrue(fresh(candidate, meta = detail.copy(videos = listOf(first, next, next))).isEmpty())
        assertTrue(fresh(candidate, meta = detail.copy(videos = listOf(first, next.copy(hasExplicitSeason = false)))).isEmpty())
        assertTrue(fresh(candidate, meta = detail.copy(videos = listOf(first, next.copy(shuffleBlocked = true)))).isEmpty())
    }

    @Test fun onlyOpaqueDeliveryFieldsCanAccompanyTheExactFile() {
        val signed = "?token=a_b-c.d%2Bf%3D&sig=proof&expires=4102444800"
        val row = candidate.copy(url = candidate.url + signed)
        assertEquals(listOf(row), fresh(row, source = watched.copy(url = watched.url + signed)))
        for (suffix in listOf("?episode=3&audio=fr", "?season=2", "?episode=2", "?audio=und", "?lang=fr",
            "?%65pisode=3", "?token=test&SeAsOn=2", "?redirect=https%3A%2F%2Fmedia.invalid%2Fother",
            "?src=other", "?stream=3", "?s=abcXYZ&e=4102444800", "?s=abcXYZ", "?file=video", "?path=other", "?url=other", "?source=other",
            "?token=proof&Token=second", "?token=proof%26audio%3Dfr", "?token=https%3A%2F%2Fmedia.invalid",
            "?token=proof%253Fepisode%253D3", "?other=unexpected", "?token=", "%3Fepisode%3D3")) {
            assertTrue(suffix, fresh(candidate.copy(url = candidate.url + suffix)).isEmpty())
            assertTrue(suffix, fresh(candidate, source = watched.copy(url = watched.url + suffix)).isEmpty())
        }
    }

    @Test fun everyServiceClaimOnBothReleasesMustAgree() {
        val same = candidate.copy(title = candidate.title + " [RD+] Real-Debrid")
        assertEquals(listOf(same), fresh(same))
        for (claim in listOf("[AD+]", "[PM+]", "TB+", "[DL+]", "[OC+]", "AllDebrid", "All Debrid",
            "Premiumize", "TorBox", "Debrid-Link", "Offcloud", "Easynews", "[AD]", "[ED+]")) {
            assertTrue(claim, fresh(candidate.copy(title = candidate.title + " " + claim)).isEmpty())
            assertTrue(claim, fresh(candidate.copy(quality = claim)).isEmpty())
            assertTrue(claim, fresh(candidate.copy(description = candidate.description + "\n" + claim)).isEmpty())
            assertTrue(claim, fresh(candidate, source = watched.copy(title = watched.title + " " + claim)).isEmpty())
            assertTrue(claim, fresh(candidate, source = watched.copy(quality = claim)).isEmpty())
        }
        assertTrue(fresh(candidate.copy(url = "https://media.invalid/alldebrid/next")).isEmpty())
        assertTrue(fresh(candidate, source = watched.copy(url = "https://media.invalid/torbox/first")).isEmpty())
        assertTrue(fresh(candidate, source = watched.copy(title = watched.title + " S01E03")).isEmpty())
    }

    @Test fun aCorrectMediaMemberCannotOverrideAnotherSeriesClaim() {
        val row = candidate.copy(filename = "Test.Series.S01E02.2160p.mkv", description = null)
        val origin = watched.copy(filename = "Test.Series.S01E01.2160p.mkv", description = null)
        val good = row.copy(title = row.title + "\nTest Series S01E02")
        assertEquals(listOf(good), fresh(good, source = origin))
        val wrong = "Wrong Show S01E02"
        assertTrue(fresh(row.copy(title = row.title + "\n" + wrong), source = origin).isEmpty())
        assertTrue(fresh(row.copy(quality = wrong), source = origin).isEmpty())
        assertTrue(fresh(row.copy(description = wrong), source = origin).isEmpty())
        assertTrue(fresh(row.copy(url = "https://media.invalid/Wrong.Show.S01E02.mkv"), source = origin).isEmpty())
        assertTrue(fresh(row, source = origin.copy(title = origin.title + "\nWrong Show S01E01")).isEmpty())
        assertTrue(fresh(row, source = origin.copy(url = "https://media.invalid/Wrong.Show.S01E01.mkv")).isEmpty())
    }

    @Test fun foreignAudioTagsCannotHideBesideAnEnglishBadge() {
        for (claim in listOf("NLD", "nld", "nl", "nl 2160p", "fra", "Dutch", "Dutch English", "nl English", "[in]")) {
            assertTrue(claim, fresh(candidate.copy(title = candidate.title + " " + claim)).isEmpty())
            assertTrue(claim, fresh(candidate.copy(quality = claim)).isEmpty())
            assertTrue(claim, fresh(candidate, source = watched.copy(title = watched.title + " " + claim)).isEmpty())
        }
    }

    @Test fun opaquePathIdentifiersWithEmbeddedLettersRemainOpaque() {
        val opaque = candidate.copy(url = "https://media.invalid/download/8NL123/7FR2/abc012def")
        assertEquals(listOf(opaque), fresh(opaque))
    }

    @Test fun decodedFileClaimsCannotReplaceTheSelectedMember() {
        for (leaf in listOf("Another.Movie.2020.2160p.mkv", "Other.Movie.mkv", "Another%2EMovie%2E2020%2Emkv",
            "Another%20Movie%202020%202160p", "Other.Movie.2020.2160p", "other.mkv/1234", "other.mkv%2F1234",
            "720p/next", "Test.Series.S01E02.2160p.x265.10bit.Other.mkv", "Test.Series.S01E02.1080p.mkv", "Test.Series.S01E02.French.2160p.mkv",
            "Test.Series.S01E02.%46rench.2160p.mkv", "Test.Series.S01E02.Wrong.Title.2160p.mkv",
            "Test%20Series%20S01E02%20(2160p%20x265%2010bit%20Other).mkv", "Test.Series.S01E02.2160p.x265-OTHER.mkv",
            "Test.Series.S01E02.2160p.mp4", "video.mkv", "Test.Series.S01E02.txt", "Test.Series.S01E02.2160p.mkv%3Fstream%3Dother")) {
            assertTrue(leaf, fresh(candidate.copy(url = "https://media.invalid/$leaf")).isEmpty())
            assertTrue(leaf, fresh(candidate, source = watched.copy(url = "https://media.invalid/" + leaf.replace("S01E02", "S01E01"))).isEmpty())
        }
        for (leaf in listOf("12345", "93fc725e4b8a17c34850d11844cbcb278c12d950?token=opaque",
            "Test.Series.S01E02.2160p.mkv", "Test%20Series%20S01E02%20Cat%27s%20in%20the%20Bag...%20(2160p%20x265%2010bit%20Joy).mkv")) {
            val row = candidate.copy(url = "https://media.invalid/$leaf")
            assertEquals(leaf, listOf(row), fresh(row))
        }
    }

    @Test fun aSimpleQualityHeadingCannotOverruleTheLanguageOfTheNamedEpisode() {
        val main = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true, allowOtherMain = true)
        val live = EpisodePlaybackAccess(mainAudio = main)
        val from = direct(1)
        val proof = requireNotNull(WatchedRelease.capture(from, video.copy(url = from.url!!), 2160, "en", 2L))
        val blank = direct(2, "2160p.WEB-DL.V9").copy(id = "blank", nativePlaybackToken = "blank")
        val missed = mutableSetOf<String>()
        for (pick in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
            val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
            fun choose(vararg rows: StreamSource, open: EpisodePlaybackAccess? = live): List<StreamSource> {
                val groups = listOf(group(*rows))
                return proof.freshEpisode(groups, StreamRanking.applyUserFilters(groups, reading), detail, next, reading,
                    false, releases, pick, open) { false }.flatMap { it.streams }
            }
            for (heading in listOf("4K English", "[RD+] 4K English")) {
                for (word in listOf("French", "VFF", "Français", "German", "🇫🇷", "Czech", "🇮🇹")) {
                    val other = direct(2, "2160p.WEB-DL.$word.V1", badge = heading)
                    val fallback = listOfNotNull(other.takeUnless { only })
                    if (choose(other) != fallback) missed += "alone $heading $word $only"
                    if (choose(other, blank) != listOf(blank) + fallback) missed += "rank $heading $word $only"
                    if (choose(other, open = null).isNotEmpty()) missed += "warm $heading $word"
                    if (proof.permitsRetryAudio(other, next.title, reading, main) == only) missed += "retry $heading $word"
                }
            }
            val different = direct(2, "2160p.WEB-DL.French", badge = "4K English")
            for (bad in listOf(different.copy(title = "[AD+] 4K English"), different.copy(description = "[TB+]"),
                different.copy(description = "Audio: German"), different.copy(title = "Audio: English"),
                different.copy(url = "https://cdn.invalid/m/" + different.filename), different.copy(requestHeaders = mapOf("Cookie" to "fixture")),
                different.copy(sourceInstallation = SourceInstallation()), different.copy(filename = direct(3).filename),
                direct(2, "2160p.WEB-DL.French", badge = "4K English", team = "-Other"),
                direct(2, "2160p.BluRay.REMUX.French", badge = "4K English")))
                assertTrue(choose(bad).isEmpty())
            for (tag in listOf("French.Subtitles", "VFF.Subtitles", "MULTi.VFF")) {
                val captions = direct(2, "2160p.WEB-DL.$tag", badge = "[RD+] 4K English")
                if (choose(captions) != listOf(captions)) missed += "caption or mixed $tag $only"
            }
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun aForeignLanguageTokenInTheMemberCannotEvadeMyAudio() {
        val problems = mutableSetOf<String>()
        val from = direct(1)
        val proof = requireNotNull(WatchedRelease.capture(from, video.copy(url = from.url!!), 2160, "en", 2L))
        val intent = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true, allowOtherMain = true)
        val live = EpisodePlaybackAccess(mainAudio = intent)
        val only = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf("en"))
        val blank = direct(2).copy(id = "blank", nativePlaybackToken = "blank")
        for (word in listOf("Hungarian", "Ukrainian", "Danish", "Greek", "Romanian", "Thai", "Tamil", "CZ")) {
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun choose(reading: SourcePrefsSnapshot, vararg rows: StreamSource): List<StreamSource> {
                    val raw = listOf(group(*rows))
                    return proof.freshEpisode(raw, StreamRanking.applyUserFilters(raw, reading), detail, next,
                        reading, false, releases, pick, live) { false }.flatMap { it.streams }
                }
                for (front in listOf(false, true)) {
                    fun member(tag: String) = direct(2, if (front) "$tag.2160p.WEB-DL" else "2160p.WEB-DL.$tag")
                    val other = member(word)
                    if (choose(only, other).isNotEmpty()) problems += "filter $word $front"
                    if (proof.permitsRetryAudio(other, next.title, only, intent)) problems += "retry $word $front"
                    if (choose(prefs, other, blank) != listOf(blank, other)) problems += "rank $word $front"
                    val captions = member("$word.Subtitles")
                    if (choose(only, captions) != listOf(captions)) problems += "caption $word $front"
                }
                val declared = direct(2, "2160p.WEB-DL.Audio.$word.Subtitles")
                if (choose(only, declared).isNotEmpty()) problems += "audio $word"
            }
        }
        assertTrue(problems.toString(), problems.isEmpty())
    }

    @Test fun aNumberedBehindTheScenesClipCannotDisplaceTheEpisode() {
        val problems = mutableSetOf<String>()
        for (namespace in listOf("watched", "provider|")) {
            fun row(n: Int, key: String, type: String) = direct(n, type).let { file ->
                file.copy(id = key, nativePlaybackToken = key,
                    bingeGroup = if (namespace == "watched") namespace else namespace + key.repeat(40))
            }
            val origin = row(1, "a", "2160p.WEB-DL")
            val episode = row(2, "b", "2160p.WEB-DL")
            val proof = requireNotNull(WatchedRelease.capture(origin, video.copy(url = origin.url!!), 2160, "en", 2L))
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
                for (word in listOf("Behind.the.Scenes.2160p.WEB-DL", "2160p.WEB-DL.Behind.the.Scenes",
                    "(Behind.the.Scenes).2160p.WEB-DL", "[Behind.the.Scenes].2160p.WEB-DL",
                    "Bonus.Behind.the.Scenes.2160p.WEB-DL", "Behind.the.Scenes.English.2160p.WEB-DL")) {
                    val extra = row(2, "c", word).copy(videoSize = 85_000_000L)
                    val groups = listOf(group(extra, episode))
                    val chosen = proof.freshEpisode(groups, groups, detail, next, prefs, false, releases, pick,
                        EpisodePlaybackAccess()) { false }.flatMap { it.streams }.firstOrNull()
                    if (chosen != episode) problems += "$namespace $word"
                    if (word == "Behind.the.Scenes.2160p.WEB-DL") {
                        val named = next.copy(title = "Behind the Scenes")
                        val actual = detail.copy(videos = listOf(first, named))
                        val only = listOf(group(extra))
                        val explicit = pick?.let { ManualEpisodeTarget(named) { true } }
                        val kept = proof.freshEpisode(only, only, actual, named, prefs, false, releases, explicit,
                            EpisodePlaybackAccess()) { false }.flatMap { it.streams }
                        if (kept != listOf(extra)) problems += "$namespace real title"
                    }
                }
            }
        }
        assertTrue(problems.toString(), problems.isEmpty())
    }

    @Test fun aSingleDubPreservesTheWatchedLanguageIncludingWhenOnlyTheGroupNamesIt() {
        val third = Episode("series:1:3", "Third", 1, 3)
        val show = detail.copy(videos = listOf(first, next, third))
        val failures = mutableSetOf<String>()
        for (placement in listOf("group", "file", "both", "description")) {
            fun row(n: Int, key: String, spoken: String): StreamSource {
                val name = if (placement == "group" || placement == "description") "" else ".$spoken"
                val tag = if (placement == "group" || placement == "both") "|$spoken" else ""
                val file = direct(n, "2160p.WEB-DL$name")
                return file.copy(id = key, nativePlaybackToken = key, url = "https://media.invalid/$key/" + file.filename,
                    description = if (placement == "description") "Audio: $spoken" else null,
                    bingeGroup = "provider|2160p|WEB-DL$tag")
            }
            val from = row(1, "a", "English")
            val dubbed = row(2, "b", "French")
            val preferred = row(3, "c", "English")
            val other = row(3, "d", "French")
            val main = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true, allowOtherMain = true)
            val choice = EpisodePlaybackAccess(mainAudio = main)
            val locked = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf("en"))
            for (manual in listOf(false, true)) {
                fun choose(prior: WatchedRelease, target: Episode, reading: SourcePrefsSnapshot,
                           vararg rows: StreamSource): List<StreamSource> {
                    val raw = listOf(group(*rows))
                    return prior.freshEpisode(raw, StreamRanking.applyUserFilters(raw, reading), show, target,
                        reading, false, releases, if (manual) ManualEpisodeTarget(target) { true } else null,
                        choice) { false }.flatMap { it.streams }
                }
                val before = requireNotNull(WatchedRelease.capture(from, video.copy(url = from.url!!), 2160, "en", 2L))
                if (choose(before, next, prefs, dubbed) != listOf(dubbed)) failures += "handoff $placement"
                if (choose(before, next, locked, dubbed).isNotEmpty()) failures += "filter $placement"
                val current = video.copy(url = dubbed.url!!, watchPartyVideoId = next.id, inheritedAudioIntent = main)
                val proof = WatchedRelease.capture(dubbed, current, 2160, "en", 2L)
                if (proof == null) {
                    failures += "capture $placement"
                    continue
                }
                if (proof.language != "en") failures += "preference $placement"
                if (proof.permitsRetryAudio(dubbed, next.title, locked, main)) failures += "locked retry $placement"
                if (placement == "group") {
                    if (WatchedRelease.reportedLanguage(dubbed) != "fr") failures += "missing group language"
                    for (bad in listOf(dubbed.copy(description = "Audio: English"),
                        dubbed.copy(bingeGroup = "other|2160p|WEB-DL|French"),
                        dubbed.copy(bingeGroup = "provider|2160p|WEB-DL|Group"),
                        dubbed.copy(bingeGroup = "provider|1080p|WEB-DL|French"),
                        dubbed.copy(bingeGroup = "provider|2160p|WEBRip|French"))) {
                        if (choose(before, next, prefs, bad).isNotEmpty()) failures += "false group"
                    }
                }
                if (choose(proof, third, prefs, other, preferred).firstOrNull() != preferred) failures += "return $placement"
                if (choose(proof, third, locked, other, preferred) != listOf(preferred)) failures += "return filtered $placement"
            }
        }
        assertTrue(failures.toString(), failures.isEmpty())
    }

    @Test fun aPlayingCopyKeepsTheHeardDubWithoutChangingTheFollowingEpisode() {
        val access = AutomaticAccess(Any(), 3L, "en", 7L)
        val previous = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN,
            requireDecodedMain = true, allowOtherMain = true)
        val context = PlaybackContext(PlaybackContext.Owner("viewer", true), detail.id, next.id, detail.type.id, 1, 2,
            "Series", null, PlaybackContext.Provenance(null, null, false, null, null), 7L)
        val offered = direct(2).copy(videoHash = "a".repeat(16), videoSize = 2_000_000_000)
        val opened = video.copy(url = offered.url!!, watchPartyVideoId = next.id, inheritedAudioIntent = previous,
            playbackContext = context)
        val free = prefs.copy(audioLanguages = listOf("en"), preferredAudioOnly = false)
        val playing = requireNotNull(access.playingAudio(access, opened, next.id, "fra", free))
        assertEquals("fr", playing.language)
        assertTrue(playing.requireDecodedMain)
        assertFalse(playing.mayUseOtherMain)
        assertEquals("en", access.carriedLanguage(access, opened.copy(inheritedAudioIntent = playing)))
        assertNull(access.playingAudio(access, opened, first.id, "fr", free))
        assertNull(access.playingAudio(access, opened, next.id, null, free))
        assertNull(access.playingAudio(access, opened, next.id, "fr", free.copy(preferredAudioOnly = true)))
        for (stale in listOf(access.copy(profile = Any()), access.copy(credentialRevision = 8L),
            access.copy(audioRevision = 4L), access.copy(language = "fr")))
            assertNull(access.playingAudio(stale, opened, next.id, "fr", free))
        val proof = requireNotNull(WatchedRelease.capture(offered, opened, 2160, playing.language, 2L))
        fun alternate(key: String) = offered.copy(id = key, nativePlaybackToken = key, url = offered.url + "?sig=" + key)
        fun choose(vararg rows: StreamSource) = proof.eligible(listOf(group(*rows)), null, 2L, releases,
            playingCopy = true) { false }.flatMap { it.streams }
        val a = alternate("a")
        val b = alternate("b")
        assertEquals(listOf(a), choose(a, b))
        assertEquals(listOf(b), choose(a.copy(description = "Audio: English"), b))
        assertEquals(listOf(b), choose(a.copy(videoHash = "b".repeat(16)), b))
        assertTrue(choose(a, a.copy(url = b.url)).isEmpty())
        assertTrue(choose(a.copy(sourceInstallation = SourceInstallation())).isEmpty())
        assertTrue(choose(a.copy(url = a.url + "&episode=7")).isEmpty())
    }

    @Test fun anExactReopenRetainsOnlyTheCurrentOneOffMainTrackAllowance() {
        val access = AutomaticAccess(Any(), 3L, "en", 7L)
        val english = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true)
        val previous = english.copy(allowOtherMain = true)
        val current = access.reopening(access, previous, english, false)
        assertEquals(previous, current)
        assertEquals(previous, access.reopening(access, previous, previous, false))
        assertEquals(english, access.reopening(access, previous, previous, true))
        assertEquals(english, access.reopening(access, null, english, false))
        val changed = english.copy(language = "ja")
        assertEquals(changed, access.reopening(access, previous, changed, false))
        val commentary = english.copy(role = PlaybackAudioIntent.Role.COMMENTARY)
        assertEquals(commentary, access.reopening(access, previous, commentary, false))
        for (stale in listOf(access.copy(profile = Any()), access.copy(credentialRevision = 8L),
            access.copy(audioRevision = 4L), access.copy(language = "fr"))) {
            assertEquals(english, access.reopening(stale, previous, previous, false))
        }
        val context = PlaybackContext(PlaybackContext.Owner("viewer", true), detail.id, next.id, detail.type.id, 1, 2,
            "Series", null, PlaybackContext.Provenance(null, null, false, null, null), 7L)
        val groupTag = "provider|2160p|WEB-DL|French"
        for (offered in listOf(direct(2, "2160p.WEB-DL.French"), direct(2).copy(description = "Audio: French"),
            direct(2).copy(bingeGroup = groupTag), direct(2, "2160p.WEB-DL.French").copy(bingeGroup = groupTag),
            direct(2, "2160p.WEB-DL.French", badge = "[RD+] 4K English"))) {
            val opened = video.copy(url = offered.url!!, watchPartyVideoId = next.id, inheritedAudioIntent = previous,
                playbackContext = context)
            val proof = requireNotNull(WatchedRelease.capture(offered, opened, 2160, "en", 2L))
            val unbound = requireNotNull(WatchedRelease.capture(offered, opened.copy(playbackContext = null), 2160, "en", 2L))
            assertTrue(unbound.eligible(listOf(group(offered)), null, 2L, releases, reopening = current) { false }.isEmpty())
            fun retry(intent: PlaybackAudioIntent?, row: StreamSource = offered, failed: Boolean = false) =
                proof.eligible(listOf(group(row)), null, 2L, releases, reopening = intent) { failed }.flatMap { it.streams }
            assertEquals(listOf(offered), retry(current))
            for (denied in listOf(null, english, previous.copy(language = "ja"),
                previous.copy(requireDecodedMain = false), previous.copy(role = PlaybackAudioIntent.Role.COMMENTARY))) {
                assertTrue(retry(denied).isEmpty())
            }
            assertTrue(retry(current, failed = true).isEmpty())
            for (bad in listOf(offered.copy(sourceInstallation = SourceInstallation()), offered.copy(url = offered.url + "?episode=3"),
                offered.copy(nativePlaybackToken = "another"), offered.copy(filename = direct(3).filename)))
                assertTrue(retry(current, bad).isEmpty())
        }
    }

    @Test fun aLanguageListCanNameTheWantedTrackOrOnlyOfferAnotherMainTrack() {
        val problems = mutableSetOf<String>()
        val groupBase = "provider|2160p|WEB-DL"
        fun member(n: Int, key: String, names: String?) = direct(n).let { file ->
            file.copy(id = key, nativePlaybackToken = key, bingeGroup = groupBase + if (names == null) "" else "|$names",
                url = "https://media.invalid/d/$key/" + file.filename)
        }
        val origin = member(1, "a", "English")
        val blank = member(2, "b", null)
        val known = member(2, "c", "English")
        val mixed = member(2, "d", "MULTi")
        val main = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true, allowOtherMain = true)
        val live = EpisodePlaybackAccess(mainAudio = main)
        val proof = requireNotNull(WatchedRelease.capture(origin, video.copy(url = origin.url!!), 2160, "en", 2L))
        for (pick in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
            val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
            fun select(vararg rows: StreamSource, from: WatchedRelease = proof, open: EpisodePlaybackAccess? = live,
                       dead: Set<StreamSource> = emptySet()): List<StreamSource> {
                val raw = listOf(group(*rows))
                return from.freshEpisode(raw, StreamRanking.applyUserFilters(raw, reading), detail, next,
                    reading, false, releases, pick, open) { it in dead }.flatMap { it.streams }
            }
            for (label in listOf("Multi|French", "French & MULTi", "DUAL Audio / French", "Dual|Hungarian",
                "Hungarian+French|MULTi", "French|German|Multi Audio")) {
                val possible = member(2, "mixed", label)
                val prior = member(1, "a", label)
                val watched = WatchedRelease.capture(prior, video.copy(url = prior.url!!), 2160, "en", 2L)
                if (watched == null || select(known, from = watched) != listOf(known) ||
                    select(possible) != listOf(possible) || select(possible, known).firstOrNull() != known ||
                    !proof.permitsRetryAudio(possible, next.title, reading, main) ||
                    WatchedRelease.reportedLanguage(possible) != null) problems += "uncertain $label $only"
                val french = direct(2, "2160p.WEB-DL.French").copy(bingeGroup = possible.bingeGroup)
                if (only && (select(french).isNotEmpty() || proof.permitsRetryAudio(french, next.title, reading, main)))
                    problems += "foreign member $label"
                if (select(possible.copy(description = "S01E03")).isNotEmpty() ||
                    select(possible.copy(bingeGroup = possible.bingeGroup + "|OtherTeam")).isNotEmpty())
                    problems += "identity $label"
            }
            for (separator in listOf("|", ", ", " / ", "+", " & ")) {
                val different = member(2, "e", "Hungarian" + separator + "French")
                val available = member(2, "f", "French" + separator + "English")
                val listed = member(2, "g", "French" + separator + "German")
                val fallback = listOfNotNull(different.takeUnless { only })
                if (select(different) != fallback) problems += "last resort $separator $only"
                if (select(listed) != listOfNotNull(listed.takeUnless { only })) problems += "list $separator $only"
                if (select(different, blank, available) != listOf(available, blank) + fallback)
                    problems += "matching $separator $only"
                if (select(different, mixed).firstOrNull() != mixed) problems += "mixed $separator $only"
                if (select(different, known, dead = setOf(known)) != fallback) problems += "failed $separator $only"
                if (select(different, open = null).isNotEmpty()) problems += "read ahead $separator"
                if (proof.permitsRetryAudio(listed, next.title, reading, main) == only) problems += "retry $separator $only"
                if (!proof.permitsRetryAudio(available, next.title, reading, main)) problems += "matching retry $separator"
                if (!WatchedRelease.sameLanguageEdition(known, different)) problems += "retry family $separator"
                if (WatchedRelease.reportedLanguage(listed) != null) problems += "invented language $separator"
                val before = member(1, "a", "French" + separator + "English")
                val prior = WatchedRelease.capture(before, video.copy(url = before.url!!), 2160, "en", 2L)
                if (prior == null || select(known, from = prior) != listOf(known)) problems += "reverse $separator"
                val multi = member(1, "a", "French" + separator + "German")
                for (heard in listOf(null, "en")) {
                    val mounted = WatchedRelease.capture(multi, video.copy(url = multi.url!!), 2160, heard, 2L)
                    if (mounted == null || select(listed, known, from = mounted).firstOrNull() != known ||
                        select(listed, from = mounted) != listOfNotNull(listed.takeUnless { only }))
                        problems += "watched list $separator $heard $only"
                }
                val heardFrench = requireNotNull(WatchedRelease.capture(multi, video.copy(url = multi.url!!), 2160, "fr", 2L))
                val french = main.copy(language = "fr")
                val playing = EpisodePlaybackAccess(mainAudio = french)
                if (select(listed, from = heardFrench, open = playing).isEmpty() != only ||
                    heardFrench.permitsRetryAudio(listed, next.title, reading, french) == only ||
                    select(available, from = heardFrench, open = playing) != listOf(available))
                    problems += "current language filter $separator $only"
                val conflict = multi.copy(description = "Audio: English")
                if (WatchedRelease.capture(conflict, video.copy(url = multi.url), 2160, "en", 2L)?.verifiedEpisodeGroup == true)
                    problems += "contradictory fields $separator"
                val inherited = video.copy(url = different.url!!, inheritedAudioIntent = main, watchPartyVideoId = next.id)
                val again = WatchedRelease.capture(different, inherited, 2160, "en", 2L)
                if (again?.language != "en") problems += "carry $separator"
                for (wrong in listOf(different.copy(description = "Audio: English"),
                    different.copy(filename = direct(3).filename), different.copy(sourceInstallation = SourceInstallation()),
                    different.copy(bingeGroup = "other|2160p|WEB-DL|French" + separator + "German"),
                    different.copy(bingeGroup = groupBase + "|English" + separator + "OtherTeam"),
                    different.copy(bingeGroup = groupBase + "|English" + separator + "Audio: French"),
                    different.copy(bingeGroup = groupBase + "|English" + separator + "German" + separator))) {
                    if (select(wrong).isNotEmpty()) problems += "identity or contradiction $separator"
                }
            }
        }
        assertTrue(problems.toString(), problems.isEmpty())
    }

    @Test fun seriesAndEpisodeTitlesCannotSupplyOrVetoAnAudioLanguage() {
        val problems = mutableSetOf<String>()
        val base = "provider|2160p|WEB-DL"
        val dan = detail.copy(name = "DAN DA DAN")
        val from = direct(1, series = "DAN.DA.DAN").copy(bingeGroup = base)
        val blank = direct(2, series = "DAN.DA.DAN").copy(bingeGroup = base)
        val listed = blank.copy(id = "listed", nativePlaybackToken = "listed", bingeGroup = "$base|French / Danish",
            url = "https://media.invalid/d/" + blank.filename)
        val mounted = requireNotNull(WatchedRelease.capture(from, video.copy(url = from.url!!), 2160, "da", 2L))
        val options = listOf(group(blank, listed))
        val access = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("da", PlaybackAudioIntent.Role.MAIN))
        assertSame(listed, mounted.freshEpisode(options, options, dan, next, prefs, false, releases, open = access) { false }
            .flatMap { it.streams }.firstOrNull())
        for ((name, memberName) in listOf("DAN DA DAN" to "DAN DA DAN", "DAN DA DAN" to "Dandadan",
            "German Crime Story" to "German Crime Story", "The Spanish Princess" to "The Spanish Princess",
            "The Turkish Detective" to "The Turkish Detective", "Turkish Detective" to "The Turkish Detective")) {
            for (episodeName in listOf(false, true)) for (active in listOf(false, true)) {
                val display = if (episodeName) "Test Series" else name
                val series = if (episodeName) "Test Series" else memberName
                val wanted = if (episodeName) next.copy(title = name) else next
                val show = detail.copy(name = display, videos = listOf(first, wanted))
                val marker = name.replace(' ', '.')
                fun file(n: Int, key: String, heading: String, team: String = "-Group"): StreamSource {
                    val tags = if (episodeName && n == 2) "$marker.2160p.WEB-DL" else "2160p.WEB-DL"
                    val row = direct(n, tags, series = series.replace(' ', '.'), team = team)
                    return row.copy(id = key, nativePlaybackToken = key,
                        description = if (heading.isEmpty()) row.filename else "$heading\n" + row.filename)
                }
                for (head in listOf("$name S01", "$name Season 1", name)) {
                    if (episodeName && head != name) continue
                    val origin = file(1, "a", if (active && !episodeName) head else "")
                    val heading = if (episodeName) "S01E02 - $name" else head
                    val target = file(2, "b", heading)
                    val other = file(2, "c", "", "-Other")
                    for (lang in listOf("en", "ja")) for (only in listOf(false, true)) {
                        val proof = WatchedRelease.capture(origin, video.copy(url = origin.url!!), 2160, lang, 2L)
                        if (proof == null) { problems += "capture $head"; continue }
                        val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf(lang))
                        val live = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent(lang, PlaybackAudioIntent.Role.MAIN))
                        for (pick in listOf(null, ManualEpisodeTarget(wanted) { true })) {
                            fun select(vararg rows: StreamSource): List<StreamSource> {
                                val raw = listOf(group(*rows))
                                return proof.freshEpisode(raw, StreamRanking.applyUserFilters(raw, reading), show,
                                    wanted, reading, false, releases, pick, live) { false }.flatMap { it.streams }
                            }
                            if (select(other, target).firstOrNull() != target || select(target) != listOf(target))
                                problems += "title $heading $only"
                            if (!episodeName && name != memberName) {
                                for (bad in listOf("$name S02", "$name UK S01", "Another Series S01")) {
                                    if (select(file(2, "d", bad)).isNotEmpty()) problems += "mismatch $bad"
                                }
                            }
                            if (only) {
                                for (tag in listOf(" | Danish", "\nAudio: Danish", " | 🇫🇷")) {
                                    if (select(file(2, "d", heading + tag)).isNotEmpty()) problems += "conflict $heading $tag"
                                }
                            }
                        }
                    }
                }
            }
        }
        assertTrue(problems.toString(), problems.isEmpty())
    }

    @Test fun aKnownDifferentLanguageComesAfterAllViableCopiesOnlyAtActualHandoff() {
        val missed = mutableSetOf<String>()
        val main = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN)
        val live = EpisodePlaybackAccess(mainAudio = main)
        for (pick in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
            val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
            fun choose(from: StreamSource, vararg rows: StreamSource, open: EpisodePlaybackAccess? = live,
                       failed: Set<StreamSource> = emptySet()): List<StreamSource> {
                val proof = requireNotNull(WatchedRelease.capture(from, video.copy(url = from.url!!), 2160, "en", 2L))
                val groups = listOf(group(*rows))
                return proof.freshEpisode(groups, groups, detail, next, reading, false, releases, pick, open) {
                    it in failed
                }.flatMap { it.streams }
            }
            fun file(tags: String, key: String, team: String = "-Group") = direct(2, "2160p.WEB-DL$tags", team = team).let {
                it.copy(id = key, nativePlaybackToken = key, url = "https://media.invalid/$key/" + it.filename)
            }
            val from = direct(1, "2160p.WEB-DL.English")
            val spoken = file(".English", "spoken")
            val blank = file("", "blank")
            val mixed = file(".MULTi", "mixed")
            val sibling = file("", "sibling", "-Others")
            for ((i, other) in listOf(file(".FRENCH", "different"), file(".Italian", "different"),
                file("", "different").copy(description = "Audio: Japanese"), file("", "different").copy(description = "🇫🇷"),
                file("", "different").copy(description = "German"), file("", "different").copy(description = "French only"),
                file("", "different").copy(description = "French Audio"), file("", "different").copy(description = "German.Dubbed")).withIndex()) {
                val fallback = listOfNotNull(other.takeUnless { only })
                if (choose(from, other) != fallback) missed.add("sole $i $only")
                if (choose(from, other, mixed, spoken, blank, sibling) != listOf(spoken, mixed, blank) + fallback)
                    missed.add("order $i $only")
                if (choose(from, other, blank, sibling) != listOf(blank, sibling) + fallback)
                    missed.add("sibling first $i $only")
                if (choose(from, other, spoken, blank, failed = setOf(spoken, blank)) != fallback)
                    missed.add("retry $i $only")
                for (access in listOf(null, EpisodePlaybackAccess(), EpisodePlaybackAccess(mainAudio =
                    main.copy(role = PlaybackAudioIntent.Role.COMMENTARY)))) assertTrue(choose(from, other, open = access).isEmpty())
                for (bad in listOf(other.copy(sourceInstallation = SourceInstallation()), other.copy(bingeGroup = "different"),
                    other.copy(filename = direct(3).filename), other.copy(url = from.url), other.copy(quality = "720p"),
                    other.copy(requestHeaders = mapOf("Cookie" to "fixture")), other.copy(url = other.url + "?episode=5")))
                    assertTrue(choose(from, bad).isEmpty())
            }
            val prefix = "aggregate.example.org|2160p|WEB-DL|"
            val first = from.copy(bingeGroup = prefix + "English")
            val last = file(".FRENCH", "fr").copy(bingeGroup = prefix + "French")
            val preferred = blank.copy(bingeGroup = first.bingeGroup)
            if (choose(first, last, preferred) != listOfNotNull(preferred, last.takeUnless { only })) missed.add("suffix $only")
            for (bad in listOf(last.copy(filename = direct(3).filename),
                file(".FRENCH", "fr", "-Others").copy(bingeGroup = last.bingeGroup),
                last.copy(bingeGroup = prefix + "Italian"), last.copy(bingeGroup = "other|2160p|WEB-DL|French")))
                assertTrue(choose(first, bad).isEmpty())
        }
        assertTrue(missed.toString(), missed.isEmpty())
    }

    @Test fun aOneOffDifferentTrackDoesNotReplaceThePreferredLanguageOrLoosenRetryIdentity() {
        val preferred = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true, allowOtherMain = true)
        val current = AutomaticAccess(Any(), 1, "en", 2)
        val prefix = "aggregate.example.org|2160p|WEB-DL|"
        fun delivery(n: Int, word: String, team: String = "-Group") = direct(n, "2160p.WEB-DL.$word", team = team).let {
            it.copy(bingeGroup = prefix + word, nativePlaybackToken = "$word-$n")
        }
        val en = delivery(2, "English")
        val fr = delivery(2, "French")
        val video = video.copy(url = fr.url!!, watchPartyVideoId = next.id, inheritedAudioIntent = preferred)
        assertEquals("en", current.carriedLanguage(current, video))
        for (changed in listOf(current.copy(profile = Any()), current.copy(audioRevision = 3), current.copy(language = "fr"),
            current.copy(credentialRevision = 4))) assertNull(current.carriedLanguage(changed, video))
        assertNull(current.carriedLanguage(current, video.copy(inheritedAudioIntent = preferred.copy(allowOtherMain = false))))
        val proof = requireNotNull(WatchedRelease.capture(fr, video, 2160, "en", 2L))
        val third = Episode("series:1:3", "Third", 1, 3)
        val expected = delivery(3, "English")
        val other = delivery(3, "French")
        val rows = listOf(group(other, expected))
        val verified = proof.freshEpisode(rows, rows, detail.copy(videos = listOf(first, next, third)), third, prefs, false,
            releases, open = EpisodePlaybackAccess(mainAudio = preferred)) { false }
        assertEquals(listOf(expected, other), verified.flatMap { it.streams })
        val batch = EpisodeDeliveries("batch", listOf(en, fr))
        val visible = listOf(group(en, fr))
        assertTrue(batch.next(en, "other", visible) { false }.isEmpty())
        assertTrue(batch.next(en, "batch", visible) { true }.isEmpty())
        assertTrue(batch.next(fr, "batch", visible) { false }.isEmpty())
        assertEquals(listOf(fr), batch.next(en, "batch", visible) { false }.flatMap { it.streams })
        for (bad in listOf(delivery(3, "French"), delivery(2, "French", "-Other"), fr.copy(sourceInstallation = SourceInstallation()),
            fr.copy(bingeGroup = "another|2160p|WEB-DL|French"), fr.copy(url = "https://other.invalid/x")))
            assertFalse(EpisodeDeliveries("batch", listOf(en, bad)).continues(en, bad, "batch"))
    }

    @Test fun aDisplayCopyCanVaryOnlyBesideTheExactNamedEpisodeDelivery() {
        val before = first.copy(title = "Episode 1")
        val target = next.copy(title = "Episode 2")
        for (style in 0..4) {
            fun row(n: Int): StreamSource {
                val file = direct(n, series = "Example")
                val member = requireNotNull(file.filename)
                val echo = when (style) {
                    0 -> member.substringBeforeLast('.').replace('.', ' ') + ".mkv"
                    1 -> "[www.site.org] $member"
                    2 -> member.replace(".mkv", "[site.org].mkv")
                    3 -> member.replace(".mkv", ".mp4")
                    else -> member.replace(".2160p", ".Arrival.2160p")
                }
                return file.copy(description = "$echo\n3 GB")
            }
            val watching = row(1)
            val good = row(2)
            val echo = requireNotNull(good.description)
            for (manual in listOf(false, true)) for (only in listOf(false, true)) {
                fun choose(candidate: StreamSource, episode: Episode = target) = fresh(candidate, source = watching,
                    selected = episode, meta = detail.copy(name = "Example", videos = listOf(before, episode)),
                    picked = if (manual) ManualEpisodeTarget(episode) { true } else null,
                    reading = prefs.copy(preferredAudioOnly = only))
                assertEquals("style $style", listOf(good), choose(good))
                assertEquals(listOf(good), choose(good, target.copy(title = "Arrival")))
                for (wrong in listOf(echo.replace("S01E02", "S01E03"), echo.replace("S01E02", "S02E02"),
                    echo.replace("Example", "Other"), echo.replace("2160p", "1080p"), echo.replace("-Group", "-Other"),
                    echo.replace("WEB-DL", "BluRay.REMUX"), echo.replace("2160p", "Trailer.2160p"),
                    "[S01E03.org] $echo", "$echo\n" + watching.filename, "$echo\n" + good.filename)) {
                    assertTrue("style $style $wrong", choose(good.copy(description = wrong)).isEmpty())
                }
                assertTrue(choose(good.copy(url = "https://media.invalid/other")).isEmpty())
                if (style == 4) assertTrue(choose(good, target.copy(title = "Departure")).isEmpty())
            }
        }
    }

    @Test fun repeatedEpisodeLabelsCanAgreeButCannotHideASecondOrdinal() {
        for (style in 0..4) {
            fun title(ep: Int) = "Example S01" + (if (style in listOf(1, 2, 4)) " " else "") + "E0$ep"
            fun row(ep: Int, heading: String = title(ep), file: Int = ep): StreamSource {
                val stream = direct(ep, series = "Example")
                val member = direct(file, series = "Example").filename
                val description = when (style) {
                    0, 2 -> "$heading\n$member\n3 GB"
                    1 -> "$heading\n$member"
                    else -> "🎬 $heading\n🎥 WEB-DL 🎞 HEVC\n📦 3 GB\n📄 $member"
                }
                return stream.copy(description = description)
            }
            val origin = row(1)
            val expected = row(2)
            for (spoken in listOf(null, "en")) for (only in listOf(false, true))
                for (tap in listOf(null, ManualEpisodeTarget(next) { true })) {
                    fun pick(candidate: StreamSource) = fresh(candidate, source = origin, language = spoken, picked = tap,
                        meta = detail.copy(name = "Example"), reading = prefs.copy(preferredAudioOnly = only))
                    assertEquals(listOf(expected), pick(expected))
                    val repeated = row(2, title(2) + " / 02")
                    assertEquals(listOf(repeated), pick(repeated))
                    for (wrong in listOf(row(2, title(3)), row(2, file = 3), row(3, title(2)),
                        row(2, title(3) + " / 02"),
                        row(2, title(2) + "/03"), row(2, title(2) + " / 03"), row(2, title(2) + "\\03")))
                        assertTrue("style $style", pick(wrong).isEmpty())
                }
        }
    }

    @Test fun aWrappedPerFileGroupNeedsBothNamedDeliveriesAndLiveEpisodeAuthority() {
        val voice = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN)
        for (addon in listOf("Provider", "AIOStreams")) for (namespace in listOf("torrentio", "comet|torbox")) {
            fun row(ep: Int, key: Int, audio: String, team: String = "-Group", grade: String = "2160p.WEB-DL") =
                direct(ep, grade + audio, team = team).let { file ->
                    file.copy(addon = addon, url = "https://cdn.example.org/d/$key/" + file.filename,
                        id = "$key", nativePlaybackToken = "$key", bingeGroup = "$namespace|" + "${key}a".repeat(20))
                }
            val source = row(1, 1, ".English")
            val different = row(2, 2, ".French")
            val neutral = row(2, 3, "")
            val wrongTeam = row(2, 2, ".French", team = "-Others")
            val mounted = video.copy(url = source.url!!)
            val proof = requireNotNull(WatchedRelease.capture(source, mounted, 2160, "en", 2L))
            assertTrue(proof.stableDirectGroup)
            assertTrue(WatchedRelease.observeEpisodeAudio(source))
            for (manual in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
                val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
                fun choose(vararg rows: StreamSource, live: Boolean = true): List<StreamSource> {
                    val raw = listOf(StreamGroup(addon, rows.toList(), "https://provider.example.org/configuration"))
                    val episode = if (live) EpisodePlaybackAccess(mainAudio = voice.takeUnless { only }) else null
                    return proof.freshEpisode(raw, StreamRanking.applyUserFilters(raw, reading), detail, next, reading,
                        false, releases, manual, episode) { false }.flatMap { it.streams }
                }
                val fallback = listOfNotNull(different.takeUnless { only })
                assertEquals(fallback, choose(different))
                assertEquals(listOf(neutral) + fallback, choose(different, neutral))
                assertTrue(choose(different, live = false).isEmpty())
                for (bad in listOf(wrongTeam, row(3, 4, ""), row(2, 4, "", grade = "1080p.WEB-DL"),
                    row(2, 4, "", grade = "2160p.BluRay.REMUX"), neutral.copy(title = "[AD+] 4K"),
                    neutral.copy(sourceInstallation = SourceInstallation()), neutral.copy(addon = "Other"),
                    neutral.copy(url = source.url), neutral.copy(requestHeaders = mapOf("Cookie" to "fixture")),
                    neutral.copy(bingeGroup = "other|" + "c".repeat(40)))) assertTrue(choose(bad).isEmpty())
                if (namespace == "torrentio") {
                    assertTrue(choose(neutral, live = false).isEmpty())
                    assertTrue(choose(neutral.copy(bingeGroup = source.bingeGroup)).isEmpty())
                    assertTrue(choose(neutral.copy(url = "https://cdn.example.org/d/3/opaque")).isEmpty())
                    assertTrue(choose(neutral.copy(url = neutral.url!!.replace("https:", "http:"))).isEmpty())
                    assertTrue(choose(neutral.copy(filename = null)).isEmpty())
                    assertNull(WatchedRelease.capture(source, mounted.copy(headers = mapOf("Cookie" to "fixture")),
                        2160, "en", 2L))
                }
            }
        }
    }

    @Test fun anAudioOnlyLockEnabledBeforeRetryMustRecheckTheRemainingVerifiedFiles() {
        val voice = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN, requireDecodedMain = true, allowOtherMain = true)
        val initial = direct(2, "2160p.WEB-DL.English")
        val video = video.copy(url = initial.url!!, watchPartyVideoId = next.id, inheritedAudioIntent = voice)
        val proof = requireNotNull(WatchedRelease.capture(initial, video, 2160, "en", 2L))
        val locked = prefs.copy(audioLanguages = listOf("en"), preferredAudioOnly = true)
        val free = locked.copy(preferredAudioOnly = false)
        for (label in listOf("🇫🇷", "Audio: Japanese", "German.Dubbed", "French only")) {
            val other = direct(2).copy(id = "other", nativePlaybackToken = "other", description = label)
            fun retry(reading: SourcePrefsSnapshot, row: StreamSource, intent: PlaybackAudioIntent = voice): List<StreamSource> {
                val groups = StreamRanking.applyUserFilters(listOf(group(initial, row)), reading)
                return EpisodeDeliveries("batch", listOf(initial, row)).next(initial, "batch", groups) {
                    !proof.permitsRetryAudio(it, next.title, reading, intent)
                }.flatMap { it.streams }
            }
            assertEquals(listOf(other), retry(free, other))
            assertTrue(label, retry(locked, other).isEmpty())
            assertTrue(label, retry(free, other, voice.copy(allowOtherMain = false)).isEmpty())
            for (ordinary in listOf(other.copy(description = null), other.copy(description = "MULTi"),
                other.copy(description = "Audio: English"))) assertEquals(listOf(ordinary), retry(locked, ordinary))
        }
    }

    @Test fun aCurrentHeldMainTrackOutranksAOneOffForeignDirectUpgradeWithoutCreatingAPeer() {
        val origin = direct(1, badge = "4K").copy(url = null, isTorrent = true, infoHash = "a".repeat(40), fileIdx = 0)
            .withDeclaredIndex(0)
        val mounted = video.copy(isTorrent = true, viaStreamingServer = true, url = "http://127.0.0.1:11470/${origin.infoHash}/0")
        val proof = requireNotNull(WatchedRelease.capture(origin, mounted, 2160, "en", 2L))
        val different = direct(2, "2160p.WEB-DL.FRENCH")
        val intent = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN)
        for (pick in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
            val prefs = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en"))
            for (tags in listOf("", ".English", ".MULTi")) {
                val cached = direct(2, "2160p.WEB-DL$tags", badge = "4K").copy(id = "held",
                    nativePlaybackToken = "held", url = null, isTorrent = true, infoHash = "b".repeat(40), fileIdx = 0)
                    .withDeclaredIndex(0)
                var current = true
                val open = EpisodePlaybackAccess(mainAudio = intent, held = { current && it === cached })
                fun select(vararg rows: StreamSource, access: EpisodePlaybackAccess = open): List<StreamSource> {
                    val groups = listOf(group(*rows))
                    return proof.freshEpisode(groups, groups, detail, next, prefs, false, releases, pick, access) { false }
                        .flatMap { it.streams }
                }
                val fallback = listOfNotNull(different.takeUnless { only })
                assertEquals(listOf(cached), select(cached))
                assertEquals(listOf(cached), select(different, cached))
                val instant = direct(2, "2160p.WEB-DL.English").copy(id = "instant", nativePlaybackToken = "instant")
                assertEquals(instant, select(different, cached, instant).first())
                assertNull(open.peerGrant(cached))
                current = false
                assertEquals(fallback, select(different, cached))
                assertTrue(select(cached).isEmpty())
                assertNull(open.peerGrant(cached))
                if (!only) {
                    val grant = EpisodePlaybackAccess(peerPlay = { true }, mainAudio = intent)
                    assertEquals(listOf(different), select(different, cached, access = grant))
                }
            }
        }
    }

    @Test fun anIsolatedLanguageOrFlagOutranksAHighBitrateCopyWithNoVoiceLabel() {
        val from = direct(1)
        fun delivery(text: String, key: String, sound: String) = direct(2, "2160p.WEB-DL.$sound").let { row ->
            row.copy(nativePlaybackToken = key, description = text,
                url = "https://media.invalid/api/v1/debrid/playback/a/$key/c/d/" + row.filename)
        }
        for ((language, flag) in listOf("en" to "🇬🇧", "es" to "🇪🇸", "it" to "🇮🇹", "ru" to "🇷🇺",
            "cs" to "🇨🇿", "tr" to "🇹🇷", "ja" to "🇯🇵", "hi" to "🇮🇳", "de" to "🇩🇪")) {
            val proof = requireNotNull(WatchedRelease.capture(from, video.copy(url = from.url!!), 2160, language, 2L))
            val foreign = delivery(if (language == "en") "Italian" else "English", "wrong", "TrueHD.Atmos")
            val name = java.util.Locale.forLanguageTag(language).getDisplayLanguage(java.util.Locale.ENGLISH)
            for (only in listOf(false, true)) for (tap in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun select(vararg rows: StreamSource): List<StreamSource> {
                    val groups = listOf(group(*rows))
                    val reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf(language))
                    return proof.freshEpisode(groups, groups, detail, next, reading, false, releases, tap,
                        EpisodePlaybackAccess()) { false }.flatMap { it.streams }
                }
                val neutral = delivery("Unknown", "plain", "TrueHD.Atmos")
                val mixed = delivery("MULTi", "mixed", "TrueHD.Atmos")
                for (text in listOf(name, flag)) {
                    val spoken = delivery(text, "spoken", "DDP5.1")
                    assertEquals("$language $text", listOf(spoken, neutral, mixed), select(foreign, neutral, mixed, spoken))
                }
                assertTrue(select(foreign).isEmpty())
                val subtitle = delivery("Subs: $name", "subs", "DDP5.1")
                assertEquals(neutral, select(neutral, subtitle).firstOrNull())
            }
        }
    }

    @Test fun theHeardTrackWinsWithinTheWatchedEditionWithoutMakingAnUnknownTrackUnusable() {
        for ((language, word) in listOf("en" to "English", "ja" to "Japanese", "tr" to "Turkish",
            "de" to "German", "hi" to "Hindi", "fr" to "French")) {
            val from = direct(1)
            val matched = direct(2, tags = "2160p.WEB-DL.$word").copy(nativePlaybackToken = "labelled")
            val unknown = direct(2)
            val multi = direct(2, tags = "2160p.WEB-DL.MULTi").copy(nativePlaybackToken = "multi")
            val recording = video.copy(url = from.url!!)
            val proof = requireNotNull(WatchedRelease.capture(from, recording, 2160, language, 2L))
            val prefs = prefs.copy(audioLanguages = listOf(language), preferredAudioOnly = true)
            fun choose(vararg candidates: StreamSource): List<StreamSource> {
                val groups = listOf(group(*candidates))
                return proof.freshEpisode(groups, groups, detail, next, prefs, false, releases, open = EpisodePlaybackAccess()) {
                    false
                }.flatMap { it.streams }
            }
            assertEquals(word, listOf(matched, unknown, multi), choose(unknown, multi, matched))
            assertEquals(word, listOf(multi, unknown), choose(multi, unknown))
            if (language == "en") {
                val both = direct(2, "2160p.WEB-DL.English+French").copy(nativePlaybackToken = "both")
                assertEquals(listOf(matched, both, unknown), choose(unknown, both, matched))
            }
        }
    }

    @Test fun noTrackLanguageCanUseAnExplicitLanguageOnBothEpisodeFiles() {
        for (word in listOf("Turkish", "German", "Hindi", "Japanese", "French")) {
            val source = direct(1, "2160p.WEB-DL.$word")
            val wanted = direct(2, "2160p.WEB-DL.$word")
            assertTrue(word, WatchedRelease.observeEpisodeAudio(source))
            for (tap in listOf(null, ManualEpisodeTarget(next) { true })) {
                assertEquals(word, listOf(wanted), fresh(wanted, source = source, language = null, current = false, picked = tap))
                assertTrue(fresh(direct(2, "2160p.WEB-DL.English"), source = source,
                    language = null, current = false, picked = tap).isEmpty())
            }
        }
    }

    @Test fun languageWordsInTheSeriesNameAreNotTrackClaims() {
        val origin = watched.copy(description = watched.description!!.replace("Test Series", "Russian Doll"))
        val row = candidate.copy(description = candidate.description!!.replace("Test Series", "Russian Doll"),
            url = "https://media.invalid/Russian.Doll.S01E02.2160p.mkv")
        val show = detail.copy(name = "Russian Doll")
        assertEquals(listOf(row), fresh(row, source = origin, meta = show))
        val labelled = row.copy(title = row.title + "\nRussian Doll")
        assertEquals(listOf(labelled), fresh(labelled, source = origin, meta = show))
        assertTrue(fresh(row.copy(quality = "Russian"), source = origin, meta = show).isEmpty())
        assertTrue(fresh(row.copy(url = "https://media.invalid/Russian.Doll.S01E02.Russian.2160p.mkv"),
            source = origin, meta = show).isEmpty())
    }

    @Test fun mixedTracksWithExplicitEnglishRemainEligibleButSeparateConflictsDoNot() {
        for (tag in listOf("Audio: English + French", "Audio: ENG, FRA", "English+French", "Japanese / English")) {
            val row = candidate.copy(title = candidate.title + "\n" + tag)
            assertEquals(tag, listOf(row), fresh(row, source = watched.copy(title = watched.title + "\n" + tag)))
            assertTrue(fresh(row.copy(quality = "French only")).isEmpty())
            assertTrue(fresh(row.copy(url = "https://media.invalid/Test.Series.S01E02.French.2160p.mkv")).isEmpty())
        }
        val mixed = candidate.copy(url = "https://media.invalid/Test.Series.S01E02.French+English.2160p.mkv")
        assertEquals(listOf(mixed), fresh(mixed))
        for (tag in listOf("English Subs + French", "French audio / English subtitles", "French only + English", "Dual Audio"))
            assertTrue(tag, fresh(candidate.copy(title = candidate.title + "\n" + tag)).isEmpty())
    }

    @Test fun onlyTheCurrentMainDecoderMayOverrideTheFirstPreference() {
        for ((tag, language) in listOf("eng" to "en", "jpn" to "ja", "tur" to "tr")) {
            val track = PlayerTrack(1, "Main", tag, selected = true, channels = 2, fileAudio = true)
            val frame = PlayerState(startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
                metadata = PlaybackMetadata(audioSelected = true, audioTrackId = 1, audioLanguage = language,
                    audioCodec = "audio/aac", audioChannels = 2), audioTracks = listOf(track), seekLoad = 2L)
            var state = frame
            val receipt = EpisodeAudioReceipt(video)
            receipt.attach { state }
            assertNull(receipt.heardLanguage(video))
            receipt.observe(frame)
            assertEquals(language, receipt.heardLanguage(video))
            assertEquals(language == "en", receipt.acceptsCurrent(video))
            assertNull(receipt.heardLanguage(video.copy(mountIdentity = Any())))
            state = frame.copy(metadata = PlaybackMetadata(), hasEnded = true, audioTracks = emptyList())
            assertEquals(language, receipt.heardLanguage(video))
            for (bad in listOf(frame.copy(seekRevision = 3), frame.copy(seekPending = true),
                frame.copy(audioTracks = listOf(track.copy(title = "Commentary"))),
                frame.copy(metadata = frame.metadata.copy(audioLanguage = "fr")),
                frame.copy(audioTracks = listOf(track.copy(fileAudio = false))))) {
                state = bad
                assertNull(receipt.heardLanguage(video))
            }
            state = frame
            receipt.detach()
            assertNull(receipt.heardLanguage(video))
        }
    }

    @Test fun anEngineChangeKeepsTheHeardVoiceOnlyForTheSamePlayingFileRepair() {
        val track = PlayerTrack(1, "Main", "eng", selected = true, channels = 2, fileAudio = true)
        val frame = PlayerState(startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            metadata = PlaybackMetadata(audioSelected = true, audioTrackId = 1, audioLanguage = "en",
                audioCodec = "audio/aac", audioChannels = 2), audioTracks = listOf(track), seekLoad = 2L)
        val swap = frame.copy(engineFallbackReason = com.vortx.android.player.EngineFallbackReason.AUDIO_OUTPUT_FAILED)
        val failed = PlayerState(seekLoad = 1L, hasError = true)
        var state = frame
        fun handoff(outgoing: PlayerState): EpisodeAudioReceipt {
            val receipt = EpisodeAudioReceipt(video)
            receipt.attach { state }
            receipt.observe(frame)
            state = outgoing
            receipt.beforeEngineFallback()
            receipt.detach()
            assertNull(receipt.repairLanguage(video))
            state = failed
            receipt.attach { state }
            return receipt
        }
        for (old in listOf(frame, swap.copy(seekLoad = 9L), swap.copy(seekPending = true),
            swap.copy(metadata = frame.metadata.copy(audioLanguage = "ja")))) {
            assertNull(handoff(old).repairLanguage(video))
        }
        val receipt = handoff(swap)
        assertEquals("en", receipt.repairLanguage(video))
        assertNull(receipt.heardLanguage(video))
        assertFalse(receipt.acceptsCurrent(video))
        assertNull(receipt.repairLanguage(video.copy(mountIdentity = Any())))
        assertNull(receipt.repairLanguage(video.copy(watchPartyVideoId = next.id)))
        assertNull(receipt.repairLanguage(video.copy(url = video.url + "/other")))
        state = failed.copy(audioTracks = listOf(track.copy(lang = "deu")))
        assertNull(receipt.repairLanguage(video))
        state = failed
        receipt.clear()
        assertNull(receipt.repairLanguage(video))
        val again = handoff(swap)
        state = frame.copy(seekLoad = 1L, audioTracks = listOf(track.copy(lang = "fra")),
            metadata = frame.metadata.copy(audioLanguage = "fr"))
        again.observe(state)
        assertEquals("fr", again.repairLanguage(video))
        assertEquals("fr", again.heardLanguage(video))
        state = failed
        assertEquals("fr", again.repairLanguage(video))
    }

    @Test fun livePresentationCanPrepareButCannotTransferToAnotherDecoderOrTrack() {
        val track = PlayerTrack(1, "Main", "eng", selected = true, channels = 2, fileAudio = true)
        val frame = PlayerState(startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            metadata = PlaybackMetadata(audioSelected = true, audioTrackId = 1, audioLanguage = "en",
                audioCodec = "audio/aac", audioChannels = 2), audioTracks = listOf(track), seekLoad = 2L)
        var state: PlayerState? = frame
        val receipt = EpisodeAudioReceipt(video)
        val live = receipt::acceptsCurrent
        receipt.attach { state }
        assertFalse(live(video))
        receipt.observe(frame)
        assertTrue(live(video))
        assertFalse(live(video.copy(mountIdentity = Any())))
        val renewed = watched.copy(url = watched.url + "?token=renewed", nativePlaybackToken = "rotated")
        val remounted = video.copy(url = requireNotNull(renewed.url), mountIdentity = Any())
        assertFalse(live(remounted))
        val refreshed = EpisodeAudioReceipt(remounted)
        refreshed.attach { state }
        assertFalse(refreshed.acceptsCurrent(remounted))
        refreshed.observe(frame)
        val afterRefresh = requireNotNull(WatchedRelease.capture(renewed, remounted, 2160, "en", 2L,
            observedEnglish = refreshed.acceptsCurrent(remounted)))
        assertEquals(listOf(candidate), afterRefresh.freshEpisode(listOf(group(candidate)), listOf(group(candidate)),
            detail, next, prefs, refreshed.acceptsCurrent(remounted), releases) { false }.flatMap { it.streams })
        refreshed.detach()
        assertFalse(refreshed.acceptsCurrent(remounted))
        val proof = requireNotNull(WatchedRelease.capture(watched, video, 2160, "en", 2L, observedEnglish = live(video)))
        assertTrue(proof.observedOnly)
        assertTrue(proof.eligible(listOf(group(candidate)), next, 2L, releases) { false }.isEmpty())
        fun staged(vararg rows: StreamSource) = proof.freshEpisode(listOf(group(*rows)), listOf(group(candidate)),
            detail, next, prefs, live(video), releases) { false }.flatMap { it.streams }
        assertEquals(listOf(candidate), staged(candidate))
        assertTrue(staged(candidate, candidate.copy(nativePlaybackToken = "other")).isEmpty())
        state = frame.copy(audioTracks = listOf(track.copy(lang = "fra")))
        assertTrue(staged(candidate).isEmpty())
        state = frame.copy(seekLoad = 3L)
        assertTrue(staged(candidate).isEmpty())
        state = null
        assertTrue(staged(candidate).isEmpty())
        state = frame
        assertTrue(live(video))
        receipt.detach()
        assertTrue(staged(candidate).isEmpty())
    }

    @Test fun decoderEvidenceIsBoundToTheExactPlayedMount() {
        val selected = PlayerTrack(1, "Main", "eng", selected = true, channels = 2, fileAudio = true)
        val frame = PlayerState(startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            metadata = PlaybackMetadata(audioSelected = true, audioTrackId = 1, audioLanguage = "en",
                audioCodec = "audio/aac", audioChannels = 2), audioTracks = listOf(selected), hasEnded = true)
        val audio = EpisodeAudioReceipt(video)
        val playing = frame.copy(hasEnded = false, seekLoad = 2L)
        val eof = playing.copy(hasEnded = true, metadata = PlaybackMetadata())
        assertFalse(audio.accepts(video, eof))
        audio.observe(playing)
        assertTrue(audio.accepts(video, playing))
        // The decoder may clear only metadata one event before EOF.
        audio.observe(playing.copy(metadata = PlaybackMetadata()))
        assertTrue(audio.accepts(video, eof))
        assertTrue(audio.accepts(video, eof.copy(audioTracks = emptyList())))
        assertFalse(audio.accepts(video, eof.copy(hasEnded = false)))
        assertFalse(audio.accepts(video, eof.copy(seekLoad = 3L)))
        assertFalse(audio.accepts(video.copy(mountIdentity = Any()), eof))
        assertFalse(audio.accepts(video, eof.copy(audioTracks = listOf(selected.copy(lang = "fr")))))
        assertFalse(audio.accepts(video, eof.copy(audioTracks = listOf(selected.copy(id = 3)))))
        val error = playing.copy(hasError = true)
        audio.observe(error)
        assertTrue(audio.accepts(video, error))
        assertTrue(audio.accepts(video, error.copy(metadata = PlaybackMetadata(), audioTracks = emptyList())))
        assertFalse(audio.accepts(video, error.copy(seekRevision = 2)))
        assertFalse(audio.accepts(video, error.copy(seekPending = true)))
        assertFalse(audio.accepts(video, error.copy(seekLoad = 3)))
        assertFalse(audio.accepts(video, error.copy(metadata = error.metadata.copy(audioLanguage = "fr"))))
        audio.observe(playing.copy(audioTracks = emptyList()))
        assertFalse(audio.accepts(video, eof))
        assertTrue(frame.confirmedEpisodeEnglish(video, video))
        assertTrue(frame.copy(startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK).confirmedEpisodeEnglish(video, video))
        assertFalse(frame.confirmedEpisodeEnglish(video.copy(mountIdentity = Any()), video))
        assertFalse(frame.confirmedEpisodeEnglish(video.copy(watchPartyVideoId = next.id), video))
        for (bad in listOf(frame.copy(hasError = true), frame.copy(startupEvidence = PlaybackStartupEvidence.AWAITING),
            frame.copy(metadata = frame.metadata.copy(audioLanguage = "fr")), frame.copy(metadata = frame.metadata.copy(audioTrackId = 4)),
            frame.copy(audioTracks = listOf(selected.copy(fileAudio = false))), frame.copy(audioTracks = listOf(selected.copy(lang = "fra"))),
            frame.copy(audioTracks = listOf(selected, selected.copy(id = 2))))) assertFalse(bad.confirmedEpisodeEnglish(video, video))
    }
    @Test fun aRotatedDirectFileCanNameOnlyItsOwnEpisodeWithoutOpeningArbitrarySelectors() {
        val nextLink = candidate.copy(url = candidate.url + "?s=1&e=2&token=renewed&exp=4102444800")
        val seen = watched.copy(url = watched.url + "?season=1&episode=1&sig=prior&expires=1")
        assertEquals(listOf(nextLink), fresh(nextLink, source = seen))
        assertTrue(fresh(nextLink, source = seen.copy(url = watched.url + "?s=1&e=2")).isEmpty())
        for (query in listOf("season=1&episode=3", "s=1&e=2&e=2", "s=1&e=2&file=episode2", "s=1&e=2&expiry=1",
            "s=1&e=2&source=other", "s=1&e=2&token=a&Token=b", "s=1&e=2&token=a%26source%3Dother"))
            assertTrue(query, fresh(candidate.copy(url = candidate.url + "?" + query)).isEmpty())
    }


    @Test fun aNewFilenameCannotReuseOneTorrentPackIndexOrInventAMissingIndex() {
        val hash = "a".repeat(40)
        val failures = mutableSetOf<String>()
        for ((provider, badge) in listOf("torbox" to "[TB+]", "realdebrid" to "[RD+]")) {
            for (group in listOf("watched", "torrentio|$hash")) for (manual in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun member(n: Int, index: String, field: String = "null", id: String = hash): StreamSource {
                    val row = direct(n, badge = "$badge Torrentio\n2160p")
                    val folder = "https://provider.example.org/resolve/$provider/SYNTHETIC"
                    return row.copy(bingeGroup = group, url = "$folder/$id/$field/$index/" + row.filename)
                }
                fun choose(before: StreamSource, after: StreamSource) = fresh(after, source = before, picked = manual)
                for (field in listOf("null", "undefined", "123")) {
                    val before = member(1, "3", field)
                    val nextFile = member(2, "4", field)
                    if (choose(before, nextFile).firstOrNull() != nextFile) failures += "next $provider $field"
                    if (choose(before, nextFile.copy(fileIdx = 3)).isNotEmpty()) failures += "claim $provider $field"
                    if (choose(before.copy(fileIdx = 5), nextFile).isNotEmpty()) failures += "origin $provider $field"
                    for (index in listOf("3", "003", "null", "undefined", "not-an-index")) {
                        val invalid = member(2, index, field)
                        if (choose(before, invalid).isNotEmpty()) failures += "bad $provider $field $index"
                        if (choose(member(1, index, field), member(2, "3", field)).isNotEmpty())
                            failures += "mounted $provider $field $index"
                    }
                    if (choose(before, member(2, "3", field, hash.uppercase())).isNotEmpty())
                        failures += "case $provider $field"
                    if (group == "watched" && choose(before, member(2, "3", field, "b".repeat(40))).isEmpty())
                        failures += "changed $provider $field"
                }
            }
        }
        assertTrue(failures.toString(), failures.isEmpty())
    }

    @Test fun aMountedProviderCanRepeatTheSeriesSpellingOnItsNumberedFiles() {
        val access = EpisodePlaybackAccess(cloud = { it.isTorrent },
            mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN))
        val failures = mutableListOf<String>()
        for (news in listOf(false, true)) for ((catalogue, edition, credit) in listOf(
            Triple("Dr. Stone", "Dr.Stone.Science.Future", "-NTb"),
            Triple("The Office", "The.Office.US", "-NTb"),
            Triple("The Office", "The.Office.US", "")
        )) {
            val meta = detail.copy(name = catalogue)
            val context = PlaybackContext(PlaybackContext.Owner("p", true), meta.id, first.id, meta.type.id,
                1, 1, catalogue, null, PlaybackContext.Provenance(null, null, false, null, null), 8L)
            val mounted = video.copy(url = "https://media.invalid/one", playbackContext = context)
            fun row(n: Int, key: String, name: String = edition, team: String = credit) =
                direct(n, "2160p.AMZN.WEB-DL.DDP5.1", name, badge = "4K", team = team)
                    .copy(id = key, nativePlaybackToken = key, url = null, bingeGroup = null,
                        infoHash = if (news) null else key.repeat(40), isTorrent = !news,
                        nzbUrl = if (news) "https://news.invalid/item/$key.nzb" else null)
            val watched = row(1, "a")
            val nextFile = row(2, "b").copy(description = "$catalogue S01")
            val rival = row(2, "c", catalogue.replace(' ', '.'), "-FLUX")
            val proof = requireNotNull(WatchedRelease.capture(watched, mounted, 2160, "en", 1L))
            for (tap in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun choose(vararg files: StreamSource): List<StreamSource> {
                    val rows = listOf(group(*files))
                    return proof.freshEpisode(rows, rows, meta, next, prefs, false, releases, tap, access) { false }
                        .flatMap { it.streams }
                }
                val case = "$edition$credit news=$news pick=" + (tap != null)
                if (choose(rival, nextFile) != listOf(nextFile)) failures += case
                val advisory = nextFile.copy(description = "$catalogue S02")
                if (choose(advisory).isNotEmpty() != (edition == "The.Office.US" && credit.isNotEmpty()))
                    failures += "season heading $case"
                for ((i, other) in listOf(row(2, "d", "Different.Series"), row(3, "e"),
                    nextFile.copy(description = "A Different Series S01"), nextFile.copy(sourceInstallation = SourceInstallation()),
                    nextFile.copy(description = "$catalogue S02E02"), nextFile.copy(description = "$catalogue UK S01"),
                    row(2, "f", "The.Office.UK")).withIndex())
                    if (choose(other).isNotEmpty()) failures += "wrong $case $i"
            }
        }
        assertEquals(emptyList<String>(), failures)
    }

    @Test fun aBareFirstSeasonNumberSeparatesTitleWordsFromTheActualLanguageLabels() {
        val failures = mutableListOf<String>()
        for (name in listOf("Sono Bisque Doll wa Koi wo Suru", "Komi-san wa, Comyushou desu", "Oshi no Ko",
            "Boku no Hero Academia", "Kimi to Boku")) {
            val meta = detail.copy(name = name)
            fun row(n: Int, tags: String = ""): StreamSource {
                val file = "[SubsPlease] $name - 0$n (2160p$tags) [AB12CD3$n].mkv"
                return direct(n).copy(filename = file, url = episodeUrl(file))
            }
            val b = row(2)
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) for (only in listOf(false, true)) {
                fun choose(file: StreamSource) = fresh(file, source = row(1), meta = meta, language = "en",
                    current = false, picked = pick, reading = prefs.copy(preferredAudioOnly = only, audioLanguages = listOf("en")))
                val case = "$name strict=$only pick=" + (pick != null)
                if (choose(b) != listOf(b)) failures += case
                if (only && (choose(b.copy(description = "Audio: French")).isNotEmpty() ||
                        choose(row(2, " German")).isNotEmpty())) failures += "foreign $case"
            }
        }
        assertEquals(emptyList<String>(), failures)
    }

    @Test fun aBracketedCatalogueYearIsAnEditionEvenWithoutAnExtraReleaseDate() {
        val failures = mutableListOf<String>()
        for (name in listOf("Battlestar Galactica", "Severance")) {
            val meta = detail.copy(name = "$name (2003)", releaseInfo = null)
            val a = direct(1, series = name.replace(' ', '.'))
            val b = direct(2, series = name.replace(' ', '.'))
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) for (year in listOf(2002, 2003, 2004, 2005)) {
                val row = b.copy(description = "$name ($year) S01 2160p")
                val result = fresh(row, source = a, meta = meta, language = null, current = false, picked = pick)
                if (result != if (year != 2005) listOf(row) else emptyList()) failures += "$name $year"
            }
        }
        assertEquals(emptyList<String>(), failures)
    }

    @Test fun fansubHeadingsAndFirstSeasonBatchesStillRequireTheSelectedMember() {
        val stamp = "(1080p) [AB12CD34]"
        fun admits(heading: String, filename: String, season: Int): Boolean {
            val target = next.copy(id = "series:$season:2", season = season)
            val meta = detail.copy(videos = listOf(first.copy(id = "series:$season:1", season = season), target))
            val row = candidate.copy(title = "Add-on 1080p", description = "$heading\n$filename",
                filename = filename, bingeGroup = null, url = "https://media.invalid/play/two")
            return WatchedRelease.permitsPickedMember(row, meta, target)
        }
        val credit = "[Group] Test Series"
        val file = "$credit - S04E02 $stamp.mkv"
        assertTrue(admits("$credit S4 - 02 $stamp", file, 4))
        assertFalse(admits("$credit S4 - 03 $stamp", file, 4))
        assertFalse(admits("$credit S5 - 02 $stamp", file, 4))
        assertFalse(admits("[Group] Other Series S4 - 02 $stamp", file, 4))

        val single = "$credit - 02 $stamp.mkv"
        assertTrue(admits("$credit - 01 ~ 12 (1080p)", single, 1))
        assertFalse(admits("$credit - 03 ~ 12 (1080p)", single, 1))
        assertFalse(admits("[Group] Other Series - 01 ~ 12 (1080p)", single, 1))
        assertFalse(admits("$credit - 01 ~ 12 (1080p)", single, 2))
    }

    @Test fun manualPickOnAnAnonymousDeliveryUsesThePanelAndStillChecksTheMember() {
        val named = direct(1, team = "-NTb").copy(bingeGroup = null)
        val source = named.copy(url = "https://media.invalid/d/handout-1")
        val target = direct(2, team = "-NTb").copy(bingeGroup = null, url = "https://other.invalid/d/handout-2")
        assertTrue(WatchedRelease.supportsEpisodePick(named))
        assertTrue(WatchedRelease.supportsEpisodePick(source.copy(bingeGroup = "watched")))
        assertFalse(WatchedRelease.supportsEpisodePick(source))
        fun admitted(row: StreamSource) = WatchedRelease.permitsPickedMember(row, detail, next, source, first.id)
        assertTrue(admitted(target))
        assertFalse(admitted(target.copy(filename = source.filename)))
        assertFalse(admitted(target.copy(url = "https://other.invalid/d/handout-2?episode=9")))
    }

    @Test fun anonymousDeliveryNeedsTwoNumberedFilesFromTheSameMountedInstallation() {
        fun member(n: Int) = direct(n, team = "-FLUX").copy(bingeGroup = null,
            url = "https://media.invalid/d/handout-$n?sig=fixture$n&expires=2200000000")
        val source = member(1)
        val target = member(2)
        val live = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN))
        val mounted = video.copy(url = requireNotNull(source.url))
        val seen = requireNotNull(WatchedRelease.capture(source, mounted, 2160, "en", 1L))
        val unknown = requireNotNull(WatchedRelease.capture(source, mounted, 2160, null, 1L))
        val url = requireNotNull(target.url)
        val file = requireNotNull(target.filename)
        val invalid = listOf(
            target.copy(filename = null), target.copy(filename = source.filename),
            target.copy(filename = file.replace("Test.Series", "Other.Show")),
            target.copy(filename = file.replace("FLUX", "OTHER")),
            target.copy(filename = file.replace("2160p", "720p")),
            target.copy(filename = file.replace("E02", "E02E03")),
            target.copy(filename = file.replace(".mkv", ".srt")),
            target.copy(description = "S01E09"), target.copy(title = "Recap"),
            target.copy(requestHeaders = mapOf("X-Example" to "fixture")),
            target.copy(nativePlaybackToken = null), target.copy(sourceInstallation = SourceInstallation()),
            target.copy(url = source.url), target.copy(url = url.replace("handout-2", "handout-1")),
            target.copy(url = url.replace("media.", "other.")),
            target.copy(url = url.replace("/d/", "/changed/")),
            target.copy(url = url.replace("/d/", "/S01E09/")),
            target.copy(url = url.replace("handout-2", "S01E09")),
            target.copy(url = url.replace("https", "http")),
            target.copy(url = url.replace("media.invalid", "127.0.0.1")),
            target.copy(url = "$url&file=2"), target.copy(url = "$url&sig=new"),
            target.copy(url = "$url&episode=9"), target.copy(url = "$url&sub=en"), target.copy(url = "$url#other"),
        )
        for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
            fun offered(row: StreamSource, proof: WatchedRelease = seen, available: EpisodePlaybackAccess? = live,
                        reading: SourcePrefsSnapshot = prefs): List<StreamSource> {
                val rows = listOf(group(row))
                return proof.freshEpisode(rows, rows, detail, next, reading, false, releases, pick, available) { false }
                    .flatMap { it.streams }
            }
            assertEquals(listOf(target), offered(target))
            assertEquals(listOf(target), offered(target, unknown))
            val rotated = target.copy(url = url.replace("sig=", "Signature=").replace("expires=", "Expires="))
            assertEquals(listOf(rotated), offered(rotated))
            assertTrue(offered(rotated.copy(url = rotated.url + "&signature=other")).isEmpty())
            assertTrue(offered(target, available = null).isEmpty())
            assertTrue(offered(target, reading = prefs.copy(isKids = true)).isEmpty())
            invalid.forEachIndexed { index, bad -> assertTrue("variant $index", offered(bad).isEmpty()) }
        }
        val viewer = ContinueWatchingOwner("p", "slot", "account", true, 8L)
        val context = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, next.id, detail.type.id, 1, 2,
            detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), viewer.revision)
        val media = Playable(url, "4K", playbackContext = context)
        assertTrue(media.matchesDirectEpisode(target, next, detail, viewer))
        assertFalse(media.matchesDirectEpisode(target, next, detail, viewer.copy(profileId = "different")))
        assertFalse(media.copy(url = mounted.url).matchesDirectEpisode(target, next, detail, viewer))
    }

    @Test fun numberedReleasesSeparateSubtitleListsFromAudioAndHonourExplicitLanguageFilters() {
        val subs = " [Multiple Subtitle] [ENG][POR-BR][SPA-LA]"
        val live = EpisodePlaybackAccess(mainAudio = PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN))
        val only = prefs.copy(preferredAudioOnly = true, audioLanguages = listOf("en"))
        for (kind in listOf("subtitles", "credited", "news", "direct", "other subtitles")) {
            val news = kind == "news"
            fun member(n: Int): StreamSource {
                val release = "Test.Series.S01E0$n.2160p.WEB-DL.HEVC-FLUX"
                val name = when (kind) {
                    "subtitles" -> "$release$subs.mkv"
                    "credited" -> "[Erai-raws] Test Series S1 - 0$n [2160p][HEVC]$subs.mkv"
                    "other subtitles" -> "$release [MultiSub] [FRE][GER][SPA].mkv"
                    else -> release
                }
                val path = if (kind == "direct") "opaque-$n" else name
                return direct(n).copy(filename = name, url = if (news) null else episodeUrl(path),
                    nzbUrl = if (news) "https://news.invalid/item$n.nzb" else null)
            }
            val source = member(1)
            val target = member(2)
            val file = requireNotNull(target.filename)
            val context = PlaybackContext(PlaybackContext.Owner("p", true), detail.id, first.id, detail.type.id, 1, 1,
                detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), 8L)
            val mounted = video.copy(url = source.url ?: "https://media.invalid/playing", playbackContext = context)
            val proof = requireNotNull(WatchedRelease.capture(source, mounted, 2160, "en", 2L, observedEnglish = true))
            for (pick in listOf(null, ManualEpisodeTarget(next) { true })) {
                fun choose(row: StreamSource, reading: SourcePrefsSnapshot = prefs): List<StreamSource> {
                    val rows = listOf(group(row))
                    return proof.freshEpisode(rows, rows, detail, next, reading, true, releases, pick, live) { false }
                        .flatMap { it.streams }
                }
                val french = target.copy(description = "Audio: French")
                val english = target.copy(description = "Audio: English")
                assertEquals(kind, listOf(target), choose(target))
                if (kind == "direct") {
                    val rotated = target.copy(url = target.url!!.replace("media.invalid", "other.invalid"))
                    assertTrue(choose(rotated).isEmpty())
                }
                assertEquals(kind, listOf(english), choose(english, only))
                assertTrue(kind, choose(french, only).isEmpty())
                assertEquals(kind, listOf(french), choose(french))
                val invalid = listOf(target.copy(filename = source.filename), target.copy(filename = "$file.srt"),
                    target.copy(filename = "$file.nzb"), target.copy(filename = "$file.rar"),
                    target.copy(filename = file.replace("S01E02", "S01E04").replace("S1 - 02", "S1 - 04")),
                    target.copy(description = "Other show S01E03"), target.copy(sourceInstallation = SourceInstallation()))
                invalid.forEachIndexed { index, bad -> assertTrue("$kind variant $index", choose(bad).isEmpty()) }
            }
        }
    }
}
