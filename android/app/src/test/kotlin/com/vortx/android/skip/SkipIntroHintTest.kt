package com.vortx.android.skip

import com.vortx.android.player.extras.SkipEditPolicy.Submission
import com.vortx.android.player.extras.checkedIntroEnd
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class SkipIntroHintTest {
    @get:Rule val directory = TemporaryFolder()
    private val special = Submission(true, "tt1234567", 0, 2, "intro", 1_000, 91_000, 3600999, "tt1234567:0:2")

    @Test fun onlyValidIntroChangesGreaterThanThreeSecondsCanBeOffered() = runBlocking {
        suspend fun hint(edit: Submission, ms: Int?) = checkedIntroEnd(edit, { true }) { _, _, _, _ -> ms }
        assertEquals(13_450L, hint(special, 12_450))
        assertEquals(6_000L, hint(special, 5_000))
        assertEquals(301_000L, hint(special, 300_000))
        assertEquals(88_000L - 1L, hint(special, 86_999))
        assertEquals(13_450L, hint(special.copy(isSeries = false, season = null, episode = null, videoId = special.imdbId), 12_450))
        for (value in listOf(null, 0, -1, 4999, 87000, 89000, 93000, 300001, Int.MAX_VALUE)) {
            assertNull(hint(special, value))
        }
        for (edit in listOf(special.copy(kind = "recap"), special.copy(kind = "outro"), special.copy(kind = "preview"),
                special.copy(isSeries = false), special.copy(episode = 0), special.copy(season = null),
                special.copy(episode = null), special.copy(imdbId = "tmdb:1"), special.copy(startMs = -1),
                special.copy(startMs = Long.MAX_VALUE), special.copy(durationMs = null), special.copy(durationMs = 0),
                special.copy(durationMs = 13449), special.copy(durationMs = Int.MAX_VALUE + 1L))) {
            assertNull(hint(edit, 12_450))
        }
    }

    @Test fun exactEditorAndOwnerMustSurviveTheRead() = runBlocking {
        var active = false
        assertNull(checkedIntroEnd(special, { active }) { _, _, _, _ -> fail("Already retired"); null })
        active = true
        val end = checkedIntroEnd(special, { active }) { id, season, episode, duration ->
            assertEquals("tt1234567", id)
            assertEquals(0, season)
            assertEquals(2, episode)
            assertEquals(3600999L, duration)
            active = false
            12_450
        }
        assertNull(end)
    }

    @Test fun userTapMustRecheckTheFreshCacheEvenIfTheSameEditorIsStillOpen() = runBlocking {
        val file = directory.newFile()
        val key = "skipdb:v2:tt1234567:0:2:3600"
        val store = SkipTimestampStore(file)
        val entry = SkipTimestampStore.Entry(System.currentTimeMillis(), emptyList(), 12450)
        store.store(entry, key)
        val live = SkipTimestampStore(file)
        suspend fun read() = checkedIntroEnd(special, { true }) { _, _, _, _ -> live.introEstimate(key) }
        val preview = read()
        assertEquals(13_450L, preview)
        live.store(entry.copy(fetchedAt = entry.fetchedAt - 86_400_000L), key)
        assertNull(read())
        live.store(entry.copy(introEstimateMs = 15100), key)
        assertNotEquals(preview, read())
        live.invalidate(key)
        assertNull(read())
    }

    @Test fun editorReadsOnlyTheCacheAndExplicitUseRechecksTheSameLiveDraft() {
        val root = File("src/main/kotlin/com/vortx/android/player")
        val screen = File(root, "PlayerScreen.kt").readText()
        val editor = File(root, "extras/SkipSubmitEditor.kt").readText()
        val fetch = screen.substringAfter("SkipTimestampService.candidates(").substringBefore("skipSegments =")
        assertTrue("season = ref.season" in fetch)
        assertTrue("confirmedSpecial = com.vortx.android.player.extras.skipSubmissionSeason(currentPlayable) == 0" in fetch)
        assertTrue("SkipSubmitEditor(" in screen && "lookupComplete =" in screen)
        assertTrue("SkipTimestampService::cachedIntroEstimate" in editor)
        assertFalse("SkipTimestampService.candidates(" in editor)
        assertTrue("endMs = confirmed" in editor.substringAfter("Use estimated intro end"))
        assertTrue("confirmed == offered" in editor)
        assertTrue("revision == editRevision" in editor)
    }
}
