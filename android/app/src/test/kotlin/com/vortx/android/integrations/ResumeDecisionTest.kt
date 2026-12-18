package com.vortx.android.integrations

import com.vortx.android.mediaserver.JellyfinProgress
import com.vortx.android.model.PlaybackContext
import com.vortx.android.sync.SessionOwnerSnapshot
import java.time.Instant
import java.util.UUID
import org.junit.Assert.*
import org.junit.Test

class ResumeDecisionTest {
    private val owner = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 7)
    private val profile = UUID.randomUUID().toString()
    private val store = FakeCredentialStore()
    private val vault = NativeProviderVault(store)
    private val tuple = mapOf("traktAccess" to "fixture-id", "traktRefresh" to "fixture-rotation", "traktExpiry" to "3000000000")
    private val record = vault.load(owner).also { it.edit(tuple); vault.commit(owner, it) }
    private val point = Instant.parse("2026-10-30T01:23:00Z")
    private val context = PlaybackContext(PlaybackContext.Owner(profile, true), "tt1234567", "tt1234567", "movie", null, null,
        "Fixture", null, PlaybackContext.Provenance(null, null, false, null, null))
    private val server = JellyfinProgress(false, 1_800_000, point, true)
    private val pause = TraktPersonal.Pause(1_200_000, point, 671825)
    private fun pair(file: String = "a".repeat(64), source: JellyfinProgress = server,
                     remote: TraktPersonal.Pause = pause, view: PlaybackContext = context) =
        ResumeDecision.match(view, file, 7_200_000, source, remote)
    private fun resolve(pair: ResumeDecision = checkNotNull(pair()), change: ResumeDecision.Change? = null,
                        active: Boolean = true) = vault.resumeDecision(owner, record, pair, change) { active }

    @Test fun explicitResolutionSurvivesRestartWithoutSharingHistoryOrEnteringTheSyncDocument() {
        val before = record.encoded()
        val first = checkNotNull(resolve())
        assertNull(first.choice)
        val save = ResumeDecision.Change(first, ResumeDecision.Source.TRAKT)
        assertEquals(ResumeDecision.Source.TRAKT, resolve(change = save)?.choice)
        val slot = store.lastSnapshotKeys.single()
        val value = checkNotNull(store.string(slot))
        for (sensitive in listOf(owner.id, profile, context.contentId, "fixture-id", "fixture-rotation",
                "1200000", "1800000", "671825", point.toString())) {
            assertFalse(sensitive in slot || sensitive in value)
        }
        val cold = NativeProviderVault(store.reopen())
        val current = cold.load(owner)
        assertEquals(before, current.encoded())
        val known = cold.resumeDecision(owner, current, checkNotNull(pair()), null) { true }
        assertEquals(ResumeDecision.Source.TRAKT, known?.choice)
        assertNull(resolve(change = save))
        assertNull(resolve(change = ResumeDecision.Change(checkNotNull(known), null))!!.choice)
        assertNull(resolve()!!.choice)
    }

    @Test fun ownerCredentialCutAndBothPauseObservationsMustMatch() {
        val original = checkNotNull(resolve())
        val saved = checkNotNull(resolve(change = ResumeDecision.Change(original, ResumeDecision.Source.JELLYFIN)))
        assertEquals(ResumeDecision.Source.JELLYFIN, saved.choice)
        val changed = listOf(pair("b".repeat(64)), pair(source = JellyfinProgress(false, 1_700_000, point, true)),
            pair(source = JellyfinProgress(false, 1_800_000, point.plusSeconds(1), true)),
            pair(remote = TraktPersonal.Pause(1_200_000, point, 925084)),
            pair(remote = TraktPersonal.Pause(1_200_000, point.plusSeconds(2), 671825)),
            pair(remote = TraktPersonal.Pause(1_100_000, point, 671825)),
            pair(view = context.copy(contentId = "tmdb:10", videoId = "tmdb:10")),
            pair(view = context.copy(owner = PlaybackContext.Owner(UUID.randomUUID().toString(), true))))
        for (other in changed) {
            assertNull(checkNotNull(resolve(checkNotNull(other))).choice)
            assertNull(resolve(other, ResumeDecision.Change(saved, null)))
        }
        assertNull(resolve(active = false))
        assertNull(resolve(change = ResumeDecision.Change(saved, null), active = false))
        assertEquals(saved.choice, resolve()?.choice)
        record.edit(tuple)
        vault.commit(owner, record)
        assertNull(checkNotNull(resolve()).choice)
        assertNull(resolve(change = ResumeDecision.Change(saved, null)))
    }

    @Test fun anExpiredOrIncompleteConnectionCannotSaveOrSuggestAnything() {
        val first = checkNotNull(resolve())
        assertNull(vault.resumeDecision(SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 8), record, checkNotNull(pair()), null) { true })
        val now = System.currentTimeMillis() / 1000L
        record.edit(tuple + ("traktExpiry" to (now + 30).toString()), mapOf("traktCreated" to (now - 900).toString()))
        vault.commit(owner, record)
        assertNull(resolve())
        record.edit(tuple + ("traktExpiry" to "1000000000"))
        vault.commit(owner, record)
        assertNull(resolve())
        assertNull(resolve(change = ResumeDecision.Change(first, ResumeDecision.Source.TRAKT)))
        val other = SessionOwnerSnapshot.Account(UUID.randomUUID().toString(), 8)
        assertNull(vault.resumeDecision(other, vault.load(other), checkNotNull(pair()), null) { true })
    }

    @Test fun aTokenThatExpiresDuringTheStoreReadCannotPublishOrWrite() {
        val first = checkNotNull(resolve())
        val ask = ResumeDecision.Change(first, ResumeDecision.Source.TRAKT)
        val before = store.snapshotCalls
        fun time() = if (store.snapshotCalls > before) 3000000000L else 2999999999L
        assertNull(vault.resumeDecision(owner, record, checkNotNull(pair()), ask, ::time) { true })
        assertNull(resolve()!!.choice)
        val saved = checkNotNull(resolve(change = ask))
        val reads = store.snapshotCalls
        assertNull(vault.resumeDecision(owner, record, checkNotNull(pair()), null,
            { if (store.snapshotCalls > reads) 3000000000L else 2999999999L }) { true })
        assertEquals(saved.choice, resolve()?.choice)
    }

    @Test fun duplicateTraktRecordIDsAcrossTitlesCanOnlyGiveAOneTimeEstimate() {
        val read = checkNotNull(TraktPersonal.title(com.vortx.android.model.MediaType.MOVIE, context.contentId))
        val request = checkNotNull(read.playback(null, null, 7_200_000L))
        val row = """{"id":841,"type":"movie","movie":{"ids":{"imdb":"tt1234567"}},"progress":20,"paused_at":"2024-01-01T00:00:00Z"}"""
        val other = row.replace("tt1234567", "tt7654321")
        val result = request.read(200, "[$row,$other]") as TraktPersonal.Pause
        assertEquals(1_440_000L, result.positionMs)
        assertNull(result.playbackId)
        assertNull(pair(remote = result))
    }

    @Test fun incompleteOrCorruptEvidenceNeverPicksAWinner() {
        assertNull(pair(source = JellyfinProgress(true, 1_800_000, point, true)))
        assertNull(pair(source = JellyfinProgress(false, 1_800_000, null, true)))
        assertNull(pair(source = JellyfinProgress(false, 1_800_000, point, false)))
        assertNull(pair(remote = TraktPersonal.Pause(1_200_000, point)))
        assertNull(pair(view = context.copy(owner = PlaybackContext.Owner(profile, false))))
        val initial = checkNotNull(resolve())
        val choice = ResumeDecision.Change(initial, ResumeDecision.Source.JELLYFIN)
        store.persistentAvailable = false
        assertNull(resolve(change = choice))
        store.persistentAvailable = true
        store.rejectWrites = true
        assertNull(resolve(change = choice))
        store.rejectWrites = false
        val slot = store.lastSnapshotKeys.single()
        store.set(slot, "invalid")
        assertNull(resolve())
        assertNull(resolve(change = choice))
        assertEquals("invalid", store.string(slot))
    }
}
