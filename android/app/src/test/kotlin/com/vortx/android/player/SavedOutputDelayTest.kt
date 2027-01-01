package com.vortx.android.player

import android.media.AudioDeviceInfo
import com.vortx.android.model.MediaRef
import com.vortx.android.model.Playable
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.LayoutMemoryPreferences
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import org.junit.Assert.*
import org.junit.Test

class SavedOutputDelayTest {
    private val file = LayoutMemoryPreferences()
    private val adult = CaptionViewer(checkNotNull(CaptionViewer.key("account", "adult")), 7, Any(), Any())
    private val second = adult.copy(key = checkNotNull(CaptionViewer.key("account", "second")))
    private val speaker = DelayOutput(8, "speaker")
    private val bluetooth = DelayOutput(11, delayOutputKey(AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, "C8:03:12:34:56:78"))
    private var viewer: CaptionViewer? = adult
    private var route: DelayOutput? = speaker
    private var active = true
    private var inside = false
    private val applied = mutableListOf<Double>()

    private fun session(live: Boolean = false) = OutputDelaySession(file, viewer, live, { viewer }, { route })
    private fun OutputDelaySession.actions() = actions({ action ->
        inside = true
        try { active && action() } finally { inside = false }
    }) { assertFalse(inside); applied += it }
    private fun OutputDelaySession.panel() = checkNotNull(actions())

    @Test fun adjustmentWithoutASavedValueSurvivesEpisodeChangesUntilThePlayerCloses() {
        val player = PlayerDelay()
        fun item() = OutputDelaySession(file, viewer, false, { viewer }, { route }, player)
        val first = item()
        first.beforeLoad()
        first.adjust(-0.2)
        repeat(3) {
            assertEquals(-0.2, item().beforeLoad(), 0.0)
        }
        assertEquals(0.0, session().beforeLoad(), 0.0)
        assertTrue(file.all.isEmpty())
        viewer = second
        assertEquals(0.0, first.beforeLoad(), 0.0)
        assertEquals(0.0, session().beforeLoad(), 0.0)
    }

    @Test fun aSavedRouteUsesItsDefaultAgainOnNextAndLeavesTheOtherCorrectionAlone() {
        val player = PlayerDelay()
        fun item() = OutputDelaySession(file, viewer, false, { viewer }, { route }, player)
        route = bluetooth
        val saved = session()
        saved.beforeLoad()
        saved.adjust(0.4)
        assertTrue(saved.panel().save(shared = true))
        route = speaker
        val first = item()
        first.beforeLoad()
        first.adjust(-0.2)
        route = bluetooth
        first.beforeLoad()
        first.adjust(-0.4)
        assertEquals(0.0, first.beforeLoad(), 0.0)
        val next = item()
        assertEquals(0.4, next.beforeLoad(), 0.0)
        route = speaker
        assertEquals(-0.2, next.beforeLoad(), 0.0)
        assertTrue(next.panel().save(shared = false))
        assertTrue(next.panel().clear(shared = false))
        assertEquals(0.0, item().beforeLoad(), 0.0)
        assertEquals(1, file.all.size)
    }

    @Test fun repairsKeepTheEpisodeKeyButNextAndChannelChangesReplaceIt() {
        val ref = MediaRef(true, imdb = "tt123", season = 1, episode = 1)
        val one = Playable("one", "show", mediaRef = ref)
        val repair = one.copy(url = "new link", mediaRef = ref.copy(title = "episode"))
        val next = repair.copy(mediaRef = ref.copy(episode = 2))
        fun key(value: Playable, revision: Long) = PlayerPlaybackSessionKey(4L, value, revision).delayItem()
        assertEquals(key(one, 0), key(repair, 1))
        assertNotEquals(key(one, 0), key(next, 1))
        val live = one.copy(isLive = true)
        assertNotEquals(key(live, 0), key(live, 1))
        val missing = one.copy(mediaRef = null)
        assertNotEquals(key(missing, 0), key(missing, 1))
    }

