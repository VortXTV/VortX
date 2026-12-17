package com.vortx.android.sources

import android.content.Context
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.RevisionContext
import java.io.File
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * The per-series subtitle on and off choices are kept per profile on this device, and the owner profile id is
 * the same fixed value in every account. So the profile key alone does not keep two accounts on one device
 * apart: a choice is read back only by the owner that made it, under the same fence as the last played source
 * ([LastStreamStore.activateAccount]). Until the session manager confirms who owns the device, and while it
 * cannot tell, nothing is read or written. Apple forgets the same choices at every account boundary
 * (`DevicePlaybackMemory`).
 */
class SeriesSubtitleMemoryAccountOwnerTest {
    private class MemoryPersistence : SeriesSourceStickyPersistence {
        val values = mutableMapOf<String, String>()
        var writable = true
        var failRead = false
        var failWrite = false
        override fun read(key: String): String? {
            if (failRead) throw ClassCastException("Expected a string preference")
            return values[key]
        }
        override fun write(key: String, value: String): Boolean {
            if (failWrite) throw IllegalStateException("Preference storage unavailable")
            if (!writable) return false
            values[key] = value
            return true
        }
        override fun contains(key: String): Boolean = key in values
    }

    private val persistence = MemoryPersistence()
    private var profile = UserProfile.OWNER_ID
    private var clock = 1_000L

    /** The memory as the player builds it: the device owner comes from the session manager's fence. */
    private fun memory() = SeriesSubtitleMemory(persistence, activeProfileId = { profile }, nowMs = { clock++ })

    private val ownerKey = SeriesSubtitleMemory.storageKey(UserProfile.OWNER_ID)
    private fun savedSeries(key: String = ownerKey): Set<String> =
        persistence.values[key]?.let { JSONObject(it).keys().asSequence().toSet() }.orEmpty()

    // A new process: nobody is confirmed as the owner yet.
    @Before fun launch() = LastStreamStore.resetOwnerForTest()
    @After fun quit() = LastStreamStore.resetOwnerForTest()

