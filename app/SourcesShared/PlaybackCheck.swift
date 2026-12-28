import CryptoKit
import Foundation

/// Only two device-local settings can change. A receipt never carries a defaults key,
/// title, output name, profile ID, codec or a value outside this small allowlist.
@MainActor
struct PlaybackCheck {
    static let undoKey = "vortx.playbackCheck.undo.v1"
    private static var revision = UUID()

    enum Option: String, Codable, CaseIterable {
        case scaling, recognition

        var key: String {
            switch self {
            case .scaling: PlaybackSettings.Key.videoUpscaling
            case .recognition: PGSOCRPolicy.overrideKey
            }
        }

        func isApplied(_ defaults: UserDefaults) -> Bool {
            switch self {
            case .scaling: return defaults.object(forKey: key) as? String == "performance"
            case .recognition: return boolean(defaults) == false
            }
        }

        private func boolean(_ defaults: UserDefaults) -> Bool? {
            guard let value = defaults.object(forKey: key) as? NSNumber,
                  CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
            return value.boolValue
        }

        func proposed(_ conditions: Conditions, defaults: UserDefaults) -> Edit? {
            guard conditions.suggestLighter, !defaults.objectIsForced(forKey: key),
                  self != .recognition || conditions.mayUseRecognition else { return nil }
            let previous: Before
            if let stored = defaults.object(forKey: key) {
                switch self {
                case .scaling:
                    guard let raw = stored as? String, let preset = Before(rawValue: raw),
                          [.standard, .highQuality, .anime4k].contains(preset),
                          !(conditions.constrained && preset == .anime4k) else { return nil }
                    previous = preset
                case .recognition:
                    guard boolean(defaults) == true else { return nil }
                    previous = .enabled
                }
            } else {
                if self == .scaling && conditions.constrained { return nil }
                previous = .automatic
            }
            return Edit(option: self, before: previous)
        }

        func apply(_ defaults: UserDefaults) {
            switch self {
            case .scaling: defaults.set("performance", forKey: key)
            case .recognition: defaults.set(false, forKey: key)
            }
        }
    }

    enum Before: String, Codable { case automatic, standard, highQuality, anime4k, enabled }

    struct Edit: Codable, Equatable, Identifiable {
        let option: Option
        let before: Before
        var id: Option { option }
        var valid: Bool {
            switch option {
            case .scaling: before != .enabled
            case .recognition: before == .automatic || before == .enabled
            }
        }

        func restore(_ defaults: UserDefaults) {
            switch before {
            case .automatic: defaults.removeObject(forKey: option.key)
            case .enabled: defaults.set(true, forKey: option.key)
            case .standard, .highQuality, .anime4k: defaults.set(before.rawValue, forKey: option.key)
            }
        }
    }

    struct Conditions: Equatable {
        let constrained: Bool
        let lowPower: Bool
        let hot: Bool
        let preferLight: Bool
        var mayUseRecognition = true
        var suggestLighter: Bool { constrained || lowPower || hot || preferLight }
    }

    struct Preview: Equatable {
        let choices: [Edit]
        let undo: [Edit]
        fileprivate let conditions: Conditions?
        fileprivate let visit: UUID
        fileprivate let revision: UUID
        fileprivate let receipt: Data?
    }

    struct LocalFile {
        let account: UUID?
        let profile: UUID?
        let isComplete: Bool
        let isInternal: Bool
        let isProgressive: Bool
    }

    private struct Receipt: Codable {
        let viewer: Data
        var edits: [Edit]
    }

    private let visit = UUID()
    private let account: UUID
    private let profile: UUID
    private let viewer: Data
    private let defaults: UserDefaults
    let isCurrent: @MainActor () -> Bool

    init(account: UUID, profile: UUID, defaults: UserDefaults = .standard, isCurrent: @escaping @MainActor () -> Bool) {
        self.account = account
        self.profile = profile
        self.defaults = defaults
        self.isCurrent = isCurrent
        viewer = Data(SHA256.hash(data: Data((account.uuidString + profile.uuidString).utf8)))
    }

