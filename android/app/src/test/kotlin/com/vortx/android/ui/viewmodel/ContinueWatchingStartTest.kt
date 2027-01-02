package com.vortx.android.ui.viewmodel

import com.vortx.android.home.ContinueWatchingAdmission
import com.vortx.android.home.currentContinueWatchingPosition
import com.vortx.android.home.localContinueWatchingAdmission
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.model.Episode
import com.vortx.android.model.LibraryItemInfo
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.PreferredEpisode
import com.vortx.android.sources.SourceRequestFence
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.runBlocking
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamSource
import java.io.File
import org.junit.Assert.*
import org.junit.Test

class ContinueWatchingStartTest {
    private val movie = MetaItem("title", MediaType.MOVIE, "Film", resumeSeconds = 123.456,
        progress = .25f, continueWatchingActivityAtMillis = 50)

    @Test fun deliveryCodesAreNotEpisodeLabelsButFilesFoldersAndSelectorsStillCount() {
        val episode = Episode("series:2:3", "Arrival", 2, 3)
        val start = ContinueWatchingStart(episode, 0L)
        val code = "aY2elURIYQa8xZ2J_hGkta4X9-7I4SO3goUfHNnr3yyeLoUyEcXHmT6mJaJBqPwdgE6X5"
        val file = "Example.S02E03.Arrival.1080p.BluRay.REMUX.AVC-Group.mkv"
        fun accepts(route: String) = start.acceptsPlayback(
            Playable("https://media.invalid/$route", "Example", watchPartyVideoId = episode.id), "series", "p", 1080)
        for (path in listOf("api/v1/engine/stream/$code", "api/v1/proxy/e.$code.$code/$file",
            "api/v1/debrid/playback/$code/-/$code/$code/$file", "dl/$code/$file", "dl/$code.mkv")) {
            assertTrue(accepts(path))
        }
        for (path in listOf("dl/${code}S02E04/$file", "dl/${code}9S02E04.mkv", "dl/${code}S02E03E04.mkv",
            "dl/$code/Show_2x04_Another_Story.mkv", "dl/$code/Show_Season2_2x04_An_Episode.mkv", "dl/$code/S02/E04/$file", "dl/$code/Trailer/$file",
            "dl/$code/Example_2x04_Arrival.mkv", "dl/$code/archive.rar/$file", "dl/$code/Example.S02E03.720p.mkv",
            "dl/$code/$file?season=2&episode=4", "dl/$code/$file?file=Example.S02E04.mkv")) {
            assertFalse(accepts(path))
        }
    }

    @Test fun everyEpisodeClaimBetweenAndInsideTwoDeliveryCodesStillCounts() {
        val episode = Episode("series:2:3", "Arrival", 2, 3)
        val start = ContinueWatchingStart(episode, 0L)
        val k = "xZ2JhGkta4X92aY2elURIYQa"
        fun accepts(route: String) = start.acceptsPlayback(
            Playable("https://media.invalid/dl/$route", "Example", watchPartyVideoId = episode.id), "series", "p", 1080)
        val bad = listOf("$k-S02E03-$k-S02E04-$k.mkv", "$k-S02E04-$k-S02E03-$k.mkv",
            "$k?filename=$k-S02E03-$k-S02E04.mkv", "$k-S2E4-$k.mkv", "$k-Episode-04-$k.mkv", "$k-ep4-$k.mkv",
            "$k-2x4-$k.mkv", "${k}_S02E03-E04_${k}.mkv", "$k-S02E03-04-$k.mkv", "${k}S02E04.mkv",
            "$k-S02E03E04-$k.mkv", "$k-Trailer-$k.mkv", "$k-720p-$k.mkv", "$k-S02E03-$k.rar")
        val ok = listOf("$k-S02E03-$k.mkv", "$k-S2E3-$k.mkv", "$k-Episode-03-$k.mkv", "$k-2x03-$k.mkv",
            "S02E03-${k}_04-$k.mkv", "$k?filename=$k-S02E03-$k.mkv")
        assertEquals(emptyList<Int>(), bad.indices.filter { accepts(bad[it]) })
        assertEquals(emptyList<Int>(), ok.indices.filterNot { accepts(ok[it]) })
    }

