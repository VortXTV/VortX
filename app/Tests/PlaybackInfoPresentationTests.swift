import Foundation
import SwiftUI

// Compile the real readout with tiny controllable engines. A retry can reuse its logical token.
struct CoreStream: Equatable {
    struct Hints: Equatable { var videoSize: Int64? }
    let name: String?, description: String?
    var behaviorHints: Hints?
    var url: String?, mediaServerResumeID: String?
}
struct CoreStreamSourceGroup { var id = "a"; let addon: String; let streams: [CoreStream] }
enum PlaybackInstallation {
    static func token(for base: String, profile: String) -> String? { profile + base }
}
struct PlayerLoadToken: Equatable { var id = 1 }
@MainActor protocol PlayerEngine: AnyObject {
    var activeLoadToken: PlayerLoadToken? { get }
    func playbackStats() -> [(String, String)]
}
@MainActor final class AVPlayerEngineController: PlayerEngine {
    var activeLoadToken: PlayerLoadToken? = .init()
    var currentItemGeneration: UInt64 = 1
    var isPictureInPictureActive = false, isPictureInPictureTransitioning = false
    var reads = 0
    var duringRead: (() -> Void)?
    func playbackStats() -> [(String, String)] {
        reads += 1
        duringRead?()
        return [("Player", "AVPlayer"), ("Dropped", String(reads))]
    }
}
@MainActor final class MPVMetalViewController: PlayerEngine {
    var activeLoadToken: PlayerLoadToken? = .init()
    var playbackInfoGeneration: UInt64? = 1
    func playbackStats() -> [(String, String)] { [] }
}
@MainActor final class AetherEngineController: PlayerEngine {
    let pictureInPicture = AVPlayerEngineController()
    var activeLoadToken: PlayerLoadToken? = .init()
    var playbackInfoGeneration: UInt64? = 1
    func playbackStats() -> [(String, String)] { [] }
}

@main @MainActor enum PlaybackInfoPresentationTests {
    static func main() async throws {
        let first = AVPlayerEngineController(), other = AVPlayerEngineController()
        var visible: (any PlayerEngine)? = first
        let owner = PlaybackInfoOwner(first)!
        var shown: PlaybackInfoSample?
        let view = PlaybackInfoReadout(sample: .init(get: { shown }, set: { shown = $0 }), currentPlayer: { visible })
        func check(_ condition: Bool, _ description: String) {
            guard condition else { print("FAIL", description); exit(1) }
            print("PASS", description)
        }
        let stream = CoreStream(name: "https://example.invalid/private", description: "Example release")
        let group = CoreStreamSourceGroup(addon: "Sample provider", streams: [stream])
        let source = Dictionary(uniqueKeysWithValues: PlaybackInfo.sourceRows(
            title: "viewer@example.invalid", stream: stream, groups: [group]))
        check(source["Release"] == "Example release" && source["Add-on"] == "Sample provider"
              && source["Now playing"] == nil && !source.values.joined().contains("private"),
              "source context is distinct, filtered and preserves authored release and add-on")
        check(!PlaybackInfo.sourceRows(title: "/Users/private", stream: stream, groups: [group, group])
                .contains { $0.0 == "Add-on" || $0.0 == "Now playing" }, "ambiguous attribution and paths stay hidden")
        var resumed = stream
        resumed.mediaServerResumeID = "local-only"
        let alternative = CoreStreamSourceGroup(id: "b", addon: "Different provider", streams: [stream])
        let attached = PlaybackInfo.sourceRows(title: "", stream: resumed, groups: [alternative, group],
            installation: "pa", profile: "p")
        check(attached.contains { $0 == ("Add-on", "Sample provider") } && !attached.contains { $0.1 == "local-only" },
              "installed owner disambiguates a resumed stream without exposing its resume identifier")
        check(!PlaybackInfo.sourceRows(title: "", stream: stream, groups: [alternative],
            installation: "pa", profile: "p").contains { $0.0 == "Add-on" },
            "a new group cannot inherit an old owner’s attribution")
        let direct = URL(string: "https://example.invalid/play")!
        var directStream = stream
        directStream.url = direct.absoluteString
        let directGroup = CoreStreamSourceGroup(addon: "Direct source", streams: [directStream])
        let match = PlaybackInfo.sourceRows(title: "", stream: nil, groups: [directGroup], url: direct)
        check(match.contains { $0 == ("Add-on", "Direct source") } && !match.contains { $0.1.contains("https:") },
              "a unique direct resume preserves the source and keeps the playable URL private")
        check(PlaybackInfo.sourceRows(title: "", stream: nil, groups: [directGroup, directGroup], url: direct).isEmpty,
              "duplicate direct links do not imply one release or provider")
        var advertised = CoreStream(name: "15 Mbps", description: nil)
        func size() -> String? {
            PlaybackInfo.sourceRows(title: "", stream: advertised, groups: []).first { $0.0 == "Size" }?.1
        }
        check(size() == nil, "bitrate text cannot become a file size")
        advertised = CoreStream(name: "12 GiB", description: nil, behaviorHints: .init(videoSize: -1))
        check(size() == nil, "free-form sizes and non-positive byte counts are omitted")
        advertised.behaviorHints?.videoSize = 1_500_000_000
        check(size() == ByteCountFormatter.string(fromByteCount: 1_500_000_000, countStyle: .file),
              "file size uses only the structured byte count")
        check(first.reads == 0, "constructing the view does not start polling")
        check(view.refresh(owner) && first.reads == 1 && shown?.owner == owner, "live sample belongs to the mounted engine")
        visible = other
        check(!view.refresh(owner) && shown == nil && other.reads == 0, "a retired task cannot sample its successor")
        let successor = PlaybackInfoOwner(other)!
        check(view.refresh(successor) && shown?.owner == successor, "new player can take over on the same logical token")
        other.currentItemGeneration += 1
        check(!view.refresh(successor) && shown == nil, "a same-token physical replacement clears old readings")
        other.duringRead = { visible = nil }
        check(!view.refresh(PlaybackInfoOwner(other)!) && shown == nil, "a dismissal during sampling refuses publication")
        other.isPictureInPictureActive = true
        check(PlaybackInfoOwner(other) == nil, "PiP hides the readout without touching playback")
        other.isPictureInPictureActive = false
        other.activeLoadToken = nil
        check(PlaybackInfoOwner(other) == nil, "stopped playback has no owner")
        visible = first
        let task = Task { await view.observe(owner) }
        while first.reads == 1 { await Task.yield() }
        task.cancel()
        await task.value
        check(first.reads == 2, "cancelling a visible task stops the refresh loop immediately")
    }
}
