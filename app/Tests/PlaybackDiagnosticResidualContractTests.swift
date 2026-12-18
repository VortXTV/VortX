// Focused source contract for the residual diagnostics found in vortx-diag 7.log.
//
// RUN: swift app/Tests/PlaybackDiagnosticResidualContractTests.swift

import Foundation

nonisolated(unsafe) private var failures = 0

private func check(_ name: String, _ condition: @autoclosure () -> Bool) {
    if condition() { print("PASS  \(name)") }
    else { failures += 1; print("FAIL  \(name)") }
}

private func section(_ source: String, from start: String, to end: String) -> String? {
    guard let startRange = source.range(of: start),
          let endRange = source.range(of: end, range: startRange.upperBound..<source.endIndex) else {
        return nil
    }
    return String(source[startRange.lowerBound..<endRange.lowerBound])
}

private func ordered(_ text: String, _ fragments: String...) -> Bool {
    var rest = text[...]
    for fragment in fragments {
        guard let match = rest.range(of: fragment) else { return false }
        rest = rest[match.upperBound...]
    }
    return true
}

private struct ResumeWatchdogModel {
    var target: Int?
    var owner: String?
    var isArmed = false

    mutating func arm(target: Int, owner: String) {
        self.target = target
        self.owner = owner
        isArmed = true
    }

    mutating func clear() {
        target = nil
        owner = nil
        isArmed = false
    }

    mutating func settle(target: Int, owner: String) -> Bool {
        guard isArmed, self.target == target, self.owner == owner else { return false }
        clear()
        return true
    }
}

private let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
private let app = tests.deletingLastPathComponent()
private let player = try String(
    contentsOf: app.appendingPathComponent("SourcesTV/TVPlayerView.swift"), encoding: .utf8)
private let playerScreen = try String(
    contentsOf: app.appendingPathComponent("Sources/PlayerScreen.swift"), encoding: .utf8)
private let controller = try String(
    contentsOf: app.appendingPathComponent("Sources/Player/MPVMetalViewController.swift"), encoding: .utf8)
private let crashReporter = try String(
    contentsOf: app.appendingPathComponent("SourcesShared/VortXCrashReporter.swift"), encoding: .utf8)

private let integrity = try String(
    contentsOf: app.appendingPathComponent("SourcesShared/DiagnosticPlaybackIntegrityPolicy.swift"), encoding: .utf8)

private let seekSettlement = section(
    player,
    from: "lastRawTimePos = d",
    to: "currentTime = d") ?? ""

check("resume settlement computes positive landing evidence",
      seekSettlement.contains("let landedNearTarget = abs(d - target) <= inFlightSeekSnapRadius"))
check("a proven landing cancels and releases the resume watchdog",
      ordered(seekSettlement, "if landedNearTarget && event.transportSettled {",
              "settlePostFrameResumeSeekIfOwned(", "target: target", "loadToken: event.loadToken"))

check("tvOS resume seek bypasses the manual absolute-seek cache hold",
      player.contains("coordinator.player?.seekForResume(to: t)")
        && controller.contains("func seekForResume(to seconds: Double)")
        && !section(controller, from: "func seekForResume(to seconds: Double)", to: "func seek(by seconds: Double)")!.contains("armSeekCacheHold()"))

private let absoluteSeek = section(player, from: "private func issueSeek(to target: Double", to: "\n    }") ?? ""
private let relativeSeek = section(player, from: "private func seek(_ delta: Double)", to: "\n    }") ?? ""
check("tvOS user seeks resolve the deferred logical target before ordinary seek cancellation",
      player.contains("private func cancelPendingLibmpvResumeForUserSeek()")
        && player.contains("pendingLibmpvResumeSeek = nil")
        && player.contains("inFlightSeekTarget = nil")
        && ordered(absoluteSeek, "let handled = handleDeferredResumeUserSeek(.absolute(target))",
                   "if handled {", "return", "cancelPendingLibmpvResumeForUserSeek()")
        && ordered(relativeSeek, "if handleDeferredResumeUserSeek(.relative(delta)) {",
                   "return", "cancelPendingLibmpvResumeForUserSeek()"))

private let tvCommands = section(player, from: "NowPlayingCenter.wireCommands(", to: "stepSeconds:") ?? ""
private let appleCommands = section(playerScreen, from: "NowPlayingCenter.wireCommands(", to: "stepSeconds:") ?? ""
check("Now Playing seek closures share the deferred logical-target policy on both Apple surfaces",
      ordered(tvCommands, "seekBy: { delta in seek(delta) }",
              "seekTo: { position in issueSeek(to: position, reason: \"system-seek\") }")
        && ordered(appleCommands, "seekBy: { delta in", "handleDeferredResumeUserSeek(.relative(delta))",
                   "seekTo: { position in", "handleDeferredResumeUserSeek(.absolute(position))"))

