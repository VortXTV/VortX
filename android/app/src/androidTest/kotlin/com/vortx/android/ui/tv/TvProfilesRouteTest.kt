package com.vortx.android.ui.tv

import android.view.KeyEvent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.width
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.semantics.SemanticsActions
import androidx.compose.ui.test.ExperimentalTestApi
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.assertIsEnabled
import androidx.compose.ui.test.assertIsFocused
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.hasTestTag
import androidx.compose.ui.test.hasText
import androidx.compose.ui.test.onAllNodesWithTag
import androidx.compose.ui.test.onNodeWithTag
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performKeyInput
import androidx.compose.ui.test.performScrollTo
import androidx.compose.ui.test.performScrollToNode
import androidx.compose.ui.test.performSemanticsAction
import androidx.compose.ui.test.performTextInput
import androidx.compose.ui.test.performTextReplacement
import androidx.compose.ui.test.pressKey
import androidx.compose.ui.unit.dp
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import com.vortx.android.data.PreviewCatalogRepository
import com.vortx.android.engine.VortxAccountScope
import com.vortx.android.engine.VortxNativeOwner
import com.vortx.android.home.HomeLayout
import com.vortx.android.profile.NativeProfileGateway
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.ProfileCopyGroup
import com.vortx.android.profile.ProfileDiscoveryPreferences
import com.vortx.android.profile.ProfilePreferenceCopy
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.SessionOwnerSnapshot
import com.vortx.android.ui.theme.VortXTheme
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/** Actual Compose routes, synthetic durable gateway only. No account, JNI, provider or playback is started. */
@RunWith(AndroidJUnit4::class)
@OptIn(ExperimentalTestApi::class)
class TvProfilesRouteTest {
    @get:Rule val compose = createComposeRule()
    private var accountRequests = 0
    private val owner = UserProfile(id = UserProfile.OWNER_ID, name = "Main", avatar = "M", isOwner = true)
    private val other = UserProfile(name = "A very long profile name that must fit a short television viewport without hiding Save", avatar = "K", isKids = true)

    private fun focus(tag: String) {
        // Scroll the lazy parent before looking up an off-screen virtual child such as Save.
        val listTag = when {
            compose.onAllNodesWithTag("tv-profile-editor-list").fetchSemanticsNodes().isNotEmpty() -> "tv-profile-editor-list"
            compose.onAllNodesWithTag("tv-profile-list").fetchSemanticsNodes().isNotEmpty() -> "tv-profile-list"
            else -> null
        }
        if (listTag != null) compose.onNodeWithTag(listTag).performScrollToNode(hasTestTag(tag))
        else if (tag.startsWith("tv-picker-")) compose.onNodeWithTag(tag).performScrollTo()
        compose.onNodeWithTag(tag).performSemanticsAction(SemanticsActions.RequestFocus)
        compose.waitForIdle()
    }

    private fun enter(tag: String) {
        focus(tag)
        compose.onNodeWithTag(tag).performKeyInput { pressKey(Key.Enter) }
        compose.waitForIdle()
    }

    private fun back() {
        InstrumentationRegistry.getInstrumentation().sendKeyDownUpSync(KeyEvent.KEYCODE_BACK)
        compose.waitForIdle()
    }

    private fun management(gateway: FixtureGateway, active: String = owner.id) {
        gateway.active = active
        compose.setContent { VortXTheme { Box(Modifier.width(720.dp).height(360.dp)) { TvProfileManagement(gateway, onBack = {}) } } }
        compose.waitForIdle()
    }

    @Test fun activeEditSaveReadsBackAndPreservesOtherProfileHistory() {
        val gateway = FixtureGateway(listOf(owner, other))
        val otherHistory = gateway.history.getValue(other.id)
        val otherLibrary = gateway.library.getValue(other.id)
        management(gateway)
        enter("tv-profile-${owner.id}")
        compose.onNodeWithTag("tv-profile-name").performTextReplacement("Main renamed")
        enter("tv-profile-save")
        assertEquals("Main renamed", gateway.reload().profiles.single { it.id == owner.id }.name)
        assertEquals(otherHistory, gateway.history.getValue(other.id))
        assertEquals(otherLibrary, gateway.library.getValue(other.id))
        assertTrue(gateway.history.getValue(owner.id).isNotEmpty())
        compose.onNodeWithTag("tv-profile-${owner.id}").assertIsFocused()
    }

