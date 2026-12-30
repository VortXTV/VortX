package com.vortx.android.player

import java.io.File
import org.junit.Assert.*
import org.junit.Test

/** Real maintained host-source joins, not Android/Compose/Media3/JNI execution. */
class SubtitleOriginalRequestWiringTest {
    @Test fun automaticForcedRestoreDoesNotQueryAdditionalTimingCandidates() {
        val screen = source("main", "PlayerScreen.kt")
        assertTrue(screen.contains("mountAddonSubtitle(sub, original, restoredForced = installation != null)"))
        assertTrue(screen.contains("subtitleTimingFiles[key] = SubtitleTimingFile(sub, permitsUse, ownFile, restoredForced)"))
        val candidates = screen.substringAfter("override fun candidateSources(failedKey:")
            .substringBefore("return SubtitleCandidateFallback.Sources(")
        assertTrue(candidates.replace(Regex("""\s+"""), " ").contains(
            "if (!admits() || subtitleTimingFiles[failedKey]?.restoredForced == true || " +
                "subtitleTimingFiles[failedKey]?.sub?.streamAttachment != null) return null"
        ))
    }

    @Test fun preparedStreamFilesCarryTheSameChoiceIntoParsingAndDisplay() {
        val screen = source("main", "PlayerScreen.kt").substringAfter("override suspend fun mountPrepared(key:")
            .substringBefore("override fun reselect(key:")
        val claim = screen.indexOf("engine.beginSubtitleSelection()")
        assertTrue(screen.indexOf("file.permitsUse as? StreamSubtitleChoices.Selection") in 0 until claim)
        assertTrue(screen.indexOf("engine as? StreamSubtitleRenderer") in 0 until claim)
        assertTrue(screen.indexOf("if (!selection()) return") in 0 until claim)
        assertTrue(screen.contains("selection, selection::retainsDisplay"))
        val exo = source("main", "ExoPlayerEngine.kt")
        val variant = exo.substringAfter("override suspend fun mountPreparedStreamSubtitle(")
            .substringBefore("private fun mountOverlay(")
        val parse = variant.indexOf("Media3AddonSubtitleParser.parse(")
        assertTrue(variant.indexOf("!permitsUse()") in 0 until parse)
        assertTrue(variant.lastIndexOf("!permitsUse()") in (parse + 1) until variant.indexOf("mountOverlay("))
        assertTrue(variant.contains("streamDisplay = retainsDisplay, permitsUse = permitsUse"))
        val mount = exo.substringAfter("private fun mountOverlay(").substringBefore("private fun startOverlayAttempt(")
        assertTrue(mount.indexOf("!permitsUse()") in 0 until mount.indexOf("retireOwnedSubtitle()"))
        assertTrue(mount.contains("streamDisplay ?: permitsUse"))
    }

    @Test fun poolOriginalRequestIsCreatedBeforeIoAndCannotBeRecapturedAtCompletion() {
        val screen = source("main", "PlayerScreen.kt")
        val pool = screen.substringAfter("fun selectPooledSubtitle(")
            .substringBefore("LaunchedEffect(playbackSessionKey)")
        val request = pool.indexOf("val original = engine.beginSubtitleSelection() ?: return")
        val download = pool.indexOf("SubtitlePoolClient.download(")
        assertTrue(request >= 0 && download > request)
        assertEquals(request, pool.lastIndexOf("val original = engine.beginSubtitleSelection() ?: return"))
        assertTrue(pool.contains("engine.isSubtitleSelectionCurrent(original)"))
        assertTrue(pool.contains("sub.lang, \"Community\"), original,"))
        assertTrue(pool.contains("if (poolLoadingSelection === original)"))
        assertTrue(screen.contains("engine.selectExternalSubtitleAutomatically(sub.url, sub.lang, original, key)"))
        assertFalse(screen.contains("engine.addExternalSubtitle(sub.url)"))
        assertFalse(screen.contains("pendingSubSelectAbove"))
        assertFalse(screen.contains("mountedAddonSubs"))
    }