    @Test fun aMergeCanRenewTheViewerReceiptWithoutChangingTheirSound() {
        for (saved in listOf(false, true)) {
            file.edit().clear().apply()
            viewer = adult
            val player = PlayerDelay()
            fun item() = OutputDelaySession(file, adult, false, { viewer }, { route }, player)
            val one = item()
            one.beforeLoad()
            one.adjust(-0.2)
            if (saved) assertTrue(one.panel().save(shared = false))
            val open = one.panel()
            viewer = adult.copy(selection = Any(), personal = false)
            assertEquals(-0.2, one.beforeLoad(), 0.0)
            assertNull(one.actions())
            viewer = adult.copy(selection = Any(), mount = Any())
            assertEquals(-0.2, one.beforeLoad(), 0.0)
            assertFalse(open.save(shared = true))
            assertFalse(open.clear(shared = false))
            assertNull(one.actions())
            val next = item()
            assertEquals(-0.2, next.beforeLoad(), 0.0)
            assertEquals(-0.2, next.beforeLoad(), 0.0)
            for (other in listOf(null, second, adult.copy(generation = 9), adult.copy(binding = "other"))) {
                viewer = other
                assertEquals(0.0, next.beforeLoad(), 0.0)
                assertNull(next.actions())
            }
            assertEquals(if (saved) 1 else 0, file.all.size)
        }
    }

    @Test fun unlockedAdultWithAPinKeepsBothDelaySlotsWithoutChangingCaptionAccess() {
        val account = SessionOwnerSnapshot.Account("account", 7)
        val main = UserProfile(id = "adult", name = "Main", avatar = "A", pin = "protected")
        val other = UserProfile(id = "second", name = "Second", avatar = "B")
        val stamp = Any()
        fun roster(profile: UserProfile = main, confirmed: Boolean = true, pending: Boolean = false) =
            AdmittedPickerRoster(checkNotNull(adult.mount), account, listOf(profile, other), profile.id,
                selectionPending = pending, launchConfirmed = confirmed, viewerContinues = !confirmed)
        val open = roster()
        val captions = checkNotNull(CaptionViewer.resolve("account", account, open, main, stamp))
        assertNull(CaptionViewer.resolve("account", account, roster(pending = true), main, stamp))
        assertNull(CaptionViewer.resolve("account", account, roster(), main, null))
        val unlocked = captions.forOutputDelay(open, stamp)
        assertFalse(captions.personal)
        assertTrue(unlocked.personal)
        assertEquals(adult.key, unlocked.key)
        val first = session()
        first.beforeLoad()
        first.adjust(0.3)
        assertTrue(first.panel().save(shared = false))
        viewer = unlocked
        val here = session()
        assertEquals(0.3, here.beforeLoad(), 0.0)
        here.adjust(-0.2)
        assertTrue(here.panel().save(shared = true))
        here.adjust(0.1)
        assertTrue(here.panel().save(shared = false))
        assertEquals(0.2, session().beforeLoad(), 0.0)
        val controls = here.panel()
        for (lost in listOf(captions.forOutputDelay(open, Any()), captions.forOutputDelay(null, stamp),
            captions.forOutputDelay(roster(confirmed = false), stamp), captions.forOutputDelay(roster(pending = true), stamp),
            captions.forOutputDelay(roster(main.copy(isKids = true)), stamp),
            captions.copy(generation = 8).forOutputDelay(open, stamp),
            captions.copy(key = second.key).forOutputDelay(open, stamp))) {
            assertFalse(lost.personal)
            viewer = lost
            assertFalse(controls.clear(shared = false))
            val restricted = session()
            assertNull(restricted.actions())
        }
        viewer = unlocked
        val again = session()
        assertEquals(0.2, again.beforeLoad(), 0.0)
        assertTrue(again.panel().clear(shared = false))
        assertEquals(0.1, session().beforeLoad(), 0.0)
    }

