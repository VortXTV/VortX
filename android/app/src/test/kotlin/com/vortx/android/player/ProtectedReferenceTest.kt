package com.vortx.android.player

import java.io.File
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class ProtectedReferenceTest {
    private var age = 0L
    private var current = true
    private var requests = 0
    private val capable = ReferenceDevice(true, true, true)

    private fun trial(id: Long = 1, retained: () -> Boolean = { true }) =
        ReferenceTrial(id, { age }, { current }, retained)

    private fun approval(request: JSONObject): JSONObject {
        requests++
        assertEquals("axinom_v7_singlekey_1080p", request.getString("asset"))
        assertEquals("viewer", request.getString("profileId"))
        assertEquals("protected_reference_v1", request.getString("kind"))
        assertEquals(10, request.length())
        for (field in listOf("supported", "decoderAllowed", "outputAllowed", "localSecureDisplay")) {
            assertEquals(true, request.opt(field))
        }
        assertTrue(request.getBoolean("explicitPlay"))
        assertEquals(age, request.getLong("ageMs"))
        return JSONObject().put("version", 1).put("generation", request.getLong("generation"))
            .put("kind", "protected_reference_v1").put("remainingMs", 30_000L - age)
            .put("attemptOnly", true).put("backend", "media3")
    }

    @Test fun noDeviceOrNoOwnerCannotStartWork() {
        for (device in listOf(capable.copy(localSecureDisplay = false), capable.copy(decoder = false), capable.copy(supported = false))) {
            val attempt = trial()
            assertFalse(attempt.authorise("viewer", device, ::approval))
            assertFalse(attempt.live())
        }
        current = false
        assertFalse(trial().authorise("viewer", capable, ::approval))
        current = true
        for (late in listOf(-1L, 30_000L, Long.MAX_VALUE)) {
            age = late
            assertFalse(trial().authorise("viewer", capable, ::approval))
        }
        assertEquals(0, requests)
    }

    @Test fun expiryCancellationAndReplacementAreFinal() {
        for (i in 1L..100L) {
            age = 1
            val attempt = trial(i)
            assertFalse(attempt.live())
            assertTrue(attempt.authorise("viewer", capable, ::approval))
            assertFalse(attempt.authorise("viewer", capable, ::approval))
            assertFalse(attempt.presentable())
            assertTrue(attempt.beginLicence())
            assertFalse(attempt.beginLicence())
            assertFalse(attempt.presentable())
            assertTrue(attempt.keysLoaded())
            age = 119_999
            assertTrue(attempt.presentable())
            when (i % 3) {
                0L -> attempt.close()
                1L -> age = 120_000
                else -> current = false
            }
            assertFalse(attempt.live())
            current = true
            age = 1
            assertFalse(attempt.live())
        }
        assertEquals(100, requests)
    }

    @Test fun noRebindingAnOldOrMalformedGrant() {
        val invalid = listOf<(JSONObject) -> JSONObject>(
            { JSONObject() }, { approval(it).put("kind", "different") }, { approval(it).put("version", 2) },
            { approval(it).put("generation", "1") }, { approval(it).put("generation", 2) },
            { approval(it).put("remainingMs", 30001) }, { approval(it).put("unexpected", true) },
            { approval(it).put("attemptOnly", "true") }, { approval(it).put("attemptOnly", false) },
            { approval(it).put("backend", "mpv") }, { approval(it).put("validForMs", 120000) },
            { error("Old bridge") }, { approval(it).also { current = false } }, { approval(it).also { age = 30000 } },
        )
        for (resolve in invalid) {
            age = 0
            current = true
            val attempt = trial()
            assertFalse(attempt.authorise("viewer", capable, resolve))
            assertFalse(attempt.live())
        }
        val cancelled = trial()
        age = 0
        assertFalse(cancelled.authorise("viewer", capable) { cancelled.close(); approval(it) })
        assertFalse(cancelled.live())
    }

    @Test fun aTimedOutAttemptOrAStalePlatformCallbackNeverPresents() {
        val attempt = trial()
        age = 29_999
        assertTrue(attempt.authorise("viewer", capable, ::approval))
        assertFalse(attempt.keysLoaded())
        age++
        assertFalse(attempt.beginLicence())
        assertFalse(attempt.live())
        age = 0
        val next = trial(2)
        assertTrue(next.authorise("viewer", capable, ::approval))
        assertTrue(next.beginLicence())
        current = false
        assertFalse(next.keysLoaded())
        assertFalse(next.presentable())
    }

    @Test fun aLostDisplayOrOwnerRetiresRepliesKeysAndPresentationEvenIfItReturns() {
        for (change in listOf("display", "owner", "error", "expired", "viewer")) {
            for (stage in listOf("request", "reply", "keys", "presentation")) {
                current = true
                age = 1
                var valid = true
                val attempt = trial {
                    if (!valid) when (change) {
                        "error" -> error("Output no longer available")
                        "expired" -> age = 120_000
                        "viewer" -> current = false
                    }
                    valid || (change != "display" && change != "owner")
                }
                assertTrue(attempt.authorise("viewer", capable, ::approval))
                if (stage != "request") assertTrue(attempt.beginLicence())
                if (stage == "presentation") assertTrue(attempt.keysLoaded())
                valid = false
                val accepted = when (stage) {
                    "request" -> attempt.beginLicence()
                    "reply" -> attempt.live()
                    "keys" -> attempt.keysLoaded()
                    else -> attempt.presentable()
                }
                assertFalse("$change allowed $stage", accepted)
                valid = true
                current = true
                age = 1
                assertFalse(attempt.live())
                assertFalse(attempt.presentable())
            }
        }
    }

    @Test fun mediaCannotChooseAnotherAssetOrALicenceService() {
        val base = REFERENCE_MPD.substringBeforeLast('/') + "/"
        assertTrue(referenceMedia(REFERENCE_MPD))
        assertTrue(referenceMedia(base + "video/part-2.m4s"))
        for (suffix in listOf("../movie.m4s", "a/../private", "%2e%2e/a", "a//b", "alt.mpd",
            "video.m4s?x=1", "video.m4s#fragment", "video\\other.m4s", "video.m4s/")) {
            assertFalse(referenceMedia(base + suffix))
        }
        assertFalse(referenceMedia(REFERENCE_LICENCE))
        assertFalse(referenceMedia(REFERENCE_MPD.replace("https://", "http://")))
        assertFalse(referenceMedia(REFERENCE_MPD.replace("https://", "https://other.invalid/")))
        assertFalse(referenceMedia(REFERENCE_MPD.replace("https://", "https://viewer@")))
    }

    @Test fun bothSettingsHostsKeepTheTrialOutOfOrdinaryPlayback() {
        fun source(path: String) = File("src/main/kotlin/com/vortx/android/" + path + ".kt").readText()
        val host = source("player/ProtectedReferenceControl")
        val http = source("player/ReferenceMedia3")
        val ordinary = source("player/ExoPlayerEngine")
        val ambient = source("ui/tv/TvHeroAmbientTrailer")
        assertTrue(source("ui/screens/PlaybackSettingsScreen").contains("ProtectedReferenceControl()"))
        assertTrue(source("ui/tv/TvSettingsScreen").contains("PlaybackSettingsScreen(onBack"))
        assertTrue(host.contains("""isFeatureOn("protectedDashReference", false)"""))
        assertTrue(host.contains("Build.VERSION.SDK_INT < 27"))
        assertTrue(host.contains("store.preparedPlaybackAccess === access"))
        assertTrue(host.contains("session.playlistUpdates.value == availability"))
        assertTrue(host.contains("SecureFlagPolicy.SecureOn") && host.contains("setSecure(true)"))
        assertTrue(host.contains("session.resolve(it, owner)"))
        val retained = host.substringAfter("private val trial = ReferenceTrial(").substringBefore("fun live()")
        assertTrue(retained.contains("secureDisplay(displays, display)"))
        assertTrue(retained.contains("admittedOwner?.let(session::retainsPlaybackOwner) == true"))
        assertTrue(host.contains("trial.keysLoaded()") && host.contains("onDrmKeysLoaded("))
        for (action in listOf("local.play()", "local.setVideoSurfaceView(surface)")) {
            assertTrue(host.indexOf(action) > host.indexOf("trial.keysLoaded()"))
        }
        assertTrue(http.contains("FrameworkMediaDrm.DEFAULT_PROVIDER"))
        assertTrue(http.contains("setPlayClearSamplesWithoutKeys(false)"))
        assertTrue(http.contains("!run.beginLicence()"))
        assertTrue(http.contains("!referenceMedia(url)"))
        assertTrue(http.contains("mpd.periodCount == 1"))
        for (forbidden in listOf("MpvEngineFactory", "PlayerEngineRouter", "DiagnosticsLog.", "getSharedPreferences",
            "LocalMediaDrmCallback", "setKeySetId", "CastContext", "MediaSession.Builder")) {
            assertFalse(host.contains(forbidden) || http.contains(forbidden))
        }
        assertTrue(ordinary.contains("isOrdinaryDash(playable.url)") && ordinary.contains("transport?.let(::isOrdinaryDash)"))
        assertTrue(ambient.contains("if (isOrdinaryDash(playable.url)) return"))
    }
}
