package com.vortx.android.ui.viewmodel

import com.vortx.android.data.StreamLoadUpdate
import com.vortx.android.engine.NativeSourceSelection
import com.vortx.android.engine.VortxAccountScope
import com.vortx.android.engine.VortxNativeOwner
import com.vortx.android.model.Episode
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourceRequestFence
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
class ContinueWatchingPublicationTest {
    @Test fun anAutomaticRelistWaitsForOnlyTheFreshPublicationOfTheSamePress() = runTest {
        val session = Any()
        val owner = VortxNativeOwner(VortxAccountScope("fixture", "adult"), "adult", 7)
        fun selection(revision: Long) = NativeSourceSelection(session, owner.copy(selectionRevision = revision))
        for (episode in listOf("show:1:2", "show:1:3", null)) {
            val fence = SourceRequestFence("adult")
            val original = fence.begin("adult", episode)
            val active = MutableStateFlow(EpisodeSourceSettlement(original))
            val complete = MutableStateFlow<SourceRequestFence.Token?>(null)
            val lookup = ContinueWatchingLookup(original, 0)
            val calls = mutableListOf<Boolean>()
            val pending = async {
                lookup.resolve({ lookup.request === fence.currentToken() }) { fresh ->
                    calls += fresh
                    awaitRememberedPublication(lookup.request, active, complete, { fence.accepts(it, "adult") },
                        waitForWatched = episode == "show:1:3") { "current" }
                }
            }
            testScheduler.advanceTimeBy(1_500)
            val changed = fence.begin("adult", episode)
            lookup.started(changed, original, selection(0), selection(1))
            assertTrue(lookup.carriesPress(changed))
            assertFalse(lookup.carriesPress(original))
            active.value = EpisodeSourceSettlement(changed)
            val latest = fence.begin("adult", episode)
            lookup.started(latest, changed, selection(1), selection(2))
            active.value = EpisodeSourceSettlement(latest)
            complete.value = original
            runCurrent()
            assertFalse(pending.isCompleted)
            assertEquals(listOf(false, true), calls)
            complete.value = changed
            testScheduler.advanceTimeBy(5_000)
            assertFalse(pending.isCompleted)
            complete.value = latest
            assertEquals(latest to "current", pending.await())
            assertTrue(lookup.carriesPress(latest))
            lookup.cancel()
            assertFalse(lookup.carriesPress(latest))
        }
    }

    @Test fun explicitRequestsOwnerChangesAndCancellationNeverGetARelist() = runTest {
        for (event in listOf("explicit", "viewer", "session", "episode", "profile", "back", "cancel", "unchanged", "skipped")) {
            val session = Any()
            val owner = VortxNativeOwner(VortxAccountScope("fixture", "adult"), "adult", 7)
            val before = NativeSourceSelection(session, owner)
            val revised = if (event == "unchanged") owner else owner.copy(selectionRevision = 1)
            val after = NativeSourceSelection(if (event == "session") Any() else session,
                if (event == "viewer") revised.copy(profileID = "another") else revised)
            val fence = SourceRequestFence("adult")
            val first = fence.begin("adult", "two")
            val lookup = ContinueWatchingLookup(first, 0)
            var present = true
            var calls = 0
            val result = lookup.resolve<String>({ present && lookup.request === fence.currentToken() }) {
                calls++
                if (event == "skipped") fence.begin("adult", "three")
                val next = fence.begin(if (event == "profile") "other" else "adult", if (event == "episode") "three" else "two")
                lookup.started(next, first.takeUnless { event == "explicit" }, before, after)
                if (event == "back") present = false
                if (event == "cancel") lookup.cancel()
                null
            }
            assertNull(event, result)
            assertEquals(event, 1, calls)
        }
    }