    @Test fun bothScopesHideRedundantSavesAndBrieflyMissingOutputKeepsTheCorrection() {
        val start = session()
        start.beforeLoad()
        assertFalse(start.panel().save(shared = true))
        assertFalse(start.panel().save(shared = false))
        assertTrue(file.all.isEmpty())
        start.adjust(-0.5)
        assertTrue(start.panel().save(shared = true))
        assertFalse(start.panel().save(shared = true))
        assertFalse(start.panel().save(shared = false))
        val active = session()
        assertEquals(-0.5, active.beforeLoad(), 0.0)
        route = null
        repeat(3) {
            assertEquals(-0.5, active.beforeLoad(), 0.0)
            assertNull(active.actions())
        }
        route = bluetooth
        assertEquals(0.0, active.beforeLoad(), 0.0)
        route = speaker
        assertEquals(-0.5, active.beforeLoad(), 0.0)
        active.adjust(0.5)
        assertFalse(active.panel().save(shared = true))
        assertTrue(active.panel().save(shared = false))
        assertEquals(0.0, session().beforeLoad(), 0.0)
        viewer = second
        assertEquals(-0.5, session().beforeLoad(), 0.0)
    }

    @Test fun anAdultCanHearTheSavedSettingDuringAReceiptGapWithoutEditAuthority() {
        val first = session()
        first.beforeLoad()
        first.adjust(-0.4)
        assertTrue(first.panel().save(shared = true))
        first.adjust(0.6)
        assertTrue(first.panel().save(shared = false))
        viewer = adult.copy(personal = false, selection = Any())
        val player = PlayerDelay()
        val heard = viewer
        repeat(2) {
            val later = OutputDelaySession(file, heard, false, { viewer }, { route }, player)
            assertEquals(0.2, later.beforeLoad(), 0.0)
            assertNull(later.actions())
            viewer = adult.copy(selection = Any(), mount = Any())
            assertEquals(0.2, later.beforeLoad(), 0.0)
            assertNull(later.actions())
            for (lost in listOf(null, second, adult.copy(binding = "other"), adult.copy(generation = 8))) {
                viewer = lost
                assertEquals(0.0, later.beforeLoad(), 0.0)
            }
            viewer = heard
        }
        assertEquals(2, file.all.size)
    }

    @Test fun personalZeroOverridesSharedAndForgettingOneScopeLeavesTheOther() {
        val first = session()
        assertEquals(0.0, first.beforeLoad(), 0.0)
        assertEquals(0.3, first.adjust(0.3), 0.0)
        assertTrue(file.all.isEmpty())
        assertTrue(first.panel().save(shared = true))
        first.adjust(-0.3)
        assertTrue(first.panel().save(shared = false))
        val restored = session()
        assertEquals(0.0, restored.beforeLoad(), 0.0)
        assertEquals(OutputDelays(0, 300), restored.reading.saved)
        viewer = second
        assertEquals(0.3, session().beforeLoad(), 0.0)
        viewer = adult
        assertTrue(restored.panel().clear(shared = false))
        assertEquals(listOf(0.3), applied)
        assertEquals(0.3, session().beforeLoad(), 0.0)
        // Saving exactly what this profile already inherits would pin a redundant override.
        assertFalse(restored.panel().save(shared = false))
        restored.adjust(-0.1)
        assertTrue(restored.panel().save(shared = false))
        assertTrue(restored.panel().clear(shared = true))
        assertEquals(0.2, session().beforeLoad(), 0.0)
        viewer = second
        assertEquals(0.0, session().beforeLoad(), 0.0)
    }

    @Test fun forgettingAnOverrideImmediatelyRestoresSharedTimingEvenInTheSavingSession() {
        val first = session()
        first.beforeLoad()
        first.adjust(0.4)
        assertTrue(first.panel().save(shared = true))
        first.adjust(-0.4)
        assertTrue(first.panel().save(shared = false))
        assertTrue(first.panel().clear(shared = false))
        assertEquals(0.4, first.reading.seconds, 0.0)
        assertEquals(listOf(0.4), applied)
        assertEquals(0.4, first.beforeLoad(), 0.0)
        assertTrue(first.panel().clear(shared = true))
        assertEquals(0.0, first.reading.seconds, 0.0)
        assertEquals(listOf(0.4, 0.0), applied)
    }

