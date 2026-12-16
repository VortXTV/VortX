package com.vortx.android.downloads

import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.model.StreamSource
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.Assert.*
import org.junit.Test

class DownloadSourceAdmissionTest {
    private val link = "https://cdn.invalid/file.mkv?edition=one"
    private val request = mapOf("X-Fixture" to "first")
    private val row = DownloadRecord(
        name = "Show", contentId = "tt456", videoId = "tt456:0:2", type = "series", season = 0, episode = 2,
        state = DownloadState.PAUSED, bytesDone = 42, localFilename = "file.mkv", remoteURL = link,
        headers = request, representationETag = "\"v1\"",
    )

    // A full queue exercises the real synchronized admission path without opening files or starting workers.
    @Suppress("UNCHECKED_CAST")
    private fun select(previous: DownloadRecord, matches: Boolean = false) {
        val index = DownloadStore::class.java.getDeclaredField("_records").run {
            isAccessible = true
            get(DownloadStore) as MutableStateFlow<List<DownloadRecord>>
        }
        val active = DownloadManager::class.java.getDeclaredField("activeGenerations").run {
            isAccessible = true
            get(DownloadManager) as MutableMap<String, String>
        }
        val order = DownloadManager::class.java.getDeclaredField("_queueOrder").run {
            isAccessible = true
            get(DownloadManager) as MutableStateFlow<List<String>>
        }
        val gate = DownloadStore::class.java.getDeclaredField("hydrationGate").run {
            isAccessible = true
            get(DownloadStore) as OneTimeHydrationGate
        }
        val hydrated = OneTimeHydrationGate::class.java.getDeclaredField("hydrated").apply { isAccessible = true }
        val wasHydrated = hydrated.getBoolean(gate)
        val before = index.value
        val slots = active.toMap()
        val queue = order.value
        try {
            gate.hydrate {}
            repeat(5) { active["held$it"] = "current" }
            index.value = listOf(previous)
            val result = DownloadManager.download(
                StreamSource("row", "Fixture", "File", url = link),
                row.contentId, row.videoId, row.type, row.name, null, row.season, row.episode,
                link, "Fixture", null, requestHeaders = request,
            )
            if (matches) {
                assertEquals(row.id, result.id)
                assertEquals(DownloadState.QUEUED, result.state)
                assertEquals(row.representationETag, result.representationETag)
                assertEquals(42L, result.bytesDone)
            } else {
                assertEquals(DownloadState.FAILED, result.state)
                assertNotNull(result.errorText)
                assertNotEquals(previous.id, result.id)
                assertTrue(result.remoteURL.isEmpty())
                assertNull(result.headers)
                assertSame(previous, index.value.single())
                assertEquals(queue, order.value)
            }
        } finally {
            index.value = before
            hydrated.setBoolean(gate, wasHydrated)
            order.value = queue
            active.clear()
            active.putAll(slots)
        }
    }

    @Test fun exactRequestReusesItsOwnRow() = select(row, matches = true)
    @Test fun changedFile() = select(row.copy(remoteURL = link + "&other"))
    @Test fun changedHeader() = select(row.copy(headers = mapOf("X-Fixture" to "second")))
    @Test fun changedContent() = select(row.copy(contentId = "other"))
    @Test fun changedCoordinates() = select(row.copy(season = 1))
    @Test fun changedOwner() = select(row.copy(debridOwnerIdentity = "other", debridOwnerGeneration = 2))
    @Test fun changedTransport() = select(row.copy(isTorrent = true))
    @Test fun activeDifferentFile() = select(row.copy(remoteURL = link + "&other", state = DownloadState.DOWNLOADING))
    @Test fun completedDifferentFile() = select(row.copy(remoteURL = link + "&other", state = DownloadState.COMPLETED))
}
