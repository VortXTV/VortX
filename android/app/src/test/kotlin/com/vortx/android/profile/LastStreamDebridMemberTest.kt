package com.vortx.android.profile

import android.content.Context
import com.vortx.android.debrid.DebridCoordinator
import com.vortx.android.debrid.DebridOwnerScope
import com.vortx.android.debrid.DebridOwnerToken
import com.vortx.android.debrid.DebridResolver
import com.vortx.android.debrid.DebridService
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaRef
import com.vortx.android.model.MediaType
import com.vortx.android.model.Playable
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePinOrigin
import com.vortx.android.sync.RevisionContext
import com.vortx.android.ui.viewmodel.continueWatchingSources
import com.vortx.android.ui.viewmodel.currentRememberedSource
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

    private fun save(source: StreamSource, episode: Episode? = series): LastStreamStore.Record {
        val type = if (episode == null) MediaType.MOVIE else MediaType.SERIES
        val media = MediaRef(episode != null, "tt0001", season = episode?.season, episode = episode?.episode)
        val played = Playable(link, "Harbor", watchPartyVideoId = episode?.id ?: "tt0001", mediaRef = media)
        val ref = DebridCoordinator.DebridPlaybackRef(link, DebridService.REAL_DEBRID,
            DebridOwnerToken(DebridOwnerScope.Account("account"), 1L), hash, 101, 32, source.fileIdx,
            episode?.let { DebridResolver.Episode(it.season, it.episode) })
        store.saveReady("tt0001", type, played, source, ref, null, "mounted", listOf(group(source)))
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("account")
        return requireNotNull(store.load("tt0001", type))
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