    @Test fun singlePlaybackCorrectionSurvivesRetryButNeverWritesOrCrossesOutputs() {
        val one = session()
        one.beforeLoad()
        one.adjust(-0.2)
        assertTrue(one.panel().save(shared = false))
        one.adjust(0.6)
        assertEquals(0.4, one.beforeLoad(), 0.0)
        route = null
        one.beforeLoad()
        assertNull(one.actions())
        route = speaker.copy(connection = 10)
        assertEquals(0.4, one.beforeLoad(), 0.0)
        assertEquals(-0.2, session().beforeLoad(), 0.0)
        route = bluetooth
        assertEquals(0.0, one.beforeLoad(), 0.0)
        one.adjust(0.5)
        assertTrue(one.panel().save(shared = true))
        one.adjust(-0.3)
        route = speaker
        assertEquals(0.4, one.beforeLoad(), 0.0)
        assertEquals(-0.2, session().beforeLoad(), 0.0)
        route = DelayOutput(44, null)
        assertEquals(0.0, one.beforeLoad(), 0.0)
        assertNull(one.actions())
        route = bluetooth.copy(connection = 52)
        assertEquals(0.2, one.beforeLoad(), 0.0)
        assertEquals(0.5, session().beforeLoad(), 0.0)
        assertEquals(2, file.all.size)
        assertTrue(one.panel().clear(shared = true))
        assertEquals(0.0, one.beforeLoad(), 0.0)
        route = speaker
        assertEquals(0.4, one.beforeLoad(), 0.0)
    }

    @Test fun savingAndClearingAnotherOutputLeaveTheFirstCorrectionAlone() {
        route = bluetooth
        val initial = session()
        initial.beforeLoad()
        initial.adjust(0.2)
        assertTrue(initial.panel().save(shared = true))

        route = speaker
        val one = session()
        one.beforeLoad()
        one.adjust(-0.3)
        route = bluetooth
        assertEquals(0.2, one.beforeLoad(), 0.0)
        one.adjust(-0.2)
        assertTrue(one.panel().save(shared = false))
        route = speaker
        assertEquals(-0.3, one.beforeLoad(), 0.0)
        route = bluetooth
        assertEquals(0.0, one.beforeLoad(), 0.0)
        assertTrue(one.panel().clear(shared = false))
        assertEquals(0.2, one.reading.seconds, 0.0)
        route = speaker
        assertEquals(-0.3, one.beforeLoad(), 0.0)
        assertEquals(0.0, session().beforeLoad(), 0.0)
    }

    @Test fun manuallyAdjustedOutputKeepsItsTimingWhenAnotherIsSaved() {
        val one = session()
        one.beforeLoad()
        one.adjust(0.3)
        route = bluetooth
        assertEquals(0.3, one.beforeLoad(), 0.0)
        assertTrue(one.panel().save(shared = true))
        route = speaker
        assertEquals(0.3, one.beforeLoad(), 0.0)
        one.adjust(-0.4)
        route = bluetooth
        assertEquals(0.3, one.beforeLoad(), 0.0)
        one.adjust(-0.3)
        assertTrue(one.panel().save(shared = false))
        assertEquals(0.0, session().beforeLoad(), 0.0)
        val another = session()
        route = speaker
        another.beforeLoad()
        another.adjust(0.6)
        route = bluetooth
        assertEquals(0.0, another.beforeLoad(), 0.0)
        route = speaker
        assertEquals(0.6, another.beforeLoad(), 0.0)
        assertEquals(0.0, session().beforeLoad(), 0.0)
    }

    @Test fun aStationIncludingZeroWinsBeforeSoundAndKeepsItsExistingManualEdits() {
        val first = session()
        first.beforeLoad()
        first.adjust(0.5)
        first.panel().save(shared = true)
        val live = session(live = true)
        assertEquals(0.5, live.beforeLoad(), 0.0)
        assertNull(live.actions())
        live.setStation(0.0)
        assertEquals(0.0, live.beforeLoad(), 0.0)
        live.setStation(-0.3)
        route = bluetooth
        assertEquals(-0.3, live.beforeLoad(), 0.0)
        live.adjust(0.1)
        assertEquals(-0.2, live.setStation(-0.3), 0.0)
        route = speaker
        assertEquals(-0.2, live.beforeLoad(), 0.0)
        assertEquals(0.5, session().beforeLoad(), 0.0)
        assertEquals(1, file.all.size)
    }

