package com.vortx.android.sources

import com.vortx.android.profile.LastStreamStore
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

/**
 * Verified track facts: what a player found inside one exact file after it opened it. The first half runs the
 * shared fixture (`test/fixtures/verified-track-facts-v1.json`) that the Apple runner also reads, so both platforms
 * key, normalise, merge, save and evict facts the same way. The second half checks the Android store: it keeps
 * the facts of the device owner the session manager confirmed, under the same fence as the last played source
 * ([LastStreamStore.activateAccount]), and another owner's facts are cleared before that owner's first use. Apple
 * forgets the same facts at every account boundary (`DevicePlaybackMemory`).
 */
class VerifiedTrackFactsTest {
    private class MemoryStorage : VerifiedTrackFactsStore.Storage {
        @Volatile var value: String? = null
        var writes = 0
        override fun read(): String? = value
        override fun write(value: String?) {
            writes += 1
            this.value = value
        }
    }

    private val storage = MemoryStorage()

    private fun store(capacity: Int = VerifiedTrackFactsStore.CAPACITY) =
        VerifiedTrackFactsStore(storage, capacity = capacity)

    @Before fun launch() = LastStreamStore.resetOwnerForTest()
    @After fun quit() = LastStreamStore.resetOwnerForTest()

    // ---------------------------------------------------------------- shared fixture

    @Test fun `constants match the shared fixture`() {
        val fixture = fixture()
        assertEquals(1, fixture.getInt("schemaVersion"))
        assertEquals(fixture.getString("storeKey"), VerifiedTrackFactsStore.STORE_KEY)
        assertEquals(fixture.getInt("capacity"), VerifiedTrackFactsStore.CAPACITY)
        val limits = fixture.getJSONObject("limits")
        assertEquals(limits.getInt("audioTracks"), VerifiedTrackFacts.MAX_AUDIO_TRACKS)
        assertEquals(limits.getInt("subtitleLanguages"), VerifiedTrackFacts.MAX_SUBTITLE_LANGUAGES)
    }

    @Test fun `the facts live in a preferences file of their own, which backup and device transfer leave out`() {
        // CredentialBackupRulesTest holds the same file name against backup_rules.xml and data_extraction_rules.xml.
        assertEquals("vortx_verified_track_facts", VerifiedTrackFactsStore.PREFERENCES_FILE)
    }

    @Test fun `file keys match the shared fixture`() {
        val failures = mutableListOf<String>()
        val cases = fixture().getJSONArray("fileKeys")
        for (index in 0 until cases.length()) {
            val entry = cases.getJSONObject(index)
            val got = entry.optJSONObject("torrent")?.let {
                VerifiedTrackFacts.FileKey.torrent(it.getString("infoHash"), it.intOrNull("fileIndex"))
            } ?: entry.optJSONObject("nzb")?.let { VerifiedTrackFacts.FileKey.nzb(it.getString("hash")) }
            compare(failures, entry.getString("id"), "key", got?.rawValue, entry.stringOrNull("key"))
        }
        report(failures)
    }

    @Test fun `normalising matches the shared fixture`() {
        val failures = mutableListOf<String>()
        val fixture = fixture()
        fixture.getJSONArray("languages").objects().forEach {
            val raw = it.stringOrNull("raw")
            compare(failures, "language \"$raw\"", "canonical", VerifiedTrackFacts.canonicalLanguage(raw), it.stringOrNull("canonical"))
        }
        fixture.getJSONArray("channelLayouts").objects().forEach {
            val layout = it.getString("layout")
            compare(failures, "layout \"$layout\"", "channels", VerifiedTrackFacts.channelsFromLayout(layout), it.intOrNull("channels"))
        }
        fixture.getJSONArray("immersive").objects().forEach {
            val descriptors = it.getJSONArray("descriptors").strings()
            compare(failures, "descriptors $descriptors", "immersive",
                VerifiedTrackFacts.immersiveFromDescriptors(descriptors)?.wire, it.stringOrNull("immersive"))
        }
        fixture.getJSONArray("dolbyVision").objects().forEach {
            val codec = it.getString("codec")
            compare(failures, "codec \"$codec\"", "profile", VerifiedTrackFacts.dolbyVisionProfileFromCodec(codec), it.intOrNull("profile"))
        }
        report(failures)
    }

