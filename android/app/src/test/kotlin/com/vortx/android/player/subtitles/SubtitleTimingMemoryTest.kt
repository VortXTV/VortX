package com.vortx.android.player.subtitles

import android.content.SharedPreferences
import com.vortx.android.backup.SettingsBackup
import com.vortx.android.player.mutateSubtitleOffsetJson
import com.vortx.android.sync.NativeSettingsFence
import com.vortx.android.sync.SessionOwnerSnapshot
import java.io.File
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The device-local hand timing memory (design 5.9): one value per profile under the contract prefix, a record
 * per subtitle file, the explicit zero kept, eviction by age, malformed data read as empty, legacy delays
 * adopted once per title, and the purge at account changes and at profile deletion.
 */
class SubtitleTimingMemoryTest {
    private var clock = 1_765_400_000.0
    private val content = "imdb:tt0000001:1:2"
    private val addonA = requireNotNull(SubtitleTimingMemory.addonSubtitleKey("https://subs.example.invalid/a.srt?token=one"))
    private val addonB = requireNotNull(SubtitleTimingMemory.addonSubtitleKey("https://subs.example.invalid/a.srt?token=two"))
    private val keyA = requireNotNull(SubtitleTimingMemory.timingKey(content, addonA))
    private val keyB = requireNotNull(SubtitleTimingMemory.timingKey(content, addonB))

    /** The owner every memory here reads and writes for, unless a test passes a follower of its own. */
    private val owner = SessionOwnerSnapshot.Account("account-a", 0)
    private val ownerTag = requireNotNull(SubtitleTimingMemory.ownerTag(owner))

    /** A follower that has seen [publication], as the first publication of a launch leaves it. */
    private fun followerOf(publication: SessionOwnerSnapshot) =
        SubtitleTimingAccountFollower().also { it.follow(MemoryPreferences(), publication, publication) }

    private fun memory(
        prefs: SharedPreferences,
        profile: String = "profile-a",
        follower: SubtitleTimingAccountFollower = followerOf(owner),
    ) = SubtitleTimingMemory(prefs, profile, { clock }, follower)

    private fun hand(tenths: Long, folded: Boolean = false) =
        SubtitleTimingRecord(tenths, SubtitleTimingBaseKind.NONE, null, 0L, folded)

    @Test fun roundTripKeepsEveryContractFieldUnderTheProfileKey() {
        val prefs = MemoryPreferences()
        val ratio = SubtitleTimingRecord(-7L, SubtitleTimingBaseKind.RATIO, SubtitleFrameRatio.R25_23976.id, 0L, false)
        val automatic = SubtitleTimingRecord(13L, SubtitleTimingBaseKind.AUTOMATIC, null, 1_520L, false)
        val folded = SubtitleTimingRecord(1_200L, SubtitleTimingBaseKind.NONE, null, -2_000L, true)
        val store = memory(prefs)
        assertTrue(store.save(keyA, ratio))
        assertTrue(store.save(keyB, automatic))
        val keyC = requireNotNull(SubtitleTimingMemory.timingKey(content, SubtitleTimingMemory.poolSubtitleKey("pool-7")))
        assertTrue(store.save(keyC, folded))
        assertEquals(ratio, store.record(keyA))
        assertEquals(automatic, store.record(keyB))
        assertEquals(folded, memory(prefs).record(keyC))

        val storageKey = SubtitleTimingContract.MEMORY_KEY_PREFIX + "profile-a"
        assertEquals(storageKey, SubtitleTimingMemory.storageKey("profile-a"))
        assertEquals(setOf(storageKey), prefs.values.keys)
        val contract = JSONObject(SubtitleTimingFixtures.file("subtitle-timing-contract.json").readText())
            .getJSONObject("persistence")
        assertEquals(contract.getString("nativeKeyPrefix"), SubtitleTimingContract.MEMORY_KEY_PREFIX)
        val fields = contract.getJSONArray("recordFields").let { list -> (0 until list.length()).map(list::getString) }
        val row = JSONObject(prefs.values.getValue(storageKey) as String).getJSONObject("records").getJSONObject(keyA)
        assertEquals(fields.toSet(), row.keys().asSequence().toSet())
        assertEquals(-0.7, row.getDouble("handSeconds"), 1e-9)
        assertEquals("ratio", row.getString("baseKind"))
        assertEquals("r25_23976", row.getString("ratioId"))
        assertEquals(clock, row.getDouble("updated"), 1e-9)
        assertFalse("device-local on every app", SettingsBackup.isSyncable(storageKey))
    }

