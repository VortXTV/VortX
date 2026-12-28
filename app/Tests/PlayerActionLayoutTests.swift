import SwiftUI
#if os(macOS)
import AppKit
#endif

@main
private enum PlayerActionLayoutTests {
    typealias Layout = PlayerActionLayout

    @MainActor static func main() {
        let phone = Layout(platform: .touch)
        precondition(phone.toolbar == [.watchParty, .partyChat, .subs, .audio, .playback, .sources, .episodes, .quality, .chapters])
        precondition(phone.more == [.aspect, .sleep, .grab])
        let mac = Layout(platform: .desktop)
        precondition(mac.toolbar == [.watchParty, .partyChat, .playback, .subs, .audio, .aspect, .quality, .sources, .episodes, .chapters, .grab, .sleep])
        precondition(mac.more.isEmpty)
        let tv = Layout(platform: .television)
        precondition(tv.toolbar == [.watchParty, .aspect, .playback, .sources, .quality, .audio, .subs, .partyChat, .skipEdit, .episodes, .chapters])
        precondition(tv.more == [.sleep])
        for stock in [phone, mac, tv] {
            for invalid in ["", "[]", "{", "v0;subs;;", "v1;subs", String(repeating: "v1;;", count: 2_000)] {
                precondition(Layout(platform: stock.platform, rawValue: invalid) == stock)
            }
            var changed = stock
            for key in stock.toolbar { changed.edit(key, .toggle) }
            precondition(changed.toolbar.isEmpty && changed.more == stock.more + stock.toolbar)
            let saved = changed.rawValue
            changed = Layout(platform: stock.platform, rawValue: saved)
            precondition(changed.toolbar.isEmpty && changed.more == stock.more + stock.toolbar)
            changed.edit(.subs, .toggle)
            changed.edit(.playback, .toggle)
            changed.edit(.playback, .earlier)
            changed.edit(.playback, .earlier)
            precondition(changed.toolbar == [.playback, .subs])
            changed.edit(.playback, .later)
            changed.edit(.playback, .later)
            precondition(changed.toolbar == [.subs, .playback])
            changed.edit(changed.more[0], .later)
            precondition(changed.more[1] == (stock.more + stock.toolbar)[0])
            changed.reset()
            precondition(changed == stock && changed.rawValue.isEmpty)
        }
        let repaired = Layout(platform: .touch, rawValue: "v1;skipEdit,subs,sleep,retired,subs;audio,audio,subs")
        precondition(repaired.toolbar.prefix(2) == [.subs, .sleep] && repaired.more == [.audio, .aspect, .grab])
        precondition(Set(repaired.toolbar + repaired.more) == Set(phone.toolbar + phone.more))
        precondition(repaired.toolbar.count + repaired.more.count == 12)
        precondition(SettingsSearchSection.matchingSections(for: "Customize player controls") == [.playback])
        precondition(SettingsSearchSection.matchingSections(for: "toolbar") == [.playback])
        precondition(!SettingsBackup.isSyncable(Layout.key))
        precondition(SettingsBackup.fileDomain([Layout.key: "v1;subs;sleep"], badgeOwnerPrefix: nil).isEmpty)
        print("PASS stock layouts, invalid / stale / duplicate preferences, missing actions, persistence, reset and search")

        #if os(macOS)
        _ = NSApplication.shared
        let suiteName = "PlayerActionsTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = AppStorage(wrappedValue: mac, Layout.key, store: defaults)
        var screen = PlayerScreen()
        screen.playerActionLayout = phone
        let touch = screen.bottomTransportToolbar
        precondition(touch.available(phone.toolbar).compactMap { touch.button(for: $0) }.map(\.title) == ["Subtitles", "Audio", "Speed", "Sources", "Episodes", "Quality", "Chapters"])
        precondition(screen.touchOptionsActions.map(\.id) == ["restart", "aspect", "sleep", "grab", "editor", "lock", "info", "settings", "customize", "external"])
        screen.privatePlayback = UUID()
        precondition(!screen.touchOptionsActions.contains { $0.id == "external" })
        screen.privatePlayback = nil
        screen.playerActionLayout.edit(.sleep, .toggle)
        screen.playerActionLayout.edit(.sleep, .earlier)
        screen.playerActionLayout.edit(.subs, .toggle)
        screen.playerActionLayout.edit(.episodes, .toggle)
        screen.playerActionLayout.edit(.playback, .toggle)
        let edited = screen.bottomTransportToolbar
        precondition(edited.available(screen.playerActionLayout.toolbar).compactMap { edited.button(for: $0) }.map(\.title) == ["Audio", "Sources", "Quality", "Sleep", "Chapters"])
        for width: CGFloat in [236, 268, 288, 300, 343, 393, 443, 568, 594, 812, 1024] {
            for count in 1...12 {
                let shown = PlayerTransportToolbar.inlineCount(width: width, count: count)
                let slots = shown + (shown == count ? 0 : 1)
                let gap = PlayerTransportToolbar.buttonGap(width: width, slots: slots)
                precondition(CGFloat(slots * 44) + CGFloat(slots - 1) * gap <= width + 0.001)
                precondition(shown == count || CGFloat((slots + 1) * 44 + slots * 6) > width)
            }
        }
        touch.activateMenu(.audio)
        precondition(screen.events.values.isEmpty, "an old overflow menu survived reordering")
        let moved = screen.touchOptionsActions
        precondition(!moved.contains { $0.id == "sleep" })
        for key in ["subs", "episodes", "playback", "customize"] { moved.first { $0.id == key }!.action() }
        precondition(screen.events.values == ["subtitles", "browser", "speed", "customizeControls"])
        screen.coordinator.player!.activeLoadToken = UUID()
        moved.first { $0.id == "subs" }!.action()
        edited.activateMenu(.grab)
        guard screen.events.values.count == 4 else {
            print("FAIL touch dispatched an old menu action on a new load")
            exit(1)
        }
        screen.playerActionLayout = mac
        for action in mac.toolbar { screen.playerActionLayout.edit(action, .toggle) }
        screen.audioTracks = []
        screen.isEpisodePlaybackContext = false
        screen.currentSourceGroups = []
        screen.hasChapters = false
        let hidden = screen.bottomTransportToolbar
        precondition(hidden.available(screen.playerActionLayout.toolbar).compactMap { hidden.button(for: $0) }.isEmpty)
        let available = hidden.available(screen.playerActionLayout.more).compactMap { hidden.button(for: $0) }
        precondition(available.map(\.title) == ["Speed", "Subtitles", "Aspect", "Grab", "Sleep"])
        available.forEach { $0.action() }
        precondition(screen.events.values.suffix(5) == ["speed", "subtitles", "video", "grab", "sleep"])
        hidden.activateMenu(.sleep)
        precondition(screen.events.values.last == "sleep")
        screen.coordinator.player!.activeLoadToken = UUID()
        hidden.activateMenu(.subs)
        precondition(screen.events.values.last == "sleep")
        store.wrappedValue = screen.playerActionLayout
        precondition(Layout(rawValue: defaults.string(forKey: Layout.key)!) == screen.playerActionLayout)
        for width: CGFloat in [280, 375, 768, 1260] {
            host(hidden, width: width)
            host(edited, width: width)
            host(PlayerActionEditor(layout: store.projectedValue), width: width)
        }
        print("PASS production touch options, toolbar rendering, Mac overflow, real action callbacks and SwiftUI editor")

        TVProbe.verify()
        #endif
    }

    #if os(macOS)
    @MainActor private static func host<V: View>(_ view: V, width: CGFloat) {
        let host = NSHostingView(rootView: view.frame(width: width))
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        precondition(host.bounds.height > 0 && host.bounds.width == width)
    }
    #endif
}
