package com.vortx.android.ui.episodes

import com.vortx.android.model.Episode
import com.vortx.android.model.LibraryItemInfo
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import java.io.File
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class WholeEpisodeTest {
    @get:Rule val temporary = TemporaryFolder()
    private val series = "tt9100021"
    private fun row(n: Int, season: Int = 1, title: String = "Recap • Filler") =
        Episode("$series:$season:$n", title, season, n)
    private val episodes = (1..5).map { row(it) }
    private val defaults = EpisodeBook()
    private fun index(rows: List<Episode> = episodes, book: EpisodeBook = defaults, resume: String? = null) =
        EpisodeIndex(series, rows, book, resume)
    private val labels = index().edited(row(2), WholeKind.RECAP)!!.let {
        index(book = it).edited(row(3), WholeKind.FILLER)!!
    }

    @Test fun libraryTicksDoNotRetirePreloadsOrRemoveResumeProtection() {
        fun page(number: Int, offset: Long) = MetaDetail(series, MediaType.SERIES, "Series",
            videos = episodes.map { it.copy() },
            libraryItem = LibraryItemInfo(series, false, false, row(number).id, offset, 600_000, 0))
        val initial = page(1, 125_000)
        val live = initial.refreshingLibrary(page(1, 145_000))
        val playing = row(1).id
        assertSame(initial.videos, live.videos)
        assertEquals(145_000L, live.libraryItem!!.timeOffsetMs)
        assertTrue(initial.sameEpisodeProgress(live, playing))
        assertFalse(initial.sameEpisodeProgress(live.copy(watchedVideoIds = setOf(row(2).id)), playing))
        assertFalse(initial.sameEpisodeProgress(live.copy(videos = live.videos.toList()), playing))
        assertFalse(initial.sameEpisodeProgress(live, row(2).id))
        assertTrue(EpisodeVisit(initial, playing).accepts(live))
        val cold = EpisodeVisit(initial.copy(libraryItem = null), playing)
        assertTrue(cold.accepts(live))
        val skip = labels.copy(recap = EpisodeRule(omit = true))
        val handoff = EpisodeAdvance(index(initial.videos, skip, cold.resume)) { cold.accepts(live) }
        val requested = handoff.next(live.videos, playing)!!.id
        assertEquals(row(3).id, requested)
        assertTrue(handoff.accepts(live.videos, playing, requested, deliberate = false))
        assertTrue(handoff.accepts(live.videos, playing, row(2).id, deliberate = true))
        val paused = EpisodeVisit(initial.refreshingLibrary(page(2, 20_000)), playing)
        assertTrue(paused.accepts(live))
        assertTrue(paused.accepts(live.copy(libraryItem = null)))
        val rules = labels.copy(recap = EpisodeRule(omit = true))
        val gate = EpisodeAdvance(index(initial.videos, rules, paused.resume)) { paused.accepts(live) }
        assertEquals(row(2), gate.next(live.videos, playing))
        assertFalse(paused.accepts(initial.refreshingLibrary(page(3, 42_000))))
        val prior = EpisodeVisit(initial.refreshingLibrary(page(5, 15_000)), playing)
        prior.mounted(requested, live)
        assertTrue(prior.accepts(live))
        val nextProgress = initial.refreshingLibrary(page(3, 20_000))
        assertFalse(cold.accepts(nextProgress))
        assertTrue(cold.accepts(nextProgress, requested))
        assertFalse(cold.accepts(nextProgress))
        cold.mounted(requested, nextProgress)
        assertTrue(cold.accepts(nextProgress))
        assertTrue(prior.accepts(nextProgress))
        prior.mounted(requested, nextProgress)
        assertEquals(row(5).id, prior.resume)
        assertFalse(prior.accepts(live))
        assertTrue(prior.accepts(nextProgress))
        val changed = initial.refreshingLibrary(live.copy(videos = episodes.dropLast(1)))
        assertFalse(paused.accepts(changed))
        assertFalse(paused.accepts(live.copy(id = "tt2")))
        assertFalse(paused.accepts(live.withEpisodeChoices { episodes }))
    }

    @Test fun shuffleExcludesBothHiddenAndOmittedLabelsWithoutChangingTheManualList() {
        val mixed = labels.copy(recap = EpisodeRule(hide = true), filler = EpisodeRule(omit = true))
        val plan = index(book = mixed)
        assertEquals(setOf(row(2).id, row(3).id), plan.shuffleExclusions())
        val changed = index(episodes + row(2), mixed, resume = row(2).id)
        assertEquals(setOf(row(2).id, row(3).id), changed.shuffleExclusions())
        assertEquals(episodes.filterNot { it == row(2) }, plan.visible(episodes))
        assertEquals(row(2), plan.next(row(1).id))
        assertTrue(index(book = labels).shuffleExclusions().isEmpty())
    }

    @Test fun labelsAreManualAndVisibilityDoesNotControlAutomaticAdvance() {
        assertEquals(episodes, index().visible(episodes))
        assertNull(index().kind(row(2)))
        assertEquals(WholeKind.RECAP, index(book = labels).kind(row(2)))
        assertEquals(episodes, index(book = labels).visible(episodes))
        assertEquals(row(2), index(book = labels).next(row(1).id))
        val mixed = labels.copy(recap = EpisodeRule(hide = true), filler = EpisodeRule(omit = true))
        val plan = index(book = mixed)
        assertEquals(episodes - row(2), plan.visible(episodes))
        assertEquals(row(2), plan.next(row(1).id))
        assertEquals(row(4), plan.next(row(2).id))
        assertEquals(episodes - row(2), plan.visible(episodes.reversed()).reversed())
        val undone = plan.edited(row(2), null)!!
        assertNull(index(book = undone).kind(row(2)))
        assertEquals(WholeKind.FILLER, index(book = undone).kind(row(3)))
        assertEquals(mixed.copy(labels = emptyMap()), plan.clearSeries())
        assertEquals(episodes, index(book = mixed, resume = row(2).id).visible(episodes))
    }

    @Test fun crossingRequiresEveryHopAndNeverSkipsAResumeOrWraps() {
        val omit = EpisodeRule(hide = true, omit = true)
        val both = labels.copy(recap = omit, filler = omit)
        assertEquals(row(4), index(episodes.reversed(), both).next(row(1).id))
        assertEquals(row(3), index(book = both, resume = row(3).id).next(row(1).id))
        assertNull(index(episodes.take(3), both).next(row(1).id))
        assertNull(index(episodes - row(4), both).next(row(1).id))
        assertEquals(row(1, 2), index(episodes.take(3) + row(1, 2), both).next(row(1).id))
        assertNull(index(episodes.take(3) + row(2, 2), both).next(row(1).id))
        assertNull(index(episodes.take(3) + row(1, 3), both).next(row(1).id))
        assertNull(index(episodes + row(4).copy(id = "alias"), both).next(row(1).id))
        assertNull(index(episodes + row(4).copy(episode = 11), both).next(row(1).id))
        for (bad in listOf(row(3).copy(released = "TBD"), row(3).copy(released = "2099-01-01"),
                row(3).copy(id = "tt9876543:1:3"), row(3).copy(hasExplicitSeason = false),
                row(3).copy(hasExplicitEpisode = false), row(3).copy(id = "mixed"))) {
            assertNull(index(episodes - row(3) + bad, both).next(row(1).id))
        }
    }

    @Test fun onlyOneExactRegularEpisodeIsEditableAndAChangeOfIdentityDoesNotInherit() {
        val first = row(1)
        for (bad in listOf(row(0), row(1, 0), row(2).copy(hasExplicitSeason = false),
                row(2).copy(hasExplicitEpisode = false), row(2).copy(id = "tt9100021:1:1"),
                row(2).copy(id = "tt9100021:1:2-3"), row(2).copy(released = "TBA"),
                row(2).copy(id = "tt1234567:1:2"), row(2).copy(id = ""))) {
            val list = listOf(first, bad)
            assertNull(index(list, labels).edited(bad, WholeKind.FILLER))
            assertNull(index(list, labels).kind(bad))
        }
        assertNull(index(episodes + row(2).copy(id = "alt")).edited(row(2), WholeKind.RECAP))
        assertNull(index(episodes + row(2).copy(season = 2)).edited(row(2), WholeKind.RECAP))
        assertNull(index().edited(row(8), WholeKind.FILLER))
        assertNull(EpisodeIndex("tt9020031", episodes, labels).kind(row(2)))
        assertNull(index(book = labels).kind(row(2).copy(id = "tt9100021:1:8")))
        val anime = Episode("kitsu:12:7", "A", 1, 7)
        val animeIndex = EpisodeIndex("kitsu:12", listOf(anime), labels)
        val extra = animeIndex.edited(anime, WholeKind.RECAP)!!
        val cleared = index(book = extra).clearSeries()
        assertEquals(WholeKind.RECAP, EpisodeIndex("kitsu:12", listOf(anime), cleared).kind(anime))
        assertNull(index(book = cleared).kind(row(2)))
    }

    @Test(timeout = 8000) fun aLongContiguousRunIsIterativeAndPreservesTheInput() {
        val rows = (1..10_000).map { row(it) }
        val old = index(rows)
        val marks = rows.drop(1).dropLast(1).associate { requireNotNull(old.key(it)) to WholeKind.RECAP }
        val plan = index(rows, defaults.copy(recap = EpisodeRule(true, true), labels = marks))
        assertEquals(rows.last(), plan.next(rows.first().id))
        assertEquals(listOf(rows.first(), rows.last()), plan.visible(rows))
        assertEquals(10_000, rows.size)
    }

    @Test fun localPersistenceRejectsOldEditorsAndSeparatesAccountProfileAndDeletedViewers() = runBlocking {
        val root = temporary.root
        val store = EpisodeBookStore(root, "account-1", "user-23")
        val second = EpisodeBookStore(root, "account-1", "user-23")
        val old = store.read()
        assertEquals(defaults, old)
        assertFalse(store.save(old, labels) { false })
        assertTrue(store.save(old, labels) { true })
        assertEquals(labels, second.read())
        assertFalse(second.save(old, defaults) { true })
        assertEquals(defaults, EpisodeBookStore(root, "account-2", "user-23").read())
        assertEquals(defaults, EpisodeBookStore(root, "account-1", "user-24").read())
        val files = root.walk().filter(File::isFile).toList()
        assertEquals(1, files.size)
        assertFalse(files.single().readText().contains(series))
        assertFalse(files.single().path.contains("account-1"))
        val denied = EpisodeBookStore(root, "account-1", "user-23")
        var reads = 0
        assertFalse(denied.save(labels, defaults) {
            if (++reads == 2) forgetEpisodeBook(root, "account-1", "user-23")
            true
        })
        assertEquals(defaults, store.read())
        assertTrue(root.walk().none(File::isFile))
        assertTrue(store.save(defaults, labels) { true })
        assertTrue(store.save(labels, defaults) { true })
        assertTrue(root.walk().none(File::isFile))
    }

    @Test fun unknownOrCorruptStorageNeverSilentlyOverwrites() = runBlocking {
        val store = EpisodeBookStore(temporary.root, "account", "profile")
        assertTrue(store.save(defaults, labels) { true })
        val file = temporary.root.walk().single(File::isFile)
        val bytes = file.readBytes()
        for (bad in listOf(bytes.copyOf(4), bytes + 1, bytes.clone().also { it[0] = 99 })) {
            file.writeBytes(bad)
            assertTrue(runCatching { store.read() }.isFailure)
            assertTrue(runCatching { store.save(defaults, labels) { true } }.getOrDefault(false).not())
            assertArrayEquals(bad, file.readBytes())
        }
    }

    @Test fun automaticAndManualTargetsRemainDistinctAndAnExpiredVisitNeverAuthorizesTheNextHop() {
        var live = true
        val rules = index(book = labels.copy(recap = EpisodeRule(omit = true)))
        val gate = EpisodeAdvance(rules) { live }
        val from = row(1).id
        assertEquals(row(3), gate.next(episodes, from))
        assertTrue(gate.accepts(episodes, from, row(3).id, deliberate = false))
        assertTrue(gate.accepts(episodes, from, row(2).id, deliberate = true))
        assertFalse(gate.accepts(episodes, from, row(2).id, deliberate = false))
        assertFalse(gate.accepts(episodes, from, row(4).id, deliberate = true))
        assertFalse(gate.accepts(episodes.toList(), from, row(3).id, deliberate = false))
        live = false
        assertNull(gate.next(episodes, from))
        assertFalse(gate.accepts(episodes, from, row(3).id, deliberate = true))
        assertFalse(gate.accepts(episodes, from, row(2).id, deliberate = true))
    }

    @Test fun aVisitRevokedDuringSelectionCannotPublishOrCarryItsJumpIntoContinueWatching() {
        val rules = index(book = labels.copy(recap = EpisodeRule(omit = true)))
        var checks = 0
        val moving = EpisodeAdvance(rules) { ++checks == 1 }
        assertNull(moving.next(episodes, row(1).id))
        checks = 0
        assertFalse(moving.accepts(episodes, row(1).id, row(3).id, deliberate = false))
        val model = File("src/main/kotlin/com/vortx/android/ui/viewmodel/DetailViewModel.kt").readText()
        val record = model.substringAfter("private fun recordPreparedPick(").substringBefore("PreparedEpisodePickStore(app).record(")
        assertTrue(record.contains("automaticSuccessor(videos, origin)?.id != target.id"))
        val visit = model.substringAfter("internal var episodeAdvance:").substringBefore("internal fun canUseEpisodeChoices")
        assertTrue(visit.contains("invalidateWarmNextSource()"))
    }

    @Test fun oneAbsoluteAndOneNumberedIdentityCannotInheritEachOthersMarks() {
        val absolute = Episode("kitsu:1:8", "A", 1, 8)
        val numbered = absolute.copy(id = "kitsu:1:1:8")
        val marked = EpisodeIndex("kitsu:1", listOf(absolute), defaults).edited(absolute, WholeKind.RECAP)!!
        assertNull(EpisodeIndex("kitsu:1", listOf(numbered), marked).kind(numbered))
        assertNull(EpisodeIndex("kitsu:1", listOf(absolute, numbered), marked).kind(absolute))
    }

    @Test fun cancellationAtFinalAdmissionCannotLeaveAFileOrPublishChanges() = runBlocking {
        val store = EpisodeBookStore(temporary.root, "owner", "viewer")
        val job = launch {
            var checks = 0
            store.save(defaults, labels) {
                if (++checks == 2) cancel()
                true
            }
        }
        job.join()
        assertTrue(job.isCancelled)
        assertEquals(defaults, store.read())
        assertTrue(temporary.root.walk().none(File::isFile))
    }

    @Test fun pendingAndDisposedVisitsCannotAdmitTheDefaultWhileWaitingForProfileChoices() {
        val waiting = EpisodeAdvance(null) { true }
        assertNull(waiting.next(episodes, row(1).id))
        assertFalse(waiting.accepts(episodes, row(1).id, row(2).id, deliberate = false))
        val resolved = EpisodeAdvance(index(book = labels.copy(recap = EpisodeRule(omit = true)))) { true }
        assertEquals(row(3), resolved.next(episodes, row(1).id))
        resolved.retire()
        assertFalse(resolved.accepts(episodes, row(1).id, row(3).id, deliberate = true))
    }
}
