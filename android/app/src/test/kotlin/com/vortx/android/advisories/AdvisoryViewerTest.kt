package com.vortx.android.advisories

import android.content.SharedPreferences
import com.vortx.android.party.WatchPartyClientSession.UiState.Phase
import com.vortx.android.party.WatchPartyWire
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.canObserveLocalBuffering
import com.vortx.android.profile.UserProfile
import com.vortx.android.preshow.PreshowSettings
import com.vortx.android.ui.details.DetailPreferences
import com.vortx.android.ui.details.DetailSection
import java.io.File
import java.lang.reflect.Proxy
import org.junit.Assert.*
import org.junit.Test

class AdvisoryViewerTest {
    private val saved = mutableMapOf<String, String>()
    private var commits = 0

    @Test fun localEditsAreExplicitAtomicAndOwnerFenced() {
        val file = preferences()
        val slot = advisorySlot("sample-account", 1L, "viewer", "binding")!!
        var current = true
        var admitted = true
        val viewer = AdvisoryViewer("viewer", slot, file, { action -> admitted && action() }) { current }
        val target = AdvisorySubject.episode("sample-series", "sample-video", 1, 3)!!
        val selection = setOf(target)
        val original = viewer.read(selection)!!
        assertNull(viewer.read(selection, playing = true))
        assertTrue(saved.isEmpty())
        val guide = mapOf(AdvisoryCategory.LANGUAGE to AdvisoryValue(Severity.MODERATE, true))
        val draft = AdvisorySnapshot(original.settings.copy(enabled = true), mapOf(target to guide))
        assertFalse(viewer.save(original, draft) { false })
        admitted = false
        assertFalse(viewer.save(original, draft) { true })
        assertEquals(0, commits)
        admitted = true
        assertTrue(viewer.save(original, draft) { true })
        assertEquals(draft, viewer.read(selection, playing = true))
        assertFalse(viewer.save(original, draft) { true })
        assertTrue(saved.none { (k, v) -> "sample-" in k || "sample-" in v || "viewer" in k || "viewer" in v })
        val other = AdvisoryViewer("other", advisorySlot("sample-account", 1L, "other", "binding")!!, file, null) { true }
        assertNull(other.read(selection, playing = true))
        val sibling = AdvisorySubject.episode("sample-series", "sample-video-2", 1, 4)!!
        assertTrue(viewer.read(setOf(sibling), playing = true)!!.guides.getValue(sibling).isEmpty())
        current = false
        assertNull(viewer.read(selection))
        assertFalse(viewer.save(draft, original) { true })
        assertEquals(1, commits)
        current = true
        assertTrue(viewer.save(draft, original) { true })
        assertNull(viewer.read(selection, playing = true))
        assertEquals(setOf(slot), saved.keys)
    }

    @Test fun preshowIsOptInAndFollowsTheExactLocalViewerWithoutTouchingGuides() {
        val file = preferences()
        val slot = advisorySlot("account", 1, "profile", "bound")!!
        val original = PreshowSettings()
        var current = true
        var admitted = false
        fun viewer(key: String) = AdvisoryViewer("profile", key, file, { action -> admitted && action() }) { current }
        val first = viewer(slot)
        val enabled = original.copy(enabled = true, trailer = true)
        assertEquals(original, first.preshow())
        assertFalse(first.savePreshow(original, enabled))
        admitted = true
        assertTrue(first.savePreshow(original, enabled))
        assertFalse(first.savePreshow(original, original))
        assertEquals(enabled, viewer(slot).preshow())
        assertEquals(original, viewer(advisorySlot("account", 1, "other", "bound")!!).preshow())
        assertEquals(original, viewer(advisorySlot("account", 1, "profile", "new")!!).preshow())
        assertEquals(original, viewer(advisorySlot("account", 2, "profile", "bound")!!).preshow())
        assertEquals(AdvisorySettings(), first.read(emptySet())!!.settings)
        assertTrue(saved.keys.single().startsWith(advisoryPrefix("account", "profile")))
        assertEquals(enabled.encode(), saved.values.single())
        current = false
        assertNull(first.preshow())
        assertFalse(first.savePreshow(enabled, original))
        assertEquals(1, commits)
    }

    @Test fun switchingWarningsToDetailOnlyRetiresTheVisiblePreshow() {
        val viewer = AdvisoryViewer("profile", "slot", preferences(), { it() }) { true }
        val options = PreshowSettings(enabled = true)
        assertTrue(viewer.savePreshow(PreshowSettings(), options))
        val subject = AdvisorySubject.title("movie", "synthetic-film")!!
        val initial = viewer.read(setOf(subject))!!
        val selected = initial.copy(settings = AdvisorySettings(enabled = true))
        assertTrue(viewer.save(initial, selected) { true })
        assertTrue(viewer.preshowCurrent(options, selected))
        val hidden = selected.copy(settings = selected.settings.copy(seconds = 0))
        assertTrue(viewer.save(selected, hidden) { true })
        assertFalse(viewer.preshowCurrent(options, selected))
        assertTrue(viewer.preshowCurrent(options, null))
        assertTrue(viewer.savePreshow(options, PreshowSettings()))
        assertFalse(viewer.preshowCurrent(options, null))
    }

