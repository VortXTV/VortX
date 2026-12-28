package com.vortx.android.player

import com.vortx.android.model.MediaRef
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.player.subtitles.CaptionEpisode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class SeasonCaptionIdentityTest {
    private val context = PlaybackContext(PlaybackContext.Owner("viewer", true), "tt1234567", "tt1234567:1:5",
        "series", 1, 5, "Title", null, PlaybackContext.Provenance(null, null, false, null, null))
    private val ref = MediaRef(isSeries = true, imdb = "tt1234567", season = 1, episode = 5)
    private val play = Playable("local", "Title", playbackContext = context, mediaRef = ref)
    private val expected = CaptionEpisode.create(context.contentId, 1, 5, context.videoId)

    @Test fun streamedAndOfflineEpisodeAreTheSameExactTarget() {
        assertEquals(expected, play.captionEpisode("viewer"))
        val stream = play.copy(playbackContext = null, watchPartyVideoId = context.videoId)
        assertEquals(expected, stream.captionEpisode("viewer"))
        assertNull(stream.copy(watchPartyVideoId = null).captionEpisode("viewer"))
        assertNull(stream.copy(watchPartyVideoId = "tt1234567:1:6").captionEpisode("viewer"))
    }

    @Test fun ownerAndAllSuppliedCoordinatesMustAgree() {
        assertNull(play.captionEpisode("other"))
        assertNull(play.copy(watchPartyVideoId = "unrelated").captionEpisode("viewer"))
        assertNull(play.copy(mediaRef = ref.copy(imdb = "tt2222222")).captionEpisode("viewer"))
        assertNull(play.copy(mediaRef = ref.copy(episode = 6)).captionEpisode("viewer"))
        assertNull(play.copy(mediaRef = ref.copy(isSeries = false)).captionEpisode("viewer"))
        assertNull(play.copy(isLive = true).captionEpisode("viewer"))
        assertNull(play.copy(isTrailer = true).captionEpisode("viewer"))
        assertNull(play.copy(playbackContext = context.copy(hasExplicitSeason = false)).captionEpisode("viewer"))
        assertNull(play.copy(playbackContext = context.copy(hasExplicitEpisode = false)).captionEpisode("viewer"))
    }
}
