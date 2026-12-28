package com.vortx.android.home

import com.vortx.android.engine.EngineState
import com.vortx.android.engine.HomeCataloguePage
import com.vortx.android.engine.HomeGenreRow
import kotlinx.coroutines.runBlocking
import com.vortx.android.foryou.ForYouGenre.*
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import java.util.concurrent.atomic.AtomicInteger
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class PickTogetherTest {
    private val any = GroupVote()
    private val limits = GroupVote(minutes = 90, maturity = GroupMaturity.PARENTAL)
    private val viewers = listOf(limits, any)
    private fun movie(id: String, vararg genres: String, minutes: Int? = 90, rating: String? = "PG") =
        MetaItem(id, MediaType.MOVIE, "Title $id", genres = genres.toList(),
            groupPreview = GroupPreview(rating, minutes))
    private fun row(vararg items: MetaItem) = Catalog("popular", "Popular", items.toList(), engineIndex = 1, type = "movie")
    private fun pool(vararg items: MetaItem) = GroupPool.sample(sequenceOf(row(*items))) { it }
    private fun names(result: List<GroupMatch>) = result.map { it.title.item.id }

    @Test fun participantsChooseForThisSessionAndEditorsInvalidateThePreviousResult() {
        val sample = pool(movie("one", "Drama"))
        for (count in listOf(0, 1, 7)) assertTrue(sample.rank(List(count) { any }).isEmpty())
        for (count in 2..6) assertEquals(1, sample.rank(List(count) { any }).size)
        val first = GroupVote().cycle(DRAMA)
        assertEquals(setOf(DRAMA), first.likes)
        assertEquals(setOf(DRAMA), first.cycle(DRAMA).avoids)
        assertEquals(any, first.cycle(DRAMA).cycle(DRAMA))
        val state = GroupRound().confirm().confirm()
        assertTrue(state.finished)
        assertFalse(state.edit().finished)
        assertFalse(state.resize(3).finished)
        assertEquals(3, state.resize(3).votes.size)
        assertEquals(2, GroupRound().votes.size)
        assertTrue(GroupRound().votes.all { it == any })
    }

    @Test fun fairnessRewardsSharedLikesAndThenTheLeastSatisfiedPerson() {
        val sample = pool(movie("lopsided", "Drama", "Crime", "Action", "Horror"),
            movie("balanced", "Comedy", "Drama", "Mystery", "Action"), movie("one", "Drama", "Crime", "Horror"))
        val votes = listOf(GroupVote(likes = setOf(DRAMA, ACTION, CRIME, HORROR)),
            GroupVote(likes = setOf(ACTION, COMEDY, MYSTERY)))
        val ranked = sample.rank(votes)
        assertEquals(listOf("balanced", "lopsided"), names(ranked))
        assertEquals(2, ranked.first().genreMatches)
        assertEquals(setOf(ACTION, COMEDY, DRAMA, MYSTERY), ranked.first().matchedGenres)
        assertEquals("one", names(sample.rank(votes, relaxLikes = true)).last())
        assertEquals(names(ranked), names(sample.rank(votes.reversed())))
    }

    @Test fun moodsBreakTiesWithoutBypassingPreferencesOrLimits() {
        val films = pool(movie("calm", "Drama"), movie("fun", "Comedy", "Family"), movie("trip", "Adventure"),
            movie("tense", "Mystery"), movie("long", "Comedy", minutes = 151))
        val upbeat = limits.copy(mood = GroupMood.UPBEAT)
        val ranked = films.rank(listOf(upbeat, any))
        assertEquals(listOf("fun", "calm", "trip", "tense"), names(ranked))
        assertEquals(listOf(GroupMood.UPBEAT), ranked.first().moods)
        assertEquals("calm", names(films.rank(listOf(upbeat, any.copy(mood = GroupMood.HEARTFELT)))).first())
        assertEquals("tense", names(films.rank(listOf(upbeat, any.copy(likes = setOf(MYSTERY))), relaxLikes = true)).first())
        assertFalse("fun" in names(films.rank(listOf(upbeat, any.copy(avoids = setOf(COMEDY))), relaxLikes = true)))
        assertEquals("trip", names(films.rank(listOf(any.copy(mood = GroupMood.ADVENTUROUS), any))).first())
        assertEquals("tense", names(films.rank(listOf(any.copy(mood = GroupMood.SUSPENSEFUL), any))).first())
    }

    @Test fun formatIsAPreferenceAndTypedIdsAreDistinct() {
        val movie = movie("same", "Comedy")
        val series = movie.copy(type = MediaType.SERIES)
        val show = row(series).copy(type = "series", id = "shows")
        val sample = GroupPool.sample(sequenceOf(row(movie), show)) { it }
        val ranked = sample.rank(listOf(GroupVote(prefer = MediaType.SERIES), any))
        assertEquals(listOf(MediaType.SERIES, MediaType.MOVIE), ranked.map { it.title.item.type })
        assertEquals(1, ranked.first().formatMatches)
    }

    @Test fun strictestLimitsAndAvoidsApplyEvenAfterExplicitRelaxation() {
        val sample = pool(movie("ok", "Comedy"), movie("unknown"), movie("long", "Comedy", minutes = 91),
            movie("mature", "Comedy", rating = "PG-13"), movie("noAge", "Comedy", rating = null),
            movie("badAge", "Comedy", rating = "PG-13?"), movie("short", "Comedy", minutes = -5),
            movie("noTime", "Comedy", minutes = null), movie("avoid", "Comedy", "Horror"))
        val votes = listOf(limits.copy(avoids = setOf(HORROR)), GroupVote(likes = setOf(DRAMA), minutes = 120))
        assertTrue(sample.rank(votes).isEmpty())
        assertEquals(listOf("ok"), names(sample.rank(votes, relaxLikes = true)))
        assertTrue(sample.rank(listOf(limits, any.copy(maturity = GroupMaturity.GENERAL))).isEmpty())
        assertEquals(1, pool(movie("sparse", minutes = null, rating = null)).rank(listOf(any, any)).size)
    }

    @Test fun conflictingSourcesCannotSmuggleARestrictedTitleThroughFirstWins() {
        val title = movie("same", "Comedy")
        for (twin in listOf(movie("same", rating = "R"), movie("same", minutes = 110),
            movie("same", minutes = null), movie("same", rating = null))) {
            val sample = GroupPool.sample(sequenceOf(row(title), row(twin).copy(id = "other"))) { it }
            assertTrue(sample.rank(viewers).isEmpty())
        }
        assertTrue(pool(title, movie("same", "Horror")).rank(listOf(any.copy(avoids = setOf(HORROR)), any)).isEmpty())
        assertEquals(1, pool(title, title).rank(viewers).size)
    }

    @Test fun onlyVisibleOrdinaryCataloguesAndCurrentNonSensitiveTitlesParticipate() {
        val title = movie("example", "Comedy")
        val private = HomeRail.entries.filter { it != HomeRail.ADDON_CATALOGS }.map { row(title).copy(id = it.catalogId) }
        val rows = private + listOf(row(title).copy(id = "continue"), row(title).copy(id = HOME_RECENT_ID),
            row(title).copy(type = "tv"), row(title).copy(title = "Adult · 18+"),
            row(title).copy(readOnly = true), row(title).copy(engineIndex = null),
            row(title.copy(id = "a", name = "https://invalid.invalid/"), title.copy(id = "b", serverTitleOnly = true),
                title.copy(id = "c", preferredEpisode = com.vortx.android.model.PreferredEpisode(1, 1)),
                title.copy(id = "d", continueWatchingPermit = "pending"),
                title.copy(id = "e", progress = 0.5f), title.copy(id = "f", year = "3000"),
                title.copy(id = "g", genres = listOf("Adult")), title.copy(id = "h", watched = true),
                title.copy(id = "i", groupPreview = null), title.copy(id = "j", groupPreview = GroupPreview("PG", 89, true)),
                movie("dismissed"), movie("safe")))
        val sample = GroupPool.sample(rows.asSequence()) { it.filterNot { item -> item.id == "dismissed" } }
        assertEquals(listOf("safe"), names(sample.rank(viewers)))
    }

    @Test fun largeSourcesAreCappedBeforeDismissalOrRanking() {
        val reads = AtomicInteger()
        val rows = AtomicInteger()
        val passed = AtomicInteger()
        val huge = object : AbstractList<MetaItem>() {
            override val size = 1_000_000
            override fun get(index: Int): MetaItem {
                reads.incrementAndGet()
                return movie("${rows.get()}-$index", "Sci-Fi")
            }
        }
        val source = generateSequence {
            val rowNumber = rows.incrementAndGet()
            row().copy(id = "row$rowNumber", items = huge)
        }
        val pool = GroupPool.sample(source) { passed.addAndGet(it.size); it }
        assertTrue(rows.get() <= 48 && reads.get() <= 512 && passed.get() <= 512)
        assertEquals(512, pool.rank(List(6) { GroupVote(likes = setOf(SCIFI)) }).size)
    }

    private fun meta(vararg labels: Pair<String, String>) = JSONObject().put("id", "test")
        .put("type", "movie").put("name", "Example")
        .put("links", JSONArray(labels.map { (category, name) -> JSONObject().put("category", category).put("name", name) }))

    private fun parsed(vararg entries: JSONObject): MetaItem {
        val content = JSONObject().put("type", "Ready").put("content", JSONArray(entries.toList()))
        val page = JSONObject().put("request", JSONObject().put("path", JSONObject().put("id", "a").put("type", "movie")))
            .put("content", content)
        val board = JSONObject().put("catalogs", JSONArray().put(JSONArray().put(page)))
        return EngineState.parseCatalogs(board.toString()).single().items.single()
    }

    @Test fun laterBlockedAndFutureRowsCannotBeLostToTheFirstPreview() {
        val baseline = meta()
        val future = meta().put("releaseInfo", "2999")
        for (item in listOf(parsed(baseline, future), parsed(future, baseline),
            parsed(meta().put("released", "2023-02-09").put("releaseDate", "2999-02-09")),
            parsed(meta().put("behaviorHints", JSONObject().put("isScheduled", true))))) {
            assertTrue(pool(item).rank(listOf(any, any)).isEmpty())
        }
    }

    @Test fun strictHomeEvidenceRejectsMalformedAndConflictingLinksWithoutChangingDisplayMetadata() {
        val safe = meta("Content Rating" to "PG", "Runtime" to "1h 30m")
        assertEquals(1, pool(parsed(safe)).rank(viewers).size)
        val bad = listOf(meta("Content Rating" to "PG", "Runtime" to "-30 min"),
            meta("Content Rating" to "PG", "Runtime" to "1h 60m"),
            meta("Content Rating" to "PG", "Runtime" to "10 weeks"),
            meta("Content Rating" to "PG", "Runtime" to "80", "Duration" to "120"),
            meta("Content Rating" to "PG", "Runtime" to "80", "MPAA" to "R"),
            meta("Content Rating" to "PG", "Runtime" to "80").put("certification", "R"),
            meta("Content Rating" to "PG", "Runtime" to "80").put("adult", true))
        bad.forEach { assertTrue(pool(parsed(it)).rank(viewers).isEmpty()) }
        val duplicate = parsed(safe, meta("MPAA" to "R", "Runtime" to "110"))
        assertEquals(90, duplicate.previewRuntimeMinutes)
        assertEquals("PG", duplicate.certificationLabel)
        assertTrue(pool(duplicate).rank(viewers).isEmpty())
    }

    @Test fun rawCatalogueGenresAndAgeEvidenceCannotBypassLimitsOrVetoes() {
        val plain = meta().put("genres", JSONArray().put("Comedy")).put("runtime", "88 min").put("mpaa", "PG")
        assertEquals(1, pool(parsed(plain)).rank(listOf(limits.copy(likes = setOf(COMEDY)), any)).size)
        val avoid = meta("Genres" to "Drama").put("genres", JSONArray().put("Horror"))
        assertTrue(pool(parsed(avoid)).rank(listOf(any.copy(avoids = setOf(HORROR)), any)).isEmpty())
        val unsafe = meta().put("genres", JSONArray().put("Adult"))
        assertTrue(pool(parsed(unsafe)).rank(listOf(any, any)).isEmpty())
        val conflict = meta("Certification" to "PG", "Runtime" to "80").put("rated", "R")
        assertTrue(pool(parsed(conflict)).rank(viewers).isEmpty())
        val later = meta("Genres" to "Drama").put("behaviorHints", JSONObject().put("isLive", true))
        assertTrue(pool(parsed(later)).rank(listOf(any, any)).isEmpty())
    }

    @Test fun dismissalSnapshotAndNonKidsMaturityCeilingAreRequiredForSharedHomePicks() {
        val owner = com.vortx.android.data.ContinueWatchingOwner("viewer", "slot", "account.local", true, 1)
        val policy = JSONObject().put("kids", false)
        val profile = JSONObject().put("deleted", false).put("parental", policy)
            .put("account", JSONObject().put("kind", "own").put("value", "account"))
        val state = JSONObject().put("roster", JSONObject().put("profiles", JSONObject().put("viewer", profile)))
        var live = true
        fun viewer() = RecommendationOwner.capture("local", 1, "viewer", owner, state) { live }
        val granted = checkNotNull(viewer())
        val hidden = movie("hidden")
        val kept = movie("kept")
        val snapshot = RecommendationSnapshot(granted, 1, listOf(checkNotNull(HiddenRecommendation.from(hidden))))
        val sample = GroupPool.sample(sequenceOf(row(hidden, kept)), visible = snapshot::related)
        assertEquals(listOf("kept"), names(sample.rank(viewers)))
        for ((route, alias) in listOf("tt1000001" to "imdb:tt1000001", "tmdb:77" to "tmdb:movie:77")) {
            val plain = movie(route)
            val other = plain.copy(id = alias)
            val only = RecommendationSnapshot(granted, 1, listOf(checkNotNull(HiddenRecommendation.from(plain))))
            assertTrue(GroupPool.sample(sequenceOf(row(other)), visible = only::related).rank(viewers).isEmpty())
            assertSame(plain, pool(plain, other).rank(viewers).single().title.item)
            assertSame(other, pool(other, plain).rank(viewers).single().title.item)
            val restricted = other.copy(groupPreview = GroupPreview("R", 80))
            assertTrue(pool(plain, restricted).rank(viewers).isEmpty())
            assertTrue(pool(restricted, plain).rank(viewers).isEmpty())
        }
        for (ceiling in listOf(0, 12, 18)) {
            policy.put("maturityCeiling", ceiling)
            assertNull(viewer())
        }
        live = false
        assertNull(sample.titles.single().admitted(granted.current) { error("revoked") })
    }

    @Test fun catalogueAndNestedVisibilityFlagsExcludeTitlesEvenWithoutVotes() {
        for (flag in listOf("sensitive", "isAdult", "adult", "regionBlocked", "geoBlocked", "private", "hidden",
            "dismissed", "isHidden", "blocked", "unavailable", "watched", "isLive")) {
            for (metadata in listOf(meta().put(flag, true), meta().put("behaviorHints", JSONObject().put(flag, true)))) {
                assertTrue(flag, pool(parsed(metadata)).rank(listOf(any, any)).isEmpty())
            }
        }
        for (flag in listOf("visible", "available", "regionAllowed", "regionAvailable")) {
            assertTrue(flag, pool(parsed(meta().put(flag, false))).rank(listOf(any, any)).isEmpty())
        }
        val blocked = meta().put("blockedRegions", JSONArray().put("GB"))
        assertTrue(pool(parsed(blocked)).rank(listOf(any, any)).isEmpty())
        assertEquals(1, pool(parsed(meta().put("adult", false).put("visible", true))).rank(listOf(any, any)).size)
    }

    @Test fun catalogueRegionRulesRequireTheActiveMarketAndAgreeAcrossTwins() {
        fun eligible(region: String?, vararg titles: MetaItem) =
            GroupPool.sample(sequenceOf(row(*titles)), region) { it }.titles.isNotEmpty()
        val allowed = parsed(meta().put("allowedRegions", JSONArray().put("GB").put("US")))
        val forbidden = parsed(meta().put("blockedRegions", JSONArray().put("GB")))
        assertFalse(eligible(null, allowed))
        assertFalse(eligible("FR", allowed))
        assertFalse(eligible("GB", allowed, forbidden))
        assertTrue(eligible("US", allowed, forbidden))
        assertTrue(eligible("gb", allowed))
        assertFalse(eligible("GB", parsed(meta().put("allowedRegions", "GB/US"))))
        assertFalse(eligible("GB", parsed(meta().put("regionBlocked", "false"))))
    }

    @Test fun privateAddonLabelsAndPersonalCataloguesAreNotGroupSeeds() {
        for (label in listOf("Watch History", "Personal · My List", "For You", "Friends · Continue Watching",
            "Add-on - Recently Watched", "Watchlist", "Because You Watched", "My Library", "Избранное",
            "История просмотров", "Для вас", "My Downloads", "Recently Played", "Your Library",
            "Downloaded", "Your Recommendations", "Your Top Picks", "My Watchlist", "Keep Watching",
            "Recently viewed", "Watched", "Saved titles", "Личные подборки", "Мои загрузки", "Ваша библиотека")) {
            assertTrue(label, GroupPool.sample(sequenceOf(row(movie("example")).copy(title = label))) { it }.titles.isEmpty())
        }
        val privateId = row(movie("example")).copy(id = "source|movie|watch_history")
        assertTrue(GroupPool.sample(sequenceOf(privateId)) { it }.titles.isEmpty())
    }

    @Test fun ordinaryGroupChoicesDoNotExposePrivateCatalogueOriginsOrUntrustedLabels() {
        for (catalogue in listOf(
            row(movie("example")).copy(id = "https://bingecat.com/stremio/sample/manifest.json|movie|popular"),
            row(movie("example")).copy(id = "sample|movie|adult_picks"),
            row(movie("example")).copy(title = "Adults only"),
            row(movie("example")).copy(title = "https://example.invalid/private-access"),
        )) assertTrue(GroupPool.sample(sequenceOf(catalogue)) { it }.titles.isEmpty())
    }

    @Test fun displayedGroupLabelsAreCheckedAfterEntityDecoding() {
        val allowed = movie("a", "Drama").copy(name = "Tea &amp; Co")
        assertEquals(1, pool(allowed).titles.size)
        for (label in listOf("Ad&#117;lts only", "key&amp;#61;example")) {
            assertTrue(pool(allowed.copy(name = label)).titles.isEmpty())
            assertTrue(pool(allowed.copy(genres = listOf(label))).titles.isEmpty())
            assertTrue(pool(parsed(meta().put("genres", JSONArray().put(label)))).titles.isEmpty())
        }
        for (rating in listOf("NC&#45;17", "18&amp;#43;", "Ad&#117;lt")) {
            assertTrue(pool(parsed(meta().put("certification", rating))).titles.isEmpty())
            assertTrue(pool(parsed(meta("certificate" to rating))).titles.isEmpty())
        }
    }

    @Test fun seriesPreviewCannotPromiseSpecificEpisodeLength() {
        val show = movie("show", "Drama", minutes = 30).copy(type = MediaType.SERIES)
        val sample = GroupPool.sample(sequenceOf(row(show).copy(type = "series"))) { it }
        assertTrue(sample.rank(viewers).isEmpty())
        assertTrue(sample.rank(viewers, relaxLikes = true).isEmpty())
        assertEquals(1, sample.rank(listOf(any, any)).size)
    }

    @Test fun aLaterGenrePageCanRevokeAPickWithoutReplacingTheFirstPoster() = runBlocking {
        val entry = CatalogLayoutEditor.Entry("source|movie|popular", "Popular", "movie", "Test", false)
        val first = movie("one", "Comedy").copy(poster = "original")
        for (twin in listOf(movie("one", "Comedy", rating = "R"), movie("one", "Comedy", minutes = 125),
            first.copy(groupPreview = GroupPreview("PG", 78, sensitive = true)))) {
            var live = true
            val page = HomeGenreRow(entry, "Comedy", { live }) {
                Result.success(HomeCataloguePage(listOf(first), { live }) {
                    Result.success(HomeCataloguePage(listOf(twin), { live }, null))
                })
            }
            page.startWhenVisible()
            val original = page.state.value
            assertTrue(page.accepts(original, first))
            assertEquals(1, GroupPool.sample(sequenceOf(original)) { it }.rank(viewers).size)
            page.load(original)
            assertFalse(page.accepts(original, first))
            val updated = page.state.value
            assertEquals("original", updated.items.single().poster)
            assertTrue(GroupPool.sample(sequenceOf(updated)) { it }.rank(viewers).isEmpty())
            live = false
            assertFalse(page.accepts(updated, updated.items.single()))
        }
    }

    @Test fun explicitMatureAndBlockedAliasesExcludeEvenWithoutAdditionalLimits() {
        val unsafe = listOf(meta("Adult" to "yes"), meta("region blocked" to "true"),
            meta().put("availableInRegion", false), meta("Certification" to "R18"),
            meta().put("ageRating", 18), meta().put("certification", "18"),
            meta().put("behaviorHints", JSONObject().put("adult", true)))
        unsafe.forEachIndexed { index, record ->
            assertTrue("blocked alias $index", pool(parsed(record)).rank(listOf(any, any)).isEmpty())
        }
    }

    @Test fun contradictoryAliasesCannotOverrideAGoodFirstField() {
        fun valid() = meta().put("runtime", 90).put("certification", "PG")
        for (conflict in listOf(valid().put("durationMinutes", 180), valid().put("mpaaRating", "R"),
            valid().put("behaviorHints", JSONObject().put("runtime", 180)),
            valid().put("links", JSONArray().put(JSONObject().put("category", "MPAA Rating").put("name", "R"))))) {
            assertTrue(pool(parsed(conflict)).rank(viewers).isEmpty())
        }
    }

    @Test fun originalVisitMustSurviveBothSidesOfAdmissionAndReturnTheExactItem() {
        val choice = pool(movie("one")).rank(viewers).single().title
        var valid = true
        assertSame(choice.item, choice.admitted({ valid }) { it })
        assertNull(choice.admitted({ valid }) { it.copy(items = listOf(movie("different"))) })
        assertNull(choice.admitted({ valid }) { valid = false; it })
        assertNull(choice.admitted({ valid }) { error("must not admit after revocation") })
    }

    @Test fun alternateMetadataSpellingsAndConflictingIdentitiesCannotBypassGroupPolicy() {
        val valid = meta("Rated" to "PG", "Runtime" to "85 min")
        assertEquals(1, pool(parsed(valid)).rank(viewers).size)
        for (entry in listOf(meta().put("is_private", true), meta().put("is_live", true),
            meta().put("behavior_hints", JSONObject().put("is_hidden", true)),
            meta().put("behaviorHints", JSONObject().put("region_blocked", true)),
            meta().put("blocked_regions", JSONArray().put("GB")), meta().put("_id", "different"),
            meta().put("release_date", "2999-01-01"))) {
            assertTrue(pool(parsed(entry)).rank(listOf(any, any)).isEmpty())
        }
        assertTrue(pool(parsed(valid.put("duration_minutes", 130))).rank(viewers).isEmpty())
    }
}
