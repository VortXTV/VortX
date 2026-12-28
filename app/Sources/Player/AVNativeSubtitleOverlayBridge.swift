import AVFoundation
import CoreMedia
import Foundation

/// AVFoundation uses one notification for both audible and legible changes. Only the
/// acknowledgement of our exact audio pick may leave the caption transaction untouched.
struct AVAudioCaptionSnapshot {
    let audio: Int?
    let subtitle: Int?
    let group: ObjectIdentifier?
    let generation: UInt64
    let mount: UInt64
    let revision: UInt64
    let alignment: UInt64

    func matches(audio: Int?, subtitle: Int?, group: ObjectIdentifier?, generation: UInt64, mount: UInt64,
                 revision: UInt64, alignment: UInt64) -> Bool {
        self.audio == audio && self.subtitle == subtitle && self.group == group && self.generation == generation &&
            self.mount == mount && self.revision == revision && self.alignment == alignment
    }
}

/// Uses AVFoundation's selected WebVTT rendition and cue clock, but renders through the app's existing
/// styled overlay. Never selects a track, downloads subtitles, or changes global accessibility settings.
@MainActor
final class AVNativeSubtitleOverlayBridge: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    static func canRenderInline(pipActive: Bool, pipTransitioning: Bool, externalPlayback: Bool) -> Bool {
        !pipActive && !pipTransitioning && !externalPlayback
    }
    private weak var item: AVPlayerItem?
    private let option: AVMediaSelectionOption?
    let output = AVPlayerItemLegibleOutput()
    private var active = true
    private(set) var followsControls = false
    private let render: (String?) -> Void

    init(item: AVPlayerItem, option: AVMediaSelectionOption?, render: @escaping (String?) -> Void) {
        self.item = item
        self.option = option
        self.render = render
        super.init()
        output.advanceIntervalForDelegateInvocation = 0
        // Fail open until AVFoundation actually vends text; an unsupported/no-output rendition remains native.
        output.suppressesPlayerRendering = false
        output.setDelegate(self, queue: .main)
        item.add(output)
    }

    func owns(item: AVPlayerItem, option: AVMediaSelectionOption) -> Bool {
        active && self.item === item && self.option == option
    }

    func invalidate() {
        guard active else { return }
        active = false // Fences callbacks already queued on the main delegate queue.
        followsControls = false
        render(nil)
        output.suppressesPlayerRendering = false
        output.setDelegate(nil, queue: nil)
        item?.remove(output)
        item = nil
    }

    /// Check placement before the plain-text overlay loses the attributed runs.
    nonisolated private static func canMove(_ values: [NSAttributedString]) -> Bool {
        guard values.count == 1, let value = values.first, (1...4096).contains(value.length) else { return false }
        let positioning = [kCMTextMarkupAttribute_VerticalLayout, kCMTextMarkupAttribute_Alignment,
                           kCMTextMarkupAttribute_TextPositionPercentageRelativeToWritingDirection,
                           kCMTextMarkupAttribute_OrthogonalLinePositionPercentageRelativeToWritingDirection,
                           kCMTextMarkupAttribute_WritingDirectionSizePercentage]
        var allowed = true
        value.enumerateAttributes(in: NSRange(location: 0, length: value.length)) { attributes, _, stop in
            if positioning.contains(where: { attributes[NSAttributedString.Key($0 as String)] != nil }) {
                allowed = false
                stop.pointee = true
            }
        }
        return allowed
    }

    nonisolated func legibleOutput(_ output: AVPlayerItemLegibleOutput,
                                   didOutputAttributedStrings strings: [NSAttributedString],
                                   nativeSampleBuffers nativeSamples: [Any], forItemTime itemTime: CMTime) {
        // Only immutable Sendable values enter the actor closure, not attributed strings/native buffers.
        let outputID = ObjectIdentifier(output)
        let hasNativeSamples = !nativeSamples.isEmpty
        let movable = !hasNativeSamples && Self.canMove(strings)
        let hasText = !hasNativeSamples && strings.contains { $0.length > 0 }
        // Each attributed cue has its own drawing state. A drawing-only sign may overlap dialogue.
        let text = hasText ? strings.map { PlainCaptionText.display($0.string) }
            .filter { !$0.isEmpty }.joined(separator: "\n") : ""
        // AVFoundation delivers every delegate message on the .main queue installed above. Keep the
        // renderer handoff synchronous; an asynchronous hop could let a stale cue race item teardown.
        MainActor.assumeIsolated {
            guard active, outputID == ObjectIdentifier(self.output), item != nil else { return }
            guard !hasNativeSamples else { invalidate(); return } // Never hide an unsupported bitmap stream.
            if hasText {
                // Suppress BEFORE drawing: exactly one renderer owns this selected rendition.
                self.output.suppressesPlayerRendering = true
            }
            followsControls = movable
            render(text.isEmpty ? nil : text)
        }
    }

    nonisolated func outputSequenceWasFlushed(_ output: AVPlayerItemOutput) {
        let outputID = ObjectIdentifier(output)
        MainActor.assumeIsolated {
            guard active, outputID == ObjectIdentifier(self.output) else { return }
            followsControls = false
            render(nil) // Seeks/direction changes must not retain the previous cue.
        }
    }
}
