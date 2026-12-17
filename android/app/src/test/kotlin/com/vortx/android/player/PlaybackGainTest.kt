package com.vortx.android.player

import android.media.AudioFormat
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.PI
import kotlin.math.sin
import kotlin.math.sqrt
import org.junit.Assert.*
import org.junit.Test

class PlaybackGainTest {
    @Test fun nightCompressesTheLevelOfASustainedToneWithoutFlatteningItsWaveform() {
        val rate = 48000
        val frames = rate / 2
        val original = buffer(frames)
        for (frame in 0 until frames) {
            original.putShort((16384 * sin(2 * PI * 100 * frame / rate)).toInt().toShort())
        }
        original.flip()
        LimitedPcm16(1, rate).write(original, SessionAudioPreset.NIGHT, boost = false) { data ->
            // The 4:1 curve maps 12 dB above threshold to 3 dB above it. Reference the
            // fundamental after settling, with a small allowance for release between peaks.
            var residual = 0.0
            var reference = 0.0
            var peak = 0
            for (frame in 0 until frames) {
                val actual = data.short.toInt()
                if (frame < rate / 10) continue
                val tone = original.getShort(2 * frame) / sqrt(8.0)
                residual += (actual - tone) * (actual - tone)
                reference += tone * tone
                peak = maxOf(peak, abs(actual))
            }
            val error = sqrt(residual / reference)
            assertTrue("relative error for a steady 100 Hz tone = $error", error < 0.012)
            assertTrue(peak in 5700..5900)
            true
        }
    }

    @Test fun nightReleasesSmoothlyAndTheNextSelectionStartsWithoutTheOldPeak() {
        val output = LimitedPcm16(1, 48000)
        fun sample(value: Int, scope: Any): Int {
            val original = buffer(1).putShort(value.toShort()).apply { flip() }
            var result = 0
            output.write(original, SessionAudioPreset.NIGHT, boost = false, scope = scope) {
                result = it.short.toInt()
                true
            }
            return result
        }
        val first = Any()
        assertEquals(1000, sample(1000, first))
        sample(30000, first)
        assertTrue(sample(1000, first) in 200..300)
        val quiet = buffer(48000).apply { repeat(48000) { putShort(1000) }; flip() }
        output.write(quiet, SessionAudioPreset.NIGHT, boost = false, scope = first) { data ->
            var previous = 0
            while (data.hasRemaining()) {
                val next = data.short.toInt()
                assertTrue(next in previous..1000)
                previous = next
            }
            assertEquals(1000, previous)
            true
        }
        sample(30000, first)
        assertEquals(1000, sample(1000, Any()))
    }

    @Test fun nightKeepsOnlyAcceptedStereoFramesWhenTheSinkPausesOrThrows() {
        fun play(accepted: Int?, fail: Boolean): List<Int> {
            val input = buffer(10).apply {
                for (value in listOf(200, 9000, 1000, 30000, 750)) putShort(value.toShort()).putShort((-value / 2).toShort())
                flip()
            }
            val output = LimitedPcm16(2)
            val result = mutableListOf<Int>()
            fun copy(source: ByteBuffer, count: Int) = repeat(count) { result.add(source.short.toInt()) }
            if (accepted != null) {
                val failure = java.io.IOException()
                val error = runCatching {
                    output.write(input, SessionAudioPreset.NIGHT, boost = false) {
                        copy(it, 2 * accepted)
                        if (fail) throw failure
                        false
                    }
                }.exceptionOrNull()
                assertSame(if (fail) failure else null, error)
                assertEquals(accepted * 4, input.position())
            }
            output.write(input, SessionAudioPreset.NIGHT, boost = false) { copy(it, it.remaining() / 2); true }
            return result
        }
        val single = play(null, false)
        assertTrue(single[4] < 1000)
        for (accepted in 0..4) for (fail in listOf(false, true)) assertEquals(single, play(accepted, fail))
    }

    @Test fun aThrowingOutputCommitsOnlyTheSpeechFramesItConsumed() {
        fun play(accepted: Int?): List<Int> {
            val original = buffer(4).putShort(25000).putShort(-4500).putShort(9000).putShort(0).apply { flip() }
            val gain = PlaybackGain { true }
            val key = Any()
            gain.attach(key) { 1 }
            assertTrue(gain.select(SessionAudioPreset.DIALOGUE, gain.presetState()))
            val limiter = LimitedPcm16(1)
            val output = mutableListOf<Int>()
            if (accepted != null) {
                val error = java.io.IOException("output unavailable")
                assertSame(error, runCatching {
                    gain.write(key, limiter, original) { data ->
                        repeat(accepted) { output.add(data.short.toInt()) }
                        throw error
                    }
                }.exceptionOrNull())
                assertEquals(accepted * 2, original.position())
            }
            assertTrue(gain.write(key, limiter, original) { data ->
                while (data.hasRemaining()) output.add(data.short.toInt())
                true
            })
            return output
        }
        for (count in 0..3) assertEquals(play(null), play(count))
    }