    @Test fun partyCapableMovieAndEpisodeStillStartLocally() {
        val movieId = "synthetic-film"
        val videoId = "synthetic-show:1:2"
        assertNotNull(WatchPartyWire.titleToken(movieId))
        assertNotNull(WatchPartyWire.titleToken(videoId))
        val movie = playbackAdvisorySubject("viewer", "viewer", true, false, "movie", movieId,
            movieId, movieId, null, null)!!
        val episode = playbackAdvisorySubject("viewer", "viewer", true, false, "series", "synthetic-show",
            videoId, videoId, 1, 2)!!
        val starts = AdvisoryStarts()
        assertTrue(starts.claim(movie, PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME,
            canObserveLocalBuffering(null, false)))
        assertTrue(starts.claim(episode, PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK,
            canObserveLocalBuffering(Phase.IDLE, false)))
        assertFalse(canObserveLocalBuffering(Phase.CONNECTED, false))
        assertFalse(canObserveLocalBuffering(Phase.CONNECTING, false))
        assertFalse(canObserveLocalBuffering(null, true))
        val path = "src/main/kotlin/com/vortx/android/player/PlayerScreen.kt"
        val source = listOf(path, "app/$path", "android/app/$path").map(::File).first { it.isFile }.readText()
        val gate = source.substringAfter("advisories.Banner(").substringBefore("tv = isTvPlayer")
        assertTrue(gate.contains("canObserveLocalBuffering(partyUi?.phase, partyPanelOpen)"))
        assertFalse(gate.contains("partyPlayback"))
    }

    @Test fun nativeRosterRemovalAndRebindingRetireOldGuideSlots() {
        val root = UserProfile(id = "owner", name = "Synthetic", avatar = "", isOwner = true)
        val removed = UserProfile(id = "removed", name = "Synthetic", avatar = "")
        val rebound = removed.copy(id = "rebound")
        val before = listOf(root, removed, rebound)
        val after = listOf(root.copy(name = "Changed"), rebound.copy(usesOwnAccount = true))
        assertEquals(setOf("removed", "rebound"), retiredAdvisoryProfiles(before, after))
        assertTrue(retiredAdvisoryProfiles(before, before.reversed()).isEmpty())
        assertNotEquals(advisorySlot("account", 1, "viewer", "first"),
            advisorySlot("account", 1, "viewer", "second"))
        assertNull(advisorySlot("account", 1, "viewer", ""))
    }

    @Test fun tvDefaultsSaveAgainstTheSameOwnerAndReloadInAnotherLayout() {
        val file = preferences()
        val viewer = AdvisoryViewer("one", advisorySlot("account", 1, "one", "link")!!, file,
            { action -> action() }) { true }
        val tv = requireNotNull(viewer.detailOptions(tv = true))
        assertEquals(DetailSection.EPISODES, tv.sections[1])
        val next = tv.move(DetailSection.CAST, -1)
        assertTrue(viewer.saveDetailOptions(tv, next, tv = true) { true })
        assertEquals(next, viewer.detailOptions())
    }

    @Test fun detailOptionsStayWithOneViewerAndRejectStaleEdits() {
        val file = preferences()
        var current = true
        var admitted = true
        fun viewer(id: String = "one", generation: Long = 1L, binding: String = "link") =
            AdvisoryViewer(id, advisorySlot("account", generation, id, binding)!!, file,
                { action -> admitted && action() }) { current }
        val original = DetailPreferences()
        val changed = original.copy(hideText = true, originalArt = true).move(DetailSection.CAST, -1)
        val first = viewer()
        assertEquals(original, first.detailOptions())
        assertFalse(first.saveDetailOptions(original, changed) { false })
        assertTrue(first.saveDetailOptions(original, changed) { true })
        assertFalse(first.saveDetailOptions(original, original) { true })
        assertEquals(changed, viewer().detailOptions())
        assertEquals(original, viewer("two").detailOptions())
        assertEquals(original, viewer(binding = "relinked").detailOptions())
        assertEquals(original, viewer(generation = 2).detailOptions())
        assertEquals(PreshowSettings(), first.preshow())
        assertTrue(saved.keys.single().startsWith(advisoryPrefix("account", "one")))
        assertEquals(changed.encode(), saved.values.single())
        admitted = false
        assertFalse(first.saveDetailOptions(changed, original) { true })
        current = false
        assertNull(first.detailOptions())
        assertEquals(1, commits)
    }

    private fun preferences(): SharedPreferences {
        fun editor(): SharedPreferences.Editor {
            val pending = mutableMapOf<String, String?>()
            return Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { self, fn, args ->
                when (fn.name) {
                    "remove" -> { pending[args!![0] as String] = null; self }
                    "putString" -> { pending[args!![0] as String] = args[1] as String; self }
                    "apply" -> {
                        commits++
                        pending.forEach { (key, value) -> if (value == null) saved.remove(key) else saved[key] = value }
                        null
                    }
                    else -> error(fn.name)
                }
            } as SharedPreferences.Editor
        }
        return Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, fn, args ->
            when (fn.name) {
                "getString" -> saved[args!![0] as String] ?: args[1]
                "edit" -> editor()
                else -> error(fn.name)
            }
        } as SharedPreferences
    }
}
