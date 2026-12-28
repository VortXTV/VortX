package com.vortx.android.player.queue

import com.vortx.android.engine.EngineState
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.PreferredEpisode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaybackQueueAcceptedTargetTest {
    private fun entry(type: MediaType = MediaType.MOVIE, hint: PreferredEpisode? = null) = PlaybackQueueEntry(
        "00000000-0000-0000-0000-000000000001",
        MetaItem("catalog-target", type, "Queued title", preferredEpisode = hint),
    )
    private fun metadata(type: MediaType = MediaType.MOVIE, videos: List<Episode> = emptyList()) =
        MetaDetail("catalog-target", type, "Loaded title", videos = videos)

    private fun projected(fields: String, type: String = "movie", request: String = "") =
        requireNotNull(EngineState.parseMetaDetail("""{"metaItems":[{$request"content":{"type":"Ready","content":{
            "id":"catalog-target","type":"$type","name":"Example",$fields
        }}}]}"""))

    @Test fun `ordinary on demand source identity must reach policy without disqualifying a title`() {
        val detail = projected(""""canPlay":true""", request = """"request":{"base":"https://example.invalid"},""")
        assertTrue(detail.liveSource != null)
        val candidate = PlaybackQueueAcceptedTarget.fromDetail(detail, null, null)
        assertEquals(detail.liveSource, candidate?.liveSource)
        assertTrue(PlaybackQueueAcceptedTarget.matches(entry(), detail, null, false))
    }

    @Test fun `provider exclusions survive movie and series projection including nested hints`() {
        for (fields in listOf(""""isPrivate":true""", """"hidden":true""", """"protected":true""",
            """"canPlay":false""", """"behaviorHints":{"is_private":true}""",
            """"behaviour_hints":{"can_play":false}""", """"rights":{"hidden":true}""")) {
            for (type in listOf(MediaType.MOVIE, MediaType.SERIES)) {
                val loaded = projected(fields, type.id)
                assertFalse(fields, PlaybackQueueAcceptedTarget.canOpen(entry(type).item, loaded))
                assertTrue(fields, PlaybackQueueAcceptedTarget.fromDetail(loaded, null, null) == null)
            }
        }
    }

    @Test fun `display fallbacks never supply a missing or coerced queue identity`() {
        for (fields in listOf(""""id":"catalog-target"""", """"id":"catalog-target","type":"unknown"""",
            """"id":42,"type":"movie"""")) {
            val detail = requireNotNull(EngineState.parseMetaDetail("""{"metaItems":[{"content":{"type":"Ready",
                "content":{"name":"Example",$fields}}}]}"""))
            assertTrue(fields, PlaybackQueueAcceptedTarget.fromDetail(detail, null, null) == null)
        }
    }

    @Test fun `provider exclusion on one episode leaves a different episode usable`() {
        val detail = projected(""""videos":[{"id":"denied","season":1,"episode":1,"behaviorHints":{"canPlay":false}},
            {"id":"allowed","season":1,"episode":2,"isPrivate":false}]""", "series")
        val (denied, allowed) = detail.videos
        assertTrue(PlaybackQueueAcceptedTarget.fromDetail(detail, allowed, allowed.id) != null)
        assertTrue(PlaybackQueueAcceptedTarget.fromDetail(detail, denied, denied.id) == null)
        assertFalse(PlaybackQueueAcceptedTarget.matches(entry(MediaType.SERIES), detail, denied.id, false))
        assertFalse(PlaybackQueueAcceptedTarget.matches(entry(MediaType.SERIES, PreferredEpisode(1, 1, denied.id)),
            detail, denied.id, false))
    }

    @Test fun `a generic series cannot consume an ineligible missing or ambiguous selection`() {
        val queued = entry(MediaType.SERIES)
        val selected = Episode("video", "Pilot", 1, 1)
        val loaded = metadata(MediaType.SERIES, listOf(selected))
        for (rows in listOf(emptyList(), listOf(selected.copy(shuffleBlocked = true)),
            listOf(selected.copy(released = "2999-01-01")), listOf(selected.copy(hasExplicitEpisode = false)),
            listOf(selected, selected.copy(episode = 2)))) {
            assertFalse(PlaybackQueueAcceptedTarget.matches(queued, loaded.copy(videos = rows), selected.id, false))
        }
        assertFalse(PlaybackQueueAcceptedTarget.matches(queued, loaded, null, false))
        assertFalse(PlaybackQueueAcceptedTarget.matches(queued, loaded, "unknown", false))
    }

    @Test fun `only the currently selected exact row can be added from detail`() {
        val episode = Episode("tt7:0:3", "Special", 0, 3)
        val detail = metadata(MediaType.SERIES, listOf(episode)).copy(id = "tt7")
        val item = PlaybackQueueAcceptedTarget.fromDetail(detail, episode, episode.id)
        assertEquals(PreferredEpisode(0, 3, episode.id), item?.preferredEpisode)
        assertTrue(PlaybackQueueAcceptedTarget.fromDetail(detail, episode, "changed") == null)
        assertTrue(PlaybackQueueAcceptedTarget.fromDetail(detail, null, episode.id) == null)
        assertTrue(PlaybackQueueAcceptedTarget.fromDetail(detail.copy(liveEvidence = true), episode, episode.id) == null)
        assertTrue(PlaybackQueueAcceptedTarget.fromDetail(detail, episode.copy(id = "stale"), null) == null)
        assertTrue(PlaybackQueueAcceptedTarget.fromDetail(detail.copy(videos = emptyList()), null, null) != null)
        assertTrue(PlaybackQueueAcceptedTarget.fromDetail(metadata(), null, null) != null)
    }

    @Test fun `queued launch requires one explicit current row before looking up any sources`() {
        val selected = Episode("opaque", "Special", 0, 4)
        val item = entry(MediaType.SERIES, PreferredEpisode(0, 4, selected.id)).item
        val detail = metadata(MediaType.SERIES, listOf(selected))
        assertTrue(PlaybackQueueAcceptedTarget.canOpen(item, detail))
        // Native metadata also includes ordinary episode identities in this alias set.
        assertTrue(PlaybackQueueAcceptedTarget.canOpen(item, detail.copy(liveAliases = setOf("ordinary-video"))))
        for (bad in listOf(detail.copy(videos = emptyList()), detail.copy(id = "other"),
            detail.copy(videos = listOf(selected.copy(id = "fallback"))),
            detail.copy(videos = listOf(selected.copy(hasExplicitSeason = false))),
            detail.copy(videos = listOf(selected.copy(shuffleBlocked = true))),
            detail.copy(videos = listOf(selected.copy(released = "2999-01-01"))),
            detail.copy(videos = listOf(selected.copy(released = "invalid"))),
            detail.copy(videos = listOf(selected.copy(hasExplicitEpisode = false))),
            detail.copy(videos = listOf(selected, selected.copy(episode = 5))),
            detail.copy(liveEvidence = true), detail.withEpisodeChoices { listOf(selected) })) {
            assertFalse(PlaybackQueueAcceptedTarget.canOpen(item, bad))
        }
        val ambiguous = item.copy(preferredEpisode = PreferredEpisode(0, 4))
        assertFalse(PlaybackQueueAcceptedTarget.canOpen(ambiguous,
            detail.copy(videos = listOf(selected, selected.copy(id = "another")))))
    }

    @Test fun `movie acknowledgement requires the exact queued catalog ID and media type`() {
        val queued = entry()
        val loaded = metadata()
        assertTrue(PlaybackQueueAcceptedTarget.matches(queued, loaded, null, false))
        assertFalse(PlaybackQueueAcceptedTarget.matches(queued, loaded.copy(id = "nested-other-title"), null, false))
        assertFalse(PlaybackQueueAcceptedTarget.matches(queued, loaded.copy(type = MediaType.SERIES), null, false))
    }

    @Test fun `trailer and live targets cannot acknowledge a queued movie or episode`() {
        assertFalse(PlaybackQueueAcceptedTarget.matches(entry(), metadata(), null, true))
        val episode = Episode("episode-1", "Episode", 1, 1)
        assertFalse(PlaybackQueueAcceptedTarget.matches(entry(MediaType.SERIES),
            metadata(MediaType.SERIES, listOf(episode)), episode.id, true))
        for (liveType in listOf(MediaType.CHANNEL, MediaType.TV)) {
            assertFalse(PlaybackQueueAcceptedTarget.matches(entry(liveType), metadata(liveType), null, false))
        }
    }

    @Test fun `a generic queued series accepts its normal currently selected episode`() {
        val selected = Episode("provider-episode-7", "Episode seven", 2, 7)
        val queued = entry(MediaType.SERIES)
        assertTrue(PlaybackQueueAcceptedTarget.matches(queued,
            metadata(MediaType.SERIES, listOf(Episode("episode-6", "Previous", 2, 6), selected)), selected.id, false))
    }

    @Test fun `exact hinted episode accepts matching coordinates and optional opaque ID without changing source`() {
        val selected = Episode("opaque-provider-special", "Special", 0, 2)
        val hinted = entry(MediaType.SERIES, PreferredEpisode(0, 2, selected.id))
        val before = hinted.copy(item = hinted.item.copy())
        val loaded = metadata(MediaType.SERIES, listOf(selected))
        assertTrue(PlaybackQueueAcceptedTarget.matches(hinted, loaded, selected.id, false))
        assertTrue(PlaybackQueueAcceptedTarget.matches(
            entry(MediaType.SERIES, PreferredEpisode(0, 2)), loaded, selected.id, false))
        assertFalse(PlaybackQueueAcceptedTarget.matches(hinted, loaded.copy(id = "other-series"), selected.id, false))
        assertEquals(before, hinted)
    }

    @Test fun `wrong season episode or required opaque video identity cannot acknowledge the entry`() {
        val selected = Episode("opaque-episode", "Selected", 2, 7)
        val queued = entry(MediaType.SERIES, PreferredEpisode(2, 7, selected.id))
        for (wrongCoordinates in listOf(selected.copy(season = 1), selected.copy(episode = 8))) {
            assertFalse(PlaybackQueueAcceptedTarget.matches(queued,
                metadata(MediaType.SERIES, listOf(wrongCoordinates)), selected.id, false))
        }
        val differentOpaqueId = selected.copy(id = "other-provider-episode")
        assertFalse(PlaybackQueueAcceptedTarget.matches(queued,
            metadata(MediaType.SERIES, listOf(differentOpaqueId)), differentOpaqueId.id, false))
    }

    @Test fun `hinted episode requires one unique actually loaded row for the selected identity`() {
        val selected = Episode("opaque-episode", "Selected", 2, 7)
        val queued = entry(MediaType.SERIES, PreferredEpisode(2, 7, selected.id))
        val loaded = metadata(MediaType.SERIES, listOf(selected))
        for (missingId in listOf(null, "", " ", "not-loaded")) {
            assertFalse(PlaybackQueueAcceptedTarget.matches(queued, loaded, missingId, false))
        }
        assertFalse(PlaybackQueueAcceptedTarget.matches(queued, metadata(MediaType.SERIES), selected.id, false))
        assertFalse(PlaybackQueueAcceptedTarget.matches(queued,
            metadata(MediaType.SERIES, listOf(selected, selected.copy(title = "Duplicate row"))), selected.id, false))
    }
}
