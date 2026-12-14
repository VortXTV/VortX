package com.vortx.android.ui

import com.vortx.android.home.saveableContinueWatchingEpisode
import com.vortx.android.model.PreferredEpisode
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * A VortX link opens its title page on the phone and on Android TV only after the picker, any PIN, the account
 * roster and the Kids rule, at the episode and time it names, with Play ready and never started by itself.
 */
class VortXLinkShellWiringContractTest {
    private fun source(path: String): String {
        val candidates = listOf(File(path), File("app/$path"), File("android/app/$path"))
        return candidates.firstOrNull(File::isFile)?.readText() ?: error("Could not locate $path")
    }

    private val phone = source("src/main/kotlin/com/vortx/android/ui/VortXApp.kt")
    private val tv = source("src/main/kotlin/com/vortx/android/ui/tv/TvApp.kt")
    private val model = source("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt")

    private fun delivery(shell: String): String {
        val start = shell.indexOf("LaunchedEffect(deepLinkEvent, pickerRoster")
        assertTrue(start >= 0)
        return shell.substring(start, shell.indexOf("onDeepLinkHandled(event)\n        }", start))
    }

    /** The body of the effect that hands a link's time to the page, up to its closing brace. */
    private fun linkOffer(shell: String): String =
        shell.substringAfter("LaunchedEffect(detailVm, pageLink) {").substringBefore("}\n")

    @Test fun `each shell asks the Kids rule after the picker checks and looks again after the wait`() {
        for ((name, shell) in listOf("phone" to phone, "tv" to tv)) {
            val effect = delivery(shell)
            assertTrue(name, shell.contains("val linkGate = remember { com.vortx.android.deeplink.VortXLinkGate() }"))
            val ready = effect.indexOf("if (linkMustWait()) return@LaunchedEffect")
            val gate = effect.indexOf("val admission = linkGate.admit(event, profileStore, repo)")
            val again = effect.indexOf("if (linkMustWait()) return@LaunchedEffect", gate)
            assertTrue(name, ready in 0 until gate && again > gate)
            val waits = effect.substringAfter("fun linkMustWait()").substringBefore("if (linkMustWait())")
            assertTrue(name, waits.contains("event.sequence <= handledDeepLinkSequence"))
            assertTrue(name, waits.contains("latestDeepLinkEvent != event"))
            assertTrue(name, waits.contains("fileRecoveryPausedNow()"))
            assertTrue(name, waits.contains("app?.isPickerRosterCurrent(syncManager, pickerRoster) != true"))
            assertTrue(name, waits.contains("pickerRoster.needsSelection"))
        }
    }

    @Test fun `a dropped link is acknowledged and opens nothing`() {
        for ((name, shell) in listOf("phone" to phone, "tv" to tv)) {
            val effect = delivery(shell)
            val drop = effect.substringAfter("if (admission == com.vortx.android.deeplink.VortXDeepLinks.Admission.DROP) {")
                .substringBefore("return@LaunchedEffect")
            assertTrue(name, drop.contains("handledDeepLinkSequence = event.sequence"))
            assertTrue(name, drop.contains("onDeepLinkHandled(event)"))
            assertFalse(name, drop.contains("openDetail"))
            assertFalse(name, drop.contains("detail ="))
        }
    }

    @Test fun `the link's episode and time ride the page the link opened`() {
        val phoneEffect = delivery(phone)
        assertTrue(phoneEffect.contains("if (!openDetail(event.target.toMetaItem())) return@LaunchedEffect"))
        assertTrue(phoneEffect.contains("linkRoute = com.vortx.android.deeplink.VortXLinkRoute(event.target, detailGeneration)"))
        assertTrue("the phone keeps a link's episode through the saved route",
            phone.contains("val saveableHint = com.vortx.android.home.saveableContinueWatchingEpisode(item?.preferredEpisode, liveDetailAdmission)"))
        assertTrue(phone.contains("preferredEpisode = liveDetailEpisode ?: savedDetailPreferredEpisode,"))
        assertEquals(PreferredEpisode(2, 5), saveableContinueWatchingEpisode(PreferredEpisode(2, 5), admission = null))
        val phoneOpen = phone.substringAfter("val openDetail: (MetaItem?) -> Boolean = open@{").substringBefore("var detailGeneration")
        assertTrue("every other route forgets the link", phoneOpen.contains("linkRoute = null"))

        val tvEffect = delivery(tv)
        assertTrue(tvEffect.contains("detail = target.toMetaItem()"))
        assertTrue(tvEffect.contains("linkRoute = com.vortx.android.deeplink.VortXLinkRoute(target, detailGeneration)"))
        val tvOpen = tv.substringAfter("fun openDetail(item: MetaItem, tryLocalResume: Boolean = false)").substringBefore("fun openLibraryPlay(")
        assertTrue(tvOpen.contains("linkRoute = null"))

        for ((name, shell) in listOf("phone" to phone, "tv" to tv)) {
            val offer = linkOffer(shell)
            assertTrue(name, offer.contains("detailVm.offerLinkStart(link.link)"))
            assertTrue(name, shell.contains("val pageLink = linkRoute?.takeIf { it.isFor(current.type, current.id, "))
        }
        assertTrue(tv.contains("focusWatchWhenReady = pageLink != null,"))
    }

    @Test fun `a link never starts playback by itself`() {
        for ((name, shell) in listOf("phone" to phone, "tv" to tv)) {
            val effect = delivery(shell)
            for (forbidden in listOf("playBest", ".play(", "openDirectResume", "pendingDirectResumeTarget =",
                    "pendingLibraryPlay =", "pendingUpNextStart =", "autoWatch")) {
                assertFalse("$name: $forbidden", effect.contains(forbidden))
            }
            val offer = linkOffer(shell)
            assertFalse(name, offer.contains("play"))
        }
    }

    @Test fun `the page starts the linked movie or episode at the link's time only when the viewer presses Play`() {
        val play = model.substringAfter("    fun play(source: StreamSource) {").substringBefore("\n    }\n")
        assertTrue(play.contains("play(source, manualPick = true, startPositionOverrideMs = linkStartOverrideMs())"))
        val best = model.substringAfter("    fun playBest(fromStart: Boolean = false) {").substringBefore("\n    }\n")
        assertTrue(best.contains("playBest(fromStart, startPositionOverrideMs = linkStartOverrideMs().takeUnless { fromStart }, userPlay = true)"))
        assertTrue("Play from start is offered over a link's time",
            model.contains("fun resumeAvailable(): Boolean = linkStartOverrideMs() != null || resumeOffsetMs() > 0L"))

        val offer = model.substringAfter("internal fun offerLinkStart(link: com.vortx.android.deeplink.VortXDeepLink) {")
            .substringBefore("\n    }\n")
        assertTrue("another title's link is ignored", offer.contains("if (link.type != type || link.id != id || linkStart != null) return"))
        assertTrue(offer.contains("VortXLinkStart.of(link)"))
        assertTrue(offer.contains("offer.settle(com.vortx.android.deeplink.VortXLinkStart.progressOf(loaded.data.libraryItem))"))
        assertFalse("offering a time never plays", offer.contains("play"))

        val override = model.substringAfter("private fun linkStartOverrideMs(): Long? {").substringBefore("\n    }\n")
        assertTrue(override.contains("val episode = currentModelEpisode()"))
        assertTrue(override.contains("offer.startMs(episode?.season, episode?.episode,"))
    }
}
