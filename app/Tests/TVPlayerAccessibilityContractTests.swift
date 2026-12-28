import Foundation

private struct Check {
    var failures = 0

    mutating func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() {
            print("PASS: \(message)")
        } else {
            failures += 1
            print("FAIL: \(message)")
        }
    }
}

private func section(_ source: String, from start: String, to end: String) -> String? {
    guard let startRange = source.range(of: start) else { return nil }
    let suffix = source[startRange.lowerBound...]
    guard let endRange = suffix.range(of: end) else { return nil }
    return String(suffix[..<endRange.lowerBound])
}

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let playerURL = root.appendingPathComponent("app/SourcesTV/TVPlayerView.swift")
let player = (try? String(contentsOf: playerURL, encoding: .utf8)) ?? ""
private var check = Check()

let remoteHandling = section(
    player,
    from: "private func handlePress(_ type: UIPress.PressType)",
    to: "private var canEditSkip"
) ?? ""
check.require(
    remoteHandling.contains("case .menu:\n                stepBackPanel()")
        && player.contains("invokingPanelRow = rows[optionRow].accessibilityID")
        && player.contains("panelHistory.parent(of: panelKind, owner: panelOwner)")
        && player.contains("openPanel(previous.page, preferredAccessibilityID: previous.row)")
        && player.contains("accessibilityID: \"sources.audio\", label: \"Audio\""),
    "Back from source audio returns to Sources at the stable Audio parent"
)
check.require(
    remoteHandling.contains("case .upArrow: moveOption(-1)")
        && remoteHandling.contains("case .select: activateOption()"),
    "the raw Siri Remote options path remains intact"
)

let refind = section(player, from: "private func refindSourcesAndRetry()", to: "/// Nudge subtitle sync") ?? ""
let switching = section(player, from: "private func switchStream(", to: "private func nextUntriedStream(") ?? ""
let admission = section(switching, from: "if let issuedToken {\n            if loadFailed", to: "bindIncomingTransportIntent(to: issuedToken)") ?? ""
check.require(
    player.contains("if showingFailure { loadErrorOverlay }")
        && player.contains("loadFailed && !showOptions && !refinding")
        && remoteHandling.contains("guard showOptions else { handleFailurePress(type); return }")
        && !remoteHandling.contains("loadFailed = false") && !refind.contains("loadFailed = false")
        && player.contains("return !isEpisodePlaybackContext && sourceTargetMeta?.type == \"movie\" && stream.needsMovieFile")
        && player.contains("guard !loadFailed else { return }")
        && admission.contains("loadFailed = false")
        && switching.components(separatedBy: "loadFailed = false").count == 2,
    "browsing, re-finding, backing out and a refused issue leave the failed load parked until a new token"
)
let refindTarget = section(player, from: "private var refindTarget:", to: "private var sourcesExhausted:") ?? ""
let issued = section(player, from: "private func admitEpisodeResolutionIfCurrent()", to: "private func invalidateEpisodeResolution()") ?? ""
check.require(
    issued.contains("failedEpisodeResolutionTarget = nil")
        && player.contains("private var sourceTargetMeta: PlaybackMeta? { pendingAdvance?.meta ?? curMeta }")
        && refindTarget.contains("let target = sourceTargetMeta")
        && player.contains("refindTarget != nil && !hasManualAlternative(in: sourcePanelGroups)")
        && refind.contains("let m = refindTarget")
        && refind.contains("sourceTargetMeta?.libraryId == m.libraryId && sourceTargetMeta?.videoId == m.videoId")
        && refind.contains("sameTarget: sameTarget()")
        && refind.contains("refinding && sameTarget()")
        && refind.contains("!leftPlayback, refinding, sameTarget()")
        && refind.contains("retainEpisodeSources(groups, titleID: m.libraryId, videoID: m.videoId")
        && !refind.contains("curMeta"),
    "a failed issued Next re-finds and retains the incoming episode until its first frame publishes the new identity"
)
let rejected = section(switching, from: "guard let issuedToken else {", to: "pendingAdvance?.loadToken = issuedToken") ?? ""
let noRestoration = section(rejected, from: "if restoreSupersededAdvance() { return false }", to: "presentTerminalLoadFailure()") ?? ""
check.require(
    player.contains("let retryVideo: CoreVideo")
        && player.contains("pendingAdvance = PendingEpisodeAdvance(\n            meta: newMeta,\n            retryVideo: v,")
        && rejected.contains("if let priorPending, priorPending.issued, !priorPending.terminal")
        && rejected.contains("pendingAdvance = priorPending")
        && noRestoration.contains("failedEpisodeResolutionTarget = priorPending.retryVideo")
        && switching.contains("failedEpisodeResolutionTarget = pending.retryVideo")
        && player.contains("play(episode: target, origin: .retry)"),
    "a refused replacement after an issued Next fails before first frame retries that exact episode unless a live load was restored"
)
let opening = section(player, from: "private func openPanel(", to: "private func closePanel()") ?? ""
let closing = section(player, from: "private func closePanel()", to: "private func refreshTracks()") ?? ""
let resolving = section(player, from: "private func resolveAndSwitchStream(", to: "private func resetRuntimeForIssuedSourceSwitch(") ?? ""
check.require(
    remoteHandling.contains("stepBackPanel()")
        && !remoteHandling.contains("case .quality where loadFailed:")
        && opening.contains("panelHistory.show(kind, from: showOptions ? panelKind : nil, invoking: invokingPanelRow")
        && opening.contains("$0.accessibilityID == identity && !$0.isHeader && $0.isEnabled")
        && resolving.contains("panelHistory.claimSelection(from: panelBeforeClaim, to: panelOwner)")
        && opening.contains("if showOptions && panelKind != kind && cancelPanelSelection() { return }")
        && opening.contains("failedEpisodeResolutionTarget == nil && sourcePanel")
        && closing.contains("showOptions = false")
        && closing.contains("return true")
        && closing.contains("cancelPanelSelection()") && closing.contains("movieFiles.cancel()")
        && closing.contains("TVSourcePanelPolicy.cancelSelection(")
        && closing.contains("failEpisodeResolutionIfCurrent(")
        && resolving.contains("guard !Task.isCancelled, admitsSourcePanelRow")
        && resolving.contains("sourceResolutionTask = nil\n            if !switchStream("),
    "Back and panel transitions retire late choices without cancelling a successful issue or an unrelated episode"
)
check.require(
    player.contains("!stillWatching && !showStreamQR && !loadFailed")
        && player.contains("if showingFailure || refinding { return failureAccessibilityItems }")
        && player.contains("if showingFailure || refinding { return failureAction.id }")
        && player.contains("if showingFailure || refinding {")
        && player.contains("case \"failure.retry\": handlePress(.playPause)")
        && player.contains("case \"failure.back\": handlePress(.menu)")
        && player.contains("default: handlePress(.select)"),
    "the failed player exposes only the visible recovery actions and no swipe-to-play controls"
)