    @Test fun explicitOriginalTimingIsKeptAndNullForgets() {
        val prefs = MemoryPreferences()
        val store = memory(prefs)
        assertTrue(store.save(keyA, hand(0L)))
        assertEquals(hand(0L), store.record(keyA))
        assertTrue(store.save(keyA, null))
        assertNull(store.record(keyA))
        val writes = prefs.writes
        assertTrue("forgetting nothing writes nothing", store.save(keyB, null))
        assertEquals(writes, prefs.writes)
    }

    @Test fun reopeningARenamedSamiKeepsEachClassTimingInItsOwnProfile() {
        val prefs = MemoryPreferences()
        val bytes = "<sami><body><sync start=0><p class=EN>Hello<p class=ENSDH>Hello</body></sami>".toByteArray()
        fun keys(name: String) = (ViewerSubtitleFile.load(bytes, name) as ViewerSubtitleFile.Result.Choices)
            .tracks.map { requireNotNull(SubtitleTimingMemory.timingKey(content, it.subtitleKey)) }
        val store = memory(prefs)
        val original = keys("private-name.smi")
        assertTrue(store.save(original.first(), hand(11L)))
        assertTrue(store.save(original.last(), hand(-8L)))
        val reopened = memory(prefs)
        val renamed = keys("other-name.SAMI")
        assertEquals(hand(11L), reopened.record(renamed.first()))
        assertEquals(hand(-8L), reopened.record(renamed.last()))
        assertNull(memory(prefs, profile = "other").record(renamed.first()))
        val saved = prefs.values.values.single() as String
        for (privateText in listOf("private-name", "ENSDH", "Hello")) assertFalse(privateText in saved)
    }

    @Test fun twoFilesOfOneReleaseNeverReadEachOthersRecord() {
        val prefs = MemoryPreferences()
        val store = memory(prefs)
        assertNotEquals(addonA, addonB)
        assertNotEquals(keyA, keyB)
        assertTrue(store.save(keyA, hand(20L)))
        assertNull(store.record(keyB))
        assertTrue(store.save(keyB, hand(7L)))
        assertEquals(hand(20L), store.record(keyA))
        assertEquals(hand(7L), store.record(keyB))
        assertFalse("the add-on address is never stored", (prefs.values.values.single() as String).contains("subs.example"))

        assertTrue(addonA.startsWith(SubtitleTimingContract.SUBTITLE_KEY_ADDON))
        assertEquals("pool:42", SubtitleTimingMemory.poolSubtitleKey("42"))
        val bytes = "1\n00:00:01,000 --> 00:00:02,000\nHi\n".toByteArray()
        val file = requireNotNull(SubtitleTimingMemory.fileSubtitleKey(bytes))
        assertTrue(file.startsWith(SubtitleTimingContract.SUBTITLE_KEY_FILE))
        assertEquals(file, SubtitleTimingMemory.fileSubtitleKey(bytes.copyOf()))
        assertNotEquals(file, SubtitleTimingMemory.fileSubtitleKey(bytes + 0x0A))
        val embedded = SubtitleTimingMemory.embeddedSubtitleKey("ENG", "Full")
        assertTrue(embedded.startsWith(SubtitleTimingContract.SUBTITLE_KEY_EMBEDDED))
        assertEquals(embedded, SubtitleTimingMemory.embeddedSubtitleKey("eng", "Full"))
        assertNotEquals(embedded, SubtitleTimingMemory.embeddedSubtitleKey("eng", "Signs"))
        assertNotEquals(embedded, SubtitleTimingMemory.embeddedSubtitleKey("fre", "Full"))
        assertNotEquals(
            SubtitleTimingMemory.timingKey(content, addonA),
            SubtitleTimingMemory.timingKey("imdb:tt0000001:1:3", addonA),
        )
        assertNotEquals(
            SubtitleTimingMemory.timingKey(content, addonA, release = "Show.S01E02.1080p.WEB"),
            SubtitleTimingMemory.timingKey(content, addonA, release = "Show.S01E02.720p.HDTV"),
        )
    }

