package com.vortx.android.ratings

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class RatingsContinuityTest {
    @Test fun retainsEveryPrimaryProviderWhenTheOptionalReplyIsMissing() {
        val anime = MdbListRatings(mal = 8.7)
        assertEquals(anime, RatingPresentation.merged(anime))
        val all = MdbListRatings(8.1, 0, 76, 86, 89, 4.2, 82, 8.8, 8.5, 85)
        assertEquals(all, RatingPresentation.merged(all))
        assertFalse(RatingPresentation.needsFill(all))
        assertTrue(RatingPresentation.needsFill(anime))
        assertTrue(RatingPresentation.needsFill(null))
        assertNull(RatingPresentation.merged(null, MdbListRatings()))
    }

    @Test fun fillsEachMissingProviderWithoutReplacingRealZerosOrRescaling() {
        val main = MdbListRatings(imdb = 8.1, rottenTomatoes = 0, rtAudience = 0, mal = 8.5, kitsu = 77)
        val personal = MdbListRatings(7.2, 81, 69, 73, 55, 4.1, 80, 7.8, 8.3, 84)
        val result = RatingPresentation.merged(main, personal, "9.0")!!
        assertEquals(MdbListRatings(8.1, 0, 69, 73, 0, 4.1, 80, 8.5, 8.3, 77), result)
        assertEquals(personal, RatingPresentation.merged(null, personal))
        assertEquals(listOf("8.1", "0%", "69", "73%", "8.5", "77%", "0%", "4.1", "80%", "8.3"),
            RatingsFormat.tokens(result).map { it.value })
    }

    @Test fun imdbIsDisplayedOnceEvenWhenOnlyTheServiceHasIt() {
        val scores = RatingPresentation.merged(MdbListRatings(imdb = 7.4), fallbackIMDb = null)
        assertEquals(7.4, scores?.imdb)
        assertNull(RatingPresentation.belowHero(scores))
        val withAnime = RatingPresentation.merged(MdbListRatings(mal = 8.1), fallbackIMDb = "8.3")
        assertEquals(MdbListRatings(mal = 8.1), RatingPresentation.belowHero(withAnime))
    }

    @Test fun smallScaleProvidersNormaliseOnceAndRejectInvalidValues() {
        assertEquals(4.2, RatingsFormat.scaled(84.0, 5.0))
        assertEquals(8.4, RatingsFormat.scaled(84.0, 10.0))
        assertEquals(4.2, RatingsFormat.scaled(4.2, 5.0))
        assertEquals(0.0, RatingsFormat.scaled(0.0, 10.0))
        assertNull(RatingsFormat.scaled(100.1, 10.0))
        assertNull(RatingsFormat.scaled(Double.NaN, 10.0))
    }

    @Test fun invalidScoresCannotReplaceMetadataOrPreventAValidFill() {
        val broken = MdbListRatings(88.0, 101, -1, -10, 700, Double.NaN, 101, -8.0, 10.1, 200)
        assertTrue(RatingPresentation.needsFill(broken))
        val secondary = MdbListRatings(rottenTomatoes = 0, metacritic = 75)
        assertEquals(secondary.copy(imdb = 8.1), RatingPresentation.merged(broken, secondary, "8.1"))
        assertNull(RatingPresentation.merged(null, broken))
    }

    @Test fun locallySuppliedImdbCanStandAloneOrFillAPartialReply() {
        assertEquals(MdbListRatings(imdb = 0.0), RatingPresentation.merged(null, fallbackIMDb = " 0 "))
        assertEquals(MdbListRatings(imdb = 7.8, mal = 8.2),
            RatingPresentation.merged(MdbListRatings(mal = 8.2), fallbackIMDb = "7.8"))
        for (bad in listOf("", "N/A", "NaN", "-1", "10.1", "Infinity")) {
            assertNull(RatingPresentation.merged(null, fallbackIMDb = bad))
        }
    }
}
