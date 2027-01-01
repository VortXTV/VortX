package com.vortx.android.backup

import com.vortx.android.profile.UserProfile
import com.vortx.android.sync.VortXSyncDoc
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.math.BigInteger
import java.util.Base64
import java.util.Date

class SettingsBackupInteropTest {

    @Test
    fun appleSpeakerDelaysNeverMoveWithTheAccountOrAFile() {
        val values = mapOf("vortx.outputDelay.v1.speaker" to 2,
            "vortx.audio.savedPreset.viewer.sound.v1.vortx.outputDelay.v1.speaker" to -1)
        values.keys.forEach { assertFalse(SettingsBackup.isSyncable(it)) }
        assertTrue(SettingsBackup.plistSettingsFrom(values).isEmpty())
        val received = SettingsBackup.settingsFromBlob(blobFromDomain(values + ("vortx.mergeHomeDiscover" to true)))!!
        assertEquals(setOf("vortx.mergeHomeDiscover"), received.keys)
    }

    @Test
    fun preparedEpisodePicksStayOnThisDeviceLikeApple() {
        // Apple keeps the same per-profile key out of every backup and sync (deviceLocalKeyPrefixes).
        assertFalse(SettingsBackup.isSyncable("stremiox.preparedEpisodePick.profile-one"))
        assertFalse(SettingsBackup.isSyncable("stremiox.preparedEpisodePick.00000000-0000-0000-0000-000000000000"))
        val restored = SettingsBackup.settingsFromBlob(blobFromDomain(mapOf<String, Any>(
            "stremiox.preparedEpisodePick.profile-one" to "{}", "vortx.mergeHomeDiscover" to false)))
        assertFalse(restored.orEmpty().containsKey("stremiox.preparedEpisodePick.profile-one"))
    }

    @Test
    fun cinemaNavigationChoicesRoundTripWithoutChangingAbsentDefaults() {
        val choices = mapOf<String, Any>("vortx.mergeHomeDiscover" to false, "vortx.cinema.quickView" to true)
        assertEquals(choices, SettingsBackup.plistSettingsFrom(choices))
        val backup = SettingsBackup.makeBackup(choices, "com.vortx.android", now = Date(0))!!
        val restored = SettingsBackup.restoreValues(backup)!!
        assertEquals(SettingsBackup.BackupValue.Bool(false), restored["vortx.mergeHomeDiscover"])
        assertEquals(SettingsBackup.BackupValue.Bool(true), restored["vortx.cinema.quickView"])
        assertEquals(restored, SettingsBackup.settingsFromBlob(blobFromDomain(choices)))
        assertTrue(SettingsBackup.plistSettingsFrom(mapOf("vortx.mergeHomeDiscover" to "false", "vortx.cinema.quickView" to 1)).isEmpty())
        assertFalse(SettingsBackup.plistSettingsFrom(emptyMap<String, Any>()).containsKey("vortx.mergeHomeDiscover"))
    }

    @Test
    fun homeRailsPreserveOrderedAppleArraysThroughAccountAndFileBackup() {
        val order = listOf("addon:second", "continue", "future:unknown", "addon:first")
        val values = mapOf<String, Any>(
            "vortx.home.railOrder" to JSONArray(order).toString(),
            "vortx.home.railHidden" to setOf("addon:hidden", "future:hidden"),
            "vortx.home.layout" to "wall",
        )
        val native = SettingsBackup.plistSettingsFrom(values)
        assertEquals(order, native["vortx.home.railOrder"])
        assertEquals(listOf("addon:hidden", "future:hidden"), native["vortx.home.railHidden"])
        val apple = SettingsBackup.settingsFromBlob(blobFromDomain(native))!!
        assertEquals(SettingsBackup.BackupValue.Str(JSONArray(order).toString()), apple["vortx.home.railOrder"])
        assertEquals(SettingsBackup.BackupValue.StrSet(setOf("addon:hidden", "future:hidden")), apple["vortx.home.railHidden"])
        assertEquals(SettingsBackup.BackupValue.Str("wall"), apple["vortx.home.layout"])
        val backup = SettingsBackup.makeBackup(values, "com.vortx.android", now = Date(0))!!
        assertEquals(order, SettingsBackup.decodeDomain(backup)!!["vortx.home.railOrder"])
        assertEquals(apple, SettingsBackup.restoreValues(backup))
        val appleBackup = SettingsBackup.encode(native, "com.vortx.apple", "VortX", now = Date(0))!!
        assertEquals(apple, SettingsBackup.restoreValues(appleBackup))
        val legacy = SettingsBackup.encode(mapOf("vortx.home.railOrder" to JSONArray(order).toString()), "com.vortx.android", "VortX")!!
        assertEquals(apple["vortx.home.railOrder"], SettingsBackup.restoreValues(legacy)!!["vortx.home.railOrder"])
    }

