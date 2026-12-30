// Source contract for the Apple subtitle timing lifecycle after the timing coordinator (design section 7, A5).
//
// Run by scripts/test-subtitle-timing-surface.sh, or alone from this worktree:
//
//   swiftc -parse-as-library -strict-concurrency=complete -warnings-as-errors \
//     app/Tests/SubtitleTimingSurfaceContractTests.swift \
//     -o /tmp/subtitle-timing-surface-contract && /tmp/subtitle-timing-surface-contract
//
// This is intentionally a source contract rather than a SwiftUI unit test. The app has no unit-test bundle for
// these two large surfaces, so the contract pins the exact ownership seams and also runs hostile in-memory
// mutants. A mutant must change the checked source and make its relevant predicate fail. The coordinator's own
// behaviour is proven against a fake player in SubtitleTimingCoordinatorTests.swift.

import Foundation

@MainActor private var failures = 0

@MainActor private func check(_ condition: @autoclosure () -> Bool, _ name: String) {
    if condition() {
        print("PASS  \(name)")
    } else {
        failures += 1
        print("FAIL  \(name)")
    }
}

private func source(_ url: URL) -> String {
    (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}

private func containsInOrder(_ value: String, _ needles: [String]) -> Bool {
    var cursor = value.startIndex
    for needle in needles {
        guard let range = value.range(of: needle, range: cursor..<value.endIndex) else { return false }
        cursor = range.upperBound
    }
    return true
}

private func functionSection(_ value: String, _ marker: String) -> String {
    guard let start = value.range(of: marker) else { return "" }
    let tail = value[start.lowerBound..<value.endIndex]
    let end = tail.range(of: "\n    private ", range: tail.index(after: tail.startIndex)..<tail.endIndex)?.lowerBound
        ?? tail.endIndex
    return String(tail[..<end])
}

private func structureSection(_ value: String, _ marker: String, _ endMarker: String) -> String {
    guard let start = value.range(of: marker),
          let end = value.range(of: endMarker, range: start.upperBound..<value.endIndex) else {
        return ""
    }
    return String(value[start.lowerBound..<end.lowerBound])
}

private func replaceFirstAfter(_ value: String, marker: String, old: String, with replacement: String) -> String {
    guard let markerRange = value.range(of: marker),
          let targetRange = value.range(of: old, range: markerRange.upperBound..<value.endIndex) else {
        return value
    }
    return value.replacingCharacters(in: targetRange, with: replacement)
}

private func insertAfter(_ value: String, marker: String, insertion: String) -> String {
    guard let markerRange = value.range(of: marker) else { return value }
    return value.replacingCharacters(in: markerRange.upperBound..<markerRange.upperBound, with: insertion)
}

// MARK: - Predicates

/// A true source or episode replacement starts a new timing load: the post is cancelled, the generation moves,
/// the scope is accepted and the coordinator hears the load (rule 6) with the delay reset as before.
private func replacementContract(_ value: String) -> Bool {
    let helper = functionSection(value, "private func acceptSubtitleTimingReplacement")
    return containsInOrder(helper, [
        "offsetCaptureTask?.cancel()",
        "offsetCaptureTask = nil",
        "subtitleTimingGeneration &+= 1",
        "subtitleTimingScope = scope",
        "bindSubtitleTiming()",
        "subtitleTiming.didLoad(scope: scope, profile: subtitleTimingProfile, resetsDelay: clearNewEngineDelay)",
    ]) && !helper.contains("SubtitleOffsetMemory") && !helper.contains("setSubDelay")
}

private func pendingContract(_ value: String) -> Bool {
    let pending = structureSection(value, "private struct PendingEpisodeAdvance", "private struct EpisodeSourceSnapshot")
    let commit = functionSection(value, "private func commitPendingAdvanceOnFirstFrame")
    return pending.contains("var subtitleTimingScope: SubtitleTimingScope? = nil")
        && value.contains("pendingAdvance?.subtitleTimingScope =")
        && containsInOrder(commit, [
            "let acceptedSubtitleTimingScope = pending.subtitleTimingScope",
            "curMeta",
            "acceptSubtitleTimingReplacement(scope: acceptedSubtitleTimingScope, clearNewEngineDelay: false)",
            "deferredTrackList",
        ])
}

/// Preservation paths keep the timing load: they never start a new one.
private func preservationContract(_ value: String) -> Bool {
    let names = [
        "private func retryLoad",
        "private func retryResumeSameSource",
        "private func demoteAVPlayerToMPV",
        "private func switchPlayerEngine",
        "private func liveMountURL",
        "private func recoverFromStall",
        "private func refreshSubFingerprint",
    ]
    return names.allSatisfy {
        let section = functionSection(value, $0)
        return !section.contains("acceptSubtitleTimingReplacement") && !section.contains("subtitleTiming.didLoad")
    }
}

/// The effect handler: the only place the surface writes the player's subtitle delay, binding the player's
/// events to the coordinator and resetting libmpv through its confirmed zero write.
private func handlerContract(_ value: String) -> Bool {
    let bind = functionSection(value, "private func bindSubtitleTiming()")
    let handler = functionSection(value, "private func subtitleTimingPort(")
    return containsInOrder(bind, [
        "guard let player = coordinator.player",
        "let timing = subtitleTiming",
        "let sink: PlayerSubtitleTimingSink = { event in timing.didReceive(event) }",
        "player.subtitleTimingSink = sink",
        "subtitleTiming.bind(subtitleTimingPort(for: player), player: player)",
    ]) && containsInOrder(handler, [
        "let canCheck = player is MPVMetalViewController",
        "cancelAutomaticSubtitleAlignment(ifRequestGeneration:",
        "resetSubtitleDelay(completion:",
        "player.setSubDelay(0)",
        "player.setSubDelay(seconds)",
        "player.reselectMountedSubtitle(id)",
        "captureSubOffset(seconds)",
    ])
}

/// Every external mount goes through the coordinator with a key that never holds the raw URL, and the loading
/// row is released at the mounted event.
private func mountContract(_ value: String) -> Bool {
    let addon = functionSection(value, "private func selectAddonSubtitle(")
    let pooled = functionSection(value, "private func selectAutomaticPooledSubtitle(")
    let manualPooled = functionSection(value, "private func selectPooledSubtitle(")
    let mounter = functionSection(value, "private func mountTimedLocalSubtitle(")
    return containsInOrder(addon, [
        "let subtitleKey = SubtitleTimingCoordinator.addonKey(url: sub.url)",
        "releaseSubtitleLoading(",
        "subtitleTiming.didMount(subtitleKey: subtitleKey, kind: .addon",
    ]) && containsInOrder(pooled, [
        "let subtitleKey = SubtitleTimingCoordinator.poolKey(id: String(sub.id))",
        "releaseSubtitleLoading(",
        "subtitleTiming.didMount(subtitleKey: subtitleKey, kind: .pool",
    ]) && manualPooled.contains("selectAutomaticPooledSubtitle(")
        && !manualPooled.contains("addExternalSubtitle(")
        && containsInOrder(mounter, [
            "let alignmentOwner: PlayerSubtitleAlignmentOwner? = attempt == nil && player is AVPlayerEngineController",
            "? nil : owner",
            "if attempt != nil || !(player is MPVMetalViewController)",
            "selectLocalExternalSubtitleAutomatically(",
            "lang: lang, owner: alignmentOwner,",
            "mountPreparedLocalSubtitle(",
        ])
        && !mounter.contains("owner: owner,")
        && !addon.contains("restoreSubtitleTimingOffsetIfReady") && !pooled.contains("restoreSubtitleTimingOffsetIfReady")
        && !value.contains("private func alignAddonSubtitle")
}

/// `note` comes before `select` in `section`, and never after it.
private func notesBeforeSelecting(_ section: String, note: String, select: String) -> Bool {
    containsInOrder(section, [note, select]) && !containsInOrder(section, [select, note])
}

/// The automatic and restoring embedded selections (finding F14): the engine switch's recovery choice, the
/// re-applied Off and embedded choices, and the load decision all reach the coordinator before the player
/// selects, exactly like a viewer's pick.
private func embeddedSelectionSitesContract(_ value: String) -> Bool {
    let tracks = functionSection(value, "private func autoSelectTracks(")
    let recovery = structureSection(tracks, "case let .selectEmbedded(id):", "case .applyImmediately:")
    let decision = structureSection(tracks, "let decision = subtitleLoadDecision(preferences)", "DiagnosticsLog.log(")
    let reapply = functionSection(value, "private func reapplySubtitleChoice(")
    let off = structureSection(reapply, "case .off:", "case let .embedded(lang, title):")
    let embedded = structureSection(reapply, "case let .embedded(lang, title):", "case let .external(")
    return notesBeforeSelecting(recovery, note: "noteEmbeddedSubtitleTiming(id)",
                                select: "coordinator.player?.setSubtitleTrack(id)")
        && notesBeforeSelecting(decision, note: "if decision.visible { noteEmbeddedSubtitleTiming(decision.track) }",
                                select: "coordinator.player?.applySubtitleDecision(track: decision.track, visible: decision.visible)")
        && notesBeforeSelecting(off, note: "noteEmbeddedSubtitleTiming(-1)",
                                select: "coordinator.player?.setSubtitleTrack(-1)")
        && notesBeforeSelecting(embedded, note: "noteEmbeddedSubtitleTiming(id)",
                                select: "coordinator.player?.setSubtitleTrack(id)")
}

/// Embedded picks and Off reach the coordinator (rule 1 and rule 6). A pick resets the delay to the new track's
/// saved or original timing before the track is selected, so its first cue never shows with the delay of the
/// subtitle before it. The automatic and restoring selections follow the same order.
private func embeddedContract(_ value: String) -> Bool {
    let pick = functionSection(value, "private func selectPrimarySubtitleTrack(")
    let note = functionSection(value, "private func noteEmbeddedSubtitleTiming(")
    return notesBeforeSelecting(pick, note: "noteEmbeddedSubtitleTiming(id)",
                                select: "coordinator.player?.setSubtitleTrack(id)")
        && embeddedSelectionSitesContract(value)
        && containsInOrder(note, [
            "subtitleTiming.subtitleEnded()",
            "SubtitleTimingCoordinator.embeddedKey(language: track.lang, title: track.title)",
            "subtitleTiming.didMount(",
            "kind: .embedded",
        ])
}

/// The community seed is offered to the coordinator under the original release and generation fences; the
/// coordinator alone decides whether it may show (held while checking, ignored after a correction).
private func communityContract(_ value: String) -> Bool {
    let pool = functionSection(value, "private func fetchPooledSubtitles")
    return containsInOrder(pool, [
        "let poolTimingScope = SubtitleTimingScope(",
        "let capturedTimingGeneration = subtitleTimingGeneration",
        "capturedTimingGeneration == subtitleTimingGeneration",
        "if let poolTimingScope,",
        "poolTimingScope == SubtitleTimingScope(",
        "subtitleTiming.communityShiftArrived(ms: offsetMs)",
    ]) && !pool.contains("subtitleAlignmentPresentation == nil") && !pool.contains("subDelay")
}

/// Steps go to the coordinator; a step writes nothing itself and posts nothing itself.
private func stepContract(_ value: String) -> Bool {
    let adjust = functionSection(value, "private func adjustSubDelay")
    return adjust.contains("subtitleTiming.nudge(delta)")
        && !adjust.contains("setSubDelay") && !adjust.contains("captureSubOffset") && !adjust.contains("SubtitleOffsetMemory")
}

/// The post keeps its release and generation fences and sends the value the machine allowed (H2).
private func postContract(_ value: String) -> Bool {
    let capture = functionSection(value, "private func captureSubOffset(")
    let key = functionSection(value, "private var shareableSubtitleTimingKey")
    return key.contains("CaptionOffers.communityTimingKey(subtitleTiming.communityTimingKey") &&
        containsInOrder(capture, [
        "let capturedSubtitleKey = shareableSubtitleTimingKey",
        "let capturedTimingScope = SubtitleTimingScope(",
        "let capturedTimingGeneration = subtitleTimingGeneration",
        "capturedTimingGeneration == subtitleTimingGeneration",
        "capturedSubtitleKey == shareableSubtitleTimingKey",
        "capturedTimingScope == SubtitleTimingScope(",
        "let offsetMs = Int((seconds * 1000).rounded())",
        "postOffset(contentKey: capturedContentKey",
        "fingerprint: capturedFingerprint",
    ])
}

/// The Timing page: the header reads Timing, the status lines come from the machine and its rows act through it.
private func pageContract(_ value: String) -> Bool {
    let page = functionSection(value, "private func subtitleTimingRows(")
    return containsInOrder(page, [
        "SubtitleTimingContract.H_TIMING.text",
        "let page = subtitleTiming.page()",
        "for line in page.lines",
        "for row in page.rows",
        "subtitleTiming.perform(row)",
    ]) && value.contains("subtitleTimingRows()")
}

private func scopeBuilderContract(_ value: String) -> Bool {
    let scopeBuilder = functionSection(value, "private func subtitleTimingScope")
    let forbidden = ["curURL", "stream.url", "playableURL", "launch", "debrid", "host", "path", "port",
                     "curTitle", "sourceLabel", "duration", "frameRate", "guard !releaseDescription.isEmpty"]
    return containsInOrder(scopeBuilder, [
        "let releaseDescription = [stream.description, stream.name]",
        "let releaseFingerprint = SubtitleReleaseFingerprint.localReleaseFingerprint(",
        "releaseName: releaseDescription", "stream.behaviorHints?.videoHash",
        "stream.behaviorHints?.videoSize", "stream.infoHash", "stream.fileIdx",
        "filename: stream.behaviorHints?.filename", "linkFilename: StreamRanking.perFileURLLabel(stream)",
    ]) && forbidden.allSatisfy { !scopeBuilder.contains($0) }
}

/// A late identity fill establishes the scope once, outside a pending advance, and hands it to the coordinator;
/// it never clears timing or advances the generation.
private func lateIdentityContract(_ value: String) -> Bool {
    let establish = functionSection(value, "private func establishSubtitleTimingScopeIfAvailable")
    return containsInOrder(establish, [
        "guard pendingAdvance == nil else { return }",
        "guard subtitleTimingScope == nil else { return }",
        "subtitleTimingScope = subtitleTimingScope(",
        "for: curMeta,",
        "subtitleTiming.updateScope(subtitleTimingScope, profile: subtitleTimingProfile)",
    ]) && !establish.contains("pendingAdvance?.meta") && !establish.contains("subtitleTimingGeneration")
}

private func surfaceContract(_ value: String) -> Bool {
    replacementContract(value) && pendingContract(value) && preservationContract(value) && handlerContract(value)
        && mountContract(value) && embeddedContract(value) && communityContract(value) && stepContract(value)
        && postContract(value) && pageContract(value) && scopeBuilderContract(value) && lateIdentityContract(value)
        && value.contains("subtitleTiming.flush()") && value.contains("subtitleTiming.endPlayback()")
        && value.contains("@StateObject private var subtitleTiming = SubtitleTimingCoordinator(")
        && value.contains("SubtitleTimingNoticeView(notice: subtitleTiming.notice)")
        && !value.contains("SubtitleOffsetMemory.savedOffset")
        && !value.contains("restoreSubtitleTimingOffsetIfReady")
        && !value.contains("applyCurrentSubtitleDelayIfReady")
}

@MainActor private func requireRejectedMutant(_ name: String, original: String, mutation: (String) -> String) {
    let changed = mutation(original)
    check(changed != original, "\(name) mutant changed source")
    check(!surfaceContract(changed), "\(name) mutant rejected")
}

@MainActor @main
enum SubtitleTimingSurfaceContractTests {
    static func main() {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let app = tests.deletingLastPathComponent()
        let scopeSource = source(app.appendingPathComponent("Sources/Player/SubtitleTimingScope.swift"))
        let memorySource = source(app.appendingPathComponent("Sources/Player/SubtitleOffsetMemory.swift"))
        let tvSource = source(app.appendingPathComponent("SourcesTV/TVPlayerView.swift"))
        let iOSSource = source(app.appendingPathComponent("Sources/PlayerScreen.swift"))

        check(scopeSource.contains("struct SubtitleTimingScope: Hashable, Sendable"), "scope is Hashable and Sendable")
        check(scopeSource.contains("init?(contentKey: String?, releaseFingerprint: String?)"), "scope initializer is failable")
        check(scopeSource.contains("caseInsensitiveCompare(\"unknown\")"), "scope rejects unknown identities")
        check(memorySource.contains("storeKey = \"vortx.subtitleOffsetMemory.v2\""), "the older store is v2")
        check(memorySource.contains("static func legacyValue(for scope: SubtitleTimingScope,"),
              "the older store is read through legacyValue")

        let ownPick = functionSection(iOSSource, "private func selectPrimarySubtitleTrack(")
        let ownMount = functionSection(iOSSource, "private func mountViewerSubtitleFile(")
        check(containsInOrder(ownMount, ["offlineLanguage == nil, player === coordinator.player",
                                        "mountedViewerCaptions.remember(file, player: player, load: load)"]) &&
              containsInOrder(ownPick, ["mountedViewerCaptions.file(track, on: player)",
                                      "subtitleTiming.didMount(subtitleKey: file.subtitleKey, kind: .file",
                                      "cues: file.source.subtitleTimingCues", "file.source.permitsUse()",
                                      "player.setSubtitleTrack(id)", "return", "rememberSeriesSubtitle("]),
              "a re-picked viewer file keeps its private key, cue access and timing before any embedded fallback")
        check(functionSection(iOSSource, "private func captureSubtitleChoice(")
                  .contains("mountedViewerCaptions.file(primary, on: player) != nil { return .off }"),
              "the private file identity cannot become an external URL during player replacement")
        for (surfaceName, surface) in [("tvOS", tvSource), ("iOS/Mac", iOSSource)] {
            check(replacementContract(surface), "\(surfaceName) a replacement starts a new timing load")
            check(pendingContract(surface), "\(surfaceName) a pending advance carries its staged scope")
            check(preservationContract(surface), "\(surfaceName) preservation paths keep the timing load")
            check(handlerContract(surface), "\(surfaceName) one effect handler owns every delay write")
            check(mountContract(surface), "\(surfaceName) every external mount goes through the coordinator")
            check(functionSection(surface, "private func rememberSeriesSubtitle(").contains("!track.isAddedSubtitle")
                  && functionSection(surface, "private func noteEmbeddedSubtitleTiming(").contains("!track.isAddedSubtitle"),
                  "\(surfaceName) unidentified Added tracks cannot become embedded choices or timing mounts")
            check(embeddedContract(surface), "\(surfaceName) embedded picks and Off reach the coordinator")
            check(embeddedSelectionSitesContract(surface),
                  "\(surfaceName) recovery, re-applied and automatic embedded choices reach the coordinator before selecting")
            check(communityContract(surface), "\(surfaceName) the community seed is offered, fenced, to the coordinator")
            check(stepContract(surface), "\(surfaceName) steps go to the coordinator")
            check(postContract(surface), "\(surfaceName) the post keeps its fences and sends the allowed value")
            check(pageContract(surface), "\(surfaceName) the Timing page comes from the machine")
            check(scopeBuilderContract(surface), "\(surfaceName) the timing scope is the release, never a URL")
            check(lateIdentityContract(surface), "\(surfaceName) a late identity reaches the coordinator once")
            check(surfaceContract(surface), "\(surfaceName) surface timing contract")

            requireRejectedMutant("01 \(surfaceName) replacement-without-load", original: surface) {
                replaceFirstAfter($0, marker: "private func acceptSubtitleTimingReplacement",
                                  old: "subtitleTiming.didLoad(scope: scope", with: "subtitleTiming.flush(scope: scope")
            }
            requireRejectedMutant("02 \(surfaceName) retry-starts-load", original: surface) {
                insertAfter($0, marker: "private func retryLoad", insertion: " /* subtitleTiming.didLoad */")
            }
            requireRejectedMutant("03 \(surfaceName) step-writes-delay", original: surface) {
                replaceFirstAfter($0, marker: "private func adjustSubDelay", old: "subtitleTiming.nudge(delta)",
                                  with: "coordinator.player?.setSubDelay(delta)")
            }
            requireRejectedMutant("04 \(surfaceName) community-without-generation", original: surface) {
                replaceFirstAfter($0, marker: "private func fetchPooledSubtitles",
                                  old: "capturedTimingGeneration == subtitleTimingGeneration", with: "true")
            }
            requireRejectedMutant("05 \(surfaceName) community-blocked-by-presentation", original: surface) {
                replaceFirstAfter($0, marker: "private func fetchPooledSubtitles", old: "if let poolTimingScope,",
                                  with: "if let poolTimingScope, subtitleAlignmentPresentation == nil,")
            }
            requireRejectedMutant("06 \(surfaceName) pooled-mount-bypass", original: surface) {
                replaceFirstAfter($0, marker: "private func selectAutomaticPooledSubtitle(",
                                  old: "subtitleTiming.didMount(subtitleKey: subtitleKey, kind: .pool",
                                  with: "subtitleTiming.page(subtitleKey: subtitleKey, kind: .pool")
            }
            requireRejectedMutant("07 \(surfaceName) addon-key-raw-url", original: surface) {
                replaceFirstAfter($0, marker: "private func selectAddonSubtitle(",
                                  old: "let subtitleKey = SubtitleTimingCoordinator.addonKey(url: sub.url)",
                                  with: "let subtitleKey = \"addon:\" + sub.url")
            }
            requireRejectedMutant("08 \(surfaceName) scope-from-url", original: surface) {
                replaceFirstAfter($0, marker: "private func subtitleTimingScope", old: "StreamRanking.perFileURLLabel(stream)",
                                  with: "curURL?.lastPathComponent")
            }
            requireRejectedMutant("09 \(surfaceName) post-without-generation", original: surface) {
                replaceFirstAfter($0, marker: "private func captureSubOffset(",
                                  old: "capturedTimingGeneration == subtitleTimingGeneration", with: "true")
            }
            requireRejectedMutant("10 \(surfaceName) libmpv-reset-unconfirmed", original: surface) {
                replaceFirstAfter($0, marker: "private func subtitleTimingPort(", old: "resetSubtitleDelay(completion:",
                                  with: "resetSubtitleDelayUnchecked(completion:")
            }
            requireRejectedMutant("11 \(surfaceName) sync-header-kept", original: surface) {
                replaceFirstAfter($0, marker: "private func subtitleTimingRows(", old: "SubtitleTimingContract.H_TIMING.text",
                                  with: "String(localized: \"Sync\")")
            }
            requireRejectedMutant("12 \(surfaceName) embedded-pick-silent", original: surface) {
                replaceFirstAfter($0, marker: "private func selectPrimarySubtitleTrack(", old: "noteEmbeddedSubtitleTiming(id)",
                                  with: "_ = id")
            }
            requireRejectedMutant("13 \(surfaceName) late-identity-silent", original: surface) {
                replaceFirstAfter($0, marker: "private func establishSubtitleTimingScopeIfAvailable",
                                  old: "subtitleTiming.updateScope(", with: "subtitleTiming.flush(")
            }
            requireRejectedMutant("14 \(surfaceName) older-store-restore", original: surface) {
                insertAfter($0, marker: "private func selectAddonSubtitle(",
                            insertion: " /* SubtitleOffsetMemory.savedOffset */")
            }
            requireRejectedMutant("15 \(surfaceName) attempt-less-select-aligns", original: surface) {
                replaceFirstAfter($0, marker: "private func mountTimedLocalSubtitle(",
                                  old: "lang: lang, owner: alignmentOwner,", with: "lang: lang, owner: owner,")
            }
            requireRejectedMutant("16 \(surfaceName) embedded-pick-selected-before-reset", original: surface) {
                replaceFirstAfter($0, marker: "private func selectPrimarySubtitleTrack(",
                                  old: "noteEmbeddedSubtitleTiming(id)\n        coordinator.player?.setSubtitleTrack(id)",
                                  with: "coordinator.player?.setSubtitleTrack(id)\n        noteEmbeddedSubtitleTiming(id)")
            }
            // Finding F14: every other embedded selection site, each swapped back to select-then-reset.
            requireRejectedMutant("17 \(surfaceName) recovery-choice-selected-before-reset", original: surface) {
                replaceFirstAfter($0, marker: "case let .selectEmbedded(id):",
                                  old: "noteEmbeddedSubtitleTiming(id)\n                    coordinator.player?.setSubtitleTrack(id)",
                                  with: "coordinator.player?.setSubtitleTrack(id)\n                    noteEmbeddedSubtitleTiming(id)")
            }
            requireRejectedMutant("18 \(surfaceName) load-decision-selected-before-reset", original: surface) {
                replaceFirstAfter($0, marker: "let decision = subtitleLoadDecision(preferences)",
                                  old: "if decision.visible { noteEmbeddedSubtitleTiming(decision.track) }\n            coordinator.player?.applySubtitleDecision(track: decision.track, visible: decision.visible)",
                                  with: "coordinator.player?.applySubtitleDecision(track: decision.track, visible: decision.visible)\n            if decision.visible { noteEmbeddedSubtitleTiming(decision.track) }")
            }
            requireRejectedMutant("19 \(surfaceName) reapplied-off-selected-before-reset", original: surface) {
                replaceFirstAfter($0, marker: "private func reapplySubtitleChoice(",
                                  old: "noteEmbeddedSubtitleTiming(-1)\n            coordinator.player?.setSubtitleTrack(-1)",
                                  with: "coordinator.player?.setSubtitleTrack(-1)\n            noteEmbeddedSubtitleTiming(-1)")
            }
            requireRejectedMutant("20 \(surfaceName) reapplied-embedded-selected-before-reset", original: surface) {
                replaceFirstAfter($0, marker: "private func reapplySubtitleChoice(",
                                  old: "noteEmbeddedSubtitleTiming(id)\n            coordinator.player?.setSubtitleTrack(id)",
                                  with: "coordinator.player?.setSubtitleTrack(id)\n            noteEmbeddedSubtitleTiming(id)")
            }
            requireRejectedMutant("21 \(surfaceName) post-after-personal-repick", original: surface) {
                replaceFirstAfter($0, marker: "private func captureSubOffset(",
                                  old: "capturedSubtitleKey == shareableSubtitleTimingKey", with: "true")
            }
            requireRejectedMutant("22 \(surfaceName) local-release-uses-pool-fingerprint", original: surface) {
                replaceFirstAfter($0, marker: "private func subtitleTimingScope(",
                                  old: "SubtitleReleaseFingerprint.localReleaseFingerprint(",
                                  with: "SubtitleReleaseFingerprint.releaseFingerprint(")
            }
        }

        if failures == 0 {
            print("ALL PASS")
            exit(0)
        }
        print("\(failures) FAILED")
        exit(1)
    }
}
