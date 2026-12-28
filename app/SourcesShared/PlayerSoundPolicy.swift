import Foundation

/// DTS-HD can fall back to the DTS core. Always make the same choice for both.
enum PlayerSoundCodec: String, CaseIterable, Codable, Sendable {
    case ac3, eac3, truehd, dts

    var name: String {
        switch self {
        case .ac3: "AC-3"
        case .eac3: "E-AC-3"
        case .truehd: "TrueHD"
        case .dts: "DTS / DTS-HD"
        }
    }
}

/// Device-local, per viewer. The ceiling governs the player's own gain only.
struct PlayerSoundPreferences: Codable, Equatable, Sendable {
    var enabled = false
    var start = 22 * 60
    var end = 7 * 60
    var ceiling = 100
    var decode = Set<PlayerSoundCodec>()

    static var ceilings: [Int] {
        let ordinary = Array(stride(from: 5, through: 100, by: 5))
        #if os(macOS)
        return ordinary + [110, 120]
        #else
        return ordinary
        #endif
    }

    static func read(_ data: Data?) -> Self {
        guard let data, data.count <= 1024, let value = try? JSONDecoder().decode(Self.self, from: data),
              ceilings.contains(value.ceiling), (0..<1440).contains(value.start), (0..<1440).contains(value.end)
        else { return Self() }
        return value
    }

    func includes(minute: Int) -> Bool {
        guard enabled, start != end, (0..<1440).contains(minute) else { return false }
        if start < end { return minute >= start && minute < end }
        return minute >= start || minute < end
    }

    func includes(date: Date = Date(), calendar: Calendar = .autoupdatingCurrent) -> Bool {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = parts.hour, let minute = parts.minute else { return false }
        return includes(minute: hour * 60 + minute)
    }

    /// Permission for a temporary Mac boost never boosts a normal slider or a new load.
    func volume(_ value: Double) -> Double {
        value.isFinite ? min(Double(ceiling), 100, max(0, value)) : 0
    }

    var codecs: String {
        ["ac3", "dts", "eac3", "truehd", "dts-hd"].filter {
            guard let codec = PlayerSoundCodec(rawValue: $0 == "dts-hd" ? "dts" : $0) else { return false }
            return !decode.contains(codec)
        }.joined(separator: ",")
    }
}

/// Only a live output sample can say what the player sent to the OS. The stream codec,
/// requested codecs and advertised channel count cannot tell us what the receiver did.
enum PlayerSoundRoute: Equatable, Sendable {
    case unknown, decoded, bitstream

    init(driver: String?, format: String?, channels: Int, sampleRate: Int) {
        guard let driver, !driver.isEmpty, driver != "null", channels > 0, sampleRate > 0 else {
            self = .unknown
            return
        }
        switch format {
        case "u8", "u8p", "s16", "s16p", "s32", "s32p", "float", "floatp", "double", "doublep":
            self = .decoded
        case "spdif-ac3", "spdif-eac3", "spdif-dts", "spdif-dts-hd", "spdif-truehd", "spdif-aac", "spdif-mp3":
            self = .bitstream
        default: self = .unknown
        }
    }
}

/// Identity is the in-memory playback session, stable across retries and source changes.
struct PlayerNightSchedule {
    private var manualSession: String?
    private(set) var ownsNight = false
    private var replaceManual = false

    func isOverridden(session: String) -> Bool { manualSession == session }

    mutating func override(session: String) {
        manualSession = session
        ownsNight = false
        replaceManual = false
    }

    mutating func resume() {
        manualSession = nil
        replaceManual = true
    }

    mutating func reconcile(session: String, active: Bool, available: Bool, selected: PlayerSessionAudioPreset?,
                            apply: (PlayerSessionAudioPreset) -> Bool) {
        guard manualSession != session, let selected else { return }
        if manualSession != nil { resume() }
        if selected != .night { ownsNight = false }
        if active && available {
            guard selected == .normal || ownsNight || replaceManual else { return }
            guard selected == .night || apply(.night) else { return }
            ownsNight = true
        } else if ownsNight || replaceManual {
            guard selected == .normal || apply(.normal) else { return }
            ownsNight = false
        }
        replaceManual = false
    }
}

enum PlayerSoundRequest {
    static func custom(_ keys: [String]) -> Bool {
        keys.contains { key in
            ["ao", "audio-device", "audio-exclusive", "audio-spdif"].contains { key == $0 || key.hasPrefix($0 + "-") }
        }
    }

    /// Native acceptance and readback are both required before remembering a codec edit.
    static func change(to requested: String, read: () -> String?, write: (String) -> Bool) -> Bool {
        guard let previous = read() else { return false }
        guard previous != requested else { return true }
        guard write(requested) else { return false }
        guard read() == requested else {
            _ = write(previous)
            return false
        }
        return true
    }
}