    /// The filename only narrows admission to ordinary progressive downloads.
    /// It is never used as evidence of the actual container or codecs.
    static func progressiveExtension(_ suffix: String) -> Bool {
        ["mp4", "mkv", "avi", "mov", "m4v", "webm", "ts", "flv", "wmv"].contains(suffix.lowercased())
    }

    func permits(_ file: LocalFile) -> Bool {
        isCurrent() && account == file.account && (file.profile == nil || file.profile == profile)
            && file.isComplete && file.isInternal && file.isProgressive
    }

    private static func read(_ data: Data?) -> Receipt? {
        guard let data, data.count <= 1024, let saved = try? JSONDecoder().decode(Receipt.self, from: data),
              saved.viewer.count == 32, !saved.edits.isEmpty,
              saved.edits.allSatisfy(\.valid), Set(saved.edits.map(\.option)).count == saved.edits.count else { return nil }
        return saved
    }

    func preview(_ conditions: Conditions? = nil) -> Preview? {
        guard isCurrent(), !defaults.objectIsForced(forKey: Self.undoKey) else { return nil }
        let data = defaults.data(forKey: Self.undoKey)
        let receipt = Self.read(data)
        let undo = receipt?.viewer == viewer ? (receipt?.edits ?? []).filter {
            !defaults.objectIsForced(forKey: $0.option.key) && $0.option.isApplied(defaults)
        } : []
        let choices = conditions.map { current in
            Option.allCases.compactMap { $0.proposed(current, defaults: defaults) }
        } ?? []
        return Preview(choices: choices, undo: undo, conditions: conditions, visit: visit, revision: Self.revision, receipt: data)
    }

    @discardableResult
    private static func save(_ receipt: Receipt, defaults: UserDefaults) -> Bool {
        revision = UUID()
        if receipt.edits.isEmpty {
            defaults.removeObject(forKey: undoKey)
            return defaults.object(forKey: undoKey) == nil
        }
        guard let data = try? JSONEncoder().encode(receipt) else { return false }
        defaults.set(data, forKey: undoKey)
        return defaults.data(forKey: undoKey) == data
    }

    /// Invalidate edits even when the picker goes A → B → A, or another
    /// profile uses the device-wide setting. Keep unrelated undo available.
    static func manualEdit(_ option: Option, defaults: UserDefaults = .standard) {
        revision = UUID()
        guard var saved = read(defaults.data(forKey: undoKey)), saved.edits.contains(where: { $0.option == option }) else { return }
        saved.edits.removeAll { $0.option == option }
        save(saved, defaults: defaults)
    }

    func apply(_ selected: Set<Option>, from draft: Preview, current: Conditions) -> Bool {
        guard !selected.isEmpty, preview(current) == draft else { return false }
        let edits = draft.choices.filter { selected.contains($0.option) }
        // Write undo first. A failed or interrupted write can only restore a value
        // that still equals our proposed value when the user confirms Undo.
        guard edits.count == selected.count,
              Self.save(Receipt(viewer: viewer, edits: draft.undo + edits), defaults: defaults) else { return false }
        let revision = Self.revision
        for edit in edits {
            guard isCurrent(), revision == Self.revision, edit.option.proposed(current, defaults: defaults) == edit else { return false }
            edit.option.apply(defaults)
            guard edit.option.isApplied(defaults) else { return false }
        }
        return true
    }

    func restore(_ draft: Preview) -> Bool {
        guard !draft.undo.isEmpty, preview(draft.conditions) == draft else { return false }
        for edit in draft.undo {
            guard isCurrent(), Self.revision == draft.revision, edit.option.isApplied(defaults),
                  !defaults.objectIsForced(forKey: edit.option.key) else { return false }
            edit.restore(defaults)
            guard !edit.option.isApplied(defaults) else { return false }
        }
        guard isCurrent(), Self.revision == draft.revision else { return false }
        return Self.save(Receipt(viewer: viewer, edits: []), defaults: defaults)
    }
}
