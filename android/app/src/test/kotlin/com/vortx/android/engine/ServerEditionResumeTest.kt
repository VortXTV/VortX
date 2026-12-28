package com.vortx.android.engine

import com.vortx.android.mediaserver.MediaServerConfig
import com.vortx.android.mediaserver.MediaServerHit
import com.vortx.android.mediaserver.MediaServerKind
import com.vortx.android.mediaserver.MediaServerSelection
import com.vortx.android.model.MediaType
import com.vortx.android.model.MetaDetail
import com.vortx.android.model.Playable
import com.vortx.android.model.PlaybackContext
import com.vortx.android.model.StreamSource
import java.io.File
import java.util.UUID
import kotlinx.coroutines.flow.collect
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test

/** A real opaque row and foreground resolution. No provider client or reader is opened. */
internal class EditionFixture {
    val config = MediaServerConfig(MediaServerKind.JELLYFIN, "https://server.invalid", "fixture-secret", "user-a",
        UUID.randomUUID(), "Server", emptyList())
    val hit = MediaServerHit(config.kind, "movie", "Movie", "movie", null, 1080,
        "https://server.invalid/Videos/movie/stream?static=true&mediaSourceId=one", config.id, config.displayName,
        17000000L, "fixture.mkv", mediaSourceId = "one", editionId = "one", partId = "one",
        mediaSourceCount = 2, hasAlternateCuts = true, durationMs = 100000, itemVersion = "rev-1")
    var current = true
    var access: Any? = Any()
    fun gate(enabled: () -> Boolean) = ServerEditionResume({ access }, enabled)
    fun selection(config: MediaServerConfig = this.config, hit: MediaServerHit = this.hit): MediaServerSelection {
        val original = access
        return MediaServerSelection(config, hit, { current && original != null && access === original }, {})
    }

    suspend fun play(repository: NativeCatalogRepository, selection: MediaServerSelection = this.selection()): Playable {
        var rows = emptyList<StreamSource>()
        val detail = MetaDetail("tt123456", MediaType.MOVIE, "Fixture")
        repository.mediaServerStreams(detail, null) { _, _, _, _, _ -> listOf(selection) }
            .collect { rows = it.groups.flatMap { group -> group.streams } }
        return repository.resolveExplicitPick(rows.single { it.isMediaServer }, null).getOrThrow()
    }
}

class ServerEditionResumeTest {
    private val fixture = EditionFixture()
    private val owner = VortxNativeOwner(VortxAccountScope("account-a", "owner"), "owner", 8)
    private val context = PlaybackContext(PlaybackContext.Owner("owner", true), "tt123456", "tt123456", "movie",
        null, null, "Movie", null, PlaybackContext.Provenance(null, null, false, null, null), owner.revision)
    private val selected = fixture.selection()
    private var enabled = true
    private var gate = fixture.gate { enabled }
    private val point = JSONObject("""{"kind":"resume_point","resume":{"offsetMs":20001,"durationMs":100000,"updatedAt":9}}""")
    private fun reply() = JSONObject("""{"kind":"edition_resume","version":1,"offsetMs":20001}""")

    private fun record(selection: MediaServerSelection = selected, before: Long? = 8L,
                       ok: Boolean = true, response: JSONObject = point) {
        gate.clear()
        assertEquals(0L, gate.selected(owner, context, selection) { error("No receipt") })
        gate.begin(context)
        gate.afterReport(context, before, listOf(JSONObject().put("ok", ok).toString()), 20001, 100000) { response }
        gate.end(context)
    }

    @Test fun exactProofOnlyAndNoIdentifiersOrLocatorsInTheWire() {
        record()
        assertEquals(20001L, gate.selected(owner, context.copy(), fixture.selection()) { request ->
            assertEquals(setOf("kind", "version", "profileId", "id", "selectedEdition", "recordedEdition",
                "offsetMs", "durationMs", "updatedAt"), request.keys().asSequence().toSet())
            assertEquals("edition_resume", request.getString("kind"))
            assertEquals("owner", request.getString("profileId"))
            assertEquals("tt123456", request.getString("id"))
            assertEquals(1, request.get("version"))
            assertEquals(20001L, request.getLong("offsetMs"))
            assertEquals(100000L, request.getLong("durationMs"))
            assertEquals(9L, request.getLong("updatedAt"))
            val digest = request.getString("selectedEdition")
            assertTrue(digest.matches(Regex("[0-9a-f]{64}")))
            assertEquals(digest, request.getString("recordedEdition"))
            assertNotEquals(selected.editionDigest, digest)
            for (privateValue in listOf("server.invalid", "fixture-secret", "user-a", "fixture.mkv", fixture.config.id.toString()))
                assertFalse(request.toString().contains(privateValue))
            reply()
        })
    }

