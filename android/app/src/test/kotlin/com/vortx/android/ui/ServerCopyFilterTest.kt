package com.vortx.android.ui

import com.vortx.android.model.StreamGroup
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.UserProfile
import com.vortx.android.profile.preparedProfileChanged
import com.vortx.android.sources.SourceCacheFacet
import com.vortx.android.sources.SourceQuickFilterIndex
import com.vortx.android.sources.SourceQuickFilters
import com.vortx.android.sources.SourceSearchQuery
import com.vortx.android.ui.components.ServerCopyAccess
import com.vortx.android.ui.components.currentSourceGroups
import com.vortx.android.ui.components.serverCopyGroups
import com.vortx.android.ui.tv.TvSourceItem
import com.vortx.android.ui.tv.tvSourceGroupKey
import com.vortx.android.ui.tv.tvSourceWindow
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class ServerCopyFilterTest {
    private val ordinary = StreamSource("same", "Server", "Archive extended")
    private val first = ordinary.copy(isMediaServer = true, nativePlaybackToken = "first")
    private val other = first.copy(title = "Archive theatrical", nativePlaybackToken = "second")
    private val old = first.copy(nativePlaybackToken = "revoked")
    private val groups = listOf(
        StreamGroup("Server", listOf(ordinary), base = "local-addon"),
        StreamGroup("Server", listOf(old, first)),
        StreamGroup("Server", listOf(other)),
    )

    @Test fun onlyCurrentRowsSurviveWithoutUsingDisplayNamesOrChangingOrder() {
        val current = currentSourceGroups(groups, setOf(first, other))
        assertSame(groups.first(), current.first())
        assertEquals(listOf(ordinary, first, other), current.flatMap { it.streams })
        val copies = serverCopyGroups(current)
        assertEquals(listOf(0, 1, 1), copies.map { it.streams.size })
        assertSame(first, copies[1].streams.single())
        assertSame(other, copies[2].streams.single())
        assertEquals(listOf(first, other), serverCopyGroups(current.reversed()).reversed().flatMap { it.streams })
        assertEquals(listOf(ordinary, first, other), current.flatMap { it.streams })
        assertEquals(listOf(groups.first()), currentSourceGroups(groups, emptySet()))
        assertEquals(listOf(old, first), groups[1].streams)
    }

    @Test fun sameViewerAndServerCannotKeepPrivateCopiesAfterProfilePolicyChanges() {
        val user = UserProfile(id = "fixture", name = "Example", avatar = "circle")
        val viewer = PlaybackOwnerToken()
        val prepared = Any()
        val roster = Any()
        val captured = ServerCopyAccess(viewer, prepared, roster, 2L)
        fun display(profile: Any?) = currentSourceGroups(groups,
            if (captured.accepts(viewer, profile, roster, 2L)) setOf(first) else emptySet())
        assertSame(first, display(prepared)[1].streams.single())
        for (next in listOf(user.copy(isKids = true), user.copy(pin = "changed"))) {
            assertEquals(user.id, next.id)
            val nextAccess = if (preparedProfileChanged(user, next, false, false)) Any() else prepared
            assertEquals(listOf(groups.first()), display(nextAccess))
            val restored = if (preparedProfileChanged(next, user, false, false)) Any() else nextAccess
            assertFalse(captured.accepts(viewer, restored, roster, 2L))
        }
        assertTrue(preparedProfileChanged(user, user, false, true))
        assertFalse(captured.accepts(viewer, null, roster, 2L))
        assertFalse(captured.accepts(viewer, prepared, Any(), 2L))
        assertFalse(captured.accepts(viewer, prepared, roster, 3L))
        assertFalse(captured.accepts(null, prepared, roster, 2L))
        assertFalse(captured.accepts(PlaybackOwnerToken(), prepared, roster, 2L))
        viewer.retire()
        assertEquals(listOf(groups.first()), display(prepared))
    }

    @Test fun searchCacheAndProviderScopeApplyBeforeTheShortcutAndTvKeepsTheOriginalRow() {
        val current = currentSourceGroups(groups, setOf(first, other))
        val index = SourceQuickFilterIndex(current)
        val matches = index.matchingGroups(SourceQuickFilters(search = SourceSearchQuery("extended")))
        val copies = serverCopyGroups(matches)
        assertEquals(listOf(ordinary, first), matches.flatMap { it.streams })
        val row = tvSourceWindow(copies, emptySet(), 40, null).filterIsInstance<TvSourceItem.Row>().single()
        assertEquals(tvSourceGroupKey(current[1], 1), row.groupKey)
        assertSame(first, row.source)
        assertTrue(serverCopyGroups(current.take(1)).all { it.streams.isEmpty() })
        val confirmed = index.matchingGroups(SourceQuickFilters(cache = SourceCacheFacet.CONFIRMED))
        assertTrue(serverCopyGroups(confirmed).all { it.streams.isEmpty() })
        assertSame(current, index.matchingGroups(SourceQuickFilters()))
    }

    @Test fun bothDetailPickersUseTheLocalProjectionWithoutFetchingOrResolving() {
        fun read(file: String): String {
            val path = "src/main/kotlin/com/vortx/android/ui/$file.kt"
            return listOf(File(path), File("app/$path"), File("android/app/$path")).first(File::isFile).readText()
        }
        val phone = read("screens/DetailScreen")
        val tv = read("tv/TvDetailScreen")
        val list = read("tv/TvSourceList")
        for (detail in listOf(phone, tv)) {
            assertTrue(detail.contains("rememberSourcePicker(viewModel,"))
            assertTrue(detail.contains("selectedEpisodeId, streamsState)"))
            assertTrue(detail.contains("viewModel.play(source)"))
            assertTrue("Retry must remain a foreground-only source action", detail.contains("ServerLookupNotices("))
            assertTrue(detail.contains("AutoWatchWhenReady(viewModel, metaState, streamsState, resolving, onAutoWatchConsumed)"))
        }
        val watcher = phone.substringAfter("internal fun AutoWatchWhenReady(").substringBefore("internal data class ResolvedDetailPlayback")
        assertTrue("Quick Watch rechecks a completed server lookup even if the rows do not change",
            watcher.contains("resolving, serverProgress?.pending)"))
        assertTrue(phone.contains("state = pickerState"))
        assertTrue(tv.contains("streamsState = pickerState"))
        for (picker in listOf(phone, list)) {
            assertTrue(picker.contains("serverOnly by remember(quickFilterScope)"))
            assertTrue(picker.contains("serverCopyGroups(matches)"))
            assertTrue(picker.contains("val matches = result.orEmpty()"))
            assertTrue(picker.contains("val listed = if (serverOnly) copies else result"))
            assertTrue(picker.contains("Show all matches"))
            val toggle = picker.substringAfter("if (onFilterServerCopies()) {").substringBefore("}")
            assertTrue(toggle.contains("serverOnly = !serverOnly"))
            for (sideEffect in listOf("onPlay", "onPin", "onRefresh", "onSortChange", "quickFilterMemory")) {
                assertFalse(toggle.contains(sideEffect))
            }
        }
        assertTrue(list.contains("best = best.takeUnless { serverOnly }"))
        val helper = read("components/ServerCopyFilter")
        assertTrue(helper.contains("MediaServerRepository.configurationBoundary.collectAsStateWithLifecycle()"))
        assertTrue(helper.contains("pickerRoster?.collectAsStateWithLifecycle()"))
        assertTrue(helper.contains("MediaServerRepository.viewer(), store.preparedPlaybackAccess"))
        assertTrue(helper.contains("viewModel.currentServerCopies(target, candidates)"))
        assertTrue(helper.contains("if (access.isCurrent()) value = rows"))
        assertTrue(helper.contains("if (access?.isCurrent() == true) allowed else emptySet()"))
        assertFalse("A later sibling must not clear the current copy during validation",
            helper.contains("key(viewModel, detail, target, candidates, access, lifecycle)"))
        assertTrue(helper.contains("snapshotFlow { latestCandidates }"))
        val vm = read("viewmodel/DetailViewModel")
        assertTrue(vm.contains("if (_serverProgress.value?.pending == true) return null"))
        assertTrue(vm.contains("sourceModel.setMediaServerGroups(result.groups)"))
        assertTrue(vm.contains("if (!providersChanged) sourcePublicationBridge.currentGroups(request)"))
        assertTrue(vm.contains("val displayContext = lastCtx?.takeIf { it.requestGeneration == request.generation } ?: ctx"))
        assertTrue(vm.contains("val visible = SourceListModel.displayGroups(raw + servers, displayContext)"))
        for (sideEffect in listOf(".resolve(", ".play(", ".selections(", ".refreshSources(", ".serverOriginal(")) {
            assertFalse(helper.contains(sideEffect))
        }
    }
}
