package com.vortx.android.mediaserver

import java.util.UUID
import kotlinx.coroutines.runBlocking
import okhttp3.Protocol
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class JellyfinDecoderTest {
    private val base = "https://server.invalid/root"
    private val config = MediaServerConfig(MediaServerKind.JELLYFIN, base, "secret", "viewer",
        UUID.randomUUID(), "Server", listOf(base))
    private fun video() = JSONObject().put("Type", "Video").put("Index", 0).put("IsExternal", false)
        .put("Codec", "h264").put("Profile", "High").put("Level", 41.0).put("VideoRange", "SDR")
        .put("VideoRangeType", "SDR").put("BitDepth", 8).put("IsInterlaced", false)
        .put("Width", 1920).put("Height", 1080).put("RealFrameRate", 23.976)
    private fun audio() = JSONObject().put("Type", "Audio").put("Index", 1).put("IsExternal", false)
        .put("Codec", "aac").put("Profile", "LC").put("Channels", 2).put("SampleRate", 48000)
    private fun file(id: String, image: JSONObject = video(), sound: JSONObject = audio()) =
        JSONObject().put("Id", id).put("Name", "AVC AAC").put("Container", "mkv").put("Protocol", "File")
            .put("IsRemote", false).put("RequiresOpening", false).put("SupportsDirectPlay", true)
            .put("Size", 1234567).put("RunTimeTicks", 9000000000L)
            .put("MediaStreams", JSONArray().put(image).put(sound))

    @Test fun perVersionOnlyAfterBothDecoderChecksWithoutChangingOrderingOrTheManualTarget() = runBlocking {
        val a = file("a", video().put("Width", 3840))
        val b = file("b")
        var copies = listOf(a, b)
        val calls = MediaServerHttp.client.newBuilder().dns(object : okhttp3.Dns {
            override fun lookup(hostname: String) = error("No DNS in fixtures")
        }).addInterceptor { chain ->
            val movie = JSONObject().put("Type", "Movie").put("Name", "Film").put("Id", "item")
                .put("ProviderIds", JSONObject().put("Imdb", "tt123")).put("Etag", "version")
                .put("PlayAccess", "Full").put("MediaSources", JSONArray(copies))
            val result = JSONObject().put("Items", JSONArray().put(movie)).toString()
            Response.Builder().request(chain.request()).protocol(Protocol.HTTP_1_1).code(200).message("fixture")
                .body(result.toResponseBody()).build()
        }.build()
        val provider = JellyfinProvider(config, MediaServerHttp(calls)) { it.width <= 1920 }
        repeat(2) {
            val hits = provider.editionsByImdb("tt123", null, null)
            assertEquals(listOf("a", "b"), hits.map { it.editionId })
            val choices = hits.map { MediaServerSelection(config, it, { true }, {}, calls) }
            val rows = choices.map { it.row.copy(nativePlaybackToken = "receipt") }
            assertFalse(rows[0].hasServerDecoders)
            assertTrue(rows[1].hasServerDecoders)
            assertFalse(rows[1].copy(id = rows[0].id).hasServerDecoders)
            assertFalse(choices[1].row.hasServerDecoders)
            assertTrue(choices[1].requiresEditionResume)
            val selected = choices[1].resolve(rows[1]) { true }
            assertEquals(choices[1].editionDigest, (selected.playbackLease as MediaServerPlayback).editionHandle)
            assertThrows(IllegalStateException::class.java) { choices[1].resolve(rows[0]) { true } }
            copies = copies.reversed()
        }
        copies = listOf(b, file("B"))
        assertFalse(provider.editionsByImdb("tt123", null, null).any { it.decoderMatch })
    }

    @Test fun unknownFormatsConflictingInputsAndMultipleAudioTracksNeverAdvertiseSupport() {
        assertNotNull(JellyfinDecoder.input(file("a")))
        for (bad in listOf(file("a", video().put("VideoRange", "HDR")),
            file("a", video().put("BitDepth", 10)), file("a", video().put("Codec", "hevc")),
            file("a", video().put("Level", 40.1)), file("a", video().put("RealFrameRate", JSONObject.NULL)),
            file("a", sound = audio().put("Codec", "truehd")), file("a", sound = audio().put("Channels", 6)),
            file("a", sound = audio().put("Index", 0)), file("a").put("IsRemote", true),
            file("a").put("IsInfiniteStream", true), file("a").put("RequiresClosing", true),
            file("a").put("RequiresOpening", true), file("a").put("SupportsDirectPlay", false),
            file("a").apply { getJSONArray("MediaStreams").put(audio().put("Index", 2)) })) {
            assertNull(JellyfinDecoder.input(bad))
        }
    }
}
