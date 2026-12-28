import AVFoundation
import CoreMedia
import Foundation

@main
enum AVNativeSubtitleOverlayBridgeTests {
    @MainActor
    static func main() throws {
        for active in [false, true] {
            for transitioning in [false, true] {
                for external in [false, true] {
                    precondition(AVNativeSubtitleOverlayBridge.canRenderInline(
                        pipActive: active, pipTransitioning: transitioning, externalPlayback: external)
                        == (!active && !transitioning && !external), "PiP/AirPlay must keep native captions")
                }
            }
        }
        let external = AVAudioCaptionSnapshot(audio: 2, subtitle: nil, group: nil, generation: 4, mount: 5, revision: 6, alignment: 7)
        precondition(external.matches(audio: 2, subtitle: nil, group: nil, generation: 4, mount: 5, revision: 6, alignment: 7))
        let group = NSObject()
        let identity = ObjectIdentifier(group)
        precondition(!external.matches(audio: 2, subtitle: nil, group: identity, generation: 4, mount: 5, revision: 6, alignment: 7))
        let audio = AVAudioCaptionSnapshot(audio: 2, subtitle: 3, group: identity, generation: 4, mount: 5, revision: 6, alignment: 7)
        precondition(audio.matches(audio: 2, subtitle: 3, group: identity, generation: 4, mount: 5, revision: 6, alignment: 7))
        precondition(!audio.matches(audio: 2, subtitle: nil, group: identity, generation: 4, mount: 5, revision: 6, alignment: 7))
        precondition(!audio.matches(audio: 2, subtitle: 3, group: identity, generation: 4, mount: 5, revision: 7, alignment: 7))
        precondition(!audio.matches(audio: 2, subtitle: 3, group: identity, generation: 4, mount: 5, revision: 6, alignment: 8))
        precondition(!audio.matches(audio: 2, subtitle: 3, group: identity, generation: 9, mount: 5, revision: 6, alignment: 7))
        precondition(!audio.matches(audio: 2, subtitle: 3, group: identity, generation: 4, mount: 6, revision: 6, alignment: 7))
        precondition(!audio.matches(audio: 1, subtitle: 3, group: identity, generation: 4, mount: 5, revision: 6, alignment: 7))
        let item = AVPlayerItem(url: URL(string: "https://example.invalid/test.m3u8")!)
        var rendered: [String?] = []
        let bridge = AVNativeSubtitleOverlayBridge(item: item, option: nil) { rendered.append($0) }
        precondition(!bridge.output.suppressesPlayerRendering, "No text evidence: retain native fallback")
        let bridgeSource = try String(contentsOfFile: "app/Sources/Player/AVNativeSubtitleOverlayBridge.swift", encoding: .utf8)
        precondition(bridgeSource.contains("output.setDelegate(self, queue: .main)"),
                     "Synchronous main-actor callbacks require the explicit AVFoundation main delegate queue")
        precondition(!bridgeSource.contains("@preconcurrency AVPlayerItemLegibleOutputPushDelegate"),
                     "Delegate isolation uses explicit witnesses across SDKs, not an ineffective inherited Sendable annotation")
        let unrelated = AVPlayerItemLegibleOutput()
        bridge.legibleOutput(unrelated, didOutputAttributedStrings: [NSAttributedString(string: "stale")],
                             nativeSampleBuffers: [], forItemTime: .zero)
        precondition(rendered.isEmpty, "Wrong output may not publish")
        bridge.legibleOutput(bridge.output, didOutputAttributedStrings: [NSAttributedString(string: "Line one"), NSAttributedString(string: "Line two")],
                             nativeSampleBuffers: [], forItemTime: .zero)
        precondition(bridge.output.suppressesPlayerRendering, "Native renderer must be suppressed before overlay")
        precondition(rendered.last! == "Line one\nLine two", "Publish one current cue snapshot, not an accumulating list")
        precondition(!bridge.followsControls, "A native cue pair stays together")
        bridge.legibleOutput(bridge.output, didOutputAttributedStrings: [NSAttributedString(string: "Plain")],
                             nativeSampleBuffers: [], forItemTime: .zero)
        precondition(bridge.followsControls, "Plain native text can clear the controls")
        bridge.legibleOutput(bridge.output, didOutputAttributedStrings: [
            NSAttributedString(string: #"{\an8}{\i1}Look {here}{\i0}{\p1}m 0 0{\c&HFF&}l 3 4{\p0}\Nnext\hline"#)
        ], nativeSampleBuffers: [], forItemTime: .zero)
        guard rendered.last! == "Look {here}\nnext line" else {
            print("FAIL native plain-text overlay displayed ASS control codes or removed literal braces")
            exit(1)
        }
        bridge.legibleOutput(bridge.output, didOutputAttributedStrings: [NSAttributedString(string: #"{\pos(10,2)}"#)],
                             nativeSampleBuffers: [], forItemTime: .zero)
        precondition(rendered.last! == nil && bridge.output.suppressesPlayerRendering)
        bridge.legibleOutput(bridge.output, didOutputAttributedStrings: [
            NSAttributedString(string: #"{\p1}m 0 0 l 3 4"#), NSAttributedString(string: "Dialogue")
        ], nativeSampleBuffers: [], forItemTime: .zero)
        guard rendered.last! == "Dialogue" else {
            print("FAIL a drawing swallowed a separate simultaneous dialogue cue")
            exit(1)
        }
        for key in [kCMTextMarkupAttribute_VerticalLayout, kCMTextMarkupAttribute_Alignment,
                    kCMTextMarkupAttribute_TextPositionPercentageRelativeToWritingDirection,
                    kCMTextMarkupAttribute_OrthogonalLinePositionPercentageRelativeToWritingDirection,
                    kCMTextMarkupAttribute_WritingDirectionSizePercentage] {
            let positioned = NSMutableAttributedString(string: "Plain")
            positioned.addAttribute(NSAttributedString.Key(key as String), value: 85, range: NSRange(location: 2, length: 1))
            bridge.legibleOutput(bridge.output, didOutputAttributedStrings: [positioned],
                                 nativeSampleBuffers: [], forItemTime: .zero)
            precondition(!bridge.followsControls && rendered.last! == "Plain",
                         "A placement attribute on any run excludes the whole cue from automatic movement")
        }
        bridge.outputSequenceWasFlushed(bridge.output)
        precondition(rendered.last! == nil, "Seek flush clears old cue")
        bridge.legibleOutput(bridge.output, didOutputAttributedStrings: [], nativeSampleBuffers: [], forItemTime: .zero)
        precondition(rendered.last! == nil, "Empty update clears expired cue")
        bridge.invalidate()
        precondition(!bridge.output.suppressesPlayerRendering && !item.outputs.contains(bridge.output))
        let count = rendered.count
        bridge.legibleOutput(bridge.output, didOutputAttributedStrings: [NSAttributedString(string: "late")],
                             nativeSampleBuffers: [], forItemTime: .zero)
        bridge.outputSequenceWasFlushed(bridge.output)
        bridge.invalidate()
        precondition(rendered.count == count, "Retired callbacks and repeated teardown are inert")
        let bitmap = AVNativeSubtitleOverlayBridge(item: item, option: nil) { rendered.append($0) }
        bitmap.legibleOutput(bitmap.output, didOutputAttributedStrings: [], nativeSampleBuffers: [1], forItemTime: .zero)
        precondition(!bitmap.output.suppressesPlayerRendering && !item.outputs.contains(bitmap.output), "Unsupported payload returns to native")
        let engine = try String(contentsOfFile: "app/Sources/Player/AVPlayerEngine.swift", encoding: .utf8)
        precondition(engine.contains("self.itemGeneration == generation, !self.externalSubActive"))
        precondition(engine.contains("if active { invalidateNativeSubtitleOverlay() }"))
        let teardownStart = engine.range(of: "private func teardownObservers() {")!.lowerBound
        let teardownEnd = engine.range(of: "private func installPlayheadReceiptObserver()")!.lowerBound
        let teardown = engine[teardownStart..<teardownEnd]
        precondition(teardown.contains("externalSubtitleSettlement.clear()"))
        precondition(teardown.contains("invalidateNativeSubtitleOverlay()"))
        precondition(engine.contains("if hadNativeOverlay, !externalSubActive { subtitleOverlay?.setText(nil) }"))
        precondition(engine.contains("$0.delivery == .webVTT"))
        precondition(engine.contains("externalPlayback: player.isExternalPlaybackActive"))
        precondition(engine.contains("player.observe(\\.isExternalPlaybackActive"))
        let pipStart = engine.range(of: "private func publishPictureInPictureState()")!.lowerBound
        let pipEnd = engine.range(of: "private func pictureInPictureGeneration(")!.lowerBound
        precondition(engine[pipStart..<pipEnd].contains("refreshNativeSubtitleOverlay(for: item)"))
        print("PASS native subtitle bridge: renderer exclusion, cue replacement/expiry, flush, stale callback fences, unsupported fallback, engine wiring")
    }
}
