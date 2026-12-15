package com.vortx.android.downloads

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.data.SourcePreparation
import com.vortx.android.data.StreamLoadUpdate
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.sources.SourcePrefsSnapshot
import java.io.File
import java.io.IOException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class DownloadReplacementTest {
    @get:Rule val directory = TemporaryFolder()
    private val viewer = ContinueWatchingOwner("viewer", "slot", "account", true, 43)
    private val failed = DownloadRecord(
        id = "old", contentId = "tt123456", videoId = "tt123456:1:2", type = "series",
        name = "Fixture", season = 1, episode = 2, remoteURL = "https://old.invalid/failed",
        localFilename = "old.mp4", isTorrent = true, headers = mapOf("User-Agent" to "Old"),
        debridOwnerIdentity = "before", debridOwnerGeneration = 4, state = DownloadState.FAILED,
        bytesDone = 400, bytesTotal = 900, representationETag = "\"old\"", transferRetryCount = 2,
        errorText = "Failed", retryNote = "Earlier", taskIdentifier = 5, addedAt = 100,
    )
    private val filename = "Fixture.S01E02.1080p.mkv"
    private val source = StreamSource(
        id = "direct", addon = "Fixture", title = "1080p", filename = filename,
        url = "https://media.invalid/$filename", nativePlaybackToken = "opaque",
        requestHeaders = mapOf("User-Agent" to "New"), sourceInstallation = SourceInstallation(),
    )
    private val context = failed.playbackContext(PlaybackContext.Owner("viewer", true)).copy(nativeSessionRevision = 43)
    private val playable = Playable(requireNotNull(source.url), "Fixture", headers = source.requestHeaders,
        playbackContext = context, isAtmos = true)
    private fun confirmed() = requireNotNull(DownloadReplacement.confirmed(failed, source, playable, viewer))

    @Test fun confirmedReplacementStartsAtZeroAndRetainsTheExactQueueSlotAndSiblings() {
        val replacement = confirmed()
        assertNotEquals(failed.id, replacement.id)
        assertEquals(replacement.id + ".mkv", replacement.localFilename)
        assertEquals(playable.url, replacement.remoteURL)
        assertEquals(playable.headers, replacement.headers)
        assertEquals(true, replacement.isAtmos)
        assertFalse(replacement.isTorrent)
        assertNull(replacement.debridOwnerIdentity)
        assertNull(replacement.debridOwnerGeneration)
        assertEquals(0L, replacement.bytesDone)
        assertEquals(0L, replacement.bytesTotal)
        assertNull(replacement.representationETag)
        assertNull(replacement.transferGeneration)
        assertNull(replacement.taskIdentifier)
        assertNull(replacement.retryNote)
        assertNull(replacement.errorText)
        assertEquals(0, replacement.transferRetryCount)
        assertEquals(failed.addedAt, replacement.addedAt)
        assertEquals(DownloadState.QUEUED, replacement.state)
        val sibling = failed.copy(id = "sibling", localFilename = "sibling.mp4", videoId = "tt123456:1:3",
            episode = 3, state = DownloadState.COMPLETED)
        val rows = listOf(sibling, failed)
        val result = requireNotNull(DownloadReplacement.swap(rows, failed, replacement))
        assertSame(sibling, result.first())
        assertSame(replacement, result.last())
        val order = listOf("first", failed.id, "last")
        assertEquals(listOf("first", replacement.id, "last"), DownloadReplacement.order(order, failed, replacement))
        assertEquals(emptyList<String>(), DownloadReplacement.order(emptyList(), failed, replacement))
    }

    @Test fun retiredOrAmbiguousRowsAndReusedPathsCannotReplaceTheOriginal() {
        val replacement = confirmed()
        val retired = failed.copy()
        val rows = listOf(failed)
        assertNull(DownloadReplacement.swap(rows, retired, replacement))
        assertNull(DownloadReplacement.swap(rows, failed, replacement.copy(id = failed.id)))
        assertNull(DownloadReplacement.swap(rows, failed, replacement.copy(localFilename = failed.localFilename)))
        assertNull(DownloadReplacement.swap(rows, failed, replacement.copy(episode = 3)))
        assertNull(DownloadReplacement.swap(rows, failed, replacement.copy(bytesDone = 1)))
        assertNull(DownloadReplacement.swap(rows, failed, replacement.copy(
            remoteURL = "https://media.invalid/$filename?X-Plex-Token=fixture")))
        assertNull(DownloadReplacement.swap(rows, failed, replacement.copy(representationETag = "\"old\"")))
        assertNull(DownloadReplacement.swap(rows + failed.copy(id = "other", state = DownloadState.COMPLETED), failed, replacement))
        assertNull(DownloadReplacement.swap(rows + failed.copy(id = "other", videoId = "changed-id",
            localFilename = "other.mp4", state = DownloadState.COMPLETED), failed, replacement))
        assertFalse(DownloadReplacement.supports(failed.copy(episode = null)))
        assertFalse(DownloadReplacement.supports(failed.copy(state = DownloadState.PAUSED)))
        assertFalse(DownloadReplacement.supports(failed.copy(transferGeneration = "live")))
        assertFalse(DownloadReplacement.supports(failed.copy(videoId = "tt123456:1:3")))
        assertFalse(DownloadReplacement.supports(failed.copy(videoId = "https://media.invalid/watch")))
        assertFalse(DownloadReplacement.supports(failed.copy(type = "channel")))
    }

    @Test fun fileAndSeasonMustBeExplicitSingleAndConsistent() {
        assertEquals(filename, DownloadReplacement.fileName(failed, source))
        for (name in listOf("Fixture.mkv", "Fixture.S01E02E03.mkv", "Fixture.S01E02-03.mkv",
            "Fixture.1x03.mkv", "Fixture.S01E02.S02E02.mp4", "Fixture.S01E02.to.03.mp4",
            "Fixture.S01E02&03.mkv", "Fixture.S01E02~03.mkv", "Fixture.S01E02.and.E03.mkv",
            "Fixture.S01E02.1080p.E03.mkv", "Fixture.S01E02.03.mkv", "Fixture.2.S01E02.mkv",
            "Fixture.S01E02.m3u8", "Other.S01E02.mkv")) {
            assertNull(name, DownloadReplacement.fileName(failed, source.copy(filename = name,
                url = "https://media.invalid/$name")))
        }
        assertNull(DownloadReplacement.fileName(failed, source.copy(url = "https://media.invalid/Fixture.S01E03.mkv")))
        val movie = failed.copy(type = "movie", videoId = failed.contentId, season = null, episode = null)
        assertNull(DownloadReplacement.fileName(movie, source))
        val film = source.copy(filename = null, url = "https://media.invalid/Fixture.2024.mp4?expires=123")
        assertEquals("Fixture.2024.mp4", DownloadReplacement.fileName(movie, film))
        assertFalse(DownloadReplacement.supports(movie.copy(videoId = "another-title")))
    }

    @Test fun aSimilarMovieSequelOrSeasonPackNeverSubstitutesForTheExactTitle() {
        val movie = failed.copy(type = "movie", videoId = failed.contentId, season = null, episode = null)
        fun match(row: DownloadRecord, file: String) = DownloadReplacement.fileName(row,
            source.copy(filename = file, url = "https://media.invalid/$file"))
        assertNull(match(movie, "Fixture.S01.mkv"))
        assertNull(match(movie, "Fixture.Season.1.mp4"))
        assertNull(match(movie, "Fixture.2024.S01.mkv"))
        val original = movie.copy(name = "Example Film")
        val sequel = original.copy(name = "Example Film 2")
        val sequelFile = "Example.Film.2.2025.mkv"
        assertNull(match(original, sequelFile))
        assertNull(match(original, "Film.Example.2025.mkv"))
        assertNull(match(original, "Example.Film.II.2025.mkv"))
        assertNull(match(sequel, "Example.Film.2025.mkv"))
        assertEquals(sequelFile, match(sequel, sequelFile))
        val familiar = "Example.Film.2024.1080p.WEB-DL.x265.mkv"
        assertEquals(familiar, match(original, familiar))
    }

    @Test fun noServerPeerExternalOrAmbiguousTransportCanBePromotedToDirect() {
        listOf(source.copy(isMediaServer = true), source.copy(vortxProvider = "server"),
            source.copy(isTorrent = true), source.copy(infoHash = "hash"), source.copy(fileIdx = 1),
            source.copy(nzbUrls = listOf("mirror")), source.copy(ytId = "trailer"),
            source.copy(communityJsTransport = true), source.copy(externalUrl = "handoff"),
            source.copy(nativePlaybackToken = null), source.copy(sourceInstallation = null),
            source.copy(url = failed.remoteURL), source.copy(url = "file:///private/$filename"),
            source.copy(url = "https://media.invalid/$filename?X-Plex-Token=fixture"),
            source.copy(url = "http://127.0.0.1/$filename"), source.copy(url = "https://media.invalid/file.m3u8"),
            source.copy(requestHeaders = mapOf("Range" to "bytes=50-")),
        ).forEachIndexed { index, candidate -> assertNull("Case $index", DownloadReplacement.fileName(failed, candidate)) }
    }

    @Test fun resolverCannotSwapTargetFileViewerOrTransport() {
        listOf(playable.copy(playbackContext = null), playable.copy(url = "https://media.invalid/other"),
            playable.copy(headers = emptyMap()), playable.copy(isTorrent = true), playable.copy(viaStreamingServer = true),
            playable.copy(playbackLease = AutoCloseable {}), playable.copy(isTrailer = true),
            playable.copy(playbackContext = context.copy(season = 9)),
            playable.copy(playbackContext = context.copy(title = "Fixture 2")),
            playable.copy(playbackContext = context.copy(title = "")),
            playable.copy(playbackContext = context.copy(contentId = "other")),
            playable.copy(playbackContext = context.copy(videoId = "other")),
            playable.copy(playbackContext = context.copy(owner = PlaybackContext.Owner("other", true))),
        ).forEachIndexed { index, candidate ->
            assertNull("Case $index", DownloadReplacement.confirmed(failed, source, candidate, viewer))
        }
        assertNull(DownloadReplacement.confirmed(failed, source, playable, viewer.copy(revision = 45)))
    }

    @Test fun oldPartialIsRemovedOnlyAfterTheReplacementIndexCommits() {
        val media = directory.newFile("old.mp4").apply { writeText("previous media") }
        val part = directory.newFile("old.mp4.part").apply { writeText("previous partial") }
        val tombstone = File(directory.root, "old.mp4.reclaiming")
        for (success in listOf(false, true)) {
            val result = DownloadReclaimTransaction().reclaim(media, tombstone, part) {
                assertTrue(part.exists())
                assertTrue(tombstone.exists())
                success
            }
            assertEquals(success, result == DownloadReclaimTransaction.Result.RECLAIMED)
            assertFalse(tombstone.exists())
            if (success) {
                assertFalse(media.exists())
                assertFalse(part.exists())
            } else {
                assertEquals("previous media", media.readText())
                assertEquals("previous partial", part.readText())
            }
        }
    }

    @Test fun silentRenameFailureOrUnreadableCommitCannotReclaimOldBytes() {
        val expected = "new index".toByteArray()
        for (scenario in listOf("retired", "rename", "unreadable", "truncated", "longer", "ok")) {
            val media = directory.newFile("$scenario.mp4").apply { writeText("previous media") }
            val part = directory.newFile("$scenario.part").apply { writeText("previous partial") }
            val tombstone = File(directory.root, "$scenario.reclaiming")
            var live = true
            var published = false
            var aborted = false
            var restored = false
            val result = DownloadReclaimTransaction().reclaim(media, tombstone, part) {
                DownloadReplacement.persistIndex(
                    expected, current = { live },
                    writeAndSync = { if (scenario == "retired") live = false },
                    finish = { published = true }, abort = { aborted = true },
                    openRead = {
                        assertTrue(published)
                        when (scenario) {
                            "rename" -> "old index".byteInputStream()
                            "unreadable" -> throw IOException("Unavailable")
                            "truncated" -> "new".byteInputStream()
                            "longer" -> "new index!".byteInputStream()
                            else -> expected.inputStream()
                        }
                    },
                    restore = { restored = true },
                )
            }
            assertEquals(scenario, scenario == "ok", result == DownloadReclaimTransaction.Result.RECLAIMED)
            assertEquals(scenario, scenario == "retired", aborted)
            assertEquals(scenario, scenario != "retired", published)
            assertEquals(scenario, scenario != "retired" && scenario != "ok", restored)
            if (scenario != "ok") {
                assertEquals("previous media", media.readText())
                assertEquals("previous partial", part.readText())
            }
        }
    }

    @Test fun aGrantThatExpiresWhileThePickerIsOpenCannotBeRecaptured() = runBlocking {
        val opened = CompletableDeferred<Unit>()
        val confirm = CompletableDeferred<Unit>()
        var current = true
        var closed = false
        val preparation = object : SourcePreparation {
            override val owner = viewer
            override val groups = listOf(StreamGroup("Fixture", listOf(source)))
            override fun updates() = flowOf(StreamLoadUpdate(groups, 1, 1, true))
            override fun isCurrent() = current
            override fun adopt(): Nothing = error("Unexpected adoption")
            override fun close() { closed = true }
            override suspend fun resolve(source: StreamSource): Nothing = error("Stale source reached resolution")
        }
        val pending = async {
            DownloadReplacementPicker.pick(failed, preparation, viewer, current = { true },
                preferences = { SourcePrefsSnapshot.DEFAULT }, choose = { options ->
                    opened.complete(Unit)
                    confirm.await()
                    options.single()
                }, commit = { error("Stale replacement reached the index") })
        }
        withTimeout(5_000L) { opened.await() }
        current = false
        confirm.complete(Unit)
        assertFalse(pending.await())
        assertTrue(closed)
    }

    @Test fun onlyAnExplicitStillVisibleChoiceResolvesAndOnlyCurrentResolutionCommits() = runBlocking {
        for (scenario in listOf("cancel", "copy", "hidden", "filter", "new-owner", "retired", "late", "lease", "ok")) {
            var active = true
            var resolutions = 0
            var commits = 0
            var closes = 0
            var choices = 0
            var visible = true
            var original = true
            val prep = object : SourcePreparation {
                override val owner get() = if (original) viewer else viewer.copy(revision = 44)
                override val groups get() = listOf(StreamGroup("Fixture", if (visible) listOf(source) else emptyList()))
                override fun updates() = flowOf(StreamLoadUpdate(groups, 1, 1, true))
                override fun isCurrent() = active
                override fun adopt(): Nothing = error("Download cannot take playback ownership")
                override fun close() { closes++ }
                override suspend fun resolve(source: StreamSource): Result<Playable> {
                    assertSame(this@DownloadReplacementTest.source, source)
                    assertEquals(1, choices)
                    resolutions++
                    if (scenario == "late") active = false
                    return Result.success(if (scenario == "lease") playable.copy(
                        playbackLease = AutoCloseable { closes++ }) else playable)
                }
            }
            val result = DownloadReplacementPicker.pick(failed, prep, viewer, current = { active },
                preferences = {
                    if (scenario == "filter" && choices > 0) SourcePrefsSnapshot.DEFAULT.copy(excludeTerms = listOf("1080p"))
                    else SourcePrefsSnapshot.DEFAULT
                },
                choose = { options ->
                    choices++
                    assertEquals(0, resolutions)
                    assertEquals(0, commits)
                    val option = options.single()
                    if (scenario == "hidden") visible = false
                    if (scenario == "new-owner") original = false
                    when (scenario) {
                        "cancel" -> null
                        "copy" -> DownloadReplacementPicker.Option(option.source.copy(), option.file)
                        "retired" -> { active = false; option }
                        else -> option
                    }
                }, commit = { commits++; true })
            assertEquals(scenario, scenario == "ok", result)
            assertEquals(scenario, if (scenario == "ok") 1 else 0, commits)
            assertEquals(scenario, if (scenario in listOf("ok", "late", "lease")) 1 else 0, resolutions)
            assertEquals(scenario, if (scenario == "lease") 2 else 1, closes)
        }
    }
}