    @Test
    fun malformedRailArraysNeverOverwriteLocalLayoutAndCatalogOrderRemainsProfileScoped() {
        assertFalse(SettingsBackup.plistSettingsFrom(mapOf("vortx.home.railOrder" to "[\"continue\",7]"))
            .containsKey("vortx.home.railOrder"))
        val invalid = mapOf<String, Any>("vortx.home.railOrder" to listOf("continue", 7L),
            "vortx.home.railHidden" to listOf("continue", false))
        assertTrue(SettingsBackup.settingsFromBlob(blobFromDomain(invalid))!!.isEmpty())
        val backup = SettingsBackup.encode(invalid, "com.vortx.apple", "VortX")!!
        assertFalse(SettingsBackup.restoreValues(backup)!!.containsKey("vortx.home.railOrder"))
        assertFalse(SettingsBackup.restoreValues(backup)!!.containsKey("vortx.home.railHidden"))
        assertFalse(SettingsBackup.SYNCABLE_SETTING_TYPES.containsKey("stremiox.catalog.order"))
    }

    @Test
    fun autoSkipDelayAndLegacyFlagRoundTripWithTheirExactTypes() {
        val values = mapOf<String, Any>(
            "stremiox.autoSkipDelaySeconds" to 15,
            "stremiox.autoSkip" to false,
        )
        assertEquals(values.mapValues { (_, value) -> if (value is Int) value.toLong() else value },
            SettingsBackup.plistSettingsFrom(values))
        val restored = SettingsBackup.settingsFromBlob(blobFromDomain(values))
        assertEquals(SettingsBackup.BackupValue.IntValue(15), restored?.get("stremiox.autoSkipDelaySeconds"))
        assertEquals(SettingsBackup.BackupValue.Bool(false), restored?.get("stremiox.autoSkip"))
        assertTrue(SettingsBackup.plistSettingsFrom(mapOf("stremiox.autoSkipDelaySeconds" to "15")).isEmpty())
    }

    @Test
    fun subtitleAddOnPreferencesRoundTripThroughAccountSettings() {
        val values = mapOf<String, Any>("stremiox.tracks.preferAddonSubtitles" to true,
            "stremiox.tracks.subOnlyPreferred" to false)
        assertEquals(values, SettingsBackup.plistSettingsFrom(values))
        val restored = SettingsBackup.settingsFromBlob(blobFromDomain(values))
        assertEquals(SettingsBackup.BackupValue.Bool(true), restored?.get("stremiox.tracks.preferAddonSubtitles"))
        assertEquals(SettingsBackup.BackupValue.Bool(false), restored?.get("stremiox.tracks.subOnlyPreferred"))
        assertTrue(SettingsBackup.plistSettingsFrom(mapOf("stremiox.tracks.preferAddonSubtitles" to "true")).isEmpty())
    }

