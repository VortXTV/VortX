package com.vortx.android.player

import android.content.res.Configuration
import androidx.compose.foundation.layout.Box
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.test.assertHeightIsAtLeast
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithContentDescription
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.R
import com.vortx.android.skip.AutoSkipCountdownDecision
import com.vortx.android.skip.AutoSkipCountdownState
import com.vortx.android.skip.AutoSkipSegmentKey
import com.vortx.android.skip.SkipSegment
import java.util.Locale
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class PlayerControlWordsTest {
    @get:Rule val compose = createComposeRule()

    private fun localized(locale: Locale) = InstrumentationRegistry.getInstrumentation().targetContext.let { app ->
        app.createConfigurationContext(Configuration(app.resources.configuration).apply { setLocale(locale) })
    }

    @Test fun actualPillSeparatesTheImmediateActionFromTheAutomaticCountdownAndCancel() {
        val context = localized(Locale.US)
        val intro = SkipSegment(SkipSegment.Kind.INTRO, 0.0, 12.0)
        val key = AutoSkipSegmentKey(intro)
        var decision by mutableStateOf<AutoSkipCountdownDecision>(AutoSkipCountdownDecision.Prompt(key, 1.1))
        val calls = mutableListOf<String>()
        compose.setContent {
            CompositionLocalProvider(LocalConfiguration provides context.resources.configuration, LocalContext provides context) {
                Box {
                    SkipButton(
                        listOf(intro), 2000L, Color.Red, decision, AutoSkipCountdownState(), false,
                        onSkip = { calls.add("skip") }, onCancel = { calls.add("cancel") },
                    )
                }
            }
        }
        compose.onNodeWithText("Skip Intro in 2s", useUnmergedTree = true).assertExists()
        compose.onNodeWithContentDescription("Skip intro now. Automatic skip in 2 seconds.").assertExists()
        compose.runOnIdle { decision = AutoSkipCountdownDecision.Prompt(key, 0.1) }
        compose.onNodeWithContentDescription("Skip intro now. Automatic skip in 1 second.").assertExists()
        compose.onNodeWithContentDescription("Cancel automatic intro skip").assertHeightIsAtLeast(48.dp).performClick()
        compose.runOnIdle { decision = AutoSkipCountdownDecision.Idle }
        compose.onNodeWithContentDescription("Cancel automatic intro skip").assertDoesNotExist()
        compose.onNodeWithContentDescription("Skip Intro").performClick()
        compose.runOnIdle { assertEquals(listOf("cancel", "skip"), calls) }
    }

    @Test fun exactFractionalServerBoundariesNeverLeaveAnInvisibleOrStalePill() {
        val context = localized(Locale.US)
        val intro = SkipSegment(SkipSegment.Kind.INTRO, 18.75, 42.25, serverPrompt = true)
        val recap = SkipSegment(SkipSegment.Kind.RECAP, 42.25, 65.0, serverPrompt = true)
        val calls = mutableListOf<SkipSegment>()
        var position by mutableStateOf(18_000L)
        compose.setContent {
            CompositionLocalProvider(LocalConfiguration provides context.resources.configuration, LocalContext provides context) {
                Box {
                    SkipButton(
                        listOf(intro, recap), position, Color.Red,
                        AutoSkipCountdownDecision.Prompt(AutoSkipSegmentKey(intro), 2.0),
                        AutoSkipCountdownState(), false, onSkip = { calls.add(it) }, onCancel = {},
                    )
                }
            }
        }
        compose.onNodeWithContentDescription("Skip Intro").assertDoesNotExist()
        compose.runOnIdle { position = 18_750L }
        compose.onNodeWithContentDescription("Skip Intro").performClick()
        compose.runOnIdle { position = 42_249L }
        compose.onNodeWithContentDescription("Skip Intro").assertExists()
        compose.runOnIdle { position = 42_250L }
        compose.onNodeWithContentDescription("Skip Intro").assertDoesNotExist()
        compose.onNodeWithContentDescription("Skip Recap").performClick()
        compose.runOnIdle { assertEquals(listOf(intro, recap), calls) }
    }

    @Test fun everyKindHasItsOwnManualAutomaticAndCancelText() {
        val res = localized(Locale.US).resources
        for (kind in SkipSegment.Kind.entries) {
            val words = playerSkipWords(kind)
            val name = kind.raw
            assertEquals("Skip ${name.replaceFirstChar { it.uppercaseChar() }}", res.getString(words.manual))
            assertEquals("${res.getString(words.manual)} in 2s", res.getString(words.timer, 2))
            assertEquals("Skip $name now. Automatic skip in 1 second.", res.getQuantityString(words.spoken, 1, 1))
            assertEquals("Cancel automatic $name skip", res.getString(words.cancel))
        }
    }

    @Test fun resourceBackedTimeWordingMatchesTheSharedEnglishVectorsIncludingZeroAndCredits() {
        val words = playerTimeWords(localized(Locale.US).resources)
        val style = PlayerTimeLabel.ClockStyle(true, "", "", false)
        val fixedClock: (Long) -> PlayerTimeLabel.LocalClockTime = { PlayerTimeLabel.LocalClockTime(9, 5) }
        for (mode in PlayerTimeLabel.Mode.entries) {
            for (position in listOf(0.0, 3600.0, 3661.0)) {
                val input = PlayerTimeLabel.Input(mode, position, 3661.0, 1.0, 0L,
                    listOf(PlayerTimeLabel.Segment("credits", 3600.0)))
                assertEquals(PlayerTimeLabel.timeLabel(input, style, fixedClock),
                    PlayerTimeLabel.timeLabel(input, style, fixedClock, words))
            }
        }
        assertEquals(PlayerTimeLabel.clockLabel(0, style, fixedClock), PlayerTimeLabel.clockLabel(0, style, fixedClock, words))
        assertEquals(PlayerTimeLabel.holdPill(1.5), PlayerTimeLabel.holdPill(1.5, words))
    }

    @Test fun russianResourcesSpeakTheRenderedCountdownAndPreserveTitles() {
        val res = localized(Locale.forLanguageTag("ru-RU")).resources
        fun count(id: Int, n: Int) = res.getQuantityString(id, n, n)
        for ((n, label) in listOf(0 to "0 секунд", 1 to "1 секунда", 2 to "2 секунды", 5 to "5 секунд",
            11 to "11 секунд", 12 to "12 секунд", 21 to "21 секунда", 22 to "22 секунды")) {
            assertEquals(label, count(R.plurals.player_time_duration_second, n))
        }
        assertEquals("Назад на 21 секунду", count(R.plurals.player_seek_back, 21))
        assertEquals("Вперёд на 30 секунд", count(R.plurals.player_seek_forward, 30))
        assertEquals("Пропустить заставку сейчас. Автопропуск через 2 секунды.",
            count(R.plurals.player_skip_intro_spoken, 2))
        val title = "20% {t} %1\$s"
        assertEquals("Сезон 1, серия 24. $title", res.getString(R.string.player_episode_spoken, 1, 24, title))
        val words = playerTimeWords(res)
        assertEquals("Скорость воспроизведения 1,5", PlayerTimeLabel.holdPill(1.5, words).accessibility)
        assertEquals("Сейчас 09:05", PlayerTimeLabel.clockLabel(0L, PlayerTimeLabel.ClockStyle(true, "", "", false),
            { PlayerTimeLabel.LocalClockTime(9, 5) }, words).accessibility)
    }

    @Test fun actualResourcesIncludeEnglishFallbackCountsAndKeepViewerTextOpaque() {
        for (locale in listOf(Locale.US, Locale.GERMANY)) {
            val res = localized(locale).resources
            fun count(id: Int, n: Int) = res.getQuantityString(id, n, n)
            assertEquals("0 sources", count(R.plurals.player_source_count, 0))
            assertEquals("1 source", count(R.plurals.player_source_count, 1))
            assertEquals("3 sources", count(R.plurals.player_source_count, 3))
            assertEquals("1 title", count(R.plurals.player_queue_count, 1))
            assertEquals("1 episode", count(R.plurals.player_episode_count, 1))
            assertEquals("2 chapters", count(R.plurals.player_chapter_count, 2))
            assertEquals("1 option", count(R.plurals.player_quality_count, 1))
            assertEquals("Back 1 second", count(R.plurals.player_seek_back, 1))
            assertEquals("Forward 30 seconds", count(R.plurals.player_seek_forward, 30))
            assertEquals("1 minute", count(R.plurals.player_time_duration_minute, 1))
            assertEquals("90 minutes", count(R.plurals.player_time_duration_minute, 90))
            val title = "Skip Intro %1\$s {t}"
            assertEquals("S3 E4 · $title", res.getString(R.string.player_episode_label, 3, 4, title))
            assertEquals("Season 3, episode 4. $title", res.getString(R.string.player_episode_spoken, 3, 4, title))
            assertEquals("Retry season 3, episode 4", res.getString(R.string.player_episode_retry_spoken, 3, 4))
        }
    }
}