    @Test fun privateUnidentifiedAndChildMountsNeverExposeAnEditor() {
        val first = session()
        first.beforeLoad()
        first.adjust(-0.5)
        first.panel().save(shared = true)
        first.adjust(0.2)
        first.panel().save(shared = false)
        viewer = adult.copy(personal = false)
        val restricted = session()
        assertEquals(-0.3, restricted.beforeLoad(), 0.0)
        assertNull(restricted.actions())
        viewer = null
        val child = session()
        assertEquals(-0.5, child.beforeLoad(), 0.0)
        assertNull(child.actions())
        val private = OutputDelaySession(null, null, false, { error("read viewer") }, { error("read route") })
        assertEquals(0.0, private.beforeLoad(), 0.0)
        assertEquals(0.2, private.adjust(0.2), 0.0)
        assertEquals(0.2, private.beforeLoad(), 0.0)
        assertNull(private.actions())
        viewer = adult
        route = null
        assertNull(session().also { it.beforeLoad() }.actions())
        assertEquals(2, file.all.size)
    }

    @Test fun staleViewerRouteControlAndPanelCannotEditEitherSlot() {
        val first = session()
        first.beforeLoad()
        val slot = first.panel()
        fun blocked() {
            assertFalse(slot.save(shared = false))
            assertFalse(slot.save(shared = true))
            assertFalse(slot.clear(shared = true))
            assertTrue(file.all.isEmpty())
        }
        for (other in listOf(null, second, adult.copy(selection = Any()), adult.copy(binding = "replaced"),
            adult.copy(generation = 8), adult.copy(mount = Any()), adult.copy(personal = false))) {
            viewer = other
            blocked()
        }
        viewer = adult
        for (other in listOf(null, bluetooth, speaker.copy(connection = 99))) {
            route = other
            blocked()
        }
        route = speaker
        active = false
        blocked()
        active = true
        first.adjust(0.1)
        blocked()
        val retired = first.panel()
        retired.retire()
        assertFalse(retired.save(shared = true))
        assertTrue(first.panel().save(shared = false))
        val stale = first.panel()
        val other = session()
        other.beforeLoad()
        other.adjust(0.2)
        assertTrue(other.panel().save(shared = false))
        assertFalse(stale.clear(shared = false))
        assertEquals(0.3, session().beforeLoad(), 0.0)
    }

    @Test fun aStableOutputRequiresOneMatchingConnectedSinkAndAnotherCheckWhenTheSheetOpens() {
        assertEquals(speaker, speaker.confirmedBy(listOf(bluetooth, speaker)))
        assertNull(speaker.confirmedBy(emptyList()).key)
        assertNull(speaker.confirmedBy(listOf(bluetooth)).key)
        assertNull(speaker.confirmedBy(listOf(speaker.copy(connection = 3))).key)
        assertNull(speaker.confirmedBy(listOf(speaker, speaker.copy(connection = 3))).key)
        val first = session()
        first.beforeLoad()
        route = bluetooth
        assertNull(first.actions())
        route = speaker
        viewer = second
        assertNull(first.actions())
        assertTrue(file.all.isEmpty())
    }

    @Test fun maskedBluetoothRequiresBothTheReportedSuffixAndProductAndCannotBorrowAnotherDelay() {
        val a2dp = AudioDeviceInfo.TYPE_BLUETOOTH_A2DP
        val masked = "XX:XX:XX:XX:5A:12"
        val key = checkNotNull(delayOutputKey(a2dp, masked, "Den speaker"))
        assertEquals(key, delayOutputKey(a2dp, masked.lowercase(), " Den speaker "))
        assertNotEquals(key, delayOutputKey(a2dp, masked, "Desk speaker"))
        assertNotEquals(key, delayOutputKey(a2dp, "XX:XX:XX:XX:5A:13", "Den speaker"))
        assertNotEquals(key, delayOutputKey(AudioDeviceInfo.TYPE_BLE_SPEAKER, masked, "Den speaker"))
        assertNotEquals(key, delayOutputKey(a2dp, "C8:03:12:34:5A:12", "Den speaker"))
        assertNull(delayOutputKey(a2dp, masked, "   "))
        for (hidden in listOf("", "XX:XX:XX:XX:XX:XX", "XX:XX:XX:XX:00:00", "XX:XX:XX:XX:FF:FF",
                "00:00:00:00:00:00", "02:00:00:00:00:00", "5A:12", "XX:XX:XX:XX:ZZ:12")) {
            assertNull(delayOutputKey(a2dp, hidden, "Den speaker"))
        }
        val first = DelayOutput(10, key)
        route = first
        val session = session()
        session.beforeLoad()
        session.adjust(-0.2)
        assertTrue(session.panel().save(shared = true))
        assertFalse(file.all.keys.any { "5A:12" in it || "Den speaker" in it })
        viewer = second
        route = first.copy(connection = 12)
        assertEquals(-0.2, session().beforeLoad(), 0.0)
        route = first.confirmedBy(listOf(first, first.copy(connection = 11)))
        assertEquals(0.0, session().beforeLoad(), 0.0)
        route = DelayOutput(22, delayOutputKey(a2dp, masked, "Desk speaker"))
        assertEquals(0.0, session().beforeLoad(), 0.0)
    }