    @Test fun keysAndProfilesThatCannotBeScopedAreInert() {
        assertNull(SubtitleTimingMemory.timingKey(null, addonA))
        assertNull(SubtitleTimingMemory.timingKey(" ", addonA))
        assertNull(SubtitleTimingMemory.timingKey(content, null))
        assertNull("a subtitle key needs a contract prefix", SubtitleTimingMemory.timingKey(content, "https://x.invalid/a.srt"))
        assertNull(SubtitleTimingMemory.timingKey("imdb:tt1|x", addonA))
        assertNull(SubtitleTimingMemory.addonSubtitleKey(" "))
        assertNull(SubtitleTimingMemory.poolSubtitleKey(""))
        assertNull(SubtitleTimingMemory.fileSubtitleKey(ByteArray(0)))

        val prefs = MemoryPreferences()
        val inert = memory(prefs, profile = " ")
        assertFalse(inert.save(keyA, hand(5L)))
        assertNull(inert.record(keyA))
        assertNull(inert.adoptLegacy(content, keyA))
        assertFalse(memory(prefs).save("", hand(5L)))
        assertFalse("past the hand bound", memory(prefs).save(keyA, hand(1_201L)))
        assertEquals(0, prefs.writes)
    }

    @Test fun profilesAreSeparateAndASwitchRemovesNothing() {
        val prefs = MemoryPreferences()
        assertTrue(memory(prefs, "profile-a").save(keyA, hand(15L)))
        val before = prefs.values.toMap()
        val other = memory(prefs, "profile-b")
        assertNull(other.record(keyA))
        assertEquals("switching profile changes nothing", before, prefs.values.toMap())
        assertTrue(other.save(keyA, hand(-3L)))
        assertEquals(hand(15L), memory(prefs, "profile-a").record(keyA))
        assertEquals(hand(-3L), memory(prefs, "profile-b").record(keyA))
    }

    @Test fun evictsTheOldestPastSixHundredAndNeverTheOneJustSaved() {
        val prefs = MemoryPreferences()
        val store = memory(prefs)
        val keys = (0 until SubtitleTimingContract.MEMORY_MAX_ENTRIES).map { index ->
            requireNotNull(SubtitleTimingMemory.timingKey(content, SubtitleTimingMemory.poolSubtitleKey("id-$index")))
        }
        keys.forEachIndexed { index, key ->
            clock = 1_000.0 + index
            assertTrue(store.save(key, hand(index % 1_200L)))
        }
        clock = 900.0 // a clock that went backwards must not evict the record just saved
        assertTrue(store.save(keyA, hand(11L)))
        assertEquals(hand(11L), store.record(keyA))
        assertNull("the oldest goes first", store.record(keys[0]))
        assertNotNull(store.record(keys[1]))
        clock = 5_000.0
        assertTrue("re-saving an existing key evicts nothing", store.save(keys[1], hand(3L)))
        assertNotNull(store.record(keys[2]))
        val records = JSONObject(prefs.values.getValue(SubtitleTimingMemory.storageKey("profile-a")) as String)
            .getJSONObject("records")
        assertEquals(SubtitleTimingContract.MEMORY_MAX_ENTRIES, records.length())
    }

