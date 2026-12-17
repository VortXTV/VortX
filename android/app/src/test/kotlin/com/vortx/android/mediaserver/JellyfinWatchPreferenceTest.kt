package com.vortx.android.mediaserver

import android.content.SharedPreferences
import com.vortx.android.profile.UserProfile
import java.lang.reflect.Proxy
import org.junit.Assert.*
import org.junit.Test

class JellyfinWatchPreferenceTest {
    private val stored = mutableMapOf<Any, Any?>()
    private val editor = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences.Editor::class.java)) { self, m, args ->
        when (m.name) {
            "putString", "putStringSet" -> { stored[args!![0]] = args[1]; self }
            "remove" -> { stored.remove(args!![0]); self }
            "apply" -> Unit
            else -> error(m.name)
        }
    }
    private val prefs = Proxy.newProxyInstance(javaClass.classLoader, arrayOf(SharedPreferences::class.java)) { _, m, args ->
        when (m.name) {
            "getString", "getStringSet" -> stored[args!![0]] ?: args[1]
            "edit" -> editor
            else -> error(m.name)
        }
    } as SharedPreferences

    @Test fun consentIsScopedAndOldPollingTasksCannotResurrectDisabledHistory() {
        var live = true
        val setting = JellyfinWatchPreference(prefs, "profileA") { live }
        val other = JellyfinWatchPreference(prefs, "profileB") { true }
        assertNull(setting.grant())
        val original = checkNotNull(setting.change(null, true))
        setting.record(original, "cut-A", true)
        assertEquals(true, setting.previous(original, "cut-A"))
        assertNull(setting.previous(original, "cut-B"))
        assertNull(other.grant())
        assertNull(other.previous(original, "cut-A"))
        live = false
        assertNull(setting.grant())
        setting.record(original, "cut-A", false)
        live = true
        assertEquals(true, setting.previous(original, "cut-A"))
        assertNull(setting.change(original, false))
        val replacement = checkNotNull(setting.change(null, true))
        assertNotEquals(original, replacement)
        setting.record(original, "cut-A", true)
        assertEquals(replacement, setting.change(original, false))
        assertNull(setting.previous(replacement, "cut-A"))
        setting.record(replacement, "cut-A", false)
        assertEquals(false, setting.previous(replacement, "cut-A"))
    }

    @Test fun sharedProfilesCannotBorrowAWatchGrantEvenWithTheSameServer() {
        val shared = UserProfile(name = "Shared", avatar = "blue")
        val owner = shared.copy(isOwner = true)
        var viewer: UserProfile? = owner
        var locked = false
        val setting = JellyfinWatchPreference(prefs, "same-key") { watchProfileEligible(viewer, locked) }
        val grant = checkNotNull(setting.change(null, true))
        for (inactive in listOf(shared, shared.copy(usesOwnAccount = true), owner.copy(isKids = true), null)) {
            viewer = inactive
            assertNull(setting.grant())
            assertNull(setting.change(null, true))
        }
        viewer = owner
        locked = true
        assertNull(setting.grant())
        locked = false
        assertEquals(grant, setting.grant())
    }

    @Test fun differentNativeTitleAliasesNeverShareAResetCheckpoint() {
        val setting = JellyfinWatchPreference(prefs, "profile") { true }
        val grant = checkNotNull(setting.change(null, true))
        fun key(id: String) = watchCheckpoint("same-file", "movie", id, id)
        setting.record(grant, key("tt1234567"), true)
        assertNull(setting.previous(grant, key("tmdb:123")))
        assertEquals(true, setting.previous(grant, key("tt1234567")))
    }

    @Test fun malformedConsentNeverStartsARead() {
        val setting = JellyfinWatchPreference(prefs, "profile") { true }
        stored["profile"] = "yes"
        assertNull(setting.grant())
    }
}
