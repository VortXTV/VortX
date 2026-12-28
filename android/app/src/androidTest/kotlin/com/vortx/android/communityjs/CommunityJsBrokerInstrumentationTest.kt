package com.vortx.android.communityjs

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class CommunityJsBrokerInstrumentationTest {
    @Test
    fun commonJsPromiseCompletesInIsolatedBroker() = runBlocking {
        val runtime = CommunityJsRuntime(InstrumentationRegistry.getInstrumentation().targetContext, timeoutMs = 5_000)
        val provider = CommunityJsProviderStore.Provider(
            id = "fixture",
            name = "Fixture",
            supportedTypes = setOf("movie"),
            code = """
                const crypto = require('crypto-js');
                module.exports.getStreams = async (id, type) => {
                  await Promise.resolve();
                  if (crypto.SHA256('abc').toString() !== 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')
                    throw new Error('crypto contract');
                  const parser = require('cheerio');
                  if (parser !== require('cheerio-without-node-native') || parser !== require('react-native-cheerio'))
                    throw new Error('parser aliases');
                  const doc = parser.load('<section><a href="/one">M&aacute;laga</a><a>Other</a></section>');
                  const links = doc('section').find('a');
                  if (links.length !== 2 || links.first().attr('href') !== '/one') throw new Error('selector contract');
                  return [{
                    name: links.first().text(), title: type + '-' + id,
                    url: 'https://93.184.216.34/video.m3u8', quality: '1080p', size: '42',
                    headers: {Referer: 'https://93.184.216.34/'},
                    subtitles: [{url: 'https://93.184.216.34/sub.vtt', language: 'es'}]
                  }];
                };
            """.trimIndent(),
            enabled = true,
        )

        val result = runtime.execute(CommunityJsRuntime.Invocation(provider, "123", "movie", null, null, admitted = { true }))

        assertTrue(result is CommunityJsRuntime.Result.Success)
        val stream = (result as CommunityJsRuntime.Result.Success).streams.single()
        assertEquals("Málaga", stream.name)
        assertEquals("movie-123", stream.title)
        assertEquals("1080p", stream.quality)
        assertEquals("es", stream.subtitles.single().language)
    }

    @Test
    fun onlyBundledModulesResolveAndTheirStateIsPrivateToEachCall() = runBlocking {
        val runtime = CommunityJsRuntime(InstrumentationRegistry.getInstrumentation().targetContext, timeoutMs = 5_000)
        val provider = CommunityJsProviderStore.Provider(
            id = "modules", name = "Modules", supportedTypes = setOf("movie"),
            code = """
                const crypto = require('crypto-js');
                if (crypto !== require('crypto-js') || crypto.seen) throw new Error('module lifetime');
                crypto.seen = true;
                for (const name of ['crypto', 'fs', 'http', '../cheerio', 'cheerio\0bad', 'crypto-js/sha256',
                                    'runtime-preamble', 'https://example.invalid/script.js', ['cheerio']]) {
                  let rejected = false;
                  try { require(name); } catch (_) { rejected = true; }
                  if (!rejected) throw new Error('unknown module allowed');
                }
                module.exports.getStreams = () => [
                  {url: 'https://127.0.0.1/private.mp4'},
                  {url: 'https://93.184.216.34/video.mp4'}
                ];
            """.trimIndent(),
            enabled = true,
        )
        repeat(2) {
            val result = runtime.execute(CommunityJsRuntime.Invocation(provider, "123", "movie", null, null, admitted = { true }))
            assertTrue(result is CommunityJsRuntime.Result.Success)
            assertEquals("https://93.184.216.34/video.mp4", (result as CommunityJsRuntime.Result.Success).streams.single().url)
        }
    }

    @Test
    fun synchronousLoopIsInterrupted() = runBlocking {
        val runtime = CommunityJsRuntime(InstrumentationRegistry.getInstrumentation().targetContext, timeoutMs = 300)
        val provider = CommunityJsProviderStore.Provider(
            id = "loop", name = "Loop", supportedTypes = setOf("movie"),
            code = "module.exports.getStreams = () => { while (true) {} };",
            enabled = true,
        )

        val started = android.os.SystemClock.elapsedRealtime()
        val result = runtime.execute(CommunityJsRuntime.Invocation(provider, "123", "movie", null, null, admitted = { true }))
        val elapsed = android.os.SystemClock.elapsedRealtime() - started

        assertTrue(result is CommunityJsRuntime.Result.Failure)
        assertTrue("interruption should be bounded, was $elapsed ms", elapsed < 5_000)
    }

    @Test
    fun cancellationInterruptsARunningBrokerInvocation() = runBlocking {
        val runtime = CommunityJsRuntime(InstrumentationRegistry.getInstrumentation().targetContext, timeoutMs = 5_000)
        val provider = CommunityJsProviderStore.Provider(
            id = "cancel", name = "Cancel", supportedTypes = setOf("movie"),
            code = "module.exports.getStreams = () => { while (true) {} };",
            enabled = true,
        )
        val invocation = async { runtime.execute(CommunityJsRuntime.Invocation(provider, "123", "movie", null, null, admitted = { true })) }

        delay(100)
        invocation.cancel()
        invocation.join()

        assertTrue(invocation.isCancelled)
    }
}
