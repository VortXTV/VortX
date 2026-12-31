package com.vortx.android.player.warm

import com.vortx.android.debrid.DebridResolver
import com.vortx.android.model.PlaybackContext
import okhttp3.HttpUrl.Companion.toHttpUrl
import org.junit.Assert.*
import org.junit.Test

class EpisodeLinkQueryTest {
    private val target = DebridResolver.Episode(4, 6)
    private val context = PlaybackContext(PlaybackContext.Owner("viewer", true), "show", "six", "series", 4, 6,
        "Dr. Stone", null, PlaybackContext.Provenance(null, null, false, null, null))
    private fun link(name: String) = "https://media.invalid/".toHttpUrl().newBuilder().addPathSegment(name).build()

    @Test fun aSeasonAndNumberAreIndependentOfTheReleaseTagsAndCaption() {
        for (season in listOf("S4", "Season 4", "4th Season")) for (tail in listOf(
            "[1080p][HEVC x265 10bit][Multi-Subs]", "[1080p AMZN WEB-DL AVC EAC3][MultiSub][AB12CD34]",
            "(BD 1080p)", "(1080p) [Dual Audio]", "- A New World (1080p)", "VOSTFR (CR 1080p x264 AAC)",
            "1080p BluRay x265", "- Discovery [1080p H.264 AAC 5.1]", "(Dual Audio_10bit_BD1080p_x265)", "[1080p][Multiple Subtitle]",
        )) {
            val file = "[Judas][CR] Dr. Stone $season - 06v2 $tail.mkv"
            assertEquals(file, true, episodeFileClaim(file, target))
            assertTrue(file, link(file).episodeLinkAgrees(context, null))
            assertEquals(file, false, episodeFileClaim(file, target.copy(season = 2)))
            assertEquals(file, false, episodeFileClaim(file, target.copy(episode = 7)))
            assertTrue(file, file.numberedLabel().endsWith("S4E06 $tail.mkv"))
        }
    }

    @Test fun punctuationDoesNotReplaceTheShowCheckOnANamedRoute() {
        for (name in listOf("Bocchi the Rock!", "Steins;Gate 0", "Love, Chunibyo & Other Delusions!",
            "Fruits Basket (2019)", "Haikyuu!!", "Kaguya-sama wa Kokurasetai?", "Oshi no Ko")) {
            val title = if (name == "Oshi no Ko") "[$name]" else name
            val file = "[SubsPlease] $title S4 - 06 (BD 1080p).mkv"
            assertEquals(file, true, episodeFileClaim(file, target))
            assertTrue(file, link(file).episodeLinkAgrees(context.copy(title = name), null))
            assertFalse(file, link(file).episodeLinkAgrees(context, null))
        }
        val other = "[Team] Other Name Season 4 - 06 - A New World.mkv"
        assertTrue(link(other).episodeLinkAgrees(context, "other name"))
        assertFalse(link(other).episodeLinkAgrees(context, "another show"))
    }

    @Test fun aBracketedTitleCanBeTheOnlyNameBeforeTheNumber() {
        for (file in listOf("[Oshi no Ko] - S04E06 (1080p WEB-DL) [SubsPlease].mkv",
            "[Erai-raws] [Oshi no Ko] 4th Season - 06 [1080p CR WEB-DL AVC AAC][MultiSub][AB12CD34].mkv")) {
            assertEquals(file, true, episodeFileClaim(file, target))
            assertTrue(file, link(file).episodeLinkAgrees(context.copy(title = "[Oshi no Ko]"), null))
            assertFalse(file, link(file).episodeLinkAgrees(context, null))
        }
    }

