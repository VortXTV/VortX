package com.vortx.android.ui.library

import com.vortx.android.usenet.RecoveryFiles
import org.junit.Assert.*
import org.junit.Test

class LocalRepairTest {
    private val first = RepairCopy("a".repeat(64), "b".repeat(64), 500, document = false)
    private val second = first.copy(slot = "c".repeat(64), proof = "d".repeat(64))
    private val film = RepairTarget("tt1234567", "A film")
    private val one = RepairTarget("tt1234568", "A show", "tt1234568:1:1", 1, 1, "Pilot")
    private val two = one.copy(video = "tt1234568:1:2", episode = 2, episodeName = "Finale")
    private val targets = listOf(film, one, two)
    private val empty = RepairBook(emptyList())

    @Test fun editionsRemainIndependentAndUndoSurvivesRelaunchWithoutLeakingMetadata() {
        val book = empty.match(first, one, targets)!!.match(second, one, targets)!!.match(first, two, targets)!!
        val raw = book.encode()
        for (secret in listOf("tt1234568", "A show", "Pilot", "Finale", "S1E", "file:", "/")) assertFalse(secret in raw)
        val relaunched = RepairBook.read(raw)
        assertEquals(book, relaunched)
        assertEquals(two.key, relaunched.link(first)?.target)
        assertEquals(one.key, relaunched.link(second)?.target)
        val undo = relaunched.undo(first, targets)!!
        assertEquals(one.key, undo.link(first)?.target)
        assertNull(undo.undo(first, targets)!!.link(first))
        assertEquals(one.key, undo.undo(first, targets)!!.link(second)?.target)
    }

    @Test fun missingReplacedAndRetiredCannotBorrowTheSavedMatch() {
        val book = empty.match(first, film, targets)!!
        val changed = first.copy(proof = second.proof)
        assertEquals(RepairState.READY, book.state(first.slot, first))
        assertEquals(RepairState.REPLACED, book.state(first.slot, changed))
        assertEquals(RepairState.MISSING, book.state(first.slot, null))
        assertEquals(RepairState.REPLACED, book.state(first.slot, null, unverifiedBytes = 499))
        assertEquals(RepairState.REPLACED, book.state(first.slot, null, unverifiedBytes = 0))
        assertEquals(RepairState.UNAVAILABLE, book.state(first.slot, null, unverifiedBytes = 500))
        assertEquals(RepairState.UNAVAILABLE, empty.state(first.slot, null, unverifiedBytes = 499))
        assertEquals(RepairState.RETIRED, book.state(first.slot, first, retired = true))
        assertNull(book.link(changed))
        assertNull(book.undo(changed, targets))
        assertNull(book.match(changed, one, targets))
        assertNull(book.link(second))
        assertNull(RepairBook.read(null).link(first))
    }

    @Test fun conflictingEpisodesAndStaleChoicesCannotBeAppliedOrRestored() {
        val renamed = two.copy(episodeName = "Corrected")
        assertNull(empty.match(first, two, listOf(renamed)))
        assertNull(empty.match(first, one, listOf(one, one.copy(video = "other"))))
        assertNull(empty.match(first, two, listOf(two, two.copy(episode = 3))))
        for (wrong in listOf(one.copy(video = "tt1234569:1:1"), one.copy(episode = 2),
                one.copy(season = null), film.copy(video = "other"))) {
            assertNull(empty.match(first, wrong, listOf(wrong)))
        }
        val matched = empty.match(first, one, targets)!!.match(first, two, targets)!!
        assertNull(matched.undo(first, listOf(two)))
        assertNull(matched.match(first, two, targets))
    }

    @Test fun onlyAnExplicitIdenticalDocumentCanReconnectAndNoDestinationCanBeOverwritten() {
        val chosen = first.copy(document = true)
        val moved = chosen.copy(slot = second.slot)
        val book = empty.match(chosen, film, targets)!!
        val original = book.link(chosen)!!
        assertEquals(RepairState.RESELECT, book.state(chosen.slot, null))
        assertNull(book.reconnect(original, moved.copy(proof = second.proof), targets))
        assertNull(book.reconnect(original, moved.copy(bytes = 501), targets))
        assertNull(book.reconnect(original, moved, listOf(one)))
        assertNull(book.reconnect(original, first, targets))
        assertNull(book.match(moved, one, targets)!!.reconnect(original, moved, targets))
        val restored = book.reconnect(original, moved, targets)!!
        assertEquals(film.key, restored.link(moved)?.target)
        assertNull(restored.link(chosen))
        assertEquals(empty, restored.undo(moved, targets))
    }

    @Test fun staleStorageCancellationAndViewerChangesFailBeforePublication() {
        val next = empty.match(first, one, targets)!!
        var saved: String? = null
        var allowed = true
        var observed = first
        fun write() = empty.publish(next, first, { allowed }, { observed }, { saved }) {
            saved = it
            true
        }
        observed = second
        assertFalse(write())
        observed = first
        allowed = false
        assertFalse(write())
        assertNull(saved)
        allowed = true
        assertFalse(empty.publish(next, first, { allowed }, { first }, { allowed = false; saved }) { fail(); true })
        allowed = true
        assertTrue(write())
        assertFalse(write())
        assertEquals(next, RepairBook.read(saved))
        assertThrows(IllegalArgumentException::class.java) { RepairBook.read(next.encode() + "\nbad") }
        assertThrows(IllegalArgumentException::class.java) { RepairBook.read("v2|unknown") }
    }