    @Test
    fun automaticSubtitleTimingRidesAccountSettingsAsABool() {
        // One account-wide bool on Apple's key, beside its sibling track keys (subtitle timing design 5.9, K10).
        val key = com.vortx.android.model.TrackPreferencesStore.KEY_AUTO_SUBTITLE_TIMING
        assertEquals(com.vortx.android.player.subtitles.SubtitleTimingContract.SETTING_KEY, key)
        assertEquals(SettingsBackup.SettingType.BOOL, SettingsBackup.SYNCABLE_SETTING_TYPES[key])
        assertTrue(SettingsBackup.isSyncable(key))
        // Off is the value worth carrying: the default is on, so a peer must see an explicit false.
        val values = mapOf<String, Any>(key to false, "stremiox.autoSkip" to true)
        assertEquals(values, SettingsBackup.plistSettingsFrom(values))
        val restored = SettingsBackup.settingsFromBlob(blobFromDomain(values))
        assertEquals(SettingsBackup.BackupValue.Bool(false), restored?.get(key))
        val backup = requireNotNull(SettingsBackup.makeBackup(values, "com.vortx.android", now = Date(0)))
        assertEquals(SettingsBackup.BackupValue.Bool(false), requireNotNull(SettingsBackup.restoreValues(backup))[key])
        // A wrongly typed value never lands where the typed getter would throw.
        assertTrue(SettingsBackup.plistSettingsFrom(mapOf(key to "false")).isEmpty())
        val mistyped = requireNotNull(SettingsBackup.settingsFromBlob(blobFromDomain(mapOf(key to 0L, "stremiox.autoSkip" to true))))
        assertNull(mistyped[key])
        assertEquals(SettingsBackup.BackupValue.Bool(true), mistyped["stremiox.autoSkip"])
        // The saved hand timing beside it stays on the device.
        assertFalse(SettingsBackup.isSyncable(com.vortx.android.player.subtitles.SubtitleTimingMemory.storageKey("profile-a")))
    }

    private val deniedKeys = listOf(
        "vortx.autoSkipIntro.viewer",
        "vortx.autoSkipRecap.viewer",
        "AppleLanguages",
        "NSNavLastRootDirectory",
        "com.apple.example",
        "WebKitLocalStorage",
        "WebDatabaseDirectory",
        "PKInstallHistory",
        "MetricKitPayload",
        "INNextRefreshDate",
        "stremiox.diskCacheBytes",
        "stremiox.serverURL",
        "stremiox.update.lastChecked",
        "stremiox.videoUpscaling",
        "stremiox.dvRemux",
        "vortx.pgsSubtitleOCR",
        "vortx.downloads.queueOrder",
        "vortx.downloads.maxConcurrent",
        "vortx.moveSeeding.launchNagDismissedBuild",
        "vortx.subtitleOffsetMemory.v1",
        "vortx.subtitleTiming.v3.10000000-0000-0000-0000-000000000001",
        "vortx.sync.lastSyncedVersion.account",
        "kcinvalidated.account",
        "kcfallback.account",
    )

    @Test
    fun androidBlobCarriesTheLosslessRosterAppleReads() {
        val roster = listOf(
            profile(
                id = "10000000-0000-0000-0000-000000000001",
                name = "Android",
                usesOwnAccount = true,
                email = "android@example.test",
            ),
        )

        val blob = SettingsBackup.settingsBlobFor(
            pulledBlob = null,
            roster = roster,
            rosterModifiedSeconds = 42.875,
            bundleId = "com.vortx.android",
            now = Date(0L),
        )

        assertEquals(roster, SettingsBackup.rosterFromBlob(blob))
        assertEquals(42.875, requireNotNull(SettingsBackup.rosterModifiedFromBlob(blob)), 0.0)
        val domain = decodedDomain(blob)
        assertArrayEquals(
            UserProfile.encodeRoster(roster).toByteArray(Charsets.UTF_8),
            domain[SettingsBackup.ROSTER_KEY] as ByteArray,
        )
    }

