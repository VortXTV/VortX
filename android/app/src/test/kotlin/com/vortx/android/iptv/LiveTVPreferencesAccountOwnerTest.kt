package com.vortx.android.iptv

import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.UserProfile
import java.io.File
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * The Live TV favourites, recent channels and reminders are kept per profile on this device, and the owner profile
 * id is the same fixed value in every account. So the profile key alone does not keep two accounts on one device
 * apart: the memory names the device owner it belongs to, under the same fence as the last played source
 * ([LastStreamStore.activateAccount]). Another owner never sees or extends it, and while no owner is confirmed
 * nothing is read or written. Apple forgets the same memory at every account boundary (`DevicePlaybackMemory`).
 */
class LiveTVPreferencesAccountOwnerTest {
    private class MemoryStorage : LiveTVStorage {
        val values = linkedMapOf<String, String>()
        override fun read(key: String): String? = values[key]
        override fun write(key: String, value: String?) {
            if (value == null) values.remove(key) else values[key] = value
        }
        override fun clear() = values.clear()
    }

    private val storage = MemoryStorage()
    private val now = 1_800_000_000_000L
    private val owner = UserProfile.OWNER_ID
    private val reminder = LiveReminder("tv|news", "News", "Headlines", now + 600_000, now + 4_200_000)

    /** The memory as the Live screens build it: the device owner comes from the session manager's fence. */
    private fun memory(profile: String = owner) = LiveTVPreferences(storage, profile, now)

    /** A favourite, two channels opened and a reminder, the way the Live screens record them. */
    private fun use(prefs: LiveTVPreferences) {
        prefs.toggleFavourite("tv|news")
        prefs.recordOpened("tv|sport")
        prefs.recordOpened("tv|news")
        prefs.toggleReminder(reminder, now)
    }

    private fun isEmpty(state: LiveTVPreferences.State) =
        state.favourites.isEmpty() && state.recents.isEmpty() && state.previousKey == null && state.reminders.isEmpty()

    // A new process: nobody is confirmed as the owner yet.
    @Before fun launch() = LastStreamStore.resetOwnerForTest()
    @After fun quit() = LastStreamStore.resetOwnerForTest()

    @Test fun `a second account's owner profile does not see the first account's favourites, recents or reminders`() {
        LastStreamStore.activateAccount("account-a")
        val first = memory()
        use(first)
        assertEquals(listOf("tv|news"), first.state.value.favourites)
        assertEquals("tv|sport", first.state.value.previousKey)

        LastStreamStore.activateAccount("account-b")
        assertTrue("no favourite, recent channel, previous channel or reminder", isEmpty(memory().state.value))
        assertTrue("no reminder banner", memory().dueReminders(reminder.startMs).isEmpty())
        first.refresh(now)
        assertTrue("the store the first account used reads again for the next owner", isEmpty(first.state.value))
    }

    @Test fun `a store still holding the first account's lists does not carry them into the next account's`() {
        LastStreamStore.activateAccount("account-a")
        val first = memory()
        use(first)
        LastStreamStore.activateAccount("account-b")
        first.recordOpened("tv|film")
        assertEquals(listOf("tv|film"), first.state.value.recents)
        assertEquals("""["tv|film"]""", storage.values["vortx.live.recents.$owner"])
        assertNull(storage.values["vortx.live.favorites.$owner"])
        assertNull(storage.values["vortx.live.reminders.$owner"])
        first.toggleFavourite("tv|film")
        assertEquals(listOf("tv|film"), first.state.value.favourites)
    }

    @Test fun `the account that saved its memory reads it back, also after a restart`() {
        LastStreamStore.activateAccount("account-a")
        use(memory())
        // A new process binds the same saved account again before anything reads the memory.
        LastStreamStore.resetOwnerForTest()
        LastStreamStore.activateAccount("account-a")
        val again = memory().state.value
        assertEquals(listOf("tv|news"), again.favourites)
        assertEquals(listOf("tv|news", "tv|sport"), again.recents)
        assertEquals(listOf(reminder), again.reminders)
    }

    @Test fun `a signed-out device and an account do not see each other's memory`() {
        LastStreamStore.activateAccount(null)
        use(memory())
        assertEquals("a signed-out device keeps its own favourites", listOf("tv|news"), memory().state.value.favourites)
        LastStreamStore.activateAccount("account-b")
        assertTrue(isEmpty(memory().state.value))
        memory().toggleFavourite("tv|film")
        LastStreamStore.activateAccount(null)
        assertTrue(isEmpty(memory().state.value))
    }

