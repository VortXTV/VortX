package com.vortx.android.ui.tv

import com.vortx.android.model.Episode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

class TvDetailEpisodeFocusContractTest {
    @Test
    fun `episode grid hands up from its first row to the season posters`() {
        val source = readSource()

        assertTrue(source.contains(".focusProperties { up = upFocusRequester }"))
        assertTrue(source.contains("upFocusRequester = if (rowIndex == 0) seasonFocus else FocusRequester.Default"))
        assertTrue(source.contains("Modifier.focusRequester(seasonFocus)"))
        assertTrue(source.contains("focusRestoreEpisodeId"))
        assertTrue(source.contains("focusRestoreRevision"))
    }

    @Test fun hiddenEpisodeHasNoImageOrSummaryAndFirstPressOnlyRevealsThisCard() {
        val episode = Episode("episode-a", "First", 1, 1, overview = "Hidden twist", thumbnail = "hidden.jpg")
        val other = episode.copy(id = "episode-b", episode = 2)
        val revealed = mutableSetOf<String>()
        val selected = mutableListOf<String>()
        fun card(row: Episode) = TvEpisodePreview(row, true, false, row.id in revealed)
        val hidden = card(episode)
        assertTrue(hidden.veiled)
        assertNull(hidden.visible.thumbnail)
        assertNull(hidden.visible.overview)
        assertEquals("First", hidden.visible.title)
        assertEquals(1, hidden.visible.episode)
        hidden.select({ revealed.add(it) }, { selected.add(it) })
        assertTrue(selected.isEmpty())
        assertEquals(setOf("episode-a"), revealed)
        assertTrue(card(other).veiled)
        assertEquals(episode, card(episode).visible)
        card(episode).select({ revealed.add(it) }, { selected.add(it) })
        assertEquals(listOf(episode.id), selected)
        revealed.clear()
        assertTrue(card(episode).veiled)
    }

    @Test fun nothingToHideOrAnExplicitOptOutKeepsSingleSelect() {
        val bare = Episode("e", "First", 1, 1)
        val art = bare.copy(thumbnail = "art")
        val text = bare.copy(overview = "Details")
        assertTrue(TvEpisodePreview(art, true, false, false).veiled)
        assertTrue(TvEpisodePreview(text, true, false, false).veiled)
        for (preview in listOf(TvEpisodePreview(bare, true, false, false),
            TvEpisodePreview(art, true, true, false), TvEpisodePreview(text, false, false, false))) {
            assertFalse(preview.veiled)
            var count = 0
            preview.select({ error("unnecessary reveal") }, { count++ })
            assertEquals(1, count)
        }
    }

    @Test fun tvUsesTheSharedPreferenceAndKeepsRevealsOnTheCurrentViewerVisit() {
        val rows = readSource()
        val detail = readSource("TvDetailScreen.kt")
        assertTrue(detail.contains("val spoilerSafe = discoverPrefs.spoilerSafe"))
        assertTrue(detail.contains("activeProfile?.collectAsStateWithLifecycle()?.value?.id"))
        assertTrue(detail.contains("remember(viewModel, profileId, detail.id, spoilerSafe)"))
        val reveal = detail.substringAfter("onRevealEpisode = { episodeId ->").substringBefore("selectedSeason = selectedSeason")
        assertTrue(reveal.contains("if (onQueueInteraction())"))
        assertTrue(reveal.contains("!it.showSources && it.revision != previous"))
        assertTrue(reveal.contains("viewModel.consumeEpisodeBrowseAnchor(it.revision)"))
        assertTrue(reveal.contains("focusRestoreEpisodeId = episodeId"))
        assertTrue(detail.contains("viewModel.episodeBrowseAnchor.value?.revision != anchor.revision"))
        assertFalse(reveal.contains("viewModel.selectEpisode"))
        assertFalse(reveal.contains("scrollState"))
        assertTrue(rows.contains("spoilerVeiled(spoilerSafe, watched, revealed)"))
        assertTrue(rows.contains("episode = preview.visible"))
        assertTrue(rows.contains("preview.select(onRevealEpisode, onSelectEpisode)"))
        assertTrue(rows.contains("onToggleWatched = { onToggleWatched(episode, !watched) }"))
        assertTrue(rows.contains("VortXIcons.eyeSlash"))
        assertTrue(rows.contains("Select to reveal"))
    }

    private fun readSource(name: String = "TvDetailSections.kt"): String {
        val candidates = listOf(
            File("src/main/kotlin/com/vortx/android/ui/tv/$name"),
            File("app/src/main/kotlin/com/vortx/android/ui/tv/$name"),
            File("android/app/src/main/kotlin/com/vortx/android/ui/tv/$name"),
        )
        return candidates.firstOrNull(File::isFile)?.readText()
            ?: error("Could not locate TvDetailSections.kt from ${File(".").absolutePath}")
    }
}
