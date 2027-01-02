#if VORTX_AETHER_ENGINE
import Foundation

/// Opt-in, one physical load and one pending observation. Times use monotonic uptime.
/// No URLs, absolute media times, account, title or arbitrary strings enter the rolling log.
@MainActor
final class AetherPlaybackTrace {
    struct Input {
        let start: UInt64
        let reason: String
    }
    private struct Seek {
        let id: UInt64
        let start: UInt64
        let issued: UInt64
        var began: UInt64?
        var landing: (time: UInt64, position: Double)?
        var advanced = false
        var stall: UInt64?
        var bufferEnded = false
    }

    private let mount = UUID().uuidString
    private var startup: UInt64?
    private var pictureProbe: PlaybackPictureProbe?
    private var lastSample: UInt64?
    private var waitingSince: UInt64?

    private var seek: Seek?
    private let now: () -> UInt64
    private static let window: UInt64 = 20_000_000_000

    init(atLoad: Bool, now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        self.now = now
        if atLoad { startup = now() }
    }

    private static func milliseconds(_ later: UInt64, _ start: UInt64) -> UInt64 {
        later >= start ? (later - start) / 1_000_000 : 0
    }

    private func report(_ stage: String, _ fields: String) {
        VXProbe.log("aether", "mount=\(mount) seek=\(seek?.id ?? 0) stage=\(stage) \(fields)")
    }

    private static func safeRoute(_ route: String) -> String {
        ["software", "remoteBypass", "loopback", "audio"].contains(route) ? route : "unknown"
    }

    func firstFrame(route: String) {
        guard let start = startup else { return }
        startup = nil
        let stamp = now()
        pictureProbe = PlaybackPictureProbe()
        report("first-frame", "route=\(Self.safeRoute(route)) mount_ms=\(Self.milliseconds(stamp, start))")
    }

    /// HDMI can settle after first frame. Reuse clock callbacks for at most five readings
    /// (at startup, then roughly 2, 6, 15 and 60 seconds). Do not log identical samples.
    func samplePicture(_ player: any VortXAetherBridging) {
        guard let probe = pictureProbe, probe.take(at: now(), ready: !player.isSeeking) else { return }
        guard VXProbe.enabled else { pictureProbe = nil; return }
        if probe.finished { pictureProbe = nil }

        func range(_ value: String) -> String {
            ["sdr", "hdr10", "hdr10Plus", "hlg", "dolbyVision"].contains(value) ? value : "unknown"
        }
        let sample = player.playbackReadings ?? [:]
        let source = PlaybackInfo.resolution(player.videoWidth, player.videoHeight) ?? "unknown"
        let presented = PlaybackInfo.resolution(sample["presentationWidth"] as? Int ?? 0,
                                                sample["presentationHeight"] as? Int ?? 0) ?? "unknown"
        let route = Self.safeRoute(player.videoRoute)
        let master = route == "loopback" ? sample["servesMaster"] as? Bool : nil
        let profile = player.sourceDolbyVisionProfile?.intValue ?? 0
        let confidence = (sample["rangeConfirmed"] as? Bool).map { $0 ? "confirmed" : "sent" }
        let fields = "route=\(route) playlist=\(master.map { $0 ? "master" : "media" } ?? "unknown")"
            + " source=\(source) presentation=\(presented) input=\(range(player.sourceVideoFormat))"
            + " dv_profile=\((1...10).contains(profile) ? String(profile) : "unknown")"
            + " renderer=\(range(player.videoFormat)) confidence=\(confidence ?? "unknown")"
            + " " + PlaybackPictureProbe.display(metadata: sample["perFrameHDR"] as? Bool, view: player.view)
        if probe.changed(fields) { report("picture", fields) }
    }