    @Test fun progressDuringLookupAndAgainAfterReadyKeepsTheOriginalTapAndMount() = runBlocking {
        for (card in listOf(movie, series)) {
            var row = card
            val grant = localContinueWatchingAdmission(checkNotNull(PlaybackOwnerEpoch.capture()), card,
                row = { row }, viewer = { true })
            val pressed = card.copy(continueWatchingAdmission = grant)
            val selected = card.preferredEpisode?.videoIdentity
            val detail = (if (selected == null) MetaDetail(card.id, card.type, card.name) else meta)
                .copy(libraryItem = history(selected ?: card.id, 123_456))
            val fence = SourceRequestFence("owner")
            val token = fence.begin("owner", selected)
            val complete = MutableStateFlow<SourceRequestFence.Token?>(null)
            val pending = async(start = CoroutineStart.UNDISPATCHED) {
                awaitRememberedPublication(token, MutableStateFlow(EpisodeSourceSettlement(token)), complete,
                    { grant.canStart() && fence.accepts(it, "owner") &&
                        continueWatchingStart(pressed, detail, it.targetId) != null }) { "source" }
            }
            assertFalse(pending.isCompleted)
            row = row.copy(continueWatchingActivityAtMillis = 51)
            assertTrue(grant.canStart())
            row = row.copy(progress = .5f)
            assertEquals(123_456L, continueWatchingStart(pressed, detail, selected)?.offsetMs)
            row = row.copy(resumeSeconds = 250.125)
            complete.value = token
            assertEquals(token to "source", pending.await())
            val first = checkNotNull(continueWatchingStart(pressed, detail, selected))
            assertEquals(250_125L, first.offsetMs)
            val ready = Playable("file", "Saved", startPositionMs = first.offsetMs, mountIdentity = Any())
            val tick = detail.copy(libraryItem = detail.libraryItem!!.copy(timeOffsetMs = first.offsetMs))
            assertTrue(detail.sameContinueWatchingDetail(tick))
            row = row.copy(resumeSeconds = 17.25, progress = .03f)
            val latest = checkNotNull(continueWatchingStart(pressed, tick, selected, previousOffsetMs = first.offsetMs))
            val delivery = checkNotNull(latest.delivery(ready, server = false))
            assertEquals(17_250L, delivery.startPositionMs)
            assertSame(ready.mountIdentity, delivery.mountIdentity)
            assertNull(latest.delivery(ready, server = true))
            assertSame(delivery, latest.delivery(delivery, server = true))
            assertSame(grant, pressed.continueWatchingAdmission)
            assertEquals(123.456, pressed.resumeSeconds!!, 0.0)
        }
    }

    @Test fun aProgressRefreshCannotChangeTheViewerTargetOrResolveAConflictingClock() {
        var row: MetaItem? = series
        var viewer = true
        var selected = true
        val grant = localContinueWatchingAdmission(checkNotNull(PlaybackOwnerEpoch.capture()), series,
            row = { row }, viewer = { viewer }, tap = { selected })
        val pressed = series.copy(continueWatchingAdmission = grant)
        val detail = meta.copy(libraryItem = history(first.id, 123_456L))
        val moved = series.copy(resumeSeconds = 222.25)
        row = moved
        assertSame(moved, pressed.currentContinueWatchingPosition())
        assertNull(continueWatchingStart(pressed, detail.copy(libraryItem = history(first.id, 300_000)), first.id))
        assertNull(continueWatchingStart(pressed, detail, second.id))
        for (bad in listOf(null, moved.copy(id = "other"), moved.copy(watched = true),
            moved.copy(preferredEpisode = PreferredEpisode(1, 2, second.id)), moved.copy(preferredEpisode = null),
            moved.copy(continueWatchingUnavailableMessage = "removed"), moved.copy(progress = 1f),
            moved.copy(resumeSeconds = Double.NaN), moved.copy(resumeSeconds = -1.0))) {
            row = bad
            assertFalse(grant.canStart())
            assertNull(continueWatchingStart(pressed, detail, first.id))
        }
        row = moved
        viewer = false
        assertNull(continueWatchingStart(pressed, detail, first.id))
        viewer = true
        selected = false
        assertNull(continueWatchingStart(pressed, detail, first.id))
        for (bad in listOf(detail.copy(libraryItem = null), detail.copy(libraryItem = history(second.id, 222_250)),
            detail.copy(libraryItem = history(first.id, 222_250).copy(removed = true)),
            detail.copy(watchedVideoIds = setOf(first.id)), detail.withEpisodeChoices { listOf(second) }))
            assertFalse(detail.sameContinueWatchingDetail(bad))
    }

    @Test fun bothShellsResolveAfterMissingDownloadsAndDetailsNeverDispatchesPlay() {
        fun source(path: String) = File("src/main/kotlin/com/vortx/android/ui/$path.kt").readText()
        for (shell in listOf("tv/TvApp", "VortXApp")) {
            val text = source(shell)
            assertTrue(shell, text.contains("DownloadedContinueWatchingResult.Missing"))
            assertTrue(shell, text.contains("ContinueWatchingLaunch("))
            assertTrue(shell, text.contains("continueWatchingCard = resume?.takeIf"))
        }
        val download = source("../downloads/DownloadedPlayback")
        assertTrue(download.contains("if (copy == Copy.Absent) admission.capturePress(item) ?: return null else item"))
        assertTrue(source("ContinueWatchingLaunch").contains("local?.item ?: admission.capturePress(item)"))
        val model = source("viewmodel/DetailViewModel")
        val startup = model.substringAfter("private suspend fun loadMetaAndSources(").substringBefore("private suspend fun loadMetaWithRecovery(")
        assertTrue(startup.indexOf("confirmedContinueSeries(") in 0 until startup.indexOf("loadMetaWithRecovery("))
        assertTrue(model.substringAfter("suspend fun playContinueWatching(").contains("confirmedContinueSeries("))
        assertFalse(source("tv/TvCinemaCards").contains("onDetails = onClick"))
        assertFalse(source("components/Poster").contains("onDetails = if (menu == PosterCardMenu.CONTINUE_WATCHING) ({ onItem(item) })"))
    }

