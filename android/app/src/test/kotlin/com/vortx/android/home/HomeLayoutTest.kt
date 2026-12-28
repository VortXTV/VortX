package com.vortx.android.home

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CancellationException

class HomeLayoutTest {
    private val a = HomeLayout.rowKey("https://bingecat.com/stremio/privateA/manifest.json|movie|new")
    private val b = HomeLayout.rowKey("https://bingecat.com/stremio/privateB/manifest.json|movie|new")
    private val c = HomeLayout.rowKey("https://others.example/manifest.json|movie|new")
    private val d = HomeLayout.rowKey("https://others.example/manifest.json|series|new")
    private val group = HomeLayout.folderKey("first")
    private val other = HomeLayout.folderKey("second")
    private val rows = listOf(c, a, b, d)
    private val initial = HomeLayout().group(group, "Weekend", listOf(a, b))
    private fun HomeLayout.slots(rows: List<String> = this@HomeLayoutTest.rows, editor: Boolean = false) =
        sections(rows, editor) { it }

    @Test fun separateInstallationsStayDistinctAndPrivate() {
        assertNotEquals(a, b)
        val encoded = initial.togglePin(group).toggleHidden(b).encode()
        assertFalse(encoded.contains("bingecat"))
        assertFalse(encoded.contains("privateA"))
        assertFalse(encoded.contains("privateB"))
        assertEquals(initial.togglePin(group).toggleHidden(b), HomeLayout.decode(encoded))
        assertEquals(listOf(c, group, d), initial.slots().map { it.id })
        assertEquals(listOf(a, b), initial.slots()[1].rows)
    }

    @Test fun duplicateUpdatesKeepTheFirstOriginalRowAndItsPagingHandle() {
        val offers = listOf(a to "first", b to "second", a to "duplicate")
        assertEquals(listOf(a to "first", b to "second"), initial.sections(offers) { it.first }.single().rows)
    }

    @Test fun foldersAreProjectedOnlyWhenTheyHaveVisibleMembers() {
        val hidden = initial.toggleHidden(a).toggleHidden(b)
        assertEquals(listOf(c, d), hidden.slots().map { it.id })
        assertEquals(listOf(c, group, d), hidden.slots(editor = true).map { it.id })
        assertEquals(listOf(c, d), initial.toggleHidden(group).slots().map { it.id })
        assertEquals(listOf(c, group, d), initial.toggleHidden(group).toggleHidden(group).slots().map { it.id })
        assertTrue(initial.slots(emptyList()).isEmpty())
        assertEquals(listOf(c, d), initial.slots(listOf(c, d)).map { it.id })
        assertEquals(listOf(c, b, d), initial.slots(listOf(c, b, d)).flatMap { it.rows })
        assertEquals(listOf(c, a, b, d), initial.slots().flatMap { it.rows })
    }

    @Test fun dedicatedRequestsRequireTheMountedViewerAndBothVisibilityLayers() {
        val owner = HomeLayoutStore.Owner("a", "p", Any(), Any())
        val store = HomeLayoutStore({ owner }, { initial.toggleHidden(group).encode() }) { _, _ -> }
        val mount = Any()
        val access = HomeLayoutAccess(store, owner, store.revision.value, setOf(c), mount)
        assertTrue(access.admits(mount, "p"))
        assertFalse(access.admits(Any(), "p"))
        assertFalse(access.admits(mount, "other"))
        assertFalse(access.visible(a))
        assertFalse(access.visible(b))
        assertFalse(access.visible(c))
        assertTrue(access.visible(d))
        assertTrue(access.save(HomeLayout()))
        assertFalse(access.admits(mount, "p"))
    }