    @Test fun anIdenticalRowOnAReplacementOriginOrCredentialCannotClaimAReceipt() {
        for (config in listOf(fixture.config.copy(baseUrl = "https://other.invalid"),
            fixture.config.copy(urls = listOf("https://other.invalid")),
            fixture.config.copy(apiKey = "replacement"))) {
            assertNotEquals(selected.editionDigest, fixture.selection(config).editionDigest)
        }
    }

    @Test fun aSinglePlexPartUsesItsBoundServerGrantEvenWithoutAJellyfinUser() {
        val server = fixture.config.copy(kind = MediaServerKind.PLEX, userId = "")
        val hit = fixture.hit.copy(kind = server.kind, editionId = "17", partId = "18", mediaSourceId = null)
        val file = fixture.selection(server, hit).editionDigest
        assertNotNull(file)
        assertNotEquals(file, fixture.selection(server.copy(apiKey = "replacement"), hit).editionDigest)
        assertNotEquals(file, fixture.selection(server, hit.copy(partId = "19")).editionDigest)
        assertNull(fixture.selection(server, hit.copy(partCount = 2)).editionDigest)
        assertNull(fixture.selection(server.copy(apiKey = ""), hit).editionDigest)
    }

    @Test fun noCrossEditionViewerProfileFileOrSourceReuse() {
        for (other in listOf(fixture.selection(fixture.config.copy(userId = "user-b")),
            fixture.selection(hit = fixture.hit.copy(sizeBytes = 18000000)),
            fixture.selection(hit = fixture.hit.copy(durationMs = 99000)),
            fixture.selection(hit = fixture.hit.copy(itemVersion = "rev-2")),
            fixture.selection(hit = fixture.hit.copy(itemId = "another")),
            fixture.selection(hit = fixture.hit.copy(editionId = "two", partId = "two", mediaSourceId = "two")),
            fixture.selection(hit = fixture.hit.copy(sizeBytes = null)))) {
            record()
            assertEquals(0L, gate.selected(owner, context, other) { fail("Retired file"); reply() })
            assertEquals(0L, gate.selected(owner, context, selected) { fail("Old selection reinstated"); reply() })
        }
        for (other in listOf(owner.copy(revision = 9), owner.copy(profileID = "sibling"),
            owner.copy(scope = VortxAccountScope("another", "owner")))) {
            record()
            val changed = context.copy(owner = PlaybackContext.Owner(other.profileID, true), nativeSessionRevision = other.revision)
            assertEquals(0L, gate.selected(other, changed, selected) { fail("Other viewer"); reply() })
        }
        record()
        assertEquals(0L, gate.selected(owner, context.copy(videoId = "another"), selected) { fail("Other title"); reply() })
        record()
        assertEquals(20001L, gate.selected(owner, context, selected) { reply() })
        gate.begin(context.copy())
        assertNull(gate.beforeReport(context) { fail("Copied context"); point })
        assertEquals(0L, gate.selected(owner, context, selected) { fail("Other source"); reply() })
    }

    @Test fun sameProfilePickerConfirmationRetiresThePriorGrantEvenWithIdenticalFileAndOwner() {
        record()
        val sameAccess = fixture.selection()
        assertEquals(20001L, gate.selected(owner, context, sameAccess) { reply() })
        fixture.access = null
        fixture.access = Any()
        val replacement = fixture.selection()
        assertFalse(sameAccess.current())
        assertTrue(replacement.current())
        assertEquals(sameAccess.editionDigest, replacement.editionDigest)
        assertEquals(0L, gate.selected(owner, context, replacement) { fail("Picker retired the old receipt"); reply() })
        record(replacement)
        assertEquals(20001L, gate.selected(owner, context, fixture.selection()) { reply() })
        assertNull(gate.selected(owner, context, fixture.selection()) { fixture.access = Any(); reply() })
    }