    private val first = Episode("title:1:1", "First", 1, 1)
    private val second = Episode("title:1:2", "Second", 1, 2)
    private val nextSeason = Episode("title:2:1", "Third", 2, 1)
    private val series = movie.copy(type = MediaType.SERIES, preferredEpisode = PreferredEpisode(1, 1, first.id))
    private val meta = MetaDetail("title", MediaType.SERIES, "Show", videos = listOf(second, first, nextSeason))
    private val upNext = series.copy(preferredEpisode = series.preferredEpisode!!.copy(upNext = true),
        progress = 0f, resumeSeconds = 0.0)
    private val finished = meta.copy(watchedVideoIds = setOf(first.id))
    private fun history(video: String?, offset: Long) = LibraryItemInfo("title", false, false, video, offset, 500_000, 0)

    @Test fun anAcceptedLocalPressKeepsThePositionAtSelectAcrossLaterUpdatesToTheSameVideo() {
        for (card in listOf(movie, series)) {
            val target = card.preferredEpisode?.videoIdentity
            val detail = if (target == null) MetaDetail(card.id, card.type, card.name) else meta
            fun publication(at: Long) = detail.copy(libraryItem = history(target ?: card.id, at))
            var viewer = true
            var row: MetaItem? = card
            val grant = localContinueWatchingAdmission(checkNotNull(PlaybackOwnerEpoch.capture()), card,
                row = { row }, viewer = { viewer })
            val rendered = card.copy(continueWatchingAdmission = grant)
            row = card.copy(resumeSeconds = 234.567)
            val pressed = checkNotNull(grant.capturePress(rendered))
            assertEquals(234_567L, continueWatchingStart(pressed, publication(123_456), target)?.offsetMs)
            row = card.copy(resumeSeconds = 300.0)
            assertEquals(300.0, rendered.currentContinueWatchingPosition()!!.resumeSeconds!!, 0.0)
            assertEquals(234.567, pressed.currentContinueWatchingPosition()!!.resumeSeconds!!, 0.0)
            assertEquals(234_567L, continueWatchingStart(pressed, publication(234_567), target)?.offsetMs)
            val ready = Playable("file", "Saved", startPositionMs = 234_567L, mountIdentity = Any())
            val start = continueWatchingStart(pressed, publication(300_000), target)
            assertEquals(234_567L, start?.offsetMs)
            assertSame(ready, start?.delivery(ready, server = false))
            assertNull(start?.delivery(ready.copy(startPositionMs = 300_000L), server = true))
            assertNull(continueWatchingStart(pressed, publication(300_000).copy(id = "other"), target))
            assertNull(continueWatchingStart(pressed, publication(300_000).copy(
                libraryItem = history(target ?: card.id, 300_000).copy(durationMs = 200_000)), target))
            if (target != null) assertNull(continueWatchingStart(pressed, publication(300_000), second.id))
            row = null
            assertNull(grant.capturePress(rendered))
            assertEquals(234_567L, continueWatchingStart(pressed, publication(300_000), target)?.offsetMs)
            viewer = false
            assertNull(continueWatchingStart(pressed, publication(300_000), target))
        }
    }

    @Test fun anAcceptedLocalPressKeepsTheEpisodeAndOffsetThroughRemoteCompletionOrAnotherEpisode() {
        val episodes = meta.copy(libraryItem = history(first.id, 123_456))
        val ended = episodes.copy(watchedVideoIds = setOf(first.id), libraryItem = history(first.id, 0))
        val moved = ended.copy(libraryItem = history(second.id, 6_000).copy(durationMs = 30_000))
        val next = ended.copy(libraryItem = history(first.id, 0))
        val film = MetaDetail(movie.id, movie.type, movie.name, libraryItem = history(movie.id, 123_456))
        val closed = film.copy(libraryItem = history(movie.id, 0).copy(timesWatched = 1, flaggedWatched = 1))
        fun checkPress(card: MetaItem, detail: MetaDetail, live: MetaDetail, remote: MetaItem?, target: String?, ms: Long) {
            var viewer = true
            var row: MetaItem? = card
            val grant = localContinueWatchingAdmission(checkNotNull(PlaybackOwnerEpoch.capture()), card,
                row = { row }, viewer = { viewer })
            val rendered = card.copy(continueWatchingAdmission = grant)
            val pressed = checkNotNull(grant.capturePress(rendered))
            assertEquals(ms, continueWatchingStart(pressed, detail, target)?.offsetMs)
            row = remote
            assertNull(grant.capturePress(rendered))
            assertTrue(detail.sameContinueWatchingDetail(live, pressed = true))
            assertEquals(ms, continueWatchingStart(pressed, live, target)?.offsetMs)
            assertNull(continueWatchingStart(pressed, live, nextSeason.id))
            assertNull(continueWatchingStart(pressed, live.copy(id = "other"), target))
            assertFalse(detail.sameContinueWatchingDetail(live.copy(libraryItem = live.libraryItem!!.copy(removed = true)), true))
            assertFalse(detail.sameContinueWatchingDetail(live.withEpisodeChoices { listOf(first) }, true))
            viewer = false
            assertNull(continueWatchingStart(pressed, live, target))
        }
        val other = series.copy(preferredEpisode = PreferredEpisode(1, 2, second.id), resumeSeconds = 6.0)
        checkPress(series, episodes, ended, upNext, first.id, 123_456L)
        checkPress(series, episodes, moved, other, first.id, 123_456L)
        checkPress(upNext, next, moved, other, second.id, 0L)
        checkPress(upNext, next, episodes, series, second.id, 0L)
        checkPress(movie, film, closed, null, null, 123_456L)
    }