    @Test fun unstableAddressesAndImplausibleOffsetsAreNeverSaved() {
        val a2dp = AudioDeviceInfo.TYPE_BLUETOOTH_A2DP
        for (address in listOf("", "TV", "02:00:00:00:00:00", "00:00:00:00:00:00", "FF:FF:FF:FF:FF:FF",
            "XX:XX:XX:XX:34:56", "C8:03:12:34:56:78:90")) assertNull(delayOutputKey(a2dp, address))
        for (type in listOf(AudioDeviceInfo.TYPE_HDMI, AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
            AudioDeviceInfo.TYPE_USB_DEVICE, AudioDeviceInfo.TYPE_UNKNOWN)) assertNull(delayOutputKey(type, "card=1;device=0"))
        assertEquals(bluetooth.key, delayOutputKey(a2dp, "c8:03:12:34:56:78"))
        assertNotEquals(bluetooth.key, delayOutputKey(a2dp, "C8:03:12:34:56:79"))
        route = bluetooth
        val first = session()
        first.beforeLoad()
        assertEquals(10.1, first.adjust(10.1), 0.0)
        assertTrue(first.panel().save(shared = true))
        assertEquals(10.1, session().beforeLoad(), 0.0)
        assertTrue(first.panel().clear(shared = true))
        assertEquals(-60.0, first.adjust(-69.0), 0.0)
        assertEquals(60.0, first.adjust(144.0), 0.0)
        assertTrue(first.panel().save(shared = false))
        val key = file.all.keys.single()
        assertEquals(60.0, session().beforeLoad(), 0.0)
        file.edit().putInt(key, 60_100).apply()
        assertEquals(0.0, session().beforeLoad(), 0.0)
        assertFalse(key.contains("C8:03", true))
        assertFalse(key.contains("adult"))
        file.edit().putInt(key, 101).apply()
        assertEquals(0.0, session().beforeLoad(), 0.0)
        file.edit().putString(key, "bad").apply()
        assertEquals(0.0, session().beforeLoad(), 0.0)
    }

    @Test fun profileDeletionAndRebindingClearOnlyThatViewersPerOutputSlots() {
        retainSoundPreferences(file, "account", mapOf("adult" to "old", "second" to "safe"))
        val first = session()
        for (output in listOf(speaker, bluetooth)) {
            route = output
            first.beforeLoad()
            first.adjust(0.3)
            first.panel().save(shared = true)
            first.adjust(-0.3)
            first.panel().save(shared = false)
        }
        viewer = second
        val other = session()
        other.beforeLoad()
        other.adjust(0.4)
        other.panel().save(shared = false)
        retainSoundPreferences(file, "account", mapOf("adult" to "new", "second" to "safe"))
        assertEquals(0.7, session().beforeLoad(), 0.0)
        viewer = adult
        assertEquals(0.3, session().beforeLoad(), 0.0)
        route = speaker
        assertEquals(0.3, session().beforeLoad(), 0.0)
        forgetSavedSoundPreset(file, "second", "account")
        viewer = second
        route = bluetooth
        assertEquals(0.3, session().beforeLoad(), 0.0)
    }
}