    @Test fun oldOrUnexpectedResponseNeverSuppliesATitlePosition() {
        val invalid = listOf(reply().put("kind", "resume_point"), reply().put("version", 2),
            reply().put("version", 1.0), reply().put("version", "1"), reply().put("extra", 0),
            reply().put("offsetMs", JSONObject.NULL), reply().put("offsetMs", 20000),
            reply().put("offsetMs", 0.0), reply().put("offsetMs", "20001"), reply().put("offsetMs", 20001.0),
            reply().put("offsetMs", true))
        for (response in invalid) {
            record()
            assertNull(gate.selected(owner, context, selected) { response })
            assertEquals(20001L, gate.selected(owner, context.copy(), fixture.selection()) { reply() })
        }
        record()
        assertNull(gate.selected(owner, context, selected) { error("Unsupported") })
        record()
        assertNull(gate.selected(owner, context, selected) { enabled = false; reply() })
        assertEquals(0L, gate.selected(owner, context, selected) { fail("Disabled"); reply() })
        enabled = true
        record()
        assertNull(gate.selected(owner, context, selected) { fixture.current = false; reply() })
    }

    @Test fun uncertainCheckpointKeepsThePositionForRetryWithoutMintingAPendingLaunch() {
        record()
        val failed = context.copy()
        val result = gate.selected(owner, failed, selected) { error("checkpoint unavailable") }
        assertEquals(20001L, gate.selected(owner, context.copy(), fixture.selection()) { reply() })
        assertNull(result)
        gate.begin(failed)
        assertNull(gate.beforeReport(failed) { fail("Failed lookup cannot write progress"); point })
    }

    @Test fun cancellationIsTerminalAndASeparateTapCanVerifyTheSamePosition() {
        record()
        val cancelled = kotlinx.coroutines.CancellationException("viewer left")
        val error = runCatching { gate.selected(owner, context.copy(), selected) { throw cancelled } }.exceptionOrNull()
        assertSame(cancelled, error)
        assertEquals(20001L, gate.selected(owner, context.copy(), selected) { reply() })
    }

    @Test fun verifiedZeroRetiresTheSessionPointAndAnUnrelatedCutNeverUsesIt() {
        record()
        assertEquals(0L, gate.selected(owner, context, selected) { reply().put("offsetMs", 0) })
        assertEquals(0L, gate.selected(owner, context.copy(), selected) { fail("Cleared point"); reply() })
        record()
        assertNull(gate.selected(owner, context, selected) { error("checkpoint unavailable") })
        val other = fixture.selection(hit = fixture.hit.copy(itemVersion = "new-cut"))
        assertEquals(0L, gate.selected(owner, context.copy(), other) { fail("New cut"); reply() })
        assertEquals(0L, gate.selected(owner, context.copy(), selected) { fail("Retired point"); reply() })
    }

    @Test fun refusedUnchangedMalformedOrUnprovedProgressCannotMintAReceipt() {
        fun refused() = assertEquals(0L, gate.selected(owner, context, selected) { fail("No accepted receipt"); reply() })
        record(ok = false); refused()
        record(before = null); refused()
        record(before = 9); refused()
        for ((key, value) in listOf("offsetMs" to 20000, "durationMs" to 100001, "updatedAt" to "9",
            "offsetMs" to true, "updatedAt" to 9.0, "durationMs" to JSONObject.NULL)) {
            val malformed = JSONObject(point.toString())
            malformed.getJSONObject("resume").put(key, value)
            record(response = malformed)
            refused()
        }
        record(response = JSONObject().put("kind", "resume_point").put("resume", JSONObject.NULL))
        refused()
    }

    @Test fun localConsentIsOffUntilChosenAndRemoteReopeningNeverGrantsIt() {
        val session = ServerEditionTrial()
        val permission: (String?) -> Boolean = { it == null || it == owner.profileID }
        val off = session.state.value
        assertNull(session.access(owner.profileID))
        assertTrue(session.change(off, permission))
        val first = session.state.value
        assertSame(first, session.access(owner.profileID))
        session.policy(true)
        assertSame(first, session.access(owner.profileID))
        assertFalse(session.change(off, null))
        assertTrue(session.change(first, null))
        assertNull(session.access(owner.profileID))
        assertFalse("Stale switch cannot re-enable", session.change(off, permission))
        assertTrue(session.change(session.state.value, permission))
        session.policy(false)
        assertFalse(session.state.value.available)
        assertFalse(session.change(session.state.value, permission))
        session.policy(true)
        assertNull(session.access(owner.profileID))
        assertTrue(session.change(session.state.value, permission))
        assertNull(session.access("a different viewer"))
        assertNull(session.access(owner.profileID))
        assertFalse(session.change(session.state.value) { false })
    }