    @Test fun managementSelectionDeliversTypedRequestToItsHost() {
        val gateway = FixtureGateway(listOf(owner, other))
        var selected: com.vortx.android.profile.ProfileSelectionRequest? = null
        compose.setContent { VortXTheme { TvProfileManagement(gateway, onBack = {}, onSelected = { selected = it }) } }
        enter("tv-profile-${other.id}")
        assertEquals(other.id, selected?.profile?.id)
        assertEquals(com.vortx.android.profile.ProfileStore.SwitchOutcome.SameAccount, selected?.outcome)
        assertEquals(other.id, gateway.active)
    }

    @Test fun remoteMovesThroughBothFieldsWithoutRefocusingOrLosingTheDraft() {
        val gateway = FixtureGateway(listOf(owner, other))
        compose.setContent { VortXTheme { TvProfilePicker(gateway, onDone = {}, accountControl = com.vortx.android.ui.profilepicker.ProfilePickerAccountControl("Sign in") {}) } }
        enter("tv-picker-add")
        val name = compose.onNodeWithTag("tv-profile-name")
        val avatar = compose.onNodeWithTag("tv-profile-avatar")
        name.assertIsFocused().performTextReplacement("Viewer")
        name.performKeyInput { pressKey(Key.DirectionDown) }
        avatar.assertIsFocused().performTextReplacement("z")
        avatar.performKeyInput { pressKey(Key.DirectionDown) }
        val firstAccent = compose.onNodeWithText(com.vortx.android.ui.theme.VortXAccents.curated.first().label)
        firstAccent.assertIsFocused().performKeyInput { pressKey(Key.DirectionUp) }
        avatar.assertIsFocused().performTextInput("q")
        avatar.performKeyInput { pressKey(Key.DirectionUp) }
        name.assertIsFocused()
        enter("tv-profile-save")
        val saved = gateway.reload().profiles.last()
        assertEquals("Viewer", saved.name)
        assertEquals("Q", saved.avatar)
    }

    @Test fun pickerAddPersistsReloadsAndBackReturnsFocusToAdd() {
        val gateway = FixtureGateway(listOf(owner, other))
        compose.setContent { VortXTheme { TvProfilePicker(gateway, onDone = {}, accountControl = com.vortx.android.ui.profilepicker.ProfilePickerAccountControl("Sign in") { accountRequests++ }) } }
        enter("tv-picker-add")
        compose.onNodeWithTag("tv-profile-name").performTextReplacement("New viewer")
        enter("tv-profile-save")
        assertEquals(3, gateway.reload().profiles.size)
        assertEquals("New viewer", gateway.reload().profiles.last().name)
        compose.onNodeWithTag("tv-picker-add").assertIsFocused()
        enter("tv-picker-add")
        // Leave the text field before sending Back so the keyboard doesn't consume the event.
        focus("tv-profile-cancel")
        compose.onNodeWithTag("tv-profile-cancel").assertIsFocused()
        back()
        compose.onNodeWithTag("tv-picker-add").assertIsFocused()
        assertEquals(3, gateway.reload().profiles.size)
    }

    @Test fun remoteChoosesOnlyAppearanceAndCancelDiscardsAllCopyChoices() {
        val source = owner.copy(oled = true, textScale = 1.2, discovery = ProfileDiscoveryPreferences(hideLiveTab = true))
        val gateway = FixtureGateway(listOf(source, other), allowCopy = true)
        management(gateway)
        enter("tv-profile-add")
        enter("tv-profile-copy-LAYOUT")
        enter("tv-profile-cancel")
        compose.onNodeWithTag("tv-profile-add").assertIsFocused()
        assertEquals(listOf(source, other), gateway.reload().profiles)

        enter("tv-profile-add")
        compose.onNodeWithTag("tv-profile-name").performTextReplacement("New viewer")
        enter("tv-profile-copy-APPEARANCE")
        compose.onNodeWithTag("tv-profile-copy-APPEARANCE").assertIsFocused()
        enter("tv-profile-save")
        val rows = gateway.reload().profiles
        assertEquals(listOf(source, other), rows.dropLast(1))
        assertEquals("New viewer", rows.last().name)
        assertTrue(rows.last().oled)
        assertEquals(1.2, rows.last().textScale, 0.0)
        assertNull(rows.last().discovery)
        compose.onNodeWithTag("tv-profile-add").assertIsFocused()
    }