    @Test fun continuousRelistingCannotKeepThePressAlivePastItsOuterDeadline() = runTest {
        val session = Any()
        val owner = VortxNativeOwner(VortxAccountScope("fixture", "adult"), "adult", 7)
        fun selection(revision: Long) = NativeSourceSelection(session, owner.copy(selectionRevision = revision))
        val fence = SourceRequestFence("adult")
        val lookup = ContinueWatchingLookup(null, 0)
        lookup.started(fence.begin("adult", "two"), null, null, selection(0))
        val result = lookup.resolve<String>({ true }) {
            val first = checkNotNull(lookup.request)
            kotlinx.coroutines.delay(10_000)
            lookup.started(fence.begin("adult", "two"), first, selection(first.generation), selection(first.generation + 1))
            null
        }
        assertNull(result)
        assertEquals(EpisodeResolutionBudget.OUTER_MS, testScheduler.currentTime)
    }

    @Test fun onlyOneCurrentDirectReplyFromTheConfirmedInstallationCanStart() {
        val source = SourceInstallation()
        val episode = Episode("two", "Second", 1, 2)
        val row = StreamSource("one", "Provider", "Second", url = "https://video.invalid/second.mkv",
            nativePlaybackToken = "second", sourceInstallation = source)
        val group = StreamGroup("Provider", listOf(row), "https://source.invalid/one")
        val reply = StreamLoadUpdate(listOf(group), 3, 4, terminal = false, selectionReady = false,
            sourcePublicationId = "batch", settledEpisodeSources = mapOf(source to episode))
        val film = reply.copy(settledEpisodeSources = emptyMap(), settledMovieSources = setOf(source))
        assertTrue(reply.confirmsContinueReply(episode, row))
        assertTrue(film.confirmsContinueReply(null, row))
        assertFalse(film.confirmsContinueReply(episode, row))
        assertFalse(reply.confirmsContinueReply(null, row))
        assertFalse(reply.confirmsContinueReply(episode.copy(episode = 3), row))
        assertFalse(reply.confirmsContinueReply(episode.copy(season = 2), row))
        assertFalse(reply.confirmsContinueReply(episode.copy(id = "other"), row))
        for (bad in listOf(reply.copy(timedOut = true), reply.copy(manualMovieRowsOnly = true),
            reply.copy(selectionOnly = true), reply.copy(sourcePublicationId = null),
            reply.copy(groups = listOf(group, group)), reply.copy(groups = listOf(group.copy(streams = listOf(row, row)))))) {
            assertFalse(bad.confirmsContinueReply(episode, row))
        }
        for (bad in listOf(row.copy(nativePlaybackToken = "other"), row.copy(sourceInstallation = SourceInstallation()),
            row.copy(liveEvidence = true), row.copy(requestHeaders = mapOf("X-Test" to "test")),
            row.copy(infoHash = "a".repeat(40)), row.copy(url = null), row.copy(communityJsTransport = true))) {
            assertFalse(reply.confirmsContinueReply(episode, bad))
            assertFalse(film.confirmsContinueReply(null, bad))
        }
    }

    @Test fun anEmptyContributorCompletionCanReleaseUnchangedRows() = runTest {
        val token = SourceRequestFence("owner").begin("owner", "show:1:2")
        val contributed = MutableStateFlow(false)
        val rows = MutableStateFlow("confirmed")
        val pending = async {
            awaitRememberedPublication(token, MutableStateFlow(EpisodeSourceSettlement(token)),
                MutableStateFlow(null), { true }, rows, mayUseAvailable = { _, _ -> contributed.value },
                contributorChanges = contributed.map { Unit }) { error("unrelated provider never settled") }
        }
        testScheduler.advanceTimeBy(12_000)
        assertFalse(pending.isCompleted)
        contributed.value = true
        assertEquals(token to "confirmed", pending.await())
        assertEquals(12_000L, testScheduler.currentTime)
    }

