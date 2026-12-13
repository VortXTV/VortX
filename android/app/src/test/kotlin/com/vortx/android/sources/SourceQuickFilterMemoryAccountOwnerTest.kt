package com.vortx.android.sources

import android.content.Context
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.RevisionContext
import java.io.File
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * Remember filters keeps the source list chips per profile on this device, and the owner profile id is the same
 * fixed value in every account. So the profile key alone does not keep two accounts on one device apart: the
 * chips are read back only by the owner that chose them, under the same fence as the last played source
 * ([LastStreamStore.activateAccount]). Until the session manager confirms who owns the device, and while it
 * cannot tell, nothing is read or written. Apple forgets the same chips at every account boundary
 * (`DevicePlaybackMemory`).
 */
class SourceQuickFilterMemoryAccountOwnerTest {
    private class MemoryStore : SourceQuickFilterMemory.Store {
        override var enabled = true
        val values = linkedMapOf<String, String>()
        override fun read(key: String): String? = values[key]
        override fun write(key: String, value: String?) { if (value == null) values.remove(key) else values[key] = value }
        override fun keys(): Set<String> = values.keys.toSet()
    }

    private val store = MemoryStore()
    private var profile = UserProfile.OWNER_ID

    /** The memory as the source lists build it: the device owner comes from the session manager's fence. */
    private fun memory() = SourceQuickFilterMemory(store, activeProfileId = { profile })

    private val ownerKey = SourceQuickFilterMemory.storageKey(UserProfile.OWNER_ID)
    private val confirmedDolbyVision = SourceQuickFilters(cache = SourceCacheFacet.CONFIRMED, range = SourceRangeFacet.DOLBY_VISION)

    // A new process: nobody is confirmed as the owner yet.
    @Before fun launch() = LastStreamStore.resetOwnerForTest()
    @After fun quit() = LastStreamStore.resetOwnerForTest()

    @Test fun `a second account's owner profile does not open with the first account's chips`() {
        LastStreamStore.activateAccount("account-a")
        memory().remember(confirmedDolbyVision)
        assertEquals(confirmedDolbyVision, memory().restored())

        LastStreamStore.activateAccount("account-b")
        assertEquals("the next account's owner profile opens with no chips", SourceQuickFilters(), memory().restored())
        memory().remember(SourceQuickFilters(codec = SourceCodecFacet.AV1))
        assertEquals(SourceQuickFilters(codec = SourceCodecFacet.AV1), memory().restored())

        LastStreamStore.activateAccount("account-a")
        assertEquals("and the first account does not read the next account's chips", SourceQuickFilters(), memory().restored())
    }

    @Test fun `the account that chose reads its chips back, also after a restart`() {
        LastStreamStore.activateAccount("account-a")
        memory().remember(confirmedDolbyVision)
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("account-a")
        assertEquals(confirmedDolbyVision, memory().restored())
    }

    @Test fun `a signed-out device and an account do not read each other's chips`() {
        LastStreamStore.activateAccount(null)
        memory().remember(confirmedDolbyVision)
        assertEquals("a signed-out device keeps its own chips", confirmedDolbyVision, memory().restored())
        LastStreamStore.activateAccount("account-b")
        assertEquals(SourceQuickFilters(), memory().restored())
    }

    @Test fun `before the session manager confirms an owner, and while it cannot tell, nothing is read or written`() {
        LastStreamStore.activateAccount("account-a")
        memory().remember(confirmedDolbyVision)
        val saved = store.values.toMap()

        LastStreamStore.resetOwnerForTest()
        assertEquals("a cold start reads nothing before the session is read", SourceQuickFilters(), memory().restored())
        memory().remember(SourceQuickFilters(codec = SourceCodecFacet.HEVC))
        memory().remember(SourceQuickFilters())
        assertEquals("nothing is saved or cleared under an owner nobody confirmed", saved, store.values.toMap())

        LastStreamStore.activateAccount("account-a")
        LastStreamStore.ownerUnknown()
        assertEquals("an unreadable session is not the account it named before", SourceQuickFilters(), memory().restored())
        memory().remember(SourceQuickFilters(codec = SourceCodecFacet.HEVC))
        assertEquals(saved, store.values.toMap())

        LastStreamStore.activateAccount("account-a")
        assertEquals("the session is read again and names the same account", confirmedDolbyVision, memory().restored())
    }