let sourceRows = section(player, from: "private func sourceRows()", to: "private func playerSettingsRows()") ?? ""
check.require(
    sourceRows.contains("accessibilityID: \"sources.audio\"")
        && sourceRows.contains("accessibilityID: \"sources.quality\"")
        && sourceRows.contains("accessibilityID: \"sources.stream.\\(groupIdentity).\\(VXProbeRedaction.identityToken(stream.id))\"")
        && sourceRows.contains("accessibilityID: \"source-audio.auto\"")
        && sourceRows.contains("accessibilityID: \"source-audio.language.\\(lang.id)\""),
    "Sources and source-audio rows publish stable semantic identities"
)
check.require(
    sourceRows.components(separatedBy: "openPanel(.sources, preferredAccessibilityID: \"sources.audio\")").count >= 3,
    "Auto and language choices restore the Audio parent instead of the playing source"
)

let motionURL = root.appendingPathComponent("app/SourcesShared/ReducedMotion.swift")
let motionSource = (try? String(contentsOf: motionURL, encoding: .utf8)) ?? ""
let motion = section(motionSource, from: "@propertyWrapper\nstruct ReducedMotion: DynamicProperty {", to: "\n}") ?? ""
let controlButton = section(player, from: "private func ctrlButton(", to: "\n    }") ?? ""
check.require(
    player.contains("@ReducedMotion private var accessibilityReduceMotion")
        && motion.contains("@Environment(\\.accessibilityReduceMotion) private var system")
        && motion.contains("@Environment(\\.effectsMotionReduced) private var app")
        && motion.contains("var wrappedValue: Bool { system || app }")
        && player.contains(".transition(accessibilityReduceMotion ? .identity : .move(edge: .trailing))")
        && player.contains("if accessibilityReduceMotion {\n                            proxy.scrollTo(optionRow, anchor: .center)")
        && controlButton.contains(".scaleEffect(accessibilityReduceMotion ? 1.0 : "),
    "Reduce Motion suppresses panel movement, animated scrolling, and focus scaling"
)

