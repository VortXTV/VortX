package com.vortx.android.ui.badges

import android.content.Context
import android.content.SharedPreferences
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.VortXApplication
import com.vortx.android.engine.NativeSourceBadges
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import com.vortx.android.profile.AdmittedPickerRoster
import com.vortx.android.profile.LastStreamStore
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.NativeSettingsFence
import com.vortx.android.sync.SessionOwnerSnapshot

internal fun BadgeKeys.read(prefs: SharedPreferences): BadgePreferences {
    val values = prefs.all
    return BadgePreferences.read(values[style], values[seen], values[tints])
}

internal fun BadgeKeys.write(prefs: SharedPreferences, value: BadgePreferences) {
    prefs.edit().putString(style, value.style).putBoolean(seen, value.seen).putString(tints, value.tintJson).apply()
}

internal fun forgetSourceBadges(prefs: SharedPreferences, profile: String, owner: String? = LastStreamStore.confirmedOwner()) {
    val keys = BadgeKeys.forProfile(owner, profile) ?: return
    prefs.edit().remove(keys.style).remove(keys.seen).remove(keys.tints).apply()
}

/** Wait for the profile, its mounted roster and the confirmed account to agree after a switch. */
internal fun badgeProfileId(owner: String?, current: SessionOwnerSnapshot?, roster: AdmittedPickerRoster?,
                            profile: UserProfile?): String? = when (current) {
    is SessionOwnerSnapshot.Account -> profile?.id?.takeIf { id ->
        current.id == owner && roster?.account == current && !roster.needsSelection &&
            id == roster.activeID && profile in roster.profiles
    }
    is SessionOwnerSnapshot.SignedOutLocal -> UserProfile.OWNER_ID.takeIf { owner == "signed-out" }
    else -> null
}

internal class BadgeSession(
    val keys: BadgeKeys?,
    val prefs: BadgePreferences,
    val kids: Boolean,
    val blocked: Boolean,
    val isCurrent: () -> Boolean,
    val update: (BadgePreferences) -> Unit,
) {
    val backupKeys: Set<String> get() = if (blocked) emptySet() else keys?.names.orEmpty()
}

/** Project only an admitted adult. Merely receiving a profile never authors a sync edit. */
internal class BadgeMirror {
    private var owner: SessionOwnerSnapshot.Account? = null
    private val record = MutableStateFlow<NativeBadgeRecord?>(null)
    val active = record.asStateFlow()

    fun projectEdit(file: SharedPreferences, roster: AdmittedPickerRoster, edit: BadgePatch) {
        val keys = BadgeKeys.forProfile(roster.account.id, roster.activeID) ?: return
        val local = keys.read(file)
        val next = edit.appliedTo(local)
        if (local != next) keys.write(file, next)
    }

    fun publish(file: SharedPreferences, roster: AdmittedPickerRoster?, incoming: NativeBadgeRecord?) {
        val current = incoming?.takeIf { entry ->
            roster != null && !roster.needsSelection && roster.activeID == entry.id &&
                roster.profiles.singleOrNull { it.id == entry.id }?.isKids == false
        }
        val prior = record.value?.takeIf { owner == roster?.account && it.id == current?.id }
        if (current != null && prior?.values != current.values) {
            projectEdit(file, checkNotNull(roster), current.values.difference(prior?.values))
        }
        owner = roster?.account
        record.value = current
    }
}

/** Each list observes the three settings once. A late dialog response cannot edit a different profile. */
@Composable
internal fun rememberBadgeSession(): BadgeSession {
    val context = LocalContext.current.applicationContext
    val store = ProfileStore.sharedOrNull()
    val profile = store?.activeProfile?.collectAsStateWithLifecycle()?.value
    val manager = (context as? VortXApplication)?.syncManager
    val current = manager?.sessionOwnerPresentation?.collectAsStateWithLifecycle()?.value
    val roster = store?.pickerRoster?.collectAsStateWithLifecycle()?.value
    val basis = store?.sourceBadges?.collectAsStateWithLifecycle()?.value
    val admission = store?.preparedPlaybackAccess
    val owner = LastStreamStore.confirmedOwner()
    val id = badgeProfileId(owner, current, roster, profile)
    val keys = remember(current, roster?.mount, owner, id) { id?.let { BadgeKeys.forProfile(owner, it) } }
    val file = remember(context) { context.getSharedPreferences(ProfileStore.PREFS_FILE, Context.MODE_PRIVATE) }
    var value by remember(file, keys) { mutableStateOf(keys?.read(file) ?: BadgePreferences()) }
    DisposableEffect(file, keys) {
        val listener = SharedPreferences.OnSharedPreferenceChangeListener { _, changed ->
            if (keys != null && (changed == null || changed == keys.style || changed == keys.seen || changed == keys.tints)) {
                value = keys.read(file)
            }
        }
        file.registerOnSharedPreferenceChangeListener(listener)
        onDispose { file.unregisterOnSharedPreferenceChangeListener(listener) }
    }
    val blocked = keys == null || store?.needsPicker == true
    fun isCurrent() = !blocked && owner == LastStreamStore.confirmedOwner() &&
        manager?.sessionOwnerPresentation?.value == current && store?.pickerRoster?.value === roster &&
        store?.active == profile && store?.needsPicker != true && store?.preparedPlaybackAccess === admission &&
        store?.sourceBadges?.value === basis
    val previous = value
    return BadgeSession(keys, previous, profile?.isKids == true, blocked, ::isCurrent) { next ->
        if (!blocked) NativeSettingsFence.tryFlatSettingsMutation {
            fun live() = isCurrent() && keys.read(file) == previous
            if (live() && previous != next) {
                if (basis != null && roster != null && NativeSourceBadges.enabled) {
                    try {
                        store.saveSourceBadges(roster, basis, BadgePatch.change(previous, next), ::live)
                    } catch (cancelled: java.util.concurrent.CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        return@tryFlatSettingsMutation
                    }
                } else keys.write(file, next)
                value = keys.read(file)
            }
        }
    }
}
