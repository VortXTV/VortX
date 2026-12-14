package com.vortx.android.party

import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.StreamSource
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class WatchPartyLobbyTest {
    private val title = requireNotNull(WatchPartyWire.titleToken("tt1234567:2:3"))
    private val selection = WatchPartyWire.Selection("series", "tt1234567", "The Test", "A guest joins midway.",
        "/abc-123.jpg", 2, 3)
    private val chosen = WatchPartyWire.Control("select", title, 0, selection)
    private val series = MetaDetail("tt1234567", MediaType.SERIES, "The Test",
        poster = "https://image.tmdb.org/t/p/w500/abc-123.jpg", description = "A guest\njoins midway.",
        videos = listOf(Episode("tt1234567:2:3", "Episode", 2, 3)))

    @Test fun independentNodeAndAppleSelectionFixtureOpensAtOnlyItsOwnSequence() {
        val packet = "AAECAwQFBgcICQoLPCC3eLGMrXWve7X41IUdDvf0qxadHjsVWS6BpydLLcFrX5y414d+yxvMEN/xs39/nx8Cwz2k8r9L9nVfYYKqm5sRlzeR/GQ3RXaGTJ/gfYFM46YMOxBxUs3RvL8dnNzuv5E2iIZ7szjqZU7Xak8DDN8VC86Q5wm4JJt196CSGj+JYTTzguDpfyqVIdVRv274FKCLUBVF9jn4fcRVlaSMnOX++2LLxe4/hwSon6z0ptHyp6RRq8Ya2BK+uelT6ZWDfD/+n3//7OsYN7GFl3Drt88UiBEfLJiCFPDpqC9qtchvAbHfj1NsQTdlgjvIbMXHhD6i0Hu2jFz9aJeecB4="
        val key = ByteArray(32) { it.toByte() }
        assertEquals(chosen, WatchPartyWire.open(packet, key, "G".repeat(24), 1, 7))
        assertThrows(Exception::class.java) { WatchPartyWire.open(packet, key, "G".repeat(24), 1, 8) }
        assertFalse(chosen.toString().contains("The Test"))
        assertFalse(selection.toString().contains("tt1234567"))
    }

    @Test fun exactEncryptedShapeAndStrictFieldTypesEvenOnAndroid() {
        val key = WatchPartyWire.roomKey()
        val match = "A".repeat(43)
        for (command in listOf(WatchPartyWire.browse, chosen, chosen.copy(action = "pause", positionMs = 9000,
            selection = selection.copy(match = match)))) {
            val encrypted = WatchPartyWire.seal(command, key, SessionValues.generation, 1, 2)
            assertEquals(command, WatchPartyWire.open(encrypted, key, SessionValues.generation, 1, 2))
        }
        val invalid = listOf(chosen.copy(positionMs = 10), chosen.copy(selection = null),
            WatchPartyWire.browse.copy(selection = selection), WatchPartyWire.browse.copy(action = "play"),
            chosen.copy(mediaId = "not-a-title"), chosen.copy(selection = selection.copy(episode = 100000)),
            chosen.copy(selection = selection.copy(poster = "https://bad.invalid/file.jpg")),
            chosen.copy(selection = selection.copy(match = "T".repeat(43))))
        for (command in invalid) assertThrows(Exception::class.java) {
            WatchPartyWire.seal(command, key, SessionValues.generation, 1, 2)
        }
        for (bad in listOf("https://bad.invalid", "www.example.net", "token=hidden", "Bearer abc",
            "authKey=fixture", "access_token=fixture", "refresh_token=fixture", "clientSecret: test",
            "sessionKey=fixture", "authorization=fixture", listOf("eyJ" + "x".repeat(12), "y".repeat(12), "z".repeat(12)).joinToString("."), "[a](evil)",
            "abc\u202e", "a\u2067", "\na", "**hello**", "a\u0000b", "😃".repeat(61))) {
            assertFalse(selection.copy(title = bad).valid())
        }
        for ((name, value) in listOf("episode" to "1", "season" to 2.0, "extra" to 1, "match" to JSONObject.NULL)) {
            assertThrows(Exception::class.java) { WatchPartyWire.Selection.parse(selection.json().put(name, value)) }
        }
    }

    @Test fun conveniencePlayCannotGrantProviderAuthorityAndOnlyExactLocalRowsOverrideTheVisit() {
        fun read(relative: String) = java.io.File("src/main/kotlin/com/vortx/android/$relative.kt").readText()
        val vm = read("ui/viewmodel/DetailViewModel")
        val matchPlay = vm.substringAfter("internal fun playPartyMatch(").substringBefore("private fun playAutomatically(")
        assertTrue(matchPlay.contains("play(row, manualPick = false"))
        assertFalse(matchPlay.contains("withProviderPlay"))
        assertTrue(matchPlay.contains("preparedAdmission = { current() }"))
        for (path in listOf("ui/screens/DetailScreen", "ui/tv/TvDetailScreen")) {
            val detail = read(path)
            val ordinary = detail.substringAfter("val beginManualPlayback:").substringBefore("val beginUnqueuedPlayback:")
            val engine = detail.substringAfter("val beginPlaybackWithEngine:").substringBefore("pendingLaunchEnginePreference = engine")
            assertTrue(ordinary.contains("partyRoom?.markManual("))
            assertTrue(engine.contains("partyRoom?.markManual("))
        }
        for (path in listOf("ui/VortXApp", "ui/tv/TvApp")) {
            val fallback = read(path).substringAfter("ManualSourcePickOverlay(").substringBefore("onRefind =")
            assertTrue(fallback.contains("partyRoom?.markManual("))
        }
        val switching = read("player/PlayerScreen").substringAfter("onSwitchSource = { source ->")
            .substringBefore("val replacement = requestPlayerSourceSwitch")
        assertTrue(switching.contains("watchPartyRoom?.markManual(partyVideoId)"))
    }

    @Test fun onlyLocallyVerifiedCatalogAndEpisodeIdentitiesCanCarryMetadataOrNavigate() {
        assertEquals(chosen, partySelection(series, "tt1234567:2:3"))
        assertNull(partySelection(series, "tt1234567:2:4"))
        assertEquals("Series", partySelection(series.copy(name = "https://bad.invalid/secret"), "tt1234567:2:3")?.selection?.title)
        assertNull(partySelection(series.copy(id = "private-library"), "tt1234567:2:3"))
        assertNull(partySelection(series.copy(videos = series.videos + series.videos), "tt1234567:2:3"))
        val longTitle = requireNotNull(partySelection(series.copy(name = "😃".repeat(65)), "tt1234567:2:3"))
        assertEquals("😃".repeat(60), longTitle.selection?.title)
        assertEquals("", partySelection(series.copy(poster = "https://bad.invalid/abc.jpg"), "tt1234567:2:3")?.selection?.poster)
        assertNull(chosen.copy(mediaId = "A".repeat(43)).localTarget())
        assertNull(chosen.copy(selection = selection.copy(episode = 1)).localTarget())
        assertEquals("tt1234567:2:3", chosen.localTarget()?.videoId)
    }

    @Test fun partyCardsUseOnlyIdentifiersAndCoordinatesThatBothAppsCanOpen() {
        fun checkCard(id: String, season: Int, allowed: Boolean) {
            val video = "$id:$season:3"
            val detail = series.copy(id = id, videos = listOf(Episode(video, "Test", season, 3)))
            val card = selection.copy(id = id, season = season)
            val request = chosen.copy(mediaId = requireNotNull(WatchPartyWire.titleToken(video)), selection = card)
            assertEquals("Send $video", if (allowed) request else null, partySelection(detail, video))
            assertEquals("Receive $video", if (allowed) video else null, request.localTarget()?.videoId)
        }
        for (id in listOf("tt123456", "tt1234567890", "tmdb:1", "kitsu:1234567890")) {
            checkCard(id, 0, true)
            checkCard(id, 9999, true)
        }
        for (id in listOf("tt12345", "tt12345678901", "tvdb:12345", "tmdb:0", "kitsu:01", "tmdb:12345678901")) {
            checkCard(id, 1, false)
        }
        checkCard("tt1234567", 10000, false)
    }

    @Test fun bothClientsRejectUnsafeShapesAndKeepOrdinaryPublicTitlesAndTheParty() {
        val video = "tt1234567:2:3"
        val key = WatchPartyWire.roomKey()
        val bad = listOf("path/to/secret", "foo/bar?key", "a %/b", "movie.test", "a＝b", "a／b", "www.example",
            "file:clip", "token: fixture", "a".repeat(24), "ａ".repeat(24), "abc\u200Dxyz", "a\uFFFD",
            "mail＠site", "x\u2060y", "pass: secret", "credential: secret", "Bearer test", "a * b", "story # text",
            "x" + String(Character.toChars(0xE0001)) + "y")
        for (value in bad) {
            assertFalse(WatchPartyWire.Selection.displayText(value, 240))
            assertThrows(Exception::class.java) { WatchPartyWire.Selection.parse(selection.json().put("title", value)) }
            val fallback = requireNotNull(partySelection(series.copy(name = value, description = value), video))
            assertEquals("Series", fallback.selection?.title)
            assertEquals("", fallback.selection?.overview)
            val sealed = WatchPartyWire.seal(fallback, key, SessionValues.generation, 1, 3)
            assertEquals(fallback, WatchPartyWire.open(sealed, key, SessionValues.generation, 1, 3))
        }
        val movie = MetaDetail("tmdb:314159", MediaType.MOVIE, "Fate/stay night")
        assertEquals("Fate stay night", partySelection(movie, null)?.selection?.title)
        assertEquals("Movie", partySelection(movie.copy(name = "folder/file.mkv"), null)?.selection?.title)
        assertNull(partySelection(movie.copy(id = ""), null))
        assertTrue(WatchPartyWire.Selection.displayText("Le goût des autres · १९९५", 240))
        assertFalse(selection.copy(id = "").valid())
    }

    @Test fun playbackUsesBoundPublicCatalogMetadataAndNativeFallbackButNeverTheSourceTitle() {
        val context = com.vortx.android.model.PlaybackContext(
            com.vortx.android.model.PlaybackContext.Owner("local", true),
            "tt1234567", "tt1234567:2:3", "series", 2, 3, "Fate/stay night", "/poster.jpg",
            com.vortx.android.model.PlaybackContext.Provenance("private", null, false, null, null), 4L)
        val source = StreamSource(id = "row", addon = "private", title = "Local file",
            url = "https://public.example.org/movie.mp4", videoHash = "0123456789abcdef", videoSize = 100_000_000,
            sourceInstallation = com.vortx.android.model.SourceInstallation(), nativePlaybackToken = "local")
        val primary = requireNotNull(partyPlaybackCard(series, context, source))
        val fallback = requireNotNull(partyPlaybackCard(null, context, source))
        assertEquals("The Test", primary.title)
        assertEquals("Fate stay night", fallback.title)
        assertEquals("/poster.jpg", fallback.poster)
        assertNotNull(primary.match)
        assertEquals(primary.match, fallback.match)
        assertNull(partyPlaybackCard(null, context.copy(nativeSessionRevision = null), source))
        assertNull(partyPlaybackCard(series, context.copy(episode = 4), source))
        assertNull(partyPlaybackCard(series, context, source.copy(isMediaServer = true)))
        assertTrue(source.partyDirectMedia())
        for (path in listOf("file.mp4?access=private", "clip.m3u8", "playlist.mpd", "file.mkv#fragment")) {
            assertFalse(source.copy(url = "https://public.example.org/$path").partyDirectMedia())
        }
        assertFalse(source.copy(url = "https://media.local/movie.mp4").partyDirectMedia())
        assertFalse(source.copy(url = "https://public.example.org:8080/movie.mp4").partyDirectMedia())
    }

    @Test fun onlyOneEligibleLocalReleaseCanBeSelectedAndItMustBelongToThisEpisode() {
        val source = StreamSource(id = "row", addon = "test", title = "local",
            url = "https://cdn.example.org/movie", videoHash = "0123456789abcdef", videoSize = 100_000_000,
            sourceInstallation = com.vortx.android.model.SourceInstallation(), nativePlaybackToken = "local")
        val token = checkNotNull(source.partyMatch(title))
        assertNotEquals(token, source.partyMatch("A".repeat(43)))
        assertNull(source.copy(isMediaServer = true).partyMatch(title))
        assertNull(source.copy(url = "file:///media/download").partyMatch(title))
        assertNull(source.copy(url = "https://127.0.0.1/video").partyMatch(title))
        for (host in listOf("media.local.", "nas.internal.", "nas.lan", "files.home.arpa.", "localhost.")) {
            assertNull(source.copy(url = "https://$host/film").partyMatch(title))
        }
        assertNull(source.copy(videoHash = null, videoSize = null, isTorrent = true, infoHash = "a".repeat(40),
            fileIdx = 0).partyMatch(title))
        assertEquals(source, partyUniqueMatch(title, token, listOf(source)))
        assertNull(partyUniqueMatch(title, token, listOf(source, source.copy(id = "duplicate"))))
        assertNull(partyUniqueMatch(title, null, listOf(source)))
    }
}