    @Test fun nightKeepsQuietSamplesAndReducesPeaksWithoutBreakingStereoOrBoost() {
        val key = Any()
        val gain = PlaybackGain { true }
        val limiter = LimitedPcm16(2)
        gain.attach(key) { 5 }
        assertTrue(gain.select(SessionAudioPreset.NIGHT, gain.presetState()))
        val pcm = buffer(6).putShort(1000).putShort(-1000).putShort(30000).putShort(-15000)
            .putShort(Short.MIN_VALUE).putShort(Short.MAX_VALUE).apply { flip() }
        assertTrue(gain.write(key, limiter, pcm) {
            assertEquals(1000, it.short.toInt())
            assertEquals(-1000, it.short.toInt())
            val loud = it.short.toInt()
            assertTrue(loud in 4097..15000)
            assertTrue(abs(loud + 2 * it.short.toInt()) <= 1)
            assertTrue(it.short.toInt() in -15000..-4097)
            assertTrue(it.short.toInt() in 4097..15000)
            true
        })
        assertEquals(30000, pcm.getShort(4).toInt())
        assertTrue(gain.toggle(requireNotNull(gain.offer())))
        assertEquals(SessionAudioPreset.NIGHT, gain.presetState().selected)
        assertTrue(gain.select(SessionAudioPreset.NORMAL, gain.presetState()))
        assertTrue(gain.enabledFor(key))
    }

    @Test fun dialogueTargetsSpeechWithHeadroomAndPartialWritesMatchOneShot() {
        fun render(hz: Int, chunk: Int, level: Int = 10000): List<Int> {
            val samples = 2400
            val input = buffer(samples * 2)
            for (i in 0 until samples) {
                input.putShort((sin(2 * PI * hz * i / 48000.0) * level).toInt().toShort()).putShort(0)
            }
            input.flip()
            val key = Any()
            val gain = PlaybackGain { true }
            val limiter = LimitedPcm16(2, 48000)
            gain.attach(key) { 1 }
            assertTrue(gain.select(SessionAudioPreset.DIALOGUE, gain.presetState()))
            val written = mutableListOf<Int>()
            while (input.hasRemaining()) {
                gain.write(key, limiter, input) { data ->
                    repeat(minOf(chunk, data.remaining() / 4)) {
                        written.add(data.short.toInt())
                        assertEquals(0, data.short.toInt())
                    }
                    !data.hasRemaining()
                }
            }
            return written
        }
        val band = render(1800, 2400)
        assertEquals(band, render(1800, 113))
        assertTrue(band.max() in 13900..14200)
        assertTrue(render(100, 2400).max() < 10500)
        assertTrue(render(1800, 2400, 32767).all { abs(it) <= 31130 })
    }

    @Test fun staleSoundControlsDoNotReachAnotherOutputOrReuseDialogueHistory() {
        val key = Any()
        var owner = true
        var device = 7
        val gain = PlaybackGain { owner }
        val limiter = LimitedPcm16(1)
        assertFalse(gain.presetState().canSelect(SessionAudioPreset.DIALOGUE))
        gain.attach(key, 0) { device }
        assertFalse(gain.presetState().canSelect(SessionAudioPreset.NIGHT))
        assertNotNull(gain.offer())
        gain.attach(key) { device }
        val first = gain.presetState()
        assertTrue(gain.select(SessionAudioPreset.DIALOGUE, first))
        assertFalse(gain.select(SessionAudioPreset.NIGHT, first))
        val pulse = buffer(1).putShort(8000).apply { flip() }
        gain.write(key, limiter, pulse) { it.short; true }
        val old = gain.presetState()
        device = 8
        val untouched = buffer(1).putShort(24000).apply { flip() }
        gain.write(key, limiter, untouched) { assertSame(untouched, it); it.short; true }
        assertFalse(gain.select(SessionAudioPreset.NIGHT, old))
        assertEquals(SessionAudioPreset.NORMAL, gain.presetState().selected)
        assertTrue(gain.select(SessionAudioPreset.DIALOGUE, gain.presetState()))
        val silence = buffer(1).putShort(0).apply { flip() }
        gain.write(key, limiter, silence) { assertEquals(0, it.short.toInt()); true }
        owner = false
        assertFalse(gain.presetState().canSelect(SessionAudioPreset.NIGHT))
        gain.detach()
        owner = true
        gain.attach(Any()) { device }
        assertFalse(gain.select(SessionAudioPreset.NIGHT, old))
        assertEquals(SessionAudioPreset.NORMAL, gain.presetState().selected)
    }

