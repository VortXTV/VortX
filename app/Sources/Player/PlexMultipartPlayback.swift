import Foundation

/// The decoder retains its ordinary physical clock and load provenance. Only
/// the user-facing controls and events cross into the edition's clock.
@MainActor
protocol PlexMultipartDecoder: AnyObject {
    var activeLoadToken: PlayerLoadToken? { get }
    var playDelegate: MPVPlayerDelegate? { get }
    var multipartPlayback: PlexMultipartPlayback? { get set }
    var playbackPositionSeconds: Double { get }
    func mediaDurationSeconds() -> Double
    func loadPlexPart(_ url: URL, origin: Double) -> PlayerLoadToken
    func seek(to seconds: Double)
    func seekForResume(to seconds: Double)
    func ownsLoadResumeOrigin(seconds: Double) -> Bool
    func play()
    func pause()
    func setSpeed(_ value: Double)
}

@MainActor
final class PlexMultipartPlayback {
    private let grant: PlexMultipartGrant
    private var lease: PlexMultipartGrant.Lease?
    private var index = 0
    private var owner: PlayerLoadToken?
    private var observedDurations: [Int: Double] = [:]
    private var verified = false
    private var terminal = false
    private var completed = false
    private var paused = false
    private var speed = 1.0
    private var lastSettled: Double?
    private var pendingStart: Double?
    private var requestedStart: Double?
    private var landing: Double?
    private var previousPosition: Double?
    private var landingIssuedAt = 0.0
    private var issuingLocalSeek = false
    private var opening: URL?
    private var part: PlexMultipart.Segment { grant.edition.segments[index] }
    private var base: Double { Double(part.start) / 1000 }
    private var length: Double { Double(part.duration) / 1000 }
    var duration: Double { Double(grant.edition.duration) / 1000 }
    var current: Bool { !terminal && lease?.current == true }
    var fileURL: URL? { lease?.url }

    private init(grant: PlexMultipartGrant) { self.grant = grant }

    static func load(_ route: URL, on decoder: any PlexMultipartDecoder, origin: Double,
                     live: Bool, headers: [String: String]?, sidecar: URL?) -> PlayerLoadToken {
        guard !live, headers?.isEmpty != false, sidecar == nil, let grant = PlexMultipartGrant.resolve(route)
        else { return PlayerLoadToken() }
        let session = PlexMultipartPlayback(grant: grant)
        let target = origin.isFinite && origin >= 0 && origin < session.duration ? origin : 0
        guard let token = session.mount(target, on: decoder, continuing: false) else { return PlayerLoadToken() }
        decoder.multipartPlayback?.close()
        decoder.multipartPlayback = session
        return token
    }

    func close() {
        terminal = true
        completed = false
        lease?.close()
        lease = nil
    }

    private func destination(_ seconds: Double) -> Int {
        grant.edition.segments.lastIndex { Double($0.start) / 1000 <= seconds } ?? 0
    }

    private func mount(_ target: Double, on decoder: any PlexMultipartDecoder, continuing: Bool) -> PlayerLoadToken? {
        let next = destination(target)
        let local = target - Double(grant.edition.segments[next].start) / 1000
        guard let replacement = grant.open(next), let url = replacement.url else { return nil }
        opening = url
        let token = decoder.loadPlexPart(url, origin: local)
        opening = nil
        guard token == decoder.activeLoadToken else {
            replacement.close()
            return nil
        }
        lease?.close()
        lease = replacement
        owner = token
        index = next
        verified = false
        lastSettled = nil
        requestedStart = target
        landing = local > 0 ? local : nil
        previousPosition = nil
        pendingStart = local > 0 && !decoder.ownsLoadResumeOrigin(seconds: local) ? local : nil
        if continuing {
            if speed != 1 { decoder.setSpeed(speed) }
            if paused { decoder.pause() } else { decoder.play() }
        }
        return token
    }

    /// A backend retry of the same admitted file may replace its physical load token.
    func didLoad(_ url: URL, token: PlayerLoadToken, on decoder: any PlexMultipartDecoder) {
        guard token == decoder.activeLoadToken, opening != url else { return }
        if url == fileURL {
            owner = token
            verified = false
            lastSettled = nil
        } else {
            close()
            decoder.multipartPlayback = nil
        }
    }

    func position(_ local: Double) -> Double {
        guard local.isFinite else { return base }
        return base + min(max(0, local), length)
    }

    func ownsStart(_ seconds: Double, token: PlayerLoadToken?) -> Bool {
        guard current, token == owner, pendingStart == nil, let requestedStart else { return false }
        return abs(requestedStart - seconds) < 0.001
    }

    /// Returning false leaves ordinary single-file controls completely untouched.
    func seek(_ seconds: Double, on decoder: any PlexMultipartDecoder, relative: Bool = false,
              resume: Bool = false) -> Bool {
        guard !issuingLocalSeek else { return false }
        guard seconds.isFinite, let owner, owner == decoder.activeLoadToken else { return true }
        if completed, seconds == 0, !relative, !resume, grant.current {
            paused = false
            if mount(0, on: decoder, continuing: true) != nil {
                completed = false
                terminal = false
            }
            return true
        }
        guard !terminal else { return true }
        func interrupted() {
            decoder.pause()
            decoder.playDelegate?.propertyChange(propertyName: MPVProperty.endFileError, data: nil, loadToken: owner)
        }
        guard current else { interrupted(); return true }
        let requested = relative ? position(decoder.playbackPositionSeconds) + seconds : seconds
        let target = min(max(requested, 0), duration - 0.001)
        if destination(target) != index {
            if mount(target, on: decoder, continuing: true) == nil { interrupted() }
        } else {
            requestedStart = nil
            pendingStart = nil
            seekLocal(target - base, resume: resume, on: decoder)
        }
        return true
    }

