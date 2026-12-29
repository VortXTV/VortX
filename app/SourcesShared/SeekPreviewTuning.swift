import Foundation

/// Stored only on this device. A reused profile ID cannot inherit a replaced binding.
struct SeekPreviewOptions: Codable, Equatable, Sendable {
    enum Density: String, Codable, CaseIterable, Sendable {
        case off, light, standard, dense

        func interval(defaultSeconds: Int) -> Double? {
            let base = Double(min(60, max(5, defaultSeconds)))
            switch self {
            case .off: return nil
            case .light: return min(60, base * 2)
            case .standard: return base
            case .dense: return max(5, base / 2)
            }
        }

        var label: String {
            switch self {
            case .off: "Off"
            case .light: "Light"
            case .standard: "Standard"
            case .dense: "Dense"
            }
        }
    }

    enum Delay: Int, Codable, CaseIterable, Sendable {
        case instant = 0, short = 250, medium = 500, long = 1000

        // A TV remote scrub commits after 600 ms.
        func milliseconds(tv: Bool) -> Int { tv ? min(rawValue, 500) : rawValue }
    }

    var density: Density = .standard
    var delay: Delay = .short
    static let prefix = "vortx.local.seekPreviews.v1."

    private struct Record: Codable {
        let stamp: String
        let options: SeekPreviewOptions
    }

    static func read(profile: UUID, stamp: String, defaults: UserDefaults = .standard) -> Self {
        let key = prefix + profile.uuidString
        guard let object = defaults.object(forKey: key) else { return Self() }
        guard let data = object as? Data, data.count <= 1024,
              let record = try? JSONDecoder().decode(Record.self, from: data) else { return Self(density: .off) }
        return stamp == record.stamp ? record.options : Self()
    }

    func save(profile: UUID, stamp: String, defaults: UserDefaults = .standard) {
        let key = Self.prefix + profile.uuidString
        if self == Self() {
            defaults.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(Record(stamp: stamp, options: self)) {
            defaults.set(data, forKey: key)
        }
    }
}

/// Test the entire image interval, not just the requested thumb position. A tile
/// starting before a protected scene may still depict that scene.
struct SeekPreviewWindow: Equatable, Sendable {
    let duration: Double
    let pending: Bool
    let protected: [Range<Double>]
    // A shared timestamp is approximate. It cannot prove that a different cut
    // omits a hidden scene, so those timelines can use only edition-bound images.
    var hasHiddenScenes = false

    func permitsSharedFrame(at time: Double, start: Double, end: Double) -> Bool {
        !hasHiddenScenes && start <= time && time < end && time - start <= 30 &&
        permits(start, through: end) && permitsCapture(at: start)
    }

    // Both the original capture and subsequent reuse after a scene edit must
    // allow for the renderer clock being on either side of the sampled position.
    static let captureTolerance: Double = 2

    func permitsCapture(at time: Double) -> Bool {
        guard permits(time) else { return false }
        return permits(max(0, time - Self.captureTolerance), through: min(duration, (time + Self.captureTolerance).nextUp))
    }

    /// Only entire buckets inside the same unprotected segment can supply a
    /// nearby image. Never bridge a gap in the timeline with a distant frame.
    func localBuckets(at time: Double, seconds: Double) -> Range<Int> {
        guard permits(time), duration <= 604_800, seconds.isFinite, seconds >= 1 else { return 0..<0 }
        var lower = max(0, time - 30), upper = min(duration, time + 30)
        for scene in protected {
            if scene.upperBound <= time { lower = max(lower, scene.upperBound + Self.captureTolerance) }
            if scene.lowerBound > time { upper = min(upper, scene.lowerBound - Self.captureTolerance) }
        }
        let start = Int(ceil(lower / seconds)), end = Int(floor(upper / seconds))
        return start..<max(start, end)
    }

    func permits(_ time: Double, through end: Double? = nil) -> Bool {
        guard !pending, duration.isFinite, duration > 0, time.isFinite, time >= 0, time < duration else { return false }
        let limit = end ?? time.nextUp
        guard limit.isFinite, limit > time, limit <= duration else { return false }
        return !protected.contains { $0.overlaps(time..<limit) }
    }
}

/// Per presentation, including failures and changes of density. A seek can move
/// the video clock in either direction, so enforce a separate wall-clock floor.
struct SeekPreviewBudget {
    static let frameBytes = 128 * 1024
    static let byteLimit = 24 * 1024 * 1024
    static let attemptLimit = 1_200
    private var lastAttempt: TimeInterval?
    private var attempts = 0
    private var bytes = 0
    private var waiting = false

