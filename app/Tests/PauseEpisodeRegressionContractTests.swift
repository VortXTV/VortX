import Foundation

@main
@MainActor
private enum PauseEpisodeRegressionContractTests {
    private static var failures = 0

    private static func check(_ name: String, _ condition: @autoclosure () -> Bool) {
        if condition() { print("PASS  \(name)") }
        else { failures += 1; print("FAIL  \(name)") }
    }

    static func main() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let controller = try String(contentsOf: app.appendingPathComponent("Sources/Player/MPVMetalViewController.swift"), encoding: .utf8)
        let player = try String(contentsOf: app.appendingPathComponent("SourcesTV/TVPlayerView.swift"), encoding: .utf8)
        let root = try String(contentsOf: app.appendingPathComponent("SourcesTV/RootTabView.swift"), encoding: .utf8)

        // A drop-buffers command can manufacture EOF. The current low-level path
        // disables the seekable cache and issues the exact seek under the same lock.
        let reanchor = controller.components(separatedBy: "private func issueCacheReanchorSeek(").last?
            .components(separatedBy: "\n    }").first ?? ""
        let guardedSeek = reanchor.components(separatedBy: "loadTokenLock.lock()").last?
            .components(separatedBy: "let optionStatus = ").last ?? ""
        check("only issue the exact reanchor when the cache setting was accepted",
              !controller.contains("no-osd drop-buffers")
                && reanchor.contains("loadTokenLock.lock()")
                && guardedSeek.hasPrefix("mpv_set_property_string(handle, \"demuxer-seekable-cache\", \"no\")")
                && guardedSeek.contains("let commandResult = optionStatus < 0 ? optionStatus : mpv_command_string(\n            handle, \"no-osd seek \\(flight.targetArgument) absolute+exact\")")
                && guardedSeek.contains("seekSettlement.completeIssue(settlementLease, accepted: commandResult >= 0)"))
        let terminal = controller.components(separatedBy: "private func emitEndFileEOF(").last?
            .components(separatedBy: "\n    }").first ?? ""
        check("a real owned EOF retires cache maintenance and reaches the UI",
              !controller.contains("consumeSyntheticEOF")
                && !controller.contains("synthetic EOF suppressed")
                && controller.contains("emitEndFileEOF(loadToken: loadToken, seekEvidence: seekEvidence)")
                && terminal.contains("self.acceptsCurrentTerminalSeekEvent(seekEvidence, owner: loadToken)")
                && terminal.contains("self.finishCacheFlushFlight(self.cacheFlushFlight.reset(owner: loadToken))")
                && terminal.contains("propertyName: MPVProperty.endFileEof,")
                && terminal.contains("data: exhaustion, loadToken: loadToken"))

        check("exact pending episode reentry preserves the active resolution",
              player.contains("pending.meta.videoId == v.id")
                && player.contains("!pending.terminal")
                && player.contains("pending resolution retained"))

        guard let receiptWrite = root.range(of: "playbackCloseReceipt = receiptState.close(requestID: requestID)"),
              let nilWrite = root.range(of: "request = nil", range: receiptWrite.upperBound..<root.endIndex) else {
            check("close publishes receipt before request nil", false)
            finish()
            return
        }
        check("close publishes receipt before request nil", receiptWrite.lowerBound < nilWrite.lowerBound)
        check("player exit uses deterministic presenter close",
              root.contains("presenter.close(requestID: req.id)"))

        finish()
    }

    private static func finish() {
        guard failures == 0 else {
            print("PauseEpisodeRegressionContractTests: \(failures) FAILED")
            exit(1)
        }
        print("PauseEpisodeRegressionContractTests: ALL PASS")
    }
}