    @Test fun aPlayedRepairCanFollowOneChangedListButNeverAReplacementViewer() {
        val session = Any()
        val owner = VortxNativeOwner(VortxAccountScope("fixture", "adult"), "adult", 7)
        val original = NativeSourceSelection(session, owner)
        fun retry(live: VortxNativeOwner, identity: Any = session, settings: Boolean = false,
                  repeated: Boolean = false, played: Boolean = true) =
            mayRelistPlayingFile(original, NativeSourceSelection(identity, live), settings, repeated, played)
        val changed = owner.copy(selectionRevision = 1)
        assertTrue(retry(changed))
        assertTrue(retry(owner.copy(installationRevision = 1)))
        assertTrue(retry(owner, settings = true))
        assertFalse(retry(owner))
        assertFalse(retry(changed, repeated = true))
        assertFalse(retry(changed, played = false))
        assertFalse(retry(changed.copy(profileID = "other"), settings = true))
        assertFalse(retry(changed.copy(revision = 8), settings = true))
        assertFalse(retry(changed, identity = Any(), settings = true))
    }

    @Test fun aCardWithoutARecordKeepsOneProviderPastTwentySecondsOnlyForThisPress() = runTest {
        for (episode in listOf(null, "show:1:3")) for (event in listOf("single", "several", "left", "other")) {
            val start = testScheduler.currentTime
            val fence = SourceRequestFence("owner")
            val active = MutableStateFlow(EpisodeSourceSettlement())
            val complete = MutableStateFlow<SourceRequestFence.Token?>(null)
            var single: SourceRequestFence.Token? = null
            val pending = async {
                awaitRememberedPublication<String>(null, active, complete, { fence.accepts(it, "owner") },
                    soleProvider = { single != null && single === active.value.request }) { "ready" }
            }
            testScheduler.advanceTimeBy(100)
            val current = fence.begin("owner", episode)
            active.value = EpisodeSourceSettlement(current)
            single = when (event) {
                "several" -> null
                "other" -> SourceRequestFence("owner").begin("owner", episode)
                else -> current
            }
            if (event == "several" || event == "other") {
                assertNull(pending.await())
                assertEquals(EpisodeResolutionBudget.SOURCE_MS, testScheduler.currentTime - start)
            } else {
                testScheduler.advanceTimeBy(if (episode == null) 24_900L else 48_900L)
                assertFalse(pending.isCompleted)
                if (event == "left") active.value = EpisodeSourceSettlement(fence.begin("owner", episode))
                complete.value = current
                assertEquals(if (event == "left") null else current to "ready", pending.await())
            }
        }
    }

    @Test fun resumeAndUpNextKeepTheOriginalPressWhileTheWatchedProviderIsStillReading() = runTest {
        for (answer in listOf(10_000L, 30_000L, 50_000L)) {
            val start = testScheduler.currentTime
            val fence = SourceRequestFence("owner")
            val token = fence.begin("owner", "show:1:3")
            val active = MutableStateFlow(EpisodeSourceSettlement(token))
            val complete = MutableStateFlow<SourceRequestFence.Token?>(null)
            val rows = MutableStateFlow("rival")
            val pending = async {
                awaitRememberedPublication(token, active, complete, { fence.accepts(it, "owner") }, rows,
                    mayUseAvailable = { _, row -> row == "watched" }, waitForWatched = true) { "finished" }
            }
            testScheduler.advanceTimeBy(answer)
            assertFalse(pending.isCompleted)
            rows.value = "watched"
            assertEquals(token to "watched", pending.await())
            assertEquals(answer, testScheduler.currentTime - start)
        }
    }