    @Test fun malformedStoreReadsAsEmptyAndBadRowsDropOneByOne() {
        val storageKey = SubtitleTimingMemory.storageKey("profile-a")
        for (raw in listOf("not json", "[]", "{\"records\":7}", "{\"records\":[]}")) {
            val prefs = MemoryPreferences(mutableMapOf(storageKey to raw))
            val store = memory(prefs)
            assertNull(raw, store.record(keyA))
            assertNull(raw, store.adoptLegacy(content, keyA))
            assertTrue(raw, store.save(keyA, hand(4L)))
            assertEquals(raw, hand(4L), store.record(keyA))
        }
        val good = """{"handSeconds":1.5,"baseKind":"none","baseShiftMs":0,"folded":false,"updated":10}"""
        val rows = mapOf(
            "good" to good,
            "kind" to """{"handSeconds":1.5,"baseKind":"sideways","baseShiftMs":0,"folded":false,"updated":10}""",
            "folded" to """{"handSeconds":1.5,"baseKind":"none","baseShiftMs":0,"updated":10}""",
            "hand" to """{"handSeconds":"1.5","baseKind":"none","baseShiftMs":0,"folded":false,"updated":10}""",
            "far" to """{"handSeconds":120.1,"baseKind":"none","baseShiftMs":0,"folded":false,"updated":10}""",
            "huge" to """{"handSeconds":-1e300,"baseKind":"none","baseShiftMs":0,"folded":false,"updated":10}""",
            "shift" to """{"handSeconds":1.5,"baseKind":"none","baseShiftMs":0.5,"folded":false,"updated":10}""",
            "ratio" to """{"handSeconds":1.5,"baseKind":"ratio","ratioId":7,"baseShiftMs":0,"folded":false,"updated":10}""",
            "clock" to """{"handSeconds":1.5,"baseKind":"none","baseShiftMs":0,"folded":false}""",
            "row" to "3",
        )
        val raw = "{\"owner\":\"$ownerTag\",\"records\":{" + rows.entries.joinToString(",") { (key, value) -> "\"$key\":$value" } +
            "},\"adopted\":[\"$content\",4]}"
        val store = memory(MemoryPreferences(mutableMapOf(
            storageKey to raw,
            SubtitleTimingContract.LEGACY_MEMORY_KEY to mutateSubtitleOffsetJson(null, content, 1.5, updated = 1.0),
        )))
        assertEquals(hand(15L), store.record("good"))
        (rows.keys - "good").forEach { assertNull(it, store.record(it)) }
        assertNull("the adoption marker survives with the good row", store.adoptLegacy(content, keyB))
        val unknownRatio = """{"owner":"$ownerTag","records":{"r":{"handSeconds":0.3,"baseKind":"ratio","ratioId":"r99_1","baseShiftMs":0,"folded":false,"updated":1}}}"""
        assertEquals("an unknown ratio is kept for the machine to refuse",
            "r99_1", memory(MemoryPreferences(mutableMapOf(storageKey to unknownRatio))).record("r")?.ratioId)
    }

