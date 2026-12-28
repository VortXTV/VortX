package com.vortx.android.ui.settings

import com.vortx.android.player.CaptionViewer
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.LayoutMemoryPreferences
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import org.junit.Assert.*
import org.junit.Test

class ViewerLayoutOwnershipTest {
    @Test fun removingAProfileForgetsOnlyThatViewersLayout() {
        val account = SessionOwnerSnapshot.Account("household", 41)
        val adult = UserProfile(id = "one", name = "One", avatar = "A")
        val second = UserProfile(id = "two", name = "Two", avatar = "B")
        val child = UserProfile(id = "kid", name = "Child", avatar = "C", isKids = true)
        fun open(profile: UserProfile, selecting: Boolean = false): CaptionViewer? {
            val roster = AdmittedPickerRoster(Any(), account, listOf(adult, second, child), profile.id, selecting, true)
            return CaptionViewer.resolve(account.id, account, roster, profile, Any())
        }
        assertNull(open(child))
        assertNull(open(adult, selecting = true))
        val first = checkNotNull(open(adult))
        val other = checkNotNull(open(second))
        val guest = checkNotNull(CaptionViewer.resolve("signed-out", SessionOwnerSnapshot.SignedOutLocal(42), null, null, null))
        val anotherAccount = checkNotNull(CaptionViewer.key("elsewhere", adult.id))
        val keys = listOf(first.key, other.key, guest.key, anotherAccount).map(::viewerLayoutKey)
        assertEquals(4, keys.toSet().size)
        val simple = ViewerLayout(simple = true, typeface = ViewerTypeface.SERIF).encode()
        val file = LayoutMemoryPreferences(keys.associateWith { simple } + (first.key to "independent"))
        forgetSettingsOrder(file, adult.id, account.id)
        assertFalse(file.contains(keys.first()))
        assertEquals("independent", file.getString(first.key, null))
        for (key in keys.drop(1)) assertEquals(simple, file.getString(key, null))
    }
}