    @Test fun aQuietProviderDoesNotHoldAConfirmedDirectReplyUntilThePressExpires() = runTest {
        for (condition in listOf("quiet", "late", "complete", "left", "replaced", "stale", "withdrawn")) {
            val fence = SourceRequestFence("owner")
            val token = fence.begin("owner", "show:1:3")
            val active = MutableStateFlow(EpisodeSourceSettlement(token))
            val complete = MutableStateFlow<SourceRequestFence.Token?>(null)
            val rows = MutableStateFlow(if (condition == "late") "pending" else "ready")
            val started = testScheduler.currentTime
            var present = true
            var checks = 0
            val pending = async {
                awaitRememberedPublication(token, active, complete, { present && fence.accepts(it, "owner") }, rows,
                    mayUseAvailable = { request, row ->
                        ++checks
                        request === token && row == "ready" && (condition != "stale" || checks == 1)
                    }) { "complete" }
            }
            testScheduler.advanceTimeBy(6_999)
            assertFalse(pending.isCompleted)
            assertEquals(0, checks)
            when (condition) {
                "complete" -> complete.value = token
                "left" -> present = false
                "replaced" -> active.value = EpisodeSourceSettlement(fence.begin("owner", token.targetId))
                "withdrawn" -> rows.value = "pending"
                "late" -> {
                    testScheduler.advanceTimeBy(501)
                    assertFalse(pending.isCompleted)
                    rows.value = "ready"
                }
            }
            when (condition) {
                "complete" -> assertEquals(token to "complete", pending.await())
                "quiet", "late" -> {
                    assertEquals(token to "ready", pending.await())
                    assertEquals(if (condition == "late") 7_500L else 7_000L, testScheduler.currentTime - started)
                    assertNull(complete.value)
                }
                else -> assertNull(pending.await())
            }
        }
    }

    @Test fun anApprovedEpisodeMayStartBeforeTheFinalUnrelatedReply() = runTest {
        val fence = SourceRequestFence("owner")
        val token = fence.begin("owner", "show:1:3")
        val active = MutableStateFlow(EpisodeSourceSettlement(token))
        val complete = MutableStateFlow<SourceRequestFence.Token?>(null)
        val rows = MutableStateFlow("other")
        val pending = async {
            awaitRememberedPublication(null, active, complete, { fence.accepts(it, "owner") }, rows,
                { request, row -> request === token && row == "watched" }) { error("Should not wait for all providers") }
        }
        runCurrent()
        assertFalse(pending.isCompleted)
        rows.value = "watched"
        runCurrent()
        assertTrue(pending.isCompleted)
        assertEquals(token to "watched", pending.await())
        assertNull(complete.value)
        assertEquals(0L, testScheduler.currentTime)
    }

    @Test fun replayedRowsCannotWinAfterOwnerOrEligibilityChanges() = runTest {
        for (switch in listOf(true, false)) {
            val fence = SourceRequestFence("owner")
            val token = fence.begin("owner", "show:1:3")
            val active = MutableStateFlow(EpisodeSourceSettlement(token))
            val complete = MutableStateFlow<SourceRequestFence.Token?>(null)
            val rows = MutableStateFlow("other")
            var checks = 0
            val pending = async {
                awaitRememberedPublication(token, active, complete, { fence.accepts(it, "owner") }, rows,
                    { _, row -> row == "watched" && ++checks == 1 }) { error("Invalidated click") }
            }
            runCurrent()
            if (switch) fence.invalidate("other")
            rows.value = "watched"
            assertNull(pending.await())
            assertEquals(if (switch) 0 else 2, checks)
            assertEquals(0L, testScheduler.currentTime)
        }
    }

    @Test fun absenceOrInvalidationNeverLetsAnUnverifiedPartialStart() = runTest {
        for (replace in listOf(false, true)) {
            val fence = SourceRequestFence("owner")
            val token = fence.begin("owner", "show:1:3")
            val active = MutableStateFlow(EpisodeSourceSettlement(token))
            val complete = MutableStateFlow<SourceRequestFence.Token?>(null)
            val rows = MutableStateFlow("other")
            val pending = async {
                awaitRememberedPublication(token, active, complete, { fence.accepts(it, "owner") }, rows,
                    { _, row -> row == "watched" }) { "settled" }
            }
            runCurrent()
            assertFalse(pending.isCompleted)
            if (replace) {
                active.value = EpisodeSourceSettlement(fence.begin("owner", token.targetId))
                rows.value = "watched"
            } else complete.value = token
            assertEquals(if (replace) null else token to "settled", pending.await())
        }
    }
}