    @Test fun `reset on this device removes only the reviewed show and retires other player caches`() {
        LastStreamStore.activateAccount("account-a")
        val player = memory()
        val detail = memory()
        player.recordOn("first", "eng", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        player.recordOff("first")
        val shown = requireNotNull(detail.review("first"))
        assertEquals("Off", shown.summary)
        assertEquals(false, player.choice("first")?.enabled)
        assertEquals("Profile defaults", detail.review("second")?.summary)
        player.recordOn("second", "jpn", SeriesSubtitleChoice.Kind.ADDON, forced = true)
        val other = player.choice("second")
        val extra = JSONObject(persistence.values.getValue(ownerKey))
        extra.put("future-format", JSONObject().put("unknown", 9))
        persistence.values[ownerKey] = extra.toString()
        assertTrue(detail.reset(shown, "first") { true })
        assertNull(player.choice("first"))
        assertEquals(other, memory().choice("second"))
        assertEquals(9, JSONObject(persistence.values.getValue(ownerKey)).getJSONObject("future-format").getInt("unknown"))
        assertFalse("confirmation is one-use", detail.reset(shown, "first") { true })
    }

    @Test fun `unreadable subtitle storage hides the review and refuses a pending reset`() {
        LastStreamStore.activateAccount("account-a")
        val detail = memory()
        detail.recordOff("first")
        val shown = requireNotNull(detail.review("first"))
        val original = persistence.values.getValue(ownerKey)
        persistence.failRead = true
        assertNull(memory().review("first"))
        assertNull("a cached view must not make an unreadable preference look editable", detail.review("first"))
        assertFalse(detail.reset(shown, "first") { true })
        assertEquals(original, persistence.values[ownerKey])
        persistence.failRead = false
        assertEquals("Off", detail.review("first")?.summary)
    }

    @Test fun `the player does not replace unreadable storage or cache a failed read`() {
        LastStreamStore.activateAccount("account-a")
        memory().recordOff("first")
        val original = persistence.values.getValue(ownerKey)
        val player = memory()
        persistence.failRead = true
        assertNull(player.choice("first"))
        player.recordOff("second")
        assertEquals(original, persistence.values[ownerKey])
        persistence.failRead = false
        assertEquals(false, player.choice("first")?.enabled)
        persistence.failWrite = true
        player.recordOff("second")
        assertEquals(original, persistence.values[ownerKey])
        persistence.failWrite = false
        val shown = requireNotNull(player.review("first"))
        persistence.values[ownerKey] = "wrong shape"
        assertNull(memory().review("first"))
        assertFalse(player.reset(shown, "first") { true })
        assertEquals("wrong shape", persistence.values[ownerKey])
    }

    @Test fun `a storage exception refuses a reset without losing the displayed choice`() {
        LastStreamStore.activateAccount("account-a")
        val detail = memory()
        detail.recordOff("first")
        val shown = requireNotNull(detail.review("first"))
        val original = persistence.values.getValue(ownerKey)
        persistence.failWrite = true
        assertFalse(detail.reset(shown, "first") { true })
        assertEquals(original, persistence.values[ownerKey])
        assertEquals("Off", detail.review("first")?.summary)
        persistence.failWrite = false
        assertTrue(detail.reset(shown, "first") { true })
    }

    @Test fun `stale or refused subtitle resets never overwrite an active choice`() {
        val detail = memory()
        assertNull(detail.review("first"))
        LastStreamStore.activateAccount("account-a")
        detail.recordOff("first")
        val shown = requireNotNull(detail.review("first"))
        val original = persistence.values.getValue(ownerKey)
        assertFalse(detail.reset(shown, "other") { true })
        assertFalse(detail.reset(shown, "first") { false })
        var checks = 0
        assertFalse(detail.reset(shown, "first") { ++checks == 1 })
        profile = "other-profile"
        assertFalse(detail.reset(shown, "first") { true })
        profile = UserProfile.OWNER_ID
        LastStreamStore.activateAccount("account-b")
        assertFalse(detail.reset(shown, "first") { true })
        LastStreamStore.activateAccount("account-a")
        persistence.writable = false
        assertFalse(detail.reset(shown, "first") { true })
        persistence.writable = true
        assertEquals(original, persistence.values[ownerKey])
        memory().recordOn("first", "fr", SeriesSubtitleChoice.Kind.ADDON, forced = false)
        assertFalse(detail.reset(shown, "first") { true })
        assertEquals("fr", detail.choice("first")?.language)
        val changed = requireNotNull(detail.review("first"))
        assertTrue(detail.reset(changed, "first") { true })
        assertEquals("Profile defaults", memory().review("first")?.summary)
    }

    @Test fun `a second account's owner profile does not read the first account's per-series choice`() {
        LastStreamStore.activateAccount("account-a")
        val first = memory()
        first.recordOn("tt0001", "jpn", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        first.recordOff("tt0001")
        first.recordOn("tt0002", "eng", SeriesSubtitleChoice.Kind.ADDON, forced = false)
        assertEquals(false, first.choice("tt0001")?.enabled)
        assertEquals(true, first.choice("tt0002")?.enabled)

        LastStreamStore.activateAccount("account-b")
        assertNull("the next account's owner profile does not inherit the explicit Off", memory().choice("tt0001"))
        assertNull("nor the explicit On", memory().choice("tt0002"))
        assertNull("nor through the memory the first account used, from its in-memory view", first.choice("tt0001"))
        assertNull(first.choice("tt0002"))

        memory().recordOn("tt0003", "en", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        assertEquals("the next account's first choice does not carry the first account's choices",
            setOf("tt0003"), savedSeries())
        LastStreamStore.activateAccount("account-a")
        assertNull("one value per profile: the first account's choices are gone once the next account chose",
            memory().choice("tt0001"))
        assertNull("and the first account does not read the next account's choice", memory().choice("tt0003"))
    }

    @Test fun `the account that chose reads its choice back, also after a restart`() {
        LastStreamStore.activateAccount("account-a")
        memory().recordOff("tt0001")
        assertEquals(false, memory().choice("tt0001")?.enabled)
        // A new process binds the same saved account again before anything reads the memory.
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("account-a")
        assertEquals(false, memory().choice("tt0001")?.enabled)
        memory().recordOn("tt0002", "en", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        assertEquals("the account's own choices are extended, not replaced", setOf("tt0001", "tt0002"), savedSeries())
    }

    @Test fun `a signed-out device and an account do not read each other's choices`() {
        LastStreamStore.activateAccount(null)
        memory().recordOn("tt0001", "en", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        assertEquals("a signed-out device keeps its own choice", true, memory().choice("tt0001")?.enabled)
        LastStreamStore.activateAccount("account-b")
        assertNull(memory().choice("tt0001"))
        memory().recordOff("tt0002")
        LastStreamStore.activateAccount(null)
        assertNull(memory().choice("tt0002"))
    }

    @Test fun `before the session manager confirms an owner, and while it cannot tell, nothing is read or written`() {
        LastStreamStore.activateAccount("account-a")
        memory().recordOff("tt0001")
        val saved = persistence.values[ownerKey]

        LastStreamStore.resetOwnerForTest()
        val early = memory()
        assertNull("a cold start reads nothing before the session is read", early.choice("tt0001"))
        early.recordOn("tt0002", "en", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        assertEquals("nothing is saved under an owner nobody confirmed", saved, persistence.values[ownerKey])

        LastStreamStore.activateAccount(null, confirmed = false)
        assertNull(memory().choice("tt0001"))
        memory().recordOn("tt0002", "en", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        LastStreamStore.activateAccount("account-a")
        LastStreamStore.ownerUnknown()
        assertNull("an unreadable session is not the account it named before", memory().choice("tt0001"))
        memory().recordOn("tt0002", "en", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        assertEquals(saved, persistence.values[ownerKey])

        LastStreamStore.activateAccount("account-a")
        assertEquals("the session is read again and names the same account", false, memory().choice("tt0001")?.enabled)
    }

    @Test fun `choices saved before owners were recorded are read by nobody and replaced by the next choice`() {
        persistence.values[ownerKey] =
            """{"tt0001":{"enabled":false,"language":"ja","kind":"embedded","forced":false,"ts":1.0}}"""
        for (owner in listOf("account-a", null, "account-b")) {
            LastStreamStore.activateAccount(owner)
            assertNull("no owner reads a choice that names nobody ($owner)", memory().choice("tt0001"))
        }
        memory().recordOn("tt0002", "en", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        assertEquals(setOf("tt0002"), savedSeries())
    }

    @Test fun `profiles of one account keep separate choices and no account id is stored`() {
        LastStreamStore.activateAccount("5b0e6a4c-account-a")
        memory().recordOff("tt0001")
        profile = "profile-two"
        assertNull(memory().choice("tt0001"))
        memory().recordOn("tt0001", "en", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        profile = UserProfile.OWNER_ID
        assertEquals(false, memory().choice("tt0001")?.enabled)
        assertFalse("the saved values name their owner without the account id",
            persistence.values.values.any { it.contains("5b0e6a4c-account-a") })
    }

    @Test fun `a removed profile's choices are forgotten and nothing else is touched`() {
        // The settings file the app keeps the choices in, shared by the profile store's removal.
        val prefs = RevisionContext().getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)
        val settings = object : SeriesSourceStickyPersistence {
            override fun read(key: String): String? = prefs.getString(key, null)
            override fun write(key: String, value: String): Boolean = prefs.edit().putString(key, value).commit()
            override fun contains(key: String): Boolean = prefs.contains(key)
        }
        LastStreamStore.activateAccount("account-a")
        val removed = SeriesSubtitleMemory(settings, activeProfileId = { "profile-two" })
        val kept = SeriesSubtitleMemory(settings, activeProfileId = { UserProfile.OWNER_ID })
        removed.recordOff("tt0001")
        kept.recordOn("tt0001", "en", SeriesSubtitleChoice.Kind.EMBEDDED, forced = false)
        prefs.edit().putString("stremiox.autoSkip", "kept").apply()
        assertEquals(false, removed.choice("tt0001")?.enabled)

        SeriesSubtitleMemory.forget(prefs, "profile-two")
        assertFalse(prefs.contains(SeriesSubtitleMemory.storageKey("profile-two")))
        assertNull("nor is it read from the memory's in-memory view", removed.choice("tt0001"))
        assertEquals("every other profile keeps its choices", true, kept.choice("tt0001")?.enabled)
        assertEquals("kept", prefs.getString("stremiox.autoSkip", null))
    }

    private fun read(relative: String): String = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
        .first(File::isFile).readText()

    @Test fun `phone and TV both require a review before removing the active show's subtitle override`() {
        val ui = "src/main/kotlin/com/vortx/android/ui/"
        assertTrue(read(ui + "screens/DetailScreen.kt").contains("viewModel, m.data, tv = false, manual = beginDetailInteraction"))
        assertTrue(read(ui + "tv/TvDetailScreen.kt").contains("viewModel, detail, tv = true, manual = onQueueInteraction"))
        val control = read(ui + "components/SeriesSubtitleDetailControl.kt")
        assertTrue(control.contains("if (confirm)") && control.contains("Dialog(onDismissRequest = close)"))
        assertTrue(control.contains("memory.reset(review, detail.id)") &&
            control.contains("PlaybackOwnerEpoch.isCurrent(owner)") &&
            control.contains("profiles.pickerRoster.value === roster"))
        assertFalse(control.contains("setWatched(") || control.contains("forget("))
    }

    @Test fun `an acknowledged profile removal forgets that profile's choices`() {
        val profiles = read("src/main/kotlin/com/vortx/android/profile/ProfileStore.kt")
        val from = profiles.indexOf("    fun remove(profile: UserProfile): SwitchOutcome? = withDirectProfileWrite {")
        val body = profiles.substring(from, profiles.indexOf("\n    }\n", from))
        val applied = body.indexOf("applyNativeProjection(checkNotNull(nativeGateway).remove(profile.id))")
        val forgotten = body.indexOf("SeriesSubtitleMemory.forget(prefs, profile.id)")
        assertTrue("profile removal forgets the removed profile's per-series subtitle choices", forgotten >= 0)
        assertTrue("only after the removal was acknowledged", applied in 0 until forgotten)
    }
}
