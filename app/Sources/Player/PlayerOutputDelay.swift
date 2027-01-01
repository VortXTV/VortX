import Foundation
import CryptoKit
#if os(macOS)
import CoreAudio
#else
import AVFAudio
#endif

/// Each output can have a device-wide delay and a personal override. The
/// latter lives under the existing profile prefix so account changes clear it.
/// Raw port names and identifiers never enter preferences or diagnostics.
@MainActor struct PlayerOutputDelay {
    enum Scope { case profile, shared }

    private let defaults: UserDefaults
    private let route: () -> String?
    let slot: String
    private let personalSlot: String?
    private let shared: Int?
    private let personal: Int?
    var seconds: Double? { (personal ?? shared).map { Double($0) / 10 } }
    var current: Bool {
        route() == slot && Self.read(defaults, slot) == shared &&
            personalSlot.flatMap { Self.read(defaults, $0, allowZero: true) } == personal
    }

    init?(defaults: UserDefaults = .standard, profile: String? = nil,
          route: @escaping () -> String? = { currentKey() }) {
        guard let slot = route() else { return nil }
        self.defaults = defaults
        self.route = route
        self.slot = slot
        shared = Self.read(defaults, slot)
        personalSlot = profile.flatMap { $0.isEmpty ? nil : $0 + "." + slot }
        personal = personalSlot.flatMap { Self.read(defaults, $0, allowZero: true) }
    }

    private static func read(_ defaults: UserDefaults, _ slot: String, allowZero: Bool = false) -> Int? {
        guard let n = defaults.object(forKey: slot) as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              let steps = Int(exactly: n.doubleValue), allowZero || steps != 0,
              (-600...600).contains(steps) else { return nil }
        return steps
    }

    private static func quantize(_ value: Double) -> Int? {
        guard value.isFinite, (-60...60).contains(value) else { return nil }
        return Int((value * 10).rounded())
    }

    /// Nil inherits again. Zero is meaningful when this viewer needs no correction.
    func save(_ value: Double?, for scope: Scope = .shared) -> Bool {
        guard let key = scope == .profile ? personalSlot : slot, current else { return false }
        var next: Int?
        if let value {
            guard let steps = Self.quantize(value) else { return false }
            if steps != 0 || scope == .profile { next = steps }
        }
        if let next { defaults.set(next, forKey: key) }
        else { defaults.removeObject(forKey: key) }
        return Self.read(defaults, key, allowZero: scope == .profile) == next
    }

    struct Choice {
        let scope: Scope
        let clears: Bool
        let seconds: Double
        let save: @MainActor () -> Bool
        var label: String {
            switch (scope, clears) {
            case (.profile, false): String(localized: "Save for this profile")
            case (.shared, false): String(localized: "Save for all profiles")
            case (.profile, true): String(localized: "Clear profile delay")
            case (.shared, true): String(localized: "Clear shared delay")
            }
        }
        var detail: String { String(format: "%+.1fs", seconds) }
    }

    func choices(for value: Double) -> [Choice] {
        guard let steps = Self.quantize(value) else { return [] }
        var result: [Choice] = []
        func add(_ scope: Scope, _ steps: Int, clear: Bool = false) {
            let value = Double(steps) / 10
            result.append(Choice(scope: scope, clears: clear, seconds: value) { save(clear ? nil : value, for: scope) })
        }
        if personalSlot != nil, steps != personal, steps != (shared ?? 0) { add(.profile, steps) }
        if steps != 0, steps != shared { add(.shared, steps) }
        if let personal { add(.profile, personal, clear: true) }
        if let shared { add(.shared, shared, clear: true) }
        return result
    }

    static func key(for ports: [[String]]) -> String? {
        guard !ports.isEmpty, ports.allSatisfy({ $0.count == 2 && $0.allSatisfy { !$0.isEmpty } }),
              let data = try? JSONEncoder().encode(ports.sorted { $0.lexicographicallyPrecedes($1) })
        else { return nil }
        return "vortx.outputDelay.v1." + Data(SHA256.hash(data: data)).base64EncodedString()
    }

    static func currentKey() -> String? {
        #if os(macOS)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: device))
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        address.mSelector = kAudioDevicePropertyDeviceUID
        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout.size(ofValue: uid))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &uid) == noErr,
              let uid else { return nil }
        return key(for: [["CoreAudio", uid.takeRetainedValue() as String]])
        #else
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return key(for: outputs.map { [$0.portType.rawValue, $0.uid] })
        #endif
    }
}
