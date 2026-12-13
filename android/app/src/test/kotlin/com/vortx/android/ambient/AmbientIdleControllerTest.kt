package com.vortx.android.ambient

import com.vortx.android.backup.SettingsBackup
import java.io.File
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The Android twin of the ambient screen rules, replayed against the shared fixture
 * scripts/fixtures/ambient-idle-v1.json (the Apple runner scripts/test-ambient-idle.sh replays the same file).
 */
class AmbientIdleControllerTest {
    private val fixture = JSONObject(fixtureFile().readText())

    @Test
    fun `the settings, remote switch and timings are the shared ones`() {
        val settings = fixture.getJSONObject("settings")
        val enabled = settings.getJSONObject("enabled")
        val delay = settings.getJSONObject("delayMinutes")
        val generic = settings.getJSONObject("genericArt")
        assertEquals(enabled.getString("key"), AmbientIdleController.ENABLED_KEY)
        assertEquals(enabled.getBoolean("default"), AmbientIdleController.ENABLED_DEFAULT)
        assertEquals(delay.getString("key"), AmbientIdleController.DELAY_KEY)
        assertEquals(delay.getInt("default"), AmbientIdleController.DELAY_DEFAULT_MINUTES)
        assertEquals(ints(delay.getJSONArray("choices")), AmbientIdleController.DELAY_CHOICES)
        assertEquals(generic.getString("key"), AmbientIdleController.GENERIC_ART_KEY)
        assertEquals(generic.getBoolean("default"), AmbientIdleController.GENERIC_ART_DEFAULT)
        val remote = fixture.getJSONObject("remote")
        assertEquals(remote.getString("feature"), AmbientIdleController.REMOTE_FEATURE)
        assertEquals(remote.getBoolean("default"), AmbientIdleController.REMOTE_DEFAULT)
        assertEquals(fixture.getInt("maximumMinutes"), AmbientIdleController.MAXIMUM_MINUTES)
        assertEquals(fixture.getInt("slideSeconds"), AmbientIdleController.SLIDE_SECONDS)
    }

    @Test
    fun `every ambient setting stays on this device`() {
        val settings = fixture.getJSONObject("settings")
        for (name in settings.keys()) {
            val setting = settings.getJSONObject(name)
            val key = setting.getString("key")
            assertEquals("$name is per device", "device", setting.getString("scope"))
            assertTrue("$key is listed as device-local", key in SettingsBackup.DEVICE_LOCAL_KEYS)
            assertFalse("$key is not a synced setting type", SettingsBackup.SYNCABLE_SETTING_TYPES.containsKey(key))
        }
    }

    @Test
    fun `stored values read back, and anything else reads as the default`() {
        assertFalse(AmbientIdleController.isEnabled(null))
        assertTrue(AmbientIdleController.isEnabled(true))
        assertFalse("a stored value that is not a switch reads as off", AmbientIdleController.isEnabled("yes"))
        assertFalse(AmbientIdleController.usesGenericArt(null))
        assertTrue(AmbientIdleController.usesGenericArt(true))
        assertEquals(15, AmbientIdleController.readDelayMinutes(15))
        assertEquals(15, AmbientIdleController.readDelayMinutes(15L))
        assertEquals(AmbientIdleController.DELAY_DEFAULT_MINUTES, AmbientIdleController.readDelayMinutes("soon"))
        val reads = fixture.getJSONArray("delayReads")
        for (i in 0 until reads.length()) {
            val entry = reads.getJSONObject(i)
            val stored = if (entry.isNull("stored")) null else entry.getInt("stored")
            assertEquals("a stored delay of $stored", entry.getInt("minutes"), AmbientIdleController.delayMinutes(stored))
        }
    }

    @Test
    fun `the phase follows the switch, the blockers, the delay and the maximum time`() {
        val phases = fixture.getJSONArray("phases")
        for (i in 0 until phases.length()) {
            val entry = phases.getJSONObject(i)
            val name = entry.getString("name")
            val phase = AmbientIdleController.phase(
                enabled = entry.getBoolean("enabled"),
                remoteAllowed = entry.getBoolean("remote"),
                blocked = entry.getBoolean("blocked"),
                idleSeconds = entry.getDouble("idleSeconds"),
                delayMinutes = entry.getInt("delayMinutes"),
            )
            assertEquals(name, entry.getString("phase"), phase.id)
            assertEquals("$name: holds the system idle", entry.getBoolean("holdsSystemIdle"), phase.holdsSystemIdle)
        }
    }

