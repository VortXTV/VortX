package com.vortx.android.debrid

import com.vortx.android.model.Episode
import com.vortx.android.model.SourceInstallation
import com.vortx.android.model.StreamSource
import com.vortx.android.usenet.AddonUsenetRoutes
import com.vortx.android.usenet.AddonUsenetSelection
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.UUID
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ChosenEpisodeTorrentTest {
    private class Store : DebridKeyValueStore {
        private val values = mutableMapOf<String, String>()
        private var claim: LegacyOwnerReservation = LegacyOwnerReservation.Missing
        override fun snapshot(vararg keys: String) = DebridStorageSnapshot(
            DebridStorageAvailability.AVAILABLE, keys.distinct().associateWith { values[it] })
        override fun write(values: Map<String, String?>): Boolean {
            values.forEach { (k, v) -> if (v == null) this.values.remove(k) else this.values[k] = v }
            return true
        }
        override fun legacyOwnerReservation() = claim
        override fun claimLegacyOwner(owner: String): Boolean {
            if (claim == LegacyOwnerReservation.Missing) claim = LegacyOwnerReservation.Claimed(owner)
            return claim == LegacyOwnerReservation.Claimed(owner)
        }
    }

    private class Fixture(val service: DebridService, val name: String = "Show.S02E07.mkv") {
        val keys = DebridKeys(Store(), DebridAccountOwnerBinding().apply {
            bind { DebridAccountOwnerState.Account("fixture", 1) }
        }).also { check(it.setKey(service, "fixture")) }
        val owner = checkNotNull(keys.ownerToken())
        val revision = keys.currentCredentialRevision()
        val hash = UUID.randomUUID().toString().replace("-", "") + "01234567"
        val target = Episode("show:2:7", "Episode 7", 2, 7)
        val episode = DebridResolver.Episode(2, 7)
        var sibling: String? = null
        var companions = emptyList<String>()
        var instantFolder: String? = null
        var badTree = false
        var direct = "https://media.invalid/selected"
        var live = true
        var installed = true
        var listed = false
        var busy = false
        var duplicate = false
        var ambiguous = false
        var actual = name
        var cached = name
        var onCall: (String) -> Unit = {}
        var failAfterWrite = false
        private val policy = AddonUsenetSelection("slot", AddonUsenetRoutes(services = setOf(service)), { installed })
        val row = StreamSource("row", "Fixture", "1080p", isTorrent = true, infoHash = hash, fileIdx = 0,
            filename = name, videoSize = 1010L, nativePlaybackToken = "token",
            bingeGroup = "torrentio|" + hash, sourceInstallation = SourceInstallation("slot", policy))
        val route = TorrentRoutePreference(service, owner, revision, "viewer", hash) { live }
        val gesture = ChosenEpisodeTorrent(row, target) { live }
        val calls = mutableListOf<String>()
        val submissions get() = calls.count { it in setOf("createtorrent", "addMagnet", "upload", "directdl") }
        private val rd = service == DebridService.REAL_DEBRID
        private val restricted = "https://restricted.invalid/file"
        private fun envelope(data: Any) = JSONObject().put("success", true).put("status", "success").put("data", data)
        private fun array(item: JSONObject, twice: Boolean) = JSONArray().put(item).also {
            if (twice) it.put(JSONObject(item.toString()).put("id", 8))
        }
        private fun file(value: String) = JSONObject().put("id", 7).put("name", value).put("filename", value)
            .put("path", "/" + value).put("n", value).put("s", 1000).put("size", 1000).put("bytes", 1000)
            .put("selected", 1).put("link", restricted)
        private fun reply(path: String, query: String): Any {
            val transfer = JSONObject().put("id", if (rd) "transfer" else 35).put("hash", hash)
                .put("status", if (busy) "downloading" else "downloaded").put("statusCode", if (busy) 2 else 4)
                .put("download_finished", !busy).put("download_present", true)
            val rows = if (listed) array(transfer, duplicate) else JSONArray()
            // The cache and the final inventory deliberately put the chosen file in different positions.
            val files = if (companions.isEmpty()) array(file(actual), ambiguous) else JSONArray()
            val instant = array(file(cached), ambiguous)
            companions.forEachIndexed { i, name ->
                val extra = file(name).put("id", 41 + i).put("link", "$restricted-$i")
                instant.put(extra)
                files.put(extra)
            }
            if (companions.isNotEmpty()) files.put(file(actual))
            sibling?.let { files.put(file(it).put("id", 8)) }
            val info = JSONObject(transfer.toString()).put("files", files)
                .put("links", if (rd) JSONArray().put(restricted) else files)
            if (badTree) instant.put(JSONObject().put("n", "folder").put("e", "missing"))
            val inventory = instantFolder?.let { JSONArray().put(JSONObject().put("n", it).put("e", instant)) } ?: instant
            val hit = JSONObject().put("hash", hash).put("instant", true).put("files", inventory)
            val unlocked = JSONObject().put("filename", actual).put("download", direct).put("link", direct)
            return when (path) {
                "mylist" -> envelope(if ("id=" in query) info else rows)
                "checkcached" -> envelope(JSONArray().put(hit))
                "createtorrent" -> envelope(JSONObject().put("torrent_id", 35))
                "requestdl" -> envelope(direct)
                "torrents" -> rows
                "addMagnet" -> JSONObject().put("id", "transfer")
                "transfer" -> info
                "link" -> unlocked
                "status" -> envelope(JSONObject().put("magnets", if ("&id=" in query) info else rows))
                "instant" -> envelope(JSONObject().put("magnets", JSONArray().put(hit)))
                "upload" -> envelope(JSONObject().put("magnets", JSONArray().put(JSONObject().put("id", 35))))
                "unlock" -> envelope(unlocked)
                "check" -> JSONObject().put("status", "success").put("response", JSONArray().put(true))
                    .put("filename", JSONArray().put(cached)).put("filesize", JSONArray().put("1000"))
                "directdl" -> JSONObject().put("status", "success")
                    .put("content", array(file(actual).put("link", direct), ambiguous))
                else -> error("Unexpected operation")
            }
        }
        val resolver = DebridResolver(keys, connection = { address ->
            object : HttpURLConnection(URL(address)) {
                private val body = ByteArrayOutputStream()
                override fun connect() = Unit
                override fun disconnect() = Unit
                override fun usingProxy() = false
                override fun getOutputStream() = body
                override fun getResponseCode(): Int {
                    check(!instanceFollowRedirects)
                    val path = if ("/selectFiles/" in url.path) "selectFiles" else url.path.substringAfterLast('/')
                    if (path == "selectFiles") check(body.toString() == "files=7")
                    calls += path
                    onCall(path)
                    return if (failAfterWrite && submissions != 0) 503 else 200
                }
                override fun getInputStream() = ByteArrayInputStream(
                    reply(url.path.substringAfterLast('/'), url.query.orEmpty()).toString().toByteArray())
            }
        })

        suspend fun open(choice: ChosenEpisodeTorrent? = gesture, source: StreamSource = row,
                         profile: String = "viewer", requested: DebridResolver.Episode = episode): ExistingTorrent {
            val request = ExistingTorrentRequest(source, route)
            suspend fun bound() = withProviderSource({ live }, profile) {
                val file = if (choice == null)
                    resolver.resolveExistingTorrent(source, service, requested, owner, revision, profile) { live }
                else resolver.resolveChosenEpisode(request, requested) { live }
                val provider = currentCoroutineContext()[ProviderSource]
                assertTrue(provider?.torrentFile?.existing === file)
                assertEquals(service == DebridService.TOR_BOX, provider?.renewal != null)
                file
            }
            return request.resolve {
                if (choice == null) bound() else choice.resolve { runCatching { bound() } }.getOrThrow()
            }
        }
    }

    @Test fun aSavedOrdinalMustReopenTheExactCompletedProviderFileWithoutAWrite() = runBlocking {
        for (service in DebridService.entries) {
            fun ready(name: String = "143.mkv") = Fixture(service, name).apply { listed = true }
            fun proof(f: Fixture, transfer: Int? = 35.takeIf { service == DebridService.TOR_BOX },
                      file: Int? = 7.takeIf { service == DebridService.TOR_BOX }) =
                CountedTorrentResume(f.row, service, f.episode, transfer, file)
            suspend fun reopen(f: Fixture, grant: CountedTorrentResume = proof(f)) =
                kotlinx.coroutines.withContext(grant) { f.open(null) }
            suspend fun reject(f: Fixture, grant: CountedTorrentResume = proof(f)) {
                assertTrue(service.name, runCatching { reopen(f, grant) }.isFailure)
                assertEquals(0, f.submissions)
                assertTrue(f.calls.none { it in setOf("unlock", "link", "requestdl", "selectFiles") })
            }
            val f = ready()
            assertTrue(runCatching { f.open(null) }.isFailure)
            assertTrue(f.calls.isEmpty())
            if (service == DebridService.PREMIUMIZE) {
                reject(f)
                continue
            }
            val file = reopen(f)
            assertTrue(file.identifies(f.row, f.episode, "viewer", f.direct))
            assertFalse(file.identifies(f.row, DebridResolver.Episode(2, 8), "viewer", f.direct))
            assertFalse(file.identifies(f.row, f.episode, "other", f.direct))
            assertFalse(file.identifies(f.row.copy(filename = "144.mkv"), f.episode, "viewer", f.direct))
            assertEquals(0, f.submissions)
            assertTrue(f.keys.setKey(service, "replacement"))
            assertFalse(file.identifies(f.row, f.episode, "viewer", f.direct))
            val named = ready().apply { direct = "https://media.invalid/d/143.mkv" }
            assertTrue(reopen(named).identifies(named.row, named.episode, "viewer", named.direct))
            for (route in listOf("d/144.mkv", "S02E08/143.mkv", "d/143.mkv?episode=8")) {
                val conflict = ready().apply { direct = "https://media.invalid/$route" }
                assertTrue(runCatching { reopen(conflict) }.isFailure)
                assertEquals(0, conflict.submissions)
            }
            reject(ready(), proof(f))
            reject(ready().apply { actual = "144.mkv" })
            reject(ready().apply { duplicate = true })
            reject(ready().apply { ambiguous = true })
            reject(ready().apply { busy = true })
            reject(ready().apply { live = false })
            reject(ready().apply { installed = false })
            reject(ready().apply { onCall = { live = false } })
            reject(ready("Show.S02E08.mkv"))
            val changed = ready()
            reject(changed, proof(changed, file = 99))
            if (service == DebridService.TOR_BOX) reject(changed, proof(changed, transfer = 99))
            val chosen = ready()
            assertTrue(runCatching { kotlinx.coroutines.withContext(proof(chosen)) { chosen.open() } }.isFailure)
            assertEquals(0, chosen.submissions)
        }
    }

    @Test fun aCompleteEpisodeListingCanOnlyBindOneRealContainerOnTheExactTransfer() = runBlocking {
        val name = "Show.S02E07.1080p.AMZN.WEB-DL.DDP5.1.H.264-NTb"
        for (service in DebridService.entries) {
            val pressed = Fixture(service, name).apply { actual = "$name.mkv"; cached = actual }
            val result = pressed.open()
            assertTrue(result.identifies(pressed.row, pressed.episode, "viewer", pressed.direct))
            assertFalse(result.identifies(pressed.row.copy(filename = "$name.mp4"), pressed.episode, "viewer", pressed.direct))
            assertFalse(result.identifies(pressed.row.copy(filename = pressed.actual), pressed.episode, "viewer", pressed.direct))
            assertEquals(1, pressed.submissions)
            if (service != DebridService.REAL_DEBRID) {
                val changed = Fixture(service, name).apply { actual = "$name.mp4"; cached = "$name.mkv" }
                assertTrue(service.name, runCatching { changed.open() }.isFailure)
                assertTrue(changed.calls.none { it == "requestdl" || it == "unlock" })
            }
            if (service == DebridService.PREMIUMIZE) continue
            val ready = Fixture(service, name).apply { listed = true; actual = "$name.mp4" }
            val proof = ready.open(null)
            assertTrue(proof.identifies(ready.row, ready.episode, "viewer", ready.direct))
            assertEquals(0, ready.submissions)
            for (value in listOf(name, "$name.mkv", "$name.exe", "$name.srt", "$name.sample.mkv",
                name.replace("NTb", "Other") + ".mkv", name.replace("1080p", "720p") + ".mkv",
                name.replace("E07", "E08") + ".mkv", name.replace("Show", "Other") + ".mkv")) {
                val bad = Fixture(service, name).apply {
                    listed = true
                    actual = value
                    if (value == "$name.mkv") sibling = "$name.mp4"
                }
                assertTrue(value, runCatching { bad.open(null) }.isFailure)
                assertEquals(0, bad.submissions)
                assertTrue(bad.calls.none { it in setOf("requestdl", "unlock", "link") })
            }
            for (value in listOf("Show.S02E07", "Show.S02E07.1080p", name.replace("E07", "E07.E08"),
                name.replace("E07", "E07.Sample"), "$name.exe", "../$name")) {
                val bad = Fixture(service, value)
                assertTrue(value, runCatching { bad.open() }.isFailure)
                assertTrue(value, bad.calls.isEmpty())
            }
        }
    }

    @Test fun wholeMagnetsUseTheUniqueNamedMemberDespiteSidecarsAndReorderedSeasonPacks() = runBlocking {
        for (service in listOf(DebridService.TOR_BOX, DebridService.ALL_DEBRID)) {
            for (extras in listOf(listOf("Show.S02E07.sample.mkv"), listOf("readme.nfo", "Show.S02E07.srt"),
                listOf("Show.S02E06.mkv", "Show.S02E08.mkv", "readme.nfo"))) {
                val f = Fixture(service).apply {
                    companions = extras
                    if (service == DebridService.ALL_DEBRID && extras.size == 3) instantFolder = "Show/Season 2"
                }
                val proof = f.open()
                assertEquals(f.name, proof.file.shortName)
                assertEquals(if (service == DebridService.TOR_BOX) 7 else extras.size, proof.file.id)
                assertTrue(proof.identifies(f.row, f.episode, "viewer", f.direct))
                assertEquals(1, f.submissions)
                assertEquals(1, f.calls.count { it == "requestdl" || it == "unlock" })
            }
        }
    }

    @Test fun incompleteOrConflictingPackEvidenceNeverSubmitsAndChangedTransfersNeverOpen() = runBlocking {
        for (service in listOf(DebridService.TOR_BOX, DebridService.ALL_DEBRID)) {
            for (problem in listOf("missing", "alias", "season", "changed")) {
                val f = Fixture(service).apply {
                    companions = listOf("Show.S02E06.mkv", if (problem == "alias") "Other/$name" else "notes.nfo")
                    if (problem == "missing") cached = "Show.S02E08.mkv"
                    if (problem == "season") cached = "Season 03/$name"
                    if (problem == "changed") actual = "Show.S02E08.mkv"
                }
                assertTrue(problem, runCatching { f.open() }.isFailure)
                assertEquals(problem, if (problem == "changed") 1 else 0, f.submissions)
                assertTrue(f.calls.none { it == "requestdl" || it == "unlock" })
            }
        }
        val malformed = Fixture(DebridService.ALL_DEBRID).apply { badTree = true }
        assertTrue(runCatching { malformed.open() }.isFailure)
        assertEquals(0, malformed.submissions)
    }

    @Test fun onePressSelectsOneVerifiedFileAndCannotBeReused() = runBlocking {
        for (service in DebridService.entries) {
            val f = Fixture(service)
            f.actual = f.name.uppercase()
            val proof = f.open()
            assertTrue(proof.identifies(f.row, f.episode, "viewer", f.direct))
            assertFalse(proof.identifies(f.row.copy(fileIdx = 1), f.episode, "viewer", f.direct))
            assertEquals(1, f.submissions)
            assertEquals(if (service == DebridService.REAL_DEBRID) 1 else 0, f.calls.count { it == "selectFiles" })
            val calls = f.calls.toList()
            assertTrue(runCatching { f.open() }.isFailure)
            assertEquals(calls, f.calls)
        }
    }

    @Test fun passiveLookupNeverSubmitsEvenWithAnAmbientPlayGrant() = runBlocking {
        for (service in DebridService.entries) {
            val f = Fixture(service)
            withProviderPlay({ true }) {
                assertTrue(runCatching { f.open(null) }.isFailure)
                assertTrue(providerPlayIsCurrent())
            }
            assertEquals(0, f.submissions)
            assertTrue(f.calls.none { it in setOf("instant", "check", "checkcached", "selectFiles") })
        }
    }

    @Test fun heldAndUncertainTransfersNeverBecomeAnAdd() = runBlocking {
        for (service in DebridService.entries.filterNot { it == DebridService.PREMIUMIZE }) {
            for (state in listOf("ready", "pending", "duplicate", "wrong")) {
                val f = Fixture(service).apply {
                    listed = true
                    duplicate = state == "duplicate"
                    busy = state == "pending"
                    if (state == "wrong") actual = "Show.S02E08.mkv"
                }
                assertEquals(state, state == "ready", runCatching { f.open() }.isSuccess)
                assertEquals(0, f.submissions)
            }
        }
    }

    @Test fun anOwnerChangeASecondFileOrAnUnconfirmedSubmissionNeverAllowsFallback() = runBlocking {
        for (service in DebridService.entries) {
            val changed = Fixture(service)
            changed.onCall = { changed.live = false }
            assertTrue(runCatching { changed.open() }.isFailure)
            assertEquals(0, changed.submissions)
            val conflict = Fixture(service).apply { ambiguous = true }
            assertTrue(runCatching { conflict.open() }.isFailure)
            assertTrue("selectFiles" !in conflict.calls)
            if (service == DebridService.ALL_DEBRID || service == DebridService.TOR_BOX)
                assertEquals(0, conflict.submissions)
            val failed = Fixture(service).apply { failAfterWrite = true }
            assertTrue(runCatching { failed.open() }.isFailure)
            assertTrue(runCatching { failed.open() }.isFailure)
            assertEquals(1, failed.submissions)
        }
    }

    @Test fun theGrantCannotMoveToAnotherRowEpisodeProfileOrInstallation() = runBlocking {
        for (service in DebridService.entries) {
            for (issue in listOf("row", "episode", "profile", "installation", "expired")) {
                val f = Fixture(service)
                if (issue == "installation") f.installed = false
                if (issue == "expired") f.live = false
                val result = runCatching {
                    f.open(source = if (issue == "row") f.row.copy() else f.row,
                        requested = if (issue == "episode") DebridResolver.Episode(2, 8) else f.episode,
                        profile = if (issue == "profile") "sibling" else "viewer")
                }
                assertTrue(issue, result.isFailure)
                assertTrue(f.calls.isEmpty())
            }
        }
    }
}
