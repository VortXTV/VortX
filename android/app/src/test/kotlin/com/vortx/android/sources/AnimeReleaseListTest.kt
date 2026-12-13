package com.vortx.android.sources

import com.vortx.android.engine.EngineState
import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import java.io.File
import java.lang.reflect.Modifier
import org.junit.Assert.*
import org.junit.Test

class AnimeReleaseListTest {
    private val hash = "ab".repeat(20)
    private val title = "tt0123456"
    private val video = "$title:1:2"
    private val target = "series $video"
    private val line = "$target $hash 0"
    private val picks = requireNotNull(AnimeReleaseList.parse("Fixture picks\n$line\nmovie $title $hash 3"))

    private fun row(index: String, name: String = "Release", extra: String = ""): StreamSource =
        EngineState.parseStreamGroups(
            """{"streams":[{"request":{"base":"https://fixture.invalid"},"content":{"type":"Ready",
              "content":[{"name":"$name","infoHash":"$hash","fileIdx":$index$extra}]}}]}""",
        ).single().streams.single()

    @Test fun strictAttributedImportStoresDigestsOnly() {
        assertEquals(picks, AnimeReleaseList.decode(picks.encode()))
        assertFalse(picks.encode().contains(hash))
        assertFalse(picks.encode().contains(title))
        assertNull(AnimeReleaseList.decode(picks.encode() + "\nbroken"))
        assertNull(AnimeReleaseList.parse(line))
        for (bad in listOf("https://fixture.invalid", "/private/path", "A@example.org", "X\nY", "", "X".repeat(33))) {
            assertNull(AnimeReleaseList.parse("$bad\n$line"))
        }
        for (bad in listOf("$target $hash", "movie $video $hash 0", "series $title $hash 0", "$target .* 1",
            "$target $hash -1", "$target $hash 1.5", "$target $hash 2147483648", line, line.uppercase())) {
            assertNull(AnimeReleaseList.parse("Fixture picks\n$line\n$bad"))
        }
        fun input(count: Int) = "Fixture picks\n" + (1..count).joinToString("\n") { "$target $hash $it" }
        assertEquals(100, AnimeReleaseList.parse(input(100))?.entries?.size)
        assertNull(AnimeReleaseList.parse(input(101)))
        assertNull(AnimeReleaseList.parse("Fixture picks\n$line\n" + " ".repeat(16384)))
        assertNotEquals(animeViewerKey("ab", "c"), animeViewerKey("a", "bc"))
        assertNotEquals(animeViewerKey("A", "p"), animeViewerKey("B", "p"))
        assertNotEquals(animeViewerKey("A", "p"), animeViewerKey("A", "q"))
        assertNotEquals(animeViewerKey("A", "p", "one"), animeViewerKey("A", "p", "two"))
    }

    @Test fun episodeMembershipAndTitleIdentityMustAgree() {
        val ep = Episode(video, "Episode", 1, 2)
        val detail = MetaDetail(title, MediaType.SERIES, "Title", videos = listOf(ep))
        assertEquals(target, animeReleaseTarget(detail, video))
        assertNull(animeReleaseTarget(detail, null))
        assertNull(animeReleaseTarget(detail.copy(id = "tt9"), video))
        assertNull(animeReleaseTarget(detail.copy(videos = listOf(ep, ep)), video))
        assertNull(animeReleaseTarget(detail.copy(videos = listOf(ep.copy(episode = 3))), video))
        assertNull(animeReleaseTarget(detail.copy(type = MediaType.TV), video))
        assertNull(animeReleaseTarget(detail.copy(type = MediaType.MOVIE), video))
        assertEquals("movie $title", animeReleaseTarget(MetaDetail(title, MediaType.MOVIE, "Title"), null))
        val kitsu = detail.copy(id = "kitsu:87", videos = listOf(ep.copy(id = "kitsu:87:2")))
        assertEquals("series kitsu:87:2", animeReleaseTarget(kitsu, "kitsu:87:2"))
    }

    @Test fun coercedZeroAndDiagnosticsCannotAcquireCuratedSignal() {
        val zero = row("0")
        val other = row("1")
        val wrong = listOf("null", "\"0\"", "false", "0.5", "-1", "4294967296").map { row(it) } +
            listOf(row("0", "Stream statistics"), row("0", "Removal reasons"), row("0", extra = ""","url":"https://fixture.invalid" """),
                row("0", extra = ""","externalUrl":"https://fixture.invalid" """), zero.copy())
        assertEquals(zero, row("\"0\"")) // evidence changes neither legacy identity nor playback
        assertEquals(zero.hashCode(), zero.copy().hashCode())
        assertEquals(zero.toString(), zero.copy().toString())
        assertTrue(Modifier.isTransient(StreamSource::class.java.getDeclaredField("indexedTorrentEvidence").modifiers))
        val bound = zero.copy(nativePlaybackToken = "local").withIndexedTorrentEvidence(zero)
        val raw = listOf(StreamGroup("A", listOf(bound)))
        val tagged = bound.copy(id = bound.id + "#tag", description = "Tagged")
        val cached = markAccountConfirmedCache(listOf(StreamGroup("A", listOf(tagged))), setOf(hash), 7)
        retainIndexedTorrentEvidence(raw, cached, "Tagged", "#tag")
        val decorated = cached.single().streams.single()
        val rows = listOf(other, zero, decorated) + wrong
        val groups = listOf(StreamGroup("A", rows))
        val view = picks.matches(target, groups)
        assertEquals("Anime · Fixture picks", view.label(zero))
        assertEquals(view.label(zero), view.label(decorated))
        assertNull(view.label(other))
        wrong.forEach { assertNull(view.label(it)) }
        assertNull(picks.matches("series $title:1:3", groups).label(zero))
        assertNull(picks.matches("movie $title", groups).label(zero))
        assertNull(picks.copy(enabled = false).matches(target, groups).label(zero))
    }

