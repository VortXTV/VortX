package com.vortx.android.profile

import com.vortx.android.engine.VortxNativeOwner
import com.vortx.android.home.HomeLayout

internal enum class ProfileCopyGroup { APPEARANCE, LAYOUT, VISIBILITY, ORDER }

/** A one-draft preview. Only the presentation fields below may travel to the new viewer. */
internal class ProfilePreferenceCopy private constructor(
    private val destination: String,
    private val sourceOwner: VortxNativeOwner,
    val inheritedAccent: String?,
    val appearance: Appearance?,
    val layout: ProfileDiscoveryPreferences?,
    val catalogues: HomeLayout,
    val current: () -> Boolean,
) {
    data class Appearance(val accent: String, val oled: Boolean, val scale: Double)

    val available = buildSet {
        if (appearance != null) add(ProfileCopyGroup.APPEARANCE)
        if (layout != null) add(ProfileCopyGroup.LAYOUT)
        if (catalogues.hidden.isNotEmpty()) add(ProfileCopyGroup.VISIBILITY)
        if (catalogues.order.isNotEmpty()) add(ProfileCopyGroup.ORDER)
    }

    fun permitsSave(native: NativeProfileGateway.Projection, roster: AdmittedPickerRoster, source: UserProfile) =
        native.adultOwner == sourceOwner && native.permitsAdult(roster, source) && current()

    /** Called inside the existing editor's account, native owner and direct-write admissions. */
    fun create(
        draft: UserProfile, groups: Set<ProfileCopyGroup>,
        readLayout: () -> String?, writeLayout: (String?) -> Boolean, createProfile: (UserProfile) -> UserProfile,
    ) {
        require(draft.id == destination && draft.eligibleDestination() && available.containsAll(groups))
        require(groups.isNotEmpty() || draft.accentID == inheritedAccent)
        check(current())
        val look = appearance.takeIf { ProfileCopyGroup.APPEARANCE in groups }
        val requested = draft.copy(
            accentID = look?.accent ?: draft.accentID, oled = look?.oled ?: draft.oled,
            textScale = look?.scale ?: draft.textScale,
            discovery = layout.takeIf { ProfileCopyGroup.LAYOUT in groups },
        )
        val rows = HomeLayout(
            order = if (ProfileCopyGroup.ORDER in groups) catalogues.order else emptyList(),
            hidden = if (ProfileCopyGroup.VISIBILITY in groups) catalogues.hidden else emptySet(),
        )
        // The fresh ID is still unreachable. Never overwrite an existing layout, even on a failed retry.
        val encoded = rows.takeUnless { it == HomeLayout() }?.encode()
        check(readLayout() == null && (encoded == null || encoded.length <= HomeLayout.MAX_CHARS))
        try {
            if (encoded != null) check(writeLayout(encoded) && readLayout() == encoded)
            check(current())
            val saved = createProfile(requested)
            // Add-on availability is independently projected from this account by the native gateway.
            check(saved.copy(disabledAddons = null) == requested)
        } catch (failure: Throwable) {
            // SharedPreferences may install its in-memory value even when commit() returns false.
            if (encoded != null) try {
                if (readLayout() == encoded) check(writeLayout(null) && readLayout() == null)
            } catch (rollback: Throwable) {
                failure.addSuppressed(rollback)
            }
            throw failure
        }
    }

    companion object {
        private val accents = setOf("vortx", "ember", "ocean", "forest", "royal", "crimson", "gold", "rose", "mono", "material_you")

        // The ordinary accent default is resolved only after the authenticated editor has opened.
        fun newDraft() = UserProfile(name = "", avatar = "🎬")

        private fun UserProfile.eligibleDestination() = !isOwner && !isKids && !hasPin && !familyEdit && !usesOwnAccount &&
            id != UserProfile.OWNER_ID && playback == null && discovery == null && disabledAddons == null && email == null

        fun capture(
            roster: AdmittedPickerRoster, source: UserProfile, draft: UserProfile,
            local: HomeLayout, native: NativeProfileGateway.Projection, current: () -> Boolean,
        ): ProfilePreferenceCopy? {
            if (!native.permitsAdult(roster, source) || !draft.eligibleDestination() ||
                roster.profiles.any { it.id == draft.id } || !current()) return null
            // The existing writer truncates to integer thousandths. Offer only an exact round trip.
            val scale = source.textScale
            val appearance = if (source.accentID in accents && scale in 0.8..1.4 &&
                (scale * 1000).toInt() / 1000.0 == scale) Appearance(source.accentID, source.oled, scale) else null
            val layout = source.discovery?.let {
                ProfileDiscoveryPreferences(
                    tabVisibilityCaptured = it.tabVisibilityCaptured, hideLiveTab = it.hideLiveTab,
                    hideDiscoverTab = it.hideDiscoverTab, hideLibraryTab = it.hideLibraryTab,
                    hideSearchTab = it.hideSearchTab, showCollectionsHome = it.showCollectionsHome,
                    showCollectionsDiscover = it.showCollectionsDiscover,
                )
            }?.takeUnless { it == ProfileDiscoveryPreferences() }
            return ProfilePreferenceCopy(draft.id, checkNotNull(native.adultOwner), source.accentID.takeIf(accents::contains),
                appearance, layout, catalogueRows(source.discovery, local), current)
        }

        /** Synced keys contain transport URLs. Only matching local row digests can be carried over.
         * Flatten folders and pin order, leaving labels, folder IDs, genres and watch options behind. */
        private fun catalogueRows(discovery: ProfileDiscoveryPreferences?, local: HomeLayout): HomeLayout {
            fun rows(keys: List<String>?): List<String> = keys.orEmpty().asSequence().filter {
                val last = it.lastIndexOf('|')
                last > 0 && last < it.lastIndex && it.lastIndexOf('|', last - 1) in 1 until last - 1
            }.map(HomeLayout::rowKey).distinct().take(HomeLayout.MAX_ROWS).toList()
            val folders = local.folders.associateBy { it.id }
            val hidden = (local.hidden.flatMap { folders[it]?.members ?: listOf(it) } + rows(discovery?.hiddenCatalogs)).toSet()
            // Use Home's own ranking so an unmoved folder occupies its first member's slot.
            // Editor mode keeps visibility independent of order when only one group is requested.
            val base = rows(discovery?.catalogOrder)
            val known = (base + local.order + local.pinned).toSet()
            val members = local.folders.filter { it.id in known || it.members.any(known::contains) }.flatMap { it.members }
            val candidates = known.filterNot(folders::containsKey) + members
            val order = local.sections(candidates, editor = true) { it }.flatMap { it.rows }
            return HomeLayout(order = order.take(HomeLayout.MAX_ROWS), hidden = hidden.take(HomeLayout.MAX_ROWS).toSet())
        }
    }
}
