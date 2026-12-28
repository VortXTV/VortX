package com.vortx.android.player

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.MimeTypes
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.text.CueGroup
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.ByteArrayDataSource
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.MergingMediaSource
import androidx.media3.exoplayer.source.SilenceMediaSource
import androidx.media3.exoplayer.source.SingleSampleMediaSource
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/** Exercise the same renderer and single-sample handoff as ExoPlayerEngine without network or video hardware. */
@RunWith(AndroidJUnit4::class)
@androidx.annotation.OptIn(UnstableApi::class)
@Suppress("DEPRECATION")
class ExternalSubtitlePlaybackTest {
    @Test fun selectedWebVttSidecarEmitsCuesWithoutFailingPlayback() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val context = instrumentation.targetContext
        val subtitle = MediaItem.SubtitleConfiguration.Builder(Uri.parse("memory:///episode.vtt"))
            .setMimeType(MimeTypes.TEXT_VTT)
            .setSelectionFlags(C.SELECTION_FLAG_DEFAULT)
            .build()
        val bytes = "WEBVTT\n\n00:00:00.000 --> 00:00:01.500\nHello\n\n".toByteArray()
        val sidecar = SingleSampleMediaSource.Factory { ByteArrayDataSource(bytes) }
            .createMediaSource(subtitle, C.TIME_UNSET)
        val primary = SilenceMediaSource.Factory().setDurationUs(2_000_000).createMediaSource()
        val finished = CountDownLatch(1)
        var failure: PlaybackException? = null
        var player: ExoPlayer? = null
        try {
            instrumentation.runOnMainSync {
                val renderers = Media3PlaybackGain(context, PlaybackGain { false }, Media3RoutedAudio())
                val instance = ExoPlayer.Builder(context, renderers).build()
                player = instance
                instance.apply {
                    addListener(object : Player.Listener {
                        override fun onCues(cueGroup: CueGroup) {
                            if (cueGroup.cues.any { it.text?.toString() == "Hello" }) finished.countDown()
                        }

                        override fun onPlayerError(error: PlaybackException) {
                            failure = error
                            finished.countDown()
                        }
                    })
                    setMediaSource(MergingMediaSource(primary, sidecar))
                    prepare()
                    play()
                }
            }
            assertTrue("Timed out waiting for selected WebVTT cue", finished.await(10, TimeUnit.SECONDS))
            assertNull(failure?.cause?.toString(), failure)
        } finally {
            instrumentation.runOnMainSync { player?.release() }
        }
    }
}
