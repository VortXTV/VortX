package com.vortx.android.player.tuning

import android.content.SharedPreferences
import com.vortx.android.player.BufferTuningSetting
import kotlinx.coroutines.runBlocking
import java.lang.reflect.Proxy
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Pure-logic coverage for the adaptive tuning: the [AdaptiveBufferPlanner] decision and the
 * [LinkSpeedProbe] stability judgement. Neither needs an Android context, so both are exercised directly.
 */
class AdaptiveTuningLogicTest {

    private val mb = 1024L * 1024
    private val ram = 1000L * 1024 * 1024 // a 1000 MB RAM budget (the 4 GB device tier)

    @Test fun oneMiBPerSecondSeedsEightMebibitsAndAFastReadingIsNotCapped() {
        val samples = AdaptiveLinkSamples()
        for (rate in listOf(mb, 20_000_000L)) {
            samples.record("cdn.invalid", 8L, 12L, LinkSpeedProbe.Result(rate, true, 4), samples.generation)
            val link = samples.fresh("cdn.invalid", 8L, 13L)
            assertEquals(rate, link?.trustedBytesPerSecond())
            assertEquals(rate * 8, AdaptiveTuning.initialBitrateEstimate(link?.trustedBytesPerSecond()))
        }
        assertEquals(50_000_000L, AdaptiveTuning.initialBitrateEstimate(null))
    }

    @Test fun foreignHostNetworkAndElapsedTimeCannotSeedTheNextLoad() {
        val samples = AdaptiveLinkSamples()
        val good = LinkSpeedProbe.Result(17_000_000L, true, 4)
        samples.record("one.invalid", 8L, 10L, good, samples.generation)
        assertEquals(null, samples.fresh("two.invalid", 8L, 11L))
        assertEquals(null, samples.fresh("one.invalid", 9L, 11L))
        assertEquals(good, samples.fresh("one.invalid", 8L, 10L + 599_999L))
        assertEquals(null, samples.fresh("one.invalid", 8L, 10L + 600_000L))
        samples.record("one.invalid", 8L, 11L, good, samples.generation)
        assertEquals(null, samples.fresh("one.invalid", 8L, 10L))
    }

    @Test fun unreliableReadingsPreventImmediateRepeatSweepsButDoNotTuneThePlayer() {
        val samples = AdaptiveLinkSamples()
        val measured = LinkSpeedProbe.Result(18_000_000L, true, 4)
        for (noisy in listOf(measured.copy(stable = false), measured.copy(sampleCount = 1),
            measured.copy(sustainedBps = 0), measured.copy(sustainedBps = Long.MAX_VALUE))) {
            samples.record("cdn.invalid", 8L, 10L, noisy, samples.generation)
            val recent = samples.fresh("cdn.invalid", 8L, 11L)
            assertEquals(noisy, recent)
            assertEquals(null, recent?.trustedBytesPerSecond())
            assertEquals(50_000_000L, AdaptiveTuning.initialBitrateEstimate(recent?.trustedBytesPerSecond()))
        }
    }

    @Test fun turningOffTheProbeDiscardsAPendingResultAndPriorMeasurements() {
        val samples = AdaptiveLinkSamples()
        val pending = samples.generation
        val measured = LinkSpeedProbe.Result(mb, true, 4)
        samples.record("one.invalid", 8L, 10L, measured, pending)
        samples.clear()
        samples.record("two.invalid", 8L, 12L, measured, pending)
        assertEquals(null, samples.fresh("one.invalid", 8L, 13L))
        assertEquals(null, samples.fresh("two.invalid", 8L, 13L))
        samples.record("two.invalid", 8L, 14L, measured, samples.generation)
        assertEquals(measured, samples.fresh("two.invalid", 8L, 15L))
        assertFalse(AdaptiveProbeSetting.DEFAULT)
    }

