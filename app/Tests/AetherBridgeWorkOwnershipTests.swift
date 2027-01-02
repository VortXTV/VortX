import AppKit
import Foundation

// Complete maintained bridge adapter under test; only its internal engine wrapper is synthetic.
struct VortXAetherTrack {
    let id: Int; let title: String; let language: String; let codec: String
    let channels: Int; let isDefault: Bool; let isForced: Bool
}
enum VortXAetherState { case idle, loading, playing, paused, seeking, ended, failed(String) }
@MainActor final class VortXAetherPlayer {
    static var latest: VortXAetherPlayer!
    static var builtFeatures: [String] { ["DolbyVisionStillReshaping"] }
    var scrubEnabled = false
    var stills = [Double]()
    var periodicDecoder: CheckedContinuation<Void, Never>?
    func scrubImage(at seconds: Double) async -> CGImage? {
        precondition(periodicDecoder == nil)
        stills.append(seconds)
        return nil
    }
    func playbackStill(at seconds: Double) async -> CGImage? {
        stills.append(seconds)
        await withCheckedContinuation { periodicDecoder = $0 }
        precondition(Task.isCancelled)
        periodicDecoder = nil
        return nil
    }
    init() throws { Self.latest = self }
    let view = NSView()
    var onState: ((VortXAetherState) -> Void)?
    var onTime: ((Double) -> Void)?
    var onDuration: ((Double) -> Void)?
    var onBuffering: ((Bool) -> Void)?
    var onBufferedPosition: ((Double) -> Void)?
    var onTracksChanged: (() -> Void)?
    var onFirstFrame: (() -> Void)?
    var onSeekEvent: ((UInt64, VortXAetherSeekPhase, Double, Double) -> Void)?
    var onSubtitleText: ((String?) -> Void)?
    var loads: [URL] = [], seeks: [Double] = [], exactSeeks: [Bool] = []
    var suspendsLoads = false
    var onLoadStarted: (() -> Void)?
    var beforeEngineEntry: (() -> Void)?
    var continuations: [URL: CheckedContinuation<Void, Never>] = [:]
    var requestedAudioDelaySeconds = 0.0
    var needsForegroundVideoRestore = false
    func restoreForegroundVideo() async throws {}
    func installEngineLog(_ receive: @escaping @Sendable (String) -> Void) {}
    func load(url: URL, headers: [String: String]?, live: Bool, startPosition: Double?, autoplay: Bool,
              audioDelaySeconds: Double, preferredAudioLanguages: [String], cache: VortXAetherCacheHint? = nil, admission: (() -> Bool)? = nil) async throws {
        beforeEngineEntry?()
        guard admission?() != false else { throw CancellationError() }
        requestedAudioDelaySeconds = audioDelaySeconds
        loads.append(url)
        if suspendsLoads {
            await withCheckedContinuation { continuation in
                continuations[url] = continuation
                onLoadStarted?()
            }
        } else { onLoadStarted?() }
    }
    func finish(_ url: URL) { continuations.removeValue(forKey: url)!.resume() }
    func play() {}
    func pause() {}
    var stops = 0
    func stop() {
        stops += 1
        onTime?(999)
        onState?(.ended)
    }
    var onSeek: (() -> Void)?
    func seek(to seconds: Double, exact: Bool) async { seeks.append(seconds); exactSeeks.append(exact); onSeek?() }
    func setRate(_ rate: Double) {}
    func setVideoSize(_ mode: String) {}
    func setAudioDelay(_ seconds: Double) { requestedAudioDelaySeconds = seconds }
    var volume = 1.0, currentTime = 0.0, duration = 100.0, bufferedPosition = 0.0
    var canSeek = true, isSeeking = false
    // Outcome policy is tested against the actual wrapper in AetherPlayerObservationTests.
    var positionIsSettled: Bool { !isSeeking }
    var audioTracks: [VortXAetherTrack] = [], subtitleTracks: [VortXAetherTrack] = []
    var activeAudioTrackID: Int?, activeSubtitleTrackID: Int?
    func selectAudioTrack(id: Int) {}
    func selectSubtitleTrack(id: Int) {}
    func clearSubtitle() {}
    var activeSecondarySubtitleTrackID: Int?
    func selectSecondarySubtitleTrack(id: Int) { activeSecondarySubtitleTrackID = id }
    func clearSecondarySubtitle() { activeSecondarySubtitleTrackID = nil }
    func removeExternalSubtitleTrack(id: Int) {}
    var localCommits: [URL] = []
    func selectLocalSubtitle(url: URL, title: String, lang: String, secondary: Bool,
        permitsPreparation: @MainActor () -> Bool, permitsCommit: @MainActor () -> Bool, committedTrack: @MainActor (Int) -> Void, finishedCommit: @MainActor () -> Void) async throws {
        guard permitsPreparation() else { throw CancellationError() }
        await Task.yield()
        guard !Task.isCancelled, permitsCommit() else { throw CancellationError() }
        defer { finishedCommit() }
        localCommits.append(url)
        committedTrack(100000 + localCommits.count)
    }
    func selectSidecarSubtitle(url: URL, headers: [String: String]?) {}
    func setSubtitleDelay(_ seconds: Double) {}
    var videoWidth = 0, videoHeight = 0
    var videoFrameRate: Double?
    var videoDynamicRange = "unknown"
    var mediaChapters: [[String: Any]] = []
    var videoFormat = "sdr", sourceVideoFormat = "sdr", audioDelivery = "pcm", videoRoute = "fake"
    var keepsPlayingInBackground = true
    var sourceDolbyVisionProfile: Int?
    var playbackReadings: [String: Any] = [:]
    var videoDecoder: String?, audioDecoder: String?
    var isDolbyVisionPresented = false
}
@MainActor final class Receipt<Value: Sendable> {
    var results: [Value] = []
    var waiter: CheckedContinuation<Value, Never>?
    func record(_ value: Value) { results.append(value); waiter?.resume(returning: value); waiter = nil }
    func value() async -> Value {
        if let value = results.last { return value }
        return await withCheckedContinuation { waiter = $0 }
    }
}
@main @MainActor enum AetherBridgeWorkOwnershipTests {
    static var checks = 0
    static let sourceA = URL(string: "https://example.invalid/A")!
    static let sourceB = URL(string: "https://example.invalid/B")!
    static func check(_ condition: Bool, _ message: String) {
        precondition(condition, message); checks += 1; print("PASS \(message)")
    }
    static func issue(_ bridge: any VortXAetherBridging, _ url: URL) -> Receipt<Int> {
        let result = Receipt<Int>()
        bridge.load(url: url, headers: nil, live: false, startPosition: nil, autoplay: true) {
            result.record($0?.code ?? 0)
        }
        return result
    }
    final class Flag { var allowed = true }
    static func main() async throws {
        do {
            let bridge = try VortXAetherBridgePlayer.makePlayer()
            let fake = VortXAetherPlayer.latest!
            fake.scrubEnabled = true
            _ = await issue(bridge, sourceA).value()
            bridge.requestPlaybackStill?(at: 30, current: { true }) { _ in preconditionFailure() }
            for _ in 0..<150 where fake.periodicDecoder == nil { try await Task.sleep(for: .milliseconds(10)) }
            check(fake.stills == [30], "one background decoder owns the playhead")
            bridge.requestScrubImage?(at: 88, current: { true }) { _ in preconditionFailure() }
            bridge.requestPlaybackStill?(at: 60, current: { true }) { _ in preconditionFailure() }
            fake.periodicDecoder?.resume()
            for _ in 0..<150 where fake.stills.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
            check(fake.stills == [30, 88], "a drag preempts the decoder, waits for release and cannot be replaced by a timer")
            bridge.cancelLoad()
        }
        do {
            let bridge = try VortXAetherBridgePlayer.makePlayer()
            let fake = VortXAetherPlayer.latest!
            let flag = Flag()
            bridge.prepareAudioDelayForNextLoad? { flag.allowed ? 0.4 : 0 }
            let retry = issue(bridge, sourceA)
            check(await retry.value() == 0 && bridge.requestedAudioDelaySeconds == 0.4,
                  "the admitted request reaches the load options")
            bridge.cancelLoad()
            bridge.setAudioDelay(-0.8)
            check(bridge.requestedAudioDelaySeconds == 0 && fake.requestedAudioDelaySeconds == 0.4,
                  "a retired session cannot expose its delay or receive a live change")
            let next = issue(bridge, sourceB)
            check(await next.value() == 0 && bridge.requestedAudioDelaySeconds == 0,
                  "the delay is consumed once")
            bridge.prepareAudioDelayForNextLoad? { flag.allowed ? 0.9 : 0 }
            let retired = issue(bridge, sourceA)
            flag.allowed = false
            check(await retired.value() == 0 && bridge.requestedAudioDelaySeconds == 0,
                  "authority is checked when the engine opens the queued request")
            bridge.prepareAudioDelayForNextLoad? { 1.3 }
            bridge.cancelLoad()
            let replacement = issue(bridge, sourceB)
            check(await replacement.value() == 0 && bridge.requestedAudioDelaySeconds == 0,
                  "a cancelled opening cannot transfer delay to another file")
        }
        do {
            let bridge = try VortXAetherBridgePlayer.makePlayer(); let fake = VortXAetherPlayer.latest!
            let flag = Flag()
            bridge.authoriseNextLoad? { flag.allowed }
            let refused = issue(bridge, sourceA)
            flag.allowed = false
            check(await refused.value() == VortXAetherBridgeErrorCode.cancelled.rawValue && fake.loads.isEmpty,
                  "a queued load loses its original admission before reaching the engine")
            flag.allowed = true
            fake.beforeEngineEntry = { flag.allowed = false }
            bridge.authoriseNextLoad? { flag.allowed }
            let expired = issue(bridge, sourceA)
            check(await expired.value() == VortXAetherBridgeErrorCode.cancelled.rawValue && fake.loads.isEmpty,
                  "an engine must get the original admission to recheck after route discovery")
            fake.beforeEngineEntry = nil
            bridge.authoriseNextLoad? { true }
            let current = issue(bridge, sourceB)
            check(await current.value() == 0 && fake.loads == [sourceB], "replacement uses its own admission")
        }
        do {
            let bridge = try VortXAetherBridgePlayer.makePlayer(); let fake = VortXAetherPlayer.latest!
            bridge.keepsPlayingInBackground = false
            check(!fake.keepsPlayingInBackground && !bridge.keepsPlayingInBackground,
                  "bridge hands an off background choice to the engine wrapper")
            bridge.keepsPlayingInBackground = true
            check(fake.keepsPlayingInBackground, "bridge hands an on background choice to the engine wrapper")
        }
        do {
            let bridge = try VortXAetherBridgePlayer.makePlayer(); let fake = VortXAetherPlayer.latest!
            let completion = issue(bridge, sourceA); bridge.stop()
            check(await completion.value() == VortXAetherBridgeErrorCode.cancelled.rawValue, "pre-start cancellation completes exactly once as cancelled")
            check(fake.loads.isEmpty && completion.results.count == 1, "cancelled queued load never reaches internal engine")
        }
        do {
            let bridge = try VortXAetherBridgePlayer.makePlayer(); let fake = VortXAetherPlayer.latest!
            let staleSeek = Receipt<Bool>()
            bridge.seek(to: 80, exact: true) { staleSeek.record(true) }
            let loaded = issue(bridge, sourceB); _ = await loaded.value()
            check(fake.seeks.isEmpty && staleSeek.results.isEmpty, "queued old-generation seek cannot mutate or complete against successor load")
            let valid = Receipt<Bool>(); bridge.seek(to: 20, exact: false) { valid.record(true) }
            check(await valid.value() && fake.seeks == [20], "current-generation seek still reaches engine and completes")
            let exact = Receipt<Bool>(); bridge.seek(to: 92.5, exact: true) { exact.record(true) }
            check(await exact.value() && fake.seeks == [20, 92.5] && fake.exactSeeks == [false, true],
                  "the bridge hands a scrub's keyframe seek and a skip's exact seek to the engine unchanged")
            let obsolete = Receipt<Bool>(), final = Receipt<Bool>()
            bridge.seek(to: 25, exact: false) { obsolete.record(true) }
            bridge.seek(to: 35, exact: true) { final.record(true) }
            check(await final.value() && fake.seeks == [20, 92.5, 35] && fake.exactSeeks.last == true
                    && obsolete.results.isEmpty, "a burst forwards only the latest queued intent and precision")
        }
        do {
            let bridge = try VortXAetherBridgePlayer.makePlayer(); let fake = VortXAetherPlayer.latest!
            _ = await issue(bridge, sourceA).value()
            guard let seek = bridge.seekReporting else { print("FAIL missing seek evidence"); exit(1) }
            var phases: [VortXAetherSeekPhase] = []
            let done = Receipt<Bool>()
            fake.onSeek = { fake.onSeekEvent?(11, .began, 10, 0) }
            seek(10, true, { phase, _, _ in phases.append(phase) }, { done.record(true) })
            fake.onSeekEvent?(10, .began, 10, 0)
            fake.onSeekEvent?(10, .landed, 10, 10)
            check(await done.value() && phases == [.began], "an unrelated same-target event cannot bind a queued command")
            fake.onSeekEvent?(10, .landed, 10, 10)
            fake.onSeekEvent?(11, .stalled, 10, 0)
            fake.onSeekEvent?(11, .landed, 10, 10)
            fake.onSeekEvent?(11, .landed, 10, 10)
            check(phases == [.began, .stalled, .landed], "stalled seek admits a single late landing for its own SDK ticket")
            let stale = fake.onSeekEvent
            let again = Receipt<Bool>()
            seek(10, false, { phase, _, _ in phases.append(phase) }, { again.record(true) })
            _ = await again.value()
            _ = await issue(bridge, sourceB).value()
            stale?(11, .landed, 10, 10)
            check(phases.last == .began, "captured seek outcome cannot cross replacement")
            bridge.stop()
        }
        do {
            let bridge = try VortXAetherBridgePlayer.makePlayer(); let fake = VortXAetherPlayer.latest!
            bridge.seek(to: 75, exact: false, completion: nil); bridge.stop()
            let loaded = issue(bridge, sourceB); _ = await loaded.value()
            check(fake.seeks.isEmpty, "stop retires a queued seek before replacement")
        }
        do {
            let bridge = try VortXAetherBridgePlayer.makePlayer(); let fake = VortXAetherPlayer.latest!
            fake.suspendsLoads = true
            let flag = Flag(), started = Receipt<Bool>(), events = Receipt<Bool>()
            fake.onLoadStarted = { started.record(true) }
            bridge.onTime = { _ in events.record(true) }
            bridge.onState = { _, _ in events.record(true) }
            bridge.onFirstFrame = { events.record(true) }
            bridge.authoriseNextLoad? { flag.allowed }
            let pending = issue(bridge, sourceA); _ = await started.value()
            fake.playbackReadings = ["dropped": 3]
            check(bridge.playbackReadings?["dropped"] as? Int == 3, "the admitted bridge exposes playback measurements")
            fake.onTime?(1)
            let sought = Receipt<Bool>()
            bridge.seek(to: 25, exact: false) { sought.record(true) }
            flag.allowed = false
            check(bridge.playbackReadings?.isEmpty == true, "revocation hides playback measurements before load completion")
            fake.currentTime = 25
            fake.onTime?(2); fake.onState?(.ended); fake.onFirstFrame?()
            let leaked = events.results.count != 1 || bridge.currentTime != 0
            fake.finish(sourceA)
            let result = await pending.value()
            fake.onTime?(3); fake.onState?(.ended); fake.onFirstFrame?()
            check(!leaked && events.results.count == 1 && fake.stops == 1 && fake.seeks.isEmpty && sought.results.isEmpty
                  && result == VortXAetherBridgeErrorCode.cancelled.rawValue,
                  "revocation inside a suspended load suppresses progress, end, frame and pending seek before and after completion")
        }
        do {
            let bridge = try VortXAetherBridgePlayer.makePlayer(); let fake = VortXAetherPlayer.latest!
            fake.suspendsLoads = true
            let flag = Flag(), started = Receipt<Bool>()
            fake.onLoadStarted = { started.record(true) }
            bridge.authoriseNextLoad? { flag.allowed }
            let pending = issue(bridge, sourceA); _ = await started.value()
            flag.allowed = false
            fake.finish(sourceA)
            check(await pending.value() == VortXAetherBridgeErrorCode.cancelled.rawValue && fake.stops == 1,
                  "revoked physical session retires on completion even without a player callback")
        }
        do {
            let bridge = try VortXAetherBridgePlayer.makePlayer(); let fake = VortXAetherPlayer.latest!
            let flag = Flag(), checked = Receipt<Bool>()
            bridge.authoriseNextLoad? {
                if !flag.allowed { checked.record(true) }
                return flag.allowed
            }
            _ = await issue(bridge, sourceA).value()
            fake.onSeek = { checked.record(false) }
            bridge.seek(to: 90, exact: true, completion: nil)
            flag.allowed = false
            check(await checked.value() && fake.seeks.isEmpty && fake.stops == 1,
                  "a queued seek checks its lease again after dispatch")
            bridge.seek(to: 80, exact: false, completion: nil)
            for _ in 0..<20 { await Task.yield() }
            check(fake.seeks.isEmpty, "a retired protected session cannot seek with its admission now absent")
        }
        do {
            let bridge = try VortXAetherBridgePlayer.makePlayer(); let fake = VortXAetherPlayer.latest!
            fake.suspendsLoads = true
            let flag = Flag()
            bridge.authoriseNextLoad? { flag.allowed }
            let startedA = Receipt<Bool>(); fake.onLoadStarted = { startedA.record(true) }
            let completionA = issue(bridge, sourceA); _ = await startedA.value()
            flag.allowed = false
            let startedB = Receipt<Bool>(); fake.onLoadStarted = { startedB.record(true) }
            let completionB = issue(bridge, sourceB); _ = await startedB.value()
            fake.finish(sourceB)
            check(await completionB.value() == 0, "successor completion reports success")
            fake.finish(sourceA)
            check(await completionA.value() == VortXAetherBridgeErrorCode.cancelled.rawValue, "late predecessor success reports cancellation")
            fake.currentTime = 45
            check(fake.stops == 1 && bridge.currentTime == 45, "late revoked predecessor cannot stop an admitted successor")
            check(completionA.results.count == 1 && completionB.results.count == 1, "both load generations finish exactly once")
        }
        do {
            let bridge = try VortXAetherBridgePlayer.makePlayer(); let fake = VortXAetherPlayer.latest!
            _ = await issue(bridge, sourceA).value()
            let result = Receipt<Bool>()
            bridge.selectLocalSubtitle(url: URL(fileURLWithPath: "/synthetic-local.srt"), title: "English", lang: "eng", secondary: false,
                permitsPreparation: { true }, permitsCommit: { true }, committedTrack: { _ in }, finishedCommit: {}) { result.record($0) }
            bridge.clearSubtitle()
            check(!(await result.value()) && fake.localCommits.isEmpty,
                  "Off retires a queued prepared subtitle before native commit")
            let current = Receipt<Bool>()
            bridge.selectLocalSubtitle(url: URL(fileURLWithPath: "/synthetic-local.srt"), title: "English", lang: "eng", secondary: false,
                permitsPreparation: { true }, permitsCommit: { true }, committedTrack: { _ in }, finishedCommit: {}) { current.record($0) }
            check(await current.value() && fake.localCommits.count == 1,
                  "current local subtitle completes only after underlying preparation commits")
            let denied = Receipt<Bool>()
            bridge.selectLocalSubtitle(url: URL(fileURLWithPath: "/denied-local.srt"), title: "English", lang: "eng", secondary: false,
                permitsPreparation: { true }, permitsCommit: { false }, committedTrack: { _ in }, finishedCommit: {}) { denied.record($0) }
            check(!(await denied.value()) && fake.localCommits.count == 1,
                  "revoked original caller permit cannot commit an already prepared subtitle")
        }
        print("\(checks) bridge ownership checks passed against complete maintained adapter")
    }
}
