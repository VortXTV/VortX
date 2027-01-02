package com.vortx.android.ui.randompick

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.NativeSourceSelection
import com.vortx.android.engine.VortxAccountScope
import com.vortx.android.engine.VortxNativeOwner
import com.vortx.android.profile.UserProfile
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Test

class RandomEpisodeAccessTest {
    private val owner = ContinueWatchingOwner("profile-a", "slot-a", "account-a", true, 3)
    private val profile = UserProfile(id = "profile-a", name = "Viewer", avatar = "ember", pin = "pin-v1")
    private val session = Any()
    private val viewer = Any()
    private val native = VortxNativeOwner(VortxAccountScope("fixture", profile.id), profile.id, 7)
    private val access = requireNotNull(capture())

    @Test fun actualProfilePickerAndSourceBindingAreRequired() {
        assertEquals(owner, access.owner)
        assertEquals("tt123", access.effectiveMetaId)
        assertNull(capture(currentProfile = null))
        assertNull(capture(currentProfile = profile.copy(isKids = true)))
        assertNull(capture(needsPicker = true))
        assertNull(capture(routeAdmitted = false))
        assertNull(capture(metaId = ""))
        assertNull(capture(sourceProfileId = "different"))
        assertNull(capture(currentOwner = owner.copy(profileId = "different")))
    }

    @Test fun fullOwnerProfileAndRecoveredMetaChangesCannotReuseAnOldWitness() {
        assertNotEquals(access, capture(currentOwner = owner.copy(accountSlot = "other")))
        assertNotEquals(access, capture(currentOwner = owner.copy(principal = "other")))
        assertNotEquals(access, capture(currentOwner = owner.copy(usesEngineHistory = false)))
        assertNotEquals(access, capture(currentOwner = owner.copy(revision = 4)))
        assertNotEquals(access, capture(currentProfile = profile.copy(isKids = true)))
        assertNotEquals(access, capture(currentProfile = profile.copy(pin = "pin-v2")))
        assertNotEquals(access, capture(currentProfile = profile.copy(isOwner = true)))
        assertNotEquals(access, capture(currentProfile = profile.copy(usesOwnAccount = true)))
        assertNotEquals(access, capture(metaId = "tt456"))
    }

    @Test fun sameViewerAndSourcesSurvivePublicationButAReentryOrDifferentProviderCannot() {
        val updated = profile.copy(name = "Edited", avatar = "moon", accentID = "blue")
        val continued = requireNotNull(capture(currentProfile = updated, source = native.copy(editRevision = 5)))
        assertEquals(access, continued)
        assertEquals(access.hashCode(), continued.hashCode())
        assertNotEquals(access, capture(selection = Any()))
        assertNotEquals(access, capture(mount = Any()))
        assertNotEquals(access, capture(source = native.copy(profileID = "other")))
        assertNotEquals(access, capture(source = native.copy(revision = 8)))
        assertNotEquals(access, capture(source = native.copy(installationRevision = 1)))
        assertNotEquals(access, capture(source = native.copy(selectionRevision = 1)))
    }

    private fun capture(
        currentOwner: ContinueWatchingOwner = owner,
        currentProfile: UserProfile? = profile,
        needsPicker: Boolean = false,
        metaId: String = "tt123",
        sourceProfileId: String = "profile-a",
        routeAdmitted: Boolean = true,
        selection: Any = viewer,
        source: VortxNativeOwner = native,
        mount: Any = session,
    ) = RandomEpisodeAccess.capture(currentOwner, currentProfile, needsPicker, metaId, sourceProfileId, routeAdmitted,
        selection, NativeSourceSelection(mount, source))
}