    @Test
    fun `dimming steps, slides and drift match the shared numbers`() {
        val dimming = fixture.getJSONArray("dimming")
        for (i in 0 until dimming.length()) {
            val entry = dimming.getJSONObject(i)
            assertEquals("dimming after ${entry.getDouble("shownSeconds")}", entry.getDouble("level"),
                AmbientIdleController.dimLevel(entry.getDouble("shownSeconds")), 0.0001)
        }
        val slides = fixture.getJSONArray("slides")
        for (i in 0 until slides.length()) {
            val entry = slides.getJSONObject(i)
            assertEquals("slide after ${entry.getDouble("shownSeconds")} of ${entry.getInt("count")}", entry.getInt("index"),
                AmbientIdleController.slideIndex(entry.getDouble("shownSeconds"), entry.getInt("count")))
        }
        val drift = fixture.getJSONObject("drift")
        val tolerance = drift.getDouble("tolerance")
        val cases = drift.getJSONArray("cases")
        for (i in 0 until cases.length()) {
            val entry = cases.getJSONObject(i)
            val offset = AmbientIdleController.drift(entry.getDouble("shownSeconds"), entry.getBoolean("reduceMotion"))
            val name = "drift after ${entry.getDouble("shownSeconds")} reduce motion ${entry.getBoolean("reduceMotion")}"
            assertEquals(name, entry.getDouble("x"), offset.x, tolerance)
            assertEquals(name, entry.getDouble("y"), offset.y, tolerance)
        }
    }

    @Test
    fun `select resumes a Continue Watching slide and every other press only closes the screen`() {
        val presses = fixture.getJSONArray("presses")
        for (i in 0 until presses.length()) {
            val entry = presses.getJSONObject(i)
            val phase = AmbientIdleController.Phase.entries.first { it.id == entry.getString("phase") }
            val press = AmbientIdleController.Press.entries.first { it.id == entry.getString("press") }
            val outcome = AmbientIdleController.pressOutcome(phase, press, entry.getBoolean("resumable"))
            assertEquals("${press.id} while ${phase.id}", entry.getString("outcome"), outcome.id)
        }
    }

    @Test
    fun `the feed keeps Kids to their own shows and generic art to nothing personal`() {
        val feeds = fixture.getJSONArray("feeds")
        for (i in 0 until feeds.length()) {
            val entry = feeds.getJSONObject(i)
            val name = entry.getString("name")
            val slides = AmbientFeed.build(
                continueWatching = candidates(entry.getJSONArray("continueWatching")),
                airingToday = candidates(entry.getJSONArray("airingToday")),
                watchlist = candidates(entry.getJSONArray("watchlist")),
                forYou = candidates(entry.getJSONArray("forYou")),
                isKids = entry.getBoolean("isKids"),
                genericArt = entry.getBoolean("genericArt"),
            )
            val expected = entry.getJSONArray("slides")
            assertEquals("$name: slide count", expected.length(), slides.size)
            for (j in 0 until expected.length()) {
                val want = expected.getJSONObject(j)
                val slide = slides[j]
                val label = "$name: slide $j"
                assertEquals(label, want.getString("kind"), slide.kind.id)
                assertEquals(label, want.getString("type"), slide.type)
                assertEquals(label, want.getString("id"), slide.id)
                assertEquals(label, want.getBoolean("resumable"), slide.resumable)
                assertEquals(label, want.optString("videoID").ifEmpty { null }, slide.videoId)
                assertEquals(label, if (want.has("resumeSeconds")) want.getDouble("resumeSeconds") else null, slide.resumeSeconds)
            }
        }
    }

    private fun candidates(array: JSONArray): List<AmbientFeed.Candidate> = (0 until array.length()).map { i ->
        val item = array.getJSONObject(i)
        AmbientFeed.Candidate(
            id = item.getString("id"),
            type = item.getString("type"),
            title = item.optString("title"),
            poster = null,
            videoId = item.optString("videoID").ifEmpty { null },
            resumeSeconds = if (item.has("resumeSeconds")) item.getDouble("resumeSeconds") else null,
        )
    }

    private fun ints(array: JSONArray): List<Int> = (0 until array.length()).map(array::getInt)

    companion object {
        /** The shared fixture lives at the repository root; Gradle runs unit tests from the module directory. */
        fun fixtureFile(): File {
            val start = File(requireNotNull(System.getProperty("user.dir"))).absoluteFile
            return generateSequence(start) { it.parentFile }
                .map { File(it, "scripts/fixtures/ambient-idle-v1.json") }
                .firstOrNull(File::isFile) ?: error("The shared ambient fixture is unavailable")
        }
    }
}
