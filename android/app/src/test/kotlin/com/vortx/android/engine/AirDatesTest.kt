package com.vortx.android.engine

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamSource
import org.junit.Assert.*
import org.junit.Test

class AirDatesTest {
    private val installation = SourceInstallation()
    private val first = Episode("series:11:10", "First", 11, 10, released = "2024-04-21")
    private val next = Episode("series:11:11", "Second", 11, 11, released = "2024-04-28")
    private val detail = MetaDetail("series", MediaType.SERIES, "Weekly News", videos = listOf(first, next))
    private val owner = ContinueWatchingOwner("viewer", "slot", "account", true, 1L)

    private fun member(name: String, key: String = "next"): StreamSource {
        val file = "$name.1080p.WEB.h264-EDITH.mkv"
        return StreamSource(key, "Aggregate", "[TB+] 1080p", filename = file,
            url = "https://media.invalid/files/$key/$file", bingeGroup = "addon.id|1080p|WEB",
            sourceInstallation = installation, nativePlaybackToken = key)
    }

    private val watched = member("Weekly.News.2024.04.21", "played")
    private val candidate = member("Weekly.News.2024.04.28")

    private fun video(row: StreamSource, episode: Episode): Playable {
        val context = PlaybackContext(PlaybackContext.Owner("viewer", true), detail.id, episode.id, detail.type.id,
            episode.season, episode.episode, detail.name, null, PlaybackContext.Provenance(null, null, false, null, null), 1L)
        return Playable(row.url!!, detail.name, watchPartyVideoId = episode.id, mountIdentity = Any(),
            episodeTitle = episode.title, playbackContext = context)
    }

    private fun capture(row: StreamSource = watched, to: String? = next.id, playing: Playable = video(row, first)) =
        WatchedRelease.capture(row, playing, 1080, "en", 2L, observedEnglish = true, advancingTo = to)

    private fun admits(row: StreamSource, target: Episode = next, meta: MetaDetail = detail) =
        WatchedRelease.permitsPickedMember(row, meta, target, watched, first.id)

    @Test fun datesIdentifyOneCatalogueEpisodeAndNeverSupplyAnOrdinal() {
        val proof = requireNotNull(capture())
        for (name in listOf("Weekly.News.2024.04.28", "Weekly.News.2024-04-28.Guest",
            "Weekly.News.S11E11.April.28.2024")) {
            val row = member(name)
            assertTrue(name, admits(row))
            assertEquals(name, true, proof.matchesAirDate(row, next, detail))
            assertTrue(name, proof.matchesResolvedEpisode(video(row, next), row, next, detail, owner, EpisodePlaybackAccess()))
        }
        assertNull(proof.matchesAirDate(member("Weekly.News.S11E11"), next, detail))
    }

    @Test fun aMountedDateOnlyWitnessesAnActualAdvance() {
        assertNull(capture(to = null))
        assertNull(capture(to = first.id))
        assertNull(capture(playing = video(watched, first).copy(mountIdentity = null)))
        assertNull(capture(playing = video(watched, first).copy(url = candidate.url!!)))
        for (name in listOf("Weekly.News.2024.02.31", "Weekly.News.2024.04.21.2024.04.22", "Other.News.2024.04.21"))
            assertNull(name, capture(member(name, "played")))
    }

    @Test fun onlyTheUniqueUtcReleaseDayCounts() {
        fun matches(at: String?): Boolean {
            val target = next.copy(released = at)
            return admits(candidate, target, detail.copy(videos = listOf(first, target)))
        }
        assertTrue(matches("2024-04-29T01:20:00+02:00"))
        assertFalse(matches("2024-04-28T23:20:00-02:00"))
        for (bad in listOf(null, "", "2024-04", "2024-04-27", "2024-04-31", "2024-04-28T01:00:00"))
            assertFalse(bad, matches(bad))
        val duplicate = next.copy(id = "series:11:12", episode = 12)
        assertFalse(admits(candidate, meta = detail.copy(videos = detail.videos + duplicate)))
        assertFalse(admits(candidate, meta = detail.copy(videos = listOf(first.copy(released = "2024-04-20"), next))))
    }

    @Test fun datesCannotOverruleOtherFileOrEpisodeClaims() {
        for (name in listOf("Another.News.2024.04.28", "Weekly.News.UK.2024.04.28", "Weekly.News.2024.04.21",
            "Weekly.News.2024.04.28.2024.04.29", "Weekly.News.2024.04.28.2024.04.28", "Weekly.News.S10E11.2024.04.28",
            "Weekly.News.2024.04.28.S12", "Weekly.News.2024.04.28.S11E12", "Weekly.News.2024.04.28.Sample",
            "Weekly.News.2024.04.28.E12", "Weekly.News.2024.04.28.Trailer"))
            assertFalse(name, admits(member(name)))
        assertFalse(admits(candidate.copy(description = "Other.News.2024.04.28.1080p.mkv")))
        assertFalse(admits(candidate.copy(title = "Weekly News S10E11")))
        assertFalse(admits(candidate.copy(url = candidate.url!!.replace("04.28", "04.21"))))
        assertFalse(admits(candidate.copy(url = candidate.url + "?season=10&episode=11")))
        assertFalse(admits(candidate.copy(url = candidate.url + "?filename=Weekly.News.2024.04.21.mkv")))
    }

    @Test fun aDateCannotRenameTheSameFileOrGrantAnotherTransport() {
        assertFalse(admits(watched, first))
        for (row in listOf(candidate.copy(url = watched.url), candidate.copy(url = watched.url + "?renew=1"),
            candidate.copy(nativePlaybackToken = watched.nativePlaybackToken),
            candidate.copy(sourceInstallation = SourceInstallation()), candidate.copy(addon = "Other"),
            candidate.copy(url = candidate.url!!.replace("https:", "http:")),
            candidate.copy(url = null, infoHash = "a".repeat(40)), candidate.copy(url = candidate.url + "?exp=1000000000")))
            assertFalse(row.id, admits(row))
        val hash = "a".repeat(16)
        assertFalse(WatchedRelease.permitsPickedMember(candidate.copy(videoHash = hash), detail, next,
            watched.copy(videoHash = hash), first.id))
    }

    @Test fun resolvingADatedMemberStillRequiresTheOriginalOwnerAndDelivery() {
        val proof = requireNotNull(capture())
        val selected = video(candidate, next)
        for (wrong in listOf(selected.copy(url = watched.url!!), selected.copy(transportUrl = watched.url),
            selected.copy(isLive = true), selected.copy(isTorrent = true), video(candidate, first)))
            assertFalse(proof.matchesResolvedEpisode(wrong, candidate, next, detail, owner, EpisodePlaybackAccess()))
        assertFalse(proof.matchesResolvedEpisode(selected, candidate, next, detail, owner.copy(revision = 2L),
            EpisodePlaybackAccess()))
    }
}