    @Test
    fun appleSettingsRosterWinsLossySummaryFieldsWithoutDroppingUniqueProfiles() {
        val sharedId = "20000000-0000-0000-0000-000000000002"
        val appleProfile = profile(
            id = sharedId,
            name = "Apple full profile",
            usesOwnAccount = true,
            email = "apple@example.test",
        )
        val androidOnly = profile(
            id = "30000000-0000-0000-0000-000000000003",
            name = "Android only",
        )
        val appleBlob = blobFromDomain(
            mapOf(
                SettingsBackup.ROSTER_KEY to
                    UserProfile.encodeRoster(listOf(appleProfile)).toByteArray(Charsets.UTF_8),
                SettingsBackup.MODIFIED_KEY to 10.25,
            ),
        )
        val lossySummaryProfile = appleProfile.copy(
            name = "Lossy summary",
            usesOwnAccount = false,
            email = null,
        )

        val resolved = SettingsBackup.resolveRosterForPull(
            pulledBlob = appleBlob,
            fallbackRoster = listOf(lossySummaryProfile, androidOnly),
            fallbackModifiedSeconds = 100.0,
        )

        assertEquals(listOf(appleProfile, androidOnly), resolved.roster)
        assertEquals(10.25, requireNotNull(resolved.modifiedSeconds), 0.0)
    }

    @Test
    fun newerFullVortxRosterBeatsOlderSettingsFieldsAndCarriesTheClockForward() {
        val sharedId = "22000000-0000-0000-0000-000000000002"
        val oldSettings = profile(id = sharedId, name = "Old settings")
        val newFullRoster = profile(id = sharedId, name = "New full roster")
        val oldBlob = blobFromDomain(
            mapOf(
                SettingsBackup.ROSTER_KEY to
                    UserProfile.encodeRoster(listOf(oldSettings)).toByteArray(Charsets.UTF_8),
                SettingsBackup.MODIFIED_KEY to 10.25,
            ),
        )

        val parsed = VortXSyncDoc.parse(
            JSONObject().put(
                "vortx",
                JSONObject()
                    .put("roster", JSONArray().put(UserProfile.encodeProfile(newFullRoster)))
                    .put("rosterModified", 20.75),
            ),
        )
        assertTrue(parsed.rosterIsLossless)
        val resolved = SettingsBackup.resolveRosterForPull(
            pulledBlob = oldBlob,
            fallbackRoster = parsed.roster,
            fallbackModifiedSeconds = parsed.rosterModifiedSeconds,
            fallbackIsLossless = parsed.rosterIsLossless,
        )

        assertEquals(listOf(newFullRoster), resolved.roster)
        assertEquals(20.75, requireNotNull(resolved.modifiedSeconds), 0.0)

        // Models pull-then-repush: the adopted maximum watermark must replace the old settings stamp.
        val republished = SettingsBackup.settingsBlobFor(
            pulledBlob = oldBlob,
            roster = requireNotNull(resolved.roster),
            rosterModifiedSeconds = requireNotNull(resolved.modifiedSeconds),
            bundleId = "com.vortx.android",
            now = Date(0L),
        )
        assertEquals(listOf(newFullRoster), SettingsBackup.rosterFromBlob(republished))
        assertEquals(20.75, requireNotNull(SettingsBackup.rosterModifiedFromBlob(republished)), 0.0)
    }

    @Test
    fun vortxCarrierPublishesAndParsesFractionalRosterClocksWithoutTruncation() {
        val published = JSONObject()
        VortXSyncDoc.writeRosterModified(published, 80.625)

        val parsedPublished = VortXSyncDoc.parse(JSONObject().put("vortx", published))
        assertEquals(80.625, requireNotNull(parsedPublished.rosterModifiedSeconds), 0.0)

        val parsedAppleMillis = VortXSyncDoc.parse(
            JSONObject().put("vortx", JSONObject().put("updatedAt", 80_625L)),
        )
        assertEquals(80.625, requireNotNull(parsedAppleMillis.rosterModifiedSeconds), 0.0)
    }

