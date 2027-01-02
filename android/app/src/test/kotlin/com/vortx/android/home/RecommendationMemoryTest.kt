package com.vortx.android.home

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.Catalog
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import com.vortx.android.ui.randompick.RandomPickPolicy
import com.vortx.android.ui.tv.buildTvAmbientFeed
import java.time.Instant
import java.time.ZoneOffset
import java.util.Locale
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class RecommendationMemoryTest {
    private val values = mutableMapOf<String, String>()
    private fun store() = RecommendationMemory(values::get) { key, raw ->
        if (raw == null) values.remove(key) else values[key] = raw
    }
    private val memory = store()
    private val movie = MetaItem("opaque|id:3/Ab?token=private", MediaType.MOVIE, "One summer", year = "2024")
    private val series = movie.copy(type = MediaType.SERIES)
    private var active = true
    private fun owner(profile: String = "first", account: String = "account", epoch: Long = 1L,
                      binding: String = "selected", revision: Long = 1L, update: (JSONObject) -> Unit = {}) : RecommendationOwner? {
        val link = JSONObject().put("kind", "own").put("value", binding)
        val user = JSONObject().put("deleted", false).put("account", link)
            .put("parental", JSONObject().put("kids", false))
        update(user)
        val slot = JSONObject().put("activeBinding", JSONObject().put("account", link)
            .put("revision", revision).put("transactionId", "test-$revision"))
        val state = JSONObject().put("roster", JSONObject().put("profiles", JSONObject().put(profile, user)))
            .put("nativeSync", JSONObject().put("accountSlots", JSONObject().put(profile, slot)))
        return RecommendationOwner.capture(account, epoch, profile,
            ContinueWatchingOwner(profile, "scope", "account.$account", true, 9), state) { active }
    }

    @Test fun exactOpaqueIdentitiesHideOnlyInAutomaticRowsAndRetainOriginalObjects() {
        val who = owner()!!
        val other = movie.copy(id = movie.id.lowercase())
        val items = listOf(movie, other, series)
        val automatic = listOf(HomeRail.FOR_YOU.catalogId + ":plan", HomeRail.TOP_PICKS.catalogId,
            HomeRail.BECAUSE_YOU_WATCHED.catalogId).map { Catalog(it, "Mixed", items) }
        val ordinary = HomeRail.entries.filterNot { it in listOf(HomeRail.FOR_YOU, HomeRail.TOP_PICKS, HomeRail.BECAUSE_YOU_WATCHED) }
            .map { Catalog(it.catalogId, "Mixed", items) } + listOf(
                Catalog("addon|movie|popular", "Top Picks for you", items),
                Catalog(HomeRail.SMART_COLLECTIONS.catalogId + ":plan", "Smart", items),
                Catalog(HomeRail.CONTINUE_CATALOG_ID, "Continue", items),
                Catalog(HOME_RECENT_ID, "Recent", items),
                automatic.first().copy(engineIndex = 3),
            )
        val edit = memory.hide(memory.snapshot(who)!!, movie)!!
        val published = memory.snapshot(who)!!
        val shown = published.home(automatic + ordinary)
        shown.take(automatic.size).forEach { assertEquals(listOf(other, series), it.items) }
        assertEquals(HomeRail.BECAUSE_YOU_WATCHED.title, shown[2].title)
        assertEquals("Mixed", published.home(listOf(automatic[2].copy(items = listOf(other, movie)))).single().title)
        ordinary.forEachIndexed { i, row -> assertSame(row, shown[automatic.size + i]) }
        assertSame(series, published.related(items).last())
        assertTrue(published.home(listOf(automatic.last().copy(items = listOf(movie)))).isEmpty())
        assertEquals(items, automatic.first().items)
        assertTrue(edit.undo())
        assertSame(items, memory.snapshot(who)!!.related(items))
        assertFalse(edit.undo())
    }

    @Test fun persistedChoicesArePrivateAcrossAccountResetRebindingDeletionAndAccessRetirement() {
        val who = owner()!!
        val edit = memory.hide(memory.snapshot(who)!!, movie)!!
        val restarted = store()
        val record = restarted.snapshot(owner()!!)!!.entries.single()
        assertEquals("One summer", record.name)
        assertEquals("2024", record.year)
        assertEquals(MediaType.MOVIE, record.type)
        listOf(owner("second"), owner(account = "second"), owner(epoch = 2), owner(binding = "another"),
            owner(revision = 2)).forEach { assertTrue(restarted.snapshot(it!!)!!.entries.isEmpty()) }
        assertFalse(values.toString().contains("private"))
        assertFalse(values.toString().contains("selected"))
        assertFalse(values.toString().contains("first"))
        val stale = memory.snapshot(who)!!
        active = false
        assertNull(memory.snapshot(who))
        assertNull(memory.hide(stale, series))
        assertFalse(memory.restore(stale, record))
        assertFalse(edit.undo())
        active = true
        memory.retain(values.keys.toList(), setOf(owner("second")!!.slot))
        assertTrue(memory.snapshot(owner()!!)!!.entries.isEmpty())
        assertFalse(memory.restore(stale, record))
    }

    @Test fun endSuggestionsDefaultOnAndRememberOffOnlyForCurrentProfile() {
        val one = owner()!!
        assertTrue(memory.postPlayEnabled(one))
        memory.setPostPlay(one, false)
        assertFalse(store().postPlayEnabled(one))
        memory.setPostPlay(one, true)
        assertTrue(store().postPlayEnabled(one))
        assertTrue(memory.postPlayEnabled(owner("second")!!))
        assertFalse(memory.postPlayEnabled(owner(binding = "replaced")!!))
        assertTrue(memory.postPlayEnabled(owner(epoch = 2)!!))
        assertTrue(memory.snapshot(one)!!.entries.isEmpty())
        memory.retain(values.keys.toList(), setOf(one.slot))
        assertTrue(memory.postPlayEnabled(one))
        active = false
        assertFalse(memory.postPlayEnabled(one))
        active = true
        memory.retain(values.keys.toList(), emptySet())
        assertTrue(memory.postPlayEnabled(one))
        memory.setPostPlay(one, true)
        memory.setPostPlay(one, false)
        assertFalse(memory.postPlayEnabled(one))
    }

    @Test fun staleUndoCannotUndoLaterEditsAndIndividualRestoreDoesNotResetOthers() {
        val who = owner()!!
        val old = memory.snapshot(who)!!
        val edit = memory.hide(old, movie)!!
        assertNull(memory.hide(old, series))
        val first = memory.snapshot(who)!!
        assertNull(memory.hide(first, movie))
        assertNotNull(memory.hide(first, series))
        assertFalse(edit.undo())
        val second = memory.snapshot(who)!!
        assertTrue(memory.restore(second, second.entries.single { it.type == MediaType.MOVIE }))
        assertFalse(memory.restore(second, second.entries.first()))
        assertEquals(listOf(movie), memory.snapshot(who)!!.related(listOf(series, movie)))
    }

    @Test fun aSharedProfileCannotInheritChoicesWhenItsPrimaryAccountIsRelinked() {
        fun shared(primary: String): RecommendationOwner? {
            fun viewer(account: JSONObject) = JSONObject().put("account", account)
                .put("deleted", false).put("parental", JSONObject().put("kids", false))
            val profiles = JSONObject()
                .put("guest", viewer(JSONObject().put("kind", "shared").put("value", "main")))
                .put("main", viewer(JSONObject().put("kind", "own").put("value", primary)).put("owner", true))
            return RecommendationOwner.capture("test", 1, "guest",
                ContinueWatchingOwner("guest", "scope", "account.test", true, 9),
                JSONObject().put("roster", JSONObject().put("profiles", profiles))) { true }
        }
        val original = shared("one")!!
        assertNotNull(memory.hide(memory.snapshot(original)!!, movie))
        assertTrue(memory.snapshot(shared("two")!!)!!.entries.isEmpty())
    }

    @Test fun restrictedPendingDeletedAndUnconfirmedViewersHaveNoAccess() {
        assertNull(owner { it.getJSONObject("parental").put("kids", true) })
        assertNull(owner { it.getJSONObject("parental").put("maturityCeiling", 13) })
        assertNull(owner { it.put("deleted", true) })
        assertNull(owner { it.put("pin", "set") })
        assertNull(owner { it.put("pin", true) })
        assertNull(owner { it.put("locked", true) })
        assertNull(owner { it.getJSONObject("parental").put("pin", "set") })
        assertNull(owner { it.getJSONObject("parental").put("locked", true) })
        assertNull(owner { it.remove("parental") })
        assertNull(owner { it.getJSONObject("account").put("kind", "pending_own").remove("value") })
        assertNull(owner(epoch = 0))
        assertNull(owner(profile = ""))
        assertNull(owner(account = ""))
    }

    @Test fun listIsBoundedUndoRestoresEvictedChoiceAndCorruptionFailsClosed() {
        val who = owner()!!
        repeat(RecommendationMemory.LIMIT) { i ->
            assertNotNull(memory.hide(memory.snapshot(who)!!, movie.copy(id = "opaque:$i", name = "Title $i")))
        }
        val prior = memory.snapshot(who)!!
        val change = memory.hide(prior, movie)!!
        val bounded = store().snapshot(who)!!
        assertEquals(RecommendationMemory.LIMIT, bounded.entries.size)
        assertEquals("One summer", bounded.entries.first().name)
        assertTrue(change.undo())
        assertEquals(prior.entries, store().snapshot(who)!!.entries)
        values[who.slot] = "malformed\nleak"
        assertTrue(store().snapshot(who)!!.entries.isEmpty())
        values[who.slot] = "{".repeat(300000)
        assertTrue(store().snapshot(who)!!.entries.isEmpty())
    }

    @Test fun ambientAndSurpriseNeverUseUnconfirmedOrRetiredChoicesAndPreserveOtherSlides() {
        val who = owner()!!
        val hidden = movie.copy(id = "tt9000001", poster = "hidden-art")
        val allowed = series.copy(id = "tt9000002", poster = "allowed-art")
        val saved = movie.copy(id = "tt9000003", poster = "saved-art")
        val history = movie.copy(id = "tt9000004", poster = "recent-art")
        val rows = listOf(Catalog(HomeRail.FOR_YOU.catalogId + ":plan", "For You", listOf(hidden, allowed)),
            Catalog(HomeRail.CONTINUE_CATALOG_ID, "Continue", listOf(history)))
        memory.hide(memory.snapshot(who)!!, hidden)
        val snapshot = memory.snapshot(who)!!
        fun slides(view: RecommendationSnapshot?) = buildTvAmbientFeed(
            rows, listOf(saved), false, false, Instant.EPOCH, ZoneOffset.UTC,
            Locale.UK, forYouRows = view.recommendationBoard(rows, who.native)).slides.map { it.id }
        assertEquals(listOf(history.id, saved.id), slides(null))
        assertEquals(listOf(history.id, saved.id, allowed.id), slides(snapshot))
        assertFalse(null.recommendationCurrent(who.native, snapshot.revision))
        assertFalse(snapshot.recommendationCurrent(who.native.copy(revision = 20), snapshot.revision))
        assertFalse(snapshot.recommendationCurrent(who.native, snapshot.revision + 1))
        assertTrue(snapshot.recommendationCurrent(who.native, snapshot.revision))
        active = false
        assertFalse(snapshot.recommendationCurrent(who.native, snapshot.revision))
        assertEquals(listOf(history.id, saved.id), slides(snapshot))
    }

    @Test fun surprisePicksSkipHiddenDuplicatesEvenOnFallbackWithoutEditingTheUnderlyingCatalog() {
        val who = owner()!!
        memory.hide(memory.snapshot(who)!!, movie)
        val snapshot = memory.snapshot(who)!!
        val original = listOf(movie, series)
        val rows = listOf(Catalog(HomeRail.TOP_PICKS.catalogId, "Top", listOf(movie)),
            Catalog("addon|movie|popular", "Browse", original))
        assertEquals(listOf(series), RandomPickPolicy.homeCandidates(rows, recommendations = snapshot))
        assertSame(original, rows.last().items)
    }

    @Test fun genuineLongTitlesStayRecognisableWithoutSavingUnboundedNameOrYear() {
        val who = owner()!!
        val title = "This is a really long but otherwise perfectly ordinary title for a movie"
        memory.hide(memory.snapshot(who)!!, movie.copy(name = title))
        val label = store().snapshot(who)!!.entries.single().name
        assertTrue(label != null && label.startsWith("This is a really long") && label.length <= 60)
    }

    @Test fun neverPersistAddressesCredentialsOrUnusableIdsAsLabels() {
        val who = owner()!!
        val original = memory.snapshot(who)!!
        assertNull(memory.hide(original, movie.copy(id = " ")))
        assertNull(memory.hide(original, movie.copy(type = MediaType.CHANNEL)))
        assertNotNull(memory.hide(original, movie.copy(name = "https://private.invalid/?token=private", year = "secret")))
        assertFalse(values.toString().contains("private"))
        assertFalse(values.toString().contains("secret"))
        assertNull(store().snapshot(who)!!.entries.single().name)
    }
}
