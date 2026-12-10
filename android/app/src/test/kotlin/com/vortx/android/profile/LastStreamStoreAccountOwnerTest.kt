package com.vortx.android.profile

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.model.MediaType
import com.vortx.android.model.Playable
import com.vortx.android.model.StreamSource
import com.vortx.android.sync.RevisionContext
import java.io.File
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The last played source holds a resolved address and debrid identifiers obtained with one account's own
 * keys. The owner profile id is the same fixed value in every account, so the profile key alone does not
 * keep two accounts on one device apart: a saved source is readable only by the owner that saved it.
 */
class LastStreamStoreAccountOwnerTest {
    private val context = RevisionContext()
    private val prefs: SharedPreferences = context.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)
    private var profile = UserProfile.OWNER_ID
    private fun store() = LastStreamStore(context) { profile }
    private val ownerKey = "stremiox.profiles.lastStream.${UserProfile.OWNER_ID}"

    @After fun signOut() = LastStreamStore.activateAccount(null)

    private fun play(store: LastStreamStore, mediaId: String) = store.saveReady(
        mediaId = mediaId,
        mediaType = MediaType.MOVIE,
        playable = Playable(url = "https://cdn.example.invalid/$mediaId.mkv?token=signed", title = mediaId, startPositionMs = 60_000L),
        source = StreamSource(id = "source-$mediaId", addon = "Addon", title = "1080p", url = "https://addon.example.invalid/$mediaId"),
        ref = null,
        linkSavedAtMs = 1_000L,
    )

    @Test fun `the account that saved a source reads it back, also after a restart`() {
        LastStreamStore.activateAccount("account-a")
        play(store(), "tt0001")
        assertEquals("tt0001", store().load()?.mediaId)
        // A new process binds the same saved account again before anything reads the store.
        LastStreamStore.activateAccount(null)
        LastStreamStore.activateAccount("account-a")
        assertEquals("https://cdn.example.invalid/tt0001.mkv?token=signed", store().load()?.url)
    }

    @Test fun `a signed-out device does not read what an account saved`() {
        LastStreamStore.activateAccount("account-a")
        play(store(), "tt0001")
        LastStreamStore.activateAccount(null)
        assertNull(store().load())
    }

    @Test fun `the next account on the same owner profile does not read or extend the previous account's source`() {
        LastStreamStore.activateAccount("account-a")
        play(store(), "tt0001")
        val saved = prefs.getString(ownerKey, null)
        LastStreamStore.activateAccount("account-b")
        val next = store()
        assertNull(next.load())
        next.saveProgress("tt0001", positionMs = 120_000L, force = true)
        assertEquals("a progress tick of another account must not rewrite the saved source", saved, prefs.getString(ownerKey, null))
        play(next, "tt0002")
        assertEquals("tt0002", next.load()?.mediaId)
        // One saved source per profile: the previous account's is gone once the next account plays.
        LastStreamStore.activateAccount("account-a")
        assertNull(store().load())
    }

    @Test fun `an account does not read what was saved while no account was signed in`() {
        play(store(), "tt0001")
        assertEquals("a signed-out device keeps its own direct resume", "tt0001", store().load()?.mediaId)
        LastStreamStore.activateAccount("account-b")
        assertNull(store().load())
    }

    @Test fun `a source saved before owners were recorded is readable by nobody`() {
        LastStreamStore.activateAccount("account-a")
        play(store(), "tt0001")
        val legacy = JSONObject(prefs.getString(ownerKey, null)!!).apply { remove("owner") }
        prefs.edit().putString(ownerKey, legacy.toString()).apply()
        assertNull(store().load())
        LastStreamStore.activateAccount(null)
        assertNull(store().load())
    }

    @Test fun `profiles of one account still keep separate sources`() {
        LastStreamStore.activateAccount("account-a")
        play(store(), "tt0001")
        profile = "profile-two"
        assertNull(store().load())
        play(store(), "tt0002")
        profile = UserProfile.OWNER_ID
        assertEquals("tt0001", store().load()?.mediaId)
    }

    @Test fun `a removed profile's source is forgotten and nothing else is touched`() {
        LastStreamStore.activateAccount("account-a")
        play(store(), "tt0001")
        profile = "profile-two"
        play(store(), "tt0002")
        prefs.edit().putString("stremiox.autoSkip", "kept").apply()
        LastStreamStore.forget(prefs, "profile-two")
        assertFalse(prefs.contains("stremiox.profiles.lastStream.profile-two"))
        assertNull(store().load())
        profile = UserProfile.OWNER_ID
        assertEquals("tt0001", store().load()?.mediaId)
        assertEquals("kept", prefs.getString("stremiox.autoSkip", null))
    }

    private fun read(relative: String): String = listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
        .first(File::isFile).readText()
    private val main = "src/main/kotlin/com/vortx/android/"

    @Test fun `the session manager binds the store to the account wherever it binds the other account stores`() {
        val sync = read(main + "sync/VortXSyncManager.kt")
        val bound = Regex("""AddonPrefsStore\.activateAccount\(([^\n]*)\)\n\s*com\.vortx\.android\.profile\.LastStreamStore\.activateAccount\(([^\n]*)\)\n""")
            .findAll(sync).toList()
        assertEquals(Regex("""AddonPrefsStore\.activateAccount\(""").findAll(sync).count(), bound.size)
        assertEquals(6, bound.size)
        assertTrue(bound.all { it.groupValues[1] == it.groupValues[2] })
        assertEquals(bound.size, Regex("""LastStreamStore\.activateAccount\(""").findAll(sync).count())
    }

    @Test fun `an acknowledged profile removal forgets that profile's source`() {
        val profiles = read(main + "profile/ProfileStore.kt")
        val from = profiles.indexOf("    fun remove(profile: UserProfile): SwitchOutcome? = withDirectProfileWrite {")
        val body = profiles.substring(from, profiles.indexOf("\n    }\n", from))
        val applied = body.indexOf("applyNativeProjection(checkNotNull(nativeGateway).remove(profile.id))")
        val forgotten = body.indexOf("LastStreamStore.forget(prefs, profile.id)")
        assertTrue(applied >= 0 && forgotten > applied)
    }
}