    @Test fun pinAndMoveRespectSiblingsAndPreserveUnseenRows() {
        val moved = initial.move(listOf(c, group, d), group, -1)
        assertEquals(listOf(group, c, d), moved.slots().map { it.id })
        val nested = moved.move(listOf(a, b), b, -1)
        assertEquals(listOf(b, a), nested.slots().first().rows)
        assertEquals(listOf(a, b), nested.togglePin(a).slots().first().rows)
        val pinned = moved.togglePin(d)
        assertEquals(listOf(d, group, c), pinned.slots().map { it.id })
        assertEquals(pinned, pinned.move(listOf(d, group, c), group, -1))
        assertEquals(pinned, pinned.move(listOf(d, group, c), d, -1))
        assertEquals(listOf(group, c, d), pinned.togglePin(d).slots().map { it.id })
        val dynamic = moved.move(listOf(group, d), d, -1)
        assertTrue(dynamic.slots().any { it.id == c })
        assertEquals(listOf(d, group), dynamic.slots(listOf(a, b, d)).map { it.id })
    }

    @Test fun renameMoveBetweenFoldersAndRemoveNeverLoseRows() {
        val two = initial.group(other, "Shows", listOf(d)).assign(a, other)
        assertEquals(listOf(b), two.folders.single { it.id == group }.members)
        assertEquals(listOf(d, a), two.folders.single { it.id == other }.members)
        val renamed = two.rename(other, "  Family  ")
        assertEquals("Family", renamed.folders.single { it.id == other }.name)
        assertEquals(renamed, renamed.rename(other, "  "))
        assertEquals(renamed, renamed.rename(other, "https://secret.example/token"))
        assertEquals(renamed, renamed.rename(other, "x".repeat(300)))
        assertEquals(renamed, renamed.rename(other, "token=secret"))
        assertEquals(renamed, renamed.assign(a, "missing"))
        val released = renamed.assign(b, null).remove(other)
        assertTrue(released.folders.isEmpty())
        assertEquals(rows.toSet(), released.slots().flatMap { it.rows }.toSet())
        assertEquals(rows, HomeLayout().slots().flatMap { it.rows })
    }

    @Test fun groupingAgainIsIdempotentAndIncludesNewRows() {
        val grouped = initial.group(group, "Weekend", listOf(a, b, a))
        assertEquals(initial, grouped)
        val expanded = grouped.group(group, "Weekend", listOf(a, b, c))
        assertEquals(listOf(a, b, c), expanded.folders.single().members)
        assertEquals(expanded, expanded.group(other, "Empty", emptyList()))
        assertEquals(expanded, expanded.group(other, "Bad", listOf("raw-credential")))
    }

    @Test fun invalidAndExcessiveInputsFailClosed() {
        for (raw in listOf("", "null", "{{", "[]", "x".repeat(1_100_000), "[".repeat(100_000))) {
            assertEquals(HomeLayout(), HomeLayout.decode(raw))
        }
        val unsafe = JSONObject(initial.encode()).put("pinned", JSONArray(listOf("https://private.example/key")))
        assertEquals(HomeLayout(), HomeLayout.decode(unsafe.toString()))
        val tooMany = (1..(HomeLayout.MAX_ROWS + 1)).map { HomeLayout.rowKey("row$it") }
        assertEquals(initial, initial.group(other, "Large", tooMany))
        assertTrue(HomeLayout.decode(initial.encode()).folders.isNotEmpty())
    }

    @Test fun activeProfileOwnsEditsAndOldCallbacksCannotWriteEvenAfterReturning() {
        val storage = mutableMapOf<String, String>()
        var current = HomeLayoutStore.Owner("tenant", "same", Any(), Any())
        val store = HomeLayoutStore({ current }, storage::get) { key, value ->
            if (value == null) storage.remove(key) else storage[key] = value
        }
        val first = current
        assertTrue(store.save(first, initial))
        assertEquals(initial, store.read(first))
        current = HomeLayoutStore.Owner("tenant", "other", Any(), Any())
        assertEquals(HomeLayout(), store.read(current))
        assertEquals(HomeLayout(), store.read(first))
        assertFalse(store.save(first, HomeLayout()))
        current = HomeLayoutStore.Owner("other", "same", Any(), Any())
        assertEquals(HomeLayout(), store.read(current))
        current = HomeLayoutStore.Owner("tenant", "same", Any(), Any())
        assertEquals(initial, store.read(current))
        assertFalse(store.save(first, HomeLayout()))
        assertFalse(storage.keys.single().contains("tenant"))
        assertTrue(store.save(current, HomeLayout()))
        assertTrue(storage.isEmpty())
    }

