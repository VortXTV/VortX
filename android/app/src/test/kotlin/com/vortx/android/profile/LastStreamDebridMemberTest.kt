package com.vortx.android.profile

import android.content.Context
import com.vortx.android.debrid.DebridCoordinator
import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.debrid.DebridService
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaRef
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.MediaType
import com.vortx.android.model.Playable
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePinOrigin
import com.vortx.android.sync.RevisionContext
import com.vortx.android.ui.viewmodel.continueWatchingSources
import com.vortx.android.ui.viewmodel.countedTorrentResume
import com.vortx.android.ui.viewmodel.currentRememberedSource
import com.vortx.android.ui.viewmodel.indexedTorBoxResume
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class LastStreamDebridMemberTest {
    private val context = RevisionContext()
    private val profile = UserProfile.OWNER_ID
    private val store = LastStreamStore(context) { profile }
    private val base = "https://addon.invalid/manifest.json"
    private val hash = "ab".repeat(20)
    private val file = "Harbor.S02E03.1080p.mkv"
    private val link = "https://media.invalid/private-playback"
    private val series = Episode("tt0001:2:3", "Three", 2, 3)

    @Before fun start() = LastStreamStore.activateAccount("account")
    @After fun reset() = LastStreamStore.resetOwnerForTest()

    private fun group(vararg rows: StreamSource, configured: String = base): StreamGroup {
        val descriptor = JSONObject().put("transportUrl", configured).put("manifest", JSONObject().put("name", "Same"))
        val origin = SourcePinOrigin.installed(profile, listOf(descriptor)).getValue(configured)
        return StreamGroup("Same", rows.toList(), configured, origin)
    }

    private fun row(index: Int? = 0, name: String? = file) =
        StreamSource("old", "Same", "1080p", "👤 31 Tracker A", isTorrent = true, infoHash = hash,
            fileIdx = index, filename = name, nativePlaybackToken = "old-token", sourceInstallation = SourceInstallation())
            .withDeclaredIndex(index)

    private fun save(source: StreamSource, episode: Episode? = series, title: String = "Harbor",
                     receipt: (DebridCoordinator.DebridPlaybackRef) -> DebridCoordinator.DebridPlaybackRef = { it }
    ): LastStreamStore.Record {
        val type = if (episode == null) MediaType.MOVIE else MediaType.SERIES
        val media = MediaRef(episode != null, "tt0001", season = episode?.season, episode = episode?.episode)
        val played = Playable(link, title, watchPartyVideoId = episode?.id ?: "tt0001", mediaRef = media)
        val ref = DebridCoordinator.DebridPlaybackRef(link, DebridService.REAL_DEBRID,
            DebridOwnerToken(DebridOwnerScope.Account("account"), 1L), hash, 101, 32, source.fileIdx,
            episode?.let { DebridResolver.Episode(it.season, it.episode) })
        store.saveReady("tt0001", type, played, source, receipt(ref), null, "mounted", listOf(group(source)))
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("account")
        return requireNotNull(store.load("tt0001", type))
    }

    @Test fun aSavedTorrentOrdinalNeedsTheOriginalMemberAndAnUnbrokenCatalogue() {
        val videos = listOf(32, 21, 18, 17, 24, 30, 2).flatMapIndexed { index, last ->
            (1..last).map { n -> Episode("tt0001:${index + 1}:$n", "Episode $n", index + 1, n) }
        }
        val detail = MetaDetail("tt0001", MediaType.SERIES, "Harbor", videos = videos)
        val selected = videos[142]
        for (service in DebridService.entries) for (name in listOf("143.mkv", "Harbor.E143.1080p.mkv")) {
            val old = row(name = name)
            val saved = save(old, selected) {
                it.copy(service = service, torrentId = 101.takeIf { service == DebridService.TOR_BOX },
                    fileId = 32.takeIf { service == DebridService.TOR_BOX })
            }
            val current = old.copy(id = "new", nativePlaybackToken = "fresh",
                sourceInstallation = SourceInstallation()).withDeclaredIndex(0)
            val groups = listOf(group(current))
            assertTrue(currentRememberedSource(groups, saved, profile) === current)
            assertNull(currentRememberedSource(groups, saved, "other"))
            assertNull(currentRememberedSource(groups + groups, saved, profile))
            val proof = saved.countedTorrentResume(current, detail, selected)
            if (service == DebridService.PREMIUMIZE) {
                assertNull(proof)
                continue
            }
            assertTrue("$service / $name", proof?.source === current)
            assertTrue(continueWatchingSources(current, null, emptyList(), 1080, selected, saved.infoHash,
                requireRemembered = true).singleOrNull() === current)
            assertNull(saved.countedTorrentResume(current, detail, videos.last()))
            assertNull(saved.countedTorrentResume(current, detail.copy(videos = videos.drop(1)), selected))
            assertNull(saved.countedTorrentResume(current, detail.copy(videos = videos.drop(1) + videos[1]), selected))
            assertNull(saved.countedTorrentResume(current.copy(filename = "144.mkv"), detail, selected))
            assertNull(saved.countedTorrentResume(current.copy(infoHash = "c".repeat(40)), detail, selected))
            assertNull(saved.countedTorrentResume(current.copy(fileIdx = 1).withDeclaredIndex(1), detail, selected))
            assertNull(saved.copy(torrentMember = null).countedTorrentResume(current, detail, selected))
            if (service == DebridService.TOR_BOX) {
                assertNull(saved.copy(torrentId = null).countedTorrentResume(current, detail, selected))
                assertNull(saved.copy(fileId = null).countedTorrentResume(current, detail, selected))
            }
        }
        for (name in listOf("144.mkv", "142.mkv", "Other.E143.mkv", "Harbor.S07E02.mkv", "Harbor.143.1080p.mkv",
            "Harbor.2021.E143.mkv", "Harbor.Movie.mkv", "Harbor.E143.Trailer.mkv", "unknown.mkv")) {
            val listed = row(name = name)
            assertNull(name, save(listed, selected).countedTorrentResume(listed, detail, selected))
        }
    }

    @Test fun anInstalledEpisodeOrMovieSurvivesReissuedRowsAndChangedDisplayText() {
        for (episode in listOf(series, null)) {
            val old = row(name = if (episode == null) "Harbor.2024.1080p.mkv" else file)
            val saved = save(old, episode)
            assertEquals(DebridService.REAL_DEBRID, saved.debridService)
            assertTrue(saved.fileKey != null && saved.torrentMember != null)
            for (fresh in listOf(old.copy(description = "👤 411 Tracker A"), old.copy(description = "👤 31 Tracker B"),
                old.copy(title = "[RD+] 1080p"), old.copy(description = "⚡ Cached", infoHash = hash.uppercase()))) {
                val current = fresh.copy(id = "new", nativePlaybackToken = "new-token",
                    sourceInstallation = SourceInstallation()).withDeclaredIndex(0)
                val groups = listOf(group(current))
                for (record in listOf(saved, saved.copy(torrentMember = null))) {
                    val found = currentRememberedSource(groups, record, profile)
                    assertTrue(found === current)
                    assertTrue(continueWatchingSources(found, null, emptyList(), 1080, episode, record.infoHash,
                        requireRemembered = true).singleOrNull() === current)
                }
            }
        }
        val prefs = context.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)
        assertFalse(prefs.all.toString().contains(link))
        assertFalse(prefs.all.toString().contains(".mkv"))
    }

    @Test fun theExactIndexedEpisodeSurvivesPackHeadingsAndPunctuationAfterRestart() {
        val extras = "Extras.S02E03.1080p.mkv"
        val cases = listOf("Harbor (2014) S01-S05 + Extras", "Bonus", "Behind the Scenes", "Harbor.Pack.mkv")
            .map { row().copy(description = "$it\n$file") } +
            listOf("Season 2/$file", "Season 2\\$file", "100% $file", "#3 $file", "Why? $file", extras)
                .map { row(name = it) } + row(name = null).copy(description = "Harbor.Pack.mkv\n$file")
        for (source in cases) {
            val saved = save(source.withDeclaredIndex(0), title = if (source.filename == extras) "Extras" else "Harbor")
            val current = source.copy(nativePlaybackToken = "fresh", sourceInstallation = SourceInstallation())
                .withDeclaredIndex(0)
            val found = currentRememberedSource(listOf(group(current)), saved, profile)
            assertTrue(source.filename ?: source.description, found === current)
            assertTrue(continueWatchingSources(found, null, emptyList(), 1080, series, saved.infoHash,
                requireRemembered = true).singleOrNull() === current)
            assertFalse(saved.sameFile(current.copy(fileIdx = null)))
            assertFalse(saved.sameFile(current.copy(fileIdx = 1).withDeclaredIndex(1)))
            assertFalse(saved.sameFile(current.copy().withDeclaredIndex("0")))
            assertFalse(saved.sameFile(current.copy(filename = "Other.S02E03.mkv").withDeclaredIndex(0)))
            assertFalse(saved.sameFile(current.copy(description = "Harbor S02E04").withDeclaredIndex(0)))
            assertFalse(saved.copy(torrentMember = null).sameFile(current))
        }
        val prefs = context.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)
        assertFalse(prefs.all.toString().contains("Season 2/") || prefs.all.toString().contains(link))
    }

    @Test fun anAmbiguousHeadingCannotGrantAnUnownedOrConflictingEpisode() {
        val source = row().copy(description = "Bonus").withDeclaredIndex(0)
        val saved = save(source)
        assertFalse(saved.sameFile(source.copy(infoHash = "c".repeat(40)).withDeclaredIndex(0)))
        assertFalse(saved.sameFile(source.copy(title = "[TB+] 1080p").withDeclaredIndex(0)))
        assertFalse(saved.sameFile(source.copy(requestHeaders = mapOf("X" to "1")).withDeclaredIndex(0)))
        assertFalse(saved.copy(mediaRef = saved.mediaRef!!.copy(episode = 4)).sameFile(source))
        assertFalse(save(source) { it.copy(owner = DebridOwnerToken(DebridOwnerScope.Account("other"), 2L)) }.sameFile(source))
        assertFalse(save(source) { it.copy(episode = DebridResolver.Episode(2, 4)) }.sameFile(source))
        assertFalse(save(source) { it.copy(episode = null) }.sameFile(source))
        assertFalse(save(source.copy().withDeclaredIndex(0.0)).sameFile(source))
        for (bad in listOf(source.copy(filename = "Season 2/Harbor.S02E04.mkv"),
            source.copy(description = "Bonus\nHarbor S02E04"), source.copy(filename = "Harbor.S02E03.Sample.mkv"),
            source.copy(filename = "$link/$file"), source.copy(fileIdx = null))) {
            assertFalse(save(bad.withDeclaredIndex(bad.fileIdx)).sameFile(bad))
        }
    }

    @Test fun missingNumberNeedsTheSavedFilenameAndCannotOverrideAnExplicitConflict() {
        for (index in listOf(null, 0)) {
            val saved = save(row(index))
            assertTrue(saved.sameFile(row(null)))
            assertTrue(saved.sameFile(row(0)))
            assertFalse(saved.sameFile(row(null, null)))
            assertFalse(saved.sameFile(row(null, "Other.S02E03.1080p.mkv")))
            val legacy = saved.copy(torrentMember = null)
            val nameOnly = row(null)
            assertEquals(index != null, legacy.sameFile(nameOnly))
            assertFalse(legacy.sameFile(row(null, "Other.S02E03.1080p.mkv")))
            if (index != null) {
                val selected = currentRememberedSource(listOf(group(nameOnly)), legacy, profile)
                assertTrue(selected === nameOnly)
                assertNull(nameOnly.fileIdx)
                assertNull(nameOnly.indexedTorrentEvidence)
            }
        }
        val saved = save(row(name = null))
        assertTrue(saved.sameFile(row(name = null)))
        assertFalse(saved.sameFile(row(null, null)))
        assertFalse(saved.sameFile(row(1, null)))
    }

    @Test fun anUnnamedTorBoxResumeBindsTheSavedVideoAndBothProviderIdsToOneFreshIndexedRow() {
        val target = Episode("tt0001:2:6", "Rhinoceros", 2, 6)
        val detail = MetaDetail("tt0001", MediaType.SERIES, "Fargo", videos = listOf(target))
        val pack = row(3, null).copy(description = "Fargo S02 1080p WEB-DL-FLUX\n👤 41 💾 1.4 GB\n⚡ Cached",
            bingeGroup = "agg|1080p|web").withDeclaredIndex(3)
        val saved = save(pack, target, "Fargo") { it.copy(service = DebridService.TOR_BOX) }
        val fresh = pack.copy(id = "new", nativePlaybackToken = "new-token", sourceInstallation = SourceInstallation())
            .withDeclaredIndex(3)
        assertTrue(currentRememberedSource(listOf(group(fresh)), saved, profile) === fresh)
        val proof = requireNotNull(saved.indexedTorBoxResume(fresh, detail, target))
        assertTrue(proof.source === fresh)
        assertEquals(101, proof.transfer)
        assertEquals(32, proof.fileId)
        assertTrue(proof.acceptsName("Fargo.S02E06.1080p.WEB-DL-FLUX.mkv"))
        assertFalse(proof.acceptsName("Fargo.S02E05.1080p.WEB-DL-FLUX.mkv"))
        assertFalse(proof.acceptsName("Other.S02E06.1080p.WEB-DL-FLUX.mkv"))
        for (other in listOf(saved.copy(fileId = null), saved.copy(torrentId = null), saved.copy(fileId = -1),
            saved.copy(torrentMember = null), saved.copy(debridService = DebridService.REAL_DEBRID),
            saved.copy(fileIdx = 2), saved.copy(mediaRef = saved.mediaRef!!.copy(episode = 5))))
            assertNull(other.indexedTorBoxResume(fresh, detail, target))
        for (other in listOf(fresh.copy().withDeclaredIndex("3"), fresh.copy(fileIdx = 1).withDeclaredIndex(1),
            fresh.copy(description = "Other S02 1080p WEB-DL-FLUX").withDeclaredIndex(3),
            fresh.copy(description = "Fargo S02E05").withDeclaredIndex(3),
            fresh.copy(filename = "Fargo.S02E06.mkv").withDeclaredIndex(3)))
            assertNull(saved.indexedTorBoxResume(other, detail, target))
        assertNull(saved.indexedTorBoxResume(fresh, detail, series))
        assertNull(saved.indexedTorBoxResume(fresh, detail.copy(videos = listOf(target, target)), target))
    }

    @Test fun aRepeatedFilenameInTheDescriptionDoesNotReplaceAnIndex() {
        fun listed(name: String, count: Int, index: Int? = 0) = row(index, null)
            .copy(description = "$name\n👤 $count").withDeclaredIndex(index)
        val saved = save(listed(file, 31))
        for (record in listOf(saved, saved.copy(torrentMember = null))) {
            assertTrue(record.sameFile(listed(file, 56)))
            assertFalse(record.sameFile(listed(file, 56, null)))
            assertFalse(record.sameFile(listed("Other.S02E03.1080p.mkv", 56)))
            assertFalse(record.sameFile(listed("$file\nOther.S02E03.1080p.mkv", 56)))
        }
    }

    @Test fun aTorrentRowCannotChangeServiceMemberOrKindOrEscapeThePublication() {
        val saved = save(row())
        val current = row()
        for (record in listOf(saved, saved.copy(torrentMember = null))) {
            assertFalse(record.sameFile(row(1)))
            assertFalse(record.sameFile(current.copy().withDeclaredIndex("0")))
            assertFalse(record.sameFile(current.copy().withDeclaredIndex(0.0)))
            for (changed in listOf(current.copy(title = "[TB+] 1080p"), current.copy(title = "Uncached"),
                current.copy(description = "Harbor S02E04"), current.copy(quality = "S02E04"),
                current.copy(description = "Other.S02E03.1080p.mkv"), current.copy(filename = "Other.S02E03.mkv"),
                current.copy(addon = "Other"), current.copy(infoHash = "d".repeat(40)), current.copy(isTorrent = false),
                current.copy(url = link), current.copy(liveEvidence = true), current.copy(nzbUrl = link),
                current.copy(fileMustInclude = "other"), current.copy(bingeGroup = "different"),
                current.copy(requestHeaders = mapOf("Test" to "value")), current.copy(sourceInstallation = null),
                current.copy(communityJsTransport = true), current.copy(nativePlaybackToken = null))) {
                assertFalse(record.sameFile(changed.withDeclaredIndex(0)))
            }
            assertFalse(record.copy(debridService = null).sameFile(current))
            assertFalse(record.copy(fileIdx = 1).sameFile(current))
            assertFalse(record.copy(infoHash = null).sameFile(current))
            assertFalse(record.copy(installation = null).sameFile(current))
            assertFalse(record.sameVideo("tt0001:2:4"))
            val visible = listOf(group(current))
            assertNull(currentRememberedSource(visible, record, "different-profile"))
            assertNull(currentRememberedSource(listOf(group(current, configured = "$base?other")), record, profile))
            assertNull(currentRememberedSource(listOf(group()), record, profile, visible))
            assertNull(currentRememberedSource(visible, record, profile, listOf(group(current, row()))))
        }
        assertFalse(saved.copy(debridService = DebridService.TOR_BOX).sameFile(current))
        assertFalse(saved.copy(source = saved.source.copy(isTorrent = false)).sameFile(current))
        assertFalse(saved.sameFile(current.copy(videoSize = 777L).withDeclaredIndex(0)))
    }
}