    @Test fun legacyDelayIsAdoptedOncePerTitleAndTheOldEntryStays() {
        val legacy = mutateSubtitleOffsetJson(null, content, 1.5, updated = 1.0)
        val prefs = MemoryPreferences(mutableMapOf(SubtitleTimingContract.LEGACY_MEMORY_KEY to legacy))
        val store = memory(prefs)
        val adopted = store.adoptLegacy(content, keyA)
        assertEquals(hand(15L), adopted)
        assertEquals(adopted, store.record(keyA))
        assertNull("no second subtitle adopts it", store.adoptLegacy(content, keyB))
        assertNull(store.record(keyB))
        assertNull("the first subtitle does not adopt twice", store.adoptLegacy(content, keyA))
        assertEquals("read, never written, never removed", legacy, prefs.values[SubtitleTimingContract.LEGACY_MEMORY_KEY])
        assertEquals("each profile adopts once for itself", hand(15L), memory(prefs, "profile-b").adoptLegacy(content, keyB))

        val writes = prefs.writes
        assertNull("nothing saved for the title", store.adoptLegacy("imdb:tt0000009", keyA))
        assertEquals("no marker without a value", writes, prefs.writes)
        assertTrue(store.save(keyB, hand(2L)))
        val other = mutateSubtitleOffsetJson(legacy, "imdb:tt0000003", -0.4, updated = 2.0)
        prefs.values[SubtitleTimingContract.LEGACY_MEMORY_KEY] = other
        val keyOther = requireNotNull(SubtitleTimingMemory.timingKey("imdb:tt0000003", addonB))
        assertTrue(store.save(keyOther, hand(9L)))
        assertNull("a subtitle with its own record keeps it", store.adoptLegacy("imdb:tt0000003", keyOther))
        assertEquals(hand(9L), store.record(keyOther))
    }

    @Test fun anAdoptedDelayShowsYourTimingWithTheBackRowOnTheFirstFrame() {
        val prefs = MemoryPreferences(mutableMapOf(
            SubtitleTimingContract.LEGACY_MEMORY_KEY to mutateSubtitleOffsetJson(null, content, -2.3, updated = 1.0),
        ))
        val adopted = requireNotNull(memory(prefs).adoptLegacy(content, keyA))
        val machine = SubtitleTimingMachine(context = SubtitleTimingContext(
            settingOn = true, communityGate = true, playerCanCheck = true, delayAvailable = true,
        ))
        val effects = machine.apply(SubtitleTimingEvent.Mount(keyA, SubtitleKind.ADDON, eligible = true, record = adopted))
        assertTrue(machine.state is SubtitleTimingState.Hand)
        assertEquals(SubtitleTimingStatus.ST_HAND, machine.status.entry)
        assertEquals("Your timing: -2.3 s", machine.statusText())
        assertEquals(SubtitleTimingRow.R_BACK_AUTO,
            machine.rows(settingOn = true, delayAvailable = true, externalActive = true).first())
        assertTrue(effects.none { it is SubtitleTimingEffect.StartAttempt })
        assertTrue(effects.contains(SubtitleTimingEffect.ApplyDelay(-2_300L)))
    }

    @Test fun purgeAllForgetsEveryProfileAndNothingElse() {
        val prefs = MemoryPreferences()
        memory(prefs, "profile-a").save(keyA, hand(5L))
        memory(prefs, "profile-b").save(keyA, hand(6L))
        prefs.values[SubtitleTimingContract.LEGACY_MEMORY_KEY] = mutateSubtitleOffsetJson(null, content, 1.0, 1.0)
        prefs.values["stremiox.tracks.subLang"] = "en"
        prefs.values["vortx.subtitleTimingOther"] = "kept"
        assertTrue(SubtitleTimingMemory.purgeAll(prefs))
        assertEquals(setOf(SubtitleTimingContract.LEGACY_MEMORY_KEY, "stremiox.tracks.subLang", "vortx.subtitleTimingOther"),
            prefs.values.keys)
        val writes = prefs.writes
        assertTrue(SubtitleTimingMemory.purgeAll(prefs))
        assertEquals("nothing left to forget writes nothing", writes, prefs.writes)
    }

    @Test fun profileDeletionForgetsThatProfileOnly() {
        val prefs = MemoryPreferences()
        memory(prefs, "1").save(keyA, hand(5L))
        memory(prefs, "12").save(keyA, hand(6L))
        assertTrue(SubtitleTimingMemory.purgeProfile(prefs, "1"))
        assertNull(memory(prefs, "1").record(keyA))
        assertEquals("a profile id that starts the same is another profile", hand(6L), memory(prefs, "12").record(keyA))
        val writes = prefs.writes
        assertTrue(SubtitleTimingMemory.purgeProfile(prefs, "1"))
        assertEquals(writes, prefs.writes)
    }

