package com.vortx.android.ui.screens.profiles

import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.ui.res.stringResource
import com.vortx.android.R
import com.vortx.android.profile.ProfileCopyGroup
import com.vortx.android.profile.ProfilePreferenceCopy
import com.vortx.android.profile.ProfileStore
import com.vortx.android.ui.theme.VortXAccents
import kotlin.math.roundToInt

internal data class ProfileCopyOption(val group: ProfileCopyGroup, val label: String, val detail: String)

internal data class ProfileCopyOptions(
    val message: String, val rows: List<ProfileCopyOption> = emptyList(), val inheritedAccent: String? = null,
)

/** No provider text, folder titles or profile identifiers enter either editor. */
@Composable
internal fun profileCopyOptions(preview: ProfilePreferenceCopy?, restricted: Boolean): ProfileCopyOptions {
    if (restricted) return ProfileCopyOptions(stringResource(R.string.profile_copy_protected))
    if (preview == null) return ProfileCopyOptions(stringResource(R.string.profile_copy_unavailable))
    // A maturity-only change can leave every visible profile field identical.
    ProfileStore.sharedOrNull()?.preparedPlaybackChanges?.collectAsState()?.value
    if (!preview.current()) return ProfileCopyOptions(stringResource(R.string.profile_copy_changed))
    if (preview.available.isEmpty()) return ProfileCopyOptions(stringResource(R.string.profile_copy_empty),
        inheritedAccent = preview.inheritedAccent)
    val rows = mutableListOf<ProfileCopyOption>()
    preview.appearance?.let { look ->
        val accent = if (look.accent == VortXAccents.MATERIAL_YOU_ID) "Material You" else VortXAccents.byId(look.accent).label
        val background = stringResource(if (look.oled) R.string.profile_copy_black else R.string.profile_copy_warm)
        rows += ProfileCopyOption(ProfileCopyGroup.APPEARANCE, stringResource(R.string.profile_copy_appearance),
            stringResource(R.string.profile_copy_look, accent, background, (look.scale * 100).roundToInt()))
    }
    preview.layout?.let { layout ->
        val tabs = listOf(layout.hideLiveTab, layout.hideDiscoverTab, layout.hideSearchTab, layout.hideLibraryTab)
        val collections = listOf(layout.showCollectionsHome, layout.showCollectionsDiscover)
        rows += ProfileCopyOption(ProfileCopyGroup.LAYOUT, stringResource(R.string.profile_copy_layout),
            stringResource(R.string.profile_copy_layout_detail, tabs.count { it != true }, collections.count { it != false }))
    }
    if (ProfileCopyGroup.VISIBILITY in preview.available)
        rows += ProfileCopyOption(ProfileCopyGroup.VISIBILITY, stringResource(R.string.profile_copy_visibility),
            stringResource(R.string.profile_copy_visibility_detail, preview.catalogues.hidden.size))
    if (ProfileCopyGroup.ORDER in preview.available)
        rows += ProfileCopyOption(ProfileCopyGroup.ORDER, stringResource(R.string.profile_copy_order),
            stringResource(R.string.profile_copy_order_detail, preview.catalogues.order.size))
    return ProfileCopyOptions(stringResource(R.string.profile_copy_explain), rows, preview.inheritedAccent)
}
