package com.vortx.android.tv

import com.vortx.android.home.*
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaItem
import org.junit.Assert.*
import org.junit.Test

class LauncherListTest {
    private val trending = PublicTVList(DiscoverList.TRENDING, MediaType.MOVIE)
    private val popular = PublicTVList(DiscoverList.POPULAR, MediaType.SERIES)
    private fun item(id: Int, type: MediaType = MediaType.MOVIE) = MetaItem(
        "tmdb:" + (if (type == MediaType.MOVIE) "movie:" else "tv:") + id, type, "Title $id",
        poster = "https://image.tmdb.org/t/p/w342/A$id.jpg",
    )
    private fun page(vararg ids: Int, list: PublicTVList = trending): CollectionsHubBrowseState {
        val tab = CollectionsHubCategory(if (list.type == MediaType.MOVIE) "movies" else "shows", 0)
        return CollectionsHubBrowseState(CollectionsHubTarget.Discover(list.list), listOf(tab), tab,
            ids.map { item(it, list.type) }, page = 1)
    }
    private val viewer = WatchNextOwnerIdentity("00000000-0000-0000-0000-000000000001",
        "private-scope", "viewer", "linked", "private-account", 1, "private-binding")
    private var active = true
    private var visible = true
    private val gate = LauncherGate(viewer, { visible }, { action -> active && action() })
    private val fake = FakeProvider()
    private var saved: ListGrant? = null
    private fun service() = LauncherList(fake, { saved }, { saved = it })
    private val model = service()
    private fun pin() {
        assertEquals(LaunchResult.Pinned, model.pin(gate, page(1, 2, 3)))
        assertEquals(1, fake.channels.size)
        assertEquals(3, fake.cards.size)
    }

    @Test fun ownerAndDeviceVisibilityAreBothMandatory() {
        fun eligible(kids: Boolean = false, pin: Boolean = false, waiting: Boolean = false, profile: String = "viewer") =
            launcherAdult(viewer, viewer.accountId, profile, kids, pin, waiting)
        assertTrue(eligible())
        assertFalse(eligible(kids = true))
        assertFalse(eligible(pin = true))
        assertFalse(eligible(waiting = true))
        assertFalse(eligible(profile = "other"))
        assertFalse(launcherAdult(viewer, "other", "viewer", false, false, false))
        assertTrue(trending.visible(true, emptySet(), emptySet()))
        assertFalse(trending.visible(false, emptySet(), emptySet()))
        assertFalse(trending.visible(true, setOf("collectionsHub"), emptySet()))
        assertFalse(trending.visible(true, emptySet(), setOf("discover:trending")))
        assertFalse(trending.visible(true, emptySet(), setOf("section:discover")))
        assertTrue(popular.visible(true, emptySet(), setOf("discover:trending")))
    }

    @Test fun corruptLocalStateAndUnsupportedLinksNeverOpen() {
        pin()
        val original = saved!!
        assertEquals(original, ListGrant.decode(original.encode()))
        for (wrong in listOf("", "[]", "not a receipt", original.encode() + "x",
            original.copy(ids = original.ids + original.ids.last()).encode(),
            original.copy(ids = listOf("https://private.invalid/")).encode(),
            original.copy(ids = listOf("tmdb:tv:12")).encode(),
            original.copy(binding = "viewer").encode())) {
            assertNull(ListGrant.decode(wrong))
        }
        assertTrue(original.ids.all { original.token(it).matches(Regex("[0-9a-f]{64}")) })
        assertNull(model.resolve(gate, "vortx://open?type=movie&id=private"))
    }

    @Test fun noExportWithoutApprovalAndNoPrivateOrMalformedSource() {
        model.refresh(gate, page(1, 2))
        assertNull(saved)
        assertTrue(fake.channels.isEmpty())
        val unsupported = page(1).copy(target = CollectionsHubTarget.Service(2, "Private"))
        val invalid = page(1).copy(items = listOf(
            item(1).copy(id = "https://private.invalid/token"),
            item(3, MediaType.SERIES),
            item(2).copy(name = "https://private.invalid/token"),
            item(4).copy(poster = "https://image.tmdb.org/t/p/w342/A4.jpg?credential=test"),
        ))
        for (bad in listOf(unsupported, invalid, page(1).copy(loading = true), page().copy(page = 0))) {
            assertEquals(LaunchResult.Unavailable, model.pin(gate, bad))
            assertTrue(fake.channels.isEmpty())
        }
        visible = false
        assertEquals(LaunchResult.Unavailable, model.pin(gate, page(1)))
        assertTrue(fake.channels.isEmpty())
    }

    @Test fun declineOrLostActivityDoesNotLeaveAnEmptyChannelOrGrant() {
        fake.auto = false
        val request = model.pin(gate, page(1)) as LaunchResult.Ask
        assertTrue(fake.cards.isEmpty())
        assertNull(model.resolve(gate, "invalid"))
        assertEquals(LaunchResult.Declined, model.finish(gate, request.id, false))
        assertTrue(fake.channels.isEmpty() && fake.cards.isEmpty())
        assertNull(saved)
        val stale = model.pin(gate, page(1)) as LaunchResult.Ask
        service().audit(gate)
        assertTrue(fake.channels.isEmpty() && fake.cards.isEmpty())
        assertNull(saved)
        fake.auto = true
        val newer = service()
        newer.pin(gate, page(2))
        assertEquals(LaunchResult.Unavailable, newer.finish(gate, stale.id, true))
        assertEquals(1, fake.cards.size)
    }

