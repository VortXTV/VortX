package com.vortx.android.downloads

import com.vortx.android.mediaserver.recordingIndex
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.StreamSource
import com.vortx.android.player.PlaybackStartupEvidence
import com.vortx.android.player.PlayerState
import java.io.IOException
import java.nio.file.Files
import java.util.UUID
import okhttp3.OkHttpClient
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.junit.Assert.*
import org.junit.Test

class OfflineHomeTransferTest {
    private val url = "https://media.invalid/feature.mp4"
    private val file = recordingIndex()
    private val context = PlaybackContext(PlaybackContext.Owner("adult", true), "tt5678910", "tt5678910", "movie",
        null, null, "Movie", null, PlaybackContext.Provenance(null, null, false, null, null), 3L)
    private val source = requireNotNull(OfflineSource.select(
        Playable(url, "Movie", watchPartyVideoId = context.videoId, playbackContext = context, mountIdentity = Any()),
        StreamSource("row", "Fixture", "File", url = url, nativePlaybackToken = "binding"), "adult",
        PlayerState(durationMs = 3_600_000, startupEvidence = PlaybackStartupEvidence.MEDIA3_RENDERED_FIRST_FRAME),
        emptyList()))
    private var requests = 0
    // Application interceptor returns synthetic bytes. No DNS lookup, socket or live service.
    private fun transfer(code: Int = 200) = OfflineTransfer(source, OkHttpClient.Builder().addInterceptor { chain ->
        requests++
        val request = chain.request()
        assertEquals(url, request.url.toString())
        assertNull(request.header("Authorization"))
        assertNull(request.header("Cookie"))
        assertEquals("identity", request.header("Accept-Encoding"))
        Response.Builder().request(request).protocol(Protocol.HTTP_1_1).message("synthetic")
            .code(code).body(file.toResponseBody()).addHeader("Content-Type", "video/mp4")
            .addHeader("Content-Length", file.size.toString()).build()
    }.build())

    @Test fun noTransferUntilExplicitActionAndNoReplayAfterCancelRevocationOrSuccessfulUse() {
        val aborted = transfer()
        assertEquals(0, requests)
        aborted.cancel()
        assertFalse(aborted.receive({ true }) { _, _ -> error("cancelled") })
        assertFalse(transfer().receive({ false }) { _, _ -> error("revoked") })
        assertEquals(0, requests)
        val grant = transfer()
        assertTrue(grant.receive({ true }) { length, stream ->
            length == file.size.toLong() && file.contentEquals(stream.readBytes())
        })
        assertFalse(grant.receive({ true }) { _, _ -> error("replayed") })
        assertEquals(1, requests)
        assertFalse(transfer(302).receive({ true }) { _, _ -> error("redirect") })
        assertEquals(2, requests)
    }

    @Test fun interruptedOrFailedWritesLeaveNoPlayableFileAndNeverReplaceSomeOtherCopy() {
        val folder = Files.createTempDirectory("player-save").toFile()
        val media = folder.resolve(UUID.randomUUID().toString() + ".mp4")
        val staged = folder.resolve(media.name + ".reclaiming")
        val part = folder.resolve(media.name + ".part")
        try {
            var current = true
            var index = false
            fun save(canCommit: Boolean, stop: Boolean = false) = OfflineStaging.write(staged, file.size.toLong(),
                { current }, { send -> source.copy(file.inputStream(), file.size.toLong(), { current }) { data, i, n ->
                    send(data, i, n)
                    if (stop) current = false
                } }) { owns ->
                RecoveryStaging.commit(staged, media, part, file.size.toLong(), owns,
                    writeIndex = { index = canCommit; canCommit }, rollback = { index = false; true })
            }
            assertFalse(save(true, true))
            assertFalse(index || media.exists() || staged.exists())
            current = true
            assertFalse(save(false))
            assertFalse(index || media.exists() || staged.exists())
            assertFalse(OfflineStaging.write(staged, 100, { true }, { throw IOException("no space") }) { error("commit") })
            assertFalse(staged.exists())
            staged.writeBytes(byteArrayOf(42))
            assertFalse(save(true))
            assertArrayEquals(byteArrayOf(42), staged.readBytes())
            assertTrue(staged.delete())
            assertTrue(save(true))
            assertTrue(index)
            assertFalse(staged.exists() || RecoveryStaging.pending(media))
            assertArrayEquals(file, media.readBytes())
        } finally { folder.deleteRecursively() }
    }
}
