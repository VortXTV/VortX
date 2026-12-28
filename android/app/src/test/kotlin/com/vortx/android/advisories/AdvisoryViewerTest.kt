package com.vortx.android.advisories

import android.content.SharedPreferences
import com.vortx.android.party.WatchPartyClientSession.UiState.Phase
import com.vortx.android.party.WatchPartyWire
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.canObserveLocalBuffering
import com.vortx.android.profile.UserProfile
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