    @Test fun permittedDeleteConfirmsThroughGatewayAndDoesNotTouchPeerHistory() {
        val gateway = FixtureGateway(listOf(owner, other))
        val ownerHistory = gateway.history.getValue(owner.id)
        management(gateway, other.id)
        enter("tv-profile-${other.id}")
        enter("tv-profile-delete")
        compose.onNodeWithTag("tv-profile-editor-list").assertDoesNotExist()
        compose.onNodeWithText("Keep profile").assertIsFocused()
        // Back from the confirmation restores the actual invoking Delete control.
        back()
        compose.onNodeWithTag("tv-profile-delete").assertIsFocused()
        enter("tv-profile-delete")
        enter("tv-profile-confirm-delete")
        assertEquals(listOf(owner.id), gateway.reload().profiles.map { it.id })
        assertTrue(other.id in gateway.tombstones)
        assertEquals(ownerHistory, gateway.history.getValue(owner.id))
        compose.onNodeWithTag("tv-profile-${owner.id}").assertIsFocused()
    }

    @Test fun ownerAndLastProfileCannotBeDeleted() {
        val gateway = FixtureGateway(listOf(owner))
        management(gateway)
        enter("tv-profile-${owner.id}")
        compose.onNodeWithTag("tv-profile-delete").assertDoesNotExist()
        compose.onNodeWithTag("tv-profile-editor-list").performScrollToNode(hasText("The main or last profile cannot be deleted."))
        compose.onNodeWithText("The main or last profile cannot be deleted.").assertIsDisplayed()
        assertTrue(gateway.tombstones.isEmpty())
    }

    @Test fun lastNonOwnerProfileCannotBeDeleted() {
        val gateway = FixtureGateway(listOf(other))
        management(gateway, other.id)
        enter("tv-profile-${other.id}")
        compose.onNodeWithTag("tv-profile-delete").assertDoesNotExist()
        assertTrue(gateway.tombstones.isEmpty())
    }

    @Test fun lockedInactiveProfileRequiresExactPinBeforeItCanBeEdited() {
        val locked = other.copy(pin = UserProfile.pinHash("1234", other.id))
        val gateway = FixtureGateway(listOf(owner, locked))
        management(gateway)
        enter("tv-profile-${locked.id}")
        compose.onNodeWithTag("tv-profile-list").assertDoesNotExist()
        assertEquals(owner.id, gateway.active)
        compose.onNodeWithText("0").performSemanticsAction(SemanticsActions.RequestFocus).performKeyInput {
            repeat(4) { pressKey(Key.Enter) }
        }
        compose.onNodeWithText("Unlock").performSemanticsAction(SemanticsActions.RequestFocus).performKeyInput { pressKey(Key.Enter) }
        compose.waitForIdle()
        assertEquals(owner.id, gateway.active)
        compose.onNodeWithText("Wrong PIN").assertIsDisplayed()
        back()
        compose.onNodeWithTag("tv-profile-${locked.id}").assertIsFocused()
        enter("tv-profile-${locked.id}")
        // Real D-pad movement from the focused first keypad key enters 1, 2, 3, then 4.
        fun keyOn(digit: String, key: Key) {
            compose.onNodeWithText(digit).assertIsFocused().performKeyInput { pressKey(key) }
            compose.waitForIdle()
        }
        keyOn("1", Key.Enter)
        keyOn("1", Key.DirectionRight)
        keyOn("2", Key.Enter)
        keyOn("2", Key.DirectionRight)
        keyOn("3", Key.Enter)
        keyOn("3", Key.DirectionLeft)
        keyOn("2", Key.DirectionLeft)
        keyOn("1", Key.DirectionDown)
        keyOn("4", Key.Enter)
        compose.onNodeWithText("Unlock").assertIsEnabled().performSemanticsAction(SemanticsActions.RequestFocus)
            .performKeyInput { pressKey(Key.Enter) }
        compose.waitForIdle()
        assertEquals(locked.id, gateway.active)
        enter("tv-profile-${locked.id}")
        compose.onNodeWithTag("tv-profile-name").assertIsDisplayed()
    }