    private class Video : RecoveryFiles.Handle {
        override val number = 1
        val media = ByteArray(640_000).also { "ftyp".toByteArray().copyInto(it, 4) }
        var info = RecoveryFiles.Stamp(1, 2, media.size.toLong(), 1, 0, 1, 0, 0x180, 888, 1, true, true, false, 0, 0)
        var reads = 0
        var change = false
        override fun stamp() = info
        override fun close() = Unit
        override fun readAt(position: Long, bytes: ByteArray, offset: Int, count: Int): Int {
            reads++
            if (change) info = info.copy(inode = 42)
            val start = position.toInt()
            val available = minOf(count, media.size - start, 74_311)
            if (available <= 0) return 0
            media.copyInto(bytes, offset, start, start + available)
            return available
        }
    }

    @Test fun wholeDocumentFingerprintCatchesSameNameSameSizeInteriorChangeAndRevocation() {
        val video = Video()
        val first = repairFingerprint(video) { true }
        assertNotNull(first)
        video.media[300_000] = 1
        assertNotEquals(first, repairFingerprint(video) { true })
        video.reads = 0
        assertNull(repairFingerprint(video) { video.reads < 2 })
        assertEquals(2, video.reads)
        video.change = true
        assertNull(repairFingerprint(video) { true })
        video.change = false
        video.info = video.info.copy(access = 2)
        assertNull(repairFingerprint(video) { true })
        video.info = video.info.copy(access = 0, whole = false)
        assertNull(repairFingerprint(video) { true })
        video.info = video.info.copy(whole = true)
        video.media[5] = 0
        assertNull(repairFingerprint(video) { true })
    }

    @Test fun aSavedEpisodeIdentifiesOnlyItsSeriesForACacheLookupAndNeverAnAmbiguousMovie() {
        assertTrue(one.key.startsWith(repairDigest("title", one.id)))
        assertFalse(one.key.startsWith(repairDigest("title", film.id)))
        assertNotEquals(one.key, two.key)
        assertNull(empty.match(first, film, listOf(film, film.copy(id = "tt1122334", video = "tt1122334"))))
        assertNotNull(empty.match(first, film, listOf(film, film.copy(id = "tt1122334", video = "tt1122334", year = "2020"))))
    }

    @Test fun explicitlyNumberedSpecialsCanBeChosenButSeasonFallbacksCannot() {
        val special = one.copy(season = 0, video = "tt1234568:0:1")
        assertNotNull(empty.match(first, special, listOf(special)))
        for (bad in listOf(special.copy(video = "tt1234568:1:1"), special.copy(video = "other"),
            special.copy(video = "tt1234568:0:0", episode = 0), special.copy(season = null))) {
            assertNull(empty.match(first, bad, listOf(bad)))
        }
    }

    @Test fun clearingOnlyTheExactOldLinkNeverRevivesOrTouchesAReplacement() {
        val book = empty.match(first, film, targets)!!.match(second, two, targets)!!
        val saved = book.link(first)!!
        val after = book.forget(saved)!!
        assertNull(after.link(first))
        assertEquals(book.link(second), after.link(second))
        assertNull(after.forget(saved))
        assertNull(book.match(first, one, targets)!!.forget(saved))
    }

    @Test fun sameIdentifierWithChangedTitleYearOrEpisodeAfterRelaunchCannotSilentlyRelink() {
        val selected = first.copy(document = true)
        for ((before, replacement) in listOf(film to film.copy(name = "Unrelated film"),
            film to film.copy(year = "2024"), one to one.copy(episodeName = "Unrelated episode"),
            one to one.copy(name = "Unrelated series"))) {
            val saved = RepairBook.read(empty.match(selected, before, targets)!!.encode())
            val link = saved.link(selected)!!
            val fresh = listOf(replacement, two)
            assertNotEquals(link.target, replacement.key)
            assertNull(saved.reconnect(link, selected.copy(slot = second.slot), fresh))
            val rematched = saved.match(selected, two, targets)!!
            assertNull(RepairBook.read(rematched.encode()).undo(selected, fresh))
        }
    }

    @Test fun conflictingSourcesForOneIdentityAreRejectedRegardlessOfOrder() {
        val download = RepairTitle("tt1234567", "Cinema", null, false)
        val save = download.copy(year = "2021")
        assertEquals(listOf(save), listOf(download, save, save).repairTitles())
        for (same in listOf(save.copy(year = "1990"), save.copy(name = "Another"), save.copy(series = true))) {
            assertTrue(listOf(same, save).repairTitles().isEmpty())
            assertTrue(listOf(save, same).repairTitles().isEmpty())
        }
        val twin = save.copy(id = "tt1234568")
        assertTrue(listOf(twin, save).repairTitles().isEmpty())
        assertEquals(2, listOf(twin.copy(year = "1991"), save).repairTitles().size)
        val conflict = film.copy(name = "Another")
        assertNull(empty.match(first, film, listOf(film, conflict)))
    }

    @Test fun localPickerRejectsOtherProvidersTreesAndAppDirectories() {
        val authority = "com.android.externalstorage.documents"
        assertTrue(repairDocumentAllowed(authority, "primary:Movies/Untitled.mp4"))
        assertTrue(repairDocumentAllowed(authority, "A123-b123:Movies/Episode.mkv"))
        assertFalse(repairDocumentAllowed("another.app", "primary:Movies/Untitled.mp4"))
        for (value in listOf("primary:Android/data/other.mp4", "primary:Movies/../private.mp4",
            "primary:Movies/series.m3u8", "primary:Movies/film.mp4/", "primary:Movies/film.mp4?query",
            "network:Movies/film.mp4", "primary:Movies/Thumb.jpg")) assertFalse(repairDocumentAllowed(authority, value))
    }
}
