package com.vortx.android.ui

import org.junit.Assert.assertTrue
import org.junit.Test

class KeyedContentTest {
    @Test fun keyedScreensLoadWithThePlatformVerifier() {
        val loader = javaClass.classLoader
        listOf(
            "ui.VortXAppKt",
            "ui.tv.TvAppKt",
            "advisories.AdvisoryControlKt",
            "ui.episodes.EpisodeChoicesKt",
            "ui.screens.EpisodeReminderEditorKt",
            "ui.screens.PlaybackCheckKt",
        ).forEach { screen ->
            val type = Class.forName("com.vortx.android.$screen", false, loader)
            assertTrue(screen, type.declaredMethods.isNotEmpty())
        }
    }
}