    @Test fun staleAdmissionCannotSaveAndBackRestoresProfileFocus() {
        val gateway = FixtureGateway(listOf(owner, other))
        management(gateway)
        enter("tv-profile-${owner.id}")
        compose.onNodeWithTag("tv-profile-name").performTextReplacement("Rejected stale edit")
        gateway.revision++
        enter("tv-profile-save")
        assertEquals("Main", gateway.reload().profiles.first().name)
        compose.onNodeWithTag("tv-profile-editor-list").performScrollToNode(hasText("Changes could not be confirmed. Reopen this profile before trying again."))
        compose.onNodeWithText("Changes could not be confirmed. Reopen this profile before trying again.").assertIsDisplayed()
        back()
        compose.onNodeWithTag("tv-profile-${owner.id}").assertIsFocused()
    }

    @Test fun settingsProfilesRouteBackRestoresTheInvokingEntry() {
        compose.setContent {
            VortXTheme {
                TvSettingsScreen(repo = PreviewCatalogRepository(), onOpenDownloads = { fail("Unexpected Downloads navigation") })
            }
        }
        compose.onNodeWithText("Profiles").performScrollTo().performSemanticsAction(SemanticsActions.RequestFocus)
            .performKeyInput { pressKey(Key.Enter) }
        compose.waitForIdle()
        back()
        compose.onNodeWithText("Profiles").assertIsFocused()
    }

    private class FixtureGateway(initial: List<UserProfile>, private val allowCopy: Boolean = false) : TvProfileGateway {
        private var encoded = UserProfile.encodeRoster(initial)
        var active = initial.first().id
        var revision = 0
        val history = initial.associate { it.id to listOf("history-${it.id}") }.toMutableMap()
        val library = initial.associate { it.id to listOf("library-${it.id}") }
        val tombstones = mutableSetOf<String>()
        fun reload() = TvProfileGateway.Snapshot(checkNotNull(UserProfile.decodeRoster(encoded)), active)
        override fun read() = reload()
        override fun capture(profile: UserProfile, adding: Boolean, selection: Boolean): TvProfileGateway.Admission? {
            val before = read(); val version = revision
            if (!selection && !adding && before.activeID != profile.id) return null
            if (if (adding) before.profiles.any { it.id == profile.id } else before.profiles.none { it == profile }) return null
            val preview = if (allowCopy && adding) {
                val roster = AdmittedPickerRoster(Any(), SessionOwnerSnapshot.Account("fixture", 1),
                    before.profiles, active, false, true)
                val native = NativeProfileGateway.Projection(before.profiles, active, adultOwner =
                    VortxNativeOwner(VortxAccountScope("account.fixture", active), active, 1L))
                ProfilePreferenceCopy.capture(roster, before.profiles.single { it.id == active }, profile, HomeLayout(), native) {
                    version == revision && active == before.activeID
                }
            } else null
            return TvProfileGateway.Admission(preview) { action ->
                if (version != revision || active != before.activeID) false else runCatching { action(); true }.getOrDefault(false)
            }
        }
        override fun select(profile: UserProfile, admission: TvProfileGateway.Admission): Result<com.vortx.android.profile.ProfileSelectionRequest> = runCatching {
            check(admission.commit { active = profile.id; revision++ }) { "Profile changed" }
            val selectedRevision = revision
            com.vortx.android.profile.ProfileSelectionRequest(profile, com.vortx.android.profile.ProfileStore.SwitchOutcome.SameAccount,
                profile.email, selectedRevision.toLong(), { active == profile.id && revision == selectedRevision })
        }
        override fun save(profile: UserProfile, adding: Boolean, admission: TvProfileGateway.Admission): Boolean = admission.commit {
            encoded = UserProfile.encodeRoster(if (adding) read().profiles + profile else read().profiles.map { if (it.id == profile.id) profile else it })
            revision++
        }
        override fun saveCopy(profile: UserProfile, groups: Set<ProfileCopyGroup>, admission: TvProfileGateway.Admission) =
            admission.commit {
                checkNotNull(admission.copyPreview).create(profile, groups, { null }, { error("No test catalogue rows") }) {
                    encoded = UserProfile.encodeRoster(read().profiles + it)
                    revision++
                    reload().profiles.last()
                }
            }

        override fun remove(profile: UserProfile, admission: TvProfileGateway.Admission): Boolean = admission.commit {
            check(!profile.isOwner && read().profiles.size > 1)
            val retained = read().profiles.filter { it.id != profile.id }
            tombstones += profile.id; encoded = UserProfile.encodeRoster(retained)
            if (active == profile.id) active = retained.first().id
            revision++
        }
    }
}