    @Test fun aConfirmedSuccessorCannotMoveOnARebuiltInventoryOrReuseAStaleCard() {
        val id = "tt1234567"
        val origin = first.copy(id = "$id:1:1")
        val next = second.copy(id = "$id:1:2")
        val later = nextSeason.copy(id = "$id:2:1")
        val card = upNext.copy(id = id, preferredEpisode = PreferredEpisode(1, 1, origin.id, upNext = true))
        val lib = history(origin.id, 0).copy(id = id)
        val detail = finished.copy(id = id, videos = listOf(origin, next, later),
            watchedVideoIds = setOf(origin.id), libraryItem = lib)
        var row: MetaItem? = card
        var tap = false
        val grant = localContinueWatchingAdmission(checkNotNull(PlaybackOwnerEpoch.capture()), card,
            row = { row }, viewer = { true }, tap = { tap })
        val rendered = card.copy(continueWatchingAdmission = grant)
        assertNull(grant.capturePress(rendered))
        tap = true
        val pressed = checkNotNull(grant.capturePress(rendered))
        assertEquals(next.id, cachedContinueEpisode(pressed, detail)?.id)
        row = null
        val moved = detail.copy(libraryItem = lib.copy(videoId = next.id, timeOffsetMs = 52_000),
            watchedVideoIds = setOf(origin.id, next.id))
        assertEquals(next.id, cachedContinueEpisode(pressed, moved)?.id)
        assertNull(cachedContinueEpisode(pressed, moved.copy(videos = listOf(origin, later))))
        assertNull(cachedContinueEpisode(pressed, moved.copy(videos = listOf(origin, next, next))))
        assertNull(pressed.continueWatchingAdmission!!.capturePress(pressed))
        assertNull(grant.capturePress(rendered))
    }

    @Test fun cachedInventoryCanStartOnlyTheExactCurrentEpisodeOrConfirmedSuccessor() {
        val id = "tt1234567"
        val origin = first.copy(id = "$id:1:1")
        val next = second.copy(id = "$id:1:2")
        val card = upNext.copy(id = id, preferredEpisode = PreferredEpisode(1, 1, origin.id, upNext = true))
        val lib = history(origin.id, 0).copy(id = id)
        val detail = finished.copy(id = id, videos = listOf(next, origin),
            watchedVideoIds = setOf(origin.id), libraryItem = lib)
        assertEquals(next.id, cachedContinueEpisode(card, detail)?.id)
        val resume = series.copy(id = id, preferredEpisode = PreferredEpisode(1, 1, origin.id))
        val current = detail.copy(watchedVideoIds = emptySet(), libraryItem = lib.copy(timeOffsetMs = 123456))
        assertEquals(origin.id, cachedContinueEpisode(resume, current)?.id)
        val moved = resume.copy(resumeSeconds = 17.25)
        assertEquals(origin.id, cachedContinueEpisode(resume, current, moved)?.id)
        assertNull(cachedContinueEpisode(resume, current, moved.copy(preferredEpisode = null)))
        assertNull(cachedContinueEpisode(resume, current.copy(libraryItem = lib.copy(timeOffsetMs = 99_000)), moved))
        assertNull(cachedContinueEpisode(resume, current.copy(libraryItem = lib)))
        assertNull(cachedContinueEpisode(card, detail.copy(libraryItem = null)))
        assertNull(cachedContinueEpisode(card, detail.copy(libraryItem = lib.copy(videoId = next.id))))
        assertNull(cachedContinueEpisode(card, detail.copy(id = "tt7654321")))
        assertNull(cachedContinueEpisode(card, detail.copy(watchedVideoIds = emptySet())))
        assertNull(cachedContinueEpisode(card, detail.copy(videos = listOf(origin))))
        fun reject(row: Episode) = assertNull(cachedContinueEpisode(card, detail.copy(videos = listOf(origin, row))))
        reject(next.copy(id = "tt7654321:1:2"))
        reject(next.copy(id = "ambiguous"))
        reject(next.copy(id = "$id:1:3", episode = 3))
        reject(next.copy(hasExplicitSeason = false))
        reject(next.copy(released = "2999-01-01"))
        assertNull(cachedContinueEpisode(card, detail.copy(videos = listOf(origin, next, next.copy(id = "other")))))
        assertNull(cachedContinueEpisode(card, detail.withEpisodeChoices { listOf(next) }))
        assertNull(cachedContinueEpisode(card, detail.copy(liveEvidence = true)))
    }

