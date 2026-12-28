package com.vortx.android.player

import android.content.Context
import android.content.SharedPreferences
import com.vortx.android.VortXApplication
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.player.audio.AudioRouteKind
import com.vortx.android.player.extras.AspectRatioSetting
import com.vortx.android.player.extras.KeepPlayingBackgroundSetting
import com.vortx.android.player.tuning.BufferIntentProfile
import com.vortx.android.profile.ContinueWatchingOwnerGate
import com.vortx.android.profile.ProfileStore
import com.vortx.android.sync.NativeSettingsFence
import com.vortx.android.ui.profilepicker.isPickerRosterCurrent

private val advicePreferences = mapOf(
    AspectRatioSetting.KEY to PlaybackAdjustment.FRAME,
    KeepPlayingBackgroundSetting.KEY to PlaybackAdjustment.BACKGROUND,
    BufferIntentProfile.KEY to PlaybackAdjustment.BUFFER,
    BufferTuningSetting.KEY to PlaybackAdjustment.BUFFER,
    AudioOutputMode.KEY to PlaybackAdjustment.OUTPUT,
)

internal fun observePlaybackAdvice(context: Context) = PlaybackAdviceRetirement(
    context.getSharedPreferences(TrackPreferencesStore.PREFS_FILE, Context.MODE_PRIVATE), captionFile(context), advicePreferences,
)

/** The same viewer key as other local player controls. No guest, Kids or recovery projection. */
internal fun playbackAdviceViewer(context: Context): CaptionViewer? {
    val app = context.applicationContext as? VortXApplication ?: return null
    if (app.playbackAdviceRetirement == null) return null
    val manager = app.syncManager ?: return null
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val roster = profiles.pickerRoster.value ?: return null
    val profile = profiles.active ?: return null
    if (!playbackAdviceAllowed(profile.usesEngineHistory, profile.isKids, manager.pickerFileRecoveryPaused.value) ||
        roster.profiles !== profiles.profiles || roster.activeID != profile.id || !app.isPickerRosterCurrent(manager, roster) ||
        !profiles.isUnrestrictedAdult(roster)) return null
    return CaptionViewer.current(context)?.takeIf {
        it.mount === roster.mount && it.selection === profiles.preparedPlaybackAccess &&
            profiles.pickerRoster.value === roster
    }
}

internal fun forgetPlaybackAdvice(file: SharedPreferences, profile: String, owner: String?) {
    CaptionViewer.key(owner, profile)?.let { PlaybackAdviceFile(file, it).replace(emptyMap()) }
}

/** A newer account value always wins. An explicit local edit retires even an equal override. */
internal fun PlaybackAdjustment.effective(context: Context, original: String): String {
    if (!accepts(original)) return original
    val epoch = PlaybackOwnerEpoch.capture() ?: return original
    val viewer = playbackAdviceViewer(context) ?: return original
    val effective = PlaybackAdviceFile(captionFile(context), viewer.key).effective(this, original,
        tuning = this != PlaybackAdjustment.BUFFER || BufferTuningSetting.isEnabled(context),
        builtIn = MpvEngineFactory.isBundled)
    return if (PlaybackOwnerEpoch.isCurrent(epoch)) effective else original
}

internal fun PlaybackAdjustment.retire(context: Context) {
    val viewer = playbackAdviceViewer(context) ?: return
    PlaybackAdviceFile(captionFile(context), viewer.key).forget(this)
}

internal class PlaybackAdviceSettings(private val app: VortXApplication, private val viewer: CaptionViewer) {
    private val file = PlaybackAdviceFile(captionFile(app), viewer.key)
    private val prefs = app.getSharedPreferences(TrackPreferencesStore.PREFS_FILE, Context.MODE_PRIVATE)
    private val manager = app.syncManager
    private val admit = manager?.captureLocalLibraryMutationAdmission()
    private val epoch = PlaybackOwnerEpoch.capture()
    private var watch: PlaybackAdviceWatch? = null

    fun observe(invalidate: () -> Unit) =
        PlaybackAdviceWatch(prefs, advicePreferences.keys, invalidate).also { watch = it }

    fun current() = watch?.current == true && epoch != null && PlaybackOwnerEpoch.isCurrent(epoch) && manager === app.syncManager &&
        viewer == playbackAdviceViewer(app)

    fun preview(lowRam: Boolean, route: AudioRouteKind?): PlaybackAdvice? {
        if (!current()) return null
        val settings = buildMap {
            put(PlaybackAdjustment.FRAME, prefs.getString(AspectRatioSetting.KEY, null) ?: AspectRatioSetting.ORIGINAL)
            put(PlaybackAdjustment.BACKGROUND, prefs.getBoolean(KeepPlayingBackgroundSetting.KEY, true).toString())
            put(PlaybackAdjustment.BUFFER, prefs.getString(BufferIntentProfile.KEY, null) ?: BufferIntentProfile.DEFAULT.storageValue)
            if (MpvEngineFactory.isBundled) {
                put(PlaybackAdjustment.OUTPUT, prefs.getString(AudioOutputMode.KEY, null) ?: AudioOutputMode.AUTO.storageValue)
            }
        }
        return PlaybackAdvice(this, settings, file.read(), lowRam, BufferTuningSetting.isEnabled(app),
            MpvEngineFactory.isBundled, route == AudioRouteKind.SPEAKER || route == AudioRouteKind.BLUETOOTH)
    }

    fun change(
        lowRam: Boolean, route: AudioRouteKind?, update: (PlaybackAdvice?) -> Map<PlaybackAdjustment, String>?,
    ): Boolean = ContinueWatchingOwnerGate.serialized {
        admit?.invoke {
            NativeSettingsFence.tryFlatSettingsMutation {
                val next = update(preview(lowRam, route)) ?: return@tryFlatSettingsMutation false
                if (!current()) return@tryFlatSettingsMutation false
                file.replace(next)
                true
            } == true
        } == true
    }
}
