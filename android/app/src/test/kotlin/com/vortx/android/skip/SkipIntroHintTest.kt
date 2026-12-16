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
        assertEquals(12_450L, hint(special, 12_450))
        assertEquals(6_000L, hint(special, 6_000))
        assertEquals(301_000L, hint(special, 301_000))
        assertEquals(88_000L - 1L, hint(special, 87_999))
        assertEquals(12_450L, hint(special.copy(isSeries = false, season = null, episode = null, videoId = special.imdbId), 12_450))
        for (value in listOf(null, 0, -1, 5999, 88000, 89000, 93000, 301001, Int.MAX_VALUE)) {
            assertNull(hint(special, value))
        }
        assertNull(hint(special.copy(startMs = 55_000), 42_000))
        assertEquals(72_000L, hint(special.copy(startMs = 55_000), 72_000))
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
        val key = "skipdb:v3:tt1234567:0:2:3600:3600999"
        val store = SkipTimestampStore(file)
        val opening = StoredSpan("intro", 1000, 12450, 0.9)
        val entry = SkipTimestampStore.Entry(System.currentTimeMillis(), listOf(opening), 15400)
        store.store(entry, key)
        val live = SkipTimestampStore(file)
        suspend fun read() = checkedIntroEnd(special, { true }) { _, _, _, _ -> live.entry(key)?.spans?.singleOrNull()?.endMs }
        val preview = read()
        assertEquals(12_450L, preview)
        live.store(entry.copy(fetchedAt = entry.fetchedAt - 14 * 86_400_000L), key)
        assertNull(read())
        live.store(entry.copy(spans = listOf(opening.copy(endMs = 15100))), key)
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
        assertTrue("SkipTimestampService::cachedIntroEnd" in editor)
        assertFalse("SkipTimestampService.candidates(" in editor)
        assertTrue("endMs = confirmed" in editor.substringAfter("Use recorded intro end"))
        assertTrue("confirmed == offered" in editor)
        assertTrue("revision == editRevision" in editor)
    }
}