    @Test fun aSecondClaimCannotHideInACaptionCreditOrRepeatedQueryField() {
        val good = "[Team] Dr. Stone Season 4 - 06 (BD 1080p).mkv"
        for (bad in listOf("S0 - 06", "S4 - 00", "S4 - 06-07", "S4 - 06 - 07", "S4 - 06 07",
            "S4 - 06 [07]", "S4 - 06 (07)", "S4 - 06 [E07]", "S4 - 06 Episode 7", "S4 - 06 + 07",
            "S4 - 06 - Part 2", "S4 - 06 PtB", "S4 - 06 CD2", "S4 - 06 [Commentary 1080p]",
            "S4 - 06 - Omake 1080p", "S4 - 06 (Mini Anime)", "S4 - 06 - Picture Drama", "S4 - 06v2v3",
            "E07 S4 - 06", "[07] S4 - 06", "[Omake] S4 - 06", "S4 - 06 [3rd Season]", "S4 - 06 [2nd Season - 07]",
            "S4 - 06 - 07v2", "S4 - 06 [OVA]", "S4 - 06 [Trailer]", "S4 - 06 Extra", "S4 - 06 [Sample]",
            "S4 - 06 [E07v2]", "S4 - 06 [07of12]", "S4 - 06 [S03v2]",
            "S3 S4 - 06", "S4 - 06 Season 3", "Season 3 - 07 S4 - 06", "S4 - 06 3rd Season",
            "S4 - 07 S04E06", "S04E06 S4 - 07", "S4 - 06 4x07", "S4 - 06 S04E06", "S4 - 06.5")) {
            val file = good.replace("Season 4 - 06", bad)
            assertEquals(file, false, episodeFileClaim(file, target))
            assertFalse(file, link(file).episodeLinkAgrees(context, null))
            assertFalse(file, link(good).newBuilder().addQueryParameter("file", good)
                .addQueryParameter("file", file).build().episodeLinkAgrees(context, null))
        }
        assertFalse(link(good).newBuilder().addQueryParameter("path", "S03/$good").build().episodeLinkAgrees(context, null))
        assertFalse(link(good).newBuilder().addQueryParameter("s", "4").addQueryParameter("e", "7")
            .build().episodeLinkAgrees(context, null))
    }

    @Test fun anExtraIsNotASecondFansubCredit() {
        for (tag in listOf("Omake", "Mini Anime", "Picture Drama", "Outtakes", "Commentary", "OVA",
            "Promo Video", "Clean Opening", "Textless Ending", "Special Features", "Highlights")) {
            val file = "[Team] [$tag] Dr. Stone S4 - 06 (1080p).mkv"
            assertNull(tag, file.withoutMemberCredit())
            assertFalse(tag, link(file).episodeLinkAgrees(context, null))
            assertNull(tag, file.replace("S4 - 06", "S04E06").withoutMemberCredit())
        }
        for (team in listOf("Bonus-Raws", "PV-Subs", "Omake-Raws", "Trailer-Raws")) {
            val file = "[$team] Dr. Stone S4 - 06 (1080p).mkv"
            assertTrue(team, link(file).episodeLinkAgrees(context, null))
        }
    }

    @Test fun bareOrdinalsRemainFirstSeasonOnlyAndNeverOverrideAnExplicitSeason() {
        for (credit in listOf("", "[Team] ")) for (tags in listOf("(1080p)", "[1080p][HEVC x265 10bit][Multi-Subs]")) {
            val bare = credit + "Dr. Stone - 06 $tags.mkv"
            val numbered = credit + "Dr. Stone S4 - 06 $tags.mkv"
            assertNotNull(bare, bare.numberedLabel().absoluteAnimeFile())
            assertNull(numbered, numbered.numberedLabel().absoluteAnimeFile())
            assertEquals(true, episodeFileClaim(bare, target.copy(season = 1)))
            assertEquals(false, episodeFileClaim(bare, target))
            assertEquals(false, episodeFileClaim(bare, target.copy(season = 1, episode = 7)))
            assertEquals(true, episodeFileClaim(numbered, target))
        }
    }