    @Test fun `chips saved before owners were recorded are read by nobody`() {
        store.values[ownerKey] = """{"cache":"CONFIRMED","range":"DOLBY_VISION"}"""
        for (owner in listOf("account-a", null, "account-b")) {
            LastStreamStore.activateAccount(owner)
            assertEquals("no owner reads chips that name nobody ($owner)", SourceQuickFilters(), memory().restored())
        }
    }

    @Test fun `profiles of one account keep separate chips and no account id is stored`() {
        LastStreamStore.activateAccount("5b0e6a4c-account-a")
        memory().remember(confirmedDolbyVision)
        profile = "profile-two"
        assertEquals(SourceQuickFilters(), memory().restored())
        memory().remember(SourceQuickFilters(codec = SourceCodecFacet.HEVC))
        profile = UserProfile.OWNER_ID
        assertEquals(confirmedDolbyVision, memory().restored())
        assertFalse("the saved values name their owner without the account id",
            store.values.values.any { it.contains("5b0e6a4c-account-a") })
    }

    @Test fun `a removed profile's chips are forgotten and nothing else is touched`() {
        // The settings file the app keeps the chips in, shared by the profile store's removal.
        val context = RevisionContext()
        val prefs = context.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)
        LastStreamStore.activateAccount("account-a")
        profile = "profile-two"
        SourceQuickFilterMemory(context, activeProfileId = { profile }).apply {
            setEnabled(true)
            remember(SourceQuickFilters(codec = SourceCodecFacet.AV1))
        }
        profile = UserProfile.OWNER_ID
        SourceQuickFilterMemory(context, activeProfileId = { profile }).remember(confirmedDolbyVision)
        prefs.edit().putString("vortx.unrelated.setting", "kept").apply()
        assertTrue(prefs.contains(SourceQuickFilterMemory.storageKey("profile-two")))

        SourceQuickFilterMemory.forget(prefs, "profile-two")
        assertFalse(prefs.contains(SourceQuickFilterMemory.storageKey("profile-two")))
        profile = "profile-two"
        assertEquals(SourceQuickFilters(), SourceQuickFilterMemory(context, activeProfileId = { profile }).restored())
        profile = UserProfile.OWNER_ID
        assertEquals("every other profile keeps its chips", confirmedDolbyVision,
            SourceQuickFilterMemory(context, activeProfileId = { profile }).restored())
        assertTrue("the setting stays", prefs.getBoolean(SourceQuickFilterMemory.ENABLED_KEY, false))
        assertEquals("kept", prefs.getString("vortx.unrelated.setting", null))
    }

    private fun read(relative: String): String = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
        .first(File::isFile).readText()

    @Test fun `an acknowledged profile removal forgets that profile's chips`() {
        val profiles = read("src/main/kotlin/com/vortx/android/profile/ProfileStore.kt")
        val from = profiles.indexOf("    fun remove(profile: UserProfile): SwitchOutcome? = withDirectProfileWrite {")
        val body = profiles.substring(from, profiles.indexOf("\n    }\n", from))
        val applied = body.indexOf("applyNativeProjection(checkNotNull(nativeGateway).remove(profile.id))")
        val forgotten = body.indexOf("SourceQuickFilterMemory.forget(prefs, profile.id)")
        assertTrue("profile removal forgets the removed profile's remembered chips", forgotten >= 0)
        assertTrue("only after the removal was acknowledged", applied in 0 until forgotten)
    }
}