    @Test fun actualMpvFinalCommandSharesTheExistingSourceManualRetirementGateAfterBoundedIo() {
        val mpv = source("full", "mpv/MpvPlayer.kt")
        val add = mpv.substringAfter("override fun addExternalSubtitle(url: String, request: PlayerSubtitleSelection)")
            .substringBefore("private fun mountExternalSubtitle(")
        assertTrue(add.contains("request.sourceContext as? Long"))
        assertFalse(add.contains("generation = subtitleLoadGeneration.get()"))
        val mount = mpv.substringAfter("private fun mountExternalSubtitle(")
            .substringBefore("private suspend fun boundedSubtitleFile(")
        val fetch = mount.indexOf("boundedSubtitleFile(source)")
        val boundary = mount.indexOf("synchronized(subtitleGenerationGate)")
        val finalOriginal = mount.indexOf("isSubtitleSelectionCurrentLocked(original)")
        // The final native mount asks the load's mount ledger first (task K4); the sub-add lives in MpvSubtitleMounts.
        val command = mount.indexOf("subtitleMounts.mount(subtitlePort, key, SubtitleMountBase.Original, local.absolutePath,")
        assertTrue(fetch >= 0 && boundary > fetch && finalOriginal > boundary && command > finalOriginal)
        assertFalse(mount.contains("beginSubtitleSelection()"))
        assertFalse(mount.contains("cancelChildren()"))
        assertFalse(mount.contains("mpv.destroy()"))
        assertTrue(mpv.contains("mountExternalSubtitle(sub, loadGeneration, initialSubtitleSelection)"))
    }

    @Test fun actualMpvLoadAndReleaseRemainSynchronousAndRetireAuthorityBeforeUnlockAndDestroy() {
        val mpv = source("full", "mpv/MpvPlayer.kt")
        assertFalse(mpv.contains("private fun loadSource("))
        assertFalse(mpv.contains("subtitleCommandExecutor"))
        val load = mpv.substringAfter("override fun load(playable: Playable) {")
            .substringBefore("private fun consumePendingResumeSeek()")
        assertTrue(load.contains("val original = subtitleSelections.beginSource(generation) ?: return"))
        assertTrue(load.contains("generation to original"))
        assertTrue(load.contains("val target = prefetchTarget(playable)"))
        assertTrue(load.contains("mpv.loadFileWithEntryID(target, playable.episodeOpeningLanguage())"))
        assertTrue(load.contains("subtitleLoadScope.coroutineContext.cancelChildren()"))
        val release = mpv.substringAfter("override fun release() {").substringBefore("override fun")
        val boundary = release.indexOf("synchronized(subtitleGenerationGate)")
        val retire = release.indexOf("subtitleSelections.retire()")
        val cancel = release.indexOf("subtitleLoadScope.cancel()")
        val destroy = release.indexOf("mpv.destroy()")
        assertTrue(boundary >= 0 && retire > boundary && cancel > retire && destroy > cancel)
        assertTrue(release.contains("metadataLoadIdentity.retire()"))
    }

