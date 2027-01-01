package com.vortx.android.ui.viewmodel

import com.vortx.android.debrid.DebridService
import com.vortx.android.debrid.TorrentRoutePlan
import com.vortx.android.debrid.providerPlayIsCurrent
import com.vortx.android.engine.EpisodeAudioReceipt
import com.vortx.android.engine.EpisodePlaybackAccess
import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.WatchedRelease
import com.vortx.android.engine.requirePeerFallbackAllowed
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.MountedAudioVerdict
import com.vortx.android.player.PlaybackAudioIntent
import com.vortx.android.player.PlaybackMetadata
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerState
import com.vortx.android.player.PlayerTrack
import com.vortx.android.player.inheritedAudioDecision
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.usenet.AddonUsenetRoutes
import com.vortx.android.usenet.AddonUsenetSelection
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class EpisodePickAdmissionTest {
    private val target = Episode("show:1:5", "Friends", 1, 5)
    private val detail = MetaDetail("show", MediaType.SERIES, "Ghosts", videos = listOf(target))
    private val hash = "a".repeat(40)
    private val name = "Ghosts.S01E05.1080p.WEB-DL-Group.mkv"
    private var current = true
    private var installed = true
    private var revision = true
    private var planned = true
    private var peer = false
    private var epoch = 0
    private var planReads = 0
    private var configured = DebridService.entries.toList()
        set(value) {
            field = value
            epoch++
        }
    private val selection = AddonUsenetSelection("one", AddonUsenetRoutes(), { installed })
    private val row = StreamSource("row", "Fixture", "1080p", isTorrent = true,
        infoHash = hash, fileIdx = 2, filename = name, nativePlaybackToken = "published",
        sourceInstallation = SourceInstallation("one", selection))
    private val cloud = Playable("https://media.invalid/$name", "1080p")
    private val access = EpisodePlaybackAccess(peerPlay = { peer && current && revision && configured.isEmpty() })
    private fun pick(watchedPeer: Boolean = false) = EpisodePickAdmission(
        current = { current }, member = { WatchedRelease.permitsPickedMember(it, detail, target) },
        watchedPeer = watchedPeer, peerGrant = access::peerGrant, accountCurrent = { revision },
        plan = {
            planReads++
            val generation = epoch
            TorrentRoutePlan(configured, emptyMap(), configured, true, { null }, { planned && generation == epoch })
        },
    )
    private fun local(index: Int) = Playable("http://127.0.0.1:7654/$hash/$index", "1080p",
        viaStreamingServer = true, isTorrent = true)

    @Test fun displayedCacheStampConfirmsOnlyTheCurrentInstalledServiceAndHash() {
        val owner = com.vortx.android.debrid.DebridOwnerToken(com.vortx.android.debrid.DebridOwnerScope.SignedOutLocal, 1L)
        val shown = row.copy(accountConfirmedCacheRevision = 3L)
        for (provider in listOf(DebridService.TOR_BOX, DebridService.PREMIUMIZE, DebridService.ALL_DEBRID)) {
            val evidence = DebridCacheEvidence(owner, 2L, mapOf(hash to provider), emptySet(), eventRevision = 3L)
            val routes = EpisodeCloudRoutes {
                TorrentRoutePlan(listOf(provider), emptyMap(), emptyList(), true, { null }, { planned })
            }
            assertTrue(routes.confirms(shown, evidence))
            assertFalse(routes.confirms(row, evidence))
            assertFalse(routes.confirms(shown.copy(nativePlaybackToken = null), evidence))
            assertFalse(routes.confirms(shown.copy(infoHash = "b".repeat(40)), evidence))
            assertFalse(routes.confirms(shown, evidence.copy(eventRevision = 4L)))
            val another = evidence.copy(torrentServices = mapOf(hash to DebridService.REAL_DEBRID))
            assertFalse(routes.confirms(shown, another))
            assertTrue(routes.confirms(shown, another.copy(competing = mapOf(hash to setOf(provider, DebridService.REAL_DEBRID)))))
            installed = false
            assertFalse(routes.confirms(shown, evidence))
            installed = true
            planned = false
            assertFalse(routes.confirms(shown, evidence))
            planned = true
        }
    }

    @Test fun upNextReadsAnAlreadyCachedMemberOnlyOnItsCurrentInstalledRoute() {
        val cached = row.copy(title = "⚡ Cached 1080p").withDeclaredIndex(2)
        fun routes(service: DebridService) =
            TorrentRoutePlan(listOf(service), emptyMap(), emptyList(), true, { null }, { planned })
        for (service in listOf(DebridService.REAL_DEBRID, DebridService.ALL_DEBRID)) {
            val route = routes(service)
            val captured = requireNotNull(cached.heldUpNextPlan { assertEquals(hash, it); route })
            assertSame(route, captured)
            assertEquals(service, captured.service(hash, cached))
            planned = false
            assertFalse(captured.isCurrent())
            assertNull(cached.heldUpNextPlan { route })
            planned = true
            installed = false
            assertNull(cached.heldUpNextPlan { route })
            installed = true
        }
        assertNull(cached.heldUpNextPlan { null })
        assertNull(cached.heldUpNextPlan { routes(DebridService.TOR_BOX) })
        assertNull(cached.heldUpNextPlan { routes(DebridService.PREMIUMIZE) })
        for (bad in listOf(row, cached.copy(title = "⚡ Uncached"), cached.copy(infoHash = "broken"),
            cached.copy(sourceInstallation = null), cached.copy(nativePlaybackToken = ""),
            cached.copy(url = cloud.url), cached.copy(isTorrent = false))) {
            assertNull(bad.heldUpNextPlan { error("No provider lookup for this row") })
        }
    }

    @Test fun twoCloudMissesAllowOneAdmittedDirectSuccessorWithoutOverridingExplicitOrder() {
        val first = row.copy(title = "[RD+] 1080p")
        val second = first.copy(id = "second", infoHash = "b".repeat(40), nativePlaybackToken = "second")
        val third = second.copy(id = "third", infoHash = "c".repeat(40), nativePlaybackToken = "third")
        val direct = first.copy(id = "direct", isTorrent = false, infoHash = null, fileIdx = null, url = cloud.url)
        val prefix = listOf(first, second)
        val choices = prefix + direct
        assertEquals(choices, continueWatchingAttempts(choices, upNext = true, keepOrder = true))
        assertEquals(prefix, continueWatchingAttempts(choices, upNext = false, keepOrder = false))
        val more = prefix + third + direct + direct.copy(id = "extra")
        assertEquals(choices, continueWatchingAttempts(more, upNext = true, keepOrder = false))
        assertEquals(prefix, continueWatchingAttempts(more, upNext = true, keepOrder = true))
        assertEquals(prefix, continueWatchingAttempts(prefix + third, upNext = true, keepOrder = false))
        assertEquals(listOf(direct, first), continueWatchingAttempts(listOf(direct) + choices, true, false))
    }

    @Test fun onePlanPerLiveListStillChecksEveryInstallationAndEpoch() = runBlocking {
        val manual = pick()
        for (i in 1..48) {
            val candidate = row.copy(infoHash = i.toString(16).padStart(40, '0'))
            assertEquals(EpisodePickAdmission.Route.CLOUD, manual.route(candidate))
        }
        assertTrue(manual.resolveHash(row) { Result.success(cloud) }.isSuccess)
        assertTrue(manual.accepts(row, cloud))
        assertEquals(1, planReads)
        installed = false
        assertNull(manual.route(row))
        installed = true
        assertEquals(1, planReads)
        epoch++
        assertEquals(EpisodePickAdmission.Route.CLOUD, manual.route(row))
        assertEquals(2, planReads)
        configured = emptyList()
        assertFalse(manual.accepts(row, cloud))
        assertEquals(3, planReads)
        revision = false
        configured = DebridService.entries.toList()
        assertNull(manual.route(row))
        assertEquals(3, planReads)
    }

    @Test fun configuredServicesResolveOnlyUnderInstantTransportWithoutAProviderGrant() = runBlocking {
        val manual = pick()
        for (service in DebridService.entries) {
            configured = listOf(service)
            for (candidate in listOf(row, row.copy(fileIdx = null), row.copy(bingeGroup = "season"))) {
                assertEquals(EpisodePickAdmission.Route.CLOUD, manual.route(candidate))
                val result = manual.resolveHash(candidate) {
                    assertFalse(providerPlayIsCurrent())
                    assertTrue(runCatching { requirePeerFallbackAllowed() }.isFailure)
                    Result.success(cloud)
                }
                assertTrue(manual.accepts(candidate, result.getOrThrow()))
                assertFalse(manual.accepts(candidate, local(2)))
            }
        }
    }

    @Test fun staleOwnerInstallationOrPublicationClosesBothChecks() = runBlocking {
        val manual = pick()
        suspend fun denied(candidate: StreamSource) {
            assertNull(manual.route(candidate))
            assertTrue(manual.resolveHash(candidate) { error("Must not resolve") }.isFailure)
            assertFalse(manual.accepts(candidate, cloud))
        }
        assertNotNull(manual.route(row))
        for (bad in listOf(row.copy(fileIdx = -1), row.copy(infoHash = "broken"),
            row.copy(sourceInstallation = null), row.copy(nativePlaybackToken = null),
            row.copy(sourceInstallation = SourceInstallation("another", selection)),
            row.copy(sourceInstallation = SourceInstallation("one",
                AddonUsenetSelection("one", AddonUsenetRoutes.blocked, { true }))),
            row.copy(filename = "Other.Show.S01E05.mkv"), row.copy(filename = "Ghosts.S01E06.mkv"),
            row.copy(filename = "Ghosts.S01E05.Sample.mkv"))) denied(bad)
        current = false
        denied(row)
        current = true
        installed = false
        denied(row)
        installed = true
        planned = false
        denied(row)
        planned = true
        revision = false
        denied(row)
        revision = true
        configured = emptyList()
        denied(row)
    }

    @Test fun onlyLivePeerPicksCanUseTheExactLocalFileIndex() = runBlocking {
        configured = emptyList()
        val manual = pick(watchedPeer = true)
        assertNull(manual.route(row))
        peer = true
        assertNull(pick().route(row))
        assertNull(manual.route(row.copy(fileIdx = null)))
        for (index in listOf(0, 1, 2, 5, 6, 8, 12)) {
            val candidate = row.copy(fileIdx = index)
            val result = manual.resolveHash(candidate) {
                assertTrue(providerPlayIsCurrent())
                requirePeerFallbackAllowed()
                Result.success(local(index))
            }
            assertTrue(manual.accepts(candidate, result.getOrThrow()))
        }
        val url = local(2).url
        for (bad in listOf(url + "?file=6", url + "#id", url.replace(hash, "b".repeat(40)),
            url.replace("127.0.0.1", "other.invalid"), url.replace("127.0.0.1", "user@127.0.0.1"),
            url.replace("http:", "https:"), local(5).url, url + "/06.mkv"))
            assertFalse(manual.accepts(row, local(2).copy(url = bad)))
        assertFalse(manual.accepts(row, local(2).copy(title = "Ghosts.S01E05.Sample.mkv")))
        assertFalse(manual.accepts(row, local(2).copy(viaStreamingServer = false)))
        peer = false
        assertFalse(manual.accepts(row, local(2)))
    }

    @Test fun onlyOpaqueAccountOrUsenetResultsCanOmitTheEpisodeNumber() {
        val manual = pick()
        val usenet = row.copy(isTorrent = false, infoHash = null, fileIdx = null, nzbUrl = "https://news.invalid/$name.nzb")
        val direct = usenet.copy(nzbUrl = null, url = cloud.url)
        for (candidate in listOf(row, usenet)) {
            for (id in listOf("0", "6", "ba0cb4f6-e006-4811-91ec-4533fb777777"))
                assertTrue(id, manual.accepts(candidate, cloud.copy(url = "https://media.invalid/transfer/$id")))
            for (file in listOf("06.mkv", "S01/06", "S01E06", "E06", "Ghosts.S01E06.mkv",
                "Ghosts.S01E05.sample.mkv", "Other.Show.S01E05.mkv", "6?file=Ghosts.S01E05.Featurette.mkv",
                "6?filename=Ghosts.S01E06.mkv", "tt1234567/1/6"))
                assertFalse(file, manual.accepts(candidate, cloud.copy(url = "https://media.invalid/$file")))
        }
        assertTrue(manual.accepts(direct, cloud))
        assertFalse(manual.accepts(direct, local(2)))
        assertNull(manual.route(direct.copy(url = "https://media.invalid/6")))
        assertFalse(manual.accepts(direct, cloud.copy(url = "https://media.invalid/6")))
    }

    private val prefs = SourcePrefsSnapshot.DEFAULT.copy(audioLanguages = listOf("en"))
    private fun release(team: String, language: String = "", episode: String = "S01E05",
                        news: Boolean = false, group: String? = null): StreamSource {
        val file = listOf("Ghosts", episode, language, "1080p.WEB-DL.H264-$team.mkv")
            .filter { it.isNotEmpty() }.joinToString(".")
        val digest = file.hashCode().toUInt().toString(16).padStart(40, '0')
        return row.copy(id = file, filename = file, isTorrent = !news, nativePlaybackToken = file,
            infoHash = digest.takeUnless { news }, fileIdx = if (news) null else 0,
            nzbUrl = if (news) "https://news.invalid/$file.nzb" else null,
            bingeGroup = when (group) {
                "hash" -> "torrentio|$digest"
                "team" -> "fixture|$team"
                else -> group
            })
    }

    @Test fun anExplicitAnimeSeasonCarriesAudioIntentAfterAdmission() {
        val episode = Episode("show:3:6", "Friends", 3, 6)
        val show = detail.copy(name = "Spy x Family", videos = listOf(episode))
        val file = "[Erai-raws] Spy x Family Season 3 - 06 [1080p CR WEB-DL AVC AAC][MultiSub][AB12CD34].mkv"
        fun member(leaf: String) = row.copy(filename = leaf, isTorrent = false, infoHash = null, fileIdx = null,
            url = "https://media.invalid/" + java.net.URLEncoder.encode(leaf, "UTF-8").replace("+", "%20"))
        val order = EpisodePickOrder(member(file.replace("06", "05")), episode, prefs,
            PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN))
        val wanted = member(file)
        assertTrue(WatchedRelease.permitsPickedMember(wanted, show, episode))
        assertEquals("en", order.audioFor(wanted)?.language)
        for (bad in listOf(file.replace("3 - 06", "3 - 07"), file.replace("Season 3", "2nd Season"),
            file.replace(" Season 3", ""), file.replace("06", "06-07"), file.replace("06", "05-06"),
            file.replace("AB12CD34", "07"), file.replace("Season 3", "Season 2 Season 3"))) {
            assertNull(bad, order.audioFor(member(bad)))
            assertFalse(bad, WatchedRelease.permitsPickedMember(member(bad), show, episode))
        }
        assertFalse(WatchedRelease.permitsPickedMember(member(file.replace("Spy x Family", "Other")), show, episode))
    }

    @Test fun panelPreviousAndRetryUseThePresentedCreditAndVoiceAfterAdmission() {
        for (news in listOf(false, true)) for (group in listOf(null, "fixture|1080p", "hash", "team")) {
            fun candidate(team: String, language: String = "", episode: String = "S01E05") =
                release(team, language, episode, news, group)
            val watched = candidate("NTb", episode = "S01E06")
            val same = candidate("NTb", "German")
            val quiet = candidate("NTb")
            val other = candidate("FLUX", "German")
            val unlabeled = candidate("FLUX")
            val last = candidate("NTb", "English")
            val film = candidate("NTb", episode = "")
            val rows = listOf(film, candidate("FLUX", "English"), last, unlabeled, other, quiet, same,
                candidate("NTb", "German", "S01E07"))
            val pick = pick()
            val order = EpisodePickOrder(watched, target, prefs, PlaybackBingeAudioPreference().inherited("de"))
            for (batch in listOf(rows, rows.reversed())) {
                val admitted = StreamRanking.rankedCandidates(
                    groups = listOf(StreamGroup("Fixture", batch)), continuity = StreamRanking.signature(watched),
                    binge = watched.bingeGroup, prefs = prefs, keepInstantSource = true, automaticBinge = true,
                ).filter { pick.route(it) != null }
                assertEquals("news=$news group=$group", listOf(same, quiet, other, unlabeled, last),
                    order.ordered(admitted, pinned = false))
            }
            assertEquals("de", order.audioFor(other)?.language)
            assertFalse(order.audioFor(other)!!.mayUseOtherMain)
            assertNull(order.audioFor(film))
            assertFalse(pick.accepts(same, cloud.copy(url = "https://media.invalid/Ghosts.S01E06.mkv")))
        }
    }

    @Test fun aLoneFilmIsNotAnEpisodeEvenWithTheSameTeamAndAnAccurateDisplayHeading() {
        val before = Episode("show:1:4", "Earlier", 1, 4)
        val catalogue = detail.copy(videos = listOf(before, target))
        for (news in listOf(false, true)) {
            val watched = release("NTb", episode = "S01E04", news = news)
            val actual = release("NTb", news = news)
            val film = release("NTb", episode = "", news = news).copy(title = "Ghosts S01E05 1080p")
            val order = EpisodePickOrder(watched, target, prefs, PlaybackBingeAudioPreference().inherited("en"))
            assertTrue(order.ordered(listOf(film), false).isEmpty())
            assertEquals(listOf(actual), order.ordered(listOf(film, actual), true))
            assertFalse(WatchedRelease.permitsPickedMember(film, catalogue, target, watched, before.id))
            assertTrue(WatchedRelease.permitsPickedMember(actual, catalogue, target, watched, before.id))
        }
    }

    @Test fun panelOrdersProvenCatalogueAndFullCachedFilesBeforeLearnedOrSmallCopies() {
        for (news in listOf(false, true)) {
            val old = release("NTb", episode = "S01E04", news = news).copy(title = "[RD+] 1080p", videoSize = 1_500_000_000L)
            val same = release("NTb", news = news).copy(title = "[RD+] 1080p", videoSize = 1_300_000_000L)
            val other = release("FLUX", "English", news = news).copy(title = "[RD+] 1080p", videoSize = 1_500_000_000L)
            val panel = EpisodePickOrder(old, target, prefs, PlaybackBingeAudioPreference().inherited("en"), "Ghosts")
            fun first(vararg choices: StreamSource) = panel.ordered(choices.toList(), pinned = false).firstOrNull()
            assertEquals(same, first(other, same))
            val remux = other.copy(videoSize = 14_000_000_000L)
            val compact = same.copy(videoSize = 550_000_000L)
            assertEquals(compact, first(remux, compact))
            fun longer(row: StreamSource) = row.copy(filename = row.filename!!.replace("Ghosts.", "Ghosts.of.Beirut."))
            val learned = EpisodePickOrder(longer(old), target, prefs, PlaybackBingeAudioPreference().inherited("en"), "Ghosts")
            assertEquals(longer(same), learned.ordered(listOf(other, longer(same)), false).first())
            assertEquals(same, learned.ordered(listOf(longer(same), same), false).first())
            for (title in listOf("[RD] 1080p", "1080p")) {
                val unmarked = same.copy(title = title)
                assertEquals(unmarked, first(other, unmarked))
                assertEquals(unmarked, first(unmarked, other))
            }
            for (worse in listOf(same.copy(title = "[RD download] 1080p"),
                same.copy(videoSize = 90_000_000L), same.copy(title = "[RD+] 1080p 90 MB", videoSize = null),
                same.copy(filename = same.filename!!.replace("Ghosts.", "Ghosts.of.Beirut.")),
                same.copy(filename = same.filename.replace("1080p", "Commentary.1080p")))) {
                assertEquals(other, first(worse, other))
                assertEquals(other, first(other, worse))
            }
            val unknownSize = EpisodePickOrder(old.copy(videoSize = null), target, prefs,
                PlaybackBingeAudioPreference().inherited("en"), "Ghosts")
            val short = same.copy(title = "[RD+] 1080p 60 MB", videoSize = null)
            assertEquals(listOf(other, short), unknownSize.ordered(listOf(short, other), pinned = false))
            assertEquals(listOf(short, other), unknownSize.ordered(listOf(short, other), pinned = true))
            val dub = release("NTb", "German", news = news).copy(title = "[RD+] 1080p")
            assertEquals(other, first(dub, other))
            assertEquals(dub, first(dub))
            assertNull(first(dub.copy(sourceInstallation = SourceInstallation())))
            assertNull(first(dub.copy(title = "[TB+] 1080p")))
            assertNull(first(dub.copy(title = "[RD+] [TB download] 1080p")))
            assertNull(WatchedRelease.aliasService(dub.copy(title = "[RD+] [TB download] 1080p")))
            assertEquals("TORBOX", WatchedRelease.aliasService(dub.copy(title = "[TB download] 1080p")))
        }
    }

    @Test fun onlyTheNumberedWatchedTeamCanUseAForeignMainAndItCannotReplaceThePreference() {
        val watched = release("NTb", episode = "S01E04")
        val other = release("FLUX", "Korean")
        val matching = release("NTb", "Korean")
        val sparse = release("NTb", "Korean", "")
        val audio = PlaybackBingeAudioPreference().inherited("en")
        val order = EpisodePickOrder(watched, target, prefs, audio)
        assertEquals(listOf(matching), order.ordered(listOf(other, matching), pinned = false))
        val tracks = listOf(PlayerTrack(1, "Main", "ko", selected = true, fileAudio = true))
        val intent = order.audioFor(matching)!!
        assertEquals("en", intent.language)
        assertTrue(inheritedAudioDecision(intent, tracks).differentMain)
        assertEquals(MountedAudioVerdict.WRONG, inheritedAudioDecision(order.audioFor(other)!!, tracks).verdict)
        assertNull(order.audioFor(sparse))
        val strict = EpisodePickOrder(watched, target, prefs.copy(preferredAudioOnly = true), audio)
        assertTrue(strict.ordered(listOf(other, matching), pinned = false).isEmpty())
        assertFalse(strict.audioFor(matching)!!.mayUseOtherMain)
        val changed = EpisodePickOrder(watched, target, prefs.copy(preferredAudioOnly = true),
            PlaybackAudioIntent("de", PlaybackAudioIntent.Role.MAIN))
        val english = release("NTb", "English")
        assertEquals(listOf(english), changed.ordered(listOf(english, matching), pinned = false))
        assertNull(changed.audioFor(english))
        val unknown = EpisodePickOrder(watched.copy(filename = null), target, prefs, audio)
        assertTrue(unknown.ordered(listOf(matching), pinned = false).isEmpty())
    }

    @Test fun pinsAndExplicitAddonOrderKeepTheirOrderWithinProvenNonForeignRows() {
        val watched = release("NTb", episode = "S01E06")
        val other = release("FLUX")
        val same = release("NTb")
        val last = release("NTb", "German")
        val sparse = release("NTb", episode = "")
        for (pinned in listOf(true, false)) {
            val order = EpisodePickOrder(watched, target, prefs.copy(useAddonOrder = !pinned),
                PlaybackAudioIntent("en", PlaybackAudioIntent.Role.MAIN))
            assertEquals(listOf(other, same, last),
                order.ordered(listOf(sparse, last, other, same), pinned))
        }
    }

    @Test fun cloudAndUsenetCanReportOnlyTheCurrentDecoderWithoutGrantingAutomaticPlayback() {
        val video = cloud.copy(watchPartyVideoId = "show:1:4", mountIdentity = Any())
        for (news in listOf(false, true)) {
            val watched = release("NTb", episode = "S01E04", news = news)
            assertTrue(WatchedRelease.observeEpisodeAudio(watched, "Friends"))
            assertFalse(WatchedRelease.observeEpisodeAudio(watched.copy(nativePlaybackToken = null)))
            assertFalse(WatchedRelease.observeEpisodeAudio(watched.copy(sourceInstallation = null)))
            assertFalse(WatchedRelease.observeEpisodeAudio(watched.copy(liveEvidence = true)))
            assertFalse(WatchedRelease.supportsEpisodePick(watched))
            assertNull(WatchedRelease.capture(watched, video, 1080, "de", 0L))
        }
        for (receiptType in listOf(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)) {
            val track = PlayerTrack(1, "Main", "de", selected = true, channels = 2, fileAudio = true)
            val frame = PlayerState(startupEvidence = receiptType, audioTracks = listOf(track), seekLoad = 2L,
                metadata = PlaybackMetadata(audioSelected = true, audioTrackId = 1, audioLanguage = "de",
                    audioCodec = "audio/aac", audioChannels = 2))
            var state = frame
            val receipt = EpisodeAudioReceipt(video)
            receipt.attach { state }
            assertNull(receipt.heardLanguage(video))
            receipt.observe(frame)
            assertEquals("de", receipt.heardLanguage(video))
            assertNull(receipt.heardLanguage(video.copy(mountIdentity = Any())))
            state = frame.copy(seekRevision = 1L)
            assertNull(receipt.heardLanguage(video))
            state = frame.copy(audioTracks = listOf(track.copy(fileAudio = false)))
            assertNull(receipt.heardLanguage(video))
            receipt.detach()
            assertNull(receipt.heardLanguage(video))
        }
    }
}
