package com.vortx.android.ui.library

import java.io.File
import java.nio.file.Files
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.async
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class SeriesMixTest {
    private val a = MixSeries("tt1", "First")
    private val b = MixSeries("tt2", "Second")
    private val c = MixSeries("tt3", "Third")
    private val shows = listOf(a, b, c)
    private val one = MixEpisode("opaque:first", MixPoint(1, 1))
    private val two = MixEpisode("opaque:second", MixPoint(1, 2))
    private val three = MixEpisode("opaque:third", MixPoint(2, 1))
    private val rows = listOf(three, one, two)
    private val mix = SeriesMix("Weekends", shows.map { MixShow(it.key) })

    private fun picker(
        saved: () -> List<MixSeries> = { shows },
        current: () -> Boolean = { true },
        episodes: suspend (MixSeries) -> List<MixEpisode> = { rows },
    ) = SeriesMixPicker(current, { saved() }, episodes, nextInt = { 0 })

    @Test fun previewAndRedrawDoNotAdvanceAndPlayRotatesPerSeriesThenWraps() = runBlocking<Unit> {
        val p = picker()
        val first = checkNotNull(p.draw(mix))
        assertEquals(a, first.series)
        assertEquals(one, first.episode)
        assertEquals(b, p.draw(mix, first)?.series)
        assertEquals(first, p.draw(mix))
        val played = first.advanced()
        assertEquals(a.key, played.lastShow)
        assertEquals(one.point, played.shows.first().last)
        assertNull(played.shows[1].last)
        var current = played
        repeat(2) { current = checkNotNull(p.draw(current)).advanced() }
        assertEquals(two, p.draw(current)?.episode)
        repeat(6) { current = checkNotNull(p.draw(current)).advanced() }
        assertEquals(one, p.draw(current)?.episode)
    }

    @Test fun shuffleAvoidsLastUnwatchedSkipsWatchedAndUnavailableSeriesDoNotStall() = runBlocking<Unit> {
        val modes = mix.copy(shows = listOf(MixShow(a.key, MixMode.SHUFFLE, one.point),
            MixShow(b.key, MixMode.UNWATCHED, one.point), MixShow(c.key, MixMode.UNWATCHED)))
        val p = picker { if (it == c) rows.map { row -> row.copy(watched = true) } else listOf(one, two.copy(watched = true), three) }
        val shuffled = checkNotNull(p.draw(modes))
        assertEquals(two.point, shuffled.episode.point)
        val unseen = checkNotNull(p.draw(shuffled.advanced()))
        assertEquals(b, unseen.series)
        assertEquals(three, unseen.episode)
        assertEquals(a, p.draw(unseen.advanced())?.series)
        assertEquals(b, picker({ listOf(b, c) }).draw(mix)?.series)
        assertNull(picker({ listOf(c) }).draw(mix))
        assertEquals(c, picker { if (it == c) rows else emptyList() }.draw(mix)?.series)
    }

    @Test fun missingAiredEvidenceAmbiguousTargetsSpecialsAndUnsafeIdsAreNotChosen() = runBlocking<Unit> {
        val bad = listOf(
            one.copy(point = MixPoint(0, 2)), two.copy(point = MixPoint(2, 0)),
            three.copy(available = false), one.copy(id = " ", point = MixPoint(3, 1)),
            one.copy(id = "https://invalid.example/key", point = MixPoint(4, 1)),
            one.copy(id = "ambiguous"), two.copy(id = "ambiguous"),
            one.copy(id = "one-a", point = MixPoint(5, 1)), one.copy(id = "one-b", point = MixPoint(5, 1)),
        )
        assertNull(picker { bad }.draw(mix))
        assertNull(picker { listOf(one, one.copy(available = false)) }.draw(mix))
        assertFalse(MixSeries("https://example.invalid/token", "No").eligible())
        assertFalse(MixSeries("tt3", "\u202eHidden").eligible())
        assertTrue(MixSeries("provider:123", "Тест").eligible())
    }

    @Test fun launchChecksCurrentMembershipTitleIdentityEpisodeAndWatchStatusAgain() = runBlocking<Unit> {
        var saved = shows
        val p = picker({ saved })
        val preview = checkNotNull(p.draw(mix.copy(shows = mix.shows.map { it.copy(mode = MixMode.UNWATCHED) })))
        assertTrue(preview.matches(a.id, one.id, rows))
        assertFalse(preview.matches(b.id, one.id, rows))
        assertFalse(preview.matches(a.id, two.id, rows))
        assertFalse(preview.matches(a.id, one.id, listOf(one.copy(watched = true))))
        assertFalse(preview.matches(a.id, one.id, listOf(one.copy(available = false))))
        assertFalse(preview.matches(a.id, one.id, listOf(one.copy(point = MixPoint(8, 4)))))
        assertTrue(p.admits(preview))
        saved = listOf(b, c)
        assertFalse(p.admits(preview))
    }

    @Test fun cancellationOrOwnerRetirementDuringASlowReadCannotPublishAnEpisode() = runBlocking<Unit> {
        var active = true
        val revoked = picker(current = { active }) { active = false; rows }
        assertTrue(runCatching { revoked.draw(mix) }.isFailure)
        val started = CompletableDeferred<Unit>()
        val unblock = CompletableDeferred<Unit>()
        val slow = picker { withContext(NonCancellable) { started.complete(Unit); unblock.await(); rows } }
        var emitted = false
        val job = async { slow.draw(mix); emitted = true }
        started.await()
        job.cancel()
        unblock.complete(Unit)
        assertTrue(runCatching { job.await() }.exceptionOrNull() is CancellationException)
        assertFalse(emitted)
    }

    @Test fun editingReordersRenamesAndDeletesWithoutResettingUnchangedShows() = runBlocking<Unit> {
        val played = checkNotNull(picker().draw(mix)).advanced()
        val updated = played.edited("Evenings", listOf(played.shows[2], played.shows[0]))
        assertEquals(one.point, updated.shows[1].last)
        assertEquals(c, picker().draw(updated)?.series)
        assertNull(played.edited("Removed", played.shows.drop(1)).lastShow)
        val saved = emptyList<SeriesMix>().replaceMix(null, played).replaceMix(played, updated)
        assertEquals(listOf(updated), saved)
        assertTrue(saved.replaceMix(updated, null).isEmpty())
        assertThrows(IllegalArgumentException::class.java) { saved.replaceMix(played, null) }
        assertThrows(IllegalArgumentException::class.java) { saved.replaceMix(null, mix.copy(name = "evenings")) }
    }

    @Test fun duplicateOversizedAndUnsafeMixesAreRejected() {
        for (name in listOf(" ", "x".repeat(61), "Click\nnow", "Hi\u202e", "\u200e", "https://invalid.example/")) {
            assertThrows(IllegalArgumentException::class.java) { mix.copy(name = name) }
        }
        assertThrows(IllegalArgumentException::class.java) { mix.copy(shows = List(2) { mix.shows.first() }) }
        assertThrows(IllegalArgumentException::class.java) { mix.copy(shows = mix.shows.take(1)) }
        assertThrows(IllegalArgumentException::class.java) { mix.copy(shows = (1..21).map { MixShow(MixSeries("tt$it", "X").key) }) }
        val full = (1..20).map { mix.copy(name = "Mix $it") }
        assertThrows(IllegalArgumentException::class.java) { full.replaceMix(null, mix) }
    }

    @Test fun scopedNativePrincipalOpensOnlyItsRosterAndDeletionFindsTheBook() = runBlocking<Unit> {
        val id = "6d82a880-eae5-4a56-80b1-07bd9cea2221"
        val principal = "account.$id"
        assertEquals(id, seriesMixAccount(principal, id))
        assertNull(seriesMixAccount(principal, id.dropLast(1) + "0"))
        assertNull(seriesMixAccount(id, id))
        assertNull(seriesMixAccount(principal, principal))
        assertNull(seriesMixAccount("account.", ""))
        assertNull(seriesMixAccount("account.00000000-0000-0000-0000-000000000001", "0-0-0-0-1"))
        val rosterId = id.uppercase()
        val root = Files.createTempDirectory("mix-roster").toFile()
        try {
            val account = requireNotNull(seriesMixAccount(principal, rosterId))
            val file = seriesMixFile(root, account, "home")
            val store = SeriesMixStore { file }
            assertTrue(store.replace(emptyList(), listOf(mix)) { true })
            assertEquals(listOf(mix), store.read())
            forgetSeriesMixes(root, rosterId, "home")
            assertFalse(file.exists())
            assertEquals(emptyList<SeriesMix>(), store.read())
        } finally {
            root.deleteRecursively()
        }
    }

    @Test fun viewerFilesAreScopedAndProfileRemovalOnlyForgetsThatProfile() = runBlocking<Unit> {
        val root = Files.createTempDirectory("mix-viewers").toFile()
        try {
            val files = listOf("account-a" to "child-a", "account-b" to "child-a", "account-a" to "child-b")
                .map { (account, profile) -> seriesMixFile(root, account, profile) }
            assertEquals(3, files.distinct().size)
            assertTrue(files.none { "account-" in it.name || "child-" in it.name })
            files.forEach { file -> assertTrue(SeriesMixStore { file }.replace(emptyList(), listOf(mix)) { true }) }
            val interrupted = File(files[0].parentFile, files[0].name + ".pending")
            interrupted.writeBytes(files[0].readBytes())
            forgetSeriesMixes(root, "account-a", "child-a")
            assertFalse(interrupted.exists())
            assertEquals(listOf(false, true, true), files.map { it.exists() })
        } finally {
            root.deleteRecursively()
        }
    }

    @Test fun viewerRetiredDuringTheWriteCannotPublishOrLeaveAPendingFile() = runBlocking<Unit> {
        val root = Files.createTempDirectory("mix-retired").toFile()
        try {
            val file = File(root, "book")
            val original = listOf(mix)
            assertTrue(SeriesMixStore { file }.replace(emptyList(), original) { true })
            var lookups = 0
            val store = SeriesMixStore { lookups++; file }
            assertFalse(store.replace(original, listOf(mix.copy(name = "Stale"))) { lookups < 2 })
            assertEquals(original, SeriesMixStore { file }.read())
            assertFalse(File(root, "book.pending").exists())
        } finally {
            root.deleteRecursively()
        }
    }

    @Test fun localRoundTripRejectsStaleWritesAndCorruptDataAndStoresNoProviderDetails() = runBlocking<Unit> {
        val root = Files.createTempDirectory("series-mix").toFile()
        try {
            val file = File(root, "one")
            val store = SeriesMixStore { file }
            val new = listOf(checkNotNull(picker().draw(mix)).advanced())
            assertTrue(store.read().isEmpty())
            assertTrue(store.replace(emptyList(), new) { true })
            assertEquals(new, SeriesMixStore { file }.read())
            assertTrue(SeriesMixStore { File(root, "two") }.read().isEmpty())
            assertFalse(store.replace(emptyList(), listOf(mix)) { true })
            assertFalse(store.replace(new, emptyList()) { false })
            assertEquals(new, store.read())
            val bytes = file.readBytes()
            assertFalse(listOf(a.id, a.title, one.id).any { it in String(bytes, Charsets.ISO_8859_1) })
            file.writeBytes(bytes + 6)
            assertTrue(runCatching { store.read() }.isFailure)
            assertTrue(runCatching { store.replace(new, emptyList()) { true } }.isFailure)
            assertTrue(file.readBytes().contentEquals(bytes + 6))
            file.writeBytes(bytes)
            assertTrue(store.replace(new, emptyList()) { true })
            assertTrue(store.read().isEmpty())
        } finally {
            root.deleteRecursively()
        }
    }
}
