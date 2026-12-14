package com.vortx.android.backup

import com.vortx.android.backup.SettingsBackup.BackupValue
import com.vortx.android.model.TrackPreferencesStore
import com.vortx.android.profile.ContinueWatchingOwnerGate
import com.vortx.android.sources.SourcePreferencesStore
import com.vortx.android.ui.badges.BadgeKeys
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

class SettingsRestorePreviewTest {
    private val mine = BadgeKeys.forProfile("viewer-one", "main")!!
    private val other = BadgeKeys.forProfile("viewer-two", "main")!!
    private fun request(account: (() -> Boolean) -> Boolean = { it() }, viewer: () -> Boolean = { true }) =
        SettingsRestoreRequest(mine.names, account, viewer)

    private fun file(vararg fields: Pair<String, Any>) =
        SettingsBackup.encode(mapOf(*fields), "secret-bundle", "secret-app")!!

    @Test fun legacyFileCountsActualCategoriesAndOmissionsWithoutShowingValuesOrNames() {
        val original = file(
            "stremiox.theme.accent" to "private-colour", "stremiox.autoSkipDelaySeconds" to 10L,
            "vortx.home.railOrder" to """["private-list","second"]""", mine.style to "tinted",
            "kcfallback.secret" to "credential", "stremiox.serverURL" to "private-host",
            "stremiox.catalog.order" to "private-order", "vortx.future.secret" to "unknown",
            "stremiox.autoSkip" to "not-a-bool", other.style to "plain",
        )
        val fakeCount = JSONObject(String(original)).put("keyCount", 1).toString().toByteArray()
        val review = request().review { fakeCount }!!
        assertEquals(4, review.accepted)
        assertEquals(6, review.skipped)
        for (label in listOf("Player", "Appearance", "Home", "Source badges", "Skipped fields (6)",
            "Invalid format (1)", "Unsupported or protected (5)"))
            assertTrue(label, review.summary.contains(label))
        for (secret in listOf("secret", "private", "tinted", "credential", "stremiox", "vortx.", mine.style, other.style))
            assertFalse((review.summary + review).contains(secret))
        var written = emptyMap<String, BackupValue>()
        assertTrue(review.confirm { written = it; true })
        assertEquals(mapOf(
            "stremiox.theme.accent" to BackupValue.Str("private-colour"),
            "stremiox.autoSkipDelaySeconds" to BackupValue.IntValue(10),
            "vortx.home.railOrder" to BackupValue.Str("""["private-list","second"]"""),
            mine.style to BackupValue.Str("tinted"),
        ), written)
    }

    @Test fun currentExportKeepsLocalSettingsExactAndDoesNotCountTheTypeManifest() {
        val values = mapOf(
            "stremiox.seekStep" to "15", "stremiox.loudnessNormalization" to true, "stremiox.playerMuted" to false, "stremiox.playerVolume" to 64f,
            "vortx.streams.compactLabels" to true, "stremiox.tracks.autoSubtitleTiming" to true,
            "vortx.home.railHidden" to setOf("some-rail"), "stremiox.theme.textScale" to 1.25f,
            "stremiox.languageOverride" to "en", "stremiox.sync.mirror.library" to false,
            mine.seen to true, mine.tints to """{"audio":"#EEDDCC"}""",
        )
        val bytes = makeLocalSettingsBackup(values, "test", badgeKeys = mine.names)!!
        val review = request().review { bytes }!!
        assertEquals(values.size, review.accepted)
        assertEquals(0, review.skipped)
        assertTrue(review.confirm { assertEquals(SettingsBackup.restoreValues(bytes, mine.names), it); true })
    }