    @Test fun terminalReportKeepsTheMountedCheckWhenTheListingIsCollected() {
        gate.selected(owner, context, selected) { error("No prior selection") }
        gate.begin(context)
        // Release the source listing deterministically, as happens after the old
        // player closes while its final position is still queued.
        fun releaseListing() {
            val active = gate.javaClass.getDeclaredField("selected").apply { isAccessible = true }.get(gate)
            val listing = active.javaClass.getDeclaredField("selection").apply { isAccessible = true }.get(active)
            (listing as java.lang.ref.WeakReference<*>).clear()
        }
        releaseListing()
        assertEquals(9L, gate.beforeReport(context) { point })
        gate.afterReport(context, 8L, listOf("""{"ok":true}"""), 20001L, 100000L) { point }
        gate.end(context)
        val reselected = context.copy()
        assertEquals(20001L, gate.selected(owner, reselected, fixture.selection()) { reply() })
        gate.begin(reselected)
        releaseListing()
        fixture.current = false
        assertNull(gate.beforeReport(reselected) { error("Revoked server cannot write") })
        fixture.current = true
        assertNull(gate.beforeReport(reselected) { error("An expired session cannot return") })
    }

    @Test fun onlyAStartedReplacementCanTakeProgressFromTheMountedEdition() {
        val incoming = context.copy()
        val different = fixture.selection(hit = fixture.hit.copy(editionId = "two", partId = "two", mediaSourceId = "two"))
        gate.selected(owner, context, selected) { error("No prior selection") }
        gate.begin(context)
        gate.selected(owner, incoming, different) { error("No prior selection") }
        assertEquals(9L, gate.beforeReport(context) { point })
        assertNull(gate.beforeReport(incoming) { error("Pending file cannot write") })
        gate.end(context)
        gate.begin(incoming)
        assertNull(gate.beforeReport(context) { error("Outgoing file is retired") })
        assertEquals(9L, gate.beforeReport(incoming) { point })
        gate.afterReport(incoming, 8L, listOf("""{"ok":true}"""), 20001L, 100000L) { point }
        gate.end(incoming)
        assertEquals(20001L, gate.selected(owner, context.copy(), different) { reply() })
    }

    @Test fun ordinaryGateConsumesOnlyTheLocalSessionAndRechecksItsOriginalAccess() {
        val trial = ServerEditionTrial.local
        val original = fixture.access
        gate = ServerEditionResume()
        record()
        assertNull(trial.access(owner.profileID))
        try {
            assertTrue(trial.change(trial.state.value) { profile ->
                (profile == null || profile == owner.profileID) && original === fixture.access
            })
            assertEquals(0L, gate.selected(owner, context, selected) { fail("Recorded while off"); reply() })
            record()
            assertEquals(20001L, gate.selected(owner, context, selected) { reply() })
            fixture.access = Any()
            assertEquals(0L, gate.selected(owner, context, fixture.selection()) { fail("Access renewed"); reply() })
            assertNull(trial.access(owner.profileID))
        } finally {
            trial.change(trial.state.value, null)
        }
    }

    @Test fun aNewOptInCannotAdoptThePreviousFileReceiptOrInflightTicks() {
        val session = ServerEditionTrial()
        var mounted = true
        val permission: (String?) -> Boolean = { mounted && (it == null || it == owner.profileID) }
        gate = ServerEditionResume(session::access, { true })
        fun on() = assertTrue(session.change(session.state.value, permission))
        fun off() = assertTrue(session.change(session.state.value, null))
        fun noReceipt() = assertEquals(0L, gate.selected(owner, context, selected) { throw AssertionError("Retired receipt reached the engine") })
        record()
        on()
        noReceipt()
        record()
        assertEquals(20001L, gate.selected(owner, context, selected) { reply() })
        off()
        on()
        noReceipt()
        record()
        session.policy(false)
        session.policy(true)
        on()
        noReceipt()
        record()
        assertNull(gate.selected(owner, context, selected) { off(); on(); reply() })
        noReceipt()
        gate.begin(context)
        val prior = gate.beforeReport(context) { JSONObject().put("kind", "resume_point").put("resume", JSONObject.NULL) }
        assertEquals(0L, prior)
        off()
        on()
        gate.afterReport(context, prior, listOf("""{"ok":true}"""), 20001, 100000) { throw AssertionError("Retired tick") }
        noReceipt()
        record()
        mounted = false
        noReceipt()
        mounted = true
        assertNull(session.access(owner.profileID))
        on()
        noReceipt()
    }