    @Test fun crossDeviceCardSuppliesMillisecondsWithoutAnyRememberedSource() {
        val detail = MetaDetail("title", MediaType.MOVIE, "Movie")
        assertEquals(123456L, continueWatchingStart(movie, detail, null)?.offsetMs)
        assertEquals(123456L, continueWatchingStart(series, meta, first.id)?.offsetMs)
        assertEquals(0L, continueWatchingStart(series.copy(resumeSeconds = 0.0, progress = null), meta, first.id)?.offsetMs)
        assertNull(continueWatchingStart(movie.copy(resumeSeconds = null), detail, null))
        assertNull(continueWatchingStart(movie.copy(resumeSeconds = Double.NaN), detail, null))
        assertNull(continueWatchingStart(movie.copy(watched = true), detail, null))
        assertNull(continueWatchingStart(movie, detail.copy(id = "other"), null))
        assertNull(continueWatchingStart(movie, detail.copy(type = MediaType.SERIES), null))
        assertNull(continueWatchingStart(movie, detail.copy(libraryItem = history("another-cut", 30)), null))
        assertNull(continueWatchingStart(movie, detail.copy(libraryItem = history("title", 490_000)), null))
        assertNull(continueWatchingStart(series.copy(progress = 1f), meta, first.id))
        assertEquals(490000L, continueWatchingStart(movie.copy(progress = .98f, resumeSeconds = 490.0),
            detail.copy(libraryItem = history("title", 490000)), null)?.offsetMs)
        assertNull(continueWatchingStart(movie.copy(resumeSeconds = 500.0),
            detail.copy(libraryItem = history("title", 500000)), null))
        assertNull(continueWatchingStart(movie, detail.copy(libraryItem = history("title", 123456).copy(flaggedWatched = 1)), null))
    }

    @Test fun seriesRequiresOneVerifiedCurrentEpisodeAndAnUnambiguousPosition() {
        val sparse = series.copy(preferredEpisode = null)
        assertNull(continueWatchingStart(sparse, meta, first.id))
        assertNull(continueWatchingStart(sparse, meta.copy(libraryItem = history(first.id, 123456)), first.id))
        assertNull(continueWatchingStart(series, meta, second.id))
        assertNull(continueWatchingStart(series, meta.copy(libraryItem = history(second.id, 123456)), first.id))
        assertNull(continueWatchingStart(series, meta.copy(libraryItem = history(first.id, 200000)), first.id))
        assertNull(continueWatchingStart(series, finished, first.id))
        assertNull(continueWatchingStart(series, meta.copy(videos = meta.videos + first.copy(id = "ambiguous")), first.id))
        assertNull(continueWatchingStart(series, meta.withEpisodeChoices { listOf(first) }, first.id))
        assertNull(continueWatchingStart(series, meta.copy(videos = listOf(first.copy(released = "2999-01-01"))), first.id))
        val wrong = first.copy(id = "another:1:1")
        assertNull(continueWatchingStart(series.copy(preferredEpisode = PreferredEpisode(1, 1, wrong.id)),
            meta.copy(videos = listOf(wrong)), wrong.id))
    }

    @Test fun upNextRequiresInventoryAndNeverReplaysOrSeeksIntoAFinishedEpisode() {
        assertEquals(0L, continueWatchingStart(upNext, finished, second.id)?.offsetMs)
        val watchedTwo = finished.copy(watchedVideoIds = setOf(first.id, second.id))
        assertEquals(nextSeason, continueWatchingStart(upNext, watchedTwo, nextSeason.id)?.episode)
        assertNull(continueWatchingStart(upNext, meta, first.id))
        assertNull(continueWatchingStart(upNext, finished, first.id))
        assertNull(continueWatchingStart(upNext, watchedTwo, second.id))
        assertNull(continueWatchingStart(upNext, finished.copy(videos = listOf(first)), first.id))
        assertNull(continueWatchingStart(upNext, finished.copy(videos = listOf(first, second.copy(episode = 3))), second.id))
        assertNull(continueWatchingStart(upNext, finished.copy(videos = listOf(first, second.copy(released = "invalid"))), second.id))
        assertNull(continueWatchingStart(upNext, finished.copy(videos = listOf(first, second, second.copy(id = "duplicate"))), second.id))
        assertNull(continueWatchingStart(upNext.copy(resumeSeconds = 10.0), finished, second.id))
    }