    @Test fun `readings match the shared fixture`() {
        val failures = mutableListOf<String>()
        fixture().getJSONArray("readings").objects().forEach { entry ->
            val id = entry.getString("id")
            val expect = entry.getJSONObject("expect")
            val facts = VerifiedTrackFacts.fromReading(reading(entry.getJSONObject("reading")), at = 1_000.0)
            val recorded = expect.optBoolean("recorded", true)
            compare(failures, id, "recorded", facts != null, recorded)
            if (recorded) compareFacts(failures, id, facts, expect)
        }
        report(failures)
    }

    @Test fun `merges match the shared fixture`() {
        LastStreamStore.activateAccount("account-a")
        val failures = mutableListOf<String>()
        val key = key("bt:0123456789abcdef0123456789abcdef01234567:1")
        fixture().getJSONArray("merges").objects().forEach { entry ->
            storage.value = null
            val store = store()
            val first = entry.getJSONObject("first")
            val then = entry.getJSONObject("then")
            store.record(reading(first.getJSONObject("reading")), key, at = first.getDouble("at"))
            store.record(reading(then.getJSONObject("reading")), key, at = then.getDouble("at"))
            compareFacts(failures, entry.getString("id"), store.facts(key), entry.getJSONObject("expect"))
        }
        report(failures)
    }

    @Test fun `eviction matches the shared fixture`() {
        LastStreamStore.activateAccount("account-a")
        val eviction = fixture().getJSONObject("eviction")
        val id = eviction.getString("id")
        val capacity = eviction.getInt("capacity")
        val store = store(capacity)
        eviction.getJSONArray("steps").objects().forEach { step ->
            val empty = step.optBoolean("empty", false)
            val recorded = store.record(
                reading(eviction.getJSONObject(if (empty) "empty" else "reading")), key(step.getString("key")),
                at = step.getDouble("at"),
            )
            assertEquals("$id: recorded ${step.getString("key")} at ${step.getDouble("at")}", !empty, recorded)
        }
        val kept = eviction.getJSONArray("kept").strings().sorted()
        assertEquals(id, kept, store.snapshot().keys.sorted())
        assertEquals("$id: kept after a restart", kept, store(capacity).snapshot().keys.sorted())
    }

    @Test fun `saved entries match the shared fixture`() {
        LastStreamStore.activateAccount("account-a")
        val failures = mutableListOf<String>()
        val first = key("bt:0123456789abcdef0123456789abcdef01234567:1")
        val second = key("bt:0123456789abcdef0123456789abcdef01234567:2")
        fixture().getJSONObject("saved").getJSONArray("entries").objects().forEach { entry ->
            val id = "saved: ${entry.getString("id")}"
            storage.value = JSONObject()
                .put("owner", VerifiedTrackFactsStore.ownerTag("account-a"))
                .put("files", JSONObject()
                    .put(first.rawValue, entry.get("json"))
                    .put(second.rawValue, JSONObject("""{"a":[{"l":"en","c":2}],"s":[],"t":1}""")))
                .toString()
            val store = store()
            val expect = entry.optJSONObject("expect")
            if (expect != null) compareFacts(failures, id, store.facts(first), expect)
            else compare(failures, id, "dropped", store.facts(first), null)
            compare(failures, id, "the other entry is kept", store.facts(second)?.audioLanguages, listOf("en"))
        }
        report(failures)
    }

    // ---------------------------------------------------------------- the Android store

    private val sample = VerifiedTrackFacts.Reading(
        audio = listOf(
            VerifiedTrackFacts.Reading.Audio("eng", 6, VerifiedTrackFacts.Immersive.ATMOS),
            VerifiedTrackFacts.Reading.Audio("jpn", 2, null),
        ),
        subtitleLanguages = listOf("eng", "fre"),
        dolbyVisionProfile = 8,
    )
    private val file by lazy { key("bt:0123456789abcdef0123456789abcdef01234567:4") }
    private val other by lazy { key("nzb:d41d8cd98f00b204e9800998ecf8427e") }

    @Test fun `the owner that played reads the facts back, also after a restart`() {
        LastStreamStore.activateAccount("account-a")
        assertTrue(store().record(sample, file, at = 50.0))
        val facts = store().facts(file)
        assertEquals(listOf("en", "ja"), facts?.audioLanguages)
        assertEquals(listOf("en", "fr"), facts?.subtitleLanguages)
        assertEquals(true, facts?.hasAtmos)
        assertEquals(8, facts?.dolbyVisionProfile)
        assertEquals(6, facts?.maxChannels)
        assertNull("another file has no facts", store().facts(other))
        val saved = JSONObject(requireNotNull(storage.value))
        assertEquals("the saved value uses the shared short shape", "atmos",
            saved.getJSONObject("files").getJSONObject(file.rawValue).getJSONArray("a").getJSONObject(0).getString("i"))
    }