let bridge = section(player, from: "// MARK: - Remote-catcher accessibility bridge", to: "private func timeString") ?? ""
check.require(
    bridge.contains("remoteAccessibilityItems")
        && bridge.contains("controlAccessibilityLabel")
        && bridge.contains("remoteAccessibilityActivate")
        && bridge.contains("remoteAccessibilityAdjust"),
    "the virtual accessibility tree mirrors labels, activation, and adjustable transport state"
)
check.require(
    player.contains("refreshPanelRowsPreservingAccessibilityFocus()")
        && player.contains("TVPlayerAccessibilityRowIdentityPolicy.restoredFocusIndex(")
        && !player.contains("panelRows = optionRows"),
    "every asynchronous panel snapshot is stabilized and restores the focused semantic row"
)
check.require(
    bridge.contains("if reconnecting { return PlayerTimeChrome.control(\"Reconnecting playback\") }")
        && bridge.contains("return PlayerTimeLabelCore.Words.device.loading(season: pending.meta.season ?? 0, episode: pending.meta.episode ?? 0)"),
    "episode loading and playback recovery publish status announcements"
)

// The catcher runs to the end of the file when no private extension follows it; a fixed-size tail of the file
// stopped covering it once the catcher grew.
let catcher = section(player, from: "private struct RemoteCatcher", to: "private extension")
    ?? player.range(of: "private struct RemoteCatcher").map { String(player[$0.lowerBound...]) } ?? ""
check.require(
    catcher.contains("ActionAccessibilityElement: UIAccessibilityElement")
        && catcher.contains("override func accessibilityActivate() -> Bool")
        && catcher.contains("override func accessibilityPerformEscape() -> Bool")
        && catcher.contains("override func accessibilityIncrement()")
        && catcher.contains("UIAccessibility.post(notification: .announcement"),
    "RemoteCatcher exposes activation, escape, adjustment, and edge-triggered announcements"
)
check.require(
    catcher.contains("case .select, .menu, .playPause:")
        && catcher.contains("case .upArrow, .downArrow, .leftArrow, .rightArrow:"),
    "the low-level remote press routing remains present"
)

let problemHost = (try? String(contentsOf: root.appendingPathComponent(
    "app/SourcesShared/PlaybackProblemControls.swift"), encoding: .utf8)) ?? ""
let touchPlayer = (try? String(contentsOf: root.appendingPathComponent(
    "app/Sources/PlayerScreen.swift"), encoding: .utf8)) ?? ""
let shortcut = section(player, from: "private var problemShortcutAvailable:", to: "private func handlePlaybackProblemPress") ?? ""
check.require(
    touchPlayer.contains("showEntry: false")
        && touchPlayer.contains("Label(problemRecorder.problemTitle")
        && touchPlayer.contains("Row(id: \"player.problem\", label: problemRecorder.problemTitle")
        && shortcut.contains("problemControlsAvailable && problemRecorder.offersTVShortcut(")
        && shortcut.contains("controlsHidden: controlsHidden || refinding")
        && player.contains("showEntry: problemShortcutAvailable")
        && player.contains("problemShortcutAvailable, canRecordPlaybackProblem() else { return false }")
        && player.contains("guard problemControlsAvailable, problemShortcutAvailable || problemRecorder.phase != .idle")
        && player.contains("OptionRow(accessibilityID: \"problem.open\""),
    "ordinary loading has no recorder overlay or Down action; settings, failures and active recordings stay accessible"
)
check.require(
    player.contains("private var downOpensBackups: Bool { showingFailure && canChooseLiveAlternative }")
        && player.contains("if type == .downArrow && downOpensBackups { return false }")
        && player.contains("case .downArrow where canChooseLiveAlternative: openLiveAlternatives()")
        && player.contains("case \"failure.alternatives\": openLiveAlternatives()")
        && player.contains("downOpensBackups: downOpensBackups")
        && problemHost.contains("if downOpensBackups {")
        && problemHost.contains("Label(recorder.problemTitle, systemImage: \"arrow.up\")"),
    "live failure keeps Down and the spoken backup action for channels, with Up for the recorder"
)

if check.failures > 0 {
    print("TV player accessibility contract failed: \(check.failures)")
    exit(1)
}
print("TV player accessibility contract passed")