    @Test fun selectOnlyFreshMatchesAndFallbacksAtOrAboveTheWatchedResolution() {
        val remembered = StreamSource("old", "First", "Film 1080p", url = "https://example.invalid/movie",
            nativePlaybackToken = "fresh")
        val ranked = remembered.copy(id = "next", addon = "Second", nativePlaybackToken = "ranked")
        val lower = remembered.copy(id = "sd", title = "Film 480p", nativePlaybackToken = "low")
        val blocked = remembered.copy(id = "archive", archive = StreamSource.Archive(1, 0, emptyList()))
        val trailer = remembered.copy(id = "clip", url = null, ytId = "clip")
        val server = remembered.copy(id = "library", isMediaServer = true, nativePlaybackToken = "server")
        val candidates = listOf(lower, blocked, trailer, server, ranked)
        assertEquals(listOf(remembered, ranked), continueWatchingSources(remembered, ranked, candidates, 1080))
        assertEquals(listOf(ranked), continueWatchingSources(null, ranked, candidates, 1080))
        assertEquals(listOf(server), continueWatchingSources(null, server, candidates, 1080))
        assertTrue(continueWatchingSources(null, lower, listOf(lower), 1080).isEmpty())
        assertTrue(continueWatchingSources(null, null, candidates, null).isEmpty())
        assertTrue(continueWatchingSources(null, blocked, listOf(blocked, trailer), null).isEmpty())
    }

    @Test fun mountedProgressDoesNotRenewOrInvalidateTheOriginalPress() {
        var owner = true
        var position = true
        val admission = ContinueWatchingAdmission(acceptsPosition = { position }) { owner }
        assertTrue(admission.canStart())
        position = false
        assertFalse(admission.canStart())
        assertTrue(admission.isCurrent())
        owner = false
        assertFalse(admission.isCurrent())
    }

    @Test fun rememberedResumeNeverSubstitutesARankedSiblingWhenTheLinkIsStaleOrFiltered() {
        val sibling = StreamSource("best", "Other", "Show 1080p", url = "https://example.invalid/other")
        val row = StreamSource("new", "Saved", "Show 1080p", url = "https://example.invalid/file?expires=4102444800")
        fun picks(remembered: StreamSource?) = continueWatchingSources(remembered, sibling, listOf(sibling),
            1080, first, requireRemembered = true)
        assertTrue(row.currentContinueLink())
        assertEquals(listOf(row), picks(row))
        // An exact admitted release does not need an unrelated Smart Source suggestion.
        assertEquals(listOf(row), continueWatchingSources(row, null, listOf(sibling),
            1080, first, requireRemembered = true))
        assertTrue(continueWatchingSources(null, null, listOf(sibling),
            1080, first, requireRemembered = true).isEmpty())
        val expired = row.copy(url = "https://example.invalid/file?exp=1")
        assertFalse(expired.currentContinueLink())
        assertTrue(picks(expired).isEmpty())
        assertTrue(picks(null).isEmpty())
        assertTrue(picks(row.copy(filename = "Show.S01E02.mkv")).isEmpty())
        assertTrue(picks(row.copy(title = "Show 480p")).isEmpty())
    }

    @Test fun anExpiredOrMislabeledMovieYieldsToAnAdmittedSibling() {
        val safe = StreamSource("safe", "First", "Film 1080p", url = "https://example.invalid/movie")
        val wrong = safe.copy(id = "wrong", filename = "Episode.S01E02.mkv")
        val expired = safe.copy(id = "old", url = "https://example.invalid/video?Expires=1")
        val raw = safe.copy(id = "swarm", isTorrent = true, url = null, infoHash = "a".repeat(40))
        assertEquals(listOf(safe), continueWatchingSources(expired, wrong, listOf(expired, wrong, raw, safe), 1080))
    }

    @Test fun anEpisodeCanNeverUseAConflictingFileOrResolvedContext() {
        val safe = StreamSource("safe", "First", "Episode 1080p", filename = "Show.S01E01.mkv",
            url = "https://example.invalid/show/S01E01.mkv")
        val wrong = safe.copy(id = "wrong", filename = "Show.S01E02.mkv")
        val badLabel = safe.copy(id = "label", title = "Show S01E01-E02")
        val badLink = safe.copy(id = "link", url = "https://example.invalid/show/S01E02.mkv")
        val lower = safe.copy(id = "sd", url = "https://example.invalid/show/S01E01.480p.mkv")
        assertEquals(listOf(safe), continueWatchingSources(wrong, badLabel,
            listOf(wrong, badLabel, lower, badLink, safe), 1080, first))
        val folder = safe.copy(id = "folder", url = "https://example.invalid/Season%202/Episode%201.mp4")
        val clip = safe.copy(id = "clip", url = "https://example.invalid/TRAILER.mp4")
        val sample = safe.copy(id = "sample", filename = "Show.S01E01.Sample.mkv")
        val smaller = safe.copy(id = "small", filename = "Show.S01E01.480p.mkv")
        for (mismatch in listOf(folder, clip, sample, smaller)) {
            assertEquals(mismatch.id, listOf(safe), continueWatchingSources(null, mismatch, listOf(mismatch, safe), 1080, first))
        }
        val uhd = safe.copy(title = "Show 4K", url = "https://example.invalid/S01E01.2160p.mkv")
        assertEquals(listOf(uhd), continueWatchingSources(null, uhd, listOf(safe), 4000, first))
        val target = requireNotNull(continueWatchingStart(series, meta, first.id))
        val context = PlaybackContext(PlaybackContext.Owner("viewer", true), "title", first.id, "series", 1, 1,
            "Show", null, PlaybackContext.Provenance(null, null, false, null, null))
        val result = Playable(safe.url!!, safe.title, playbackContext = context)
        fun permits(playable: Playable) = target.acceptsPlayback(playable, "title", "viewer", 1080)
        assertTrue(permits(result))
        assertFalse(permits(result.copy(isTorrent = true)))
        assertFalse(permits(result.copy(isTrailer = true)))
        assertFalse(permits(result.copy(url = "https://example.invalid/S01E01.mkv?exp=1")))
        assertFalse(permits(result.copy(url = badLink.url!!)))
        assertFalse(permits(result.copy(url = folder.url!!)))
        assertFalse(permits(result.copy(url = clip.url!!)))
        assertFalse(permits(result.copy(playbackContext = context.copy(videoId = second.id))))
        assertFalse(permits(result.copy(playbackContext = context.copy(episode = 2))))
        assertFalse(permits(result.copy(playbackContext = context.copy(contentId = "other"))))
        assertFalse(permits(result.copy(playbackContext = context.copy(owner = context.owner.copy(profileId = "other")))))
        assertFalse(permits(result.copy(watchPartyVideoId = second.id)))
    }

