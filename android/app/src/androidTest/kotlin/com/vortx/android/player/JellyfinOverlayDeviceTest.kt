package com.vortx.android.player

import androidx.media3.common.util.UnstableApi
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.vortx.android.mediaserver.JellyfinCaptionRead
import com.vortx.android.player.subtitles.ViewerSubtitleFile
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

/** The real Media3 parser and text objects, without a server, device account or playback request. */
@RunWith(AndroidJUnit4::class)
@androidx.annotation.OptIn(markerClass = [UnstableApi::class])
@OptIn(UnstableApi::class)
class JellyfinOverlayDeviceTest {
    private fun file(count: Int): ViewerSubtitleFile.Result.Loaded {
        val text = buildString {
            append("WEBVTT\n\n")
            repeat(count) { append("00:00:01.000 --> 00:00:03.000\nCue $it\n\n") }
        }
        return ViewerSubtitleFile.load(text.toByteArray(), "Jellyfin.vtt") as ViewerSubtitleFile.Result.Loaded
    }

    @Test fun preparedOverlayOutlivesItsSheetButNeverItsPlaybackGrant() = runBlocking {
        var active = true
        val sheet = JellyfinCaptionRead { true }
        assertNull(prepareJellyfinText(file(129), sheet) { active })
        val source = requireNotNull(prepareJellyfinText(file(1), sheet) { active })
        sheet.cancel()
        assertNull(prepareJellyfinText(file(1), sheet) { active })
        val snapshot = requireNotNull(source.snapshotIfCurrent())
        assertEquals("Cue 0", snapshot.presentation.lookup(1500L).single().text.toString())
        active = false
        assertFalse(snapshot.isCurrent())
        assertNull(source.snapshotIfCurrent())
    }
}
