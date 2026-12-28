// The standalone runner replaces the marked lines with the production views and methods.
// Only app state, effects and visual tokens are fixtures. The probe owns no playback engine.
import SwiftUI
#if os(macOS)
import AppKit
#endif

@MainActor final class ProfileStore: ObservableObject {
    struct Viewer { var isKids = false }
    struct Picker { var pinChallenge: Bool? }
    static let shared = ProfileStore()
    @Published var active: Viewer? = Viewer()
    var needsPicker = false
    func pickerPresentation() -> Picker { Picker() }
    static func activeIsKids() -> Bool { shared.active?.isKids == true }
}

enum Keychain {
    static let invalidationKeyPrefix = "invalidation."
    static let fallbackKeyPrefix = "fallback."
}

enum Theme {
    enum Space { static let xs: CGFloat = 8, sm: CGFloat = 12, md: CGFloat = 20, xl: CGFloat = 48, screenInset: CGFloat = 20 }
    enum Typography { static let sectionTitle = Font.title2 }
    enum Palette { static let textPrimary = Color.white, textSecondary = Color.gray, canvas = Color.black }
}

extension View {
    func vortxSettingsCard() -> some View { background(Color.gray.opacity(0.1)) }
    func vortxCardButton() -> some View { self }
    func playerControlSurface<S: Shape>(in shape: S, active: Bool = false, prominent: Bool = false) -> some View {
        background(active ? Color.orange : Color.black, in: shape)
    }
}

@MainActor @propertyWrapper struct StateSlot<T> {
    final class Cell { var value: T; init(_ value: T) { self.value = value } }
    private let cell: Cell
    init(wrappedValue: T) { cell = Cell(wrappedValue) }
    var wrappedValue: T {
        get { cell.value }
        nonmutating set { cell.value = newValue }
    }
}

enum PlayerTimeChrome {
    static func seek(_ seconds: Double) -> String { String(seconds) }
    static func control(_ title: StaticString) -> String { String(describing: title) }
    static func cycleMode() {}
}
final class Events { var values = [String]() }
final class ProbePlayer { var activeLoadToken: UUID? = UUID() }
struct ProbeCoordinator { let player: ProbePlayer? = ProbePlayer() }
@MainActor struct Party {
    @StateSlot var chatExpanded = false
    func toggleChat(_ ticket: Int) { chatExpanded.toggle() }
}

// BACKUP_POLICY

#if !os(tvOS)
struct CoreStream {}
struct CoreStreamSourceGroup { let streams = [CoreStream(), CoreStream()] }
enum StreamRanking {
    static func hasMultipleResolutions(_ groups: [CoreStreamSourceGroup]) -> Bool { !groups.isEmpty }
}
enum SkipEditPolicy {
    static func canEdit(isLiveContent: Bool, contentId: String) -> Bool { !isLiveContent }
}

// TOUCH_VIEWS

@MainActor struct PlayerScreen {
    struct Meta { let libraryId = "synthetic" }
    enum Panel: String { case speed, subtitles, audio, video, quality, sources, episodes, chapters, sleep, info, playerSettings, customizeControls }
    let events = Events()
    let coordinator = ProbeCoordinator()
    var speed = 1.0, sleepLabel = "Sleep"
    var isEpisodePlaybackContext = true, hasChapters = true, sleepArmed = false
    var currentWatchPartyContext: Int?
    var privatePlayback: UUID?
    var isLive = false, showSkipDBEdit = false
    let curMeta: Meta? = Meta()
    let partyLobby = Party()
    @StateSlot var audioTracks = [1]
    @StateSlot var playerActionLayout = PlayerActionLayout()
    @StateSlot var currentSourceGroups = [CoreStreamSourceGroup()]
    @StateSlot var showExternalChooser = false
    @StateSlot var hideTask: Task<Void, Never>?
    func canPickSource(_ stream: CoreStream) -> Bool { true }
    func playerChatTicket(eligible: Bool) -> Int? { nil }
    func openPlayerBrowser() -> Bool { events.values.append("browser"); return true }
    func openPanel(_ panel: Panel) { events.values.append(panel.rawValue) }
    func speedLabel(_ value: Double) -> String { String(value) }
    func beginWatchParty() {}
    func noteInteraction() {}
    func grabFrame() { events.values.append("grab") }
    func engageLock() {}
    func toggleSkipDBEditor() {}
    func restartFromBeginning() {}