    @Test fun `another account does not read the first account's facts, and they are cleared before its first use`() {
        LastStreamStore.activateAccount("account-a")
        val first = store()
        first.record(sample, file, at = 50.0)
        assertNotNull(first.facts(file))

        LastStreamStore.activateAccount("account-b")
        assertNull("the next account does not inherit the facts", store().facts(file))
        assertNull("nor through the store the first account used, from its in-memory view", first.facts(file))
        assertNull("the first account's facts are cleared before the next account's first use", storage.value)

        store().record(sample, other, at = 60.0)
        assertEquals(setOf(other.rawValue), store().snapshot().keys)
        LastStreamStore.activateAccount("account-a")
        assertNull("the first account does not get its facts back", store().facts(file))
        assertNull("and does not read the next account's", store().facts(other))
    }

    @Test fun `a signed-out device and an account do not read each other's facts`() {
        LastStreamStore.activateAccount(null)
        store().record(sample, file, at = 50.0)
        assertNotNull("a signed-out device keeps its own facts", store().facts(file))
        LastStreamStore.activateAccount("account-b")
        assertNull(store().facts(file))
        store().record(sample, other, at = 60.0)
        LastStreamStore.activateAccount(null)
        assertNull(store().facts(other))
    }

    @Test fun `before the session manager confirms an owner, and while it cannot tell, nothing is read or written`() {
        LastStreamStore.activateAccount("account-a")
        store().record(sample, file, at = 50.0)
        val saved = storage.value

        LastStreamStore.resetOwnerForTest()
        val early = store()
        assertNull("a cold start reads nothing before the session is read", early.facts(file))
        assertFalse("and records nothing", early.record(sample, other, at = 60.0))
        assertEquals("nothing is saved or cleared under an owner nobody confirmed", saved, storage.value)

        LastStreamStore.activateAccount(null, confirmed = false)
        assertNull(store().facts(file))
        assertFalse(store().record(sample, other, at = 60.0))
        LastStreamStore.activateAccount("account-a")
        LastStreamStore.ownerUnknown()
        assertNull("an unreadable session is not the account it named before", store().facts(file))
        assertEquals(saved, storage.value)

        LastStreamStore.activateAccount("account-a")
        assertNotNull("the session is read again and names the same account", store().facts(file))
    }

    @Test fun `no account id is saved`() {
        LastStreamStore.activateAccount("5b0e6a4c-account-a")
        store().record(sample, file, at = 50.0)
        val saved = requireNotNull(storage.value)
        assertFalse(saved.contains("5b0e6a4c-account-a"))
        assertTrue(saved.contains(VerifiedTrackFactsStore.ownerTag("5b0e6a4c-account-a")))
    }

    @Test fun `a reading with nothing usable changes nothing`() {
        LastStreamStore.activateAccount("account-a")
        val empty = VerifiedTrackFacts.Reading(subtitleLanguages = listOf("und", ""))
        assertFalse(store().record(empty, file, at = 50.0))
        assertEquals(0, storage.writes)
    }

    @Test fun `a saved value that cannot be read starts an empty store and is replaced by the next reading`() {
        LastStreamStore.activateAccount("account-a")
        storage.value = "not json {{{"
        assertEquals(0, store().snapshot().size)
        store().record(sample, file, at = 60.0)
        assertEquals(60.0, store().facts(file)?.verifiedAt)
    }

    @Test fun `forgetting drops every file's facts, saved and in memory`() {
        LastStreamStore.activateAccount("account-a")
        val facts = store()
        facts.record(sample, file, at = 50.0)
        facts.record(sample, other, at = 60.0)
        facts.forgetAll()
        assertNull(storage.value)
        assertEquals(0, facts.snapshot().size)
        facts.record(sample, other, at = 70.0)
        assertEquals("a reading after the forget starts from an empty store", setOf(other.rawValue), facts.snapshot().keys)
    }

    @Test fun `readings from many threads keep exactly the capacity, the most recently played`() {
        LastStreamStore.activateAccount("account-a")
        val facts = store(capacity = 64)
        val pool = Executors.newFixedThreadPool(8)
        val done = CountDownLatch(200)
        for (index in 0 until 200) {
            pool.execute {
                val key = requireNotNull(VerifiedTrackFacts.FileKey.torrent("fedcba9876543210fedcba9876543210fedcba98", index))
                facts.record(sample, key, at = 1_000.0 + index)
                facts.snapshot().size
                done.countDown()
            }
        }
        assertTrue(done.await(30, TimeUnit.SECONDS))
        pool.shutdown()
        val newest = (136 until 200).map { "bt:fedcba9876543210fedcba9876543210fedcba98:$it" }.toSet()
        assertEquals(newest, facts.snapshot().keys)
        assertEquals("the last save holds the same files", newest, store(capacity = 64).snapshot().keys)
    }