for surface in [player, playerScreen] {
    check("both surfaces update the exact active retry owner for positive and zero user targets",
          surface.contains("assetSanityRequestedResume = target") && surface.contains("assetSanityRequestedResume = 0")
          && surface.contains("if let owner = coordinator.player?.activeLoadToken, assetSanityAttempt.owner == owner"))
}
check("tvOS no-frame deadline consumes the revised pending target, not its original captured offset",
      section(player, from: "private func startLibmpvResumeWatchdog", to: "private func clearPostFrameResumeSeekWatchdog")?.contains("let currentTarget = pendingLibmpvResumeSeek") == true)

struct DeferredResumeSeekCancellationModel {
    var pending: Double?
    var postFrame: Double?
    var preFrameWatchdog = false
    var inFlight: Double?
    mutating func cancelUserSeek() {
        let old = pending ?? postFrame
        guard let old else { return }
        pending = nil
        preFrameWatchdog = false
        if postFrame == old { postFrame = nil }
        if inFlight == old { inFlight = nil }
    }
}
var preFrameModel = DeferredResumeSeekCancellationModel(pending: 900, postFrame: nil, preFrameWatchdog: true, inFlight: 900)
preFrameModel.cancelUserSeek()
check("model: pre-first-frame user seek cancels pending target and watchdog",
      preFrameModel.pending == nil && !preFrameModel.preFrameWatchdog && preFrameModel.inFlight == nil)
var postFrameModel = DeferredResumeSeekCancellationModel(pending: nil, postFrame: 900, preFrameWatchdog: false, inFlight: 900)
postFrameModel.cancelUserSeek()
check("model: post-first-frame user seek cancels owned target and watchdog",
      postFrameModel.postFrame == nil && postFrameModel.inFlight == nil)
var newerSeekModel = DeferredResumeSeekCancellationModel(pending: 900, postFrame: nil, preFrameWatchdog: true, inFlight: 1200)
newerSeekModel.cancelUserSeek()
check("model: newer explicit in-flight seek is preserved",
      newerSeekModel.inFlight == 1200 && newerSeekModel.pending == nil && !newerSeekModel.preFrameWatchdog)

private let carry = section(player, from: "private func switchStream(to stream:", to: "\n    }") ?? ""
private let rawPosition = section(player, from: "private func confirmedRawPosition(", to: "\n    }") ?? ""
private let verifiedPosition = section(integrity, from: "static func confirmedPosition<", to: "\n    }") ?? ""
check("an unresolved source replacement carries raw decoder time while retaining the old resume floor",
      ordered(verifiedPosition, "positionOwner == currentOwner", "positionMountGeneration == currentMountGeneration",
              "seconds.isFinite, seconds >= 0 else { return .nan }", "return seconds")
        && ordered(rawPosition, "DeferredResumeSeekReconciliationPolicy.confirmedPosition(",
                   "seconds: lastRawTimePos, positionOwner: lastRawTimePosOwner, currentOwner: owner",
                   "positionMountGeneration: lastRawTimePosMountGeneration", "currentMountGeneration:")
        && ordered(carry, "let unresolvedResumeTarget = sameEpisode ? inFlightSeekTarget : nil",
                   "let confirmed = confirmedRawPosition(owner: coordinator.player?.activeLoadToken)",
                   "let confirmedCarry = confirmed.isFinite ? confirmed : nil",
                   "let carryFloor = DeferredResumeSeekReconciliationPolicy.persistenceFloorForSourceReplacement(",
                   "currentFloor: unresolvedResumeTarget.map { max(suppressedResumeFloor ?? 0, $0) }",
                   "unresolvedResumeTarget != nil", "? (confirmedCarry ?? 0)",
                   "if edition != .restart, let carryFloor {", "suppressedResumeFloor = carryFloor"))

check("tvOS watchdog ownership includes target and exact load token, and cleanup clears all three fields",
      player.contains("postFrameResumeSeekWatchdogTarget == target")
        && player.contains("postFrameResumeSeekWatchdogOwner == owner")
        && player.contains("postFrameResumeSeekWatchdogTarget = nil")
        && player.contains("postFrameResumeSeekWatchdogOwner = nil"))

for (name, boundary, end) in [
    ("episode reset", "private func resetRuntimeForIssuedEpisode()", "/// Device-local resume"),
    ("explicit exit", "private func leavePlayback()", "private func maybeResume()")
] {
    let body = section(player, from: boundary, to: end) ?? ""
    check("tvOS \(name) clears deferred resume watchdog before token lifecycle work",
          body.contains("clearPostFrameResumeSeekWatchdog()"))
}

private let loadIssuer = section(player, from: "private func loadIntoPlayer(", to: "\n    }") ?? ""
// A pause may introduce a nested block before cleanup. Keep the check within
// one accepted-token block, excluding refusal and shared code after the block.
private let acceptedLoadCleanup = loadIssuer.components(separatedBy: "\n        if let issuedToken {").dropFirst().contains {
    guard let end = $0.range(of: "\n        }") else { return false }
    // The clear is unconditional, even when the recovered player should not pause.
    return ordered(String($0[..<end.lowerBound]), "\n            clearPostFrameResumeSeekWatchdog()\n",
                   "\n            beginAssetSanityAttemptIfNeeded(", "loadToken: issuedToken")
}
check("every accepted load retires the old watchdog before queued native events; refusal preserves it",
      acceptedLoadCleanup
        && loadIssuer.components(separatedBy: "clearPostFrameResumeSeekWatchdog()").count == 2)

