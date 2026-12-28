package com.vortx.android.ui.library

import com.vortx.android.catalog.CollectionClient
import com.vortx.android.catalog.FilmWatchOrders
import com.vortx.android.downloads.DownloadStore
import com.vortx.android.downloads.DownloadViewer
import com.vortx.android.profile.LayoutMemoryPreferences
import com.vortx.android.downloads.ServerDownloads
import com.vortx.android.engine.NativeFinishTime
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.Episode
import com.vortx.android.model.FinishTime
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MetaItem
import com.vortx.android.model.ServerOriginalReference
import com.vortx.android.model.StreamSource
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class TripQueueTest {
    private val account: String = ServerDownloads.owner("acct", "viewer")
    private val other: String = ServerDownloads.owner("acct", "another")
    private val owner: TripOwner = TripOwner(account, "transfer", 7)
    private fun episode(number: Int, season: Int = 1) =
        Episode("tt12345:$season:$number", "Hidden title", season, number, released = "2020-01-01")
    private fun copy(number: Int, bytes: Long = 500_000_000L, pending: Boolean = false) = DownloadRecord(
        id = "file$number", contentId = "tt12345", videoId = episode(number).id, type = "series",
        season = 1, episode = number, name = "Series", localFilename = "file$number.mp4",
        remoteURL = if (pending) "synthetic:pending" else "vortx-local:completed",
        state = if (pending) DownloadState.DOWNLOADING else DownloadState.COMPLETED,
        bytesTotal = bytes, bytesDone = if (pending) 100L else bytes, addedAt = 100L,
        transferGeneration = if (pending) "work" else null, tripViewer = account,
    )
    private fun inventory(
        rows: List<DownloadRecord>,
        ready: Map<DownloadRecord, FinishTime?> = rows.filter { it.state == DownloadState.COMPLETED }.associateWith { null },
        free: Long = 50_000_000_000L,
    ) = TripInventory.build(rows, ready, owner, free)

    @Test fun nativeClockRetainsFullRuntimeAndExactLocalResume() {
        val record = copy(1)
        val row = JSONObject().put("type", "series").put("metaId", record.contentId).put("videoId", record.videoId)
            .put("durationMs", 1_800_001L).put("offsetMs", 600_000L).put("updatedAt", 100L)
        val time = NativeFinishTime(JSONObject().put("continueWatching", JSONArray().put(row)), JSONObject())
            .downloads(listOf(record)) { null }.getValue(record)
        assertEquals(1_800_001L, time.runtimeMs)
        assertEquals(1_200_001L, time.remainingMs)
    }

    @Test fun readyRuntimeDiffersFromRemainingAndRoundsOnlyAfterSumming() {
        val rows = (1..4).map { copy(it) }
        val stock = inventory(rows, mapOf(rows[0] to FinishTime(30_001, runtimeMs = 1_000_000),
            rows[1] to FinishTime(29_999), rows[2] to null))
        val total = stock.readyTime
        assertEquals(1L, total.remainingMinutes)
        assertEquals(18L, total.runtimeMinutes)
        assertEquals(1, total.untimed)
        assertEquals(3, stock.entries.size)
    }

    @Test fun timeFitUsesMillisecondsAndSizeUsesDecimalBytesIndependently() {
        val rows = listOf(copy(1, 999_999_999), copy(2, 2), copy(3, 1))
        val stock = inventory(rows, mapOf(rows[0] to FinishTime(1_799_999), rows[1] to FinishTime(2), rows[2] to null))
        val time = stock.plan(TripBudget.Minutes(30))
        assertEquals(listOf("file1"), time.selected.map { it.id })
        assertEquals(1, time.unknown)
        val size = stock.plan(TripBudget.Gigabytes(1))
        assertEquals(listOf("file1", "file3"), size.selected.map { it.id })
        assertEquals(1_000_000_000L, size.bytes)
        assertEquals(1, size.time.untimed)
    }

    @Test fun reviewedPendingCannotBecomeReadyOrDoubleCountADifferentEdition() {
        val active = copy(1, pending = true)
        val ready = copy(2)
        val duplicate = active.copy(id = "other", episode = 2, videoId = ready.videoId)
        val stock = inventory(listOf(active, duplicate, ready))
        assertEquals(listOf(ready.id, active.id), stock.entries.map { it.id })
        val budget = TripBudget.Gigabytes(1)
        assertEquals(1, stock.plan(budget).selected.size)
        val receipt = stock.entries.last().review
        val plan = stock.plan(budget, reviewed = setOf(receipt))
        assertEquals(2, plan.selected.size)
        assertEquals(1, plan.pending)
        assertEquals(1, stock.readyTime.untimed)
        val revised = inventory(listOf(active.copy(transferGeneration = "later"), ready))
        assertEquals(0, revised.plan(budget, reviewed = setOf(receipt)).pending)
        assertTrue(stock.plan(budget, omitted = setOf(ready.id)).selected.isEmpty())
    }

    @Test fun missingClocksCannotCreateAFreeFitAndInvalidCopiesNeverContribute() {
        val ready = copy(1)
        val invalid = listOf(copy(2).copy(state = DownloadState.PAUSED), copy(3).copy(state = DownloadState.FAILED),
            copy(4).copy(episode = 1), copy(5).copy(type = "tv"), copy(6).copy(id = ""))
        val stock = inventory(listOf(ready) + invalid, (listOf(ready) + invalid).associateWith { FinishTime(-1L) })
        assertEquals(listOf(ready.id), stock.entries.map { it.id })
        assertTrue(stock.plan(TripBudget.Minutes(60)).selected.isEmpty())
        assertEquals(1, stock.readyTime.untimed)
        assertTrue(inventory(listOf(ready), emptyMap()).entries.isEmpty())
    }

    @Test fun boundedSpaceIncludesOtherActiveJobsPartialBytesAndReserve() {
        val row = copy(1, 800, pending = true)
        val sibling = copy(2, 600, pending = true).copy(tripViewer = other)
        val base = 200L * 1024 * 1024
        assertEquals(0L, inventory(listOf(row, sibling), free = base + 1200).available)
        assertNull(inventory(listOf(row, sibling), free = base + 1199).available)
        assertNull(inventory(listOf(row.copy(bytesTotal = 0)), free = Long.MAX_VALUE).available)
        assertNull(inventory(listOf(row.copy(bytesTotal = Long.MAX_VALUE)), free = Long.MAX_VALUE).available)
        val stock = inventory(listOf(row), free = base)
        assertTrue(stock.plan(TripBudget.Gigabytes(2), setOf(stock.entries.single().review)).selected.isEmpty())
    }

    @Test fun adultViewerAndExactTransferOwnerAreIndependentChecks() {
        val active = copy(1, pending = true).copy(debridOwnerIdentity = "transfer", debridOwnerGeneration = 7L)
        assertTrue(owner.permits(active))
        for (bad in listOf(active.copy(tripViewer = null), active.copy(tripViewer = other),
            active.copy(debridOwnerIdentity = null), active.copy(debridOwnerGeneration = 8),
            active.copy(debridOwnerIdentity = "other"), active.copy(debridOwnerGeneration = null))) {
            assertFalse(owner.permits(bad))
        }
        val original = active.copy(tripViewer = null, debridOwnerIdentity = null, debridOwnerGeneration = null,
            remoteURL = ServerDownloads.MARKER, serverOriginal = ServerOriginalReference(account, "edition"))
        assertTrue(owner.permits(original))
        assertFalse(owner.permits(original.copy(serverOriginal = ServerOriginalReference(other, "edition"))))
        assertTrue(owner.permits(copy(2).copy(tripViewer = null)))
        assertFalse(owner.permits(copy(3).copy(tripViewer = other)))
    }

    @Test fun persistedOwnershipIsADigestAndMalformedStampsFailClosed() {
        val row = copy(1, pending = true)
        val json = DownloadStore.recordToJson(row)
        assertEquals(account, DownloadStore.recordFromJson(json)?.tripViewer)
        assertFalse(json.toString().contains("acct"))
        assertFalse(json.toString().contains("viewer"))
        val invalid = DownloadStore.recordFromJson(json.put("tripViewer", "not-a-digest"))!!
        assertFalse(owner.permits(invalid))
        assertFalse(owner.permits(invalid.copy(state = DownloadState.COMPLETED)))
    }

    @Test fun nextCountsExistingUnwatchedAcrossSeasonsAndRefreshesAfterAcknowledgement() {
        val episodes = listOf(episode(1, 2), episode(2), episode(1))
        val detail = MetaDetail("tt12345", MediaType.SERIES, "Show", videos = episodes)
        val ready = copy(1)
        val active = copy(2, pending = true)
        val rows = listOf(ready, active)
        fun list(shown: MetaDetail) = tripEpisodes(shown, emptySet(), rows, inventory(rows),
            TripRule(keep = 2, gigabytes = 1), 1_800_000_000_000)
        val first = list(detail)
        assertEquals(listOf(TripState.READY, TripState.PENDING), first.map { it.state })
        assertEquals(0L, first.last().remainingBytes)
        val advanced = list(detail.copy(watchedVideoIds = setOf(episode(1).id)))
        assertEquals(listOf(episode(2), episode(1, 2)), advanced.map { it.episode })
        assertEquals(TripState.REVIEW, advanced.last().state)
        assertEquals(500_000_000L, advanced.last().remainingBytes)
    }

    @Test fun excludesAmbiguousHiddenFutureAndUnknownDatesFromKeepNext() {
        val duplicate = episode(3).copy(id = "opaque")
        val episodes = listOf(episode(0), episode(1), episode(2), episode(3), duplicate,
            episode(4).copy(released = "2099-01-01"), episode(5).copy(released = null),
            episode(6).copy(released = "broken"), episode(7).copy(hasExplicitEpisode = false), episode(8, 0))
        val detail = MetaDetail("tt12345", MediaType.SERIES, "Show", videos = episodes)
        val result = tripEpisodes(detail, setOf(episode(2).id), emptyList(), inventory(emptyList()),
            TripRule(keep = 5), 1_800_000_000_000)
        assertEquals(listOf(episode(1)), result.map { it.episode })
        assertTrue(tripEpisodes(detail.withEpisodeChoices { episodes }, emptySet(), emptyList(),
            inventory(emptyList()), TripRule(), 1_800_000_000_000).isEmpty())
    }

    @Test fun blockedTransfersNeverTurnIntoNewRequests() {
        val detail = MetaDetail("tt12345", MediaType.SERIES, "Show", videos = listOf(episode(1)))
        for (row in listOf(copy(1).copy(tripViewer = other), copy(1).copy(state = DownloadState.PAUSED),
            copy(1).copy(state = DownloadState.FAILED), copy(1), copy(1, pending = true).copy(tripViewer = other))) {
            val rows = listOf(row)
            val result = tripEpisodes(detail, emptySet(), rows, inventory(rows, emptyMap()), TripRule(), 1_800_000_000_000)
            assertEquals(TripState.CHECK_DOWNLOADS, result.single().state)
        }
    }

    @Test fun movieQueueUsesExactAliasesAndAcknowledgedWatchedIdsNeverNames() {
        val films = (1..3).map { FilmWatchOrders.Film("tt1234$it", it, "Same", 2000 + it, it) }
        val guide = FilmWatchOrders.Match("Set", films[0], films, setOf(films[0].imdb))
        val row = copy(1).copy(contentId = "tmdb:2", videoId = "tmdb:2", type = "movie", season = null, episode = null)
        val detail = MetaDetail(films[0].imdb, MediaType.MOVIE, "Same", filmGuide = guide)
        val queue = tripMovies(detail, guide, null, listOf(row), inventory(listOf(row)), 1_800_000_000_000)
        assertEquals(listOf(TripState.WATCHED, TripState.READY, TripState.REVIEW), queue.map { it.state })
        val parts = listOf(MetaItem("tmdb:1", MediaType.MOVIE, "Same", previewRelease = "2020-01-01"),
            MetaItem("tmdb:2", MediaType.MOVIE, "Same", previewRelease = "2099-01-01"))
        val collection = CollectionClient.MovieCollection(1, "Set", parts, "tmdb:1", postPlayOrigin = detail.id)
        val live = tripMovies(detail, null, collection, listOf(row), inventory(listOf(row)), 1_800_000_000_000)
        assertEquals(TripState.UNRELEASED, live.last().state)
        assertTrue(tripMovies(detail, null, collection.copy(postPlayOrigin = "another"), emptyList(),
            inventory(emptyList()), 1_800_000_000_000).isEmpty())
    }

    @Test fun sourceHintsNeverResolveAndOnlyOfferKnownSizedMatchingQualityOnUnmetered() {
        val direct = StreamSource("r", "Source", "1080p WEB-DL", url = "https://example.invalid/file.mp4",
            videoSize = 1_000L, bingeGroup = "same")
        val previous = tripRelease(direct)
        val rule = TripRule(quality = 1080, keep = 1)
        fun advice(rows: List<StreamSource>, free: Long? = 1_000, budget: Long = 1_000, network: Boolean = true) =
            tripSource(rows, rule, previous, free, budget, network)
        assertSame(direct, advice(listOf(direct.copy(id = "other", addon = "Other"), direct)))
        assertNull(advice(listOf(direct), network = false))
        assertNull(advice(listOf(direct), free = null))
        assertNull(advice(listOf(direct), free = 999))
        assertNull(advice(listOf(direct), budget = 999))
        for (bad in listOf(direct.copy(videoSize = null), direct.copy(title = "720p WEB-DL"),
            direct.copy(isTorrent = true), direct.copy(url = null, nzbUrl = "fixture"),
            direct.copy(url = "https://example.invalid/playlist.m3u8"), direct.copy(isMediaServer = true),
            direct.copy(filename = "Show.S01E02.720p.mkv"), direct.copy(url = null))) assertNull(advice(listOf(bad)))
    }

    @Test fun oneViewerCannotEditOrInheritAnotherViewersPreference() {
        val rule = TripRule(keep = 2, quality = 1080, gigabytes = 5)
        assertEquals(rule, TripRule.decode(rule.encode()))
        assertEquals(TripRule(), TripRule.decode("v1|500|100000|9"))
        assertEquals(TripRule(), TripRule.decode(null))
        val first = DownloadViewer.create("acct", 3L, "viewer", "slot", true)
        val second = DownloadViewer.create("acct", 3L, "another", "slot", true)
        assertNotEquals(tripRuleKey(first, "tt1"), tripRuleKey(second, "tt1"))
        assertNotEquals(tripRuleKey(first, "tt1"), tripRuleKey(first, "tt2"))
        assertFalse(tripRuleKey(first, "tt1").contains("tt1"))
        val session = mutableMapOf<String, String>()
        var active = true
        val edits = TripRuleEditor({ active }, { session["a"] }, { session["a"] = it })
        assertTrue(edits.save(TripRule(), rule))
        assertFalse(edits.save(TripRule(), rule.copy(keep = 5)))
        active = false
        assertFalse(edits.save(rule, TripRule()))
        assertEquals(rule, TripRule.decode(session["a"]))
    }

    @Test fun coldRosterCannotResurrectDeletionOrTripRulesFromMissingRestrictedOrReboundViewers() {
        val file = LayoutMemoryPreferences()
        fun viewer(id: String, account: String = "acct", generation: Long = 3L, slot: String = "slot") =
            DownloadViewer.create(account, generation, id, slot, true)
        // A shared adult has a local profile overlay, but the current playback owner uses engine history.
        val adult = com.vortx.android.profile.UserProfile(id = "active", name = "Viewer", avatar = "A")
        assertFalse(adult.usesEngineHistory)
        val keep = viewer(adult.id)
        val otherAccount = viewer("missing", "another")
        val former = listOf(viewer("missing"), viewer("restricted"), viewer("relinked"), viewer("newer"))
        val original = former + keep + otherAccount
        for (owner in original) {
            file.edit().putString(owner.consentKey, owner.stamp)
                .putString(tripRuleKey(owner, "tt1"), TripRule(keep = 2).encode()).apply()
        }
        retainTripRules(file, "acct", listOf(keep, viewer("relinked", slot = "second"), viewer("newer", generation = 4)))
        retainTripRules(file, "acct", former + keep)
        for (owner in original) {
            val allowed = owner == keep || owner == otherAccount
            assertEquals(allowed, owner.consented(true, file.getString(owner.consentKey, null)))
            assertEquals(allowed, file.contains(tripRuleKey(owner, "tt1")))
        }
        forgetTripRules(file, "acct", "active")
        assertFalse(file.contains(keep.consentKey))
        assertTrue(file.contains(otherAccount.consentKey))
    }

    @Test fun hintsRequireAnExactSingleEpisodeAndAgreementBetweenTitleFileAndUrl() {
        val direct = StreamSource("r", "Source", "1080p WEB-DL",
            url = "https://example.invalid/Show.S01E02.1080p.mp4", videoSize = 1_000L, bingeGroup = "same")
        val previous = tripRelease(direct, "installation-one")
        fun hint(row: StreamSource, installation: String = "installation-one", floor: Int = 0) =
            tripSource(listOf(row), TripRule(quality = 1080), previous, 1_000, 1_000, true,
                floor = floor, episode = episode(2), installation = { installation })
        assertNotNull(previous)
        assertSame(direct, hint(direct))
        assertNull(hint(direct, "installation-two"))
        assertNull(hint(direct.copy(filename = "Show.S01E09.1080p.mkv")))
        assertNull(hint(direct.copy(title = "Show S01E09 1080p WEB-DL")))
        val uhd = direct.copy(title = "2160p WEB-DL", url = "https://example.invalid/Show.S01E02.2160p.mp4")
        assertSame(uhd, hint(uhd, floor = 4000))
        for (leaf in listOf("Show.S01E09.480p.mp4", "Show.S01E09.1080p.mp4", "Show.S01E02.480p.mp4",
            "Show.S01E02-E05.mp4", "sample.mp4", "Show.S01E02.sample.mp4", "Show.S01E02.pack.mp4",
            "video.mp4", "Show.S01E02.1080p.zip", "Show.S01E02%2Fclip.mp4", "Show.S01E02.mpd")) {
            assertNull(leaf, hint(direct.copy(url = "https://example.invalid/$leaf")))
        }
    }

    @Test fun readyBytesComeFromVerifiedFilesAndLostEvidenceCannotStayInThePlan() {
        val legacy = copy(1, 0)
        val known = copy(2, 10)
        val stock = TripInventory.build(listOf(legacy, known), mapOf(legacy to null, known to null), owner,
            20_000_000_000, sizes = mapOf(legacy to 20, known to 11))
        assertEquals(listOf(legacy.id), stock.entries.map { it.id })
        assertEquals(20L, stock.plan(TripBudget.Gigabytes(1)).bytes)
        assertTrue(TripInventory.build(listOf(legacy), mapOf(legacy to null), owner, 20_000_000_000,
            sizes = emptyMap()).entries.isEmpty())
    }

    @Test fun reviewedServerOriginalCountsOnlyItsOwnRuntimeAndExactEdition() {
        val ref = ServerOriginalReference(account, ServerDownloads.digest("edition"))
        val row = copy(1, pending = true).copy(remoteURL = ServerDownloads.MARKER, tripViewer = null,
            serverOriginal = ref, tripRuntimeMs = 1_800_000L)
        val stock = inventory(listOf(row))
        val reviewed = setOf(stock.entries.single().review)
        assertTrue(stock.plan(TripBudget.Minutes(30)).selected.isEmpty())
        assertEquals(30L, stock.plan(TripBudget.Minutes(30), reviewed).time.remainingMinutes)
        val changed = row.copy(serverOriginal = ref.copy(edition = ServerDownloads.digest("new")))
        assertTrue(inventory(listOf(changed)).plan(TripBudget.Minutes(30), reviewed).selected.isEmpty())
        val json = DownloadStore.recordToJson(row)
        assertEquals(1_800_000L, DownloadStore.recordFromJson(json)?.tripRuntimeMs)
        assertNull(DownloadStore.recordFromJson(json.put("tripRuntimeMs", "100"))?.tripRuntimeMs)
        assertNull(inventory(listOf(copy(2).copy(tripRuntimeMs = 100L))).entries.single().time)
        assertEquals(2L, com.vortx.android.downloads.serverTripRuntime(10_001, null))
        assertEquals(20L, com.vortx.android.downloads.serverTripRuntime(null, 20))
        assertNull(com.vortx.android.downloads.serverTripRuntime(Long.MAX_VALUE, null))
        assertNull(com.vortx.android.downloads.serverTripRuntime(10_000, 20))
    }

    @Test fun applyingATripFiltersOnlyVerifiedRowsAndNeverHidesRecovery() {
        val included = copy(1)
        val hidden = copy(2)
        val failed = copy(3).copy(state = DownloadState.FAILED)
        val missing = copy(4)
        val active = copy(5, pending = true)
        val rows = listOf(included, hidden, failed, missing, active)
        val ready = listOf(included, hidden)
        val stock = inventory(rows, ready.associateWith { null })
        val plan = stock.plan(TripBudget.Gigabytes(1), omitted = setOf(hidden.id))
        val filter = TripFilter(plan)
        val display = FinishWithin.OFF.downloads(DownloadStore.groupedDownloads(rows), ready, emptyMap())
        assertEquals(listOf(included, failed, missing, active), filter.apply(display, ready.associateWith { it.bytesTotal })
            .groups.flatMap { it.records })
        val replaced = included.copy(addedAt = 200)
        val revised = FinishWithin.OFF.downloads(DownloadStore.groupedDownloads(listOf(replaced)), listOf(replaced), emptyMap())
        assertTrue(filter.apply(revised, mapOf(replaced to replaced.bytesTotal)).groups.isEmpty())
    }

    @Test fun watchedReclaimNeedsLocalConsentExactPlaybackAndCurrentTransferOwner() {
        val adult = com.vortx.android.downloads.DownloadViewer.create("acct", 3L, "viewer", "slot-A", true)
        val otherAdult = com.vortx.android.downloads.DownloadViewer.create("acct", 3L, "viewer-2", "slot-B", true)
        val rebound = com.vortx.android.downloads.DownloadViewer.create("acct", 4L, "viewer", "slot-A", true)
        val changedSlot = com.vortx.android.downloads.DownloadViewer.create("acct", 3L, "viewer", "slot-B", true)
        val stamped = copy(1).copy(tripViewer = adult.stamp)
        val playback = com.vortx.android.model.PlaybackContext.Owner("viewer", true)
        assertFalse(adult.consented(true, null))
        assertFalse(adult.consented(false, adult.stamp))
        assertFalse(adult.consented(true, otherAdult.stamp))
        assertFalse(rebound.consented(true, adult.stamp))
        assertFalse(changedSlot.consented(true, adult.stamp))
        assertTrue(adult.consented(true, adult.stamp))
        assertTrue(adult.canReclaim(stamped, playback, transferCurrent = true))
        assertFalse(adult.canReclaim(stamped.copy(tripViewer = null), playback, true))
        assertFalse(adult.canReclaim(stamped, playback.copy(usesEngineHistory = false), true))
        assertFalse(adult.canReclaim(stamped, playback, false))
        assertFalse(otherAdult.canReclaim(stamped, playback.copy(profileId = "viewer-2"), true))
        assertFalse(rebound.canReclaim(stamped, playback, true))
        assertFalse(changedSlot.canReclaim(stamped, playback, true))
        val original = stamped.copy(tripViewer = null, remoteURL = ServerDownloads.MARKER,
            serverOriginal = ServerOriginalReference(account, ServerDownloads.digest("edition")))
        assertTrue(adult.canReclaim(original, playback, true))
        assertFalse(otherAdult.canReclaim(original, playback.copy(profileId = "viewer-2"), true))
    }

    @Test fun movieHintsRespectCollectionAliasStatusAndTheStandaloneWatchMark() {
        val movie = MetaDetail("tt12341", MediaType.MOVIE, "Same")
        val alias = MetaItem("tmdb:1", MediaType.MOVIE, "Same")
        val review = TripTarget(TripState.REVIEW, null, movie = alias)
        assertTrue(tripMaySuggest(movie, movie.id, null, false, emptyList()))
        assertTrue(tripMaySuggest(movie, movie.id, review, true, emptyList()))
        assertFalse(tripMaySuggest(movie, movie.id, null, true, emptyList()))
        for (state in TripState.entries.filterNot { it == TripState.REVIEW }) {
            assertFalse(tripMaySuggest(movie, movie.id, review.copy(state = state), true, emptyList()))
        }
        val queued = copy(1, pending = true).copy(type = "movie", contentId = "tmdb:1", videoId = "tmdb:1")
        assertFalse(tripMaySuggest(movie, "tmdb:1", null, false, listOf(queued)))
    }

    @Test fun aliasesCannotDoubleCountPendingMoviesAndLegacyLengthsMustAgree() {
        val movie = copy(1, 200L).copy(type = "movie", season = null, episode = null,
            contentId = "tmdb:9", videoId = "tmdb:9")
        val active = movie.copy(id = "waiting", state = DownloadState.QUEUED, bytesDone = 0,
            contentId = "tmdb:movie:9", videoId = "tmdb:movie:9")
        assertEquals(listOf(movie.id), inventory(listOf(active, movie)).entries.map { it.id })
        val legacy = movie.copy(bytesTotal = 0L)
        assertTrue(TripInventory.build(listOf(legacy), mapOf(legacy to null), owner, 10L * TRIP_GB,
            sizes = mapOf(legacy to 201L)).entries.isEmpty())
        assertEquals(200L, TripInventory.build(listOf(legacy), mapOf(legacy to null), owner, 10L * TRIP_GB,
            sizes = mapOf(legacy to 200L)).entries.single().bytes)
    }

    @Test fun aCompletedReviewedTransferCanJoinTheReadyFilterOnlyAtItsApprovedSize() {
        val original = copy(1, pending = true)
        val stock = inventory(listOf(original))
        val plan = stock.plan(TripBudget.Gigabytes(1), reviewed = setOf(stock.entries.single().review))
        val filter = TripFilter(plan)
        fun apply(row: DownloadRecord) = filter.apply(FinishWithin.OFF.downloads(
            DownloadStore.groupedDownloads(listOf(row)), listOf(row), emptyMap()), mapOf(row to row.bytesTotal))
        val complete = original.copy(state = DownloadState.COMPLETED, transferGeneration = null, bytesDone = original.bytesTotal)
        assertEquals(listOf(complete), apply(complete).groups.single().records)
        assertTrue(apply(complete.copy(bytesTotal = 100)).groups.isEmpty())
        assertTrue(apply(complete.copy(tripViewer = other)).groups.isEmpty())
        assertTrue(apply(complete.copy(addedAt = 101L)).groups.isEmpty())
    }
}