    @Test fun queuedSpeechSamplesWaitForActualConsumptionAndRetiredOwnersNeverGetProcessedBytes() {
        val gain = PlaybackGain { true }
        val key = Any()
        val limiter = LimitedPcm16(1, 44100)
        gain.attach(key, 44100) { 4 }
        assertTrue(gain.select(SessionAudioPreset.DIALOGUE, gain.presetState()))
        val pulse = buffer(1).putShort(20000).apply { flip() }
        val offered = mutableListOf<Int>()
        assertFalse(gain.write(key, limiter, pulse) { offered += it.getShort(0).toInt(); false })
        val peek = offered.single()
        assertTrue(peek > 20000)
        assertEquals(0, pulse.position())
        gain.write(key, limiter, pulse) { assertEquals(peek, it.short.toInt()); true }
        val original = buffer(1).putShort(18000).apply { flip() }
        gain.attach(Any(), 44100) { 4 }
        assertTrue(gain.select(SessionAudioPreset.NIGHT, gain.presetState()))
        gain.write(key, limiter, original) { assertSame(original, it); it.short; true }
    }

    @Test fun onlyDecodedLocalMonoOrStereoCanEnterTheLimiter() {
        fun allowed(encoding: Int = AudioFormat.ENCODING_PCM_16BIT, mask: Int = AudioFormat.CHANNEL_OUT_STEREO,
                    tunnel: Boolean = false, offload: Boolean = false) =
            limitedPcmChannels(encoding, mask, tunnel, offload)
        assertEquals(1, allowed(mask = AudioFormat.CHANNEL_OUT_MONO))
        assertEquals(2, allowed())
        assertNull(allowed(mask = AudioFormat.CHANNEL_OUT_5POINT1))
        assertNull(allowed(tunnel = true))
        assertNull(allowed(offload = true))
        for (encoded in listOf(AudioFormat.ENCODING_AC3, AudioFormat.ENCODING_E_AC3, AudioFormat.ENCODING_IEC61937,
            AudioFormat.ENCODING_PCM_FLOAT, AudioFormat.ENCODING_INVALID)) assertNull(allowed(encoding = encoded))
    }

    @Test fun everyPcm16ValueIsMonotoneWithinHeadroomAndQuietDialogueGetsLouder() {
        val input = buffer(65536)
        for (x in -32768..32767) input.putShort(x.toShort())
        input.flip()
        val limiter = LimitedPcm16(1)
        assertTrue(limiter.write(input) { data ->
            var previous = -31130
            for (x in -32768..32767) {
                val y = data.short.toInt()
                assertTrue(y >= previous && abs(y) <= 31130)
                if (x == 0) assertEquals(0, y)
                if (abs(x) == 1000) assertTrue(abs(y) in 1390..1400)
                previous = y
            }
            true
        })
        assertFalse(input.hasRemaining())
    }

    @Test fun stereoBalanceOriginalBytesAndPartialOutputConsumptionSurviveRetry() {
        val original = buffer(6).putShort(42).putShort(43).putShort(30000).putShort(15000)
            .putShort(1000).putShort(-1000)
        original.flip()
        original.position(4)
        val input = original.asReadOnlyBuffer().order(ByteOrder.nativeOrder())
        val limiter = LimitedPcm16(2)
        assertFalse(limiter.write(input) { data ->
            val left = data.short.toInt()
            val right = data.short.toInt()
            assertTrue(abs(left - 2 * right) <= 1)
            false
        })
        assertEquals(8, input.position())
        assertTrue(limiter.write(input) { data ->
            assertEquals(1399, data.short.toInt())
            assertEquals(-1399, data.short.toInt())
            true
        })
        assertEquals(12, input.position())
        assertEquals(30000, original.getShort(4).toInt())
        assertEquals(1000, original.getShort(8).toInt())
    }

