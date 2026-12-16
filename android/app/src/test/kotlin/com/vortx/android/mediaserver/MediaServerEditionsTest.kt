package com.vortx.android.mediaserver

import com.vortx.android.engine.StreamRanking
import com.vortx.android.model.Playable
import com.vortx.android.player.atSourceSwitchPosition
import com.vortx.android.sources.SourceLimits
import com.vortx.android.sources.SourceMeasure
import com.vortx.android.sources.SourceRule
import java.util.UUID
import kotlin.random.Random
import kotlinx.coroutines.runBlocking
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class MediaServerEditionsTest {
    private val base = "https://server.invalid/library-prefix"
    private val secret = "private-credential"
    private val config = MediaServerConfig(MediaServerKind.JELLYFIN, base, secret, "user",
        UUID.randomUUID(), "Server", listOf(base))
    private var response = ""
    private val requests = mutableListOf<Request>()
    private val calls = MediaServerHttp.client.newBuilder().dns(object : okhttp3.Dns {
        override fun lookup(hostname: String) = error("No DNS in fixtures")
    }).addInterceptor { chain ->
        val request = chain.request()
        requests += request
        Response.Builder().request(request).protocol(Protocol.HTTP_1_1).code(200).message("fixture")
            .body(response.toResponseBody()).build()
    }.build()
    private val http = MediaServerHttp(calls)

    private fun cut(id: String) = JSONObject().put("Id", id).put("Container", "mkv")
        .put("Name", "Director's cut").put("Path", "/home/hidden/movie.mkv?api_key=$secret")
        .put("Size", 8000000000L).put("Bitrate", 40000000).put("RunTimeTicks", 72000000000L)
        .put("MediaStreams", JSONArray().put(JSONObject().put("Type", "Video")
            .put("Width", 1920).put("Height", 800).put("VideoRange", "HDR")
            .put("VideoRangeType", "HLG").put("Profile", "Main 10")))

    private fun item(cuts: List<JSONObject>) = JSONObject().put("Id", "main").put("Name", "Film")
        .put("Type", "Movie").put("ProviderIds", JSONObject().put("Imdb", "tt123"))
        .put("CanDownload", true).put("Etag", "revision").put("PartCount", 1)
        .put("MediaSources", JSONArray(cuts))

    private fun present(vararg items: JSONObject) {
        response = JSONObject().put("Items", JSONArray(items.toList())).toString()
    }

    private fun play(link: MediaServerConfig, hit: MediaServerHit): Request {
        val selection = MediaServerSelection(link, hit, { true }, {}, calls)
        val source = selection.row.copy(nativePlaybackToken = "native")
        assertNull(source.url)
        for (text in listOf(source.toString(), hit.toString(), source.id, source.title, source.description.orEmpty())) {
            assertFalse(text.contains(secret) || text.contains(base) || text.contains("/home/"))
        }
        val playable = selection.resolve(source) { true }
        assertFalse(playable.url.contains(secret) || playable.url.contains(base))
        val reader = playable.playbackLease as MediaServerPlayback
        reader.use { it.open(playable.url, 0L, -1L).close() }
        return requests.last()
    }

    @Test fun fractionalMillisecondsSurviveEditionGroupingAtTheRateBoundary() = runBlocking {
        val provider = JellyfinProvider(config, http)
        val rule = SourceRule(SourceMeasure.RATE, "movie", 1080)
        val ceiling = SourceLimits.EMPTY.change(rule, false, 8)
        val floor = SourceLimits.EMPTY.change(rule, true, 8)
        for (bytes in listOf(1_000_000_001L, 1_000_000_500L, 1_000_000_501L)) {
            val selected = cut("selected").put("Size", bytes).put("RunTimeTicks", 10_000_005_000L)
            selected.getJSONArray("MediaStreams").getJSONObject(0).put("Height", 1080)
            present(item(listOf(selected)))
            val hits = provider.editionsByImdb("tt123", null, null)
            assertEquals(1_000_000L, hits.single().durationMs)
            val row = MediaServerRepository.buildGroups(hits).single().streams.single()
            assertEquals(bytes <= 1_000_000_500L, ceiling.admits(row, 0L))
            assertEquals(bytes >= 1_000_000_500L, floor.admits(row, 0L))
        }
    }

    @Test fun jellyfinAndEmbyKeepExactCutWhenSourcesShuffle() = runBlocking {
        for (kind in listOf(MediaServerKind.JELLYFIN, MediaServerKind.EMBY)) {
            val linked = config.copy(kind = kind)
            val provider = JellyfinProvider(linked, http)
            val cuts = listOf(cut("other"), cut("selected"), cut("extra"))
            val expected = mutableMapOf<String, String>()
            repeat(100) { seed ->
                present(item(cuts.shuffled(Random(seed))))
                val hits = provider.editionsByImdb("tt123", null, null)
                val rows = MediaServerRepository.buildGroups(hits).single().streams
                assertEquals(3, rows.distinctBy { it.id }.size)
                assertEquals(3, rows.distinctBy { it.title }.size)
                for ((hit, row) in hits.zip(rows)) {
                    val id = requireNotNull(hit.mediaSourceId)
                    assertEquals(expected.getOrPut(id) { row.id }, row.id)
                    assertFalse(row.id.contains(id))
                    assertEquals(1080, StreamRanking.knownResolution(row))
                    assertEquals(1920, hit.width)
                    assertEquals(800, hit.height)
                    assertEquals("HLG", hit.videoRange)
                    assertEquals("Main 10", hit.videoProfile)
                    assertEquals(40000000L, hit.bitrate)
                    assertEquals(7200000L, hit.durationMs)
                    assertTrue(row.title.contains("Director's cut"))
                }
                val chosen = hits.single { it.mediaSourceId == "selected" }
                assertNull(original(linked, chosen))
                if (seed == 0) {
                    val request = play(linked, chosen)
                    assertEquals("selected", request.url.queryParameter("mediaSourceId"))
                    assertEquals("/library-prefix/Videos/main/stream", request.url.encodedPath)
                    assertEquals(if (kind == MediaServerKind.EMBY) secret else null, request.url.queryParameter("api_key"))
                    assertNull(provider.findByImdb("tt123", null, null))
                }
            }
        }
    }

    private fun original(linked: MediaServerConfig, hit: MediaServerHit): MediaServerOriginal? {
        val held = MediaServerSelection(linked, hit, { true }, {})
        return held.originalDownload(held.row.copy(nativePlaybackToken = "native")) { true }
    }

    @Test fun exactOriginalRequiresPermissionSizeSingleSourceAndFreshSelection() = runBlocking {
        val provider = JellyfinProvider(config, http)
        val primary = item(listOf(cut("main")))
        present(primary)
        val hit = requireNotNull(provider.findByImdb("tt123", null, null))
        assertEquals("revision", hit.itemVersion)
        assertEquals(8000000000L, hit.sizeBytes)
        var current = true
        val selection = MediaServerSelection(config, hit, { current }, {})
        val bound = selection.row.copy(nativePlaybackToken = "native")
        val proof = requireNotNull(selection.originalDownload(bound) { true })
        assertEquals(bound.id, proof.rowId)
        assertTrue(proof.current())
        assertNull(selection.originalDownload(bound.copy(title = "changed")) { true })
        assertNull(selection.originalDownload(bound) { false })
        current = false
        assertFalse(proof.current())
        assertNull(selection.originalDownload(bound) { true })
        assertThrows(IllegalStateException::class.java) { selection.resolve(bound) { true } }
        for (permission in listOf(null, false, "true", 1)) {
            present(primary.put("CanDownload", permission))
            val denied = requireNotNull(provider.findByImdb("tt123", null, null))
            assertNull(original(config, denied))
        }
        for (size in listOf(-1L, 0L, "9223372036854775808", 3.5, JSONObject.NULL)) {
            present(item(listOf(cut("main").put("Size", size))))
            val invalid = requireNotNull(provider.findByImdb("tt123", null, null))
            assertNull(invalid.sizeBytes)
            assertNull(original(config, invalid))
        }
        present(item(listOf(cut("main"), cut("other").put("SupportsDirectPlay", false))))
        assertNull(original(config, requireNotNull(provider.findByImdb("tt123", null, null))))
    }

    @Test fun downloadOfferKeepsTheChosenJellyfinVersionItem() = runBlocking {
        val ids = listOf("a".repeat(32), "b".repeat(32))
        val linked = config.copy(userId = "c".repeat(32))
        present(item(ids.map(::cut)).put("Id", ids.first()))
        val second = JellyfinProvider(linked, http).editionsByImdb("tt123", null, null)
            .single { it.mediaSourceId == ids.last() }
        val offer = requireNotNull(original(linked, second))
        assertEquals(ids.last(), offer.hit.mediaSourceId)
        assertNull(original(linked, second.copy(canDownload = false)))
        assertNull(original(linked, second.copy(streamUrl = second.streamUrl.replace(ids.last(), ids.first()))))
        assertNull(original(linked, second.copy(durationTicks = null)))
    }

    @Test fun embyOfferNeedsAnIndependentGrantAndAnUnambiguousItem() = runBlocking {
        val linked = config.copy(kind = MediaServerKind.EMBY, userId = "c".repeat(32))
        present(item(listOf(cut("77"))).put("Id", "77"))
        val selected = JellyfinProvider(linked, http).editionsByImdb("tt123", null, null).single()
        assertNotNull(original(linked, selected))
        assertEquals("revision", selected.itemVersion)
        assertNull(original(linked, selected.copy(mediaSourceCount = 2)))
        assertNull(original(linked, selected.copy(canDownload = null)))
        assertNull(original(linked, selected.copy(itemVersion = null)))
    }

    @Test fun plexOfferBindsOnlyTheChosenPartPendingDownloadAuthorization() = runBlocking {
        val linked = config.copy(kind = MediaServerKind.PLEX)
        plex(listOf(movie("1", listOf(media(51, 101), media(52, 102).put("container", "mkv")))))
        val selected = PlexProvider(linked, "fixture", http).editionsByImdb("tt123", null, null)
            .single { it.partId == "102" }
        assertNull(selected.canDownload)
        assertNotNull(original(linked, selected))
        assertNull(original(linked, selected.copy(partId = "101")))
        assertNull(original(linked, selected.copy(streamUrl = selected.streamUrl.replace(base, "https://foreign.invalid"))))
        assertNull(original(linked, selected.copy(streamUrl = selected.streamUrl + "&download=1")))
        assertNull(original(linked, selected.copy(canDownload = false)))
    }

    @Test fun plexDiscoveryRefusalSurvivesEvenWhenALaterResponseOmitsTheFlag() = runBlocking {
        val linked = config.copy(kind = MediaServerKind.PLEX)
        val provider = PlexProvider(linked, "fixture", http)
        for (level in 0..2) {
            val version = media(52, 102).put("container", "mkv")
            val item = movie("1", listOf(version))
            listOf(item, version, version.getJSONArray("Part").getJSONObject(0))[level].put("canDownload", false)
            plex(listOf(item))
            val hit = provider.editionsByImdb("tt123", null, null).single()
            assertEquals(false, hit.canDownload)
            assertNull(original(linked, hit))
            assertEquals("102", hit.partId)
        }
    }

    @Test fun invalidOrDuplicateEditionsNeverBecomeAnImplicitFirstFile() = runBlocking {
        val provider = JellyfinProvider(config, http)
        val lone = listOf(cut("single"))
        for (invalid in listOf(item(lone).put("PartCount", 3), item(lone).put("PartCount", "bad"),
            item(lone).put("AdditionalParts", JSONArray().put("another")),
            item(lone).put("AdditionalPartCount", 1), item(lone).put("PlayAccess", "None"),
            item(listOf(cut(""))), item(listOf(cut("same"), cut("same"))),
            item(listOf(cut("cut").put("SupportsDirectPlay", false))),
            item(listOf(cut("cut").put("RequiresOpening", true))),
            item(listOf(cut("cut").put("PartCount", 2))),
            item(listOf(cut("cut").put("IsRemote", true).put("SupportsDirectPlay", false))))) {
            present(invalid)
            assertTrue(provider.editionsByImdb("tt123", null, null) { error("Unsafe title fallback") }.isEmpty())
        }
        present(item(listOf(cut("cut").put("Name", "https://private.invalid/?ApiKey=$secret")
            .put("Container", secret).put("MediaStreams", JSONArray()))))
        val single = requireNotNull(provider.findByImdb("tt123", null, null))
        assertNull(single.resolution)
        assertFalse(MediaServerRepository.synthetic(single).toString().contains(secret))
        assertNull(original(config, single))
        assertTrue(MediaServerSelection(config, single, { true }, {}).requiresEditionResume)
        present(item(lone).put("ProductionYear", 2024))
        assertNull(provider.findByTitle("Wrong", 2024, null, null))
        assertNull(provider.findByTitle("Film", 2025, null, null))
    }

    @Test fun exactSeriesEpisodeKeepsItsOwnVersionsAndRejectsOtherSeasons() = runBlocking {
        val show = item(emptyList()).put("Type", "Series").put("Id", "show")
        val episode = item(listOf(cut("theatre"), cut("extended"))).put("Type", "Episode")
            .put("ParentIndexNumber", 2).put("IndexNumber", 3).put("Id", "correct")
        val wrong = item(listOf(cut("other"))).put("Type", "Episode")
            .put("ParentIndexNumber", 1).put("IndexNumber", 3).put("Id", "wrong")
        present(wrong, show, episode)
        val hits = JellyfinProvider(config, http).editionsByImdb("tt123", 2, 3)
        assertEquals(setOf("theatre", "extended"), hits.map { it.mediaSourceId }.toSet())
        assertTrue(hits.all { it.itemId == "correct" && it.type == "episode" })
        val selected = hits.first()
        val selection = MediaServerSelection(config, selected, { true }, {})
        val sibling = MediaServerRepository.synthetic(hits.last()).copy(nativePlaybackToken = "native")
        assertThrows(IllegalStateException::class.java) { selection.resolve(sibling) { true } }
        Unit
    }

    @Test fun fallbackCannotOverrideContradictoryProviderIdsOrTruncateEpisodeNumbers() = runBlocking {
        val jf = JellyfinProvider(config, http)
        val other = item(listOf(cut("main"))).put("ProductionYear", 2024)
            .put("ProviderIds", JSONObject().put("Imdb", "tt999"))
        present(other)
        assertTrue(jf.editionsByImdb("tt123", null, null) {
            jf.editionsByTitle("Film", 2024, null, null, "tt123")
        }.isEmpty())
        other.remove("ProviderIds")
        present(other)
        assertEquals(1, jf.editionsByTitle("Film", 2024, null, null, "tt123").size)
        val plexProvider = PlexProvider(config.copy(kind = MediaServerKind.PLEX), "fixture", http)
        val mismatch = movie("1", listOf(media(1, 555))).put("year", 2024)
        plex(listOf(mismatch))
        assertTrue(plexProvider.editionsByImdb("tt999", null, null) {
            plexProvider.editionsByTitle("Film", 2024, null, null, "tt999")
        }.isEmpty())
        mismatch.remove("Guid")
        plex(listOf(mismatch))
        assertEquals(1, plexProvider.editionsByTitle("Film", 2024, null, null, "tt999").size)

        val show = item(emptyList()).put("Type", "Series").put("Id", "show")
        val plexShow = movie("2", emptyList()).put("type", "show")
        for ((season, number) in listOf(2.1 to 3, 2 to 3.5, "bad" to 3, 4294967298L to 3)) {
            present(show, other.put("Type", "Episode").put("ParentIndexNumber", season).put("IndexNumber", number))
            assertTrue(jf.editionsByImdb("tt123", 2, 3).isEmpty())
            plex(listOf(plexShow, mismatch.put("type", "episode").put("parentIndex", season).put("index", number)))
            assertTrue(plexProvider.editionsByImdb("tt123", 2, 3).isEmpty())
        }
    }

    @Test fun offsetOnlyTransfersToTheSameServerEdition() = runBlocking {
        present(item(listOf(cut("first"), cut("second"))))
        val editions = JellyfinProvider(config, http).editionsByImdb("tt123", null, null)
        fun resolved(hit: MediaServerHit): Playable {
            val selected = MediaServerSelection(config, hit, { true }, {}, calls)
            return selected.resolve(selected.row.copy(nativePlaybackToken = "native")) { true }
        }
        val hit = editions.first()
        val digest = requireNotNull(MediaServerSelection(config, hit, { true }, {}).editionDigest)
        assertTrue(Regex("[0-9a-f]{64}").matches(digest))
        assertNotEquals(digest, MediaServerSelection(config.copy(userId = "changed"), hit, { true }, {}).editionDigest)
        assertNull(MediaServerSelection(config.copy(userId = ""), hit, { true }, {}).editionDigest)
        assertNull(MediaServerSelection(config, hit.copy(sizeBytes = null), { true }, {}).editionDigest)
        val first = resolved(hit)
        val second = resolved(editions.last())
        val retry = resolved(editions.first())
        val direct = Playable("https://other.invalid/movie", "Film")
        try {
            assertEquals(0L, second.atSourceSwitchPosition(2580000, first).startPositionMs)
            assertEquals(0L, direct.atSourceSwitchPosition(2580000, first).startPositionMs)
            assertEquals(0L, first.atSourceSwitchPosition(2580000, direct).startPositionMs)
            assertEquals(2580000L, retry.atSourceSwitchPosition(2580000, first).startPositionMs)
            for (changed in listOf(hit.copy(itemVersion = "changed"), hit.copy(sizeBytes = 123),
                hit.copy(durationMs = 6000), hit.copy(durationMs = null))) {
                val replaced = resolved(changed)
                assertEquals(0L, replaced.atSourceSwitchPosition(2580000, first).startPositionMs)
                replaced.playbackLease?.close()
            }
        } finally {
            listOf(first, second, retry).forEach { it.playbackLease?.close() }
        }
    }

    private fun media(id: Int, part: Int) = JSONObject().put("id", id).put("width", 3840)
        .put("height", 1600).put("bitrate", 64000).put("duration", 7200000)
        .put("Part", JSONArray().put(JSONObject().put("id", part).put("file", "/home/edition.mkv")
            .put("key", "/library/parts/$part/1700000000/file.mkv").put("size", 55555555)))

    private fun movie(id: String, cuts: List<JSONObject>) = JSONObject().put("ratingKey", id)
        .put("type", "movie").put("title", "Film").put("editionTitle", "Theatrical")
        .put("Guid", JSONArray().put(JSONObject().put("id", "imdb://tt123"))).put("Media", JSONArray(cuts))

    private fun plex(items: List<JSONObject>) {
        response = JSONObject().put("MediaContainer", JSONObject().put("Metadata", JSONArray(items))).toString()
    }

    @Test fun plexBindsEachMediaToItsOnlyPartAcrossReorderedCutsAndItems() = runBlocking {
        val linked = config.copy(kind = MediaServerKind.PLEX)
        val provider = PlexProvider(linked, "fixture", http)
        var prior: Map<String?, String>? = null
        repeat(100) { seed ->
            val encodes = listOf(media(51, 101), media(52, 102)).shuffled(Random(seed))
            plex(listOf(movie("1", encodes), movie("2", listOf(media(53, 103)))).shuffled(Random(seed + 10)))
            val hits = provider.editionsByImdb("tt123", null, null)
            val rows = hits.associate { it.partId to MediaServerRepository.synthetic(it).id }
            assertEquals(3, rows.values.distinct().size)
            if (prior != null) assertEquals(prior, rows)
            prior = rows
            val selected = hits.single { it.editionId == "52" }
            assertEquals("102", selected.partId)
            assertEquals(2160, selected.resolution)
            assertEquals(64000000L, selected.bitrate)
            assertTrue(MediaServerRepository.synthetic(selected).title.contains("Theatrical"))
            assertNull(selected.canDownload)
            if (seed == 0) {
                val request = play(linked, selected)
                assertEquals("/library-prefix/library/parts/102/1700000000/file.mkv", request.url.encodedPath)
                assertEquals(secret, request.url.queryParameter("X-Plex-Token"))
                val forged = MediaServerSelection(linked, selected.copy(partId = "103"), { true }, {})
                assertThrows(IllegalStateException::class.java) {
                    forged.resolve(forged.row.copy(nativePlaybackToken = "forged")) { true }
                }
            }
        }
    }

    @Test fun plexRejectsAmbiguousMissingOrIncompleteVersionsWithoutLosingSafeSiblings() = runBlocking {
        val linked = config.copy(kind = MediaServerKind.PLEX)
        val provider = PlexProvider(linked, "fixture", http)
        val split = media(1, 111).apply {
            getJSONArray("Part").put(JSONObject.NULL).put(media(2, 222).getJSONArray("Part").get(0))
        }
        val missing = media(3, 333).apply { getJSONArray("Part").getJSONObject(0).remove("id") }
        val unknown = media(4, 444).apply { remove("id") }
        val malicious = listOf("/library/parts/999/file.mkv", "/library/parts/555/../file.mkv",
            "//other.invalid/file", "/library/parts/555/file.mkv?fake=1").mapIndexed { index, path ->
            media(7 + index, 555).apply { getJSONArray("Part").getJSONObject(0).put("key", path) }
        }
        val valid = media(6, 666).put("bitrate", Long.MAX_VALUE)
        val denied = media(20, 222).apply { getJSONArray("Part").getJSONObject(0).put("accessible", 0) }
        plex(listOf(movie("1", malicious + listOf(valid, split, missing, unknown, denied,
            media(21, 333).put("partCount", 2), media(5, 777), media(5, 888)))))
        val only = provider.editionsByImdb("tt123", null, null).single()
        assertEquals("666", only.partId)
        assertNull(only.bitrate)
        assertTrue(MediaServerSelection(linked, only, { true }, {}).requiresEditionResume)
        assertNull(original(linked, only))
    }
}
