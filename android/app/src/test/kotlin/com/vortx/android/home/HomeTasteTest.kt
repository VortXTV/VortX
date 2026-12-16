package com.vortx.android.home

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.player.PlaybackOwnerToken
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class HomeTasteTest {
    private fun item(id: String) = MetaItem(id, MediaType.MOVIE, id, watched = true)
    private val owner = ContinueWatchingOwner("profile", "slot", "account", true, 1)
    private val auth = HomeTaste.Viewer(owner.principal, owner.profileId, PlaybackOwnerToken(), Any())

    @Test fun consentRequiresExactLiveViewerAndHistory() {
        var viewer: HomeTaste.Viewer? = auth
        val saved = mutableMapOf<String, Boolean>()
        val taste = HomeTaste({ viewer }, { saved[it] == true }, { key, value -> saved[key] = value }, { viewer?.access })
        val original = taste.choice()!!
        assertFalse(original.enabled)
        assertNull(taste.permit(owner, emptySet()))
        taste.set(original, true)
        val allowed = taste.permit(owner, emptySet())!!
        assertTrue(allowed.top && allowed.watched)
        assertFalse(saved.keys.single().contains("account"))
        assertFalse(taste.permit(owner, setOf(HomeRail.TOP_PICKS))!!.top)
        assertNull(taste.permit(owner, setOf(HomeRail.TOP_PICKS, HomeRail.BECAUSE_YOU_WATCHED)))
        assertNull(taste.permit(owner.copy(usesEngineHistory = false), emptySet()))
        assertNull(taste.permit(owner.copy(principal = "other"), emptySet()))
        viewer = auth.copy(account = "other")
        assertFalse(taste.choice()!!.enabled)
        viewer = auth.copy(profile = "other")
        assertFalse(taste.choice()!!.enabled)
        viewer = null
        assertNull(taste.choice())
        assertNull(taste.permit(owner, emptySet()))
        viewer = auth.copy(epoch = PlaybackOwnerToken())
        taste.set(allowed.choice, false)
        assertTrue(taste.choice()!!.enabled)
        assertNotEquals(allowed, taste.permit(owner, emptySet()))
        val before = taste.permit(owner, emptySet())!!
        taste.set(before.choice, false)
        assertNull(taste.permit(owner, emptySet()))
        taste.set(taste.choice()!!, true)
        assertNotEquals(before, taste.permit(owner, emptySet()))
        val beforeHide = taste.permit(owner, emptySet())!!
        taste.visibilityChanged()
        assertNotEquals(beforeHide, taste.permit(owner, emptySet()))
    }

    @Test fun aPickerRoundTripRetiresTheOriginalIOPermissionEvenForTheSameViewer() {
        var access: Any? = auth.access
        val taste = HomeTaste({ access?.let { auth.copy(access = it) } }, { true }, { _, _ -> }, { access })
        val before = taste.permit(owner, emptySet())!!
        assertTrue(taste.isLive(before))
        access = null
        assertFalse(taste.isLive(before))
        access = Any()
        assertFalse(taste.isLive(before))
        val after = taste.permit(owner, emptySet())!!
        assertNotEquals(before, after)
        assertTrue(taste.isLive(after))
    }

    @Test fun ownerAndRevocationFenceBothProvidersAndTheirCaches() = runBlocking {
        var calls = 0
        var active = false
        val pending = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        suspend fun similar(seed: MetaItem): List<MetaItem> {
            assertEquals("tt0000001", seed.id)
            calls++
            pending.complete(Unit)
            release.await()
            return listOf(item("tt0000022"))
        }
        val top = TopPicksModel(::similar)
        val watched = BecauseYouWatchedModel(::similar)
        val seed = listOf(item("tt0000001"))
        suspend fun topFor(key: String) = top.refresh(seed, emptyList(), ownerKey = key, isCurrent = { active })
        suspend fun watchedFor(key: String) = watched.refresh(seed, emptyList(), ownerKey = key, isCurrent = { active })
        assertTrue(topFor("a").items.isEmpty())
        assertNull(watchedFor("a").rail)
        assertEquals(0, calls)
        active = true
        val old = async { topFor("a") }
        pending.await()
        active = false
        release.complete(Unit)
        assertTrue(old.await().items.isEmpty())
        active = true
        assertEquals(1, topFor("a").items.size)
        assertEquals(1, topFor("b").items.size)
        assertEquals(3, calls)
        assertEquals(1, watchedFor("a").rail?.items?.size)
        assertEquals(1, watchedFor("b").rail?.items?.size)
        assertEquals(5, calls)
        active = false
        assertTrue(topFor("b").items.isEmpty())
        assertNull(watchedFor("b").rail)
    }

    @Test fun withdrawnWatchedResponseCannotReenterTheCache() = runBlocking {
        val pending = CompletableDeferred<Unit>()
        val release = CompletableDeferred<Unit>()
        var calls = 0
        var active = true
        val model = BecauseYouWatchedModel {
            calls++
            pending.complete(Unit)
            release.await()
            listOf(item("tt0000002"))
        }
        val first = listOf(item("tt0000001"))
        val old = async { model.refresh(first, emptyList(), "one", { active }) }
        pending.await()
        active = false
        release.complete(Unit)
        assertNull(old.await().rail)
        assertEquals(1, model.refresh(first, emptyList(), "one", { true }).rail?.items?.size)
        assertEquals(2, calls)
        val mistyped = item("tmdb:tv:99")
        assertNull(model.refresh(listOf(mistyped), emptyList(), "one", { true }).rail)
        assertEquals(2, calls)
    }

    @Test fun projectionUsesOnlyVisibleInterestMatchesAndHonoursSavedRailOrder() {
        val first = item("tt0000001")
        val second = item("tt0000002")
        val third = item("tt0000003")
        val history = Catalog(BECAUSE_YOU_WATCHED_CATALOG_ID, "Because", listOf(second, third))
        val enabled = HomeTaste.Permit(HomeTaste.Choice(auth, true, 1), owner, true, true)
        val selection = HomeSuggestionSelection { false }
        val interest = listOf(Catalog(HomeRail.FOR_YOU.catalogId + ":active", "For You", listOf(second)))
        val top = listOf(first, second)
        val neither = selection.visible(null, top, history, interest, false)
        assertTrue(neither.first.isEmpty())
        assertNull(neither.second)
        val normal = selection.visible(enabled, top, history, interest, false)
        assertEquals(listOf(second, first), normal.first)
        assertEquals(listOf(third), normal.second?.items)
        assertEquals(HomeRail.BECAUSE_YOU_WATCHED.title, normal.second?.title)
        val swapped = selection.visible(enabled, top, history, interest, true)
        assertEquals(history.title, swapped.second?.title)
        assertEquals(listOf(first), swapped.first)
        assertEquals(listOf(second, third), swapped.second?.items)
        val hidden = selection.visible(enabled.copy(watched = false), top, history, emptyList(), true)
        assertEquals(top, hidden.first)
        assertNull(hidden.second)
    }

    @Test fun onlyAnAdmittedTitleCanNameTheRail() = runBlocking {
        val seen = mutableListOf<String>()
        val watched = BecauseYouWatchedModel {
            seen += it.id
            listOf(item("tt0000008"))
        }
        val wrong = item("tt0").copy(name = "Wrong")
        val valid = item("tt0000003").copy(name = "Right")
        val mixed = listOf(wrong, item("tt0000002").copy(type = MediaType.TV), valid)
        val result = watched.refresh(mixed, emptyList())
        assertEquals("Because you watched Right", result.rail?.title)
        assertEquals(listOf(valid.id), seen)
        val top = TopPicksModel { seen += it.id; listOf(item("tt0000008")) }
        top.refresh(mixed, emptyList())
        assertEquals(listOf(valid.id, valid.id), seen)
    }

    @Test fun rejectedFirstBucketCannotNameAnotherSeedsSuggestions() = runBlocking {
        val first = item("tt0000001").copy(name = "First")
        val second = item("tt0000002").copy(name = "Second")
        val model = BecauseYouWatchedModel { if (it == first) listOf(second) else listOf(item("tt0000011")) }
        val row = model.refresh(listOf(first, second), emptyList()).rail
        assertEquals("Because you watched Second", row?.title)
        assertEquals(listOf("tt0000011"), row?.items?.map { it.id })
    }

    @Test fun strictSelectionRejectsUntrustedSlots() {
        fun parse(raw: String) = HomeSuggestionSelection.decode(raw.toByteArray())
        val result = """{"rows":[{"slot":0,"items":[1,0]}]}"""
        assertEquals(listOf(HomeProjection.Selection(0, listOf(1, 0))), parse(result))
        for (bad in listOf("true", "1.0", "-0", "1e0", "01", "-1", "4294967296", "\"1\"")) {
            assertNull(bad, parse(result.replace("[1,0]", "[$bad,0]")))
        }
        assertNull(parse(result.replace("\"slot\":0", "\"slot\":1,\"slot\":0")))
        assertNull(parse(result.replace("\"slot\":0", "\"unknown\":1,\"slot\":0")))
    }

    @Test fun approvedRowsUseTheLocalPolicyByDefaultWithoutTurningOnRecommendations() {
        val taste = HomeTaste({ auth }, { false }, { _, _ -> }, { auth.access })
        val enabled = HomeTaste.Permit(HomeTaste.Choice(auth, true, 1), owner, true, true)
        val picks = listOf(item("tt0000001"), item("tt0000002"))
        val history = Catalog(BECAUSE_YOU_WATCHED_CATALOG_ID, "Because", picks.reversed() + item("tt0000003"))
        var calls = 0
        val select = HomeSuggestionSelection(resolve = { input ->
            calls++
            val text = input.toString()
            assertFalse(text.contains("tt0000") || text.contains("profile") || text.contains("account"))
            // A missing or incompatible engine never changes the host result.
            if (calls == 1) null else listOf(HomeProjection.Selection(999, listOf(0)))
        })
        fun show(permit: HomeTaste.Permit?, watchedFirst: Boolean = false) =
            select.visible(permit, picks, history, emptyList(), watchedFirst)
        assertNull(taste.permit(owner, emptySet()))
        assertTrue(show(null).first.isEmpty())
        assertTrue(show(enabled.copy(choice = enabled.choice.copy(enabled = false))).first.isEmpty())
        assertTrue(show(enabled.copy(top = false, watched = false)).first.isEmpty())
        assertEquals(0, calls)
        repeat(5) { assertEquals(picks, show(enabled).first) }
        assertEquals("one anonymous projection for an unchanged Home", 1, calls)
        assertEquals(history.items, show(enabled, true).second?.items)
        assertEquals(2, calls)
        val off = HomeSuggestionSelection(resolve = { error("remote force-off") }, trial = { false })
        assertEquals(show(enabled, true), off.visible(enabled, picks, history, emptyList(), true))
        auth.epoch.retire()
        assertTrue(show(enabled).first.isEmpty())
        assertEquals(2, calls)
    }

    @Test fun ownershipLostDuringTheLocalCallCannotPublishEarlierCards() {
        val taste = HomeTaste({ auth }, { true }, { _, _ -> }, { auth.access })
        val permit = taste.permit(owner, emptySet())!!
        val select = HomeSuggestionSelection(resolve = {
            auth.epoch.retire()
            null
        })
        val result = select.visible(permit, listOf(item("tt0000001")), null, emptyList(), false)
        assertFalse(taste.isLive(permit))
        assertTrue(result.first.isEmpty())
    }

    @Test fun sameViewerLosesApprovalWhileAnAnonymousSelectionIsReturning() {
        var access: Any? = auth.access
        val taste = HomeTaste({ auth }, { true }, { _, _ -> }, { access })
        val permit = taste.permit(owner, emptySet())!!
        val select = HomeSuggestionSelection(resolve = {
            access = Any()
            listOf(HomeProjection.Selection(0, listOf(0)))
        })
        val result = select.visible(permit, listOf(item("tt0000001")), null, emptyList(), false, taste::isLive)
        assertTrue(auth.epoch.isActive)
        assertFalse(taste.isLive(permit))
        assertTrue(result.first.isEmpty())
    }

    @Test fun noPolicyCallForRejectedSuggestionsOrExplicitRowsWithoutConsent() {
        val suggestions = HomeProjection.suggestions(listOf("a"), listOf("b"), false, emptySet())
        val explicit = HomeProjection.Row(false, 1, listOf(HomeProjection.Item(1)))
        val noRead = { _: org.json.JSONObject -> error("disallowed Home query") }
        assertEquals(listOf(HomeProjection.Selection(2, listOf(0))),
            HomeProjection.project(true, false, emptySet(), suggestions + explicit, true, noRead))
        assertTrue(HomeProjection.project(true, true, setOf(1, 2), suggestions, true, noRead).isEmpty())
    }

    @Test fun realNativeSelectionWhenRequested() {
        org.junit.Assume.assumeTrue("Needs the development JNI library", java.lang.Boolean.getBoolean("vortx.test.projection"))
        var actual: List<HomeProjection.Selection>? = null
        val rows = HomeProjection.suggestions(listOf("a","b"), listOf("b","c"), false, setOf("b"))
        val output = HomeProjection.project(true, true, emptySet(), rows, true) { input ->
            HomeSuggestionSelection.query(input).also { actual = it }
        }
        assertEquals(listOf(HomeProjection.Selection(0,listOf(1,0)),HomeProjection.Selection(1,listOf(1))), actual)
        assertEquals(actual, output)

        val pair = List(2) { row ->
            HomeProjection.Row(true, 16, List(20) { slot ->
                HomeProjection.Item(if (slot == 1) 0 else row * 13 + slot + 1, slot % 3, slot != 8)
            })
        }
        val exclusions = setOf(0, 3, 14)
        val expected = HomeProjection.project(true, true, exclusions, pair, false) { error("disabled") }
        val samples = List(100) {
            val start = System.nanoTime()
            val selected = HomeProjection.project(true, true, exclusions, pair, true) { input ->
                HomeSuggestionSelection.query(input).also { actual = it }
            }
            val elapsed = System.nanoTime() - start
            assertEquals(expected, actual)
            assertSame(actual, selected)
            elapsed / 1_000
        }.sorted()
        println("Home native 40 candidates, 100 uncached calls in us, median=${samples[49]} p95=${samples[94]}")
    }
}