    @Test fun boostIsBoundToTheCurrentOutputOwnerAndFreshDeviceOnly() {
        var live = true
        var device: Int? = 11
        val gain = PlaybackGain { live }
        val first = Any()
        val second = Any()
        assertNull(gain.offer())
        gain.attach(first) { device }
        val old = requireNotNull(gain.offer())
        assertFalse(old.enabled)
        assertFalse(gain.enabledFor(first))
        assertTrue(gain.toggle(old))
        assertFalse(gain.toggle(old))
        assertTrue(gain.enabledFor(first))
        assertTrue(gain.toggle(requireNotNull(gain.offer())))
        assertFalse(gain.enabledFor(first))
        assertTrue(gain.toggle(requireNotNull(gain.offer())))
        device = 12
        assertFalse(gain.enabledFor(first))
        device = 11
        assertFalse(gain.enabledFor(first))
        assertFalse(gain.toggle(old))
        val beforeStop = requireNotNull(gain.offer())
        gain.invalidate()
        assertFalse(gain.toggle(beforeStop))
        gain.attach(second) { device }
        gain.detach(first)
        assertTrue(gain.toggle(requireNotNull(gain.offer())))
        gain.invalidate(first)
        assertFalse(gain.enabledFor(first))
        assertTrue(gain.enabledFor(second))
        device = null
        assertFalse(gain.enabledFor(second))
        assertNull(gain.offer())
        device = 11
        assertTrue(gain.toggle(requireNotNull(gain.offer())))
        live = false
        assertFalse(gain.enabledFor(second))
        assertNull(gain.offer())
        live = true
        assertFalse(gain.enabledFor(second))
        gain.detach(second)
        assertNull(gain.offer())
    }

    @Test fun theOutputReceivesOriginalBytesBeforeOptInAndAsSoonAsTheDeviceChanges() {
        val key = Any()
        var device = 3
        val gain = PlaybackGain { true }
        val limiter = LimitedPcm16(1)
        gain.attach(key) { device }
        fun sample(boosted: Boolean) {
            val original = buffer(1).putShort(1000)
            original.flip()
            assertTrue(gain.write(key, limiter, original) { sent ->
                assertEquals(!boosted, sent === original)
                assertEquals(if (boosted) 1399 else 1000, sent.short.toInt())
                true
            })
            assertFalse(original.hasRemaining())
        }
        sample(false)
        assertTrue(gain.toggle(requireNotNull(gain.offer())))
        sample(true)
        device = 4
        sample(false)
        device = 3
        sample(false)
    }

    @Test fun theSharedPlayerConnectsTheLiveSettingsRowsToDistinctAdapters() {
        val root = java.io.File("src/main/kotlin/com/vortx/android")
        for (host in listOf("ui/VortXApp.kt", "ui/tv/TvApp.kt")) {
            assertTrue(java.io.File(root, host).readText().contains("PlayerScreen("))
        }
        fun source(name: String) = java.io.File(root, "player/$name.kt").readText()
        val screen = source("PlayerScreen")
        val chrome = source("PlayerChrome")
        assertTrue("ControlSheet.SUBTITLE_SETTINGS }?.option()" in chrome)
        assertTrue("ControlSheet.AUDIO_SETTINGS }?.option()" in chrome)
        assertTrue("admitCaptionAction { engine.toggleCaptionOverride(shown) }" in screen)
        assertTrue("engine.toggleVolumeBoost(shown)" in screen)
        assertTrue("engine.invalidateVolumeBoost()" in screen.substringAfter("onRouteInvalidated = {").substringBefore("routeChangedAtMs ="))
        assertTrue("Media3PlaybackGain(context, gain, routedAudio)" in source("ExoPlayerEngine"))
        val adapter = source("Media3PlaybackGain")
        assertTrue("limitedPcmChannels(config.encoding, config.channelMask, config.isTunneling, config.isOffload)" in adapter)
        assertTrue("track.routedDevices.singleOrNull()" in adapter && "track.routedDevice" in adapter)
        assertTrue("gain.write(track, limiter, buffer) { output.write(it, frames, presentationTimeUs) }" in adapter)
        assertFalse("setVolume(" in adapter || "setStreamVolume(" in adapter)
        val mpv = java.io.File("src/full/kotlin/com/vortx/android/player/mpv/MpvPlayer.kt").readText()
        assertTrue("metadataLoadIdentity.capture" in mpv.substringAfter("private val authoredCaptions =").substringBefore("override fun captionOverride"))
        assertTrue("synchronized(subtitleGenerationGate) { authoredCaptions.toggle(shown) }" in mpv)
    }

    private fun buffer(count: Int) = ByteBuffer.allocateDirect(2 * count).order(ByteOrder.nativeOrder())
}