    @Test fun `before the session manager confirms an owner, and while it cannot tell, nothing is read or written`() {
        LastStreamStore.activateAccount("account-a")
        use(memory())
        val saved = storage.values.toMap()

        LastStreamStore.resetOwnerForTest()
        val early = memory()
        assertTrue("a cold start reads nothing before the session is read", isEmpty(early.state.value))
        use(early)
        assertTrue(isEmpty(early.state.value))
        assertEquals("nothing is saved under an owner nobody confirmed", saved, storage.values.toMap())

        LastStreamStore.activateAccount(null, confirmed = false)
        assertTrue(isEmpty(memory().state.value))
        LastStreamStore.activateAccount("account-a")
        LastStreamStore.ownerUnknown()
        assertTrue("an unreadable session is not the account it named before", isEmpty(memory().state.value))
        assertEquals(saved, storage.values.toMap())

        LastStreamStore.activateAccount("account-a")
        assertEquals("the session is read again and names the same account", listOf("tv|news"), memory().state.value.favourites)
    }

    @Test fun `memory saved with no owner recorded is nobody's`() {
        storage.values["vortx.live.favorites.$owner"] = """["tv|old"]"""
        LastStreamStore.activateAccount("account-a")
        assertTrue(memory().state.value.favourites.isEmpty())
        memory().toggleFavourite("tv|news")
        assertEquals("""["tv|news"]""", storage.values["vortx.live.favorites.$owner"])
    }

    @Test fun `profiles of one account keep separate memory and no account id is stored`() {
        LastStreamStore.activateAccount("5b0e6a4c-account-a")
        use(memory())
        assertTrue(isEmpty(memory("profile-two").state.value))
        memory("profile-two").toggleFavourite("tv|kids")
        assertEquals(listOf("tv|news"), memory().state.value.favourites)
        assertEquals(listOf("tv|kids"), memory("profile-two").state.value.favourites)
        assertFalse("the saved values name their owner without the account id",
            storage.values.values.any { it.contains("5b0e6a4c-account-a") })
    }

    @Test fun `a removed profile's memory is forgotten and every other profile keeps its own`() {
        LastStreamStore.activateAccount("account-a")
        use(memory())
        val removed = memory("profile-two")
        use(removed)
        removed.forgetProfile("profile-two")
        assertTrue("its saved lists go", storage.values.keys.none { it.endsWith(".profile-two") })
        assertTrue("and the store that showed them reads again", isEmpty(removed.state.value))
        assertEquals("every other profile keeps its memory", listOf("tv|news"), memory().state.value.favourites)

        use(memory("profile-three"))
        LiveTVPreferences.forget(storage, "profile-three")
        assertTrue(storage.values.keys.none { it.endsWith(".profile-three") })
        assertEquals(listOf(reminder), memory().state.value.reminders)
    }

    private fun read(relative: String): String = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
        .first(File::isFile).readText()

    @Test fun `an acknowledged profile removal forgets that profile's Live TV memory`() {
        val profiles = read("src/main/kotlin/com/vortx/android/profile/ProfileStore.kt")
        val from = profiles.indexOf("    fun remove(profile: UserProfile): SwitchOutcome? = withDirectProfileWrite {")
        val body = profiles.substring(from, profiles.indexOf("\n    }\n", from))
        val applied = body.indexOf("applyNativeProjection(checkNotNull(nativeGateway).remove(profile.id))")
        val forgotten = body.indexOf("LiveTVPreferences.forgetProfile(appContext, profile.id)")
        assertTrue("profile removal forgets the removed profile's Live TV memory", forgotten >= 0)
        assertTrue("only after the removal was acknowledged", applied in 0 until forgotten)
    }

    @Test fun `each Live screen reads the memory again for whoever owns the device now`() {
        val controls = read("src/main/kotlin/com/vortx/android/ui/components/LiveTVControls.kt")
        assertTrue("opening a Live screen reads the memory again",
            "remember { LiveTVPreferences.shared(context).also { it.refresh() } }" in controls)
        val due = controls.substring(controls.indexOf("fun rememberDueReminder("))
        assertTrue("and so does the reminder check while it is open", "live.refresh(now)" in due.substring(0, due.indexOf("\n}\n")))
    }
}