    @Test fun launcherPromptChecksTheActualVisibilityAndViewerBeforePublishing() {
        fake.auto = false
        val first = model.pin(gate, page(1)) as LaunchResult.Ask
        assertEquals(LaunchResult.Declined, model.finish(gate, first.id, true))
        assertTrue(fake.channels.isEmpty())
        val second = model.pin(gate, page(2)) as LaunchResult.Ask
        fake.browsable(true)
        assertEquals(LaunchResult.Pinned, model.finish(gate, second.id, true))
        fake.browsable(false)
        model.refresh(gate, page(3))
        assertTrue(fake.channels.isEmpty() && fake.cards.isEmpty())
        assertNull(saved)
        val third = model.pin(gate, page(3)) as LaunchResult.Ask
        fake.browsable(true)
        active = false
        model.finish(gate, third.id, true)
        assertTrue(fake.channels.isEmpty() && fake.cards.isEmpty())
    }

    @Test fun replacementRefreshOrderingAndStaleLinks() {
        pin()
        val row = fake.channels.single()
        val first = fake.cards.first { it.title == "Title 1" }
        assertEquals("tmdb:movie:1", model.resolve(gate, first.token)?.id)
        assertFalse(first.token.contains("private"))
        assertFalse(first.token.contains("tmdb"))
        assertFalse(row.tag.contains("viewer"))
        assertFalse(row.tag.contains("private"))
        val duplicate = fake.cards.first().copy(id = 81)
        fake.channels += row.copy(id = 80)
        fake.cards += listOf(duplicate, duplicate.copy(id = 82, channel = 80), duplicate.copy(id = 83, channel = 79))
        model.refresh(gate, page(3, 2, 3, 4))
        assertEquals(listOf(row), fake.channels)
        assertEquals(listOf("Title 3", "Title 2", "Title 4"), fake.cards.sortedByDescending { it.weight }.map { it.title })
        assertNull(model.resolve(gate, first.token))
        val current = fake.cards.first().token
        assertNotNull(service().resolve(gate, current))
        model.refresh(gate, page().copy(error = CollectionsHubError.LOAD))
        model.refresh(gate, page(1, list = popular))
        model.refresh(gate, page(4).copy(items = listOf(item(4).copy(id = "malformed"))))
        assertEquals(3, fake.cards.size)
        assertEquals(LaunchResult.Pinned, model.pin(gate, page(1, list = popular)))
        assertNull(model.resolve(gate, current))
        assertEquals("tmdb:tv:1", model.resolve(gate, fake.cards.single().token)?.id)
        model.refresh(gate, page(list = popular))
        assertTrue(fake.channels.isEmpty() && fake.cards.isEmpty())
        assertNull(saved)
    }

    @Test fun hiddenSwitchedDisabledAndInvalidGrantsRetireRowsAndLinks() {
        val other = WatchNextOwnerIdentity(viewer.accountId, viewer.nativeScope, "other", viewer.accountKind,
            viewer.accountValue, 1, viewer.bindingTransactionId)
        val changed = WatchNextOwnerIdentity(viewer.accountId, viewer.nativeScope, "viewer", viewer.accountKind,
            viewer.accountValue, 2, viewer.bindingTransactionId)
        val different = WatchNextOwnerIdentity("00000000-0000-0000-0000-000000000002",
            viewer.nativeScope, "viewer", viewer.accountKind, viewer.accountValue, 1, viewer.bindingTransactionId)
        for (after in listOf(null, gate.copy(identity = other), gate.copy(identity = different),
            gate.copy(identity = changed), gate.copy(visible = { false }), gate.copy(admit = { false }))) {
            pin()
            val token = fake.cards.first().token
            assertNull(model.resolve(after, token))
            model.audit(after)
            assertNull(saved)
            assertTrue(fake.channels.isEmpty() && fake.cards.isEmpty())
            assertNull(model.resolve(gate, token))
        }
        pin()
        model.remove()
        assertTrue(fake.channels.isEmpty() && fake.cards.isEmpty())
    }

    @Test fun failedRefreshAndRetiredWritesCannotLeakOrLeaveOrphans() {
        pin()
        val old = fake.cards.toList()
        fake.rejectWrites = true
        model.refresh(gate, page(5))
        assertEquals(old, fake.cards)
        fake.rejectWrites = false
        model.remove()
        fake.onCreate = { active = false }
        assertEquals(LaunchResult.Unavailable, model.pin(gate, page(5)))
        assertTrue(fake.channels.isEmpty() && fake.cards.isEmpty())
        assertNull(saved)
        active = true
        fake.onCreate = {}
        fake.rejectWrites = true
        assertEquals(LaunchResult.Unavailable, model.pin(gate, page(5)))
        assertTrue(fake.channels.isEmpty() && fake.cards.isEmpty())
        assertNull(saved)
    }

    private class FakeProvider : ListProvider {
        val channels = mutableListOf<ListChannel>()
        val cards = mutableListOf<ListCard>()
        var auto = true
        var rejectWrites = false
        var onCreate: () -> Unit = {}
        var next = 1L
        override fun channels() = channels.toList()
        override fun programs() = cards.map { ListProgram(it.id, it.channel, it.token) }
        fun browsable(value: Boolean) { channels[0] = channels[0].copy(browsable = value) }
        override fun create(tag: String, list: PublicTVList): Long = next++.also {
            channels += ListChannel(it, tag, auto)
            onCreate()
        }
        override fun reconcile(dropChannels: List<Long>, dropPrograms: List<Long>, writes: List<ListCard>) {
            check(!rejectWrites || writes.isEmpty())
            channels.removeAll { it.id in dropChannels }
            cards.removeAll { it.id in dropPrograms }
            for (card in writes) {
                cards.removeAll { it.id == card.id }
                cards += if (card.id < 0) card.copy(id = next++) else card
            }
        }
    }
}
