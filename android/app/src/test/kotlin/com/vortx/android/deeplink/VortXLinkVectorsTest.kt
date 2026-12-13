package com.vortx.android.deeplink

import com.vortx.android.model.Episode
import com.vortx.android.model.MediaType
import com.vortx.android.model.PreferredEpisode
import com.vortx.android.ui.viewmodel.detailEpisodeTargetForRoute
import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Android twin of app/SourcesShared/VortXLink.swift and webapp/src/lib/vortxLink.ts, replayed against the
 * shared vectors file so all three apps read and write the same links. Pure JVM: no activity, saved data or network.
 */
class VortXLinkVectorsTest {
    private val vectors = JSONObject(sharedFixture("vortx-link-vectors.json").readText())

    @Test fun theVectorsFileIsTheOneThisTwinReads() {
        assertEquals("vortx.link.vectors", vectors.getString("schema"))
        assertEquals(1, vectors.getInt("version"))
        val limits = vectors.getJSONObject("limits")
        assertEquals(limits.getInt("maxIdScalars"), VortXDeepLinks.MAX_ID_SCALARS)
        assertEquals(limits.getInt("maxDigits"), VortXDeepLinks.MAX_DIGITS)
        assertEquals(limits.getInt("maxSeason"), VortXDeepLinks.MAX_SEASON)
        assertEquals(limits.getInt("maxEpisode"), VortXDeepLinks.MAX_EPISODE)
        assertEquals(limits.getInt("maxSeconds"), VortXDeepLinks.MAX_SECONDS)
    }

    @Test fun parseReadsEverySharedVector() {
        val group = vectors.getJSONArray("parse")
        assertTrue(group.length() > 0)
        for (index in 0 until group.length()) {
            val vector = group.getJSONObject(index)
            val expected = vector.optJSONObject("link")?.let(::fixtureLink)
            assertEquals(vector.getString("id"), expected, VortXDeepLinks.parse(vector.getString("url")))
        }
    }

    @Test fun buildWritesEverySharedVectorAndTheResultReadsBack() {
        val group = vectors.getJSONArray("build")
        assertTrue(group.length() > 0)
        for (index in 0 until group.length()) {
            val vector = group.getJSONObject(index)
            val name = vector.getString("id")
            val app = vector.optString("app").takeIf { !vector.isNull("app") }
            val web = vector.optString("web").takeIf { !vector.isNull("web") }
            val link = fixtureLink(vector.getJSONObject("link"))
            if (link == null) {
                // A type this twin cannot hold is never built.
                assertNull(name, app)
                assertNull(name, web)
                continue
            }
            assertEquals("$name app", app, link.appUrl())
            assertEquals("$name web", web, link.webUrl())
            if (app == null || web == null) continue
            val canonical = link.copy(startSeconds = link.startSeconds?.takeIf { it != 0 })
            assertEquals("$name app reads back", canonical, VortXDeepLinks.parse(app))
            assertEquals("$name web reads back", canonical, VortXDeepLinks.parse(web))
        }
    }

    @Test fun everyAcceptedParseVectorRoundTripsThroughBothForms() {
        val group = vectors.getJSONArray("parse")
        for (index in 0 until group.length()) {
            val vector = group.getJSONObject(index)
            val link = vector.optJSONObject("link")?.let(::fixtureLink) ?: continue
            assertEquals(vector.getString("id"), link, link.appUrl()?.let(VortXDeepLinks::parse))
            assertEquals(vector.getString("id"), link, link.webUrl()?.let(VortXDeepLinks::parse))
        }
    }

    @Test fun episodeIsFoundByItsNumbersThroughTheDetailRoutePolicy() {
        val group = vectors.getJSONArray("episode")
        assertTrue(group.length() > 0)
        for (index in 0 until group.length()) {
            val vector = group.getJSONObject(index)
            val want = vector.getJSONObject("want")
            val rows = vector.getJSONArray("videos")
            val videos = (0 until rows.length()).map { row ->
                val video = rows.getJSONObject(row)
                Episode(id = video.getString("id"), title = video.getString("id"),
                    season = video.getInt("season"), episode = video.getInt("episode"))
            }
            val link = VortXDeepLink(MediaType.SERIES, "tt1", season = want.getInt("season"), episode = want.getInt("episode"))
            val expected = vector.optString("videoId").takeIf { !vector.isNull("videoId") }
            // The link becomes the title's preferred episode, and Detail's own route policy finds it.
            val found = detailEpisodeTargetForRoute(videos, link.toMetaItem().preferredEpisode, manualEpisodeId = null)
            assertEquals(vector.getString("id"), expected, found?.id)
        }
    }

