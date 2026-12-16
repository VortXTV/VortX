package com.vortx.android.home

import android.content.Context
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.PlaybackOwnerToken
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.security.MessageDigest

/** Local, opt-in permission. The shared Home layout never grants access to viewing history. */
internal class HomeTaste(
    private val current: () -> Viewer?,
    private val read: (String) -> Boolean,
    private val write: (String, Boolean) -> Unit,
    private val profileAccess: () -> Any?,
) {
    data class Viewer(val account: String, val profile: String, val epoch: PlaybackOwnerToken, val access: Any) {
        val key = MessageDigest.getInstance("SHA-256")
            .digest("home:${account.length}:$account:$profile".toByteArray()).toHexString()
    }
    data class Choice(val viewer: Viewer, val enabled: Boolean, val revision: Long)
    data class Permit(val choice: Choice, val owner: ContinueWatchingOwner, val top: Boolean, val watched: Boolean)

    private val changes = MutableStateFlow(0L)
    val revision = changes.asStateFlow()

    fun choice(version: Long = changes.value): Choice? {
        val viewer = current() ?: return null
        val enabled = read(viewer.key)
        if (version != changes.value || !viewer.epoch.isActive || viewer.access !== profileAccess()) return null
        return Choice(viewer, enabled, version)
    }

    // The profile access stamp also rotates on picker and kids transitions that keep the same ID.
    fun isLive(permit: Permit): Boolean = permit.choice.let {
        it.revision == changes.value && it.viewer.epoch.isActive && it.viewer.access === profileAccess()
    }

    fun set(choice: Choice, enabled: Boolean) {
        if (choice != choice() || choice.enabled == enabled) return
        write(choice.viewer.key, enabled)
        changes.value++
    }

    fun visibilityChanged() { changes.value++ }

    fun permit(owner: ContinueWatchingOwner, hidden: Set<HomeRail>): Permit? {
        val choice = choice() ?: return null
        if (!choice.enabled || !owner.usesEngineHistory || owner.principal != choice.viewer.account ||
            !continueWatchingOwnerIsKnown(owner, choice.viewer.profile)) return null
        val top = HomeRail.TOP_PICKS !in hidden
        val watched = HomeRail.BECAUSE_YOU_WATCHED !in hidden
        return if (top || watched) Permit(choice, owner, top, watched) else null
    }

    companion object {
        fun local(context: Context): HomeTaste {
            val app = context.applicationContext
            val prefs = app.getSharedPreferences("vortx.local.homeTaste.v1", Context.MODE_PRIVATE)
            val profiles = app.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE)
            return HomeTaste(
                current = viewer@{
                    val token = PlaybackOwnerEpoch.capture() ?: return@viewer null
                    val account = LastStreamStore.confirmedOwner()?.takeIf { it.isNotBlank() } ?: return@viewer null
                    val store = ProfileStore.sharedOrNull() ?: return@viewer null
                    val access = store.preparedPlaybackAccess ?: return@viewer null
                    val profile = store.active ?: return@viewer null
                    val roster = store.pickerRoster.value ?: return@viewer null
                    if (store.needsPicker || profile.isKids || profiles.getBoolean(ProfileStore.ACTIVE_KIDS_KEY, false) ||
                        roster.account.id != account || roster.activeID != profile.id || roster.needsSelection ||
                        roster.profiles !== store.profiles || !PlaybackOwnerEpoch.isCurrent(token)) return@viewer null
                    Viewer(account, profile.id, token, access)
                },
                profileAccess = { ProfileStore.sharedOrNull()?.preparedPlaybackAccess },
                read = { key -> runCatching { prefs.getBoolean(key, false) }.getOrDefault(false) },
                write = { key, enabled -> prefs.edit().putBoolean(key, enabled).apply() },
            )
        }
    }
}
