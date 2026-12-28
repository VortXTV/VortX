package com.vortx.android.profile

import com.vortx.android.engine.NativeProfileAccess
import com.vortx.android.engine.VortxAccountScope
import com.vortx.android.engine.VortxNativeOwner
import com.vortx.android.engine.VortxNativeRead
import com.vortx.android.home.HomeLayout
import com.vortx.android.home.HomeWatchOptions
import com.vortx.android.sync.SessionOwnerSnapshot
import java.util.concurrent.CancellationException
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ProfilePreferenceCopyTest {
    private val main = UserProfile(
        id = UserProfile.OWNER_ID, name = "Main", avatar = "M", isOwner = true, familyEdit = true,
        email = "example@invalid.test", accentID = "ocean", oled = true, textScale = 1.2,
        disabledAddons = listOf("private"), playback = PlaybackPrefs("fr", "es", "", "", "", "", ""),
        discovery = ProfileDiscoveryPreferences(
            catalogOrder = listOf("https://invalid.test/private|movie|one", "b|series|two"),
            hiddenCatalogs = listOf("b|series|two"), hideLiveTab = true, showCollectionsHome = false,
            regionOverride = "US", filtersData = "private", providerOrder = listOf(8), selectedProviders = listOf(9),
            hiddenHubCategories = listOf("private"), continueWatchingSource = "remote",
        ),
    )
    private val other = UserProfile(name = "Existing", avatar = "E")
    private val draft = UserProfile(name = "New viewer", avatar = "N", accentID = "rose")
    private val a = HomeLayout.rowKey("https://invalid.test/private|movie|one")
    private val b = HomeLayout.rowKey("b|series|two")
    private val c = HomeLayout.rowKey("c|series|three")
    private val folder = HomeLayout.folderKey("local")
    private val local = HomeLayout(
        folders = listOf(HomeLayout.Folder(folder, "Private folder", listOf(a, c))),
        order = listOf(b, folder), pinned = setOf(c), hidden = setOf(folder),
        watch = HomeWatchOptions(recent = true), genres = mapOf(a to HomeLayout.genreKey(a, "manifest", "action")),
    )
    private var live = true
    private var encoded: String? = null
    private var saved: UserProfile? = null
    private val all = ProfileCopyGroup.entries.toSet()
    private fun adult(roster: AdmittedPickerRoster) = NativeProfileGateway.Projection(
        roster.profiles, roster.activeID, adultOwner =
            VortxNativeOwner(VortxAccountScope("account.fixture", main.id), roster.activeID, 1L),
    )

    private fun capture(
        source: UserProfile = main, pending: Boolean = false, selected: Boolean = true,
        active: String = source.id, destination: UserProfile = draft,
    ): ProfilePreferenceCopy? {
        val roster = AdmittedPickerRoster(Any(), SessionOwnerSnapshot.Account("fixture", 1),
            listOf(source, other), active, pending, selected)
        return ProfilePreferenceCopy.capture(roster, source, destination, local, adult(roster)) { live }
    }
    private fun copy(
        groups: Set<ProfileCopyGroup>, preview: ProfilePreferenceCopy = checkNotNull(capture()),
        target: UserProfile = draft, write: (String?) -> Boolean = { encoded = it; true },
        create: (UserProfile) -> UserProfile = { saved = it; it },
    ) = preview.create(target, groups, { encoded }, write, create)

    private fun native(change: (JSONObject) -> Unit = {}): NativeProfileGateway.Projection {
        val profile = JSONObject("""{"id":"selected","name":"Main","owner":true,"deleted":false,
            "account":{"kind":"local_only"},"parental":{"kids":false,"familyEdit":false},
            "settings":{"accent":"ocean","oled":true,"textScale":1200,"disabledAddons":[]}}""")
        change(profile)
        val state = JSONObject().put("activeProfileId", "selected")
            .put("roster", JSONObject().put("profiles", JSONObject().put("selected", profile)))
        val owner = VortxNativeOwner(VortxAccountScope("account.fixture", "selected"), "selected", 1L)
        return NativeProfileAccess.projection(VortxNativeRead(owner, state))
    }

    @Test fun maturityCeilingAndPendingAccountsCannotCopyOrSeedTheAccent() {
        for (projection in listOf(
            native { it.getJSONObject("parental").put("maturityCeiling", "PG") },
            native { it.getJSONObject("account").put("kind", "pending_own") },
            native { it.getJSONObject("parental").put("kids", "false") },
            native { it.getJSONObject("parental").put("maturityCeiling", 12) },
            native { it.put("locked", true) },
            native { it.put("pin", "fixture") },
            native { it.put("deleted", "false") },
            native { it.getJSONObject("parental").put("locked", true) },
            native { it.getJSONObject("parental").put("familyEdit", "false") },
            native { it.getJSONObject("account").put("kind", "own") },
            native { it.getJSONObject("parental").put("kids", true) },
        )) {
            val source = projection.profiles.single()
            val roster = AdmittedPickerRoster(Any(), SessionOwnerSnapshot.Account("fixture", 1),
                projection.profiles, source.id, false, true)
            val fresh = ProfilePreferenceCopy.newDraft()
            val preview = ProfilePreferenceCopy.capture(roster, source, fresh, HomeLayout(), projection) { true }
            assertNull(projection.adultOwner)
            assertNull(preview)
            assertEquals("ember", preview?.inheritedAccent ?: fresh.accentID)
        }
        assertNull(capture(destination = draft.copy(usesOwnAccount = true)))
    }

    @Test fun ordinaryDraftInheritsOnlyWithExactNativeAdultEvidence() {
        val fresh = ProfilePreferenceCopy.newDraft()
        assertEquals(UserProfile(id = fresh.id, name = "", avatar = "🎬"), fresh)
        for (native in listOf(native(), native { it.getJSONObject("account").put("kind", "own").put("value", "linked") })) {
            val source = native.profiles.single()
            val roster = AdmittedPickerRoster(Any(), SessionOwnerSnapshot.Account("fixture", 1), native.profiles, source.id, false, true)
            val preview = checkNotNull(ProfilePreferenceCopy.capture(roster, source, fresh, HomeLayout(), native) { live })
            assertEquals("ocean", preview.inheritedAccent)
            val inherited = fresh.copy(accentID = checkNotNull(preview.inheritedAccent))
            copy(emptySet(), preview, inherited)
            assertEquals(inherited, saved)
            assertNull(encoded)
            assertNull(ProfilePreferenceCopy.capture(roster, source, fresh, HomeLayout(), native.copy(adultOwner = null)) { true })
            val different = AdmittedPickerRoster(Any(), SessionOwnerSnapshot.Account("elsewhere", 1), native.profiles, source.id, false, true)
            assertNull(ProfilePreferenceCopy.capture(different, source, fresh, HomeLayout(), native) { true })
            live = false
            assertThrows(IllegalStateException::class.java) { copy(emptySet(), preview, inherited) }
            live = true
        }
        assertNull(native { it.put("deleted", true) }.adultOwner)
        for (flag in listOf("deleted", "owner", "kids", "familyEdit")) {
            val result = runCatching { native {
                (if (flag in listOf("kids", "familyEdit")) it.getJSONObject("parental") else it).remove(flag)
            } }
            assertNull(result.getOrNull()?.adultOwner)
        }
    }

    @Test fun saveRequiresAnUnchangedAdultEvenWhenTheProjectedProfilesAreIdentical() {
        val initial = native()
        val source = initial.profiles.single()
        val roster = AdmittedPickerRoster(Any(), SessionOwnerSnapshot.Account("fixture", 1), initial.profiles, source.id, false, true)
        val preview = checkNotNull(ProfilePreferenceCopy.capture(roster, source, draft, local, initial) { live })
        assertTrue(preview.permitsSave(initial, roster, source))
        val pg = native { it.getJSONObject("parental").put("maturityCeiling", "PG") }
        assertEquals(initial.profiles, pg.profiles)
        assertFalse(preview.permitsSave(pg, roster, source))
        assertFalse(preview.permitsSave(initial.copy(adultOwner = initial.adultOwner?.copy(revision = 2)), roster, source))
        live = false
        assertFalse(preview.permitsSave(initial, roster, source))
    }

    @Test fun onlySelectedFieldsSurviveSwitchAndReload() {
        val original = UserProfile.encodeRoster(listOf(main, other))
        val preview = checkNotNull(capture())
        assertEquals(3, preview.catalogues.hidden.size)
        assertEquals(listOf(b, c, a), preview.catalogues.order)
        copy(all)
        val reloaded = checkNotNull(UserProfile.decodeRoster(UserProfile.encodeRoster(listOf(main, other, checkNotNull(saved)))))
        assertEquals(original, UserProfile.encodeRoster(reloaded.dropLast(1)))
        val switched = reloaded.single { it.id == draft.id }
        assertEquals(draft.copy(accentID = "ocean", oled = true, textScale = 1.2,
            discovery = ProfileDiscoveryPreferences(hideLiveTab = true, showCollectionsHome = false)), switched)
        assertEquals(HomeLayout(order = listOf(b, c, a), hidden = setOf(a, b, c)), HomeLayout.decode(encoded))
        for (secret in listOf("private", "invalid.test", "Private folder", "manifest", "watch", "genres"))
            assertFalse(checkNotNull(encoded).contains(secret))
    }

    @Test fun groupsAreIndependentAndOrdinaryCreationIsUntouched() {
        copy(setOf(ProfileCopyGroup.APPEARANCE))
        assertEquals(draft.copy(accentID = "ocean", oled = true, textScale = 1.2), saved)
        assertNull(encoded)
        copy(setOf(ProfileCopyGroup.LAYOUT))
        assertEquals(draft.copy(discovery = ProfileDiscoveryPreferences(hideLiveTab = true, showCollectionsHome = false)), saved)
        assertNull(encoded)
        copy(setOf(ProfileCopyGroup.VISIBILITY))
        assertEquals(draft, saved)
        assertEquals(HomeLayout(hidden = setOf(a, b, c)), HomeLayout.decode(encoded))
        encoded = null
        copy(setOf(ProfileCopyGroup.ORDER))
        assertEquals(HomeLayout(order = listOf(b, c, a)), HomeLayout.decode(encoded))
        assertThrows(IllegalArgumentException::class.java) { copy(emptySet()) }
    }

    @Test fun protectedOrRetiredSourcesAndDestinationsCannotParticipate() {
        assertNull(capture(main.copy(isKids = true)))
        assertNull(capture(main.copy(pin = "set")))
        assertNull(capture(pending = true))
        assertNull(capture(selected = false))
        assertNull(capture(active = other.id))
        assertNull(capture(destination = other))
        val preview = checkNotNull(capture())
        for (target in listOf(draft.copy(isKids = true), draft.copy(pin = "set"), draft.copy(usesOwnAccount = true), other, main))
            assertThrows(IllegalArgumentException::class.java) { copy(all, preview, target) }
        live = false
        assertNull(capture())
        assertThrows(IllegalStateException::class.java) { copy(all, preview) }
        assertNull(encoded)
        assertNull(saved)
    }

    @Test fun unknownAppearanceValuesAndInvalidRowsAreNeverCarriedIntoNewProfiles() {
        val preview = checkNotNull(capture(main.copy(accentID = "private", textScale = Double.NaN,
            discovery = ProfileDiscoveryPreferences(catalogOrder = listOf("private"), hiddenCatalogs = listOf("private")))))
        assertNull(preview.appearance)
        // The existing native writer stores integer thousandths. Never promise a value it would truncate.
        assertNull(checkNotNull(capture(main.copy(textScale = 1.001))).appearance)
        assertFalse(HomeLayout.rowKey("private") in preview.catalogues.order)
        assertThrows(IllegalArgumentException::class.java) { copy(setOf(ProfileCopyGroup.APPEARANCE), preview) }
        assertNull(saved)
    }

    @Test fun actualHomeLayoutReordersAndHidesMatchingRowsAfterSwitch() {
        val alternate = main.copy(discovery = ProfileDiscoveryPreferences(
            catalogOrder = listOf("b|series|two", "https://invalid.test/private|movie|one"),
            hiddenCatalogs = listOf("c|series|three"),
        ))
        val original = AdmittedPickerRoster(Any(), SessionOwnerSnapshot.Account("fixture", 1),
            listOf(alternate, other), alternate.id, false, true)
        val preview = checkNotNull(ProfilePreferenceCopy.capture(original, alternate, draft, HomeLayout(), adult(original)) { true })
        val layouts = mutableMapOf(HomeLayout.ownerKey("fixture", main.id) to local.encode())
        val key = HomeLayout.ownerKey("fixture", draft.id)
        val roster = mutableListOf(alternate, other)
        preview.create(draft, setOf(ProfileCopyGroup.VISIBILITY, ProfileCopyGroup.ORDER),
            { layouts[key] }, { raw -> if (raw == null) layouts.remove(key) else layouts[key] = raw; true },
            { roster += it; it })
        var owner = com.vortx.android.home.HomeLayoutStore.Owner("fixture", main.id, Any(), Any())
        val store = com.vortx.android.home.HomeLayoutStore({ owner }, layouts::get) { _, _ -> fail() }
        assertEquals(local, store.read(owner))
        val reloaded = checkNotNull(UserProfile.decodeRoster(UserProfile.encodeRoster(roster)))
        owner = owner.copy(profile = reloaded.last().id, access = Any())
        val otherRow = HomeLayout.rowKey("another|series|four")
        assertEquals(listOf(b, a, otherRow),
            store.read(owner).sections(listOf(a, otherRow, c, b)) { it }.flatMap { it.rows })
        assertNull(reloaded.last().discovery)
        owner = owner.copy(profile = main.id, access = Any())
        assertEquals(local, store.read(owner))
    }

    @Test fun unrankedFolderStaysAtItsFirstMemberWhenFlattened() {
        val source = main.copy(discovery = ProfileDiscoveryPreferences(
            catalogOrder = listOf("https://invalid.test/private|movie|one", "b|series|two", "c|series|three"),
        ))
        val roster = AdmittedPickerRoster(Any(), SessionOwnerSnapshot.Account("fixture", 1),
            listOf(source, other), source.id, false, true)
        val base = listOf(a, b, c)
        val grouped = HomeLayout().group(folder, "Folder", listOf(b, c))
        val separated = HomeLayout().group(folder, "Folder", listOf(c, a))
        for (layout in listOf(grouped, grouped.togglePin(c), grouped.togglePin(folder), separated)) {
            val expected = layout.sections(base) { it }.flatMap { it.rows }
            val preview = checkNotNull(ProfilePreferenceCopy.capture(roster, source, draft, layout, adult(roster)) { true })
            encoded = null
            copy(setOf(ProfileCopyGroup.ORDER), preview)
            val destination = HomeLayout.decode(encoded)
            assertEquals(expected, destination.order)
            assertEquals(expected, destination.sections(base) { it }.flatMap { it.rows })
            assertTrue(destination.folders.isEmpty())
        }
    }

    @Test fun preexistingDestinationFailsEvenWithoutACatalogueGroup() {
        encoded = "unrelated"
        assertThrows(IllegalStateException::class.java) { copy(setOf(ProfileCopyGroup.APPEARANCE)) }
        assertNull(saved)
        assertEquals("unrelated", encoded)
    }

    @Test fun rollbackProtectsExistingLayoutAndFailedWritesIncludingCancellation() {
        val preview = checkNotNull(capture())
        encoded = "existing"
        assertThrows(IllegalStateException::class.java) { copy(all, preview) }
        assertEquals("existing", encoded)
        encoded = null
        assertThrows(IllegalStateException::class.java) { copy(all, preview, write = { encoded = it; it == null }) }
        assertNull(encoded)
        assertNull(saved)
        assertThrows(IllegalStateException::class.java) { copy(all, preview, create = { error("write failed") }) }
        assertNull(encoded)
        assertThrows(IllegalStateException::class.java) { copy(all, preview, create = { it.copy(oled = false) }) }
        assertNull(encoded)
        assertThrows(CancellationException::class.java) { copy(all, preview, create = { throw CancellationException() }) }
        assertNull(encoded)
        assertThrows(IllegalStateException::class.java) { copy(all, preview, write = { encoded = it; live = false; true }) }
        assertNull(encoded)
        assertNull(saved)
    }
}