    @Test fun matchesAreBoundedAndUnrelatedCopiesNeverBorrowIndexEvidence() {
        val original = row("0")
        val raw = listOf(StreamGroup("A", listOf(original)))
        for (unrelated in listOf(original.copy(infoHash = "c".repeat(40)), original.copy(fileIdx = 2),
            original.copy(nativePlaybackToken = "another"), original.copy(id = original.id + "#tag", description = "altered"))) {
            retainIndexedTorrentEvidence(raw, listOf(StreamGroup("A", listOf(unrelated))), "Tagged", "#tag")
            assertNull(unrelated.indexedTorrentEvidence)
        }
        val changed = original.copy(accountConfirmedCacheRevision = 5)
        val copy = listOf(StreamGroup("A", listOf(changed)))
        retainIndexedTorrentEvidence(raw, copy, "Tagged", "#tag")
        assertEquals(1, picks.matches(target, copy).count)
        val rowWithoutProof = original.copy()
        val earlier = StreamGroup("B", List(AnimeReleaseList.MAX_ROWS) { rowWithoutProof })
        assertNull(picks.matches(target, listOf(earlier) + raw).label(original))
        assertEquals(1, picks.matches(target, listOf(earlier.copy(streams = earlier.streams.dropLast(1))) + raw).count)
    }

    @Test fun displayOnlyStableOrderPreservesPinsManualSortAndExactRows() {
        val first = row("4")
        val direct = StreamSource("same", "A", "Release", url = "https://fixture.invalid")
        val match = row("0")
        val last = row("3")
        val original = listOf(first, direct, match, last)
        val groups = listOf(StreamGroup("A", original))
        val view = picks.matches(target, groups)
        val shown = view.order(original, "best", pinned = false, useAddonOrder = false)
        assertSame(match, shown[0])
        assertSame(direct, shown[1])
        assertSame(first, shown[2])
        assertSame(last, shown[3])
        assertSame(first, original[0])
        for (sort in listOf("size", "seeders", "unknown")) assertSame(original, view.order(original, sort, false, false))
        assertSame(original, view.order(original, "best", true, false))
        assertSame(original, AnimeReleaseList.EMPTY.matches(target, groups).order(original, "best", false, false))
        assertEquals(listOf(first, last), view.order(listOf(first, last), "best", false, false))
    }

    @Test fun addonOrderVetoKeepsLabelsAndEqualIdsCannotRetargetHeldPresses() {
        val earlier = row("1")
        val match = row("0")
        val rows = listOf(earlier, match)
        val view = picks.matches(target, listOf(StreamGroup("A", rows)))
        assertEquals(earlier.id, match.id)
        assertSame(match, view.order(rows, "best", false, useAddonOrder = false).first())
        assertSame(rows, view.order(rows, "best", false, useAddonOrder = true))
        assertEquals("Anime · Fixture picks", view.label(match))
        assertNull(view.label(earlier))
        assertEquals(SourcePressKey(earlier), SourcePressKey(earlier))
        assertNotEquals(SourcePressKey(earlier), SourcePressKey(match))
        assertNotEquals(SourcePressKey(match), SourcePressKey(match.copy()))
    }

    @Test fun phoneAndTvOnlyOrderFilteredRowsForTheCurrentAdmittedViewer() {
        fun read(path: String) = listOf("", "app/", "android/app/").map {
            File(it + "src/main/kotlin/com/vortx/android/" + path)
        }.first(File::isFile).readText()
        val vm = read("ui/viewmodel/DetailViewModel.kt")
        val admission = vm.substringAfter("internal fun animeReleaseAccess(").substringBefore("fun admittedAutomaticSwitches(")
        listOf("PlaybackOwnerEpoch.isCurrent(epoch)", "owner == LastStreamStore.confirmedOwner()",
            "profiles.preparedPlaybackAccess === access", "profiles.active?.isKids == false",
            "sourceRequestFence.accepts(request, profiles.activeProfileId)", "_streams.value === shown",
            "_selectedEpisodeId.value == selected", "isRouteAdmissionCurrent()").forEach { assertTrue(it, it in admission) }
        assertTrue(vm.contains("retainIndexedTorrentEvidence(raw, decorated, CACHED_MARKER, CACHED_ID_SUFFIX)"))
        val phone = read("ui/screens/DetailScreen.kt")
        val tv = read("ui/tv/TvSourceList.kt")
        for (detail in listOf(phone, read("ui/tv/TvDetailScreen.kt"))) {
            assertTrue("viewModel.animeReleaseAccess(streamsState, selectedEpisodeId)" in detail)
        }
        for (screen in listOf(phone, tv)) {
            val filters = screen.indexOf("facetIndex.matchingGroups(")
            assertTrue(filters >= 0 && screen.indexOf("animeOrder?.order(") > filters)
            assertTrue("sort, pin.resolved != null, useAddonOrder)" in screen)
            assertTrue("displayPrefs.useAddonOrder || reading.useAddonOrder" in screen)
            assertTrue("rememberAnimeOrder(anime, pinMenuFor != null)" in screen)
            assertTrue("key(SourcePressKey(source))" in screen)
            assertTrue("onClick = anime.open" in screen)
        }
        assertTrue("onClick = { onPlay(source) }" in phone && "onClick = { onPlay(source) }" in tv)
        assertTrue("context.noBackupFilesDir" in read("sources/AnimeReleaseStore.kt"))
        val picker = read("ui/components/AnimeReleasePicker.kt")
        assertTrue("if (menuOpen) return displayed" in picker && "SideEffect { displayed = picker.matches }" in picker)
    }
}
