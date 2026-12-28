package com.vortx.android.player.subtitles

import com.vortx.android.assertDiagnosticOmits
import java.io.ByteArrayInputStream
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class SeasonCaptionTest {
    @get:Rule val temp = TemporaryFolder()

    private fun episode(number: Int, season: Int = 2, series: String = "tt1234567",
                        id: String = "$series:$season:$number") =
        checkNotNull(CaptionEpisode.create(series, season, number, id))
    private val first = episode(1)
    private val second = episode(2)
    private val season = listOf(first, second, episode(3))
    private val text = "1\n00:00:01,000 --> 00:00:02,000\n<i>Line</i>\n"
    private fun document(name: String, content: String = text) =
        SeasonCaptionDocument.parse(name, content.toByteArray())
    private fun review(vararg files: SeasonCaptionDocument) = SeasonCaptionReview.start(season, files.toList())

    @Test fun exactCoordinatesAndFullIdsOnly() {
        for (name in listOf("show.S02E02.en.srt", "2x02.ass", "tt1234567:2:2.srt", "[s2e2].vtt")) {
            assertEquals(name, second, review(document(name)).rows.single().episode)
        }
        for (name in listOf("02.srt", "2026-02-02.srt", "S01E02.srt", "S02E04.srt", "S02E02E03.srt",
            "S02E02-03.srt", "2x02-2x03.srt", "S02E01.S02E02.srt", "tt7654321:2:2.srt",
            "tt7654321.S02E02.srt", "2026x02.srt", "E02.srt", "../S02E02.srt", "s02e2.3.srt")) {
            assertNull(name, review(document(name)).rows.single().episode)
        }
        assertNull(CaptionEpisode.create("tt1234567", 2, 2, "tt1234567:1:2"))
        assertNull(CaptionEpisode.create("tt1234567", 2, 2, "tt9876543:2:2"))
        assertNull(CaptionEpisode.create("tt1234567", 2, 2, ""))
        assertNull(CaptionEpisode.create("tt1234567", 2, 0, "opaque"))
        assertEquals(episode(1, 0), SeasonCaptionReview.start(listOf(episode(1, 0)),
            listOf(document("S00E01.srt"))).rows.single().episode)
    }

    @Test fun foreignSeriesHintsCanNeverSuggestAnEpisode() {
        val names = listOf("TMDB-76543", "TVDB_76543", "tmdb.tv.12345", "IMDb-76543", "Kitsu-123", "MAL_123",
            "imdb-tt7654321", "tmdb1234", "tvdb 123", "tt1234567.TVDB-123")
        for (hint in names) {
            val name = "$hint.S02E01.srt"
            assertNull(name, review(document(name)).rows.single().episode)
        }
        val tmdb = episode(1, series = "tmdb:1234")
        assertEquals(tmdb, SeasonCaptionReview.start(listOf(tmdb),
            listOf(document("TMDB-1234.S02E01.srt"))).rows.single().episode)
        assertNull(SeasonCaptionReview.start(listOf(tmdb),
            listOf(document("TMDB-999.S02E01.srt"))).rows.single().episode)
    }

    @Test fun qualifiedNamesAndConflictingMarkersAreHandledConservatively() {
        assertEquals(second, review(document("tt1234567:2:2.en.srt")).rows.single().episode)
        for (name in listOf("S02E01,02.srt", "S02E01 through 03.srt", "S02E02 and E03.srt", "E01.S02E02.srt", "S02E02.S03.srt",
            "Show.S02E02–03.srt", "S02E01 + S02E02.srt", "tt1234567:2:2.S02E01.srt")) {
            assertNull(name, review(document(name)).rows.single().episode)
        }
        assertNull(CaptionEpisode.create("tt1234567", 2, 2, "tt1234567:2:1:2"))
        assertNull(CaptionEpisode.create("tt1234567", 2, 2, "tt1234567:2:2:evil"))
        assertEquals(episode(2, series = "tmdb:1234", id = "tmdb:tv:1234:2:2"),
            episode(2, series = "tmdb:tv:1234", id = "tmdb:tv:1234:2:2"))
    }

    @Test fun ambiguousCatalogueAndDuplicateAssignmentsRequireCorrection() {
        val duplicate = episode(2, id = "different")
        val shared = episode(3, id = "different")
        assertEquals(listOf(first), CaptionEpisode.catalogue(first, listOf(first, second, duplicate, shared, episode(4, 3))))
        assertTrue(CaptionEpisode.catalogue(first, listOf(second, episode(3))).isEmpty())
        assertTrue(CaptionEpisode.catalogue(first, listOf(first, episode(1, id = "other"), second)).isEmpty())
        val conflict = review(document("S02E02.en.srt"), document("S02E02.de.srt"), document("2.srt"))
        assertTrue(conflict.rows.all { it.episode == null })
        assertTrue(conflict.approved().isEmpty())
        val one = conflict.assign(1, first)
        val both = one.assign(2, second)
        assertEquals(setOf(first, second), both.approved().keys)
        assertEquals(setOf(second), both.assign(1, null).approved().keys)
        assertEquals(both, both.assign(0, second))
        assertEquals(both, both.assign(0, episode(1, 3)))
        assertTrue(conflict.approved().isEmpty())
    }

    @Test fun contentIsParsedOnceAndOnlyNormalizedSrtMayBeKept() {
        val files = review(document("S02E02.vtt", "WEBVTT\n\n00:01.000 --> 00:02.000\n<i>Two</i>"),
            document("S02E01.ass", "[Events]\nDialogue: 0,0:00:01.00,0:00:02.00,Default,,0,0,0,,One"),
            document("S02E03.srt", "PK\u0003\u0004" + text))
        assertEquals(setOf(first, second), files.approved().keys)
        assertTrue(files.approved()[second]!!.decodeToString().endsWith("\nTwo\n\n"))
        assertTrue(files.approved()[first]!!.decodeToString().endsWith("\nOne\n\n"))
        assertEquals(files, files.assign(2, episode(3)))
        assertDiagnosticOmits(files, "S02E02")
        val sami = document("S02E02.smi", "<SAMI><BODY><SYNC Start=0><P Class=EN>Hello<P Class=FR>Salut" +
            "<SYNC Start=1500><P Class=EN>&nbsp;<P Class=FR>&nbsp;</BODY></SAMI>")
        assertEquals(2, sami.tracks.size)
        val choose = review(sami)
        assertTrue(choose.approved().isEmpty())
        assertTrue(choose.selectTrack(0, 1).approved().getValue(second).decodeToString().contains("Salut"))
    }

    @Test fun onlySystemLocalDocumentsCanBeQueried() {
        val path = listOf("document", "primary:episode.srt")
        val storage = "com.android.externalstorage.documents"
        val downloads = "com.android.providers.downloads.documents"
        assertTrue(SeasonCaptionBudget.local("content", storage, path))
        assertTrue(SeasonCaptionBudget.local("content", downloads, path))
        assertFalse(SeasonCaptionBudget.local("content", storage, listOf("document", "")))
        assertFalse(SeasonCaptionBudget.local("content", storage, listOf("tree", "primary:")))
        for (scheme in listOf(null, "http", "https", "file", "CONTENT")) assertFalse(SeasonCaptionBudget.local(scheme, storage, path))
        for (name in listOf(null, "", "remote", "remote.$storage", "10@$downloads", "$downloads:80")) {
            assertFalse(SeasonCaptionBudget.local("content", name, path))
        }
    }

    @Test fun selectionSizeIsBoundedEvenForLyingProviders() {
        val stream = ByteArrayInputStream(ByteArray(100))
        assertNull(SeasonCaptionBudget(12).read(0, stream))
        assertEquals(87, stream.available())
        val budget = SeasonCaptionBudget(8)
        assertArrayEquals(byteArrayOf(1, 2), budget.read(2, ByteArrayInputStream(byteArrayOf(1, 2))))
        assertNull(budget.read(7, ByteArrayInputStream(ByteArray(7))))
        assertNull(budget.read(-1, ByteArrayInputStream(ByteArray(7))))
        assertNull(budget.read(0, ByteArrayInputStream(byteArrayOf(1))))
        assertFalse(SeasonCaptionBudget.acceptsCount(0))
        assertFalse(SeasonCaptionBudget.acceptsCount(SeasonCaptionBudget.MAX_FILES + 1))
        assertTrue(SeasonCaptionBudget.acceptsCount(2))
    }

    private fun store(active: CaptionEpisode = first, owner: String = "account", profile: String = "profile",
                      binding: String = "original") =
        SeasonCaptionStore(temp.root, owner, profile, binding, active)

    @Test fun atomicMergeRestoresOnlyTheExactViewerAndEpisodeAndSupportsRemoval() {
        val before = store().snapshot()!!
        val picked = review(document("secret.S02E01.srt"))
        assertNull(before.active)
        assertTrue(store().save(picked, before) { true })
        val after = store().snapshot()!!
        assertEquals("Line", after.active!!.cues.single().text)
        assertTrue(after.contains(first))
        assertFalse(after.contains(second))
        assertNull(store(second).snapshot()!!.active)
        assertNull(store(episode(1, 3)).snapshot()!!.active)
        assertNull(store(episode(1, id = "other")).snapshot()!!.active)
        assertNull(store(episode(1, series = "tt7654321")).snapshot()!!.active)
        assertNull(store(profile = "child").snapshot()!!.active)
        assertNull(store(owner = "another").snapshot()!!.active)
        assertFalse(store().save(picked, before) { true })
        assertFalse(store().forget(after) { false })
        assertFalse(store().save(review(document("S02E02.srt")), after) { false })
        assertTrue(store().save(review(document("S02E02.srt", text.replace("Line", "Next"))), after) { true })
        assertEquals("Next", store(second).snapshot()!!.active!!.cues.single().text)
        assertEquals("Line", store().snapshot()!!.active!!.cues.single().text)
        val disk = temp.root.walkTopDown().single { it.isFile }
        for (secret in listOf("secret", "profile", "account", "tt1234567", "<i>")) {
            assertFalse(disk.name.contains(secret) || disk.readBytes().decodeToString().contains(secret))
        }
        assertFalse(store().forget(after) { true })
        assertTrue(store().forget(store().snapshot()!!) { true })
        assertNull(store(second).snapshot()!!.active)
    }

    @Test fun legacyUnboundCopiesCannotBeAdoptedAndOnlyAnAdmittedLinkCanRetireThem() {
        val original = store()
        val batch = review(document("S02E01.srt"))
        assertTrue(original.save(batch, original.snapshot()!!) { true })
        val disk = temp.root.walkTopDown().single { it.isFile }
        val legacy = disk.resolveSibling(disk.name.substringBefore('.') + "." + disk.name.substringAfter('.').substringAfter('.'))
        assertTrue(disk.renameTo(legacy))
        assertNull(original.snapshot()!!.active)
        original.retainBinding { false }
        assertTrue(legacy.exists())
        original.retainBinding { true }
        assertFalse(legacy.exists())
    }

    @Test fun aFreshLinkCannotReadReplayOrDeleteTheOtherVisitAndSignOutRetiresAllCopies() {
        val batch = review(document("S02E01.srt"))
        val original = store()
        val sibling = store(profile = "sibling")
        val relinked = store(binding = "changed")
        for (viewer in listOf(original, sibling)) assertTrue(viewer.save(batch, viewer.snapshot()!!) { true })
        val prior = original.snapshot()!!
        assertNull(relinked.snapshot()!!.active)
        relinked.retainBinding { false }
        assertNotNull(original.snapshot()!!.active)
        assertFalse(relinked.forget(prior) { true })
        assertTrue(relinked.save(batch, relinked.snapshot()!!) { true })
        val changed = relinked.snapshot()!!
        assertNotEquals(prior.active!!.subtitleKey, changed.active!!.subtitleKey)
        relinked.retainBinding { true }
        assertNull(original.snapshot()!!.active)
        assertNotNull(sibling.snapshot()!!.active)
        assertNotNull(relinked.snapshot()!!.active)
        SeasonCaptionStore.removeViewer(temp.root, "account", "profile")
        assertNull(relinked.snapshot()!!.active)
        assertNotNull(sibling.snapshot()!!.active)
        val ignored = temp.root.resolve("season-captions").resolve("other.txt").apply { writeText("keep") }
        SeasonCaptionStore.clearAll(temp.root)
        assertNull(sibling.snapshot()!!.active)
        assertEquals(listOf(ignored), temp.root.walkTopDown().filter { it.isFile }.toList())
    }

    @Test fun profileDeletionWhilePublishingCannotResurrectAnEmptySeason() {
        val batch = review(document("S02E01.srt"))
        val storage = store()
        val before = storage.snapshot()!!
        val callbacks = AtomicInteger()
        assertFalse(storage.save(batch, before) {
            if (callbacks.incrementAndGet() == 2) SeasonCaptionStore.removeViewer(temp.root, "account", "profile")
            true
        })
        assertTrue(callbacks.get() >= 2)
        assertNull(store().snapshot()!!.active)
        assertFalse(temp.root.walkTopDown().any { it.isFile })
    }

    @Test fun cancelledSaveLeavesPriorContentsAndNoStagingFile() {
        val batch = review(document("S02E01.srt"))
        val storage = store()
        assertTrue(storage.save(batch, storage.snapshot()!!) { true })
        val before = storage.snapshot()!!
        assertFalse(storage.save(review(document("S02E02.srt")), before) {
            temp.root.walkTopDown().none { it.extension == "pending" && it.length() > 0 }
        })
        assertFalse(temp.root.walkTopDown().any { it.extension == "pending" })
        assertNull(store(second).snapshot()!!.active)
        assertEquals("Line", storage.snapshot()!!.active!!.cues.single().text)
    }

    @Test fun abandonedPrivateStagesAreRemovedWithoutTouchingOtherProfilesOrLiveWrites() {
        val batch = review(document("S02E01.srt"))
        val data = store()
        assertTrue(data.save(batch, data.snapshot()!!) { true })
        val disk = temp.root.walkTopDown().single { it.isFile }
        val stage = disk.resolveSibling(disk.name.substringBefore('.') + ".1234.pending")
        val unrelated = disk.resolveSibling("other.pending")
        stage.writeText("abandoned")
        unrelated.writeText("unrelated")
        val snapshot = data.snapshot()!!
        assertFalse(stage.exists())
        assertTrue(unrelated.exists())
        assertTrue(data.save(review(document("S02E02.srt")), snapshot) {
            data.snapshot() != null
        })
        assertEquals(2, data.snapshot()!!.count)
    }

    @Test fun profileCleanupAndCorruptionCannotExposeOtherCaptions() {
        val batch = review(document("S02E01.srt"))
        val other = store(profile = "other")
        assertTrue(store().save(batch, store().snapshot()!!) { true })
        val file = temp.root.walkTopDown().single { it.isFile }
        assertTrue(other.save(batch, other.snapshot()!!) { true })
        val otherFile = temp.root.walkTopDown().single { it.isFile && it != file }
        file.copyTo(otherFile, overwrite = true)
        assertNull(other.snapshot())
        file.writeBytes(file.readBytes().dropLast(1).toByteArray())
        assertNull(store().snapshot())
        SeasonCaptionStore.removeViewer(temp.root, "account", "profile")
        assertFalse(file.exists())
        assertTrue(otherFile.exists())
        assertFalse(other.forget(null) { false })
        assertTrue(other.forget(null) { true })
        assertFalse(otherFile.exists())
        assertTrue(other.save(batch, other.snapshot()!!) { true })
        assertFalse(other.forget(null) { true })
    }
}
