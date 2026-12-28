import Combine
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
    var route = "HDMI"
    var outputChange: Int?
    var input: PlaybackMeterInput? = .init(path: .direct, revision: 0, running: true)
    func playbackStats(readMeter: ((PlaybackMeterInput) -> Void)?) -> [(String, String)] {
        if let input { readMeter?(input) }
        return playbackStats()
    }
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
    func playbackStats(readMeter: ((PlaybackMeterInput) -> Void)?) -> [(String, String)] { [] }
}
@MainActor final class AetherEngineController: PlayerEngine {
    let pictureInPicture = AVPlayerEngineController()
    var activeLoadToken: PlayerLoadToken? = .init()
    var playbackInfoGeneration: UInt64? = 1
    func playbackStats() -> [(String, String)] { [] }
    func playbackStats(readMeter: ((PlaybackMeterInput) -> Void)?) -> [(String, String)] { [] }
}

@main @MainActor enum PlaybackInfoPresentationTests {
    static func main() async throws {
        let first = AVPlayerEngineController(), other = AVPlayerEngineController()
        var visible: (any PlayerEngine)? = first
        let owner = PlaybackInfoOwner(first)!
        var shown: PlaybackInfoSample?
        var outputChanged: (@MainActor () -> Void)?
        var stops = 0
        let view = PlaybackInfoReadout(sample: .init(get: { shown }, set: { shown = $0 }),
                                       outputRows: { stamp in
            if let outputChange = first.outputChange { stamp(outputChange) }
            return [("Output route", first.route)]
        }, observeOutput: { changed in
            outputChanged = changed
            return AnyCancellable { stops += 1; outputChanged = nil }
        }, currentPlayer: { visible })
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
        check(outputChanged == nil, "one-off snapshots install no route observer")
        let watched = PlaybackMeterHistory()
        first.input?.bytes = 1_000_000
        let task = Task { await view.observe(owner, history: watched) }
        while first.reads == 1 { await Task.yield() }
        let start = ProcessInfo.processInfo.systemUptime
        first.input?.bytes = 2_000_000
        func hasRate(_ now: Double) -> Bool {
            watched.sample(first.input!, output: ["Output route=HDMI"], now: now, thermal: .nominal)
                .flatMap(\.rows).contains { $0.id == "Player input" }
        }
        check(outputChanged != nil && hasRate(start + 1), "only an active session observes output changes")
        outputChanged?()
        check(!hasRate(start + 2), "same-type device swaps still retire the previous rate")
        task.cancel()
        await task.value
        check(first.reads == 2, "cancelling a visible task stops the refresh loop immediately")
        check(outputChanged == nil && stops == 1, "cancellation removes the output observer exactly once")
        let history = PlaybackMeterHistory()
        first.input?.bytes = 4_000_000
        func values() -> [PlaybackInfo.Row] { shown?.sections.flatMap(\.rows) ?? [] }
        check(view.refresh(owner, history: history, now: 0) && values().contains { $0.id == "Thermal state" },
              "the existing playback panel presents real on-demand measurements")
        first.input?.bytes = 5_000_000
        check(view.refresh(owner, history: history, now: 1) &&
              values().contains { $0.id == "Player input" && $0.value == "8.00 Mb/s" },
              "panel history uses the preceding sample")
        first.outputChange = 9176135
        check(view.refresh(owner, history: history, now: 1.5) && !values().contains { $0.id == "Player input" } &&
              !String(describing: shown).contains("9176135"), "a same-class output change resets history without exposing its stamp")
        first.route = "Bluetooth"
        check(view.refresh(owner, history: history, now: 1.75) && !values().contains { $0.id == "Player input" },
              "the rendered history resets when output routing changes")
        first.input = nil
        check(view.refresh(owner, history: history, now: 2) && !values().contains { $0.id == "Player input" },
              "missing observations clear rendered rates")
        first.input = .init(path: .direct, revision: 0, running: true)
        first.input?.bytes = 9_000_000
        check(view.refresh(owner, history: history, now: 3) && !values().contains { $0.id == "Player input" },
              "restored permission starts over without inferring a rate across absence")
        first.duringRead = { first.currentItemGeneration += 1 }
        check(!view.refresh(owner, history: history, now: 4) && shown == nil,
              "a physical replacement during sampling cannot leak old meter values")
    }
}