    @Test fun phoneAndTvSortAndLinkedAudioChoicesRoundTripOnlyAsTheSupportedStrings() {
        val sortKey = SourcePreferencesStore.DEFAULT_SORT_KEY
        val linkedKey = TrackPreferencesStore.KEY_MATCH_AUDIO_SUB
        for (sort in listOf("best", "size", "seeders")) for (linked in listOf("0", "1")) {
            val fields = mapOf(sortKey to sort, linkedKey to linked)
            val current = requireNotNull(makeLocalSettingsBackup(fields, "test", mine.names))
            for (bytes in listOf(current, file(sortKey to sort, linkedKey to linked))) {
                val review = request().review { bytes }!!
                assertEquals(2, review.accepted)
                assertEquals(0, review.skipped)
                assertTrue(review.summary.contains("Source list order (1)"))
                assertTrue(review.summary.contains("Player and playback (1)"))
                assertFalse(review.summary.contains(sort))
                assertTrue(review.confirm { it == fields.mapValues { entry -> BackupValue.Str(entry.value) } })
            }
        }
    }

    @Test fun unsupportedSortAndLinkedAudioValuesAndNeighbouringProfileKeysDoNotTravel() {
        for (bad in listOf("secret", "BEST", "true", 1, true)) {
            val fields = mapOf(SourcePreferencesStore.DEFAULT_SORT_KEY to bad, TrackPreferencesStore.KEY_MATCH_AUDIO_SUB to bad,
                SourcePreferencesStore.EXCLUDE_KEY to "private", SourcePreferencesStore.AUTO_PICK_BEST_KEY to true)
            assertNull(makeLocalSettingsBackup(fields, "test", mine.names))
            val bytes = SettingsBackup.makeBackup(fields, "test")!!
            val review = request().review { bytes }!!
            assertEquals(0, review.accepted)
            assertEquals(4, review.skipped)
            assertTrue(review.summary.contains("Invalid format (2)"))
            assertFalse(review.confirm { fail("unsupported choice applied"); true })
        }
    }

    @Test fun exportedFileAndItsManifestCannotCarryCredentialsHistoryOrUnrecognisedSettings() {
        val secrets = mapOf(
            "stremiox.authKey" to "private-token", "stremiox.email" to "private-email",
            "stremiox.erdb.token" to "private-key", "stremiox.profiles.watch.secret" to "private-watch",
            "vortx.future.auth" to "private-field", "stremiox.serverURL" to "private-server",
            "stremiox.profile.isKids" to true, "stremiox.tracks.audioLangs" to "private-language",
            "vortx.topShelf.showContinueWatching" to true, other.style to "plain",
            "stremiox.autoSkip" to "private-invalid", "vortx.home.railOrder" to "not-json",
            "vortx.home.showCollectionsHub" to true,
        )
        assertNull(makeLocalSettingsBackup(secrets, "test", mine.names))
        val bytes = makeLocalSettingsBackup(secrets + mapOf("stremiox.playerMuted" to false, mine.style to "tinted"),
            "test", mine.names)!!
        val raw = BinaryPlist.decode(java.util.Base64.getDecoder().decode(
            JSONObject(String(bytes)).getString("payloadBase64"))) as Map<*, *>
        assertEquals(setOf("stremiox.playerMuted", mine.style, SettingsBackup.BACKUP_TYPES_KEY), raw.keys)
        assertEquals(setOf("stremiox.playerMuted"), JSONObject(raw[SettingsBackup.BACKUP_TYPES_KEY] as String).keys().asSequence().toSet())
        assertFalse(raw.toString().contains("private"))
        assertEquals(2, request().review { bytes }!!.accepted)
    }

    @Test fun evenMalformedProfileOrHistoryEntriesRejectTheWholeFile() {
        for (key in listOf("stremiox.profiles", "stremiox.profiles.watch.hidden", "stremiox.profile.isKids")) {
            assertThrows(IllegalArgumentException::class.java) {
                request().review { file("stremiox.autoSkip" to true, key to mapOf("bad" to "roster")) }
            }
        }
    }

    @Test fun unknownSchemaOrBrokenPayloadDoesNotRelaxTheCloudCodecOrOfferAWrite() {
        val original = file("stremiox.autoSkip" to true)
        for (version in listOf(2, 0, -1, "1", 1.5)) {
            val bytes = JSONObject(String(original)).put("schema", version).toString().toByteArray()
            assertNull(request().review { bytes })
            if (version == 2) assertEquals(true, SettingsBackup.decodeDomain(bytes)?.get("stremiox.autoSkip"))
        }
        assertNull(request().review { "not a backup".toByteArray() })
    }