    @Test fun theRunningNumberDoesNotDependOnTheCaptionOrTheTagList() {
        val first = target.copy(season = 1)
        for (end in listOf("", " - Sunset", " - The Long Night [1080p]", " - 24 Hours",
            " [1080p][Multiple Subtitle][AB12CD34]", " [1080p DDP5.1]")) {
            for (title in listOf("Mob Psycho 100", "86", "[Erai-raws] Dr. Stone")) {
                val file = "$title - 06$end.mkv"
                assertEquals(file, true, episodeFileClaim(file, first))
                assertEquals(file, false, episodeFileClaim(file, target))
                assertEquals(file, false, episodeFileClaim(file.replace("06", "07"), first))
                assertEquals(file, true, episodeFileClaim(file.replace(" ", "_"), first))
            }
        }
        for (bad in listOf("One Piece - 1100 - Sunset", "Dr. Stone - 06.5", "Dr. Stone - 06-07",
            "Dr. Stone - 06 [07]", "Dr. Stone - 06 (1080p]", "Dr. Stone - 06 S01E06",
            "S02/Dr. Stone - 06 - Sunset", "E07/Dr. Stone - 06 - Sunset"))
            assertEquals(bad, false, episodeFileClaim("$bad.mkv", first))
        assertTrue(link("Dr. Stone - 06 - Sunset.mkv").episodeLinkAgrees(context.copy(season = 1), null))
        assertFalse(link("Other - 06 - Sunset.mkv").episodeLinkAgrees(context.copy(season = 1), null))
        assertEquals(true, episodeFileClaim("Dr. Stone S04E06 - 3 Days.mkv", target))
    }

    @Test fun clipWordsCanAppearOnEitherSideOfAnOrdinal() {
        for (tag in listOf("Digest", "Omake", "Mini Anime", "Picture Drama", "Commentary", "NC OP", "NC ED",
            "OVA", "Clean Ending", "Textless Opening", "PV", "Special Feature", "Extras")) {
            for (s in listOf(1, 4)) {
                val title = if (s == 1) "Dr. Stone" else "Dr. Stone S4"
                for (name in listOf("[$tag 06] $title - 06", "$title - $tag 06", "$title - 06 ($tag)",
                    "$title - 06 (1080p) [$tag]")) {
                    val file = "$name.mkv"
                    assertEquals(file, false, episodeFileClaim(file, target.copy(season = s)))
                    assertFalse(file, link(file).episodeLinkAgrees(s, 6))
                }
            }
        }
    }

    @Test fun filmOrdinalsAreNeutralButAnExplicitEpisodeIsStillAConflict() {
        for (name in listOf("[1994] Pulp Fiction - 1080p BluRay x265", "[007] Goldfinger - 1964 (1080p BluRay)",
            "[1974] The Godfather - 2 (1080p BluRay)", "[Special] K-On! The Movie - 1080p",
            "[Team] Haikyuu!! Season 4 Movie - 1080p", "Mission Impossible 2 - 2000 (1080p BluRay)")) {
            val file = "$name.mkv"
            assertTrue(file, episodeLabelAgrees(file, null, null))
            assertTrue(file, link(file).episodeLinkAgrees(season = null, episode = null))
        }
        assertFalse(episodeLabelAgrees("Show.S01E02.mkv", null, null))
        assertFalse(link("Film.mkv").newBuilder().addQueryParameter("s", "1").addQueryParameter("e", "2")
            .build().episodeLinkAgrees(season = null, episode = null))
    }

    @Test fun longSeparatorsDoNotHideAnEpisodeOrChangeAnUnrecognizedLabel() {
        val file = "Dr. Stone" + " ".repeat(3000) + "S4 - 06" + "_".repeat(3000) + "(1080p).mkv"
        assertEquals(true, episodeFileClaim(file, target))
        assertEquals(false, episodeFileClaim(file.replace("06", "07"), target))
        val unknown = "Dr. Stone - A New World.mkv"
        assertEquals(unknown, unknown.numberedLabel())
        assertNull(episodeFileClaim(unknown, target))
        assertEquals(false, episodeFileClaim("[Team] Dr. Stone - 06 (1080p).mkv", target))
    }
}