    mutating func begin(now: TimeInterval, interval: Double) -> Bool {
        guard now.isFinite, interval.isFinite, interval >= 5, attempts < Self.attemptLimit,
              bytes < Self.byteLimit, lastAttempt.map({ now - $0 >= interval / 2 }) ?? true else { return false }
        lastAttempt = now
        attempts += 1
        waiting = true
        return true
    }

    mutating func admit(bytes count: Int, now: TimeInterval) -> Bool {
        guard waiting, let lastAttempt else { return false }
        waiting = false
        guard (0..<2).contains(now - lastAttempt), (1...Self.frameBytes).contains(count),
              count <= Self.byteLimit - bytes else { return false }
        bytes += count
        return true
    }
}

@MainActor final class SeekPreviewDebounce {
    private var task: Task<Void, Never>?

    func schedule(milliseconds: Int, action: @escaping @MainActor () -> Void) {
        cancel()
        guard milliseconds > 0 else { action(); return }
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(milliseconds))
            guard let self, !Task.isCancelled else { return }
            self.task = nil
            action()
        }
    }

    func cancel() { task?.cancel(); task = nil }
    deinit { task?.cancel() }
}

/// Only bounded, built-in colour controls reach the video output. No filter text
/// or paths are accepted from files, preferences, playback metadata or the UI.
struct PlaybackPicture: Equatable, Sendable {
    enum Channel: String, CaseIterable, Sendable {
        case brightness, contrast, saturation
        var label: String {
            switch self {
            case .brightness: "Brightness"
            case .contrast: "Contrast"
            case .saturation: "Saturation"
            }
        }
    }

    enum Preset: String, CaseIterable, Sendable {
        case original = "Original", cinema = "Cinema", vivid = "Vivid", night = "Night"
        var values: PlaybackPicture {
            switch self {
            case .original: PlaybackPicture()
            case .cinema: PlaybackPicture(brightness: -2, contrast: 7, saturation: -5)
            case .vivid: PlaybackPicture(brightness: 3, contrast: 9, saturation: 14)
            case .night: PlaybackPicture(brightness: -12, contrast: -6, saturation: -8)
            }
        }
    }

    private var brightness = 0, contrast = 0, saturation = 0
    var preset: Preset? { Preset.allCases.first { $0.values == self } }

    init(brightness: Int = 0, contrast: Int = 0, saturation: Int = 0) {
        self[.brightness] = brightness
        self[.contrast] = contrast
        self[.saturation] = saturation
    }

    subscript(_ field: Channel) -> Int {
        get {
            switch field {
            case .brightness: brightness
            case .contrast: contrast
            case .saturation: saturation
            }
        }
        set {
            let value = min(30, max(-30, newValue))
            switch field {
            case .brightness: brightness = value
            case .contrast: contrast = value
            case .saturation: saturation = value
            }
        }
    }
}

struct PictureTransaction {
    private(set) var selection: PlaybackPicture? = PlaybackPicture()

    /// On exit, try every adjusted channel even if one fails. A partial reset
    /// must not roll successful channels back to the outgoing picture.
    mutating func restore(write: (PlaybackPicture.Channel, Int) -> Bool) -> Bool {
        var restored = true
        for channel in PlaybackPicture.Channel.allCases where selection?[channel] != 0 {
            if !write(channel, 0) { restored = false }
        }
        selection = restored ? PlaybackPicture() : nil
        return restored
    }

    /// A failed rollback leaves an unknown state. Only a complete reset can
    /// recover it. Never report a partially accepted preset as selected.
    mutating func apply(_ target: PlaybackPicture, write: (PlaybackPicture.Channel, Int) -> Bool) -> Bool {
        guard selection != nil || target == PlaybackPicture() else { return false }
        var changed: [PlaybackPicture.Channel] = []
        for channel in PlaybackPicture.Channel.allCases where selection?[channel] != target[channel] {
            guard write(channel, target[channel]) else {
                if let previous = selection {
                    for field in changed.reversed() where !write(field, previous[field]) { selection = nil }
                }
                return false
            }
            changed.append(channel)
        }
        selection = target
        return true
    }
}