    @Test fun accountChangesForgetAndTheSameAccountKeepsIt() {
        val prefs = MemoryPreferences()
        val follower = SubtitleTimingAccountFollower()
        fun seeded() { memory(prefs).save(keyA, hand(5L)) }
        fun kept() = memory(prefs).record(keyA) != null
        val a1 = SessionOwnerSnapshot.Account("account-a", 1)
        val a2 = SessionOwnerSnapshot.Account("account-a", 2)
        val b = SessionOwnerSnapshot.Account("account-b", 3)
        val c = SessionOwnerSnapshot.Account("account-c", 4)
        val out = SessionOwnerSnapshot.SignedOutLocal(5)
        val unknown = SessionOwnerSnapshot.UnknownOrUnavailable(6)

        seeded()
        assertTrue(follower.follow(prefs, a1, a2))
        assertTrue("the same account signing in again keeps its timing", kept())
        assertTrue(follower.follow(prefs, a2, out))
        assertFalse("sign-out forgets it", kept())
        seeded()
        assertTrue(follower.follow(prefs, out, b))
        assertFalse("an account adopting a signed-out device forgets what was left there", kept())
        seeded()
        assertTrue(follower.follow(prefs, b, unknown))
        assertTrue(follower.follow(prefs, unknown, b))
        assertTrue("an unreadable session in between is not a change", kept())
        assertTrue(follower.follow(prefs, b, unknown))
        assertTrue(follower.follow(prefs, unknown, c))
        assertFalse("another account after an unreadable session still forgets it", kept())

        val fresh = SubtitleTimingAccountFollower()
        seeded()
        assertTrue(fresh.follow(prefs, a1, a1))
        assertTrue("the first publication after a launch is not a change", kept())
        assertTrue(fresh.follow(prefs, a1, b))
        assertFalse(kept())
    }

    @Test fun nothingToForgetWritesNothingSoAFreshDeviceCanStillRestore() {
        val prefs = MemoryPreferences(mutableMapOf("stremiox.tracks.subLang" to "en"))
        val follower = SubtitleTimingAccountFollower()
        assertTrue(follower.follow(prefs, SessionOwnerSnapshot.SignedOutLocal(1), SessionOwnerSnapshot.Account("a", 2)))
        assertTrue(follower.follow(prefs, SessionOwnerSnapshot.Account("a", 2), SessionOwnerSnapshot.SignedOutLocal(3)))
        assertEquals(0, prefs.writes)
    }

    @Test fun aRefusedWriteChangesNothingAndThePurgeIsRetried() {
        val prefs = MemoryPreferences()
        val store = memory(prefs)
        assertTrue(store.save(keyA, hand(5L)))
        prefs.values[SubtitleTimingContract.LEGACY_MEMORY_KEY] = mutateSubtitleOffsetJson(null, "imdb:tt0000002", 1.0, 1.0)
        val keyLegacy = requireNotNull(SubtitleTimingMemory.timingKey("imdb:tt0000002", addonA))
        prefs.busy = true
        assertFalse(store.save(keyB, hand(1L)))
        assertNull("not adopted unless the marker is kept", store.adoptLegacy("imdb:tt0000002", keyLegacy))
        assertFalse(SubtitleTimingMemory.purgeProfile(prefs, "profile-a"))
        assertFalse(SubtitleTimingMemory.purgeAll(prefs))
        val follower = SubtitleTimingAccountFollower()
        val a = SessionOwnerSnapshot.Account("a", 1)
        val out = SessionOwnerSnapshot.SignedOutLocal(2)
        assertFalse(follower.follow(prefs, a, out))
        assertEquals(hand(5L), store.record(keyA))
        prefs.busy = false
        assertTrue("the next publication of the same owner retries", follower.follow(prefs, out, out))
        assertNull(store.record(keyA))
        assertEquals(hand(10L), store.adoptLegacy("imdb:tt0000002", keyLegacy))
    }

