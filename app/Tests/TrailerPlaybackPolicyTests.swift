import Foundation

// Exercise lease and retry admission using only synchronous, local listener receipts.
@MainActor
final class VXTrailerNetworkOwner {
    static let test = VXTrailerNetworkOwner()
    static func shared() -> VXTrailerNetworkOwner { test }
    var registrations = [(String, String, UInt64)]()
    var starts = 0
    func startLease(_ lease: UInt64, userAgent: String,
                    completion: (UInt64, UInt16, Bool) -> Void, failure: (UInt64) -> Void) {
        starts += 1
        completion(lease, UInt16(8200 + starts), true)
    }
    func registerUpstreamURL(_ url: String, userAgent: String, leaseID: UInt64) {
        registrations.append((url, userAgent, leaseID))
    }
    func stopLease(_ lease: UInt64) {}
    func drainLease(_ lease: UInt64) {}
}

enum YouTubeDirectResolver {
    static func requiredUserAgent(for url: URL) -> String { url.lastPathComponent }
}

@main
enum TrailerPlaybackPolicyTests {
    @MainActor
    static func main() async {
        // Both the success and failure of asynchronous rebind belong to the stall that requested it.
        let stalled = TrailerStallRetry(position: 36.5)
        precondition(stalled.stillNeeded(at: 36.5, active: true, paused: false, seeking: false))
        precondition(!stalled.stillNeeded(at: 36.5, active: true, paused: true, seeking: false))
        precondition(!stalled.stillNeeded(at: 36.5, active: true, paused: false, seeking: true))
        precondition(!stalled.stillNeeded(at: 36.5, active: false, paused: false, seeking: false))
        precondition(!stalled.stillNeeded(at: 36.52, active: true, paused: false, seeking: false))
        precondition(!stalled.stillNeeded(at: 8, active: true, paused: false, seeking: false))
        precondition(!stalled.stillNeeded(at: .nan, active: true, paused: false, seeking: false))
        let probe = TrailerVideoProgress<Int>()
        // Advancing audio alone cannot reveal or unmute a preview.
        func tick(_ time: Double, _ count: UInt64, owner: Int = 1, active: Bool = true,
                  position: Double? = nil) -> TrailerVideoProgress<Int>.Action {
            probe.observe(owner: owner, seconds: position ?? time, drawables: count,
                          uptime: time, active: active)
        }
        precondition(tick(0, 11) == .waiting)
        precondition(tick(1, 11) == .waiting)
        precondition(tick(2, 26) == .moving)
        for i in 3...7 { precondition(tick(Double(i), 26) == .waiting) }
        precondition(tick(8, 26) == .recover)
        // A user pause, menu, background or seek must clear stale observation time.
        for i in 9...20 { precondition(tick(Double(i), 26, active: false) == .waiting) }
        precondition(tick(21, 26) == .waiting)
        precondition(tick(22, 30) == .moving)
        precondition(tick(23, 30, position: 100) == .waiting)
        precondition(tick(24, 30, position: 0) == .waiting)
        precondition(tick(50, 30) == .waiting)
        for i in 51...55 { precondition(tick(Double(i), 30) == .waiting) }
        precondition(tick(56, 30) == .stop)
        precondition(tick(57, 30) == .waiting)
        // A newly mounted clip gets its own baseline and bounded recovery.
        precondition(tick(58, 96, owner: 2) == .waiting)
        for i in 59...79 { precondition(tick(Double(i), 96, owner: 2, position: 58) == .waiting) }
        for i in 80...85 { precondition(tick(Double(i), 96, owner: 2) == .waiting) }
        precondition(tick(86, 96, owner: 2) == .recover)
        precondition(tick(87, 106, owner: 2) == .moving)
        precondition(tick(88, 110, owner: 2, position: .nan) == .waiting)

        let proxy = VXTrailerProxy.shared
        let owner = proxy.registerOwner()!
        let candidate = proxy.registerOwner()!
        let video = URL(string: "https://fixture.googlevideo.com/video")!
        let audio = URL(string: "https://fixture.googlevideo.com/audio")!
        func warm(_ id: UInt64) -> VXTrailerPreparedURLs? {
            proxy.prepareIfReady(video: video, audio: audio, owner: id)
        }
        precondition(warm(owner) == nil)
        let first = await proxy.prepare(video: video, audio: audio, owner: owner)
        precondition(first.video?.host == "127.0.0.1" && first.audio?.port == first.video?.port)
        let retry = warm(owner)
        precondition(retry?.video == first.video && retry?.audio == first.audio)
        precondition(warm(candidate) == nil)
        let other = await proxy.prepare(video: video, audio: nil, owner: candidate)
        precondition(other.video == first.video && other.audio == nil)
        precondition(VXTrailerNetworkOwner.test.starts == 1)
        precondition(VXTrailerNetworkOwner.test.registrations.map { $0.1 } ==
                     ["video", "audio", "video", "audio", "video"])
        proxy.release(owner: owner)
        precondition(warm(owner) == nil && warm(candidate) != nil)
        proxy.invalidate()
        precondition(warm(candidate) == nil)
        let rebound = await proxy.prepare(video: video, audio: audio, owner: candidate)
        precondition(rebound.video?.port != first.video?.port && warm(candidate)?.video == rebound.video)
        proxy.release(owner: candidate)
        print("Trailer video progress, bounded recovery and proxy admission passed")
    }
}
