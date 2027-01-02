package com.vortx.android.player

import com.vortx.android.cast.CastSessionCoordinator
import com.vortx.android.player.extras.ExternalPlayerResults
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaybackIntentControllerTest {
    @Test fun tvModeConfirmationPausesOnceAndRestoresWithoutRewindingTheResumedFile() {
        val subject = PlaybackIntentController()
        val decoder = RecordingEngine()
        decoder.state.value = PlayerState(positionMs = 193_250L, seekLoad = 7)
        subject.bind(decoder)
        val switch = TvDisplaySwitch(subject, decoder, displayId = 2, targetModeId = 5)
        assertFalse(switch.observe(2, 1))
        assertFalse(switch.observe(3, 5))
        assertEquals(listOf("play"), decoder.actions)
        assertTrue(switch.observe(2, 5))
        assertTrue(switch.observe(2, 5))
        assertEquals(listOf("play", "pause"), decoder.actions)
        assertFalse(subject.snapshot().shouldPlay)
        switch.finish(resume = true)
        switch.finish(resume = true)
        assertEquals(listOf("play", "pause", "play"), decoder.actions)
        assertEquals(null, decoder.requested)
        assertEquals(193_250L, decoder.state.value.positionMs)
        assertEquals(0L, subject.snapshot().viewerIntentRevision)
    }

    @Test fun displayHoldNeverOverridesManualPauseOrIndependentBlockers() {
        for (reason in listOf("already paused", "toggle", "background", "focus", "terminal", "failed", "cancel")) {
            val subject = PlaybackIntentController()
            val decoder = RecordingEngine()
            subject.bind(decoder)
            if (reason == "already paused") subject.userPause()
            val switch = TvDisplaySwitch(subject, decoder, 2, 5)
            switch.observe(2, 5)
            when (reason) {
                "toggle" -> {
                    assertFalse(subject.snapshot().playOnToggle(currentlyPaused = true))
                    subject.userToggle(currentlyPaused = true)
                }
                "background" -> subject.setBlocked(PlaybackBlocker.BACKGROUND, true)
                "focus" -> subject.setBlocked(PlaybackBlocker.AUDIO_FOCUS, true)
                "terminal" -> subject.setSourceTerminal(true)
                "failed" -> decoder.state.value = decoder.state.value.copy(hasError = true)
            }
            switch.finish(resume = reason != "cancel")
            assertEquals(reason, 1, decoder.actions.count { it == "play" })
            assertFalse(reason, PlaybackBlocker.DISPLAY_CHANGE in subject.snapshot().blockers)
            if (reason == "toggle") {
                assertFalse(subject.snapshot().userWantsPlay)
                assertTrue(subject.snapshot().playOnToggle(currentlyPaused = true))
            }
        }
    }

    @Test fun aCancelledRequestAndAnIndependentlyPausedEngineNeverIssueTransportCommands() {
        val subject = PlaybackIntentController()
        val decoder = RecordingEngine()
        subject.bind(decoder)
        val cancelled = TvDisplaySwitch(subject, decoder, 2, 5)
        cancelled.finish(resume = false)
        assertFalse(cancelled.observe(2, 5))
        decoder.state.value = decoder.state.value.copy(isPaused = true)
        val confirmed = TvDisplaySwitch(subject, decoder, 2, 5)
        confirmed.observe(2, 5)
        confirmed.finish(resume = true)
        assertEquals(listOf("play"), decoder.actions)
    }

    @Test fun subtitleAndConversionRemountsDuringDisplayHoldFollowCurrentViewerIntent() {
        for (action in listOf("add subtitle", "convert", "convert then recover", "pause", "background")) {
            val subject = PlaybackIntentController()
            val file = com.vortx.android.model.Playable("https://media.example/video", "Episode", mountIdentity = Any())
            val decoder = RemountingEngine(file)
            subject.bind(decoder)
            val switch = TvDisplaySwitch(subject, decoder, 2, 5)
            val original = decoder.displayLoad()
            assertTrue(switch.observe(2, 5))
            if (action == "pause") subject.userPause()
            if (action == "background") subject.setBlocked(PlaybackBlocker.BACKGROUND, true)
            val revised = if (action.startsWith("convert")) file
                else withAdditionalExternalSubtitle(file, "https://media.example/subtitle.srt")
            decoder.mount(revised, remount = true)
            if (action == "convert then recover") decoder.mount(file, remount = true)
            assertEquals(action, original, decoder.displayLoad())
            assertTrue(decoder.state.value.isPaused)
            assertFalse(subject.snapshot().shouldPlay)
            switch.finish(resume = true)
            val plays = if (action == "pause" || action == "background") 1 else 2
            assertEquals(action, plays, decoder.actions.count { it == "play" })
            assertEquals(null, decoder.requested)
            assertEquals(13_217L, decoder.state.value.positionMs)
        }
    }

    @Test fun preparedOriginRetryReplacesTheSeekReceiptWithoutLosingAnActiveDisplayHold() {
        for (pause in listOf(false, true)) {
            val original = com.vortx.android.model.Playable("https://media.example/video", "Episode", mountIdentity = Any(),
                startPositionMs = 43_712L, transportUrl = "https://cdn.example/prepared")
            val subject = PlaybackIntentController()
            val decoder = RemountingEngine(original)
            subject.bind(decoder)
            val switch = TvDisplaySwitch(subject, decoder, 2, 5)
            val preparedLoad = decoder.state.value.seekLoad
            assertTrue(switch.observe(2, 5))
            if (pause) subject.userPause()

            val armed = com.vortx.android.player.warm.PreparedTransportFallback<Any>()
            val failed = Any()
            armed.arm(failed)
            assertFalse(armed.takeFallback(Any(), hasStartedPlaying = false))
            assertTrue(armed.takeFallback(failed, hasStartedPlaying = false))
            decoder.mount(original.copy(transportUrl = null), remount = false, retryOrigin = original)
            assertFalse(armed.takeFallback(failed, hasStartedPlaying = false))
            assertTrue(decoder.state.value.seekLoad > preparedLoad)
            assertEquals(decoder.state.value.seekLoad, decoder.state.value.seekRevision)
            assertEquals(original.startPositionMs, decoder.state.value.positionMs)
            assertTrue(decoder.state.value.isPaused)
            assertFalse(subject.snapshot().shouldPlay)
            switch.finish(resume = true)
            assertEquals(if (pause) 1 else 2, decoder.actions.count { it == "play" })
            assertEquals(null, decoder.requested)
        }
    }

    @Test fun onlyTheExactArmedPreparedItemCanKeepItsDisplayGenerationOnRetry() {
        val original = com.vortx.android.model.Playable("https://media.example/video", "Episode", mountIdentity = Any(),
            transportUrl = "https://cdn.example/prepared")
        val retry = original.copy(transportUrl = null)
        for ((origin, next) in listOf(null to retry, original.copy() to retry,
            original to retry.copy(url = "https://media.example/other"),
            original to retry.copy(mountIdentity = Any()), original to retry.copy(watchPartyVideoId = "different"))) {
            val subject = PlaybackIntentController()
            val decoder = RemountingEngine(original)
            subject.bind(decoder)
            val switch = TvDisplaySwitch(subject, decoder, 2, 5)
            assertTrue(switch.observe(2, 5))
            decoder.mount(next, remount = false, retryOrigin = origin)
            switch.finish(resume = true)
            assertEquals(listOf("play", "pause"), decoder.actions)
        }
    }

    @Test fun freshMedia3LoadsDoNotInheritDisplayHoldsEvenWhenTheUrlMatches() {
        val file = com.vortx.android.model.Playable("https://media.example/video", "Episode", mountIdentity = Any())
        for ((next, remount) in listOf(file to false, file.copy(mountIdentity = Any()) to true,
            file.copy(url = "https://media.example/other") to true,
            file.copy(watchPartyVideoId = "different-episode") to true,
            file.copy(playbackLease = AutoCloseable { }) to true)) {
            val subject = PlaybackIntentController()
            val decoder = RemountingEngine(file)
            subject.bind(decoder)
            val switch = TvDisplaySwitch(subject, decoder, 2, 5)
            val original = decoder.displayLoad()
            assertTrue(switch.observe(2, 5))
            decoder.mount(next, remount)
            assertFalse(original == decoder.displayLoad())
            switch.finish(resume = true)
            assertEquals(listOf("play", "pause"), decoder.actions)
            assertTrue(subject.snapshot().shouldPlay)
        }
    }

    private class RemountingEngine(private var file: com.vortx.android.model.Playable) :
        RecordingEngine(), TvDisplayLoadOwner {
        private val receipt = PlaybackSeekReceipt()
        private var generation = receipt.reset()
        init { state.value = PlayerState(seekLoad = generation, seekRevision = generation, positionMs = 13_217L) }
        override fun displayMediaGeneration() = generation

        fun mount(
            next: com.vortx.android.model.Playable,
            remount: Boolean,
            retryOrigin: com.vortx.android.model.Playable? = null,
        ) {
            val revision = receipt.reset()
            generation = media3DisplayGeneration(generation, revision, file, next,
                state.value.positionMs.takeIf { remount }, retryOrigin)
            file = next
            val position = if (retryOrigin != null) admittedResumePosition(next.startPositionMs) ?: 0L else state.value.positionMs
            state.value = freshPlayerStateForLoad().copy(seekLoad = revision, seekRevision = revision,
                isPaused = true, positionMs = position)
        }
    }

    @Test fun retiringAFileCancelsDisplayWorkWithoutTouchingItsSuccessor() {
        val subject = PlaybackIntentController()
        val original = RecordingEngine()
        subject.bind(original)
        val first = TvDisplaySwitch(subject, original, 2, 5)
        first.observe(2, 5)
        subject.unbind(original)
        assertTrue(subject.snapshot().shouldPlay)
        assertEquals(listOf("play", "pause"), original.actions)
        val next = RecordingEngine()
        subject.bind(next)
        val second = TvDisplaySwitch(subject, next, 2, 5)
        second.observe(2, 5)
        first.finish(resume = true)
        assertFalse(subject.snapshot().shouldPlay)
        assertEquals(listOf("play", "pause"), next.actions)
        next.state.value = next.state.value.copy(seekLoad = 1L)
        second.finish(resume = true)
        assertTrue(subject.snapshot().shouldPlay)
        assertEquals(listOf("play", "pause"), next.actions)
        val pending = TvDisplaySwitch(subject, next, 2, 5)
        next.state.value = next.state.value.copy(seekLoad = 2L)
        pending.observe(2, 5)
        pending.finish(resume = true)
        assertEquals(listOf("play", "pause"), next.actions)
    }

    @Test fun externalPauseChangesAfterLocalPlayAndPauseButNotAfterFocusOrLifecycle() {
        val subject = PlaybackIntentController()
        val decoder = RecordingEngine()
        subject.bind(decoder)
        subject.userPause()
        val handoff = subject.snapshot()
        for (blocker in listOf(PlaybackBlocker.BACKGROUND, PlaybackBlocker.AUDIO_FOCUS)) {
            subject.setBlocked(blocker, true)
            assertTrue(subject.ownsPause(decoder, handoff))
            subject.setBlocked(blocker, false)
        }
        assertEquals(handoff, subject.snapshot())
        val results = ExternalPlayerResults()
        var seek: Long? = null
        lateinit var callback: (Boolean, (String) -> Any?) -> Unit
        results.launch(60_000L, { subject.ownsPause(decoder, handoff) }, { seek = it }) { _, result ->
            callback = result
            { }
        }
        subject.userPlay()
        subject.userPause()
        assertFalse("The earlier handoff is stale even though the player is paused again", handoff == subject.snapshot())
        callback(true) { if (it == "position") 31_000L else null }
        assertEquals(null, seek)
        val latest = subject.snapshot()
        assertTrue(subject.ownsPause(decoder, latest))
        subject.userToggle(currentlyPaused = true)
        subject.userToggle(currentlyPaused = false)
        assertFalse(subject.ownsPause(decoder, latest))
        subject.unbind(decoder)
        assertFalse(subject.ownsPause(decoder, subject.snapshot()))
    }

    @Test fun followerNeverIssuesPlayToNewOrReplacementDecoderBeforeFreshHostIntent() {
        val subject = PlaybackIntentController()
        for (attempt in 1..2) {
            val next = RecordingEngine()
            subject.beginReplacementSource(followingHost = true)
            subject.bind(next)
            assertEquals(listOf("pause"), next.actions)
            assertTrue(subject.snapshot().blockers.isEmpty())
            subject.userPlay()
            assertEquals("play", next.actions.last())
        }
    }

    @Test fun `pause survives background foreground`() {
        val engine = RecordingEngine()
        val subject = PlaybackIntentController()
        subject.bind(engine)
        subject.userPause()
        subject.setBlocked(PlaybackBlocker.BACKGROUND, true)
        subject.setBlocked(PlaybackBlocker.BACKGROUND, false)
        assertFalse(subject.snapshot().shouldPlay)
        assertEquals("pause", engine.actions.last())
    }

    @Test fun `focus gain clears only focus ownership`() {
        val engine = RecordingEngine()
        val subject = PlaybackIntentController()
        subject.bind(engine)
        subject.setBlocked(PlaybackBlocker.AUDIO_FOCUS, true)
        subject.userPause()
        subject.setBlocked(PlaybackBlocker.AUDIO_FOCUS, false)
        assertFalse(subject.snapshot().shouldPlay)
    }

    @Test fun `cast and foreground remain independently blocked`() {
        val subject = PlaybackIntentController()
        subject.setBlocked(PlaybackBlocker.BACKGROUND, true)
        subject.setBlocked(PlaybackBlocker.CAST, true)
        subject.setBlocked(PlaybackBlocker.BACKGROUND, false)
        assertFalse(subject.snapshot().shouldPlay)
        subject.setBlocked(PlaybackBlocker.CAST, false)
        assertTrue(subject.snapshot().shouldPlay)
    }

    @Test fun `replacement engine immediately receives derived cast pause`() {
        val first = RecordingEngine()
        val second = RecordingEngine()
        val subject = PlaybackIntentController()
        subject.bind(first)
        subject.setBlocked(PlaybackBlocker.CAST, true)
        subject.bind(second)
        assertEquals(listOf("pause"), second.actions)
    }

    @Test fun `still watching remains applied across replacement`() {
        val subject = PlaybackIntentController()
        subject.setBlocked(PlaybackBlocker.STILL_WATCHING, true)
        val replacement = RecordingEngine()
        subject.bind(replacement)
        assertEquals(listOf("pause"), replacement.actions)
    }

    @Test fun `media session and pip pauses are durable user intent`() {
        val subject = PlaybackIntentController()
        subject.userPause()
        subject.setBlocked(PlaybackBlocker.SYSTEM, true)
        subject.setBlocked(PlaybackBlocker.SYSTEM, false)
        assertFalse(subject.snapshot().shouldPlay)
    }

    @Test fun `accepted replacement clears only the old terminal verdict and preserves a manual pause`() {
        val engine = RecordingEngine()
        val subject = PlaybackIntentController()
        subject.bind(engine)
        subject.userPause()
        subject.setSourceTerminal(true)

        subject.beginReplacementSource()

        assertFalse(subject.snapshot().userWantsPlay)
        assertFalse(subject.snapshot().sourceTerminal)
        assertFalse(subject.snapshot().shouldPlay)
        assertEquals("pause", engine.actions.last())
    }

    @Test fun `accepted replacement resumes only when the viewer had wanted playback`() {
        val engine = RecordingEngine()
        val subject = PlaybackIntentController()
        subject.bind(engine)
        subject.setSourceTerminal(true)

        subject.beginReplacementSource()

        assertTrue(subject.snapshot().userWantsPlay)
        assertFalse(subject.snapshot().sourceTerminal)
        assertTrue(subject.snapshot().shouldPlay)
        assertEquals("play", engine.actions.last())
    }

    @Test fun `toggle follows displayed pause while focus blocker hides user intent`() {
        val subject = PlaybackIntentController()
        subject.setBlocked(PlaybackBlocker.AUDIO_FOCUS, true)
        subject.userToggle(currentlyPaused = true)
        assertTrue(subject.snapshot().userWantsPlay)
        assertFalse(subject.snapshot().shouldPlay)
    }

    @Test fun `toggle follows displayed pause while still watching blocks playback`() {
        val subject = PlaybackIntentController(PlaybackIntentState(userWantsPlay = false))
        subject.setBlocked(PlaybackBlocker.STILL_WATCHING, true)
        subject.userToggle(currentlyPaused = true)
        assertTrue(subject.snapshot().userWantsPlay)
        assertFalse(subject.snapshot().shouldPlay)
    }

    @Test fun `multiple blockers clear independently`() {
        val subject = PlaybackIntentController()
        subject.setBlocked(PlaybackBlocker.CAST, true)
        subject.setBlocked(PlaybackBlocker.AUDIO_FOCUS, true)
        subject.setBlocked(PlaybackBlocker.CAST, false)
        assertFalse(subject.snapshot().shouldPlay)
        subject.setBlocked(PlaybackBlocker.AUDIO_FOCUS, false)
        assertTrue(subject.snapshot().shouldPlay)
    }

    @Test fun `delayed engine arriving in background cannot autoplay`() {
        val engine = RecordingEngine()
        val subject = PlaybackIntentController()
        prepareAndLoadEngine(
            engine = engine,
            playable = com.vortx.android.model.Playable("https://example.invalid/video.mkv", "Video"),
            lifecycleStarted = { false },
            pausePlaybackInBackground = { true },
            playbackIntent = subject,
            refreshAudioRoute = { engine.actions += "route" },
        )
        assertTrue(engine.actions.indexOf("background") < engine.actions.indexOf("load"))
        assertEquals("pause", engine.actions.last())
        subject.setBlocked(PlaybackBlocker.BACKGROUND, false)
        assertEquals("play", engine.actions.last())
    }

    @Test fun `background playback preference avoids transport blocker but keeps resource hook`() {
        val engine = RecordingEngine()
        val subject = PlaybackIntentController()
        prepareAndLoadEngine(
            engine,
            com.vortx.android.model.Playable("https://example.invalid/video.mkv", "Video"),
            lifecycleStarted = { false },
            pausePlaybackInBackground = { false },
            playbackIntent = subject,
        )
        assertTrue("resource hook must still run", "background" in engine.actions)
        assertTrue(subject.snapshot().shouldPlay)
        assertEquals("play", engine.actions.last())
    }

    @Test fun `stopped transition during async load wins before publication`() {
        val engine = RecordingEngine()
        val subject = PlaybackIntentController()
        var sample = 0
        prepareAndLoadEngine(
            engine,
            com.vortx.android.model.Playable("https://example.invalid/video.mkv", "Video"),
            lifecycleStarted = { sample++ == 0 },
            pausePlaybackInBackground = { true },
            playbackIntent = subject,
        )
        assertFalse(subject.snapshot().shouldPlay)
        assertEquals("pause", engine.actions.last())
        assertTrue(engine.actions.lastIndexOf("background") > engine.actions.indexOf("load"))
    }

    @Test fun `audio focus authority blocks initial engine before request completes`() {
        val subject = PlaybackIntentController()
        val focus = AudioFocusIntentAuthority(subject)
        val generation = focus.beginRequest()
        val engine = RecordingEngine()
        subject.bind(engine)
        assertEquals("pause", engine.actions.last())
        focus.onDeniedDelayedOrLost(generation)
        focus.abandon(generation)
        assertFalse(subject.snapshot().shouldPlay)
    }

    @Test fun `replacement gap retains focus blocker until current generation gains`() {
        val subject = PlaybackIntentController()
        val focus = AudioFocusIntentAuthority(subject)
        val generation = focus.beginRequest()
        subject.bind(RecordingEngine())
        val replacement = RecordingEngine()
        subject.bind(replacement)
        assertEquals("pause", replacement.actions.last())
        focus.onGrantedOrGained(generation)
        assertEquals("play", replacement.actions.last())
        focus.onDeniedDelayedOrLost(generation)
        assertEquals("pause", replacement.actions.last())
    }

    @Test fun `stale focus callbacks cannot mutate successor generation`() {
        val subject = PlaybackIntentController()
        val focus = AudioFocusIntentAuthority(subject)
        val stale = focus.beginRequest()
        val current = focus.beginRequest()
        focus.onGrantedOrGained(stale)
        assertFalse(subject.snapshot().shouldPlay)
        focus.onDeniedDelayedOrLost(stale)
        focus.abandon(stale)
        assertFalse(subject.snapshot().shouldPlay)
        focus.onGrantedOrGained(current)
        assertTrue(subject.snapshot().shouldPlay)
    }

    @Test fun `stop at explicit publication suspension is reconciled before exposure`() = runBlocking {
        val engine = RecordingEngine()
        val subject = PlaybackIntentController()
        subject.bind(engine)
        val atBoundary = CompletableDeferred<Unit>()
        val releaseBoundary = CompletableDeferred<Unit>()
        var started = true
        var published = false
        val job = launch {
            reconcileAndPublishEngine(
                engine = engine,
                lifecycleStarted = { started },
                pausePlaybackInBackground = { true },
                playbackIntent = subject,
                beforePublication = {
                    atBoundary.complete(Unit)
                    releaseBoundary.await()
                },
                publish = { published = true },
            )
        }
        atBoundary.await()
        started = false
        releaseBoundary.complete(Unit)
        job.join()
        assertTrue(published)
        assertFalse(subject.snapshot().shouldPlay)
        assertEquals("pause", engine.actions.last())
        assertTrue("resource hook precedes publication", "background" in engine.actions)
    }

    @Test fun `a revoked download policy cannot reach the first decoder load`() {
        val engine = RecordingEngine()
        var current = true
        val loaded = prepareAndLoadEngine(
            engine = engine,
            playable = com.vortx.android.model.Playable("file:///fixture.mkv", "Video"),
            lifecycleStarted = { true },
            pausePlaybackInBackground = { true },
            playbackIntent = PlaybackIntentController(),
            mayStart = { current },
            refreshAudioRoute = { current = false },
        )
        assertFalse(loaded)
        assertFalse("load" in engine.actions)
    }

    @Test fun `a revoked download policy prevents reconciliation and engine exposure`() = runBlocking {
        val engine = RecordingEngine()
        var current = true
        var published = false
        reconcileAndPublishEngine(
            engine = engine,
            lifecycleStarted = { true },
            pausePlaybackInBackground = { true },
            playbackIntent = PlaybackIntentController(),
            beforePublication = { current = false },
            mayStart = { current },
            publish = { published = true },
        )
        assertFalse(published)
        assertTrue(engine.actions.isEmpty())
    }

    @Test fun `a route change replacing a decoder cannot hand control back to the old decoder`() {
        val subject = PlaybackIntentController()
        val old = RecordingEngine()
        val current = RecordingEngine()
        subject.userPause()
        val loaded = prepareAndLoadEngine(old, com.vortx.android.model.Playable("file:///video", "Video", startPositionMs = 45_000),
            lifecycleStarted = { true }, pausePlaybackInBackground = { true }, playbackIntent = subject,
            refreshAudioRoute = { subject.bind(current) })
        subject.userPlay()
        assertFalse(loaded)
        assertFalse("load" in old.actions)
        assertFalse("play" in old.actions)
        assertEquals(listOf("pause", "play"), current.actions)
    }

    @Test fun `a late publication cannot claim or resume the replacement decoder`() = runBlocking {
        val subject = PlaybackIntentController()
        val old = RecordingEngine()
        val current = RecordingEngine()
        subject.userPause()
        subject.bind(old)
        var published = false
        reconcileAndPublishEngine(old, { false }, { true }, subject,
            beforePublication = { subject.bind(current) }, publish = { published = true })
        assertFalse(published)
        assertTrue(subject.snapshot().blockers.isEmpty())
        subject.userPlay()
        assertEquals(listOf("pause"), old.actions)
        assertEquals(listOf("pause", "play"), current.actions)
    }

    @Test fun `pause at a resume point or near the end survives route refresh focus regain and a reopen`() {
        for (position in listOf(45_000L, 99_500L)) {
            val subject = PlaybackIntentController()
            val focus = AudioFocusIntentAuthority(subject)
            val first = focus.beginRequest()
            val old = RecordingEngine()
            subject.bind(old)
            subject.userPause()
            focus.onGrantedOrGained(first)
            subject.reapplyIfBound(old, pauseOnly = true)
            subject.unbind(old)
            val afterExit = old.actions.toList()
            val next = focus.beginRequest()
            val reopened = RecordingEngine()
            val playable = com.vortx.android.model.Playable("file:///video", "Video", startPositionMs = position)
            assertTrue(prepareAndLoadEngine(reopened, playable, { true }, { true }, subject, refreshAudioRoute = {
                reopened.actions += "route"
                focus.onGrantedOrGained(first)
            }))
            subject.unbind(old)
            focus.onGrantedOrGained(next)
            assertFalse(subject.reapplyIfBound(old))
            assertTrue(subject.reapplyIfBound(reopened, pauseOnly = true))
            assertEquals(afterExit, old.actions)
            assertFalse("play" in reopened.actions)
            assertEquals("pause", reopened.actions.last())
            subject.userPlay()
            assertEquals(listOf("play"), reopened.actions.filter { it == "play" })
        }
    }

    @Test fun `a decoder released from the route callback is never loaded or published`() = runBlocking {
        val subject = PlaybackIntentController()
        val old = RecordingEngine()
        subject.userPause()
        assertFalse(prepareAndLoadEngine(old, com.vortx.android.model.Playable("file:///video", "Video"),
            { true }, { true }, subject, refreshAudioRoute = { subject.unbind(old) }))
        reconcileAndPublishEngine(old, { true }, { true }, subject, publish = { error("released") })
        subject.userPlay()
        assertEquals(listOf("pause"), old.actions)
    }

    @Test fun `confirmed receiver pause and play replace the local choice without an intermediate play`() {
        for (remotePlay in listOf(false, true)) {
            val engine = RecordingEngine()
            val subject = PlaybackIntentController(PlaybackIntentState(userWantsPlay = !remotePlay))
            subject.bind(engine)
            val cast = CastSessionCoordinator { }
            val session = Any()
            cast.select("owner")
            check(cast.chooseRoute("owner", "route", 0L))
            cast.starting(session, "route", 1L)
            val ticket = cast.started(session, Any(), "route", 2L, session)!!
            check(cast.begin(ticket, "load", 3L, "https://fixture.invalid/vod", subject.localIntentToken()))
            fun status(play: Boolean, time: Long) {
                cast.freshStatus(ticket.binding, CastSessionCoordinator.Status("load", time, 2_000_000L,
                    playing = play, paused = !play, buffering = false), time)
            }
            status(!remotePlay, 250L)
            subject.setBlocked(PlaybackBlocker.CAST, true)
            status(remotePlay, 543L)
            cast.retire(true)
            val handback = cast.takeResume("owner")!!
            assertEquals(543L, handback.positionMs)
            engine.actions.clear()
            subject.finishCast(engine, handback.localIntentAtLoad, handback.wantsPlay)
            assertEquals(listOf(if (remotePlay) "play" else "pause"), engine.actions)
            assertEquals(remotePlay, subject.snapshot().shouldPlay)
        }
    }

    @Test fun `later local commands including repeats take priority while focus changes do not`() {
        for (play in listOf(false, true)) {
            val engine = RecordingEngine()
            val subject = PlaybackIntentController(PlaybackIntentState(userWantsPlay = play))
            subject.bind(engine)
            val request = subject.localIntentToken()
            subject.setBlocked(PlaybackBlocker.CAST, true)
            if (play) subject.userPlay() else subject.userPause()
            subject.finishCast(engine, request, !play)
            assertEquals(play, subject.snapshot().shouldPlay)
        }
    }

    @Test fun `receiver play waits for every blocker and cannot release a replacement engine`() {
        val engine = RecordingEngine()
        val subject = PlaybackIntentController(PlaybackIntentState(userWantsPlay = false))
        subject.bind(engine)
        val request = subject.localIntentToken()
        PlaybackBlocker.entries.forEach { subject.setBlocked(it, true) }
        subject.setSourceTerminal(true)
        subject.finishCast(RecordingEngine(), request, true)
        assertTrue(PlaybackBlocker.CAST in subject.snapshot().blockers)
        assertFalse(subject.snapshot().userWantsPlay)
        subject.finishCast(engine, request, true)
        assertTrue(subject.snapshot().userWantsPlay)
        assertEquals(PlaybackBlocker.entries.toSet() - PlaybackBlocker.CAST, subject.snapshot().blockers)
        PlaybackBlocker.entries.forEach { subject.setBlocked(it, false) }
        assertFalse(subject.snapshot().shouldPlay)
        assertFalse("play" in engine.actions)
        subject.setSourceTerminal(false)
        assertEquals("play", engine.actions.last())
    }

    @Test fun repeatedRemotePressesUseTheOutstandingTargetUntilTheClockSettles() {
        val engine = RecordingEngine()
        val pending = PlayerState(positionMs = 40_000, durationMs = 120_000, seekPending = true, seekTargetMs = 50_000)
        engine.state.value = pending
        engine.seekBy(10_000)
        assertEquals(60_000L, engine.requested)
        engine.seekBy(-10_000)
        assertEquals(40_000L, engine.requested)
        engine.state.value = pending.copy(positionMs = 53_000, seekPending = false)
        engine.seekBy(10_000)
        assertEquals(63_000L, engine.requested)
        engine.seekBy(Long.MAX_VALUE)
        assertEquals(120_000L, engine.requested)
        engine.seekBy(Long.MIN_VALUE)
        assertEquals(0L, engine.requested)
    }

    private open class RecordingEngine : PlayerEngine {
        override val state = MutableStateFlow(PlayerState())
        val actions = mutableListOf<String>()
        override fun load(playable: com.vortx.android.model.Playable) { actions += "load" }
        override fun play() { actions += "play" }
        override fun pause() { actions += "pause" }
        override fun togglePause() = Unit
        var requested: Long? = null
        override fun seekTo(positionMs: Long) { requested = positionMs }
        override fun setPlaybackSpeed(speed: Float) = Unit
        override fun selectAudioTrack(id: Int) = Unit
        override fun selectSubtitleTrack(id: Int?) = Unit
        override fun addExternalSubtitle(url: String) = Unit
        override fun setSubtitleDelay(seconds: Double) = Unit
        override fun onEnterBackground() { actions += "background" }
        override fun onEnterForeground() = Unit
        override fun release() = Unit
        @androidx.compose.runtime.Composable
        override fun VideoSurface(
            modifier: androidx.compose.ui.Modifier,
            emberArgb: Int,
            scaleMode: VideoScaleMode,
        ) = Unit
    }
}
