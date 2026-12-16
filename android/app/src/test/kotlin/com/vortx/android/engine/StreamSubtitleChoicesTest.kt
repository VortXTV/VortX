package com.vortx.android.engine

import com.vortx.android.data.AddonManagementSnapshot
import com.vortx.android.model.InstalledAddon
import com.vortx.android.model.Playable
import com.vortx.android.model.SourceInstallation
import com.vortx.android.player.AddonSubtitle
import com.vortx.android.player.PlayerSourceSwitchState
import com.vortx.android.player.PlayerSourceSwitchAuthority
import com.vortx.android.player.beginPlayerSourceSwitch
import com.vortx.android.player.StreamSubtitleChoices
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class StreamSubtitleChoicesTest {
    private val base = "https://installed.example.org/manifest.json"
    private val video = "https://media.example.org/feature.mp4"
    private val addon = InstalledAddon(base, "Example", providesStreams = true, rawDescriptorJson = "{}")
    private val first = """{"id":"normal","lang":"fr","url":"https://media.example.org/dialogue.srt"}"""
    private val second = """{"id":"signs","lang":"fr","label":"Signs","forced":true,"url":"https://media.example.org/signs.vtt"}"""

    private fun load(lane: String = "streams", change: JSONObject.() -> Unit = {}): PlayerSourceSwitchState {
        val media = JSONObject("""{"url":"$video","name":"One","description":"First edition",
            "behaviorHints":{"filename":"feature.mp4","videoHash":"1234","videoSize":4200,"bingeGroup":"first"},
            "sources":["a"],"opaque":{"kept":42},"subtitles":[$first,false,
            {"id":"broken","url":"file:///invalid.srt","lang":"fr"},$second,
            {"id":"normal","lang":"fr","url":"https://media.example.org/duplicate.srt"},
            {"id":"other","lang":"zh-Hant","url":"https://media.example.org/dialogue.srt"},
            {"id":"unapproved","lang":"es","url":"https://media.example.org/extra.srt","headers":{"Example":"sample"}}]}""")
            .apply(change)
        val json = JSONObject().put(lane, JSONArray().put(JSONObject().put("request", JSONObject().put("base", base))
            .put("content", JSONObject().put("type", "Ready").put("content", JSONArray().put(media)))))
        val row = EngineState.parseStreamGroups(json.toString()).single().streams.single()
            .copy(sourceInstallation = SourceInstallation(), nativePlaybackToken = "fixture")
        return PlayerSourceSwitchState(7, Playable(video, "One"), row)
    }

    private fun offered(state: PlayerSourceSwitchState, vararg installed: InstalledAddon) =
        StreamSubtitleChoices.inventory(state, installed.toList(), "Forced")

    @Test fun bothStreamRoutesKeepDistinctRowsOutOfPlaybackInputs() {
        for (lane in listOf("streams", "metaStreams")) {
            val state = load(lane)
            val row = requireNotNull(state.currentSource)
            assertTrue(row.externalSubtitles.isEmpty() && row.externalSubtitleTracks.isEmpty())
            assertEquals("feature.mp4", row.filename)
            assertEquals(4200L, row.videoSize)
            val files = offered(state, addon)
            assertEquals(listOf("normal", "signs"), files.map { it.id })
            assertEquals(listOf("fr", "fr"), files.map { it.lang })
            assertEquals("Example · Signs", files.last().displayTitle)
            assertTrue(files.all { it.actualFinalIndexUri == null && StreamSubtitleChoices.matchesFile(it) })
            assertFalse(StreamSubtitleChoices.matchesFile(files[0].copy(url = "https://other.example.org/fr.srt")))
            assertTrue(files.last().forced)
        }
    }

    @Test fun differingSourcesAndWithdrawnSnapshotsRetireASelection() {
        val played = load()
        var current = played
        var adult = true
        var active = true
        val snapshot = AddonManagementSnapshot(listOf(addon), publication = { if (active) it(); active })
        val file = offered(played, addon).first()
        val permit = requireNotNull(StreamSubtitleChoices.permit(file, played, snapshot, { current }, { active }) { adult })
        assertTrue(permit())
        current = played.copy(revision = 2)
        assertFalse(permit())
        current = load { remove("subtitles") }
        assertFalse(permit())
        assertTrue(StreamSubtitleChoices.menu(current, offered(current, addon), emptyList()).isEmpty())
        current = played
        adult = false
        assertFalse(permit())
        adult = true
        active = false
        assertFalse(permit())
    }

    @Test fun progressAfterAdmissionDoesNotRemoveTheCurrentFile() {
        val state = load()
        val file = offered(state, addon).single { it.id == "normal" }
        var revision = 0
        var admissions = 0
        var retained = true
        val snapshot = AddonManagementSnapshot(listOf(addon), publication = {
            admissions++
            if (revision == 0) it()
            revision == 0
        })
        fun attempt() = StreamSubtitleChoices.permit(file, state, snapshot, { state }, { retained }) { true }
        val selected = requireNotNull(attempt())
        assertTrue(selected())
        revision++
        repeat(5) { assertTrue("progress changed only the presentation revision", selected()) }
        assertEquals("never poll the full presentation", 1, admissions)
        assertNull("a fresh tap needs fresh publication", attempt())
        retained = false
        assertFalse("retiring the registry ends use", selected())
    }

    @Test fun failedOrSupersededSwitchRetainsOnlyTheExistingOverlay() {
        val original = load()
        val row = offered(original, addon).first()
        val replacement = requireNotNull(load { remove("subtitles") }.currentSource)
        var active = true
        var current = original
        val snapshot = AddonManagementSnapshot(listOf(addon))
        val permit = requireNotNull(StreamSubtitleChoices.permit(row, original, snapshot, { current }, { active }) { true })
        fun pending(id: Long) = beginPlayerSourceSwitch(original, replacement,
            PlayerSourceSwitchAuthority(original.outerSessionId, id), automatic = true)
        val display = permit::retainsDisplay
        assertTrue(permit())
        for (id in 1L..2L) {
            current = pending(id)
            assertFalse("do not admit new reads during a switch", permit())
            assertTrue("the original video still owns its displayed cues", display())
            assertTrue(StreamSubtitleChoices.menu(current, offered(current, addon), emptyList()).isEmpty())
        }
        current = current.copy(pendingSwitch = null, errorMessage = "Unavailable")
        assertTrue(display())
        assertTrue(permit())
        current = pending(3)
        active = false
        assertFalse("owner retirement always wins", display())
    }

    @Test fun successfulReplacementRetiresExistingCuesEvenWithoutAnIntermediatePoll() {
        val original = load()
        val row = offered(original, addon).first()
        var current = original
        val snapshot = AddonManagementSnapshot(listOf(addon))
        val permit = requireNotNull(StreamSubtitleChoices.permit(row, original, snapshot, { current }, { true }) { true })
        val display = permit::retainsDisplay
        assertTrue(display())
        current = original.copy(currentSource = load { remove("subtitles") }.currentSource)
        assertFalse("even the same media URL cannot identify a new source", display())
        current = original.copy(playable = original.playable.copy())
        assertFalse("a different playable needs a new choice", display())
        current = original.copy(revision = 1)
        assertFalse("playback revision replaced", display())
    }

    @Test fun localInventoryArrivingDuringASwitchIsReadyIfTheOldVideoContinues() {
        val original = load()
        val replacement = requireNotNull(load { remove("subtitles") }.currentSource)
        val pending = beginPlayerSourceSwitch(original, replacement, PlayerSourceSwitchAuthority(7, 1), automatic = true)
        val arrivesDuringSwitch = offered(pending, addon)
        val resumed = pending.copy(pendingSwitch = null, errorMessage = "Unavailable")
        assertEquals(offered(original, addon), StreamSubtitleChoices.menu(resumed, arrivesDuringSwitch, emptyList()))
        assertTrue(StreamSubtitleChoices.menu(pending, offered(original, addon), emptyList()).isEmpty())
        val next = pending.copy(currentSource = replacement, pendingSwitch = null, revision = 1)
        assertTrue(StreamSubtitleChoices.menu(next, arrivesDuringSwitch, emptyList()).isEmpty())
        assertTrue(StreamSubtitleChoices.menu(load(), arrivesDuringSwitch, emptyList()).isEmpty())
    }

    @Test fun installedIdentityAndUrlDeduplicateWithoutCollapsingPeers() {
        val state = load()
        val offered = offered(state, addon)
        val same = AddonSubtitle("normal", "https://media.example.org/another.srt", "fr", "Example",
            originalInstalledBase = base)
        val different = same.copy(originalInstalledBase = "https://other.example.org/manifest.json")
        assertEquals(listOf(offered[1], same), StreamSubtitleChoices.menu(state, offered, listOf(same)))
        assertEquals(offered + different, StreamSubtitleChoices.menu(state, offered, listOf(different)))
        val sameUrl = same.copy(id = "other", url = offered[0].url)
        assertEquals(listOf(offered[1], sameUrl), StreamSubtitleChoices.menu(state, offered, listOf(sameUrl)))
        assertNotEquals(StreamSubtitleChoices.timingKey(offered[0]), StreamSubtitleChoices.timingKey(sameUrl))
    }

    @Test fun distinctForcedFilesAndUnsupportedHintsStaySeparate() {
        val state = load {
            val peers = JSONArray()
            for (id in listOf("one", "two")) peers.put(JSONObject(second).apply {
                remove("label")
                put("id", id)
                put("url", "https://media.example.org/" + id + ".srt")
            })
            put("subtitles", peers)
        }
        assertEquals(2, offered(state, addon).map { it.displayTitle }.distinct().size)
        for (field in listOf("headers", "requestHeaders", "proxyHeaders", "drm", "drmInfo", "license", "licenseUrl")) {
            val restricted = load { getJSONObject("behaviorHints").put(field, JSONObject().put("example", "demo")) }
            assertTrue(field, offered(restricted, addon).isEmpty())
        }
    }

    @Test fun staleAndUnsupportedFilesAreAbsent() {
        val state = load()
        assertTrue(offered(state).isEmpty())
        assertTrue(offered(state, addon, addon).isEmpty())
        assertTrue(offered(state, addon.copy(isDisabled = true)).isEmpty())
        assertTrue(offered(state, addon.copy(transportUrl = base.replace("installed", "other"))).isEmpty())
        for (media in listOf(state.playable.copy(isLive = true), state.playable.copy(isTrailer = true),
                state.playable.copy(url = "https://media.example.org/other.mp4"),
                state.playable.copy(headers = mapOf("Example" to "value")))) {
            assertTrue(offered(state.copy(playable = media), addon).isEmpty())
        }
        for (field in listOf("licenseUrl", "headers", "proxyHeaders", "drm", "ytId")) {
            assertTrue(offered(load { put(field, "sample") }, addon).isEmpty())
        }
        assertTrue(offered(load { put("subtitles", 12) }, addon).isEmpty())
        for (url in listOf("https://other.example.org/disallowed.vtt", video, "http://media.example.org/a.srt",
                "https://media.example.org/a.srt?temporary=1")) {
            assertTrue(offered(load { put("subtitles", JSONArray().put(JSONObject(first).put("url", url))) }, addon).isEmpty())
        }
    }
}
