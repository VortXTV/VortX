package com.vortx.android.advisories

import android.content.Context
import android.content.SharedPreferences
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.remember
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.VortXApplication
import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.engine.VortxNativeSession
import com.vortx.android.home.RecommendationOwner
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.player.captionFile
import com.vortx.android.preshow.PreshowSettings
import com.vortx.android.profile.ContinueWatchingOwnerGate
import com.vortx.android.profile.ProfileStore
import com.vortx.android.profile.UserProfile
import com.vortx.android.ui.details.DetailPreferences
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent
import com.vortx.android.ui.profilepicker.rememberAdmittedPickerRoster
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

internal fun retiredAdvisoryProfiles(before: List<UserProfile>, after: List<UserProfile>): Set<String> =
    before.mapNotNullTo(mutableSetOf()) { previous ->
        previous.id.takeUnless { id ->
            after.singleOrNull { it.id == id }?.let { next ->
                previous.isOwner == next.isOwner && previous.usesOwnAccount == next.usesOwnAccount
            } == true
        }
    }

/** This local player file is excluded from both Android backups and device transfer. */
internal fun forgetAdvisories(context: Context, account: String, profile: String) {
    val file = captionFile(context)
    val prefix = advisoryPrefix(account, profile)
    val removal = file.edit()
    file.all.keys.filter { it.startsWith(prefix) }.forEach { removal.remove(it) }
    removal.apply()
}

internal class AdvisoryViewer(
    val profile: String,
    private val slot: String,
    private val file: SharedPreferences,
    private val admit: ((() -> Boolean) -> Boolean)?,
    val current: () -> Boolean,
) {
    // Opaque account epoch and profile/parent binding for separate device-only preferences.
    internal val localScope: String get() = slot

    // The same local viewer binding, backup exclusion and profile retirement cover these switches.
    fun detailOptions(tv: Boolean = false): DetailPreferences? {
        if (!current()) return null
        return try {
            DetailPreferences.read(file.getString("$slot.detail", null), tv).takeIf { current() }
        } catch (_: ClassCastException) { null }
    }

    fun saveDetailOptions(
        original: DetailPreferences, next: DetailPreferences, tv: Boolean = false, detailCurrent: () -> Boolean,
    ): Boolean =
        ContinueWatchingOwnerGate.serialized {
            admit?.invoke {
                if (detailOptions(tv) != original || !detailCurrent() || !current()) return@invoke false
                file.edit().putString("$slot.detail", next.encode()).apply()
                true
            } == true
        }

    fun preshow(): PreshowSettings? {
        if (!current()) return null
        return try {
            PreshowSettings.read(file.getString("$slot.preshow", null)).takeIf { current() }
        } catch (_: ClassCastException) { null }
    }

    fun preshowCurrent(settings: PreshowSettings, guide: AdvisorySnapshot?): Boolean =
        preshow() == settings && (guide == null || read(guide.guides.keys, playing = true) == guide)

    fun savePreshow(original: PreshowSettings, next: PreshowSettings): Boolean =
        ContinueWatchingOwnerGate.serialized {
            admit?.invoke {
                if (preshow() != original || !current()) return@invoke false
                file.edit().putString("$slot.preshow", next.encode()).apply()
                true
            } == true
        }

    fun read(subjects: Set<AdvisorySubject>, playing: Boolean = false): AdvisorySnapshot? {
        if (!current()) return null
        return try {
            val settings = AdvisorySettings.read(file.getString(slot, null))
            if (playing && !settings.atStart) return null
            val guides = subjects.associateWith { it.decode(file.getString("$slot.${it.key}", null)) }
            AdvisorySnapshot(settings, guides).takeIf { current() }
        } catch (_: ClassCastException) { null }
    }

    fun save(original: AdvisorySnapshot, next: AdvisorySnapshot, detailCurrent: () -> Boolean): Boolean =
        ContinueWatchingOwnerGate.serialized {
            admit?.invoke {
                if (!original.permits(read(original.guides.keys), next, current() && detailCurrent())) return@invoke false
                val edit = file.edit().putString(slot, next.settings.encode())
                next.guides.forEach { (subject, guide) ->
                    val key = "$slot.${subject.key}"
                    if (guide.isEmpty()) edit.remove(key) else edit.putString(key, subject.encode(guide))
                }
                if (!current()) return@invoke false
                edit.apply()
                true
            } == true
        }
}

@Composable
internal fun rememberAdvisoryViewer(): AdvisoryViewer? {
    val app = LocalContext.current.applicationContext as? VortXApplication ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val manager = app.syncManager ?: return null
    val ui by manager.sessionUiState.collectAsStateWithLifecycle()
    manager.pickerAccountRevision.collectAsStateWithLifecycle().value
    val paused by manager.pickerFileRecoveryPaused.collectAsStateWithLifecycle()
    val roster = rememberAdmittedPickerRoster(app, profiles, manager, ui) ?: return null
    val native = roster.mount as? VortxNativeSession ?: return null
    val access = profiles.preparedPlaybackChanges.collectAsStateWithLifecycle().value
    val receipt = native.addonViewer.collectAsStateWithLifecycle().value
    if (paused || !profiles.isUnrestrictedAdult(roster)) return null
    var viewer by remember(roster, access, receipt, manager) { mutableStateOf<AdvisoryViewer?>(null) }
    LaunchedEffect(roster, access, receipt, manager) {
        val epoch = PlaybackOwnerEpoch.capture() ?: return@LaunchedEffect
        fun current() = PlaybackOwnerEpoch.isCurrent(epoch) && !manager.pickerFileRecoveryPaused.value &&
            profiles.preparedPlaybackAccess === access && native.addonViewer.value === receipt &&
            profiles.isUnrestrictedAdult(roster) && app.isPickerRosterCurrent(manager, roster)
        if (!current()) return@LaunchedEffect
        // Reuse the existing authenticated account and parent-link fingerprint. No recommendation
        // values are read. A profile may be relinked without changing its ID or public profile fields.
        val binding = try {
            withContext(Dispatchers.IO) {
                native.withCurrentRead { read ->
                    val original = read.owner
                    val owner = ContinueWatchingOwner(original.profileID, original.scope.digest, original.scope.accountID,
                        usesEngineHistory = true, revision = original.revision)
                    RecommendationOwner.capture(roster.account.id, roster.account.generation, roster.activeID,
                        owner, read.state, ::current)?.binding
                }
            }
        } catch (cancelled: CancellationException) { throw cancelled }
        catch (_: Exception) { null } ?: return@LaunchedEffect
        val slot = advisorySlot(roster.account.id, roster.account.generation, roster.activeID, binding)
            ?: return@LaunchedEffect
        if (current()) viewer = AdvisoryViewer(roster.activeID, slot, captionFile(app),
            manager.captureLocalLibraryMutationAdmission(), ::current)
    }
    return viewer?.takeIf { it.current() }
}
