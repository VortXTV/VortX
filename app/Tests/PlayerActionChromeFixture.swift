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
    func playerControlSurface<S: Shape>(in shape: S, active: Bool = false) -> some View {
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
    private let episodeControlAvailability = (previous: true, next: true)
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

    // TV_METHODS

    static func verify() {
        let tv = TVProbe()
        precondition(tv.buttonRow == [.settings, .aspect, .playback, .sources, .quality, .restart, .back, .prev,
            .play, .next, .fwd, .audio, .subs, .skipEdit, .episodes, .chapters])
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
        precondition(tv.buttonRow == [.settings, .restart, .back, .prev, .play, .next, .fwd])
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
