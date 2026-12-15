package com.vortx.android.debrid

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DebridFileSelectionTest {

    @Test
    fun providerArrayOrderAndRawFileIndexCannotOverrideTheEpisodeMatch() {
        val files = listOf(
            video(id = 901, name = "Pack/Show.S01E04.mkv", size = 900),
            video(id = 17, name = "Pack/Show.S01E02.mkv", size = 700),
            video(id = 4402, name = "Pack/Show.S01E03.mkv", size = 800),
        )

        assertEquals(
            17,
            DebridFileSelection.pick(files, DebridResolver.Episode(1, 2), providerFileIdx = 0)?.id,
        )
        assertEquals(
            17,
            DebridFileSelection.pick(
                listOf(files[2], files[0], files[1]),
                DebridResolver.Episode(1, 2),
                providerFileIdx = 1,
            )?.id,
        )
    }

    @Test fun codecAndRevisionSuffixesCannotStandInForOtherEpisodes() {
        fun accepted(name: String) = DebridFileSelection.pick(listOf(video(id = 2, name = name, size = 700)),
            DebridResolver.Episode(1, 2), providerFileIdx = null, requireEpisodeMatch = true)?.id
        for (name in listOf("Show.S01E02.x265.1080p.mkv", "Show.S01E02 x264.mkv", "Show.S01E02v2.mkv",
            "Show.S01E02.x265-10bit.mkv", "Show.S01E02 - 4K.mkv"))
            assertEquals(name, 2, accepted(name))
        for (name in listOf("Show.S01E01.x265.mkv", "Show.S01E02x03.mkv", "Show.S01E02.x03.mkv",
            "Show.S01E02-03.x265.mkv", "Show.S01E02E03.x265.mkv", "Show.S01E02v2-03.mkv",
            "Show.S01E02.x265.S01E03.mkv", "Show.S01E02v2-E03v2.mkv", "Show.S01E02.x2650.mkv")) assertNull(name, accepted(name))
    }

    @Test
    fun episodeTokensAreDigitBounded() {
        val prefixCollisions = listOf(
            video(id = 1, name = "Show.S01E020.mkv", size = 900),
            video(id = 2, name = "Show.1x020.mkv", size = 800),
            video(id = 3, name = "Show.Season.1.Episode.20.mkv", size = 700),
        )

        assertNull(
            DebridFileSelection.pick(
                prefixCollisions,
                DebridResolver.Episode(1, 2),
                providerFileIdx = null,
            ),
        )
        assertEquals(
            4,
            DebridFileSelection.pick(
                prefixCollisions + video(id = 4, name = "Show.1x02.mkv", size = 600),
                DebridResolver.Episode(1, 2),
                providerFileIdx = null,
            )?.id,
        )
    }

    @Test
    fun ambiguousOrUnmatchedEpisodePackFailsClosed() {
        val ambiguous = listOf(
            video(id = 1, name = "Show.S01E02.mkv", size = 700),
            video(id = 2, name = "Show.1x02.mkv", size = 650),
        )
        val unmatched = listOf(
            video(id = 3, name = "Show.S01E03.mkv", size = 1_400),
            video(id = 4, name = "Show.S01E04.mkv", size = 1_300),
        )

        assertNull(
            DebridFileSelection.pick(
                ambiguous,
                DebridResolver.Episode(1, 2),
                providerFileIdx = null,
            ),
        )
        assertNull(
            DebridFileSelection.pick(
                unmatched,
                DebridResolver.Episode(1, 2),
                providerFileIdx = null,
            ),
        )
    }

    @Test
    fun oneEffectiveProviderFileIsUnambiguousForAnEpisode() {
        val sole = listOf(
            DebridResolver.DebridFile(
                id = 77,
                name = "provider-opaque",
                shortName = "provider-opaque",
                size = 500,
            ),
        )

        assertEquals(
            77,
            DebridFileSelection.pick(
                sole,
                DebridResolver.Episode(1, 2),
                providerFileIdx = 9,
            )?.id,
        )
        assertEquals(
            77,
            DebridFileSelection.pick(
                sole,
                DebridResolver.Episode(-1, 0),
                providerFileIdx = 9,
            )?.id,
        )
    }

    @Test
    fun movieSelectionStillUsesTheLargestVideo() {
        val files = listOf(
            video(id = 1, name = "feature-1080p.mkv", size = 700),
            DebridResolver.DebridFile(
                id = 2,
                name = "feature-archive.rar",
                shortName = "feature-archive.rar",
                size = 2_000,
            ),
            video(id = 3, name = "feature-4k.mkv", size = 1_400),
        )

        assertEquals(
            3,
            DebridFileSelection.pick(files, episode = null, providerFileIdx = 0)?.id,
        )
    }

    @Test fun strictSelectionRequiresAConsistentSingleEpisodeOnTheActualFile() {
        val target = DebridResolver.Episode(1, 2)
        fun pick(name: String, short: String = name.substringAfterLast('/')) = DebridFileSelection.pick(
            listOf(video(1, name, 1).copy(shortName = short)), target, null, requireEpisodeMatch = true)
        for (conflict in listOf("Show.S01E02/Show.S01E03.mkv", "Show.S01E03/Show.S01E02.mkv", "Show.S01E02/opaque.mkv",
            "Show.S01E02.S01E03.mkv", "Show.S01E02E03.mkv", "Show.S01E02-E03.mkv",
            "Show.1x02-03.mkv", "Show.S01E02.2x03.mkv", "Show.Season 1 Episode 2 Episode 3.mkv")) {
            assertNull(conflict, pick(conflict))
        }
        assertNull(pick("Show.S01E02.mkv", "Show.S01E03.mkv"))
        assertEquals(1, pick("Show.S01E02/Show.S01E02.mkv")?.id)
        assertEquals(1, pick("Show.S01E02.1920x1080.mkv")?.id)
        assertEquals(1, pick("Show.1x02-720p.mp4")?.id)
        assertEquals(1, pick("Show.Season 01 Episode 02.mkv")?.id)
    }

    @Test fun archiveExtensionVetoesAConflictingVideoMimeOrShortName() {
        val video = video(1, "Show.S01E02.mkv", 1).copy(mimetype = "video/mp4")
        assertEquals(false, video.copy(name = "Show.S01E02.rar").isVideo)
        assertEquals(false, video.copy(shortName = "Show.S01E02.zip").isVideo)
        assertEquals(false, video.copy(name = "Show.S01E02.7z.001").isVideo)
        assertEquals(true, video.isVideo)
    }

    private fun video(id: Int, name: String, size: Long) =
        DebridResolver.DebridFile(id = id, name = name, shortName = name.substringAfterLast('/'), size = size)
}
