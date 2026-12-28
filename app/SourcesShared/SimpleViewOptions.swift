import SwiftUI

/// These choices affect only the current viewer's interface on this device.
struct SimpleViewOptions: Equatable, Codable, Sendable {
    enum Gradient: String, Codable, CaseIterable, Sendable { case off, dusk, ocean }
    enum Typeface: String, Codable, CaseIterable, Sendable { case standard, rounded, serif }

    var simple = false
    var gradient: Gradient = .off
    var typeface: Typeface = .standard
    var comfortable = false
    var compactTop = false
    var safeMargins = false

    /// Filter a copy. Never change a pin, expose a hidden section, or remove a required route.
    func settingsLayout<Item>(_ layout: SettingsSectionLayout<Item>, showingAll: Bool,
                              keep: Set<Item>) -> SettingsSectionLayout<Item> {
        guard simple, !showingAll else { return layout }
        var result = layout
        for item in layout.sections() where item.mayHide && !keep.contains(item) && !layout.pinned.contains(item) {
            result.edit(item, .visibility)
        }
        return result
    }

    func visibleGradient(highContrast: Bool, reduceTransparency: Bool, effects: Bool, importedTheme: Bool,
                         oled: Bool) -> Gradient {
        highContrast || reduceTransparency || !effects || importedTheme || oled ? .off : gradient
    }

    func readableSize(_ current: DynamicTypeSize) -> DynamicTypeSize {
        comfortable ? max(.xLarge, current) : current
    }

    func controlHeight(_ minimum: CGFloat) -> CGFloat {
        comfortable ? max(48, minimum + 8) : minimum
    }

    /// Reserve one more slot for longer labels, including when a controller button is visible.
    func compactTabLimit(controller: Bool, label: CGFloat) -> Int {
        (comfortable || label > 14 ? 4 : 5) - (controller ? 1 : 0)
    }

    var tvHorizontalInset: CGFloat { safeMargins ? 32 : 0 }
    var tvVerticalInset: CGFloat { safeMargins ? 20 : 0 }
}

/// Storage follows an account and profile. An editor additionally belongs to one visit.
struct SimpleViewVisit: Hashable, Sendable {
    let key: String
    let owner: UInt64
    let selection: UUID
    let account: UInt64
    var binding: UInt64 = 0
    static let prefix = "vortx.local.simpleView.v1."

    static func remove(viewerKey: String, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: prefix + viewerKey)
    }

    func load(defaults: UserDefaults = .standard) -> SimpleViewOptions {
        guard let value = defaults.data(forKey: Self.prefix + key), value.count <= 512,
              let options = try? JSONDecoder().decode(SimpleViewOptions.self, from: value) else { return .init() }
        return options
    }

    @MainActor func save(_ options: SimpleViewOptions, replacing original: SimpleViewOptions,
                         current: Self?, defaults: UserDefaults = .standard) -> Bool {
        guard self == current, load(defaults: defaults) == original else { return false }
        if options == SimpleViewOptions() {
            Self.remove(viewerKey: key, defaults: defaults)
        } else {
            guard let value = try? JSONEncoder().encode(options) else { return false }
            defaults.set(value, forKey: Self.prefix + key)
        }
        return load(defaults: defaults) == options
    }
}