    // TOUCH_METHODS
}
#endif

#if !os(iOS)
struct PlayerSourceBadges {}

@MainActor struct TVProbe {
    // TV_TYPES

    @StateSlot private var selected: Control = .play
    @StateSlot private var lastButton: Control = .play
    @StateSlot private var panelKind = PanelKind.playerSettings
    @StateSlot private var playerActionLayout = PlayerActionLayout(platform: .television)
    @StateSlot private var editingControl = PlayerBarAction.subs
    @StateSlot private var showOptions = true
    @StateSlot private var canOpenSources = true
    @StateSlot private var isSeekable = false
    @StateSlot private var canOpenStationHUD = false
    private func openStationHUD() { openPanel(.stationHUD) }
    @StateSlot private var canOpenWatchParty = false
    @StateSlot private var playerChatTicket: Int?
    @StateSlot private var audioTracks = [1]
    @StateSlot private var hasQualityOptions = true
    @StateSlot private var episodeControlAvailability = (previous: true, next: true)
    private let seekStep = "10", seekStepSeconds = 10.0
    private let timeLabelShown = true, isPaused = false, scrubbing = false, currentTime = 1.0
    private let isEpisodePlaybackContext = true, hasChapters = true, canEditSkip = true
    private let partyLobby = Party(), events = Events()
    private let coordinator = ProbeCoordinator()
    private let sleepMinutes: Int? = nil
    private let sleepAtEpisodeEnd = false
    private enum Direction { case previous, next }
    private func openPanel(_ kind: PanelKind, preferredAccessibilityID: String? = nil) {
        panelKind = kind
        showOptions = true
        events.values.append(preferredAccessibilityID ?? kind.rawValue)
    }
    private func closePanel() { showOptions = false }
    private func controlAccessibilityLabel(_ c: Control) -> String { c.rawValue }
    private func ctrlButton(_ c: Control, _ icon: String, big: Bool = false) -> some View {
        Image(systemName: icon).frame(width: big ? 92 : 64, height: big ? 92 : 64)
            #if os(macOS)
            .background(ButtonMarker(key: c.rawValue))
            #endif
    }
    private func saveProgress(at time: Double) {}
    private func leavePlayback() {}
    private func flashControls() {}
    private func openWatchPartyPanel() {}
    private func commitScrub() {}
    private func toggle() {}
    private func restart() {}
    private func seek(_ seconds: Double) {}
    private func requestManualEpisodeNavigation(_ direction: Direction) {}
    private func openPlayerBrowser() -> Bool { events.values.append("browser"); return true }
    private func openSkipEditor() {}

    #if os(macOS)
    private struct ButtonMarker: NSViewRepresentable {
        let key: String
        func makeNSView(context: Context) -> NSView {
            let v = NSView()
            v.identifier = NSUserInterfaceItemIdentifier("button." + key)
            return v
        }
        func updateNSView(_ nsView: NSView, context: Context) {}
    }

    private func positions<V: View>(in view: V) -> [String: CGRect] {
        let host = NSHostingView(rootView: view)
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        var buttons = [String: CGRect]()
        func scan(_ v: NSView) {
            if let id = v.identifier?.rawValue, id.hasPrefix("button.") {
                buttons[String(id.dropFirst(7))] = v.convert(v.bounds, to: host)
            }
            for child in v.subviews { scan(child) }
        }
        scan(host)
        return buttons
    }