    @Test fun aPurgeWhoseCommitFailsIsRetriedAtTheNextPublicationAndNothingIsReadMeanwhile() {
        val prefs = MemoryPreferences()
        val a = SessionOwnerSnapshot.Account("account-a", 1)
        val b = SessionOwnerSnapshot.Account("account-b", 2)
        val follower = followerOf(a)
        val store = memory(prefs, follower = follower)
        assertTrue(store.save(keyA, hand(5L)))
        val storageKey = SubtitleTimingMemory.storageKey("profile-a")
        val left = prefs.values.getValue(storageKey)

        // The settings file cannot be written (a failed commit): account a's timing is still stored.
        prefs.failCommits = true
        assertFalse("a commit that failed is not a purge", follower.follow(prefs, a, b))
        assertEquals(left, prefs.values[storageKey])
        assertNull("account b never reads account a's timing", store.record(keyA))
        assertFalse("nor saves beside it", store.save(keyB, hand(1L)))
        assertFalse("the next publication retries, and fails again", follower.follow(prefs, b, b))
        assertNull(store.record(keyA))

        prefs.failCommits = false
        assertTrue("the next publication retries", follower.follow(prefs, b, b))
        assertFalse(prefs.values.containsKey(storageKey))
        assertTrue("account b's own timing is saved and read", store.save(keyB, hand(2L)))
        assertEquals(hand(2L), store.record(keyB))
        assertNull(store.record(keyA))
    }

    @Test fun aPurgeStillOwedAtTheNextLaunchRunsAtItsFirstPublicationAndNothingIsReadBefore() {
        val prefs = MemoryPreferences()
        val a = SessionOwnerSnapshot.Account("account-a", 1)
        val b = SessionOwnerSnapshot.Account("account-b", 2)
        val previous = followerOf(a)
        assertTrue(memory(prefs, follower = previous).save(keyA, hand(5L)))
        prefs.failCommits = true
        assertFalse(previous.follow(prefs, a, b))

        // The next launch: nothing in memory remembers account a, but its timing says whose it is.
        val launched = SubtitleTimingAccountFollower()
        val store = memory(prefs, follower = launched)
        assertNull("nothing is read before the first publication of a launch", store.record(keyA))
        assertFalse("nor saved", store.save(keyB, hand(1L)))
        assertFalse(launched.follow(prefs, b, b))
        assertNull("account b never reads account a's timing", store.record(keyA))
        prefs.failCommits = false
        assertTrue("the first publication that can write purges it", launched.follow(prefs, b, b))
        assertFalse(prefs.values.keys.any { it.startsWith(SubtitleTimingContract.MEMORY_KEY_PREFIX) })
        assertTrue(store.save(keyB, hand(2L)))
        assertEquals(hand(2L), store.record(keyB))

        // A later launch of the same account keeps it; another account's first publication forgets it.
        val same = SubtitleTimingAccountFollower()
        assertTrue(same.follow(prefs, b, b))
        assertEquals(hand(2L), memory(prefs, follower = same).record(keyB))
        val other = SubtitleTimingAccountFollower()
        assertTrue(other.follow(prefs, a, a))
        assertFalse(prefs.values.keys.any { it.startsWith(SubtitleTimingContract.MEMORY_KEY_PREFIX) })
        assertNull(memory(prefs, follower = other).record(keyB))
    }

