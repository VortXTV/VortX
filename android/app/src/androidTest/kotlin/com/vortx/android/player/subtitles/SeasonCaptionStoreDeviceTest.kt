package com.vortx.android.player.subtitles

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.util.UUID
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class SeasonCaptionStoreDeviceTest {
    @Test fun deviceVerifiesStoreAndCancelledWriteKeepsExistingCaptions() {
        val root = File(InstrumentationRegistry.getInstrumentation().targetContext.cacheDir, "season-" + UUID.randomUUID())
        check(root.mkdir())
        try {
            val episode = checkNotNull(CaptionEpisode.create("tt1234567", 2, 1, "tt1234567:2:1"))
            fun review(text: String) = SeasonCaptionReview.start(listOf(episode), listOf(
                SeasonCaptionDocument.parse("S02E01.srt", "1\n00:00:01,000 --> 00:00:02,000\n$text\n".toByteArray()),
            ))
            val store = SeasonCaptionStore(root, "viewer", "home", "binding", episode)
            assertTrue(store.save(review("First"), checkNotNull(store.snapshot())) { true })
            val snapshot = checkNotNull(store.snapshot())
            var sawStage = false
            assertFalse(store.save(review("Unpublished"), snapshot) {
                sawStage = root.walk().any { it.name.endsWith(".pending") }
                !sawStage
            })
            assertTrue(sawStage)
            assertFalse(root.walk().any { it.name.endsWith(".pending") })
            assertEquals("First", store.snapshot()?.active?.cues?.single()?.text)
            SeasonCaptionStore.clearAll(root)
            assertNull(checkNotNull(store.snapshot()).active)
        } finally {
            root.deleteRecursively()
        }
    }
}
