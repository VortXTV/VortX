package com.vortx.android.player

import com.vortx.android.player.PlayerShortcut.*
import org.junit.Assert.*
import org.junit.Test

class PlayerControlLayoutTest {
    @Test fun aCleanInstallKeepsBothRowsInTheirOriginalOrderAndDefersQuality() {
        val layout = PlayerControlLayout.decode(null)
        val toolbar = layout.toolbar { action ->
            assertNotEquals("The header must not force source ranking", QUALITY, action)
            true
        }
        assertEquals(listOf(SOURCES, AUDIO, SUBTITLES), toolbar)
        assertEquals(listOf(QUALITY, EPISODES, VOLUME, INFO, SPEED, CHAPTERS, ASPECT, SHARE),
            layout.more { true })
        assertEquals(ControlSheet.SUBTITLE, toolbar.last().sheet)
        // Sleep starts in More > Player settings, as before.
        assertEquals(ControlSheet.SLEEP, SLEEP.sheet)
    }

    @Test fun pinsCanBeReplacedReorderedAndMovedBackToMoreWithoutLosingAnAction() {
        val replaced = PlayerControlLayout.Default.toggle(SPEED)
        assertEquals(listOf(SOURCES, AUDIO, SPEED), replaced.pinned)
        assertEquals(listOf(SUBTITLES, QUALITY, EPISODES, VOLUME, INFO, CHAPTERS, ASPECT, SHARE),
            replaced.more { true })
        val reordered = replaced.move(SPEED, -1).move(SPEED, -1)
        assertEquals(listOf(SPEED, SOURCES, AUDIO), reordered.pinned)
        assertEquals(reordered, reordered.move(SPEED, -1))
        assertEquals(reordered, reordered.move(AUDIO, 1))
        assertEquals(reordered, reordered.move(CHAPTERS, 1))
        assertEquals(reordered, PlayerControlLayout.decode(reordered.encode()))
        assertEquals(listOf(SOURCES, AUDIO), reordered.toggle(SPEED).pinned)
        assertEquals(ControlSheet.SPEED, reordered.toolbar { true }.first().sheet)
    }

    @Test fun anIntentionallyEmptyToolbarSurvivesReloadAndAllOrdinarySheetsRemainReachable() {
        val empty = PlayerControlLayout.Default.toggle(SOURCES).toggle(AUDIO).toggle(SUBTITLES)
        val reloaded = PlayerControlLayout.decode(empty.encode())
        assertTrue(reloaded.pinned.isEmpty())
        assertEquals(PlayerShortcut.entries - SLEEP, reloaded.more { true })
        for (action in PlayerShortcut.entries) {
            val selected = reloaded.toggle(action)
            assertEquals(listOf(action), selected.toolbar { true })
            assertFalse(action in selected.more { true })
            assertEquals(reloaded, selected.toggle(action))
        }
    }

    @Test fun aMissingCapabilityDoesNotExposeAnActionOrRewriteThePreference() {
        val layout = PlayerControlLayout.decode("v1:chapters,episodes,share")
        val hidden = setOf(CHAPTERS, EPISODES, SHARE, QUALITY)
        assertTrue(layout.toolbar { it !in hidden }.isEmpty())
        assertTrue(layout.more { it !in hidden }.none { it in hidden })
        assertEquals(listOf(CHAPTERS, EPISODES, SHARE), layout.toolbar { true })
        assertEquals("v1:chapters,episodes,share", layout.encode())
    }

    @Test fun activationRequiresTheCurrentSurfaceAndAnEligibleShortcutBeforeCallingThePlayer() {
        val opened = mutableListOf<ControlSheet>()
        var eligible = true
        var episodeReads = 0
        val layout = PlayerControlLayout.decode("v1:speed,sleep,episodes")
        fun click(action: PlayerShortcut, current: ControlSheet) {
            layout.activate(action, current, { eligible }, { episodeReads++; ControlSheet.BROWSE }) { opened += it }
        }
        click(SPEED, ControlSheet.NONE)
        click(SLEEP, ControlSheet.NONE)
        click(SUBTITLES, ControlSheet.MORE)
        click(SOURCES, ControlSheet.MORE)
        click(EPISODES, ControlSheet.NONE)
        // A stale click cannot escape a different overlay, revive a removed pin or open a retired menu.
        click(SPEED, ControlSheet.MORE)
        click(AUDIO, ControlSheet.NONE)
        click(EPISODES, ControlSheet.SUBTITLE)
        eligible = false
        click(EPISODES, ControlSheet.NONE)
        click(QUALITY, ControlSheet.MORE)
        assertEquals(listOf(ControlSheet.SPEED, ControlSheet.SLEEP, ControlSheet.SUBTITLE,
            ControlSheet.SOURCES, ControlSheet.BROWSE), opened)
        assertEquals(1, episodeReads)
    }

    @Test fun onlyKnownUniqueIdsAreReadAndNewControlsAlwaysJoinTheSecondaryMenu() {
        assertEquals(listOf(SPEED, AUDIO, ASPECT),
            PlayerControlLayout.decode("v1:speed,unknown,speed,audio,aspect,chapters").pinned)
        assertTrue(CHAPTERS in PlayerControlLayout.decode("v1:speed").more { true })
        for (invalid in listOf("", "v2:audio", "v1:unknown", "v1:,", "v1:" + "x".repeat(1024))) {
            assertEquals(invalid, PlayerControlLayout.Default, PlayerControlLayout.decode(invalid))
        }
        assertEquals(PlayerShortcut.entries.size, PlayerShortcut.entries.map { it.sheet }.toSet().size)
        assertTrue(PlayerShortcut.entries.none { it.sheet == ControlSheet.MORE || it.sheet == ControlSheet.NONE })
    }
}