    @Test fun preparedEditsCannotOverwriteNewerChoicesOrSurviveProfileDeletion() {
        val storage = mutableMapOf<String, String>()
        val owner = HomeLayoutStore.Owner("tenant", "same", Any(), Any())
        val store = HomeLayoutStore({ owner }, storage::get) { key, value ->
            if (value == null) storage.remove(key) else storage[key] = value
        }
        val pending = store.prepare(owner, initial, store.revision.value)
        val newer = initial.togglePin(group)
        assertTrue(store.save(owner, newer))
        assertFalse(pending())
        assertEquals(newer, store.read(owner))
        val delayed = store.prepare(owner, initial, store.revision.value)
        store.forget("tenant", "same")
        assertFalse(delayed())
        assertEquals(HomeLayout(), store.read(owner))
        assertTrue(storage.isEmpty())
    }

    @Test fun nativeScopeAndAccountIdentityAreMatchedOnlyInTheAuthenticatedNamespace() {
        val owner = HomeLayoutStore.Owner("AbC", "profile-A", Any(), Any())
        assertTrue(owner.admitsNative("account.abc", "profile-A"))
        assertFalse(owner.admitsNative("abc", "profile-A"))
        assertFalse(owner.admitsNative("account.abc", "profile-B"))
        assertFalse(owner.admitsNative("account.other", "profile-A"))
    }

    @Test fun bingeCatRecognitionUsesOnlyTheOfficialTransport() {
        val urls = listOf("https://bingecat.com/stremio/cfg/manifest.json", "https://BINGECAT.COM:443/stremio/cfg")
        urls.forEach { assertTrue(it, HomeCatalogueSource.isBingeCat(it)) }
        listOf("http://bingecat.com/stremio/a", "https://evil.bingecat.com/stremio/cfg", "https://bingecat.com.evil.test/stremio/a",
            "https://user@bingecat.com/stremio/a", "https://bingecat.com:8080/stremio/a", "https://bingecat.com/other/path",
            "https://other.test/?domain=bingecat.com", "https://bingecat.com/stremio/../outside",
            "https://bingecat.com/stremio/%2e%2e", "https://bingecat.com/stremio/a%2Fb",
            "https://bingecat.com/stremio/key?tracking=bad", "https://bingecat.com/stremio/%63onfigure",
            "https://bingecat.com/stremio/", "https://bingecat.com/stremio/configure",
            "https://bingecat.com/stremio/cfg/foreign.json", "bad").forEach {
            assertFalse(it, HomeCatalogueSource.isBingeCat(it))
        }
    }

    @Test fun searchAndBrowseAreClassifiedPerCatalogue() {
        val rows = """[{"id":"normal","type":"series","name":"Popular"},
            {"id":"both","type":"movie","extra":[{"name":"search"}]},
            {"id":"search","type":"movie","extra":[{"name":"search","isRequired":true}]},
            {"id":"legacy","type":"movie","extraRequired":["search"]},
            {"id":"genre","type":"series","extraRequired":["genre"]},
            {"id":"bad","type":"movie","extra":"oops"},
            {"id":{},"type":"movie"},null]"""
        val parsed = HomeCatalogueSource.parse("""{"manifest":{"name":"Demo","catalogs":$rows}}""")
        assertEquals(listOf("normal", "both"), parsed.browse.map { it.id })
        assertEquals(2, parsed.searchOnly)
        assertEquals(listOf("both", "search", "legacy"), parsed.search.map { it.id })
        assertTrue(HomeCatalogueSource.parse("broken").browse.isEmpty())
        assertTrue(HomeCatalogueSource.parse("x".repeat(5_000_000)).browse.isEmpty())
        assertThrows(CancellationException::class.java) {
            HomeCatalogueSource.parse("""{"manifest":{"catalogs":$rows}}""") { throw CancellationException() }
        }
    }
}
