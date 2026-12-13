package com.vortx.android.cast

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class CastReceiverControlsTest {
    @Test fun aCopiedLoadIdentifierCannotMoveTheTimelineToAnotherVideoOrAnAd() {
        val current = "https://media.invalid/selected"
        val other = "https://media.invalid/another"
        assertTrue(receiverOwnsContent(current, current, null, false))
        assertTrue(receiverOwnsContent(current, current, current, false))
        assertFalse(receiverOwnsContent(current, current, other, false))
        assertFalse(receiverOwnsContent(current, other, current, false))
        assertFalse(receiverOwnsContent(current, current, current, true))
        assertFalse(receiverOwnsContent(null, null, null, false))
        val text = File("src/main/kotlin/com/vortx/android/cast/CastManager.kt").readText()
        val callback = text.substringAfter("override fun onStatusUpdated()").substringBefore("handle(coordinator.freshStatus")
        assertTrue(callback.contains("receipt == coordinator.loadId") && callback.contains("!receiverOwnsContent("))
        assertTrue(callback.indexOf("status == null || status.isPlayingAd") in 0 until callback.indexOf("val receipt ="))
        assertTrue(callback.substringAfter("!receiverOwnsContent(").contains("coordinator.retire(stopReceiver = false)"))
        assertTrue(text.substringAfter("private fun ownsCurrentMedia()").substringBefore("private fun receiverFrame")
            .contains("receiverOwnsContent("))
    }

    private val binding = CastSessionCoordinator.Binding(Any(), Any(), "living-room", 7L)
    private val media = ReceiverMedia("mounted-viewer", "load-1", "session", 15L, 3)
    private val tracks = listOf(
        ReceiverTrack(1L, ReceiverTrackKind.AUDIO, "English", "a"),
        ReceiverTrack(2L, ReceiverTrackKind.AUDIO, "English", "b"),
        ReceiverTrack(5L, ReceiverTrackKind.CAPTION, "French", "c"),
        ReceiverTrack(6L, ReceiverTrackKind.CAPTION, "French", "d"),
        ReceiverTrack(9L, ReceiverTrackKind.OTHER, null, "e"),
        ReceiverTrack(10L, ReceiverTrackKind.FIXED_TEXT, null, "f"),
    )
    private val initial = longArrayOf(1L, 5L, 9L)
    private fun status(ids: LongArray? = initial, rows: List<ReceiverTrack> = tracks, edit: Boolean = true) =
        ReceiverFrame(binding, media, ReceiverInventory.read(rows, ids, edit))
    private val base = status()
    private val audio = status(longArrayOf(9L, 5L, 2L))
    private fun fresh(frame: ReceiverFrame = base) = CastReceiverControls().apply { status(frame, 10L) }
    private fun CastReceiverControls.pick(id: Long?) = checkNotNull(panel).choices.single { it.id == id }
    private fun CastReceiverControls.notice() = checkNotNull(panel).notice

    @Test fun receiverEchoAndCommandReceiptAreBothNecessaryInEitherOrder() {
        for (echoFirst in listOf(true, false)) {
            val controls = fresh()
            val shown = controls.pick(2L)
            assertFalse(shown.selected)
            assertNull(controls.begin(controls.pick(1L), base, 11L))
            controls.status(status(longArrayOf(9L, 5L, 1L)), 12L)
            assertSame(shown, controls.pick(2L))
            val change = checkNotNull(controls.begin(shown, base, 13L))
            assertEquals(setOf(2L, 5L, 9L), change.desired)
            assertFalse(checkNotNull(controls.panel).editable)
            assertNull(controls.begin(shown, base, 14L))
            assertNull(controls.begin(controls.pick(6L), base, 14L))
            if (echoFirst) controls.status(audio, 15L) else controls.result(change, true, audio, 15L)
            assertEquals(ReceiverNotice.PENDING, controls.notice())
            assertTrue(controls.pick(1L).selected)
            if (echoFirst) controls.result(change, true, audio, 16L) else controls.status(audio, 16L)
            assertEquals(ReceiverNotice.APPLIED, controls.notice())
            assertTrue(controls.pick(2L).selected && controls.pick(5L).selected)
            val applied = controls.panel
            controls.status(audio, 17L)
            controls.result(change, false, base, 18L)
            assertSame(applied, controls.panel)
            assertNull(controls.begin(shown, audio, 19L))
        }
    }

    @Test fun captionsOffRetainsAudioAndOpaqueTracksAndCannotChooseForcedText() {
        val controls = fresh()
        assertEquals(setOf(1L, 6L, 9L), fresh().run { begin(pick(6L), base, 11L) }?.desired)
        val off = checkNotNull(controls.begin(controls.pick(null), base, 11L))
        assertEquals(setOf(1L, 9L), off.desired)
        val offStatus = status(longArrayOf(1L, 9L))
        controls.result(off, true, base, 12L)
        controls.status(offStatus, 13L)
        assertTrue(controls.pick(null).selected)
        assertNull(controls.begin(controls.pick(null), offStatus, 14L))
        val fixed = status(longArrayOf(1L, 10L, 9L))
        controls.status(fixed, 15L)
        assertTrue(checkNotNull(controls.panel).choices.none { it.kind != ReceiverTrackKind.AUDIO })
        assertEquals(setOf(2L, 9L, 10L), controls.begin(controls.pick(2L), fixed, 16L)?.desired)
        val onlyText = fresh(status(longArrayOf(5L)))
        assertEquals(emptySet<Long>(), onlyText.begin(onlyText.pick(null), status(longArrayOf(5L)), 11L)?.desired)
    }

    @Test fun noImplicitWritesFromAbsentAmbiguousOrReadOnlyReceiverFacts() {
        for (frame in listOf(status(null), status(longArrayOf(999L)), status(longArrayOf(1L, 1L)),
            status(longArrayOf(1L, 2L)), status(longArrayOf(5L, 6L)), status(rows = emptyList()),
            status(rows = tracks + tracks.first()), status(rows = tracks + tracks.first().copy(id = Long.MAX_VALUE)),
            status(rows = tracks + tracks.first().copy(id = -1L)), status(rows = List(129) { tracks[0].copy(id = it.toLong()) }))) {
            assertNull(frame.inventory)
            val panel = checkNotNull(fresh(frame).panel)
            assertFalse(panel.editable)
            assertTrue(panel.choices.isEmpty())
        }
        val locked = status(edit = false)
        val controls = fresh(locked)
        assertTrue(controls.pick(1L).selected)
        assertNull(controls.begin(controls.pick(2L), locked, 11L))
        val knownEmpty = fresh(status(longArrayOf()))
        assertTrue(knownEmpty.pick(null).selected)
        assertEquals(setOf(5L), knownEmpty.begin(knownEmpty.pick(5L), status(longArrayOf()), 11L)?.desired)
    }

    @Test fun everyIdentityAndTheCompletePresentedInventoryAreCheckedAtCommandAndReply() {
        val changed = tracks.map { if (it.id == 2L) it.copy(fingerprint = "replacement") else it }
        val replacements = listOf(null, base.copy(binding = binding.copy(session = Any())),
            base.copy(binding = binding.copy(client = Any())), base.copy(binding = binding.copy(route = "bedroom")),
            base.copy(binding = binding.copy(epoch = 8L)), base.copy(media = media.copy(owner = "new viewer")),
            base.copy(media = media.copy(load = "new load")), base.copy(media = media.copy(sessionId = "replacement")),
            base.copy(media = media.copy(mediaSession = 16L)), base.copy(media = media.copy(item = 4)),
            status(rows = changed), status(edit = false), status(longArrayOf(1L, 6L, 9L)))
        for (live in replacements) {
            val before = fresh()
            val offered = before.pick(2L)
            assertNull(before.begin(offered, live, 11L))
            assertNull(before.begin(offered, base, 12L))
            val after = fresh()
            val command = checkNotNull(after.begin(after.pick(2L), base, 11L))
            after.status(audio, 12L)
            after.result(command, true, live, 13L)
            assertNull(after.panel)
            after.status(audio, 14L)
            assertEquals(ReceiverNotice.NONE, after.notice())
        }
    }

    @Test fun suspensionExpiryConflictsAndLateResultsCannotApproveANewRequest() {
        val controls = fresh()
        val choice = controls.pick(2L)
        controls.clear()
        controls.status(base, 20L)
        assertNull(controls.begin(choice, base, 21L))
        val old = checkNotNull(controls.begin(controls.pick(2L), base, 22L))
        controls.expire(old.deadline)
        assertEquals(ReceiverNotice.UNCONFIRMED, controls.notice())
        val next = checkNotNull(controls.begin(controls.pick(2L), base, old.deadline + 1L))
        controls.result(old, true, audio, old.deadline + 2L)
        controls.status(audio, old.deadline + 3L)
        assertEquals(ReceiverNotice.PENDING, controls.notice())
        controls.result(next, false, audio, old.deadline + 4L)
        assertEquals(ReceiverNotice.UNCONFIRMED, controls.notice())
        controls.expire(old.deadline + 3L + CastReceiverControls.FRESH_MS)
        assertNull(controls.panel)
        val stale = fresh()
        assertNull(stale.begin(stale.pick(2L), base, 10L + CastReceiverControls.FRESH_MS))
        val conflict = fresh()
        val pending = checkNotNull(conflict.begin(conflict.pick(2L), base, 12L))
        conflict.result(pending, true, base, 13L)
        conflict.status(status(longArrayOf(2L, 6L, 9L)), 14L)
        assertEquals(ReceiverNotice.UNCONFIRMED, conflict.notice())
        conflict.status(audio, 15L)
        assertEquals(ReceiverNotice.NONE, conflict.notice())
    }

    @Test fun metadataAloneNeverIntroducesChoicesOrAcknowledgesAChange() {
        val controls = fresh()
        val change = checkNotNull(controls.begin(controls.pick(2L), base, 11L))
        controls.result(change, true, audio, 12L)
        controls.revalidate(audio, 13L)
        assertEquals(ReceiverNotice.PENDING, controls.notice())
        controls.revalidate(base.copy(inventory = null), 14L)
        assertNull(controls.panel)
        controls.revalidate(audio, 15L)
        assertNull(controls.panel)
        controls.status(base.copy(media = media.copy(mediaSession = 55L)), 16L)
        assertNull(controls.panel)
        controls.status(base.copy(media = media.copy(load = "new", mediaSession = 55L)), 17L)
        assertEquals(ReceiverNotice.NONE, controls.notice())
        for (unsafe in listOf("https://private.invalid/token", "a\nb", "a\u202Eb", "me?key=private", "x".repeat(65)))
            assertNull(receiverLabel(unsafe))
        assertEquals("English (AD)", receiverLabel("English (AD)"))
    }

    @Test fun theMountedPlayerSendsOnlyOneReceiverIdSetAndNeverReloadsOrChangesLocalTracks() {
        fun source(name: String) = listOf("", "app/", "android/app/").map {
            File("${it}src/main/kotlin/com/vortx/android/$name.kt")
        }.first(File::isFile).readText()
        val screen = source("player/PlayerScreen").substringAfter("CastOverlay(").substringBefore("onBack =")
        for (guard in listOf("currentCastOwner == castOwner", "engineHolder.get() === engine",
            "!sourceSwitchState.isSwitching", "withCurrentSubtitleOwnerState { true }", "castManager.changeReceiverTrack(castOwner, choice)"))
            assertTrue(guard, guard in screen)
        val manager = source("cast/CastManager")
        val call = manager.substringAfter("internal fun changeReceiverTrack(").substringBefore("private fun load(")
        assertEquals(1, call.split("setActiveMediaTracks(").size - 1)
        assertTrue("receiver.begin(choice, receiverFrame(), now())" in call)
        assertTrue("receiver.result(change, result.status.isSuccess, receiverFrame(), now())" in call)
        assertFalse(".load(" in call || "selectSubtitle" in call || "selectAudio" in call || "requestStatus(" in call)
        val proof = manager.substringAfter("private fun ownsCurrentMedia()").substringBefore("internal fun changeReceiverTrack")
        for (guard in listOf("session.remoteMediaClient === binding.client", "session.castDevice?.deviceId == binding.route",
            "selectionIsCurrent()", "observed !== binding", "selectionOwner != owner", "playable.providerIsCurrent()"))
            assertTrue(guard, guard in proof)
        assertTrue("receiver.status(receiverFrame(status), receivedAt)" in manager.substringAfter("override fun onStatusUpdated()"))
        val status = source("cast/CastReceiverStatus")
        for (guard in listOf("info.contentId != expectedContent", "CastMediaRequest.LOAD_ID_KEY", "mediaSessionId",
            "currentItemId", "MediaStatus.COMMAND_EDIT_TRACKS", "activeTrackIds")) assertTrue(guard, guard in status)
        val ui = source("cast/CastUi").substringAfter("fun CastOverlay(")
        assertTrue("ReceiverControls(panel, emberAccent, onTrack)" in ui)
        assertTrue("if (!row.selected) onTrack(row)" in ui)
        assertTrue("formatTime(state.positionMs)" in ui)
    }
}