    // ---------------------------------------------------------------- helpers

    private fun key(raw: String): VerifiedTrackFacts.FileKey = requireNotNull(
        if (raw.startsWith("nzb:")) VerifiedTrackFacts.FileKey.nzb(raw.removePrefix("nzb:"))
        else raw.split(':').let { VerifiedTrackFacts.FileKey.torrent(it[1], it[2].toInt()) },
    ) { "no key for $raw" }

    private fun reading(json: JSONObject) = VerifiedTrackFacts.Reading(
        audio = json.getJSONArray("audio").objects().map {
            VerifiedTrackFacts.Reading.Audio(it.stringOrNull("language"), it.intOrNull("channels"), immersive(it.stringOrNull("immersive")))
        },
        subtitleLanguages = json.getJSONArray("subtitles").let { array ->
            (0 until array.length()).map { if (array.isNull(it)) null else array.getString(it) }
        },
        dolbyVisionProfile = json.intOrNull("dolbyVisionProfile"),
    )

    private fun immersive(wire: String?) = VerifiedTrackFacts.Immersive.entries.firstOrNull { it.wire == wire }

    private fun describe(tracks: List<VerifiedTrackFacts.Audio>): List<String> =
        tracks.map { "${it.language ?: "-"}/${it.channels ?: "-"}/${it.immersive?.wire ?: "-"}" }

    private fun compareFacts(failures: MutableList<String>, id: String, facts: VerifiedTrackFacts?, expect: JSONObject) {
        if (facts == null) {
            failures += "FAIL $id: no facts, want facts"
            return
        }
        expect.optJSONArray("audio")?.let { want ->
            val tracks = want.objects().map {
                VerifiedTrackFacts.Audio(it.stringOrNull("language"), it.intOrNull("channels"), immersive(it.stringOrNull("immersive")))
            }
            compare(failures, id, "audio", describe(facts.audio), describe(tracks))
        }
        expect.optJSONArray("subtitleLanguages")?.let { compare(failures, id, "subtitleLanguages", facts.subtitleLanguages, it.strings()) }
        expect.optJSONArray("audioLanguages")?.let {
            compare(failures, id, "audioLanguages", facts.audioLanguages, it.strings())
            compare(failures, id, "maxChannels", facts.maxChannels, expect.intOrNull("maxChannels"))
        }
        if (expect.has("hasAtmos")) compare(failures, id, "hasAtmos", facts.hasAtmos, expect.getBoolean("hasAtmos"))
        if (expect.has("hasDTSX")) compare(failures, id, "hasDTSX", facts.hasDtsX, expect.getBoolean("hasDTSX"))
        compare(failures, id, "dolbyVisionProfile", facts.dolbyVisionProfile, expect.intOrNull("dolbyVisionProfile"))
        if (expect.has("verifiedAt")) compare(failures, id, "verifiedAt", facts.verifiedAt, expect.getDouble("verifiedAt"))
    }

    private fun <T> compare(failures: MutableList<String>, id: String, field: String, got: T, want: T) {
        if (got != want) failures += "FAIL $id $field: got $got want $want"
    }

    private fun report(failures: List<String>) {
        if (failures.isNotEmpty()) fail(failures.joinToString("\n"))
    }

    private fun JSONArray.objects(): List<JSONObject> = (0 until length()).map { getJSONObject(it) }
    private fun JSONArray.strings(): List<String> = (0 until length()).map { getString(it) }
    private fun JSONObject.stringOrNull(key: String): String? = if (has(key) && !isNull(key)) getString(key) else null
    private fun JSONObject.intOrNull(key: String): Int? = if (has(key) && !isNull(key)) getInt(key) else null

    private fun fixture(): JSONObject = JSONObject(fixtureFile().readText())

    private fun fixtureFile(): File = generateSequence(File(requireNotNull(System.getProperty("user.dir")))) { it.parentFile }
        .map { File(it, "test/fixtures/verified-track-facts-v1.json") }
        .firstOrNull(File::isFile) ?: error("Shared verified track facts fixture is unavailable")
}
