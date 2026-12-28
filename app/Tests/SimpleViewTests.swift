import Foundation
import SwiftUI

private enum Route: String, SettingsSectionItem {
    case account, playback, sources, subtitles, backup, downloads
    var title: String { rawValue }
    var mayHide: Bool { self != .account && self != .backup }
}

@main private enum SimpleViewTests {
    @MainActor static func main() throws {
        let suite = "SimpleViewTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let owner = SimpleViewVisit(key: "first.owner", owner: 1, selection: UUID(), account: 2)
        let otherAccount = SimpleViewVisit(key: "second.owner", owner: 2, selection: UUID(), account: 2)
        let otherProfile = SimpleViewVisit(key: "first.guest", owner: 1, selection: UUID(), account: 2)
        let returning = SimpleViewVisit(key: owner.key, owner: 1, selection: UUID(), account: 2)
        let reconnect = SimpleViewVisit(key: owner.key, owner: 1, selection: owner.selection, account: 3)
        let signedInAgain = SimpleViewVisit(key: owner.key, owner: 2, selection: owner.selection, account: 2)
        var rebound = owner
        rebound.binding = 3
        let stock = SimpleViewOptions()
        precondition(!stock.simple && stock.gradient == .off && stock.typeface == .standard)
        precondition(!stock.comfortable && !stock.compactTop && !stock.safeMargins)
        let protected = ["vortx.effects.motion", "vortx.effects.ambient", "vortx.effects.lightweight",
                         "vortx.settings.sectionOrder", "stremiox.theme.textScale", "stremiox.theme.oled",
                         "vortx.streams.badgeStyle", "vortx.poster.style", "vortx.poster.trailer"]
        for key in protected { defaults.set("manual", forKey: key) }
        let before = defaults.persistentDomain(forName: suite)! as NSDictionary
        let settings = SimpleViewOptions(simple: true, gradient: .ocean, typeface: .rounded,
                                         comfortable: true, compactTop: true, safeMargins: true)
        precondition(owner.load(defaults: defaults) == stock)
        precondition(before.isEqual(to: defaults.persistentDomain(forName: suite)!))
        for stale: SimpleViewVisit? in [nil, otherAccount, otherProfile, returning, reconnect, signedInAgain, rebound] {
            precondition(!owner.save(settings, replacing: stock, current: stale, defaults: defaults))
        }
        precondition(before.isEqual(to: defaults.persistentDomain(forName: suite)!))
        precondition(owner.save(settings, replacing: stock, current: owner, defaults: defaults))
        precondition(owner.load(defaults: defaults) == settings && returning.load(defaults: defaults) == settings)
        precondition(otherAccount.load(defaults: defaults) == stock && otherProfile.load(defaults: defaults) == stock)
        precondition(!owner.save(stock, replacing: stock, current: owner, defaults: defaults))
        var off = settings
        off.simple = false
        precondition(owner.save(off, replacing: settings, current: owner, defaults: defaults))
        precondition(owner.load(defaults: defaults) == off)
        precondition(protected.allSatisfy { defaults.string(forKey: $0) == "manual" })
        precondition(otherAccount.save(settings, replacing: stock, current: otherAccount, defaults: defaults))
        SimpleViewVisit.remove(viewerKey: owner.key, defaults: defaults)
        precondition(owner.load(defaults: defaults) == stock && otherAccount.load(defaults: defaults) == settings)
        precondition(otherAccount.save(stock, replacing: settings, current: otherAccount, defaults: defaults))
        precondition(before.isEqual(to: defaults.persistentDomain(forName: suite)!))
        let oversized = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self) + String(repeating: " ", count: 512)
        for value in ["", "{}", "bad data", oversized,
                      #"{"simple":true,"gradient":"unknown","typeface":"standard","comfortable":false,"compactTop":false,"safeMargins":false}"#] {
            defaults.set(Data(value.utf8), forKey: SimpleViewVisit.prefix + owner.key)
            precondition(owner.load(defaults: defaults) == stock)
        }
        print("PASS defaults, cancellation, account/profile/visit fences, concurrent edits, recovery, deletion and malformed storage")

        var layout = SettingsSectionLayout<Route>()
        layout.edit(.sources, .pin)
        layout.edit(.subtitles, .visibility)
        layout.edit(.playback, .down)
        let prior = layout
        let essentials: Set<Route> = [.playback, .subtitles]
        let simple = settings.settingsLayout(layout, showingAll: false, keep: essentials)
        precondition(simple.sections() == [.sources, .account, .backup, .playback])
        precondition(simple.selection(.downloads) == .sources)
        precondition(simple.sections(available: [.playback, .downloads]) == [.playback])
        precondition(settings.settingsLayout(layout, showingAll: true, keep: essentials) == layout)
        precondition(settings.settingsLayout(layout, showingAll: true, keep: essentials).sections(showingAll: true)
                     == layout.sections(showingAll: true))
        precondition(off.settingsLayout(layout, showingAll: false, keep: []) == prior && layout == prior)
        print("PASS Simple view preserves pins, gates, protected sections, manual hide and order, All settings and exit")

        for gradient in SimpleViewOptions.Gradient.allCases {
            var custom = settings
            custom.gradient = gradient
            for mask in 0..<32 {
                let active = custom.visibleGradient(highContrast: mask & 1 != 0, reduceTransparency: mask & 2 != 0,
                                                    effects: mask & 4 == 0, importedTheme: mask & 8 != 0,
                                                    oled: mask & 16 != 0)
                precondition(active == (mask == 0 ? gradient : .off))
            }
            for face in SimpleViewOptions.Typeface.allCases {
                custom.typeface = face
                precondition(owner.save(custom, replacing: stock, current: owner, defaults: defaults))
                precondition(owner.load(defaults: defaults) == custom)
                precondition(owner.save(stock, replacing: custom, current: owner, defaults: defaults))
            }
        }
        for size in DynamicTypeSize.allCases {
            precondition(stock.readableSize(size) == size)
            precondition(settings.readableSize(size) == max(.xLarge, size))
        }
        precondition(settings.controlHeight(44) >= 52 && settings.controlHeight(36) >= 44)
        precondition(stock.controlHeight(44) == 44 && stock.controlHeight(78) == 78)
        for controller in [false, true] {
            let extra = controller ? 1 : 0
            precondition(settings.compactTabLimit(controller: controller, label: 11) == 4 - extra)
            precondition(stock.compactTabLimit(controller: controller, label: 11) == 5 - extra)
            precondition(stock.compactTabLimit(controller: controller, label: 20) == 4 - extra)
        }
        precondition(settings.tvHorizontalInset > 0 && settings.tvVerticalInset > 0)
        precondition(stock.tvHorizontalInset == 0 && stock.tvVerticalInset == 0)
        print("PASS static gradient safeguards, typefaces, Dynamic Type floor and TV edge clearance")
    }
}
