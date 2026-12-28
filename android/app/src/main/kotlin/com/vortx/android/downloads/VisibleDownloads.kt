package com.vortx.android.downloads

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.produceState
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.VortXApplication
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.player.captionFile
import com.vortx.android.player.rememberPlayerAuthority
import com.vortx.android.sources.TrackViewer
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
    // A restarted process has no player grant. Recover the exact adult binding through
    // the same local account read used by the mounted player, never through a saved ID.
    val removed by DownloadStore.removed.collectAsStateWithLifecycle()
    if (rows.any { it.remoteURL == OfflineSource.MARKER } || removed.any { it.row.remoteURL == OfflineSource.MARKER }) {
        val app = context.applicationContext as? VortXApplication
        val adult = TrackViewer.current(app)
        val proof = if (app != null && adult != null) rememberPlayerAuthority(app, adult) else null
        if (proof != null && adult != null) {
            key(proof, adult) {
                val local by produceState<OfflineOwner?>(null) {
                    value = OfflineOwner.capture(captionFile(context), proof, adult.profileId, create = false)
                }
                if (local?.current?.invoke() == false) return null
            }
        }
    }
    val boundary by MediaServerRepository.configurationBoundary.collectAsStateWithLifecycle()
    val viewer = if (roster != null && roster === profiles.pickerRoster.value &&
        boundary == MediaServerRepository.configurationBoundary.value && rows.any(ServerDownloads::scoped))
        ServerDownloads.viewer() else null
    return downloadLibraryRows(rows, access, viewer).takeIf { access?.isCurrent() == true }
}