    @Test fun accountAndProfileChangesReachThePurge() {
        val manager = source("sync/VortXSyncManager.kt")
            .substringAfter("private fun publishSessionUiState(state: SessionUiState): SessionOwnerSnapshot {")
            .substringBefore("\n    }\n")
        val follow = manager.indexOf(
            "SubtitleTimingMemory.followAccount(settingsPrefs, _sessionOwnerPresentation.value, owner)")
        assertTrue("every owner publication passes the purge", follow >= 0)
        assertTrue("before the new owner is published", follow < manager.indexOf("_sessionOwnerPresentation.value = owner"))
        val remove = source("profile/ProfileStore.kt")
            .substringAfter("fun remove(profile: UserProfile): SwitchOutcome? = withDirectProfileWrite {")
            .substringBefore("SwitchOutcome.SameAccount")
        val purge = remove.indexOf("SubtitleTimingMemory.purgeProfile(prefs, profile.id)")
        assertTrue("profile deletion forgets that profile", purge >= 0)
        assertTrue("only after the deletion was acknowledged", remove.indexOf("applyNativeProjection(") in 0 until purge)
    }

    private fun source(path: String): String = listOf("src/main/kotlin", "app/src/main/kotlin", "android/app/src/main/kotlin")
        .map { File(it, "com/vortx/android/$path") }
        .firstOrNull(File::isFile)?.readText() ?: error("Could not locate $path from ${File(".").absolutePath}")
}

/**
 * In-memory preferences that count terminal writes and can refuse them as an account Restore does, or fail them as
 * a settings file that cannot be written does: [values] is then what the next launch reads.
 */
private class MemoryPreferences(initial: Map<String, Any?> = emptyMap()) : SharedPreferences {
    val values: MutableMap<String, Any?> = initial.toMutableMap()
    var writes = 0
    var busy = false
    var failCommits = false

    override fun getAll(): MutableMap<String, *> = values.toMutableMap()
    override fun getString(key: String?, defValue: String?): String? = values[key] as? String ?: defValue
    @Suppress("UNCHECKED_CAST")
    override fun getStringSet(key: String?, defValues: MutableSet<String>?): MutableSet<String>? =
        (values[key] as? Set<String>)?.toMutableSet() ?: defValues
    override fun getInt(key: String?, defValue: Int): Int = values[key] as? Int ?: defValue
    override fun getLong(key: String?, defValue: Long): Long = values[key] as? Long ?: defValue
    override fun getFloat(key: String?, defValue: Float): Float = values[key] as? Float ?: defValue
    override fun getBoolean(key: String?, defValue: Boolean): Boolean = values[key] as? Boolean ?: defValue
    override fun contains(key: String?): Boolean = values.containsKey(key)
    override fun edit(): SharedPreferences.Editor = MemoryPreferencesEditor()
    override fun registerOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) = Unit
    override fun unregisterOnSharedPreferenceChangeListener(listener: SharedPreferences.OnSharedPreferenceChangeListener?) = Unit

    private inner class MemoryPreferencesEditor : SharedPreferences.Editor {
        private val updates = linkedMapOf<String, Any?>()
        private val removals = linkedSetOf<String>()
        private var clearAll = false
        override fun putString(key: String, value: String?) = apply { updates[key] = value }
        override fun putStringSet(key: String, values: MutableSet<String>?) = apply { updates[key] = values?.toSet() }
        override fun putInt(key: String, value: Int) = apply { updates[key] = value }
        override fun putLong(key: String, value: Long) = apply { updates[key] = value }
        override fun putFloat(key: String, value: Float) = apply { updates[key] = value }
        override fun putBoolean(key: String, value: Boolean) = apply { updates[key] = value }
        override fun remove(key: String) = apply { removals += key }
        override fun clear() = apply { clearAll = true }
        override fun commit(): Boolean {
            if (busy) throw NativeSettingsFence.RestoreFlatSettingsBusy()
            if (failCommits) return false
            writes += 1
            if (clearAll) values.clear()
            removals.forEach(values::remove)
            updates.forEach { (key, value) -> if (value == null) values.remove(key) else values[key] = value }
            return true
        }
        override fun apply() { commit() }
    }
}