    @Test fun actualMpvManualPrimarySecondaryAndTimingUseOriginalGateNotJustCallerChecks() {
        val mpv = source("full", "mpv/MpvPlayer.kt")
        val primary = mpv.substringAfter("override fun selectSubtitleTrack(id: Int?) {")
            .substringBefore("override fun addExternalSubtitle(url: String)")
        assertTrue(primary.contains("val original = beginSubtitleSelection() ?: return"))
        assertTrue(primary.contains("selectSubtitleTrack(id, original)"))
        val begin = mpv.substringAfter("override fun beginSubtitleSelection(): PlayerSubtitleSelection?")
            .substringBefore("override fun captureSubtitleSelection()")
        assertTrue(begin.contains("synchronized(subtitleGenerationGate)"))
        assertTrue(begin.contains("subtitleSelections.beginChoice()"))
        assertTrue(begin.contains("automaticSubtitleAlignment.takeRetirement()"))
        assertTrue(begin.indexOf("request to automaticSubtitleAlignment.takeRetirement()") < begin.indexOf("captured.second()"))
        val primaryFinal = mpv.substringAfter("override fun selectSubtitleTrack(id: Int?, request: PlayerSubtitleSelection)")
            .substringBefore("override fun addExternalSubtitle(url: String, request:")
        assertTrue(primaryFinal.contains("synchronized(subtitleGenerationGate)"))
        assertTrue(primaryFinal.contains("isSubtitleSelectionCurrentLocked(request)"))
        // Off/On of the held track is a visibility write; only a different track writes sid (a refresh-seek).
        assertTrue(primaryFinal.contains("applySubtitleDecision(id, visible = id != null && id >= 0, request = request)"))
        assertTrue(primaryFinal.contains("mpvPrimarySubtitleWrites(mpv.getPropertyInt(PROP_SID), track, visible)"))
        assertTrue(primaryFinal.indexOf("isSubtitleSelectionCurrentLocked(request)") <
            primaryFinal.indexOf("mpvPrimarySubtitleWrites(") &&
            primaryFinal.indexOf("mpvPrimarySubtitleWrites(") < primaryFinal.indexOf("mpv.setPropertyString(name, value)"))
        val secondary = mpv.substringAfter("override fun setSecondarySubtitleTrack(id: Int?) {")
            .substringBefore("override fun setHardwareDecoding")
        assertTrue(secondary.contains("synchronized(subtitleGenerationGate)"))
        assertTrue(secondary.contains("val original = beginSubtitleSelection() ?: return"))
        assertTrue(secondary.contains("isSubtitleSelectionCurrentLocked(original)"))
        assertTrue(secondary.contains("mpv.setPropertyString(PROP_SECONDARY_SID"))
        assertTrue(secondary.indexOf("isSubtitleSelectionCurrentLocked(original)") <
            secondary.indexOf("mpv.setPropertyString(PROP_SECONDARY_SID"))
        val timing = mpv.substringAfter("override fun setSubtitleDelay(seconds: Double, request: PlayerSubtitleSelection)")
            .substringBefore("override fun setSecondarySubtitleTrack")
        assertTrue(timing.contains("synchronized(subtitleGenerationGate)"))
        assertTrue(timing.indexOf("isSubtitleSelectionCurrentLocked(request)") <
            timing.indexOf("mpv.setPropertyString(PROP_SUB_DELAY"))
    }

    @Test fun actualMedia3PendingIdRetainsOriginalRequestUntilFinalLooperConfinedOverride() {
        val exo = source("main", "ExoPlayerEngine.kt")
        assertTrue(exo.contains("PendingSidecar(val formatId: String, val original: PlayerSubtitleSelection)"))
        assertTrue(exo.contains("PendingSidecar(sidecarIdentities.idFor(url), request)"))
        val add = exo.substringAfter("override fun addExternalSubtitle(url: String, request: PlayerSubtitleSelection)")
            .substringBefore("private fun selectPendingSidecar()")
        assertTrue(add.contains("if (!isSubtitleSelectionCurrent(request)) return false"))
        assertFalse(add.contains("beginSource"))
        assertFalse(add.contains("beginChoice"))
        val finalMount = exo.substringAfter("private fun selectPendingSidecar() {")
            .substringBefore("internal data class ExoSubtitleRemountIntent")
        assertTrue(finalMount.contains("Looper.myLooper() !== player.applicationLooper"))
        assertTrue(finalMount.indexOf("isSubtitleSelectionCurrent(pending.original)") <
            finalMount.indexOf("uniqueOwnedSubtitleTrack(pending.formatId, candidates)"))
        assertTrue(finalMount.indexOf("pendingSidecar = null") < finalMount.indexOf("player.trackSelectionParameters ="))
        assertTrue(exo.contains("subtitleSelections.retire()"))
    }