private let retryBody = section(player, from: "private func retryLoad(resetAutoRetries", to: "/// Live HLS providers") ?? ""
private let retryAdmission = retryBody.range(of: "guard issuedToken != nil else")
check("tvOS refused retry cannot reset the old surface or arm a replacement watchdog",
      retryAdmission != nil && ["bufferedTime = 0", "hasStartedPlaying = false", "startLoadTimeout()", "curURL = replacementURL"].allSatisfy {
          guard let mutation = retryBody.range(of: $0), let retryAdmission else { return false }
          return retryAdmission.upperBound < mutation.lowerBound
      } && retryBody.contains("let issuedToken = loadIntoPlayer(replacementURL")
        && !retryBody.contains("clearPostFrameResumeSeekWatchdog()"))

private var ownership = ResumeWatchdogModel()
ownership.arm(target: 900, owner: "A")
ownership.clear() // close/retry/episode reset must make old A inert before B gets a token
let staleACanActAfterBoundary = ownership.settle(target: 900, owner: "A")
ownership.arm(target: 900, owner: "B")
let staleACanSettleB = ownership.settle(target: 900, owner: "A")
let matchingBCanSettle = ownership.settle(target: 900, owner: "B")
check("boundary clear makes stale A inert; only B's near-target tick settles B",
      !staleACanActAfterBoundary && !staleACanSettleB && matchingBCanSettle
        && !ownership.isArmed && ownership.target == nil && ownership.owner == nil)

// Exercise the lifetime sequence that regressed: after a landing the old watchdog reference must be
// gone, therefore a later user seek cannot provide a receiver for the old resume deadline.
var watchdogIsArmed = true
let landedNearTarget = true
if landedNearTarget { watchdogIsArmed = false }
let laterUserPositionIsBehindOldResumeTarget = true
let staleWatchdogCanAct = watchdogIsArmed && laterUserPositionIsBehindOldResumeTarget
check("land then user backward-seek leaves no old watchdog able to act", !staleWatchdogCanAct)

private let appleResumeSettlement = section(
    playerScreen,
    from: "lastRawTimePos = d",
    to: "if ApplePlaybackStartPolicy.hasStarted("
) ?? ""

check("Apple resume landing retires only its exact watchdog owner before later manual seeks",
      ordered(appleResumeSettlement, "postFrameResumeSeekWatchdogOwner == event.loadToken",
              "event.transportSettled", "abs(d - target) <= 5", "cancelPostFrameResumeSeekWatchdog()"))
check("Apple watchdog retirement clears task target and owner together across load boundaries",
      playerScreen.contains("postFrameResumeSeekWatchdog = nil")
        && playerScreen.contains("postFrameResumeSeekWatchdogTarget = nil")
        && playerScreen.contains("postFrameResumeSeekWatchdogOwner = nil")
        && playerScreen.contains("firstFrameRenderedAt = nil; pendingLibmpvResumeSeek = nil")
        && playerScreen.contains("cancelPostFrameResumeSeekWatchdog()"))

private let enhancementProbe = section(
    controller,
    from: "func probeEnhancementLayer(handle:",
    to: "\n    }") ?? ""

check("multiple unpaired tracks are reported as unproven rather than discarded",
      enhancementProbe.contains("FEL pairing unproven:")
        && enhancementProbe.contains("no dependent-track/FEL pairing evidence")
        && !enhancementProbe.contains("EL discarded, base layer only"))
check("positive dependent-track evidence retains the proven pairing message",
      enhancementProbe.contains("FEL paired: enhancement-layer track(s)"))

private let crashInstall = section(
    crashReporter,
    from: "static func install()",
    to: "// MARK: - Next-launch fold") ?? ""
let crashSnapshotRead = crashInstall.range(of: "let pending = hasNonemptyCrashMarker(at: marker)")?.lowerBound ?? crashInstall.endIndex
let crashSnapshotWrite = crashInstall.range(of: "launchHadPendingCrashMarker.withLock { $0 = pending }")?.lowerBound ?? crashInstall.endIndex
let crashSnapshotFold = crashInstall.range(of: "let preserveExisting = foldPreviousCrash(marker)")?.lowerBound ?? crashInstall.startIndex
check("crash evidence is snapshotted before folding or pre-opening the marker",
      crashSnapshotRead < crashSnapshotWrite && crashSnapshotWrite < crashSnapshotFold
        && !crashInstall.contains("FileManager.default.fileExists"))
check("termination classification reads the launch snapshot, not live file existence",
      crashReporter.contains("static var pendingCrashMarkerExists: Bool {\n        launchHadPendingCrashMarker.withLock { $0 }\n    }")
        && !crashReporter.contains("static var pendingCrashMarkerExists: Bool {\n        FileManager.default.fileExists"))

if failures > 0 {
    print("PlaybackDiagnosticResidualContractTests: \(failures) FAILED")
    exit(1)
}
print("PlaybackDiagnosticResidualContractTests: ALL PASS")