    @Test fun aChangedSelectionOrViewerDuringLookupCannotInheritThePress() = runBlocking {
        val fence = SourceRequestFence("viewer")
        val token = fence.begin("viewer", first.id)
        val active = MutableStateFlow(EpisodeSourceSettlement(token))
        val finished = MutableStateFlow<SourceRequestFence.Token?>(null)
        var viewer = "viewer"
        val pending = async(start = CoroutineStart.UNDISPATCHED) {
            awaitRememberedPublication(null, active, finished, { fence.accepts(it, viewer) }) { "fresh" }
        }
        assertFalse(pending.isCompleted)
        finished.value = token
        assertEquals(token to "fresh", pending.await())
        assertNull(awaitRememberedPublication(token, active, finished, { fence.accepts(it, viewer) }) {
            viewer = "other"
            "stale"
        })
        viewer = "viewer"
        assertNull(awaitRememberedPublication(token, active, finished, { fence.accepts(it, viewer) }) {
            fence.begin(viewer, first.id)
            "stale"
        })
    }

    @Test fun onlyExplicitFileQueryFieldsCanVetoASelectionAndEveryValueCounts() {
        val target = requireNotNull(continueWatchingStart(series, meta, first.id))
        val base = "https://example.invalid/stream"
        val safe = StreamSource("sibling", "First", "Show S01E01 1080p", url = base)
        val conflicts = listOf("filename=Show.S01E02.mkv", "FILE=Show.S01E02.mkv", "path=Season%202%2FEpisode%201.mkv",
            "name=Show.S01E02.mkv", "filename=Show.S01E01.mkv&filename=Show.S01E02.mkv",
            "file=Show.S01E02.mkv&file=Show.S01E01.mkv", "file%6Eame=Show.S01E02.mkv",
            "name=Show.S01E01.480p.mkv", "file=Show.S01E01.Sample.mkv", "path=Show.S01E01.zip",
            "filename=Show.S01E01.rar.001", "name=Trailer.mp4")
        for (fields in conflicts) {
            val url = "$base?$fields"
            val conflict = safe.copy(id = "mismatch", url = url)
            assertEquals(listOf(safe), continueWatchingSources(null, conflict, listOf(conflict, safe), 1080, first))
            assertFalse(target.acceptsPlayback(Playable(url, safe.title), "title", "viewer", 1080))
        }
        val allowed = "$base?token=Show.S01E02.Sample.rar&filename=Show.S01E01.mkv&name=Show.S01E01.mkv"
        val matching = safe.copy(url = allowed)
        assertEquals(listOf(matching), continueWatchingSources(null, matching, listOf(matching), 1080, first))
        assertTrue(target.acceptsPlayback(Playable(allowed, safe.title), "title", "viewer", 1080))
    }

    @Test fun onlyTheMatchedPreviouslyDebridedRowCanTryAnUnmarkedHash() {
        val saved = StreamSource("matched", "First", "Episode 1080p", isTorrent = true, infoHash = "a".repeat(40))
        val sibling = saved.copy(id = "sibling", addon = "Other")
        val direct = StreamSource("fallback", "First", "Episode 1080p", url = "https://example.invalid/show.mp4")
        val ranked = listOf(saved, sibling, direct)
        assertEquals(listOf(direct), continueWatchingSources(saved, saved, ranked, 1080, first))
        assertEquals(listOf(saved, direct), continueWatchingSources(saved, saved, ranked, 1080, first,
            rememberedDebridHash = saved.infoHash))
        assertEquals(listOf(direct), continueWatchingSources(saved, saved, ranked, 1080, first,
            rememberedDebridHash = "b".repeat(40)))
        assertEquals(listOf(direct), continueWatchingSources(null, sibling, ranked, 1080, first,
            rememberedDebridHash = saved.infoHash))
    }