    @Test fun rawSettingRestoresInvalidateWarmAndPendingResultsEvenWhenReEnabled() {
        val listeners = mutableSetOf<SharedPreferences.OnSharedPreferenceChangeListener>()
        val settings = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, method, args ->
            when (method.name) {
                "registerOnSharedPreferenceChangeListener" -> listeners.add(args[0] as SharedPreferences.OnSharedPreferenceChangeListener)
                "unregisterOnSharedPreferenceChangeListener" -> listeners.remove(args[0] as SharedPreferences.OnSharedPreferenceChangeListener)
                else -> error(method.name)
            }
        } as SharedPreferences
        val samples = AdaptiveLinkSamples()
        repeat(3) { samples.observe(settings) }
        val good = LinkSpeedProbe.Result(mb, true, 3)
        fun changed(key: String?) = listeners.single().onSharedPreferenceChanged(settings, key)
        for (key in listOf(AdaptiveProbeSetting.KEY, BufferTuningSetting.KEY, null)) {
            val generation = samples.generation
            samples.record("media.invalid", 10L, 1L, good, generation)
            changed("other")
            assertEquals(good, samples.fresh("media.invalid", 10L, 2L))
            changed(key)
            changed(key)
            assertEquals(null, samples.fresh("media.invalid", 10L, 3L))
            samples.record("media.invalid", 10L, 4L, good, generation)
            assertEquals(null, samples.fresh("media.invalid", 10L, 5L))
        }
    }

    @Test fun aChangedNetworkOrConsentStopsTheNextRequestAndRetiresItsResult() = runBlocking {
        val result = LinkSpeedProbe.Result(mb, true, 3)
        for (retireAt in 0..3) {
            val requests = mutableListOf<String>()
            val measured = LinkSpeedProbe.sweep(
                admitted = { requests.size < retireAt },
                warmUp = { requests += "warm-up"; true },
                measure = { requests += "measurement"; result },
            )
            assertEquals(listOf("warm-up", "measurement").take(retireAt), requests)
            assertEquals(result.takeIf { retireAt == 3 }, measured)
        }
    }

    @Test fun onlyExternalMediaHostsCanSupplyLinkReadings() {
        assertEquals("cdn.invalid", AdaptiveTuning.streamHost("https://CDN.invalid/two?start=13"))
        for (url in listOf(null, "file:///item", "http://127.0.0.1/a", "http://[::1]/a",
            "https://localhost:8080/a", "vortx-media://source")) assertEquals(url, null, AdaptiveTuning.streamHost(url))
    }

    @Test
    fun `BALANCED with no link reproduces the merged RAM-tier baseline`() {
        val plan = AdaptiveBufferPlanner.plan(ram, linkBps = null, intent = BufferIntentProfile.BALANCED)
        assertEquals(ram.toInt(), plan.targetBufferBytes) // fraction 1.0 -> full budget
        assertEquals(40_000, plan.minBufferMs)
        assertEquals(120_000, plan.maxBufferMs)
        assertEquals(300, plan.mpvReadaheadSecs)
        assertEquals(1.0, plan.ramFraction, 0.0001)
    }

    @Test
    fun `FAST with no link takes half the budget and short durations`() {
        val plan = AdaptiveBufferPlanner.plan(ram, linkBps = null, intent = BufferIntentProfile.FAST)
        assertEquals((ram / 2).toInt(), plan.targetBufferBytes)
        assertEquals(15_000, plan.minBufferMs)
        assertEquals(45_000, plan.maxBufferMs)
    }

    @Test
    fun `a very fast link shrinks only the FAST profile below its baseline`() {
        val fastLink = 30L * mb // 30 MB/s -> headroom 3 (>= FAST_LINK_HEADROOM)
        val fast = AdaptiveBufferPlanner.plan(ram, fastLink, BufferIntentProfile.FAST)
        assertTrue("FAST fraction should drop below 0.5", fast.ramFraction < 0.5)

        val balanced = AdaptiveBufferPlanner.plan(ram, fastLink, BufferIntentProfile.BALANCED)
        assertEquals("BALANCED never shrinks on a fast link", 1.0, balanced.ramFraction, 0.0001)
    }

    @Test
    fun `a marginal link deepens the buffer toward the ceiling`() {
        val slowLink = 4L * mb // 4 MB/s -> headroom 0.4 (< 1)
        val fast = AdaptiveBufferPlanner.plan(ram, slowLink, BufferIntentProfile.FAST)
        assertTrue("FAST should deepen to at least 0.85 on a marginal link", fast.ramFraction >= 0.85)
        assertTrue("FAST max buffer should extend to at least 120s", fast.maxBufferMs >= 120_000)
    }

    @Test
    fun `STALL uses the deepest durations and read-ahead`() {
        val plan = AdaptiveBufferPlanner.plan(ram, linkBps = null, intent = BufferIntentProfile.STALL)
        assertEquals(60_000, plan.minBufferMs)
        assertEquals(180_000, plan.maxBufferMs)
        assertEquals(600, plan.mpvReadaheadSecs)
    }

    @Test
    fun `a tiny RAM tier is floored so the target buffer stays usable`() {
        val plan = AdaptiveBufferPlanner.plan(8L * mb, linkBps = null, intent = BufferIntentProfile.FAST)
        assertTrue("target must not collapse below the 24 MiB floor", plan.targetBufferBytes >= 24 * 1024 * 1024)
    }

    @Test
    fun `steady samples read as stable and a spike reads as unstable`() {
        assertTrue(LinkSpeedProbe.isStable(listOf(1_000_000, 1_050_000, 980_000, 1_010_000)))
        assertFalse(LinkSpeedProbe.isStable(listOf(1_000_000, 50_000, 1_000_000, 40_000)))
        assertFalse("fewer than two samples cannot be judged", LinkSpeedProbe.isStable(listOf(1_000_000)))
    }
}
