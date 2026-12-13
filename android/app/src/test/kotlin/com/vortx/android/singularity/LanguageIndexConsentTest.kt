package com.vortx.android.singularity

import android.content.Context
import android.content.ContextWrapper
import android.content.SharedPreferences
import com.vortx.android.moat.MoatConsent
import com.vortx.android.sync.RevisionContext
import kotlinx.coroutines.test.runTest
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * The community switch through the very calls the detail pages make. With it off, a device neither reads the
 * community's languages for a title nor tells the index which languages it found, so no title id and no language
 * code leaves the device. The switch is read from the real setting ([MoatConsent]) on a stub device, not from a
 * hand-built gate. The transport is a fake; nothing leaves the test.
 */
class LanguageIndexConsentTest {
    private class RecordingHttp : LanguageIndexClient.Http {
        val requests = mutableListOf<LanguageIndexClient.Request>()
        override suspend fun send(request: LanguageIndexClient.Request): LanguageIndexClient.Response {
            requests += request
            return LanguageIndexClient.Response(200, """{"audioLangs":{"en":4},"subLangs":{},"seenCount":4}""")
        }
    }

    private val http = RecordingHttp()
    private lateinit var appTransport: LanguageIndexClient.Http

    @Before fun useFakeTransport() {
        appTransport = LanguageIndexClient.http
        LanguageIndexClient.http = http
    }

    @After fun restoreTransport() {
        LanguageIndexClient.http = appTransport
    }

    /** A device whose settings hold [consent] for the community switch, or nothing at all when null. */
    private fun device(consent: Boolean?): Context {
        val prefs = RevisionContext().getSharedPreferences(SETTINGS, Context.MODE_PRIVATE)
        if (consent != null) prefs.edit().putBoolean(MoatConsent.KEY, consent).commit()
        return object : ContextWrapper(null) {
            override fun getApplicationContext(): Context = this

            override fun getSharedPreferences(name: String, mode: Int): SharedPreferences {
                check(name == SETTINGS) { "the switch lives in $SETTINGS, not $name" }
                return prefs
            }
        }
    }

    @Test fun `with the community switch off a title's languages are never asked for`() = runTest {
        assertNull(LanguageIndexClient.fetch(device(consent = false), "imdb:tt9900001"))
        assertTrue("no request leaves the device", http.requests.isEmpty())
    }

    @Test fun `with the community switch off nothing is told to the index`() = runTest {
        LanguageIndexClient.contribute(
            device(consent = false),
            "imdb:tt9900002",
            audioLangs = listOf("en"),
            subLangs = listOf("fr"),
            provenance = LanguageIndexClient.PROVENANCE_NAME,
        )
        assertTrue("no request leaves the device", http.requests.isEmpty())
    }

    /** The control for the two cases above: the same calls do reach the transport, so they cannot pass by accident. */
    @Test fun `with the switch on, or never touched, the same calls reach the index`() = runTest {
        assertEquals(mapOf("en" to 4), LanguageIndexClient.fetch(device(consent = true), "imdb:tt9900003")?.audioLangs)
        LanguageIndexClient.contribute(
            device(consent = null),
            "imdb:tt9900004",
            audioLangs = listOf("en"),
            subLangs = emptyList(),
            provenance = LanguageIndexClient.PROVENANCE_NAME,
        )
        assertEquals(listOf("GET", "POST"), http.requests.map { it.method })
        assertTrue(requireNotNull(http.requests.last().body).contains("imdb:tt9900004"))
    }

    private companion object {
        const val SETTINGS = "vortx_settings"
    }
}
