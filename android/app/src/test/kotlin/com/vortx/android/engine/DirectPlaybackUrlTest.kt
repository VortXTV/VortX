package com.vortx.android.engine

import com.vortx.android.model.StreamSource
import org.junit.Assert.assertEquals
import org.junit.Test

class DirectPlaybackUrlTest {
    @Test
    fun `direct playback quotes raw path characters without rewriting signed URLs or published labels`() {
        fun listing(url: String): StreamSource {
            val stream = org.json.JSONObject().put("url", url).put("name", "⚡ Original")
            val group = org.json.JSONObject().put("content", org.json.JSONObject().put("type", "Ready")
                .put("content", org.json.JSONArray().put(stream)))
            return EngineState.parseStreamGroupArray(org.json.JSONArray().put(group), null).single().streams.single()
        }
        val base = "https://cdn.example.org/stream/a%20b/"
        val signed = "?expires=4200&signature=a%2fb%2B9+31%3D&name[]=en"
        val valid = base + "%5BTeam%5D%20Example%20-%2002%20(1080p).mkv" + signed
        val raw = base + "[Team] Example - 02 (1080p).mkv" + signed
        val source = listing(raw)
        assertEquals(valid, source.url)
        assertEquals(valid, nativeDirectPlayable(source)?.url)
        assertEquals("⚡ Original", source.title)
        assertEquals(valid, listing(valid).url)
        for (invalid in listOf("https://bad host.invalid/movie.mkv", base + "bad%xx link.mkv",
            base + "bad\nname.mkv", base + "bad name.mkv?broken=one two", "file:///a b/movie.mkv")) {
            assertEquals(invalid, listing(invalid).url)
            assertEquals(null, nativeDirectPlayable(listing(invalid)))
        }
    }

    @Test
    fun `community-js synthetic id resolves through its structured header-gated url`() {
        val source = StreamSource(
            id = "community-js:fixture:0:12345",
            addon = "Fixture",
            title = "1080p",
            url = "https://cdn.example/protected.m3u8",
            requestHeaders = mapOf("Referer" to "https://fixture.example/"),
            externalSubtitles = listOf("https://cdn.example/subtitles.vtt"),
        )

        assertEquals("https://cdn.example/protected.m3u8", source.directPlaybackUrl(source.id))
        assertEquals("https://fixture.example/", source.requestHeaders["Referer"])
        assertEquals(listOf("https://cdn.example/subtitles.vtt"), source.externalSubtitles)
    }

    @Test
    fun `legacy direct id remains the fallback when source url is absent or invalid`() {
        val source = StreamSource(id = "https://cdn.example/legacy.mp4", addon = "Fixture", title = "Legacy", url = "magnet:?xt=urn:btih:bad")

        assertEquals("https://cdn.example/legacy.mp4", source.directPlaybackUrl(source.id))
    }
}
