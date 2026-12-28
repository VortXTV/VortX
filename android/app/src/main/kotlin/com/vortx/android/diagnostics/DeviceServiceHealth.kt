package com.vortx.android.diagnostics

import android.os.SystemClock
import com.vortx.android.debrid.DebridService
import com.vortx.android.integrations.NativeProviderAccess
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore

/** Observe existing work only. Never load a credential, start a request or retain a profile. */
internal object DeviceServiceHealth {
    val history = ServiceHealthHistory(::viewer, { NativeProviderAccess.revision.value }, SystemClock::elapsedRealtime)

    fun viewer(): HealthViewer? {
        val session = PlaybackOwnerEpoch.capture() ?: return null
        val profiles = ProfileStore.sharedOrNull() ?: return null
        val selection = profiles.preparedPlaybackChanges.value
        val roster = profiles.pickerRoster.value ?: return null
        val profile = profiles.activeProfile.value ?: return null
        if (profile.isKids || profiles.needsPicker || roster.needsSelection || roster.profiles !== profiles.profiles ||
            roster.activeID != profile.id || profiles.activeID != profile.id || profiles.active?.isKids != false ||
            profiles.preparedPlaybackChanges.value !== selection || !session.isActive) return null
        return HealthViewer(session, selection)
    }

    fun debrid(service: DebridService) = when (service) {
        DebridService.REAL_DEBRID -> HealthService.REAL_DEBRID
        DebridService.ALL_DEBRID -> HealthService.ALL_DEBRID
        DebridService.PREMIUMIZE -> HealthService.PREMIUMIZE
        DebridService.TOR_BOX -> HealthService.TOR_BOX
    }.let(history::permit)
}