    @Test
    fun appleSubBrightnessSurvivesFullRosterAndSummaryRoundTrips() {
        val appleProfileJson = JSONObject()
            .put("id", "23000000-0000-0000-0000-000000000002")
            .put("name", "Apple")
            .put("avatar", "A")
            .put("accentID", "ember")
            .put("oled", false)
            .put("textScale", 1.0)
            .put("usesOwnAccount", false)
            .put("isOwner", false)
            .put("familyEdit", false)
            .put("isKids", false)
            .put(
                "playback",
                JSONObject()
                    .put("audioLang", "en")
                    .put("subtitleLang", "en")
                    .put("forcedPolicy", "forced")
                    .put("subFont", "modern")
                    .put("subSize", "m")
                    .put("subColor", "white")
                    .put("subBackground", "outline")
                    .put("subBrightness", "75"),
            )
        val appleBlob = blobFromDomain(
            mapOf(
                SettingsBackup.ROSTER_KEY to
                    JSONArray().put(appleProfileJson).toString().toByteArray(Charsets.UTF_8),
                SettingsBackup.MODIFIED_KEY to 30.0,
            ),
        )
        val decoded = requireNotNull(SettingsBackup.rosterFromBlob(appleBlob)).single()
        assertEquals("75", decoded.playback?.subBrightness)

        val rebuilt = SettingsBackup.settingsBlobFor(
            pulledBlob = appleBlob,
            roster = listOf(decoded),
            rosterModifiedSeconds = 30.0,
            bundleId = "com.vortx.android",
            now = Date(0L),
        )
        val rawRoster = String(rawDomain(rebuilt)[SettingsBackup.ROSTER_KEY] as ByteArray, Charsets.UTF_8)
        assertEquals("75", JSONArray(rawRoster).getJSONObject(0).getJSONObject("playback").getString("subBrightness"))
        assertEquals("75", VortXSyncDoc.playbackSummary(requireNotNull(decoded.playback)).getString("subBrightness"))

        val summaryDoc = JSONObject().put(
            "vortx",
            JSONObject().put(
                "profiles",
                JSONArray().put(
                    JSONObject()
                        .put("id", decoded.id)
                        .put("name", decoded.name)
                        .put("settings", JSONObject().put("playback", JSONObject()
                            .put("audioLang", "en")
                            .put("subtitleLang", "en")
                            .put("forced", "forced")
                            .put("subFont", "modern")
                            .put("subSize", "m")
                            .put("subColor", "white")
                            .put("subBackground", "outline")
                            .put("subBrightness", "75"))),
                ),
            ),
        )
        assertEquals("75", VortXSyncDoc.parse(summaryDoc).roster?.single()?.playback?.subBrightness)
    }

    @Test
    fun malformedPulledBlobIsNeverReplacedByALocalSnapshot() {
        val roster = listOf(profile(name = "Local"))

        assertNull(
            SettingsBackup.settingsBlobFor(
                pulledBlob = "not-base64",
                roster = roster,
                rosterModifiedSeconds = 1.0,
                bundleId = "com.vortx.android",
            ),
        )
        assertNull(
            SettingsBackup.settingsBlobFor(
                pulledBlob = JSONObject().put("unexpected", true),
                roster = roster,
                rosterModifiedSeconds = 1.0,
                bundleId = "com.vortx.android",
            ),
        )
    }

