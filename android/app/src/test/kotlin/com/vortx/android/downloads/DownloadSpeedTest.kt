package com.vortx.android.downloads

import com.vortx.android.MeasuredByteRate
import com.vortx.android.model.DownloadRecord
import com.vortx.android.model.DownloadState
import com.vortx.android.player.PlaybackOwnerToken
import org.junit.Assert.*
import org.junit.Test

class DownloadSpeedTest {
    @Test fun resumedBytesNeverCountAndStaleRatesExpireDuringLongPauses() {
        val rate = MeasuredByteRate()
        assertNull(rate.sample(0, 83_000_000))
        assertEquals(1_000_000.0, rate.sample(750, 83_750_000))
        assertEquals(1_000_000.0, rate.sample(2000, 85_000_000))
        assertEquals(0.0, rate.sample(5000, 85_000_000))
        assertNull(rate.sample(8500, 86_000_000))
        assertNull(rate.sample(9000, 12))
        assertNull(rate.sample(8000, 13))
        assertNull(rate.sample(-1, 13))
        assertNull(rate.sample(9500, -1))
        assertNull(rate.sample(9900, 500))
    }

    @Test fun onlyTheOriginalActiveAttemptCanReportWrittenBytes() {
        val row = DownloadRecord(id = "flow", contentId = "id", videoId = "id", type = "movie", name = "item",
            remoteURL = "synthetic", localFilename = "file", state = DownloadState.DOWNLOADING,
            transferGeneration = "one", bytesDone = 4_000_000)
        val owner = PlaybackOwnerToken()
        val first = checkNotNull(DownloadActivity.begin(row.id, "one", owner))
        val later: DownloadActivity
        try {
            assertNull(first.writtenBytes(row))
            first.received(200, 500)
            first.received(210, 0)
            first.received(230, 100)
            assertEquals(600L, first.writtenBytes(row))
            assertNull(first.writtenBytes(row.copy(state = DownloadState.PAUSED)))
            assertNull(first.writtenBytes(row.copy(transferGeneration = "next")))
            later = checkNotNull(DownloadActivity.begin(row.id, "one", owner))
            assertNull(first.writtenBytes(row))
        } finally {
            first.retire()
        }
        try {
            assertNull(later.writtenBytes(row))
            later.received(800, 8)
            assertEquals(8L, later.writtenBytes(row))
            owner.retire()
            assertNull(later.writtenBytes(row))
        } finally {
            later.retire()
        }
    }
}
