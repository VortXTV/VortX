import Foundation

// Source contracts for the binge handoff: resume ownership after an advance, the first-frame and audio
// receipts, and the release diagnostics that time the next episode's open. PlayerScreen and the mpv controller
// cannot compile standalone, so these checks read the production files.
//
// Run: scripts/test-binge-handoff.sh

private func source(_ root: URL, _ path: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
}

private func region(_ text: String, from start: String, to end: String) -> String {
    guard let a = text.range(of: start),
          let b = text.range(of: end, range: a.upperBound..<text.endIndex) else { return "" }
    return String(text[a.lowerBound..<b.lowerBound])
}

private func precedes(_ text: String, _ first: String, _ second: String) -> Bool {
    guard let a = text.range(of: first),
          let b = text.range(of: second, range: a.upperBound..<text.endIndex) else { return false }
    return a.upperBound <= b.lowerBound
}

@main
private enum BingeHandoffWiringTests {
    static func main() {
        var passed = 0
        var failed = 0
        func expect(_ condition: Bool, _ name: String) {
            if condition {
                passed += 1
            } else {
                failed += 1
                print("FAIL  \(name)")
            }
        }
        let root = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first
            ?? FileManager.default.currentDirectoryPath)
        let player = source(root, "app/Sources/PlayerScreen.swift")
        expect(!player.isEmpty, "the production player source is readable")

        // Resume ownership after an advance. The launch resume belongs to the episode the viewer opened.
        expect(
            player.contains("private var episodeResumeOrigin: Double {")
                && player.contains("RetryResumeTargetPolicy.episodeOrigin(")
                && player.contains("pendingAdvanceResume: pendingAdvance?.requestedResume")
                && player.contains("committedAdvanceResume: committedAdvanceResume")
                && player.contains("launchResume: resumeSeconds"),
            "the episode origin prefers the issued advance's own requested start over the launch resume"
        )
        let retry = region(player, from: "private func retryResumeTarget(", to: "/// Every accepted same-source reload")
        expect(
            retry.contains("fallbackResumeSeconds: midPlayFailureResume ?? episodeResumeOrigin")
                && !retry.contains("?? resumeSeconds"),
            "retryResumeTarget falls back to the issued episode's start, not the launch resume"
        )
        expect(
            player.contains("requestedResume: es.resume")
                && player.contains("let requestedResume: Double"),
            "an advance records its own requested start"
        )
        let commit = region(player, from: "private func commitPendingAdvanceOnFirstFrame(", to: "/// FOREGROUND RECONCILE")
        expect(
            precedes(commit, "let acceptedSubtitleTimingScope", "pendingAdvance = nil")
                && commit.contains("committedAdvanceResume = pending.requestedResume"),
            "the first-frame commit keeps the advanced episode's start as the episode origin"
        )
        let load = region(player, from: "let requestedResumeOrigin = live ? 0 : (", to: "if pendingAdvance != nil {\n            pendingAdvance?.loadToken = issuedToken")
        expect(
            load.contains("resumeOrigin ?? avSurfaceResumeOrigin ?? (hasStartedPlaying ? currentTime : episodeResumeOrigin)")
                && precedes(load, "let priorSurfaceResumeOrigin = avSurfaceResumeOrigin", "avSurfaceResumeOrigin = requestedResumeOrigin")
                && load.contains("if issuedToken == nil { avSurfaceResumeOrigin = priorSurfaceResumeOrigin }"),
            "a load the player did not issue leaves the playing file's surface origin in place"
        )
        expect(
            !player.contains("(avSurfaceResumeOrigin ?? resumeSeconds)")
                && !player.contains(".resumeOrigin(avSurfaceResumeOrigin ?? resumeSeconds)")
                && !player.contains("?? (hasStartedPlaying ? currentTime : resumeSeconds)"),
            "no surface or asset check falls back to the launch resume after an advance"
        )

        // The first-frame line names the framed load's own requested start. It printed the launch resume, so
        // every advanced episode logged the launch episode's offset (2026-12-13: E17 logged resume=865.031s
        // while it started at 0).
        let firstFrame = region(player, from: "format: \"first frame position=%.3fs", to: "autoSkipDelaySeconds > 0")
        expect(
            firstFrame.contains("avSurfaceResumeOrigin ?? episodeResumeOrigin")
                && !firstFrame.contains("resumeSeconds,"),
            "the first-frame line prints the issued load's requested start, not the launch resume"
        )

        print(failed == 0 ? "ALL PASS (\(passed) checks)" : "FAILED \(failed) of \(passed + failed) checks")
        if failed > 0 { exit(1) }
    }
}
