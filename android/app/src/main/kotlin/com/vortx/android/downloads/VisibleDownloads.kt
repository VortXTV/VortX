package com.vortx.android.downloads

import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.vortx.android.mediaserver.MediaServerRepository
import com.vortx.android.model.DownloadRecord
import com.vortx.android.profile.ProfileStore

/** Device-local add-on downloads keep their original visibility. Server originals belong to one viewer. */
@Composable
internal fun visibleDownloads(): List<DownloadRecord> {
    val rows by DownloadStore.records.collectAsStateWithLifecycle()
    if (rows.none(ServerDownloads::scoped)) return rows
    val roster = ProfileStore.sharedOrNull()?.pickerRoster?.collectAsStateWithLifecycle()?.value
    val boundary by MediaServerRepository.configurationBoundary.collectAsStateWithLifecycle()
    if (roster == null || boundary != MediaServerRepository.configurationBoundary.value)
        return rows.filterNot(ServerDownloads::scoped)
    return ServerDownloads.visibleRows(rows)
}
