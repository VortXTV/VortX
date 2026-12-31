package com.vortx.android.player

import android.media.session.MediaController
import android.media.session.PlaybackState
import android.os.Looper
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import androidx.media3.session.MediaSession
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import com.vortx.android.model.Episode
import com.vortx.android.model.Playable
import java.lang.reflect.Proxy
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@RunWith(AndroidJUnit4::class)
class SystemEpisodeNextDeviceTest {
    @Test fun platformControllerExposesAndDispatchesStandardSkipToNextWithoutAQueue() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val fixture = Fixture()
        val invoked = CountDownLatch(1)
        lateinit var player: EngineSessionPlayer
        lateinit var session: MediaSession
        lateinit var controller: MediaController
        instrumentation.runOnMainSync {
            player = fixture.player(onNext = {
                fixture.requests.add(it)
                invoked.countDown()
            })
            player.publishFromEngine()
            session = MediaSession.Builder(instrumentation.targetContext, player).setId("system-next-test").build()
            controller = MediaController(instrumentation.targetContext, session.platformToken)
        }
        try {
            instrumentation.waitForIdleSync()
            val actions = checkNotNull(controller.playbackState).actions
            assertTrue(actions and PlaybackState.ACTION_SKIP_TO_NEXT != 0L)
            assertTrue(controller.queue.isNullOrEmpty())
            controller.transportControls.skipToNext()
            assertTrue(invoked.await(5, TimeUnit.SECONDS))
            assertEquals(listOf(fixture.episode), fixture.requests)
        } finally {
            instrumentation.runOnMainSync {
                session.release()
                player.release()
            }
        }
    }

    @Test fun singleItemMedia3NextDispatchesOnceThroughTheManualAction() = onPlayer { player, fixture ->
        assertTrue(player.isCommandAvailable(Player.COMMAND_SEEK_TO_NEXT))
        assertFalse(player.isCommandAvailable(Player.COMMAND_GET_TIMELINE))
        assertFalse(player.isCommandAvailable(Player.COMMAND_CHANGE_MEDIA_ITEMS))
        assertFalse(player.isCommandAvailable(Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM))
        assertEquals(1, player.mediaItemCount)
        assertFalse(player.hasNextMediaItem())

        player.seekToNext()
        player.seekToNext()
        assertEquals(listOf(fixture.episode), fixture.requests)
        assertEquals(emptyList<Long>(), fixture.seeks)

        player.seekTo(2_000L)
        assertEquals(listOf(2_000L), fixture.seeks)
    }

    @Test fun anOvertakenOfferCannotSkipOrBecomeASeek() = onPlayer { player, fixture ->
        val initialToken = player.nextToken
        fixture.offer = null
        player.seekToNext()
        assertTrue(fixture.requests.isEmpty())
        assertTrue(fixture.seeks.isEmpty())

        player.publishFromEngine()
        assertFalse(player.isCommandAvailable(Player.COMMAND_SEEK_TO_NEXT))
        fixture.offer = SystemNextOffer(fixture.episode, load = 2, seekRevision = 0)
        player.publishFromEngine()
        assertFalse(player.seekToPublishedNext(initialToken))
        assertTrue(player.seekToPublishedNext())
        assertEquals(listOf(fixture.episode), fixture.requests)
    }

    @Test fun systemForwardToTheEndDoesNotNeedAnotherPositionBeforeNext() = onPlayer { player, fixture ->
        val before = PlayerState(positionMs = 180_000, durationMs = 185_000, seekLoad = 4, seekRevision = 4,
            startupEvidence = PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK)
        fixture.state.value = before
        player.publishFromEngine()
        player.seekForward()
        val pending = fixture.state.value
        assertEquals(listOf(185_000L), fixture.seeks)
        assertTrue(fixture.endSeek.holdsProgress(pending))
        val end = pending.copy(hasEnded = true)
        assertTrue(fixture.endSeek.reached(end, end, fixture.intent.copy(sourceTerminal = true)))
    }

    private fun onPlayer(run: (EngineSessionPlayer, Fixture) -> Unit) {
        InstrumentationRegistry.getInstrumentation().runOnMainSync {
            val fixture = Fixture()
            val player = fixture.player()
            try {
                player.publishFromEngine()
                run(player, fixture)
            } finally {
                player.release()
            }
        }
    }

    private class Fixture {
        val episode = Episode("episode-2", "Episode two", 1, 2)
        var offer: SystemNextOffer<Episode>? = SystemNextOffer(episode, load = 1, seekRevision = 0)
        val requests = mutableListOf<Episode>()
        val seeks = mutableListOf<Long>()

        val state = MutableStateFlow(PlayerState(durationMs = 90_000))
        val endSeek = ViewerEndSeek()
        val intent = PlaybackIntentState()
        private val engine = PlayerEngine::class.java.let { type ->
            Proxy.newProxyInstance(type.classLoader, arrayOf(type)) { _, method, args ->
                when (method.name) {
                    "getState" -> state
                    "seekTo" -> {
                        val target = args.single() as Long
                        seeks.add(target)
                        val before = state.value
                        state.value = before.copy(seekPending = true, seekTargetMs = target, seekRevision = before.seekRevision + 1)
                        null
                    }
                    else -> error("Unexpected engine method: ${method.name}")
                }
            } as PlayerEngine
        }

        fun player(onNext: (Episode) -> Unit = { requests.add(it) }) = EngineSessionPlayer(
            engine, Playable("https://example.invalid/media", "Episode one"),
            setUserPlaying = {}, onUserSeek = {},
            onSeekIssued = { before, after -> endSeek.issued(before, after, intent) },
            looper = Looper.getMainLooper(), rewindInput = RewindInput(),
            readNext = { offer }, playNext = onNext,
        )
    }
}
