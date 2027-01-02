package com.vortx.android.ui.viewmodel

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.SourcePreparation
import com.vortx.android.data.StreamLoadUpdate
import com.vortx.android.engine.EpisodeAudioReceipt
import com.vortx.android.engine.StreamRanking
import com.vortx.android.engine.WatchedRelease
import com.vortx.android.engine.matchesDirectEpisode
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.NextEpisodePreloadPolicy
import com.vortx.android.player.NextEpisodePreloadTaskOwner
import com.vortx.android.player.PlaybackMetadata
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerSourceSwitchCommitGate
import com.vortx.android.player.PlayerState
import com.vortx.android.player.PlayerTrack
import com.vortx.android.player.warm.EpisodeOrigin
import com.vortx.android.player.warm.NextVideoPlayback
import com.vortx.android.player.warm.NextVideoSlot
import com.vortx.android.sources.SourcePrefsSnapshot
import com.vortx.android.sources.SourceRequestFence
import com.vortx.android.usenet.UsenetReleaseMemory
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.FlowCollector
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class NextEpisodeArrivalTest {
    private val installation = SourceInstallation()
    private val watched = StreamSource("one", "Same", "Show S01E01 1080p WEB-DL English",
        url = "https://video.invalid/one", nativePlaybackToken = "first",
        bingeGroup = "release", sourceInstallation = installation)
    private val next = watched.copy(id = "two", title = "Show S01E02 1080p WEB-DL English",
        url = "https://video.invalid/two", nativePlaybackToken = "second")
    private val target = Episode("two", "Second", 1, 2)
    private val proof = requireNotNull(WatchedRelease.capture(watched,
        Playable(watched.url!!, "First", watchPartyVideoId = "one"), 1080, "en", 2L))
    private val group = StreamGroup("Same", listOf(next), "https://source.invalid/one")
    private val partial = StreamLoadUpdate(listOf(group), 3, 4, terminal = false, selectionReady = false,
        sourcePublicationId = "batch", settledEpisodeSources = mapOf(installation to target))

    private fun choose(groups: List<StreamGroup>) = proof.eligible(groups, target, 2L, UsenetReleaseMemory.Snapshot.EMPTY) {
        false
    }.singleOrNull()?.streams?.singleOrNull()

    private fun exact(update: StreamLoadUpdate) = update.readyForAdvance(target, installation, ::choose)

    private fun direct(number: Int, team: String = "FLUX", range: String = "DV"): StreamSource {
        val file = "Show.S01E0$number.2160p.WEB-DL.$range.x265-$team.mkv"
        return watched.copy(id = file, title = "Easynews 2160p", filename = file, url = "https://video.invalid/$file",
            nativePlaybackToken = file, videoHash = null, videoSize = 10L shl 20)
    }

    @Test fun technicalDolbyVisionTagsCannotOverrideAmbiguousOrForeignAudio() {
        for (tag in listOf("DoVi", "DV", "DV.HDR10")) {
            val row = direct(1, range = tag)
            assertTrue(StreamRanking.isDolbyVision(row))
            assertTrue(tag, WatchedRelease.observeEpisodeAudio(row))
            for (claim in listOf("MULTI", "Dual Audio", "Audio: und", "Audio: EN/FR"))
                assertTrue(claim, WatchedRelease.observeEpisodeAudio(row.copy(description = claim)))
            assertTrue(WatchedRelease.observeEpisodeAudio(row.copy(description = "DV")))
            assertFalse(WatchedRelease.observeEpisodeAudio(row.copy(description = "Audio: dv")))
            val french = row.copy(description = "Audio: fr")
            val video = Playable(french.url!!, "First", watchPartyVideoId = "one", mountIdentity = Any())
            // A confirmed English track can contradict this label. It still needs decoder admission.
            assertTrue(WatchedRelease.observeEpisodeAudio(french))
            val heard = requireNotNull(WatchedRelease.capture(french, video, 2160, "en", 2L))
            assertEquals("en", heard.language)
            assertTrue(heard.observedOnly)
            assertNotNull(WatchedRelease.capture(french, video, 2160, "fr", 2L))
        }
        for (tag in listOf("DV+ENG", "MULTI.DV", "EN.DV", "DV.EN")) {
            assertTrue(tag, WatchedRelease.observeEpisodeAudio(direct(1, range = tag)))
        }
        for (tag in listOf("DV.FR", "Audio.DV", "FR")) {
            assertFalse(tag, WatchedRelease.observeEpisodeAudio(direct(1, range = tag)))
        }
    }

    @Test fun onlyOneExactUnlabelledEpisodeCanHandOffItsVerifiedOpening() {
        for (language in listOf("en", null)) {
            verifyPreparedOpening(PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME, language)
            verifyPreparedOpening(PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK, language)
        }
    }

    private fun verifyPreparedOpening(evidence: PlaybackStartupEvidence, language: String?) = runBlocking {
        val detail = MetaDetail("series", MediaType.SERIES, "Show", videos = listOf(Episode("one", "First", 1, 1), target))
        val first = direct(1)
        val playing = Playable(requireNotNull(first.url), "First", watchPartyVideoId = "one",
            mountIdentity = Any(), userForcedSource = true)
        val frame = PlayerState(startupEvidence = evidence,
            metadata = PlaybackMetadata(audioSelected = true, audioTrackId = 1, audioLanguage = language,
                audioCodec = "audio/aac", audioChannels = 2),
            audioTracks = listOf(PlayerTrack(1, "Main", language, selected = true, channels = 2, fileAudio = true)))
        val audio = EpisodeAudioReceipt(playing)
        audio.attach { frame }
        audio.observe(frame)
        val release = requireNotNull(WatchedRelease.capture(first, playing, 2160, language, 2L,
            observedEnglish = audio.acceptsCurrent(playing)))
        assertTrue(release.observedOnly)
        val context = PlaybackContext(PlaybackContext.Owner("owner", true), detail.id, target.id, detail.type.id,
            target.season, target.episode, detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), 1L)
        val origin = EpisodeOrigin(10 shl 20)
        for ((size, count, difference) in listOf(Triple(22, 1, 0L), Triple(92, 6, 0L),
            Triple(97, 9, 0L), Triple(97, 9, 1L), Triple(105, 8, 0L), Triple(101, 6, 0L))) {
            val expected = direct(2).copy(videoSize = origin.data.size + difference)
            val rows = List(size) { index ->
                when (index) {
                    13 -> expected
                    in 40 until (39 + count) -> expected.copy(id = "mirror$index", nativePlaybackToken = "mirror$index",
                        url = "https://video.invalid/mirror$index/${expected.filename}")
                    21 -> expected.copy(id = "alternate", nativePlaybackToken = "alternate",
                        url = "https://other.invalid/${expected.filename}")
                    else -> direct(2, team = "OTHER$index")
                }
            }
            val published = listOf(group.copy(streams = rows))
            val preparation = Preparation(context = context) {
                emit(partial.copy(groups = published, selectionReady = true))
                emit(partial.copy(groups = published, selectionReady = true, loaded = 4, terminal = true))
            }.apply { groups = published }
            val slot = PreparedEpisodeSlot<Int>({ it == 1 })
            val releases = UsenetReleaseMemory.Snapshot.EMPTY
            val reading = SourcePrefsSnapshot.DEFAULT.copy(preferredAudioOnly = language == null, audioLanguages = listOf("en"))
            assertEquals(count, release.freshEpisode(published, published, detail, target,
                reading, audio.acceptsCurrent(playing), releases) { false }.single().streams.size)
            assertTrue(slot.prepare(slot.begin(1), target.id, preparation, choose = { raw ->
                release.eligible(raw, target, 2L, releases) { false }.singleOrNull()?.streams?.singleOrNull()
            }, completeChoice = PreparedEpisodeSlot.CompleteChoice({ raw ->
                val admitted = release.freshEpisode(raw, raw, detail, target, reading,
                    audio.acceptsCurrent(playing), releases) { false }
                assertEquals(count, admitted.flatMap { it.streams }.size)
                assertEquals(expected, admitted.single().streams.first())
                admitted.flatMap { it.streams }
            }) { row, video -> video.matchesDirectEpisode(row, target, detail, preparation.owner) }))
            requireNotNull(slot.peek(target.id)).use { prepared ->
                assertEquals("batch", prepared.completePublication)
                assertEquals(expected, prepared.source)
                assertEquals(1, preparation.resolves)
                assertNull(prepared.source.videoHash)
                assertEquals(prepared.source.filename, prepared.playable.url.substringAfterLast('/'))
                // Inject the in-memory HTTP origin at the video slot boundary. No external resolver is opened.
                NextVideoSlot(prepared.episodeId, prepared.playable, prepared.source.videoSize, group.base,
                    connection = { _, current -> origin.connection(current) }).use { video ->
                    origin.requests.clear()
                    requireNotNull(video.start(this, playing, 180_000, 540_000, "VortX", true) {
                        release.stableDirectGroup || audio.acceptsCurrent(playing)
                    }).join()
                    assertEquals(expected.url, origin.requests.first().url.toString())
                    assertSame(prepared, slot.claim(target.id)?.episode)
                    val next = prepared.playable.copy(mountIdentity = Any(), watchPartyVideoId = target.id)
                    val incoming = requireNotNull(video.adopt(next, true))
                    if (difference == 0L) {
                        (incoming.playbackLease as NextVideoPlayback).use { lease ->
                            assertTrue(lease.matches(incoming))
                            assertTrue(lease.bytes in 1 until origin.data.size)
                        }
                    } else {
                        assertSame(next, incoming)
                        assertNull(incoming.transportUrl)
                        assertNull(incoming.playbackLease)
                    }
                }
            }
        }
    }

    @Test fun aFailedVerifiedDeliveryTriesTheNextSiblingWithinTheSamePublication() = runTest {
        val rows = List(5) { n -> direct(2).copy(id = "next#$n", nativePlaybackToken = "file$n",
            url = "https://video.invalid/$n") }
        val published = listOf(group.copy(streams = rows))
        for (success in listOf(2, 3, 4)) {
            val preparation = Preparation(afterResolve = { row ->
                if (resolves == success) requireNotNull(row.url) else "https://video.invalid/wrong"
            }) {
                emit(partial.copy(groups = published, selectionReady = true, loaded = 4, terminal = true))
            }.apply { groups = published }
            val slot = PreparedEpisodeSlot<Int>({ it == 1 })
            val accepted = slot.prepare(slot.begin(1), target.id, preparation, { null },
                completeChoice = PreparedEpisodeSlot.CompleteChoice({ it.single().streams }) { row, video ->
                    row.url == video.url
                })
            assertEquals(success <= 3, accepted)
            assertEquals(minOf(success, 3), preparation.resolves)
            assertEquals(rows[success - 1].takeIf { accepted }, slot.peek(target.id)?.source)
            slot.invalidate()
            assertEquals(1, preparation.closes)
        }
    }

    @Test fun decodedLanguageOnlyAllowsOneCompleteOwnPublication() = runTest {
        val final = partial.copy(terminal = true, loaded = 4, selectionReady = true)
        for (reply in listOf(final, final.copy(loaded = 3), final.copy(timedOut = true), final.copy(selectionReady = false),
            final.copy(sourcePublicationId = null), final.copy(sourcePublicationId = "foreign"),
            final.copy(groups = emptyList()), final.copy(selectionOnly = true))) {
            val preparation = Preparation {
                emit(partial.copy(selectionReady = true))
                delay(120)
                emit(reply)
            }
            val slot = PreparedEpisodeSlot<Int>({ it == 1 })
            val preparing = async {
                slot.prepare(slot.begin(1), target.id, preparation, { null },
                    advance = PreparedEpisodeSlot.Advance(this@runTest) { false },
                    completeChoice = PreparedEpisodeSlot.CompleteChoice({ listOfNotNull(choose(it)) }) { row, video -> row.url == video.url })
            }
            advanceTimeBy(119)
            assertEquals(0, preparation.resolves)
            assertFalse(preparing.isCompleted)
            val accepted = reply == final
            assertEquals(accepted, preparing.await())
            assertEquals(if (accepted) 1 else 0, preparation.resolves)
            assertEquals(if (accepted) "batch" else null, slot.peek(target.id)?.completePublication)
            slot.invalidate()
            assertEquals(1, preparation.closes)
        }
    }

    @Test fun aChangedFileGroupNeedsTheSameLiveDecoderAndInstallationAfterResolution() = runTest {
        val changed = next.copy(bingeGroup = "per-file-next")
        val rows = listOf(group.copy(streams = listOf(changed)))
        val complete = partial.copy(groups = rows, terminal = true, loaded = 4, selectionReady = true)
        for (change in listOf("none", "decoder", "installation", "url", "duplicate", "withdrawn")) {
            var decoderCurrent = true
            val preparation = Preparation(afterResolve = { row ->
                when (change) {
                    "decoder" -> decoderCurrent = false
                    "installation" -> groups = listOf(group.copy(streams = listOf(row.copy(sourceInstallation = SourceInstallation()))))
                    "duplicate" -> groups = listOf(group.copy(streams = listOf(row, row.copy(nativePlaybackToken = "extra"))))
                    "withdrawn" -> groups = emptyList()
                }
                if (change == "url") "https://video.invalid/wrong" else requireNotNull(row.url)
            }) {
                emit(complete.copy(terminal = false, loaded = 3))
                delay(120)
                emit(complete)
            }.apply { groups = rows }
            val slot = PreparedEpisodeSlot<Int>({ it == 1 })
            val preparing = async {
                slot.prepare(slot.begin(1), target.id, preparation, ::choose,
                    advance = PreparedEpisodeSlot.Advance(this@runTest, ::exact),
                    completeChoice = PreparedEpisodeSlot.CompleteChoice({ raw ->
                        listOfNotNull(raw.singleOrNull()?.streams?.singleOrNull()?.takeIf { decoderCurrent })
                    }) { row, video -> row.url == video.url })
            }
            advanceTimeBy(119)
            assertEquals(0, preparation.resolves)
            assertFalse(preparing.isCompleted)
            assertEquals(change, change == "none", preparing.await())
            assertEquals(1, preparation.requests)
            assertEquals(1, preparation.resolves)
            val claimed = slot.claim(target.id)?.episode
            assertEquals(if (change == "none") changed else null, claimed?.source)
            assertEquals(if (change == "none") "batch" else null, claimed?.completePublication)
            claimed?.close()
            slot.invalidate()
            assertEquals(1, preparation.closes)
        }
    }

    @Test fun coldNextDoesNotBlockBehindAnotherInstallation() = runTest {
        val token = SourceRequestFence("viewer").begin("viewer", target.id)
        val state = MutableStateFlow(EpisodeSourceSettlement(token))
        val provider = launch {
            delay(120)
            state.value = EpisodeSourceSettlement(token, partial = partial)
            delay(4_880)
            state.value = EpisodeSourceSettlement(token, settled = true)
        }
        val arrival = awaitEpisodeSourceSettlement(state, token, ::exact)
        println("Cold advance: ${testScheduler.currentTime} ms, complete=${arrival.settled}")
        assertEquals(120L, testScheduler.currentTime)
        assertFalse(arrival.settled)
        assertTrue(provider.isActive)
        provider.join()
        assertTrue(state.value.settled)
    }

    private inner class Preparation(
        private val afterResolve: Preparation.(StreamSource) -> String = { requireNotNull(it.url) },
        private val context: PlaybackContext? = null,
        private val replies: suspend FlowCollector<StreamLoadUpdate>.() -> Unit,
    ) : SourcePreparation {
        override val owner = ContinueWatchingOwner("owner", "account", "viewer", true, 1)
        override val sourcePublicationId = "batch"
        override var groups = partial.groups
        var requests = 0
        var resolves = 0
        var closes = 0
        override fun isCurrent() = closes == 0
        override fun updates() = flow<StreamLoadUpdate> { requests++; replies() }
        override suspend fun resolve(source: StreamSource): Result<Playable> {
            resolves++
            return Result.success(Playable(afterResolve(source), "Second", playbackContext = context))
        }
        override fun close() { closes++ }
        override fun adopt() = null
    }

    @Test fun onlyTheMatchingServerReceiptOrTheWholeCompletedPublicationCertifiesTheInstallation() {
        val final = partial.copy(selectionReady = true, loaded = 4, terminal = true, settledEpisodeSources = emptyMap())
        assertTrue(final.completeEpisodeReply(target, installation))
        assertTrue(partial.completeEpisodeReply(target, installation))
        for (bad in listOf(final.copy(selectionOnly = true), final.copy(timedOut = true), final.copy(loaded = 3),
            final.copy(selectionReady = false), final.copy(groups = emptyList()), final.copy(sourcePublicationId = ""),
            partial.copy(settledEpisodeSources = emptyMap()), partial.copy(manualMovieRowsOnly = true),
            partial.copy(settledEpisodeSources = mapOf(SourceInstallation() to target)),
            partial.copy(settledEpisodeSources = mapOf(installation to target.copy(episode = 4))))) {
            assertFalse(bad.completeEpisodeReply(target, installation))
        }
    }

    @Test fun anExactInstallationReplyCanPrepareSeveralUnlabelledFilesBeforeUnrelatedAddonsFinish() = runTest {
        val first = direct(2)
        val second = first.copy(url = "https://video.invalid/m/" + first.filename, nativePlaybackToken = "another")
        val rows = listOf(group.copy(streams = listOf(first, second)))
        val early = partial.copy(groups = rows)
        val preparation = Preparation {
            delay(30)
            emit(early.copy(sourcePublicationId = "obsolete"))
            delay(30)
            emit(early.copy(settledEpisodeSources = mapOf(SourceInstallation() to target)))
            delay(30)
            emit(early.copy(settledEpisodeSources = mapOf(installation to target.copy(episode = 8))))
            delay(30)
            emit(early)
            delay(5_000)
            emit(early.copy(terminal = true, loaded = 4, selectionReady = true))
        }.apply { groups = rows }
        fun accepts(update: StreamLoadUpdate) = update.readyForAdvance(target, installation) { it.single().streams.first() }
        val slot = PreparedEpisodeSlot<Int>({ it == 1 })
        val preparing = async {
            slot.prepare(slot.begin(1), target.id, preparation, { null },
                advance = PreparedEpisodeSlot.Advance(this@runTest, ::accepts),
                completeChoice = PreparedEpisodeSlot.CompleteChoice({ it.single().streams }, {
                    it.completeEpisodeReply(target, installation)
                }) { row, video ->
                    row.url == video.url
                })
        }
        advanceTimeBy(119)
        assertEquals(0, preparation.resolves)
        runCurrent()
        assertTrue(preparing.await())
        assertEquals(120L, testScheduler.currentTime)
        assertEquals(1, preparation.resolves)
        assertEquals(listOf(first, second), slot.peek(target.id)?.verifiedDeliveries)
        assertEquals("batch", slot.peek(target.id)?.completePublication)
        slot.invalidate()
        assertEquals(1, preparation.closes)
    }

    @Test fun aSettledWatchedReleaseCanBufferBeforeNextEvenWithOtherAddonsOutstanding() = runTest {
        val preparation = Preparation {
            delay(50)
            emit(partial.copy(sourcePublicationId = "foreign"))
            delay(40)
            emit(partial.copy(settledEpisodeSources = emptyMap()))
            delay(30)
            emit(partial)
            delay(4_880)
            emit(partial.copy(terminal = true, selectionReady = true))
        }
        val slot = PreparedEpisodeSlot<Int>({ it == 1 })
        val ticket = slot.begin(1)
        val prepared = async {
            slot.prepare(ticket, target.id, preparation, ::choose,
                advance = PreparedEpisodeSlot.Advance(this@runTest, ::exact),
                completeChoice = PreparedEpisodeSlot.CompleteChoice({ error("ordinary match wins early") }) { _, _ -> false })
        }
        advanceTimeBy(119)
        assertNull(slot.peek(target.id))
        assertEquals(0, preparation.resolves)
        advanceTimeBy(1)
        runCurrent()
        assertTrue("the wanted add-on settled at 120 ms", prepared.isCompleted)
        assertTrue(prepared.await())
        assertEquals(next, slot.peek(target.id)?.source)
        assertEquals(1, preparation.requests)
        assertEquals(1, preparation.resolves)
        slot.invalidate()
    }

    @Test fun losingConnectivityOrExitingRetiresOutstandingBackgroundAddonsAfterEarlySelection() = runTest {
        for (leaving in listOf(false, true)) {
            var stopped = false
            val preparation = Preparation {
                try {
                    emit(partial)
                    delay(5_000)
                    emit(partial.copy(terminal = true, selectionReady = true))
                } finally { stopped = true }
            }
            val slot = PreparedEpisodeSlot<Int>({ it == 1 })
            val ticket = slot.begin(1)
            assertTrue(slot.prepare(ticket, target.id, preparation, ::choose,
                advance = PreparedEpisodeSlot.Advance(this, ::exact)))
            assertFalse(stopped)
            if (leaving) slot.stopVideo() else slot.pauseVideoRead()
            runCurrent()
            assertTrue(stopped)
            assertEquals(next, slot.peek(target.id)?.source)
            slot.invalidate()
            assertEquals(1, preparation.closes)
        }
    }

    @Test fun pendingNextCanClaimAnExistingMatchWithoutRepeatingTheLookup() = runTest {
        for (pressBeforeReply in listOf(false, true)) {
            val preparation = Preparation {
                delay(120)
                emit(partial)
                delay(4_880)
                emit(partial.copy(terminal = true, selectionReady = true))
            }
            val slot = PreparedEpisodeSlot<Int>({ it == 1 })
            val ticket = slot.begin(1)
            val start = testScheduler.currentTime
            val owner = NextEpisodePreloadTaskOwner(this) { testScheduler.currentTime }
            val policy = NextEpisodePreloadPolicy()
            val incoming = NextEpisodePreloadPolicy.Target(target.id, 7)
            val attempt = requireNotNull(policy.evaluate(incoming, 400_000, 1_000_000, start))
            owner.launch(incoming, prepare = {
                slot.prepare(ticket, target.id, preparation, ::choose, advance = PreparedEpisodeSlot.Advance(this@runTest, ::exact))
            }, onComplete = { policy.complete(attempt, it, testScheduler.currentTime) }, attempt = attempt)
            advanceTimeBy(if (pressBeforeReply) 30 else 250)
            runCurrent()
            assertEquals(if (pressBeforeReply) 0 else 1, preparation.resolves)
            val pending = slot.pendingTicket()
            assertEquals(pressBeforeReply, pending != null)
            assertTrue(owner.handoff(policy, incoming, pending?.publication, 20_000) { slot.accepts(ticket) })
            val elapsed = testScheduler.currentTime - start
            println("Pending advance: reply at 120 ms, pressed before reply=$pressBeforeReply, ready at $elapsed ms")
            assertEquals(if (pressBeforeReply) 120L else 250L, elapsed)
            assertEquals(1, preparation.requests)
            assertEquals(1, preparation.resolves)
            val claim = requireNotNull(slot.claim(target.id))
            assertEquals(next, claim.episode.source)
            assertNull(slot.claim(target.id))
            claim.episode.close()
            assertEquals(1, preparation.closes)
        }
    }

    @Test fun earlyHandoffKeepsTheSameLookupUntilTheFullPickerArrives() = runTest {
        val other = StreamGroup("Other", listOf(next.copy(id = "alternate", nativePlaybackToken = "late",
            sourceInstallation = SourceInstallation())), "https://source.invalid/two")
        lateinit var preparation: Preparation
        preparation = Preparation {
            delay(120)
            emit(partial)
            delay(4_880)
            preparation.groups = listOf(group, other)
            emit(partial.copy(groups = preparation.groups, loaded = 4, selectionReady = true, terminal = true,
                settledEpisodeSources = emptyMap()))
        }
        val slot = PreparedEpisodeSlot<Int>({ it == 1 })
        val ticket = slot.begin(1)
        val advance = PreparedEpisodeSlot.Advance(this, ::exact)
        val lookup = async { slot.prepare(ticket, target.id, preparation, ::choose, advance = advance) }
        advanceTimeBy(250)
        assertTrue(lookup.await())
        val prepared = requireNotNull(slot.claim(target.id)).episode
        assertEquals(250L, testScheduler.currentTime)
        assertEquals(next, prepared.source)
        assertEquals(listOf(group), preparation.groups)
        assertTrue(prepared.hasPendingSources)
        val picker = mutableListOf<StreamLoadUpdate>()
        val collector = launch { prepared.followSources({ true }, picker::add) }
        advanceTimeBy(4_750)
        runCurrent()
        assertEquals(listOf(group, other), preparation.groups)
        assertEquals(preparation.groups, picker.single().groups)
        assertTrue(picker.single().selectionReady)
        assertTrue(collector.isCompleted)
        assertEquals(1, preparation.requests)
        assertEquals(1, preparation.resolves)
        prepared.close()
    }

    @Test fun staleOrRejectedHandoffsNeverPublishLaterRows() = runTest {
        for (retirement in listOf("profile", "publication", "rejection", "refresh")) {
            var stopped = false
            val preparation = Preparation {
                try {
                    emit(partial)
                    delay(500)
                    emit(partial.copy(sourcePublicationId = if (retirement == "publication") "foreign" else "batch",
                        loaded = 4, selectionReady = true, terminal = true, settledEpisodeSources = emptyMap()))
                    delay(5_000)
                } finally { stopped = true }
            }
            val slot = PreparedEpisodeSlot<Int>({ it == 1 })
            val ticket = slot.begin(1)
            assertTrue(slot.prepare(ticket, target.id, preparation, ::choose,
                advance = PreparedEpisodeSlot.Advance(this, ::exact)))
            val prepared = requireNotNull(slot.claim(target.id)).episode
            val fence = SourceRequestFence("viewer")
            val token = fence.begin("viewer", target.id)
            if (retirement == "rejection") {
                val rejected = preparedEpisodeHandoff(prepared, commitGate = PlayerSourceSwitchCommitGate(),
                    isCurrent = { true }, install = { fail("retired") }, rollback = {})
                assertFalse(rejected.commitIfCurrent { false })
            } else {
                val collector = launch {
                    prepared.followSources({ fence.accepts(token, "viewer") }) { fail("stale reply") }
                }
                runCurrent()
                if (retirement == "profile") {
                    fence.begin("other", target.id)
                    fence.begin("viewer", target.id)
                }
                if (retirement == "refresh") collector.cancel()
                collector.join()
            }
            runCurrent()
            assertTrue(stopped)
            prepared.close()
            assertEquals(1, preparation.closes)
            assertEquals(1, preparation.requests)
        }
    }

    @Test fun exhaustedOrCancelledPreparationsCannotWaitForALaterAdvance() = runTest {
        val slot = PreparedEpisodeSlot<Int>({ it == 1 })
        val exhausted = Preparation {
            delay(17)
            emit(partial.copy(terminal = true, settledEpisodeSources = emptyMap()))
        }
        val advance = PreparedEpisodeSlot.Advance(this, ::exact)
        assertFalse(slot.prepare(slot.begin(1), target.id, exhausted, ::choose, advance = advance))
        assertEquals(17L, testScheduler.currentTime)
        assertEquals(1, exhausted.closes)
        val cancelled = Preparation { emit(partial.copy(settledEpisodeSources = emptyMap())); delay(4_880) }
        val ticket = slot.begin(1)
        val job = launch { slot.prepare(ticket, target.id, cancelled, ::choose, advance = advance) }
        runCurrent()
        slot.invalidate()
        job.cancel()
        job.join()
        assertEquals(0, cancelled.resolves)
        assertEquals(1, cancelled.closes)
        assertNull(slot.claim(target.id))
    }

    @Test fun onlyAnUnambiguousDirectReleaseOnTheSameCompletedInstallationMayStartEarly() {
        assertTrue(exact(partial))
        assertFalse(exact(partial.copy(settledEpisodeSources = emptyMap())))
        assertFalse(exact(partial.copy(settledEpisodeSources = mapOf(SourceInstallation() to target))))
        assertFalse(exact(partial.copy(settledEpisodeSources = mapOf(installation to target.copy(episode = 3)))))
        assertFalse(exact(partial.copy(settledEpisodeSources = mapOf(installation to target.copy(id = "other")))))
        assertFalse(exact(partial.copy(timedOut = true)))
        assertFalse(exact(partial.copy(sourcePublicationId = null)))
        assertFalse(exact(partial.copy(groups = listOf(group.copy(streams = listOf(next, next.copy(nativePlaybackToken = "another")))))))
        for (row in listOf(next.copy(sourceInstallation = SourceInstallation()), next.copy(bingeGroup = "other"),
            next.copy(title = "Show S01E02 720p WEB-DL English"), next.copy(title = "Show S01E01 1080p WEB-DL English"),
            next.copy(title = "Show S01E02 1080p WEB-DL German"), next.copy(communityJsTransport = true),
            next.copy(isTorrent = true), next.copy(infoHash = "a".repeat(40)), next.copy(nzbUrl = "https://blocked.invalid/item"))) {
            assertFalse(exact(partial.copy(groups = listOf(group.copy(streams = listOf(row))))))
        }
        assertFalse(partial.readyForAdvance(target, installation) { null })
    }

    @Test fun aMissingGroupCanPrepareAndClaimANewEpisodeWithoutReadingItsChangedDelivery() = runBlocking {
        val detail = MetaDetail("series", MediaType.SERIES, "Show", videos = listOf(Episode("one", "First", 1, 1), target))
        val first = direct(1).copy(bingeGroup = null)
        val playing = Playable(first.url!!, "First", watchPartyVideoId = "one", mountIdentity = Any())
        val release = requireNotNull(WatchedRelease.capture(first, playing, 2160, null, 2L))
        val playback = "api/v1/debrid/playback/config/-/FHBlQSmsecond"
        for (delivery in listOf("cdn.invalid/media", "video.invalid/$playback", "cdn.invalid/$playback")) {
            val candidate = direct(2).let { it.copy(url = "https://$delivery/" + it.filename) }
            val published = listOf(group.copy(streams = listOf(candidate)))
            val context = PlaybackContext(PlaybackContext.Owner("owner", true), detail.id, target.id, detail.type.id,
                target.season, target.episode, detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), 1L)
            val preparation = Preparation(context = context) {
                emit(partial.copy(groups = published, selectionReady = true, loaded = 4, terminal = true))
            }.apply { groups = published }
            val slot = PreparedEpisodeSlot<Int>({ it == 1 })
            val reading = SourcePrefsSnapshot.DEFAULT.copy(preferredAudioOnly = true, audioLanguages = listOf("en"))
            assertTrue(slot.prepare(slot.begin(1), target.id, preparation, choose = { null },
                completeChoice = PreparedEpisodeSlot.CompleteChoice({ raw ->
                    release.freshEpisode(raw, raw, detail, target, reading, false, UsenetReleaseMemory.Snapshot.EMPTY) { false }
                        .flatMap { it.streams }
                }) { row, video -> video.matchesDirectEpisode(row, target, detail, preparation.owner) }))
            requireNotNull(slot.peek(target.id)).use { prepared ->
                assertEquals("batch", prepared.completePublication)
                assertEquals(candidate, prepared.source)
                assertEquals(1, preparation.resolves)
                NextVideoSlot(prepared.episodeId, prepared.playable, candidate.videoSize, group.base,
                    connection = { _, _ -> error("unexpected delivery read") }).use { video ->
                    assertNull(video.start(this, playing, 180_000, 540_000, "VortX", true) { true })
                }
                assertSame(prepared, slot.claim(target.id)?.episode)
            }
        }
    }
}