    /// Bound the SDK snapshot to the first frame, a change in buffering, or one minute.
    /// This is independent of seeking. A clock tick is not evidence of a full buffer.
    func sampleCache(_ player: any VortXAetherBridging, waiting: Bool? = nil) {
        guard startup == nil else { return }
        let stamp = now()
        var why = lastSample == nil ? "first" : "minute"
        if let waiting {
            if waiting {
                guard waitingSince == nil else { return }
                waitingSince = stamp
                why = "wait"
            } else {
                guard let start = waitingSince else { return }
                waitingSince = nil
                why = "resumed waited_ms=\(Self.milliseconds(stamp, start))"
            }
        } else if let lastSample, Self.milliseconds(stamp, lastSample) < 60_000 { return }
        lastSample = stamp
        let sample = player.playbackReadings ?? [:]
        var fields = "route=\(Self.safeRoute(player.videoRoute)) reason=\(why)"
        let pos = player.currentTime
        if pos.isFinite && pos >= 0 { fields += String(format: " pos=%.2f", pos) }
        if let ahead = sample["contiguousBuffer"] as? Double, ahead.isFinite && ahead >= 0 {
            fields += String(format: " ahead=%.2f", ahead)
        }
        if let bytes = sample["cachedBytes"] as? Int64, bytes >= 0 { fields += " bytes=\(bytes)" }
        if let dropped = sample["dropped"] as? Int, dropped >= 0 { fields += " dropped=\(dropped)" }
        report("buffer", fields)
    }

    func retire(_ stage: String) {
        if let seek, seek.landing == nil { report(stage, "elapsed_ms=\(Self.milliseconds(now(), seek.start))") }
        seek = nil
    }

    func issue(_ id: UInt64, input: Input?, exact: Bool, target: Double, frontier: Double) {
        retire("replaced")
        let issued = now(), start = input?.start ?? issued
        let reason: String
        switch input?.reason {
        case "skip", "skip-intro", "skip-recap", "skip-credits", "skip-preview": reason = "skip"
        case "automatic-skip": reason = "auto-skip"
        case "chapter", "chapter-previous", "chapter-next": reason = "chapter"
        case "watch-party", "watch-party-sync": reason = "party"
        case "scrub": reason = "scrub"
        case "restart": reason = "restart"
        case "relative": reason = "relative"
        default: reason = "other"
        }
        // The reported frontier is only an estimate. It cannot prove the target is resident.
        let range = frontier.isFinite && frontier > 0 ? (target > frontier ? "beyond" : "below") : "unknown"
        seek = Seek(id: id, start: start, issued: issued)
        report("issue", "kind=\(reason) exact=\(exact) frontier=\(range) handler_ms=\(Self.milliseconds(issued, start))")
    }

    func observe(_ phase: VortXAetherSeekPhase, target: Double, rendered: Double) {
        guard let current = seek, current.landing == nil else { return }
        let stamp = now()
        switch phase {
        case .began:
            guard current.began == nil else { return }
            seek?.began = stamp
            report("began", "queue_ms=\(Self.milliseconds(stamp, current.issued))")
        case .rejected: retire("rejected")
        case .superseded: retire("superseded")
        case .stalled:
            report("seek-stalled", "elapsed_ms=\(Self.milliseconds(stamp, current.start))")
        case .landed:
            let delta = (rendered - target) * 1000
            guard let began = current.began, rendered >= 0, delta.isFinite else { return }
            let offset = abs(delta) <= 86_400_000 ? String(Int(delta.rounded())) : "unknown"
            seek?.landing = (stamp, rendered)
            report("rendered", "elapsed_ms=\(Self.milliseconds(stamp, current.start)) engine_ms=\(Self.milliseconds(stamp, began)) offset_ms=\(offset)")
        }
    }

    func advancing(_ seconds: Double) {
        guard let landing = seek?.landing, seek?.advanced == false, seconds > landing.position else { return }
        seek?.advanced = true
        report("advancing", "after_land_ms=\(Self.milliseconds(now(), landing.time))")
    }

    /// Separate the first buffer interval beginning within 20 s *after* rendering.
    /// This records proximity, not causation. Loading or waiting for a seek never qualifies.
    func buffering(_ waiting: Bool) {
        guard let landing = seek?.landing, startup == nil, seek?.bufferEnded == false else { return }
        let stamp = now()
        if let start = seek?.stall {
            guard !waiting else { return }
            report("post-land-buffer-end", "buffer_ms=\(Self.milliseconds(stamp, start))")
            seek?.bufferEnded = true
        } else if waiting, stamp >= landing.time, stamp - landing.time <= Self.window {
            seek?.stall = stamp
            report("post-land-buffer", "after_land_ms=\(Self.milliseconds(stamp, landing.time))")
        }
    }
}
#endif