    @Test
    fun envelopeRequiresEveryAppleCodableFieldWithItsWireType() {
        val valid = JSONObject(
            String(
                requireNotNull(
                    SettingsBackup.encode(
                        domain = mapOf("vortx.future.setting" to true),
                        bundleId = "com.vortx.apple",
                        app = "VortX",
                        now = Date(0L),
                    ),
                ),
                Charsets.UTF_8,
            ),
        )
        val required = listOf("format", "schema", "app", "bundleID", "createdAt", "keyCount", "payloadBase64")
        required.forEach { key ->
            val missing = JSONObject(valid.toString()).apply { remove(key) }
            assertNull("missing $key", SettingsBackup.decodeDomain(missing.toString().toByteArray()))
            assertNull("missing $key must not be rewritten", rewriteMalformedEnvelope(missing))
        }
        val wrongTypes = mapOf<String, Any>(
            "format" to 1,
            "schema" to "1",
            "app" to true,
            "bundleID" to 7,
            "createdAt" to 0,
            "keyCount" to "1",
            "payloadBase64" to false,
        )
        wrongTypes.forEach { (key, value) ->
            val malformed = JSONObject(valid.toString()).put(key, value)
            assertNull("wrong type $key", SettingsBackup.decodeDomain(malformed.toString().toByteArray()))
            assertNull("wrong type $key must not be rewritten", rewriteMalformedEnvelope(malformed))
        }
        for (compatible in listOf(
            "1970-01-01T00:00:00.123Z",
            "1970-01-01T01:00:00+01:00",
            "1970-01-01T00:00:00+0000",
            "1970-01-01T00:00:00+00",
        )) {
            val compatibleDate = JSONObject(valid.toString()).put("createdAt", compatible)
            assertTrue(
                "Apple-compatible date $compatible",
                SettingsBackup.decodeDomain(compatibleDate.toString().toByteArray()) != null,
            )
        }
        val badDate = JSONObject(valid.toString()).put("createdAt", "not-an-iso8601-date")
        assertNull("invalid date", SettingsBackup.decodeDomain(badDate.toString().toByteArray()))
        assertNull("bad date must not be rewritten", rewriteMalformedEnvelope(badDate))
        val lowercaseDate = JSONObject(valid.toString()).put("createdAt", "1970-01-01t00:00:00z")
        assertNull("Foundation rejects lowercase t/z", SettingsBackup.decodeDomain(lowercaseDate.toString().toByteArray()))

        for (outsideSwiftInt in listOf(
            BigInteger("9223372036854775808"),
            BigInteger("-9223372036854775809"),
        )) {
            val outOfRange = JSONObject(valid.toString()).put("schema", outsideSwiftInt)
            assertNull("out-of-range Swift Int", SettingsBackup.decodeDomain(outOfRange.toString().toByteArray()))
            assertNull("out-of-range Swift Int must not be rewritten", rewriteMalformedEnvelope(outOfRange))
        }

        for (compatibleSwiftInt in listOf(
            "9223372036854775807",
            "-9223372036854775808",
            "9223372036854774784.0",
            "-9223372036854775807.0",
            "-9.223372036854775807e18",
            "1.0",
            "1e3",
        )) {
            assertTrue(
                "Foundation-compatible Swift Int $compatibleSwiftInt",
                SettingsBackup.decodeDomain(withRawSchema(valid, compatibleSwiftInt)) != null,
            )
        }
        for (foundationRejectedBoundary in listOf(
            "9223372036854775807.0",
            "9.223372036854775807e18",
            "-9223372036854775808.0",
            "-9.223372036854775808e18",
        )) {
            val rawEnvelope = withRawSchema(valid, foundationRejectedBoundary)
            assertNull(
                "Foundation rejects decimal/exponent Int64 boundary $foundationRejectedBoundary",
                SettingsBackup.decodeDomain(rawEnvelope),
            )
            assertNull(
                "Foundation-rejected boundary must not be rewritten $foundationRejectedBoundary",
                rewriteMalformedEnvelope(rawEnvelope),
            )
        }
    }

    @Test
    fun emptyLocalRosterNeverZerosAnExistingSettingsBlob() {
        val original = blobFromDomain(
            mapOf(
                "stremiox.audioLanguage" to "fr",
                SettingsBackup.ROSTER_KEY to
                    UserProfile.encodeRoster(listOf(profile(name = "Cloud"))).toByteArray(Charsets.UTF_8),
            ),
        )

        val rebuilt = SettingsBackup.settingsBlobFor(
            pulledBlob = original,
            roster = emptyList(),
            rosterModifiedSeconds = 2.0,
            bundleId = "com.vortx.android",
        )

        assertNull(rebuilt)
        assertEquals("fr", decodedDomain(original)["stremiox.audioLanguage"])
    }