    private struct PlayerTouchIconButton: View {
        let icon: String
        let label: String
        let action: () -> Void
        var body: some View { ButtonMarker(key: icon).frame(width: 44, height: 44) }
    }

    // TOUCH_TRANSPORT

    private func checkTouch(width: CGFloat, previous: Bool, next: Bool) {
        let transport = PlayerTouchTransport(paused: false, live: false, seekStep: "10",
            previous: previous ? PlayerTouchIconButton(icon: "prev", label: "", action: {}) : nil,
            next: next ? PlayerTouchIconButton(icon: "next", label: "", action: {}) : nil,
            backward: {}, forward: {}, toggle: {})
        let buttons = positions(in: transport.frame(width: width))
        guard let back = buttons["gobackward.10"], let forward = buttons["goforward.10"],
              abs(back.midX + forward.midX - width) <= 1,
              back.maxX <= width / 2 - 32, forward.minX >= width / 2 + 32,
              (buttons["prev"]?.maxX ?? 0) < back.minX,
              (buttons["next"]?.minX ?? width) > forward.maxX else {
            print("FAIL unbalanced touch transport", width, previous, next, buttons)
            exit(1)
        }
    }

    private func checkGeometry(width: CGFloat) {
        let layout = actionGroups
        let buttons = positions(in: actionStrip(layout).frame(width: width))
        precondition(buttons.count == layout.row.count)
        guard let play = buttons[Control.play.rawValue], abs(play.midX - width / 2) <= 1 else {
            print("FAIL off-centre Play", width, buttons[Control.play.rawValue]?.midX ?? -1)
            exit(1)
        }
        var edge: CGFloat = 0
        for key in layout.row {
            guard let rect = buttons[key.rawValue], rect.minX >= edge, rect.maxX <= width else {
                print("FAIL control order or overlap", width, key.rawValue, buttons[key.rawValue] as Any)
                exit(1)
            }
            edge = rect.maxX
        }
        if let back = buttons[Control.back.rawValue], let next = buttons[Control.fwd.rawValue] {
            precondition(abs(play.midX - back.midX - (next.midX - play.midX)) <= 1)
        }
    }
    #endif

    // TV_METHODS