    @Test fun serviceOrFileCannotSilentlyResetTheSavedPosition() {
        assertTrue(continueWatchingPositionMatches(555L, 555L))
        assertFalse(continueWatchingPositionMatches(555L, 0L))
        assertFalse(continueWatchingPositionMatches(555L, 123L))
        assertFalse(continueWatchingPositionMatches(0L, 123L))
    }
    @Test fun episodeSelectorsAgreeBeforeChoosingAReleaseAndAfterResolution() {
        val target = ContinueWatchingStart(second, 2000L)
        val film = ContinueWatchingStart(null, 2000L)
        fun row(query: String) = StreamSource("stream", "First", "Show S01E02 1080p",
            url = "https://cdn.invalid/show.S01E02.mkv?$query")
        fun admitted(query: String, expected: Boolean) {
            val source = row(query)
            assertEquals(query, expected, continueWatchingSources(source, null, emptyList(), 1080, second,
                requireRemembered = true).isNotEmpty())
            assertEquals(query, expected, target.acceptsPlayback(Playable(requireNotNull(source.url), "Show"),
                "title", "viewer", 1080))
        }
        for (query in listOf("s=1&e=2", "season=01&E=02", "episode=2&s=1&token=opaque",
            "%73=1&%65=2", "season=1&episode=2&e=4102444800", "s=1&e=2&expires=4102444800")) {
            admitted(query, true)
            val movie = row(query).copy(title = "Movie", url = "https://cdn.invalid/movie.mp4?$query")
            assertTrue(query, continueWatchingSources(movie, null, emptyList(), 1080, requireRemembered = true).isEmpty())
            assertFalse(query, film.acceptsPlayback(Playable(requireNotNull(movie.url), "Movie"), "title", "viewer", 1080))
        }
        for (query in listOf("s=1&e=3", "season=1&episode=3", "season=1", "episode=2", "e=2", "s=1&e=0",
            "s=1&season=1&e=2", "s=1&e=2&episode=2", "s=1&E=2&e=3", "s=1&e=2&e=4102444800",
            "s=1&e=4102444800", "s=1&episode=two", "s=-1&e=2", "s=1.0&e=2", "S=1&%65pisode=+2",
            "s=1&e=2%26e%3D3", "season=1&episode=2&exp=1", "s=1&e=2&X-Goog-Expires=600",
            "s=1&e=2&filename=Show.S01E03.mkv", "season=1&episode=2&e=1700000000")) admitted(query, false)
        assertFalse(target.acceptsPlayback(Playable("https://cdn.invalid/Show.S01E02.mkv", "Show",
            transportUrl = "https://cdn.invalid/redirect?season=1&episode=3"), "title", "viewer", 1080))
        admitted("e=4102444800", true)
        admitted("e=1700000000", false)
        assertTrue(film.acceptsPlayback(Playable("https://cdn.invalid/movie.mp4?e=4102444800", "Movie"), "title", "viewer", 1080))
    }


    @Test fun anUnfamiliarLineCannotTradeCacheServiceSizeOrInstallationForAPlainLine() {
        val target = Episode("title:3:6", "Episode 6", 3, 6)
        val detail = MetaDetail("title", MediaType.SERIES, "Fargo", videos = listOf(target))
        val labels = upNextLabels(detail, target, null, emptyList(), "owner")
        val file = "Fargo.S03E06.1080p.WEB-DL.DDP5.1.H.264-FLUX.mkv"
        val odd = StreamSource("curated", "Addon", "[RD+] 1080p", filename = file,
            url = "https://media.invalid/show/a", nativePlaybackToken = "curated", sourceInstallation = SourceInstallation(),
            description = "Kitchen Show S03\n$file", videoSize = 1_400_000_000)
        val plain = odd.copy(id = "ordinary", url = "https://media.invalid/show/b", nativePlaybackToken = "ordinary",
            description = null)
        fun order(a: StreamSource, b: StreamSource) = continueWatchingSources(null, a, listOf(a, b), 1080, target,
            episodeCheck = labels)
        for (other in listOf(plain.copy(title = "[RD download] 1080p"), plain.copy(title = "[TB+] 1080p"),
            plain.copy(title = "1080p"), plain.copy(videoSize = 90_000_000), plain.copy(videoSize = null),
            plain.copy(sourceInstallation = SourceInstallation()), plain.copy(addon = "Different"))) {
            assertEquals(listOf(odd, other), order(odd, other))
            assertEquals(listOf(other, odd), order(other, odd))
        }
        assertEquals(listOf(plain, odd), order(odd, plain))
        val rounded = plain.copy(videoSize = 1_399_800_000)
        assertEquals(listOf(rounded, odd), order(odd, rounded))
        val titleOnly = odd.copy(description = "Fargo\n$file")
        assertEquals(listOf(titleOnly, plain), order(titleOnly, plain))
        for (label in listOf("★ Best Match", "Kitchen Show [2019]", "Koch Show Staffel 3", "Noah Hawley Collection")) {
            val curated = odd.copy(description = "$label\n$file")
            assertEquals(label, listOf(plain, curated), order(curated, plain))
        }
    }
}