    @Test fun automaticDefaultsDoNotCreateChoicesButManualTimingRevokesBeforeFinalPropertyAndMemory() {
        val screen = source("main", "PlayerScreen.kt")
        val automatic = screen.substringAfter("if (defaults.selectSubtitle) {")
            .substringBefore("trackSelectionPhases = trackSelectionPhases.apply(defaults)")
        assertTrue(automatic.contains("engine.captureSubtitleSelection()"))
        assertTrue(automatic.contains("engine.applySubtitleDecision(decision.track.takeIf { it >= 0 }, decision.visible, original)"))
        assertFalse(automatic.contains("beginSubtitleSelection"))
        val delay = screen.substringAfter("override fun applyDelay(seconds: Double): Boolean")
            .substringBefore("override suspend fun mountPrepared(")
        // The engine names the receipt a delay is written with: libmpv begins a choice, the Media3 overlay
        // captures the current one because beginning a choice would retire the overlay it delays.
        assertTrue(delay.indexOf("val receipt = engine.subtitleDelayReceipt()") in 0 until
            delay.indexOf("engine.setSubtitleDelay(seconds, receipt)"))
        assertFalse(screen.contains("SubtitleOffsetMemory.save("))
        // The community shift is held by the timing machine for the load; no retry key re-runs the lookup.
        val poolEffect = "LaunchedEffect(playbackSessionKey, engine, subtitlePoolQuery, poolThin, needsAutomaticPool,\n" +
            "        poolSignedIn, poolConsent, currentPoolEpoch, subtitleTimingUi.communityExternalActive)"
        assertTrue(screen.contains(poolEffect))
        val community = screen.substringAfter(poolEffect)
            .substringBefore("fun selectPooledSubtitle(")
        val guard = community.indexOf("if (subtitleTimingUi.localDownload || subtitleTimingHost.ui.value.localDownload)")
        val capture = community.indexOf("engine.captureSubtitleSelection()")
        val fetch = community.indexOf("SubtitlePoolClient.fetchPooled(")
        val late = community.indexOf("if (subtitleTimingHost.ui.value.localDownload || !engine.isSubtitleSelectionCurrent(selection))")
        assertTrue(guard in 0 until capture && capture < fetch && fetch < late)
        assertTrue(late < community.indexOf("pooledSubtitles ="))
        assertTrue(late < community.indexOf("subtitleTimingHost.communityShift("))
        assertTrue(screen.contains("localDownload = ownFile != null && engine is DownloadCaptionRenderer"))
        assertTrue(screen.contains("return engine.selectDownloadCaption(source, original)"))
        assertTrue(screen.contains("if (!privateOverlay) subtitleTimingFiles[key]"))
        assertTrue(source("main", "DownloadCaptionControls.kt").contains("PlaybackStartupEvidence.MPV_CONFIGURED_SETTLED_CLOCK"))
        assertTrue(screen.contains("downloadCaptions = if (!downloadedFileMounted || pip.isInPip || !evidenceActive()) null"))
        assertTrue(source("main", "PlayerChrome.kt").contains("if (downloadCaptions != null)"))
        assertTrue(screen.contains("currentPlayable.downloadedPlaybackAdmission != null"))
        assertTrue(community.contains("subtitleTimingHost.communityShift(offset.toLong())"))
        assertFalse(community.contains("engine.setSubtitleDelay("))
    }

    private fun source(flavor: String, name: String): String {
        val relative = "src/$flavor/kotlin/com/vortx/android/player/$name"
        return listOf(File(relative), File("app/$relative"), File("android/app/$relative"))
            .firstOrNull(File::isFile)?.readText() ?: error("Could not find actual $relative")
    }
}