    private func seekLocal(_ seconds: Double, resume: Bool, on decoder: any PlexMultipartDecoder) {
        previousPosition = lastSettled
        lastSettled = nil
        landing = seconds
        landingIssuedAt = ProcessInfo.processInfo.systemUptime
        issuingLocalSeek = true
        defer { issuingLocalSeek = false }
        if resume { decoder.seekForResume(to: seconds) } else { decoder.seek(to: seconds) }
    }

    private func verify(_ measured: Double, on decoder: any PlexMultipartDecoder) -> Bool {
        guard measured.isFinite, measured > 0, abs(measured - length) <= min(1, length / 10) else { return false }
        observedDurations[index] = measured
        var drift = 0.0
        for (n, segment) in grant.edition.segments.enumerated() {
            if let observed = observedDurations[n] {
                drift += observed - Double(segment.duration) / 1000
                guard abs(drift) <= 1 else { return false }
            }
        }
        verified = true
        if let start = pendingStart {
            pendingStart = nil
            seekLocal(start, resume: true, on: decoder)
        }
        return true
    }

    /// The shared coordinator rejects stale decoder tokens before invoking this method.
    func event(_ name: String, data: Any?, token: PlayerLoadToken,
               on decoder: any PlexMultipartDecoder) -> (String, Any?)? {
        guard !terminal, owner == token, decoder.activeLoadToken == token else { return nil }
        func failure() -> (String, Any?) {
            close()
            decoder.pause()
            return (MPVProperty.endFileError, String(localized: "This server version changed or a part could not play. Refresh sources and choose it again."))
        }
        guard current else { return failure() }
        switch name {
        case MPVProperty.duration:
            guard let measured = data as? Double, measured.isFinite, measured > 0 else { return nil }
            guard verify(measured, on: decoder) else { return failure() }
            return (name, duration)
        case MPVProperty.timePos:
            guard let sample = data as? PlayerTimePositionEvent, sample.loadToken == token,
                  sample.seconds.isFinite, sample.seconds >= 0 else { return nil }
            if !verified {
                let physical = decoder.mediaDurationSeconds()
                guard physical.isFinite, physical > 0 else { return nil }
                guard verify(physical, on: decoder) else { return failure() }
            }
            guard sample.seconds <= length + 1 else { return failure() }
            if let landing {
                // The old position can still be queued before an initial or user seek lands.
                guard sample.transportSettled, sample.seconds >= landing - min(1, landing / 4) else { return nil }
                // A new file token cannot carry the previous file's position. Within one file,
                // ignore queued samples on the old side of a backwards seek for a bounded interval.
                if let previousPosition, previousPosition > landing + 0.25,
                   sample.seconds >= previousPosition - 0.1,
                   ProcessInfo.processInfo.systemUptime - landingIssuedAt < 2 { return nil }
                self.landing = nil
                previousPosition = nil
            }
            lastSettled = sample.transportSettled ? sample.seconds : nil
            return (name, PlayerTimePositionEvent(seconds: position(sample.seconds), loadToken: token,
                                                 mpvSeekSettlement: sample.mpvSeekSettlement,
                                                 positionSettled: sample.positionSettled))
        case MPVProperty.demuxerCacheTime, MPVProperty.subtitleStart:
            guard let value = data as? Double, value.isFinite, value >= 0 else { return nil }
            return (name, position(value))
        case MPVProperty.pause:
            if let value = data as? Bool { paused = value }
        case MPVProperty.speed:
            if let value = data as? Double, value.isFinite, value > 0 { speed = value }
        case MPVProperty.endFileError:
            return failure()
        case MPVProperty.endFileEof:
            guard verified, let lastSettled, lastSettled >= length - min(1, length / 4) else { return failure() }
            if index + 1 < grant.edition.segments.count {
                // Both backends can report an automatic pause at the physical EOF.
                // Preserve viewer pause only for an explicit cross-file seek.
                paused = false
                let next = Double(grant.edition.segments[index + 1].start) / 1000
                guard mount(next, on: decoder, continuing: true) != nil else { return failure() }
                return nil
            }
            close()
            completed = true
        default: break
        }
        return (name, data)
    }
}

extension PlayerEngine {
    func ownsEditionResumeOrigin(seconds: Double) -> Bool {
        if let playback = (self as? any PlexMultipartDecoder)?.multipartPlayback {
            return playback.ownsStart(seconds, token: activeLoadToken)
        }
        return ownsLoadResumeOrigin(seconds: seconds)
    }
    var editionPositionSeconds: Double {
        let raw = playbackPositionSeconds
        return (self as? any PlexMultipartDecoder)?.multipartPlayback?.position(raw) ?? raw
    }
    func editionChapters() -> [MPVChapter] {
        let list = chapters()
        guard let playback = (self as? any PlexMultipartDecoder)?.multipartPlayback else { return list }
        return list.map { MPVChapter(title: $0.title, start: playback.position($0.start)) }
    }
    func editionDurationSeconds() -> Double {
        (self as? any PlexMultipartDecoder)?.multipartPlayback?.duration ?? mediaDurationSeconds()
    }
}
