package com.vortx.android.player

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class PlayerControlLocalizationTest {
    private val style = PlayerTimeLabel.ClockStyle(true, "", "", false)
    private val fixedClock: (Long) -> PlayerTimeLabel.LocalClockTime = { PlayerTimeLabel.LocalClockTime(9, 5) }
    private val words = PlayerTimeLabel.Words(
        template = { key -> when (key) {
            "TOTAL_A11Y", "REMAINING_A11Y" -> "{d} · $key"
            "HOLD_PILL", "HOLD_PILL_A11Y" -> "{s} · $key"
            else -> "{t} · $key"
        } },
        unit = { count, word -> "[$word=$count]" },
    )

    @Test fun injectedWordingReachesEveryClockAndSpeedOutputWithoutChangingTimeMath() {
        val input = PlayerTimeLabel.Input(PlayerTimeLabel.Mode.TOTAL, 0.0, 3661.0, 1.0, 0L,
            listOf(PlayerTimeLabel.Segment("credits", 3600.0)))
        fun label(mode: PlayerTimeLabel.Mode) =
            requireNotNull(PlayerTimeLabel.timeLabel(input.copy(mode = mode), style, fixedClock, words))
        assertEquals("[hour=1] [minute=1] · TOTAL_A11Y", label(PlayerTimeLabel.Mode.TOTAL).accessibility)
        val remaining = input.copy(mode = PlayerTimeLabel.Mode.REMAINING, positionSeconds = 3600.0)
        assertEquals("[minute=1] [second=1] · REMAINING_A11Y",
            PlayerTimeLabel.timeLabel(remaining, style, fixedClock, words)?.accessibility)
        assertEquals("[second=0] · REMAINING_A11Y",
            PlayerTimeLabel.timeLabel(remaining.copy(positionSeconds = 3661.0), style, fixedClock, words)?.accessibility)
        assertEquals(PlayerTimeLabel.LabelText("09:05 · ENDS", "09:05 · ENDS_A11Y",
            "09:05 · CREDITS", "09:05 · CREDITS_A11Y"), label(PlayerTimeLabel.Mode.ENDS_AT))
        assertEquals("09:05 · CLOCK_A11Y", PlayerTimeLabel.clockLabel(0L, style, fixedClock, words).accessibility)
        assertEquals(PlayerTimeLabel.SpokenText("1.5 · HOLD_PILL", "1.5 · HOLD_PILL_A11Y"),
            PlayerTimeLabel.holdPill(1.5, words))
    }

    @Test fun transportButtonsAndCustomActionsDescribeTheSameActualSeeks() {
        val chrome = source("PlayerChrome")
        val transport = chrome.substringAfter("private fun TransportBar(").substringBefore("\n}\n")
        for ((label, step, direction) in listOf(Triple("backLabel", "backStepMs", "back"),
            Triple("forwardLabel", "seekStepMs", "forward"))) {
            assertTrue(transport.contains("val $label = playerCount(R.plurals.player_seek_$direction, ($step / 1000L).toInt())"))
            assertTrue(transport.contains("CustomAccessibilityAction($label)"))
            assertTrue(transport.contains("contentDescription = $label"))
        }
        assertTrue(chrome.contains("choice.episode.season, choice.episode.episode, choice.episode.title"))
        assertTrue(chrome.contains("playerCount(R.plurals.player_queue_count, queueCount)"))
        assertTrue(chrome.contains("playerCount(R.plurals.player_chapter_count, chapters.size)"))
        assertTrue(chrome.contains("playerCount(R.plurals.player_episode_count, episodeChoices.size)"))
        assertTrue(chrome.contains("playerCount(R.plurals.player_quality_count, qualityChoices.size)"))
        assertTrue(chrome.contains("playerCount(R.plurals.player_time_duration_minute, minutes)"))
        val time = source("PlayerTimeChrome")
        assertTrue(time.substringAfter("PlayerTimeLabel.timeLabel(").substringBefore("if (label == null)").contains("playerTimeWords()"))
        assertTrue(time.substringAfter("PlayerTimeLabel.clockLabel(").substringBefore("Text(").contains("playerTimeWords()"))
        assertTrue(source("PlayerGestures").contains("PlayerTimeLabel.holdPill(held, playerTimeWords())"))
    }

    @Test fun localizedHoldSpeedUsesTheSelectedDecimalSeparator() {
        val localized = PlayerTimeLabel.Words(
            template = { if (it == "HOLD_PILL") "{s}×" else "Скорость воспроизведения {s}" },
            decimalSeparator = ',',
            unit = { _, _ -> error("No duration") },
        )
        assertEquals(PlayerTimeLabel.SpokenText("1,5×", "Скорость воспроизведения 1,5"),
            PlayerTimeLabel.holdPill(1.5, localized))
        assertEquals("2×", PlayerTimeLabel.holdPill(2.0, localized).text)
        assertEquals(listOf("1.5" to "1,5×", "2.0" to "2×", "2.5" to "2,5×", "3.0" to "3×"),
            PlayerTimeChrome.holdSpeedOptions(localized))
    }

    @Test fun russianPlayerResourcesKeepAllCountsAndFormattingSlots() {
        fun entries(file: File): Map<String, Map<String, String>> {
            if (!file.isFile) return emptyMap()
            val root = javax.xml.parsers.DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(file).documentElement
            fun org.w3c.dom.Element.children() = (0 until childNodes.length)
                .mapNotNull { childNodes.item(it) as? org.w3c.dom.Element }
            return root.children().associate { entry ->
                entry.getAttribute("name") to if (entry.tagName == "plurals") {
                    entry.children().associate { it.getAttribute("quantity") to it.textContent }
                } else mapOf("value" to entry.textContent)
            }
        }
        val root = File("src/main/res")
        val fallback = listOf("strings_player_controls", "strings_player_time_copy", "strings_player_time", "strings_player_spoken")
            .flatMap { entries(File(root, "values/$it.xml")).entries }.associate { it.key to it.value }
        val ru = entries(File(root, "values-ru/strings_player_spoken.xml"))
        val tokens = Regex("""%[0-9]+\$[ds]|\{[dts]}""")
        assertEquals(emptySet<String>(), fallback.keys - ru.keys)
        for ((name, defaults) in fallback) {
            val forms = ru.getValue(name)
            val quantities = if ("value" in defaults) setOf("value") else setOf("one", "few", "many", "other")
            assertEquals(name, quantities, forms.keys)
            val expected = tokens.findAll(defaults.values.first()).map { it.value }.sorted().toList()
            for ((quantity, form) in forms) {
                assertTrue("$name $quantity", form.isNotBlank())
                assertEquals("$name $quantity", expected, tokens.findAll(form).map { it.value }.sorted().toList())
            }
        }
        val title = "20% {d} %1\$s"
        assertEquals("Сезон 3, серия 4. $title",
            String.format(ru.getValue("player_episode_spoken").getValue("value"), 3, 4, title))
        assertEquals("QR-код для $title", String.format(ru.getValue("player_code_description").getValue("value"), title))
    }

    @Test fun gestureAndCodeLabelsResolveTextBeforeItReachesTalkBack() {
        val gestures = source("PlayerGestures")
        val chrome = source("PlayerChrome")
        for (key in listOf("player_gesture_seeking_forward", "player_gesture_seeking_back",
            "player_gesture_brightness", "player_gesture_volume", "player_gesture_seconds")) {
            assertTrue(key, gestures.contains("R.string.$key"))
        }
        assertTrue(chrome.contains("stringResource(R.string.player_code_description, title)"))
        assertTrue(chrome.contains("stringResource(R.string.player_close_back)"))
    }

    private fun source(name: String) = File("src/main/kotlin/com/vortx/android/player/$name.kt").readText()
}
