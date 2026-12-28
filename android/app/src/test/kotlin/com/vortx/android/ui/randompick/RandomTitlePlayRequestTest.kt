package com.vortx.android.ui.randompick

import com.vortx.android.data.ContinueWatchingOwner
import com.vortx.android.model.MediaType
import com.vortx.android.profile.UserProfile
import java.io.File
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RandomTitlePlayRequestTest {
    private val profile = UserProfile(id = "profile-a", name = "Viewer", avatar = "ember", pin = "hashed-pin")
    private val owner = ContinueWatchingOwner("profile-a", "slot-a", "principal-a", true, 7L)
    private val request = RandomTitlePlayRequest(MediaType.SERIES, "tt123", owner, profile, 5L)

    private fun accepts(
        value: RandomTitlePlayRequest = request,
        currentOwner: ContinueWatchingOwner = owner,
        currentProfile: UserProfile? = profile,
        needsPicker: Boolean = false,
        type: MediaType? = MediaType.SERIES,
        id: String? = "tt123",
        generation: Long = 5L,
    ) = value.isCurrent(currentOwner, currentProfile, needsPicker, type, id, generation)

    @Test fun delayedPlayNeverRebindsAnOldGestureAfterOwnerOrCredentialChanges() {
        var ownerGeneration = 7L
        var revision = 10L
        fun gesture(): () -> Boolean {
            val capturedOwner = ownerGeneration
            val capturedRevision = revision
            return { ownerGeneration == capturedOwner && revision == capturedRevision }
        }
        assertTrue(request.providerGesture == null)
        for (random in listOf(true, false)) {
            val pending = request.copy(randomPlay = random, providerGesture = gesture())
            val consumed = pending.copy(consumed = true)
            assertTrue(pending.sameIntent(consumed))
            assertFalse(pending.sameIntent(consumed.copy(providerGesture = gesture())))
            val permit = requireNotNull(consumed.providerGesture)
            assertTrue(permit())
            ownerGeneration++
            assertFalse(permit())
            ownerGeneration++
            assertFalse(permit())
            val replacement = request.copy(randomPlay = random, providerGesture = gesture())
            val current = requireNotNull(replacement.copy(consumed = true).providerGesture)
            assertTrue(current())
            revision++
            assertFalse(current())
            revision++
            assertFalse(current())
        }
        val quick = QuickWatchRequest(request.type, request.id, request.detailGeneration, gesture())
        assertTrue(quick.matches(request.type, request.id, request.detailGeneration))
        assertFalse(quick.matches(request.type, request.id, request.detailGeneration + 1))
        assertFalse(quick.matches(request.type, "another", request.detailGeneration))
        assertTrue(quick.providerGesture())
        revision++
        assertFalse(quick.providerGesture())
        revision++
        assertFalse(quick.providerGesture())
    }

    @Test fun onlyTheDeliberateRandomPlayRequestRetainsItsOriginAcrossConsumption() {
        val deliberate = request.copy(randomPlay = true)
        val consumed = deliberate.copy(consumed = true)
        assertFalse(request.randomPlay)
        assertTrue(consumed.randomPlay)
        assertTrue(deliberate.sameIntent(consumed))
        assertFalse(request.sameIntent(consumed))
        assertFalse(accepts(value = consumed, generation = 7L))
        assertFalse(accepts(value = consumed, currentOwner = owner.copy(revision = 8)))
    }

    @Test fun `only exact live route is admitted`() {
        assertTrue(accepts())
        assertFalse(accepts(type = MediaType.MOVIE))
        assertFalse(accepts(id = "tt456"))
        assertFalse(accepts(type = null, id = null))
        assertFalse(accepts(generation = 6L))
        assertFalse(accepts(value = request.copy(id = ""), id = ""))
        assertFalse(accepts(value = request.copy(type = MediaType.CHANNEL), type = MediaType.CHANNEL))
    }

    @Test fun `every owner field including ABA revision must still match`() {
        assertFalse(accepts(currentOwner = owner.copy(profileId = "profile-b")))
        assertFalse(accepts(currentOwner = owner.copy(accountSlot = "slot-b")))
        assertFalse(accepts(currentOwner = owner.copy(principal = "principal-b")))
        assertFalse(accepts(currentOwner = owner.copy(usesEngineHistory = false)))
        assertFalse(accepts(currentOwner = owner.copy(revision = 8L)))
    }

    @Test fun `actual whole profile and completed picker are required`() {
        assertFalse(accepts(currentProfile = null))
        assertFalse(accepts(needsPicker = true))
        assertFalse(accepts(currentProfile = profile.copy(id = "profile-b")))
        assertFalse(accepts(currentProfile = profile.copy(isKids = true)))
        assertFalse(accepts(currentProfile = profile.copy(pin = "changed-pin")))
        assertFalse(accepts(currentProfile = profile.copy(name = "Edited viewer")))
        val mismatched = owner.copy(profileId = UserProfile.OWNER_ID)
        assertFalse(accepts(value = request.copy(owner = mismatched), currentOwner = mismatched))
    }

    @Test fun `consumption retains resolve authority without changing its captured identity`() {
        assertTrue(accepts(value = request.copy(consumed = true)))
        assertFalse(accepts(value = request.copy(consumed = true), currentProfile = profile.copy(isKids = true)))
        assertTrue(request.sameIntent(request.copy(consumed = true)))
        assertFalse(request.sameIntent(null))
        assertFalse(request.sameIntent(request.copy(detailGeneration = 6L)))
        assertFalse(request.sameIntent(request.copy(owner = owner.copy(revision = 8L))))
    }

    @Test fun `server settlement after manual cancellation cannot replay a queued phone request`() {
        val observer = request.copy(providerGesture = { true })
        assertTrue(observer.canConsume(observer))
        val live = observer.copy(consumed = true)
        assertFalse(observer.canConsume(live))
        assertTrue(observer.sameIntent(live) && accepts(value = live))
        assertFalse(live.canConsume(observer))
        assertFalse(observer.canConsume(null))
        assertFalse(observer.canConsume(observer.copy(detailGeneration = 6L)))
        val app = uiSource("VortXApp.kt")
        val callback = app.substringAfter("onAutoWatchConsumed = {").substringBefore("onAutoWatchCancelled = {")
        assertTrue(callback.substringBefore("val admitted = randomTitlePlayIsCurrent()")
            .contains("if (randomRequestForDetail.canConsume(pendingRandomTitlePlayRequest))"))
    }

    @Test fun `manual cancellation gates the action and keeps the current detail`() {
        val source = tvSource()
        assertTrue(source.contains("onAutoWatchCancelled = {"))
        val callback = source.substringAfter("onAutoWatchCancelled = {")
            .substringBefore("onPlayDownloaded = {")
        assertTrue(callback.contains("pendingQueuePlay === queuePlayRequest"))
        assertTrue(callback.contains("queueOwnerIsSelected(currentQueueOwner)"))
        assertTrue(callback.contains("pendingQueueAutomatic = false"))
        assertTrue(callback.contains("val request = libraryPlayRequest"))
        assertTrue(callback.contains("val admitted = detailGeneration == routeGeneration"))
        assertTrue(callback.contains("request.sameIntent(pendingLibraryPlay) && isLibraryPlayCurrent(request)"))
        assertTrue(callback.contains("pendingLibraryPlay = null"))
        assertTrue(callback.contains("detailVm.abandonPlaybackRoute()"))
        assertTrue(callback.contains("admitted"))
        assertFalse(callback.contains("retireLibraryPlayRoute()"))
        assertFalse(callback.contains("detail ="))
        assertFalse(callback.contains("detailGeneration +="))
    }

    @Test fun `obsolete TV consumption cannot consume or retire a replacement intent`() {
        val source = tvSource()
        assertTrue(consumptionIsBound(source))
        assertFalse(consumptionIsBound(source.replace("request.sameIntent(pendingLibraryPlay) &&", "")))
        assertFalse(consumptionIsBound(source.replace("routeGeneration == detailGeneration &&", "")))
        assertFalse(consumptionIsBound(source.replace("pendingLibraryPlay?.consumed != false", "false")))
        assertFalse(consumptionIsBound(source.replace("?: return@consume false", "")))
        assertFalse(consumptionIsBound(source.replace("val request = libraryPlayRequest", "val request = pendingLibraryPlay")))
    }

    private fun consumptionIsBound(source: String): Boolean {
        val callback = source.substringAfter("onAutoWatchConsumed = consume@{", "")
            .substringBefore("onAutoWatchCancelled = {")
        val guard = callback.substringBefore("if (!ownsRoute || pendingLibraryPlay?.consumed != false)")
        val rejection = callback.substringAfter(
            "if (!ownsRoute || pendingLibraryPlay?.consumed != false) {", "",
        ).substringBefore("} else {")
        return guard.contains("val request = libraryPlayRequest ?: return@consume false") &&
            guard.contains("request.sameIntent(pendingLibraryPlay) &&") &&
            guard.contains("routeGeneration == detailGeneration &&") &&
            guard.contains("detail?.type == current.type && detail?.id == current.id") &&
            rejection.contains("false") && !rejection.contains("pendingLibraryPlay =") &&
            !rejection.contains("retireLibraryPlayRoute()") && !rejection.contains("abandonPlaybackRoute()")
    }

    private fun tvSource(): String = uiSource("tv/TvApp.kt")

    private fun uiSource(file: String): String = listOf(
            File("src/main/kotlin/com/vortx/android/ui/$file"),
            File("app/src/main/kotlin/com/vortx/android/ui/$file"),
            File("android/app/src/main/kotlin/com/vortx/android/ui/$file"),
        ).firstOrNull(File::isFile)?.readText() ?: error("Could not locate $file")
}
