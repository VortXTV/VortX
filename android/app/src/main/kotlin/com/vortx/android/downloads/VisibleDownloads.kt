package com.vortx.android.downloads

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.produceState
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.model.DownloadRecord
import com.vortx.android.player.PlaybackOwnerEpoch
import com.vortx.android.profile.ProfileStore

internal const val DOWNLOADS_PROFILE_NOTICE = "Choose an unrestricted adult profile to view downloads on this device."

internal fun downloadLibraryRows(
    rows: List<DownloadRecord>,
    access: DownloadedPolicyWitness?,
    viewer: String?,
): List<DownloadRecord> {
    if (access?.isCurrent() != true) return emptyList()
    return rows.filter { ServerDownloads.visible(it, viewer) }
}

/** A null library is unavailable to this viewer. An empty library still allows queue management. */
@Composable
internal fun visibleDownloads(): List<DownloadRecord>? = currentDownloadRows(allTitles = true)

/** Candidates only. No title row is displayed before downloadedTitleAvailability applies exact metadata policy. */
@Composable
internal fun downloadRowsForTitlePolicy(): List<DownloadRecord> = currentDownloadRows(allTitles = false).orEmpty()

@Composable
private fun currentDownloadRows(allTitles: Boolean): List<DownloadRecord>? {
    val profiles = ProfileStore.sharedOrNull() ?: return null
    val selection by profiles.preparedPlaybackChanges.collectAsStateWithLifecycle()
    val roster by profiles.pickerRoster.collectAsStateWithLifecycle()
    val token = PlaybackOwnerEpoch.capture() ?: return null
    if (selection !== profiles.preparedPlaybackAccess) return null
    val context = LocalContext.current
    val access = if (allTitles) {
        // Restart from no permission on a profile switch, including a picker open/close on the same profile.
        key(selection, token, roster) {
            val witness by produceState<DownloadedPolicyWitness?>(null) { value = readyDownloadsAccess(context) }
            witness
        }
    } else {
        DownloadedPolicyWitness { PlaybackOwnerEpoch.isCurrent(token) && profiles.preparedPlaybackAccess === selection }
    }
    val rows by DownloadStore.records.collectAsStateWithLifecycle()
    val boundary by MediaServerRepository.configurationBoundary.collectAsStateWithLifecycle()
    val viewer = if (roster != null && roster === profiles.pickerRoster.value &&
        boundary == MediaServerRepository.configurationBoundary.value && rows.any(ServerDownloads::scoped))
        ServerDownloads.viewer() else null
    return downloadLibraryRows(rows, access, viewer).takeIf { access?.isCurrent() == true }
}
