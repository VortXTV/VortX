package com.vortx.android.skip

import com.vortx.android.engine.EngineState
import com.vortx.android.integrations.buildMediaRef
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class MountedSkipTest {
    @Test fun onlyDirectOrMappableAnimeTitlesAreAdmitted() {
        assertTrue(AniSkipService.supports("mal:42"))
        assertTrue(AniSkipService.supports("kitsu:720"))
        for (id in listOf("anidb:3", "anilist:33", "mal:", "mal:0", "mal:-1", "mal:+1", "mal:2147483648",
            "kitsu:..", "kitsu:٣", "kitsu:0", "kitsu:1?ep=2", "kitsu:1:", "mal:1:bogus")) {
            assertFalse(id, AniSkipService.supports(id))
        }
    }

    @Test fun onlyAnUnambiguousAnimeRelationCanAuthorizeASecondRequest() {
        val mapping = """{"attributes":{"externalSite":"myanimelist/anime","externalId":"42"}}"""
        fun mapped(rows: String) = AniSkipService.mappedMalId("""{"data":[$rows]}""")
        assertEquals(42, mapped(mapping))
        assertEquals(42, mapped("$mapping,$mapping"))
        for (bad in listOf("", mapping.replace("anime", "manga"), mapping.replace("42", "-1"),
            mapping.replace("42", "0"), mapping.replace("\"42\"", "42"), mapping + "," + mapping.replace("42", "84"))) {
            assertNull(bad, mapped(bad))
        }
    }

    private fun detail(id: String, vararg episodes: Episode) =
        MetaDetail(id, MediaType.SERIES, "Series", videos = episodes.toList())

    private fun episode(id: String, season: Int, number: Int) = Episode(id, "Episode", season, number)

    private fun mounted(detail: MetaDetail, row: Episode?): Playable =
        Playable("file:///fixture", detail.name, watchPartyVideoId = row?.id ?: detail.id,
            mediaRef = buildMediaRef(detail.type, detail.id, row, detail.name, null),
            skipIdentity = detail.skipIdentity(detail.id, detail.type, row?.id, row))

    @Test fun titleTimingDoesNotCreateAnAnimeScrobble() {
        for (id in listOf("mal:42", "kitsu:720")) {
            val row = episode("$id:1:2", 1, 2)
            val selected = mounted(detail(id, row), row)
            assertNull(selected.mediaRef)
            assertEquals(id, selected.mountedSkipIdentity()?.metaId)
            assertEquals(2, selected.mountedSkipIdentity()?.episode)
            assertNull(selected.copy(isLive = true).mountedSkipIdentity())
            assertNull(selected.copy(isTrailer = true).mountedSkipIdentity())
            assertNull(selected.copy(watchPartyVideoId = "$id:1:3").mountedSkipIdentity())
            assertNull(mounted(detail(id, row), null).mountedSkipIdentity())
        }
    }

    @Test fun seasonLocalNumbersCannotAliasOneAnimeEpisode() {
        for (id in listOf("mal:42", "kitsu:720")) {
            val first = episode("$id:1:2", 1, 2)
            val second = episode("$id:2:2", 2, 2)
            val special = episode("$id:0:2", 0, 2)
            val absolute = episode("$id:2", 0, 2).copy(hasExplicitSeason = false)
            val opaque = absolute.copy(id = "opaque")
            val show = detail(id, first, second, special, absolute, opaque)
            assertEquals(2, mounted(show, first).mountedSkipIdentity()?.episode)
            assertEquals(2, mounted(show, absolute).mountedSkipIdentity()?.episode)
            for (bad in listOf(second, special, opaque)) assertNull(mounted(show, bad).mountedSkipIdentity())
        }
    }

    @Test fun onlyTheSelectedRowMayNameAnEpisode() {
        val row = episode("kitsu:720:1:2", 1, 2)
        val show = detail("kitsu:720", row)
        assertNull(show.skipIdentity("kitsu:721", show.type, row.id, row))
        assertNull(show.skipIdentity(show.id, show.type, "kitsu:720:1:3", row))
        assertNull(show.skipIdentity(show.id, MediaType.MOVIE, row.id, row))
        assertNull(mounted(show.copy(videos = listOf(row, row.copy(episode = 3))), row).mountedSkipIdentity())
        for (wrong in listOf(row.copy(episode = 3), row.copy(season = 2), row.copy(id = "mal:720:1:2"),
            row.copy(id = "kitsu:720:1:0", episode = 0), row.copy(id = "kitsu:720"))) {
            assertNull(mounted(detail(show.id, wrong), wrong).mountedSkipIdentity())
        }
    }

    @Test fun nativeSourceBindingMustStillMatchTheSelectedAnimeEpisode() {
        val context = PlaybackContext(PlaybackContext.Owner("viewer", false), "kitsu:720", "kitsu:720:1:2",
            "series", 1, 2, "Streaming", null, PlaybackContext.Provenance(null, null, false, null, null),
            nativeSessionRevision = 13L)
        val row = episode(context.videoId, 1, 2)
        val selected = mounted(detail(context.contentId, row), row).copy(playbackContext = context)
        assertEquals(2, selected.mountedSkipIdentity()?.episode)
        assertNull(selected.copy(skipIdentity = null, watchPartyVideoId = null).mountedSkipIdentity())
        for (bad in listOf(context.copy(videoId = "kitsu:720:1:3"), context.copy(contentId = "kitsu:721"),
            context.copy(episode = 3), context.copy(season = 2), context.copy(type = "movie"))) {
            assertNull(selected.copy(playbackContext = bad).mountedSkipIdentity())
        }
    }

    @Test fun downloadedEpisodeMustProveItsOwnContentAndCoordinates() {
        val context = PlaybackContext(PlaybackContext.Owner("viewer", false), "kitsu:720", "kitsu:720:1:2",
            "series", 1, 2, "Saved", null, PlaybackContext.Provenance(null, null, false, null, null))
        val saved = Playable("file:///fixture", "Saved", playbackContext = context)
        assertEquals("kitsu:720", saved.mountedSkipIdentity()?.metaId)
        assertNull(context.toMediaRef())
        for (bad in listOf(context.copy(videoId = "opaque"), context.copy(contentId = "kitsu:721"),
            context.copy(episode = 3), context.copy(episode = null), context.copy(season = null),
            context.copy(type = "channel"))) {
            assertNull(saved.copy(playbackContext = bad).mountedSkipIdentity())
        }
        assertNull(saved.copy(watchPartyVideoId = "kitsu:720:1:3").mountedSkipIdentity())
        val foreignRef = buildMediaRef(MediaType.SERIES, "tt1234567", episode("tt1234567:1:2", 1, 2), null, null)
        assertNull(saved.copy(mediaRef = foreignRef).mountedSkipIdentity())
    }

    @Test fun aMissingSeasonNeverBecomesASpecialOrFilm() {
        fun row(numbers: String): MountedSkipIdentity? {
            val json = """{"metaItems":[{"content":{"type":"Ready","content":{
                "type":"series","id":"tvdb:702","name":"Show","videos":[{"id":"opaque",$numbers}]
            }}}]}"""
            val detail = checkNotNull(EngineState.parseMetaDetail(json))
            return mounted(detail, detail.videos.single()).mountedSkipIdentity()
        }
        assertEquals(0, row(""""season":0,"episode":3""")?.season)
        for (bad in listOf(""""episode":3""", """"season":null,"episode":3""", """"season":0""",
            """"season":0,"episode":0""", """"season":1.9,"episode":3""", """"season":0,"episode":3.9""")) {
            assertNull(bad, row(bad))
        }
    }

    @Test fun filmsAndEpisodesUseTheMatchingDomainAndTheExactCut() {
        val movie = MetaDetail("tmdb:movie:101", MediaType.MOVIE, "Film")
        val title = checkNotNull(mounted(movie, null).mountedSkipIdentity())
        val lookup = TheIntroDBV4.lookup(title.metaId, title.season, title.episode, 3600.073)
        assertTrue(lookup!!.url.endsWith("tmdb_id=101&duration_ms=3600073"))
        val row = episode("tvdb:702:0:3", 0, 3)
        val special = checkNotNull(mounted(detail("tvdb:702", row), row).mountedSkipIdentity())
        val query = TheIntroDBV4.lookup(special.metaId, special.season, special.episode, 1440.0)
        assertTrue(query!!.url.endsWith("tvdb_id=702&season=0&episode=3&duration_ms=1440000"))
        for (id in listOf("tmdb:10000001", "tvdb:100000001", "tmdb:tv:101", "mal:101", "anidb:4")) {
            assertNull(mounted(movie.copy(id = id), null).mountedSkipIdentity())
        }
        assertNull(mounted(detail("tt1234567"), null).mountedSkipIdentity())
    }

    @Test fun lateOpeningCannotMoveToTheNextEpisode() = runBlocking {
        val row = episode("mal:42:1:2", 1, 2)
        val first = mounted(detail("mal:42", row), row)
        val next = episode("mal:42:1:3", 1, 3)
        var active = first
        val finish = CompletableDeferred<Unit>()
        val pending = async(start = CoroutineStart.UNDISPATCHED) {
            first.mountedSkipIdentity()!!.loadIfCurrent(
                current = { active === first },
                read = { finish.await(); listOf(SegmentCandidate(SkipSegment.Kind.INTRO, 15.0, 105.0,
                    SegmentCandidate.Source.CROWD_API, 0.92)) },
            )
        }
        active = mounted(detail("mal:42", next), next)
        finish.complete(Unit)
        assertNull(pending.await())
        assertNull(first.mountedSkipIdentity()!!.loadIfCurrent({ false }) { error("retired mount") })
    }
}