    @Test
    fun rosterRewritePreservesEveryForeignSyncableSetting() {
        val original = blobFromDomain(
            mapOf(
                "stremiox.audioLanguage" to "fr",
                "vortx.future.setting" to listOf("one", "two"),
                SettingsBackup.ACTIVE_KEY to "KEEP-THIS-ACTIVE-ID",
                SettingsBackup.ROSTER_KEY to
                    UserProfile.encodeRoster(listOf(profile(name = "Before"))).toByteArray(Charsets.UTF_8),
                SettingsBackup.MODIFIED_KEY to 1.0,
            ),
        )
        val after = profile(name = "After")

        val rebuilt = SettingsBackup.settingsBlobFor(
            pulledBlob = original,
            roster = listOf(after),
            rosterModifiedSeconds = 9.5,
            bundleId = "com.vortx.android",
            now = Date(0L),
        )

        val domain = decodedDomain(rebuilt)
        assertEquals("fr", domain["stremiox.audioLanguage"])
        assertEquals(listOf("one", "two"), domain["vortx.future.setting"])
        assertEquals("KEEP-THIS-ACTIVE-ID", domain[SettingsBackup.ACTIVE_KEY])
        assertEquals(listOf(after), SettingsBackup.rosterFromBlob(rebuilt))
        assertEquals(9.5, requireNotNull(SettingsBackup.rosterModifiedFromBlob(rebuilt)), 0.0)
    }

    @Test
    fun savedSubtitleTimingNeverLeavesTheDevice() {
        val timing = com.vortx.android.player.subtitles.SubtitleTimingMemory.storageKey("profile-a")
        val values = mapOf<String, Any>(timing to "{\"records\":{}}", "stremiox.autoSkip" to true)
        assertFalse(SettingsBackup.isSyncable(timing))
        val deviceSettings = SettingsBackup.plistSettingsFrom(values)
        assertFalse(deviceSettings.containsKey(timing))
        assertEquals(true, deviceSettings["stremiox.autoSkip"])
        val backup = requireNotNull(SettingsBackup.makeBackup(values, "com.vortx.android", now = Date(0)))
        assertFalse(requireNotNull(SettingsBackup.decodeDomain(backup)).containsKey(timing))
        assertFalse(requireNotNull(SettingsBackup.restoreValues(backup)).containsKey(timing))
        // A peer that wrongly carried the key: the pushed blob still drops it.
        val pushed = SettingsBackup.settingsBlobFor(
            pulledBlob = blobFromDomain(values),
            roster = listOf(profile(name = "Local")),
            rosterModifiedSeconds = 1.0,
            bundleId = "com.vortx.android",
            deviceSettings = deviceSettings,
            now = Date(0L),
        )
        assertFalse(rawDomain(pushed).containsKey(timing))
        assertEquals(true, rawDomain(pushed)["stremiox.autoSkip"])
        assertFalse("the legacy store stays device-local too", SettingsBackup.isSyncable("vortx.subtitleOffsetMemory.v1"))
    }

    @Test
    fun absentOrMalformedSettingsFallsBackToTheVortxRoster() {
        val fallback = listOf(profile(name = "Fallback"))

        for (blob in listOf<Any?>(null, "broken", JSONObject.NULL, 7)) {
            val resolved = SettingsBackup.resolveRosterForPull(blob, fallback, 55.0)
            assertEquals(fallback, resolved.roster)
            assertEquals(55.0, requireNotNull(resolved.modifiedSeconds), 0.0)
        }
    }

    @Test
    fun everyCurrentAppleDeniedKeyAndPrefixIsNotSyncable() {
        deniedKeys.forEach { key ->
            assertFalse("must not sync $key", SettingsBackup.isSyncable(key))
        }
        assertTrue(SettingsBackup.isSyncable("vortx.downloads.autoDeleteWatched"))
        assertTrue(SettingsBackup.isSyncable("vortx.future.setting"))
    }