    @Test fun allUnsupportedOrWronglyTypedFieldsAreCountedButCannotBeConfirmed() {
        val bytes = file(
            "stremiox.email" to "private", "vortx.remoteConfig.raw" to "config", "vortx.deepLinkPendingPlay" to true,
            "stremiox.autoSkipDelaySeconds" to Long.MAX_VALUE, "vortx.home.railHidden" to listOf("one", 2L),
            "stremiox.autoSkip" to 1L, mine.seen to "true", "stremiox.theme.textScale" to Double.MAX_VALUE,
            "stremiox.tracks.audioLangs" to "private-language", "stremiox.probeLogging" to true,
            SettingsBackup.BACKUP_TYPES_KEY to """{"stremiox.autoSkipDelaySeconds":"i"}""",
        )
        val review = request().review { bytes }!!
        assertEquals(0, review.accepted)
        assertEquals(10, review.skipped)
        assertFalse(review.confirm { fail("empty file wrote preferences"); true })
    }

    @Test fun originalDocumentIsReadOnceAndConsentIsBoundToThatSnapshot() {
        var opens = 0
        var writes = 0
        val bytes = file("stremiox.autoSkip" to false)
        val request = request()
        val review = request.review { opens++; bytes }!!
        bytes.fill(0)
        assertNull(request.review { opens++; file("stremiox.autoSkip" to true) })
        assertEquals(1, opens)
        assertEquals(0, writes)
        assertTrue(review.confirm { values ->
            writes++
            assertEquals(mapOf("stremiox.autoSkip" to BackupValue.Bool(false)), values)
            true
        })
        assertFalse(review.confirm { writes++; true })
        assertEquals(1, writes)
    }

    @Test fun accountAndProfileChangesBeforeDuringAndAfterTheChooserRevokeEverySetting() {
        val bytes = file("stremiox.autoSkip" to true, mine.style to "plain")
        var viewer = true
        var admitted = true
        fun open() = request({ admitted && it() }) { viewer }
        val stale = open()
        viewer = false
        assertNull(stale.review { fail("stale chooser read a document"); bytes })
        viewer = true
        assertNull(open().review { viewer = false; bytes })
        viewer = true
        val stalePreview = open().review { bytes }!!
        admitted = false
        assertFalse(stalePreview.confirm { fail("account changed"); true })
        admitted = true
        assertFalse(stalePreview.confirm { fail("resurrected failed attempt"); true })
        val switchedBack = open().review { bytes }!!
        ContinueWatchingOwnerGate.advance()
        assertFalse(switchedBack.confirm { fail("same id after a switch"); true })
        val staleViewer = open().review { bytes }!!
        viewer = false
        assertFalse(staleViewer.confirm { fail("profile changed"); true })
    }

    @Test fun aDeniedGrantOrOversizeDocumentCannotBeReused() {
        val denied = request()
        assertThrows(SecurityException::class.java) { denied.review { throw SecurityException("provider data") } }
        assertNull(denied.review { file("stremiox.autoSkip" to true) })
        val count = 10 * 1024 * 1024
        val oversized = ByteArray(count + 16).inputStream()
        assertThrows(java.io.IOException::class.java) { oversized.readSettingsDocument {} }
        assertEquals(15, oversized.available())
        val input = file("stremiox.autoSkip" to true)
        assertArrayEquals(input, input.inputStream().readSettingsDocument {})
        assertThrows(java.util.concurrent.CancellationException::class.java) {
            input.inputStream().readSettingsDocument { throw java.util.concurrent.CancellationException() }
        }
    }

    @Test fun cancellingAndBusyAccountRestoreNeverLeaveAReusableWrite() {
        val cancelled = request().review { file("stremiox.autoSkip" to true) }!!
        cancelled.discard()
        assertFalse(cancelled.confirm { fail("cancelled restore"); true })
        val busy = request().review { file("stremiox.autoSkip" to true) }!!
        assertFalse(busy.confirm { false })
        assertFalse(busy.confirm { fail("replayed a refused request"); true })
    }
}
