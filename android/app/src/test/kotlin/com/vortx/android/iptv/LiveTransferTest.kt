package com.vortx.android.iptv

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class LiveTransferTest {
    private val a = LiveShelfFixture.a
    private val b = LiveShelfFixture.b
    private val owner = LiveShelfFixture.owner
    private val providers = listOf(a, b).map { LiveShelfFixture.provider(it) }
    private val rows = listOf(a, b).map {
        LiveShelfFixture.row(it, "tv", LiveShelfFixture.item("1", "tv", "Private station"),
            LiveShelfFixture.item("2", "tv", "Private title"))
    }
    private val original = LiveStationBoard(rows)
    private val first = original.channels[0]
    private val second = original.channels[1]
    private val source = guideDigest(a)
    private val group = LiveCustomGroup(guideDigest("personal"), "Private group", follow = original.rows.first().id)
    private val layout = LiveChannelLayout(customGroups = listOf(group), hiddenChannels = setOf(second.stationKey))
    private val edited = LiveStationBoard(rows, mapOf(source to layout))
    private val code = "eeb36b336894e59f673088522bedaf2b1c3289f1c6041d7107fdcaf46978727e"
    private val playlist = "0964dc18e7a325099ee8735ef96a1ba77011cc4e5997b9301035d797ea6cad7f"
    private val wire = """{"format":"vortx.live.1","favourites":["$code"],"groups":[{"source":"$playlist","members":["$code"]}]}"""
    private fun transfer(board: LiveStationBoard = original, installed: List<com.vortx.android.model.InstalledAddon> = providers) =
        LiveTransfer(board, LiveBackupIndex(rows, board, installed))

    @Test fun onlyExactVisibleStationsAndCustomMembershipsCrossTheBoundary() {
        val output = requireNotNull(transfer(edited).export(listOf(first.key, second.key, "tv|1", "unknown")))
        val saved = JSONObject(output)
        assertEquals("vortx.live.1", saved.getString("format"))
        assertEquals(JSONArray(listOf(code)).toString(), saved.getJSONArray("favourites").toString())
        val groups = saved.getJSONArray("groups")
        assertEquals(1, groups.length())
        assertEquals(playlist, groups.getJSONObject(0).getString("source"))
        assertEquals(saved.getJSONArray("favourites").toString(), groups.getJSONObject(0).getJSONArray("members").toString())
        assertFalse(output.contains(Regex("(?i)https|manifest|private|secret|station|personal|history|viewer|slot")))
        assertFalse(first.stationKey in output || source in output)
        assertNull(transfer(original).export(listOf("tv|1", "unknown")))
        assertNull(transfer(edited, providers.drop(1)).export(listOf(first.key)))
        assertNull(transfer(edited, providers + providers.first()).export(listOf(first.key)))
        val hidden = LiveStationBoard(rows, mapOf(source to layout.toggleGroup(group.id)))
        assertNull(transfer(hidden).export(emptyList()))
        val locks = LiveLockRules().withPlaylist(source, LivePlaylistLocks().toggleChannel(first))
        val gated = LiveStationBoard(rows, mapOf(source to layout), false, locks)
        assertNull(transfer(gated).export(listOf(first.key, second.key)))
    }

    @Test fun previewShowsMissesAndMergesOnceWithoutChangingOtherLocalDataOrCopyingNames() {
        val storage = LiveShelfFixture.Storage()
        val prefs = LiveTVPreferences(storage, owner.profileId, 0) { "viewer" }
        prefs.toggleFavourite(second.key)
        prefs.recordOpened(second.key)
        val state = prefs.state.value
        val payload = JSONObject(wire)
        payload.getJSONArray("favourites").put("c".repeat(64))
        val text = payload.toString()
        val before = storage.saved.toMap()
        val preview = requireNotNull(transfer().preview(text, state.favourites, "Imported"))
        assertEquals(1, preview.missing)
        assertEquals(listOf(first.key), preview.matched.map { it.key })
        assertEquals(1, preview.addedFavourites)
        assertEquals(1, preview.addedGroups)
        assertEquals(before, storage.saved)
        assertFalse(prefs.mergeLiveTransfer(state, owner, preview) { false })
        storage.fail = true
        assertFalse(prefs.mergeLiveTransfer(state, owner, preview) { true })
        assertEquals(before, storage.saved)
        storage.fail = false
        assertTrue(prefs.mergeLiveTransfer(state, owner, preview) { true })
        assertFalse(prefs.mergeLiveTransfer(state, owner, preview) { true })
        val updated = prefs.state.value
        assertEquals(listOf(second.key, first.key), updated.favourites)
        assertEquals(state.recents, updated.recents)
        val fresh = requireNotNull(prefs.stationBoard(rows, updated, owner) { true })
        val added = fresh.layouts.getValue(source).customGroups.single()
        assertEquals(listOf(first.stationKey), added.members)
        assertNull(added.follow)
        assertEquals("Imported 1", added.title)
        val repeated = requireNotNull(transfer(fresh).preview(text, updated.favourites, "Imported"))
        assertFalse(repeated.canMerge)
        assertEquals(0, repeated.addedGroups)
        assertTrue(storage.saved.values.none { "Private" in it || "manifest" in it || "https://" in it })
    }

    @Test fun malformedOversizedAndCrossProviderGroupPayloadsAreRejected() {
        val port = transfer()
        val malformed = listOf("", " ".repeat(65_537), "[".repeat(50_000), wire + " trailing", wire + wire,
            wire.replace("vortx.live.1", "vortx.live.2"), wire.replace("{", """{"extra":"private","""),
            wire.replace("{", """{"format":"vortx.live.1","""), wire.replace(code, "https://private"),
            wire.replace(code, code.uppercase()), wire.replace(playlist, guideDigest("vortx.live.1\u0000$b")),
            wire.replace(code, """$code","$code"""), wire.replace("members", "title"),
            wire.replace("""["$code"]""", "[]"), wire.replace("favourites", "history"))
        for ((i, text) in malformed.withIndex()) assertNull("Rejected sample $i", port.preview(text, emptyList(), "Imported"))
        val unknown = requireNotNull(port.preview(wire.replace(code, "b".repeat(64)), emptyList(), "Imported"))
        assertFalse(unknown.canMerge)
        assertTrue(unknown.matched.isEmpty())
        val full = List(500) { "station." + guideDigest("old $it") }
        assertNull(port.preview(wire, full, "Imported"))
    }

    @Test fun aRepeatedStationIdWithConflictingLabelsCannotBeTransferred() {
        val initial = LiveShelfFixture.item("1", "tv", "North")
        val firstRow = LiveShelfFixture.row(a, "tv", initial)
        for (name in listOf("North", "Unrelated")) {
            val next = LiveShelfFixture.item("1", "tv", name)
            val nextRow = LiveShelfFixture.row(a, "tv", next)
            val merged = firstRow.copy(items = com.vortx.android.home.mergeHomePreviews(firstRow.items, nextRow.items))
            for (row in listOf(merged, LiveShelfFixture.row(a, "tv", initial, next))) {
                val rows = listOf(row)
                val board = LiveStationBoard(rows)
                val port = LiveTransfer(board, LiveBackupIndex(rows, board, providers))
                assertEquals(name == "North", port.export(listOf(first.key)) != null)
                assertEquals(name == "North", port.preview(wire, emptyList(), "Imported")?.canMerge == true)
            }
        }
    }

    @Test fun providerRestrictionsAndLateRevocationsSuppressBothImportAndExport() {
        fun station() = LiveShelfFixture.item("1", "tv")
        for ((key, value) in listOf("private" to true, "visible" to false, "allowPlayback" to false,
            "rights" to JSONObject().put("playbackAllowed", false), "hidden" to true,
            "regionBlocked" to true, "available" to false, "sensitive" to true, "adult" to true)) {
            val denied = station().put(key, value)
            val first = LiveShelfFixture.row(a, "tv", station())
            val revoked = LiveShelfFixture.row(a, "tv", denied)
            val paged = first.copy(items = com.vortx.android.home.mergeHomePreviews(first.items, revoked.items))
            for (row in listOf(revoked, paged, LiveShelfFixture.row(a, "tv", denied, station()))) {
                val rows = listOf(row)
                val board = LiveStationBoard(rows)
                val port = LiveTransfer(board, LiveBackupIndex(rows, board, providers))
                assertNull(key, port.export(board.channels.map { it.key }))
                assertFalse(key, requireNotNull(port.preview(wire, emptyList(), "Imported")).canMerge)
            }
        }
    }

    @Test fun localFilesAreBoundedExactAndRevocable() {
        fun read(size: Long, bytes: ByteArray = wire.toByteArray(), current: () -> Boolean = { true }) =
            readLiveTransferText(bytes.inputStream(), size, current)
        val size = wire.length.toLong()
        assertEquals(wire, read(size))
        assertNull(read(size - 1))
        assertNull(read(size + 1))
        assertNull(read(0))
        assertNull(read(-1))
        assertNull(read(65_537))
        assertNull(read(1, byteArrayOf(-1)))
        var reads = 0
        assertNull(read(size) { ++reads < 2 })
    }

    @Test fun previewsCannotCommitAfterAccountLayoutOrFavouriteChanges() {
        var account = "viewer"
        val prefs = LiveTVPreferences(LiveShelfFixture.Storage(), owner.profileId, 0) { account }
        val state = prefs.state.value
        val preview = requireNotNull(transfer().preview(wire, emptyList(), "Imported"))
        account = "different"
        assertFalse(prefs.mergeLiveTransfer(state, owner, preview) { true })
        account = "viewer"
        prefs.toggleFavourite(second.key)
        assertFalse(prefs.mergeLiveTransfer(state, owner, preview) { true })
        val fresh = prefs.state.value
        val again = requireNotNull(transfer().preview(wire, fresh.favourites, "Imported"))
        assertTrue(prefs.saveChannelLayout(fresh, owner, source, layout) { true })
        assertFalse(prefs.mergeLiveTransfer(fresh, owner, again) { true })
        prefs.bind("other")
        assertFalse(prefs.mergeLiveTransfer(state, owner, preview) { true })
    }
}