    static func verify() {
        let tv = TVProbe()
        precondition(tv.buttonRow == [.settings, .aspect, .playback, .sources, .quality, .restart, .prev, .back,
            .play, .fwd, .next, .audio, .subs, .skipEdit, .episodes, .chapters])
        precondition(tv.actionGroups.more == [.sleep])
        tv.canOpenStationHUD = true
        precondition(tv.actionGroups.transport == [.stations, .play])
        tv.isSeekable = true
        guard tv.actionGroups.transport.contains(.stations), tv.actionGroups.transport.contains(.back),
              tv.actionGroups.transport.contains(.fwd), tv.actionGroups.transport.contains(.restart) else {
            print("FAIL seekable live playback lost an existing control")
            exit(1)
        }
        tv.activate(.stations)
        precondition(tv.panelKind == .stationHUD)
        tv.canOpenStationHUD = false
        tv.canOpenWatchParty = true
        tv.playerChatTicket = 3
        tv.playerActionLayout.edit(.sleep, .toggle)
        let groups = tv.actionGroups
        precondition(groups.leading == [.settings, .watchParty, .aspect, .playback, .sources, .quality])
        precondition(groups.trailing == [.audio, .subs, .partyChat, .skipEdit, .episodes, .chapters, .sleep])
        precondition(groups.more.isEmpty)
        #if os(macOS)
        let host = NSHostingView(rootView: HStack { ForEach(groups.row, id: \.self) { tv.actionButton($0) } })
        host.frame.size = host.fittingSize
        host.layoutSubtreeIfNeeded()
        precondition(host.bounds.height == 92)
        #endif
        #if os(macOS)
        for width: CGFloat in [320, 393, 1024] {
            for previous in [false, true] {
                for next in [false, true] {
                    tv.checkTouch(width: width, previous: previous, next: next)
                }
            }
        }
        for width: CGFloat in [1600, 1800] {
            for previous in [false, true] {
                for next in [false, true] {
                    tv.episodeControlAvailability = (previous, next)
                    tv.checkGeometry(width: width)
                }
            }
            tv.canOpenStationHUD = true
            for seek in [false, true] {
                tv.isSeekable = seek
                tv.checkGeometry(width: width)
            }
            tv.canOpenStationHUD = false
        }
        print("PASS centred Play, mirrored seek controls and every remote action in visual order")
        #endif
        tv.activate(.sleep)
        precondition(tv.panelKind == .sleep)
        tv.openPanel(.customizeControls)
        tv.actionEditorRows().first { $0.accessibilityID == "player.edit.subs" }!.action()
        precondition(tv.panelKind == .editControl)
        tv.editControlRows().first { $0.accessibilityID == "player.move.earlier" }!.action()
        precondition(tv.events.values.last == "player.edit.subs" && tv.actionGroups.trailing.prefix(2) == [.subs, .audio])
        tv.selected = .subs
        tv.lastButton = .subs
        for action in tv.playerActionLayout.toolbar { tv.playerActionLayout.edit(action, .toggle) }
        tv.restoreActionFocus(tv.buttonRow)
        precondition(tv.selected == .play && tv.lastButton == .play)
        precondition(tv.buttonRow == [.settings, .restart, .prev, .back, .play, .fwd, .next])
        #if os(macOS)
        tv.checkGeometry(width: 1600)
        #endif
        tv.selected = .scrub
        tv.restoreActionFocus(tv.buttonRow)
        precondition(tv.selected == .scrub)
        tv.activate(.settings)
        let controls = tv.moreControlRows(tv.actionGroups.more)
        let prior = tv.coordinator.player!.activeLoadToken
        tv.coordinator.player!.activeLoadToken = UUID()
        controls.first { $0.accessibilityID == "player.more.subs" }!.action()
        guard tv.panelKind == .playerSettings else {
            print("FAIL Apple TV dispatched an old menu action on a new load")
            exit(1)
        }
        tv.coordinator.player!.activeLoadToken = prior
        tv.playerChatTicket = 4
        controls.first { $0.accessibilityID == "player.more.partyChat" }!.action()
        precondition(!tv.partyLobby.chatExpanded && tv.showOptions)
        tv.canOpenSources = false
        tv.audioTracks = []
        tv.playerChatTicket = nil
        tv.canOpenWatchParty = false
        tv.hasQualityOptions = false
        let unavailable: Set<Control> = [.sources, .audio, .partyChat, .watchParty, .quality]
        precondition(unavailable.isDisjoint(with: tv.actionGroups.more))
        controls.first { $0.accessibilityID == "player.more.sources" }!.action()
        precondition(tv.panelKind == .playerSettings, "stale hidden action ran")
        controls.first { $0.accessibilityID == "player.more.subs" }!.action()
        precondition(tv.panelKind == .subtitles)
        tv.activate(.settings)
        controls.first { $0.accessibilityID == "player.more.episodes" }!.action()
        precondition(tv.events.values.last == "browser" && tv.showOptions)
        tv.activate(.settings)
        controls.first { $0.accessibilityID == "player.customize" }!.action()
        let reset = tv.actionEditorRows().first { $0.accessibilityID == "player.reset" }!
        ProfileStore.shared.active = .init(isKids: true)
        reset.action()
        precondition(tv.playerActionLayout.toolbar.isEmpty && tv.actionEditorRows().isEmpty)
        ProfileStore.shared.active = .init()
        reset.action()
        precondition(tv.playerActionLayout == PlayerActionLayout(platform: .television))
        print("PASS production TV button rendering, focus recovery, remote edit, secondary routing, stale eligibility and kids checks")
    }
}
#endif