    @Test fun deviceConsentAndProofAreScopedAndNeverReusedAfterRevocation() {
        val directory = java.nio.file.Files.createTempDirectory(File("build").toPath(), "edition-").toFile()
        try {
            val account = owner.scope.accountID
            val profile = owner.profileID
            var history = ServerEditionHistory(directory)
            fun fresh() = ServerEditionResume({ null }, { true }) { history }
            gate = fresh()
            record()
            assertTrue(directory.listFiles()!!.isEmpty())
            assertTrue(history.change(account, profile, null, true))
            record()
            val bytes = directory.listFiles()!!.single().readText()
            for (value in listOf("fixture-secret", "server.invalid", "fixture.mkv", "user-a", "account-a",
                "owner", "tt123456", fixture.config.id.toString(), selected.editionDigest!!)) {
                assertFalse(bytes.contains(value))
            }
            history = ServerEditionHistory(directory)
            gate = fresh()
            assertNull(history.grant("another", profile))
            assertNull(history.grant(account, "another"))
            val again = owner.copy(revision = 10)
            val reopened = context.copy(nativeSessionRevision = 10)
            assertEquals(20001L, gate.selected(again, reopened, fixture.selection()) { reply() })
            for (other in listOf(fixture.selection(hit = fixture.hit.copy(itemVersion = "changed")),
                fixture.selection(fixture.config.copy(apiKey = "new")),
                fixture.selection(hit = fixture.hit.copy(durationTicks = 123)))) {
                assertEquals(0L, gate.selected(again, reopened, other) { fail("Wrong file"); reply() })
            }
            assertEquals(0L, gate.selected(again, reopened.copy(videoId = "another"), fixture.selection()) {
                fail("Wrong episode"); reply()
            })
            val grant = requireNotNull(history.grant(account, profile))
            assertNull(gate.selected(again, reopened, fixture.selection()) {
                assertTrue(history.change(account, profile, grant, false))
                assertTrue(history.change(account, profile, null, true))
                assertFalse(history.change(account, profile, grant, false))
                reply()
            })
            assertNull(gate.beforeReport(reopened) { fail("Retired grant"); point })
            gate = fresh()
            assertEquals(0L, gate.selected(again, reopened, fixture.selection()) { fail("Reenabled"); reply() })
            directory.listFiles()!!.single().writeText(bytes.dropLast(1))
            assertNull(ServerEditionHistory(directory).grant(account, profile))
        } finally { directory.deleteRecursively() }
    }

    @Test fun bothSettingsHostsReachTheOrdinaryNativeResolverWithoutChangingRemoteSettings() {
        fun source(path: String) = listOf("", "app/", "android/app/").map {
            File(it + "src/main/kotlin/com/vortx/android/$path.kt")
        }.first(File::isFile).readText()
        assertTrue("MediaServersScreen(" in source("ui/VortXApp"))
        assertTrue("MediaServersScreen(" in source("ui/tv/TvSettingsScreen"))
        val settings = source("ui/screens/MediaServersScreen")
        val toggle = settings.substringAfter("private fun ServerEditionSwitch(").substringBefore("private fun AddSection(")
        assertTrue("ServerEditionSwitch(" in settings.substringBefore("private fun ServerEditionSwitch("))
        val proof = settings.substringAfter("private fun serverEditionPermission(").substringBefore("private fun ServerEditionSwitch(")
        assertTrue("serverProfileEligible(" in proof && "store.preparedPlaybackAccess" in proof)
        assertTrue("roster.mount === mount.get()" in proof && "isPickerMountCurrent(" in proof)
        assertTrue("configurationBoundary.value == boundary" in proof && "viewer.matches(" in proof)
        assertTrue("ServerEditionTrial.local" in toggle && "trial.change(" in toggle)
        assertTrue("val expected = trial.state.collectAsState().value" in toggle)
        assertTrue("scope.isActive" in toggle && "viewer.current()" in toggle && "Role.Switch" in toggle)
        assertFalse("getSharedPreferences" in toggle || "RemoteConfig" in toggle)
        val remote = source("config/RemoteConfig")
        assertTrue("ServerEditionTrial.local.policy(" in remote)
        val repository = source("engine/NativeCatalogRepository")
        assertTrue("ServerEditionResume = ServerEditionResume()" in repository)
        assertTrue("editionResume.selected(read.owner, captured, binding.server, automatic, requestedStartMs)" in repository)
        assertTrue("playable.copy(playbackContext = captured, startPositionMs = offset)" in repository)
        val detail = source("ui/viewmodel/DetailViewModel")
        assertTrue("repo.mediaServerStreams(detail, episodeId, wantedAddon = wantedAddon, advanceInstallation = advanceInstallation)" in detail)
        assertTrue("repo.resolveExplicitPick(source, episode)" in detail)
    }
}
