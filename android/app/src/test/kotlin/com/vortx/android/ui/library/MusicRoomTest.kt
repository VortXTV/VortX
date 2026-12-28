package com.vortx.android.ui.library

import java.io.File
import org.junit.Assert.*
import org.junit.Test

class MusicRoomTest {
    private val first = MusicTrack("1", "Quiet.wav")
    private val second = MusicTrack("2", "Silent.wav")
    private val third = MusicTrack("3", "Quiet.wav")
    private val files = MusicQueue().add(listOf(first, second, third, MusicTrack("1", "Duplicate.wav")))

    @Test fun pickingNeverPlaysAndFilteringPreservesDocumentIdentityAndOrder() {
        assertNull(files.ticket)
        assertEquals(listOf(first, second, third), files.rows)
        assertEquals(listOf(first, third), files.search(" QUIet "))
        assertSame(third, files.play(third).selected)
        assertSame(files, files.play(MusicTrack("1", first.name)))
        assertSame(files, files.skip(-1))
    }

    @Test fun onlyTheCurrentSuccessfulEndAdvancesOnceAndTheLastTrackStops() {
        val playing = files.play(first).copy(duration = 2_000)
        val ticket = checkNotNull(playing.ticket)
        val next = playing.end(ticket, true)
        assertSame(second, next.selected)
        assertNotNull(next.ticket)
        assertSame(next, next.end(ticket, true))
        val last = next.skip(1).copy(duration = 2_000)
        assertNull(last.end(checkNotNull(last.ticket), true).ticket)
        assertSame(first, next.skip(-1).selected)
        val error = playing.end(ticket, false)
        assertTrue(error.failed)
        assertNull(error.ticket)
        assertSame(first, error.selected)
        assertSame(error, error.end(ticket, true))
        assertFalse(error.play(first).failed)
    }

    @Test fun anUnexpectedCompletionBeforePreparationCannotStartAnotherTrack() {
        val pending = files.play(first)
        val stopped = pending.end(checkNotNull(pending.ticket), true)
        assertNull(stopped.ticket)
        assertTrue(stopped.failed)
        assertSame(first, stopped.selected)
    }

    @Test fun pauseRemoveAndClearRevokeOldCallbacksEvenForTheSameFile() {
        val playing = files.play(second).copy(duration = 2_000).seek(8_000)
        val ticket = checkNotNull(playing.ticket)
        assertEquals(2_000, playing.position)
        assertEquals(0, playing.seek(-1).position)
        val paused = playing.seek(500).pause()
        assertNull(paused.ticket)
        val resumed = paused.play(second)
        assertEquals(500, resumed.position)
        assertSame(resumed, resumed.end(ticket, true))
        val trimmed = playing.remove(first)
        assertSame(second, trimmed.selected)
        assertSame(ticket, trimmed.ticket)
        val stopped = trimmed.remove(second)
        assertSame(third, stopped.selected)
        assertNull(stopped.ticket)
        assertEquals(0, stopped.position)
        assertNull(stopped.remove(third).selected)
        assertSame(stopped, stopped.end(ticket, true))
        val empty = MusicQueue()
        assertSame(empty, empty.end(ticket, true))
    }

    @Test fun permitOnlyKnownLocalDocumentShapesAndPlainAudioNames() {
        val storage = "com.android.externalstorage.documents"
        val media = "com.android.providers.media.documents"
        assertTrue(musicDocument(storage, "primary:Music/Quiet.wav"))
        assertTrue(musicDocument(storage, "ABCD-0123:Quiet.wav"))
        assertTrue(musicDocument(media, "audio:321"))
        assertTrue(musicDocument("com.android.providers.downloads.documents", "msf:42"))
        assertFalse(musicDocument("com.android.providers.downloads.documents", "raw:/untrusted.wav"))
        for (bad in listOf("video:321", "audio:1/2", "audio:0", "audio:12?other")) assertFalse(musicDocument(media, bad))
        for (bad in listOf("cloud:Music/Quiet.wav", "primary:../Quiet.wav", "primary:Android/data/a.wav",
            "primary:Music/list.m3u8")) assertFalse(musicDocument(storage, bad))
        assertFalse(musicDocument("untrusted", "audio:321"))
        assertTrue(musicFile("Quiet.WAV", "audio/x-wav"))
        assertFalse(musicFile("Quiet.wav", "video/mp4"))
        assertFalse(musicFile("Quiet.m3u", "audio/x-mpegurl"))
        assertFalse(musicFile("Quiet.mp3", "audio/x-mpegurl"))
        assertFalse(musicFile("../Quiet.wav", "audio/wav"))
        assertFalse(musicFile("Quiet\u202E.wav", "audio/wav"))
    }

    @Test fun bothOfflineMenusRequireThePickerAdultAndForegroundAndNeverRetainFiles() {
        fun source(path: String) = File("src/main/kotlin/com/vortx/android/ui/$path.kt").readText()
        assertTrue("MusicButton(" in source("library/OfflineHome"))
        for (surface in listOf("tv/TvDownloadsScreen", "screens/DownloadsScreen"))
            assertTrue("partyRoom = partyRoom" in source(surface).substringAfter("OfflineHome(").substringBefore("modifier ="))
        val screen = source("library/MusicRoom")
        val audio = source("library/MusicAudio")
        for (required in listOf("readyDownloadsAccess(", "isUnrestrictedAdult(", "isPickerRosterCurrent(", "SecureFlagPolicy.SecureOn",
            "isDocumentPicker()", "requireDocumentPicker(", "ON_PAUSE", "Phase.CONNECTING", "Phase.CONNECTED",
            "LiveRegionMode.Polite", "focusRequester(", "onDispose", "Lifecycle.State.RESUMED", "window.isWindowFocused", "scrollToItem(0)"))
            assertTrue(required, required in screen)
        for (required in listOf("EXTRA_LOCAL_ONLY", "EXTRA_ALLOW_MULTIPLE", "ACTION_OPEN_DOCUMENT", "FLAG_SYSTEM",
            "buildDocumentUri(", "openFileDescriptor(", "abandonAudioFocusRequest(", "setWillPauseWhenDucked(true)",
            "ACTION_AUDIO_BECOMING_NOISY", "setOnErrorListener", "setOnCompletionListener", ".release()"))
            assertTrue(required, required in audio + screen)
        for (forbidden in listOf("takePersistableUriPermission", "rememberSaveable", "addToLibrary(", "setWatched(",
            "DownloadManager", "openOutputStream(", "Log.", "openInputStream(", "MediaStore.", "http://", "https://"))
            assertFalse(forbidden, forbidden in audio + screen)
    }
}