    @Test
    fun poisonedIncomingBlobIsScrubbedWhileSafeUnknownSettingsSurvive() {
        val cloudProfile = profile(name = "Cloud")
        val poisoned = LinkedHashMap<String, Any>().apply {
            deniedKeys.forEach { key -> put(key, "must-not-survive") }
            put("vortx.downloads.autoDeleteWatched", true)
            put("vortx.future.setting", listOf("one", "two"))
            put(
                SettingsBackup.ROSTER_KEY,
                UserProfile.encodeRoster(listOf(cloudProfile)).toByteArray(Charsets.UTF_8),
            )
            put(SettingsBackup.MODIFIED_KEY, 1.0)
        }
        val original = blobFromDomain(poisoned)

        val decoded = SettingsBackup.decodeDomain(Base64.getDecoder().decode(original))
        deniedKeys.forEach { key -> assertFalse("decoded $key", requireNotNull(decoded).containsKey(key)) }
        assertEquals(true, decoded?.get("vortx.downloads.autoDeleteWatched"))
        assertEquals(listOf("one", "two"), decoded?.get("vortx.future.setting"))

        val rebuilt = SettingsBackup.settingsBlobFor(
            pulledBlob = original,
            roster = listOf(profile(name = "Local")),
            rosterModifiedSeconds = 2.0,
            bundleId = "com.vortx.android",
            now = Date(0L),
        )
        val rawRebuilt = rawDomain(rebuilt)
        deniedKeys.forEach { key -> assertFalse("rebuilt $key", rawRebuilt.containsKey(key)) }
        assertEquals(true, rawRebuilt["vortx.downloads.autoDeleteWatched"])
        assertEquals(listOf("one", "two"), rawRebuilt["vortx.future.setting"])
    }

    private fun blobFromDomain(domain: Map<String, Any>): String {
        val bytes = SettingsBackup.encode(
            domain = domain,
            bundleId = "com.vortx.apple",
            app = "VortX",
            now = Date(0L),
        )
        assertTrue("fixture domain must encode", bytes != null)
        return Base64.getEncoder().encodeToString(bytes!!)
    }

    private fun decodedDomain(blob: String?): Map<String, Any> {
        val bytes = Base64.getDecoder().decode(requireNotNull(blob))
        return requireNotNull(SettingsBackup.decodeDomain(bytes))
    }

    private fun rawDomain(blob: String?): Map<String, Any> {
        val envelopeBytes = Base64.getDecoder().decode(requireNotNull(blob))
        val envelope = JSONObject(String(envelopeBytes, Charsets.UTF_8))
        val plist = Base64.getDecoder().decode(envelope.getString("payloadBase64"))
        val decoded = requireNotNull(BinaryPlist.decode(plist) as? Map<*, *>)
        return decoded.entries.associate { (key, value) ->
            require(key is String && value != null)
            key to value
        }
    }

    private fun rewriteMalformedEnvelope(envelope: JSONObject): String? =
        rewriteMalformedEnvelope(envelope.toString().toByteArray())

    private fun rewriteMalformedEnvelope(envelope: ByteArray): String? =
        SettingsBackup.settingsBlobFor(
            pulledBlob = Base64.getEncoder().encodeToString(envelope),
            roster = listOf(profile(name = "Local")),
            rosterModifiedSeconds = 1.0,
            bundleId = "com.vortx.android",
        )

    private fun withRawSchema(envelope: JSONObject, rawNumber: String): ByteArray {
        val source = envelope.toString()
        val replaced = source.replace(Regex("\\\"schema\\\"\\s*:\\s*1(?=,|})"), "\"schema\":$rawNumber")
        require(replaced != source)
        return replaced.toByteArray(Charsets.UTF_8)
    }

    private fun profile(
        id: String = UserProfile.newId(),
        name: String,
        usesOwnAccount: Boolean = false,
        email: String? = null,
    ): UserProfile = UserProfile(
        id = id,
        name = name,
        avatar = "P",
        usesOwnAccount = usesOwnAccount,
        email = email,
    )
}