    @Test fun aLinkedEpisodeIsExactAndNeverMovesOnToTheNextOne() {
        val link = checkNotNull(VortXDeepLinks.parse("vortx://open?type=series&id=tt1&season=1&episode=2"))
        assertEquals(PreferredEpisode(season = 1, episode = 2), link.toMetaItem().preferredEpisode)
        val videos = listOf(Episode("e1", "e1", 1, 1), Episode("e2", "e2", 1, 2), Episode("e3", "e3", 1, 3))
        // Even when the linked episode is already watched, the link opens on it rather than the one after.
        assertEquals("e2", detailEpisodeTargetForRoute(videos, link.toMetaItem().preferredEpisode, null, setOf("e2"))?.id)
        assertNull(VortXDeepLinks.parse("vortx://open?type=movie&id=tt1")?.toMetaItem()?.preferredEpisode)
    }

    @Test fun aLinkNeverAsksForPlaybackToStartByItself() {
        val play = checkNotNull(VortXDeepLinks.parse("vortx://open?type=movie&id=tt1&play=1"))
        assertTrue(play.play)
        assertFalse(checkNotNull(VortXDeepLinks.parse("vortx://open?type=movie&id=tt1")).play)
        assertFalse(VortXDeepLinks.STARTS_PLAYBACK_WITHOUT_A_TAP)
    }

    @Test fun kidsProfilesOpenOnlyTitlesInTheirOwnContinueWatching() {
        // The twin of Apple's TopShelfPlan.linkDecision for an open link.
        assertEquals(VortXDeepLinks.Admission.OPEN, VortXDeepLinks.admission(isKids = false, selectionLoaded = false, inContinueWatching = false))
        assertEquals(VortXDeepLinks.Admission.HOLD, VortXDeepLinks.admission(isKids = true, selectionLoaded = false, inContinueWatching = true))
        assertEquals(VortXDeepLinks.Admission.OPEN, VortXDeepLinks.admission(isKids = true, selectionLoaded = true, inContinueWatching = true))
        assertEquals(VortXDeepLinks.Admission.DROP, VortXDeepLinks.admission(isKids = true, selectionLoaded = true, inContinueWatching = false))
    }

    @Test fun theOnlyRegisteredFormIsTheLowercaseAppScheme() {
        // The web form is read but not yet registered: no https intent filter until the site serves its association file.
        assertNotNull(VortXDeepLinks.parse("https://vortx.tv/watch/movie/tt1"))
        val manifest = listOf(File("src/main/AndroidManifest.xml"), File("app/src/main/AndroidManifest.xml"),
            File("android/app/src/main/AndroidManifest.xml")).first(File::isFile).readText()
        assertFalse(manifest.contains("android:host=\"vortx.tv\""))
    }

    /** The twin's own value, or null when the fixture names a type this twin's model cannot hold. */
    private fun fixtureLink(json: JSONObject): VortXDeepLink? {
        val type = MediaType.entries.firstOrNull { it.id == json.getString("type") } ?: return null
        fun optInt(name: String): Int? = if (json.isNull(name)) null else json.getInt(name)
        return VortXDeepLink(type, json.getString("id"), season = optInt("season"), episode = optInt("episode"),
            startSeconds = optInt("t"), play = json.getBoolean("play"))
    }

    private companion object {
        fun sharedFixture(name: String): File {
            val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
            return generateSequence(start) { it.parentFile }
                .map { File(it, "scripts/tests/fixtures/$name") }
                .firstOrNull(File::isFile) ?: error("Shared link fixture $name is unavailable")
        }
    }
}
