import AVFoundation
import Combine
import SwiftUI

typealias MiniPlayerOwner = MiniPlayerVisit<PlaybackInfoOwner>

@MainActor extension MiniPlayerAccess {
    static func current(screen: UUID, viewer: PlaybackMutationTarget, player: (any PlayerEngine)?,
                        ordinaryVideo: Bool, local: Bool, settled: Bool, party: Bool,
                        unrestricted: Bool) -> Self {
        let sync = VortXSyncManager.shared
        var signedIn = false
        if case .native(let binding?) = viewer, case .account(let id) = binding.credential.scope {
            signedIn = sync.isSignedIn && sync.accountRestoreState == .ready && !sync.accountSignInAgainRequired
                && sync.account?.id == id.uuidString.lowercased()
                && CredentialScopeRegistry.shared.isCurrent(binding.credential)
        }
        let external = (player as? AVPlayerEngineController)?.player.isExternalPlaybackActive == true
        return .init(signedIn: signedIn, unrestricted: unrestricted && PlaybackProblemViewer.allows(viewer),
                     ownsPlayer: FullscreenPlaybackGate.shared.ownsOnlyPlayer(screen),
                     ordinaryVideo: ordinaryVideo, local: local && !external,
                     settled: settled && player?.activeLoadToken != nil, party: party)
    }

    static func permitsViewer(_ viewer: PlaybackMutationTarget) -> Bool {
        CoreBridge.shared.isUnrestrictedActiveAdult(viewer) && ProfileStore.shared.nativeProfileError == nil
    }

    func owner(screen: UUID, viewer: PlaybackMutationTarget, player: (any PlayerEngine)?,
               source: Int, episode: Int) -> MiniPlayerOwner? {
        guard allowed, case .native(let binding?) = viewer, let media = PlaybackInfoOwner(player) else { return nil }
        return .init(screen: screen, viewer: binding.sessionGeneration, media: media, source: source, episode: episode)
    }
}

/// Keep the render host and its caption layer in one SwiftUI branch, including on rotation.
struct MiniPlayerSurface: ViewModifier {
    let docked: Bool
    let remote: Bool
    var fullBleed = true

    // A clipped container must reach the same screen edges as its original video layer.
    var ignoredEdges: Edge.Set { fullBleed && !docked ? .all : [] }

    func body(content: Content) -> some View {
        GeometryReader { proxy in
            let bounds = CGRect(origin: .zero, size: proxy.size)
            let frame = docked ? MiniPlayerLayout(size: proxy.size, remote: remote).video : bounds
            content
                .frame(width: frame.width, height: frame.height)
                .clipped()
                .position(x: frame.midX, y: frame.midY)
        }
        .ignoresSafeArea(edges: ignoredEdges)
        .allowsHitTesting(!docked)
    }
}

/// The player owns all transport. Neither the dock nor the window control retains a second engine.
extension MiniPlayerAction {
    func label(paused: Bool) -> String {
        switch self {
        case .restore: String(localized: "Restore player")
        case .playPause: paused ? String(localized: "Play") : String(localized: "Pause")
        case .close: String(localized: "Close player")
        }
    }
    func symbol(paused: Bool) -> String {
        switch self {
        case .restore: "arrow.up.left.and.arrow.down.right"
        case .playPause: paused ? "play.fill" : "pause.fill"
        case .close: "xmark"
        }
    }
}

struct MiniPlayerControls: View {
    let snapshot: PlayerBrowseMenu
    let paused: Bool
    let frame: CGRect
    let valid: () -> Bool
    let activate: (UUID, PlayerBrowsePolicy.Cell) -> Void

    var body: some View {
        VStack(spacing: snapshot.remote ? 18 : 6) {
            if frame.height > (snapshot.remote ? 180 : 90) {
                Text(verbatim: snapshot.meta.name.addonDisplayText)
                    .font(.headline).lineLimit(1).foregroundStyle(.white)
            }
            HStack(spacing: snapshot.remote ? 24 : 2) {
                ForEach(MiniPlayerAction.allCases, id: \.rawValue) { action in
                    let cell = PlayerBrowsePolicy.Cell(row: .mini, index: action.rawValue)
                    #if os(tvOS)
                    control(action, selected: snapshot.policy.focus == cell).accessibilityHidden(true)
                    #else
                    Button {
                        guard valid() else { return }
                        activate(snapshot.id, cell)
                    } label: { control(action, selected: false) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: action.label(paused: paused)))
                    .accessibilityIdentifier("player.mini.\(action.rawValue)")
                    .help(action.label(paused: paused))
                    #endif
                }
                #if os(macOS)
                MiniPlayerWindowButton(lease: snapshot.windowLease, valid: valid).frame(width: 44, height: 44)
                #endif
            }
        }
        .frame(width: frame.width, height: frame.height)
        .position(x: frame.midX, y: frame.midY)
    }

    private func control(_ action: MiniPlayerAction, selected: Bool) -> some View {
        let side: CGFloat = snapshot.remote ? 82 : 44
        return Image(systemName: action.symbol(paused: paused))
            .font(.system(size: snapshot.remote ? 32 : 17, weight: .semibold))
            .foregroundStyle(selected ? Color.black : .white)
            .frame(width: side, height: side)
            .background(selected ? Color.white : Color.white.opacity(0.16), in: Circle())
            .contentShape(Rectangle())
    }
}

#if os(macOS)
import AppKit

/// Restore synchronously before leaving the player, even if a SwiftUI transition
/// keeps the outgoing view alive until a later run-loop turn.
@MainActor final class MiniPlayerWindowLease {
    fileprivate let id = UUID()
    fileprivate weak var button: MiniPlayerWindowButton.PinButton?

    func retire() {
        guard let button, button.lease == id else { return }
        button.retire()
        button.valid = nil
        button.isHidden = true
        self.button = nil
    }
}

/// AppKit supplies the actual owner, even when a different app window has keyboard focus.
/// No window lookup by key/main window and no activation or ordering on behalf of the user.
private struct MiniPlayerWindowButton: NSViewRepresentable {
    let lease: MiniPlayerWindowLease
    let valid: () -> Bool

    func makeNSView(context: Context) -> PinButton { PinButton(frame: .zero) }
    func updateNSView(_ button: PinButton, context: Context) {
        if button.lease != lease.id { button.retire() }
        if lease.button !== button { lease.retire() }
        button.lease = lease.id
        lease.button = button
        button.valid = valid
        button.refresh()
    }
    static func dismantleNSView(_ button: PinButton, coordinator: ()) {
        button.retire()
        button.valid = nil
        NotificationCenter.default.removeObserver(button)
    }

    final class PinButton: NSButton {
        var lease = UUID()
        var valid: (() -> Bool)?
        private var pin = MiniPlayerPin()

        override func viewWillMove(toWindow next: NSWindow?) {
            if next !== window {
                retire()
                NotificationCenter.default.removeObserver(self)
            }
            super.viewWillMove(toWindow: next)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            isBordered = false
            imagePosition = .imageOnly
            contentTintColor = .white
            target = self
            action = #selector(togglePin)
            let center = NotificationCenter.default
            for event in [NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification,
                          NSWindow.willEnterFullScreenNotification, NSWindow.willBeginSheetNotification,
                          NSWindow.didChangeScreenNotification] {
                center.addObserver(self, selector: #selector(boundary(_:)), name: event, object: window)
            }
            center.addObserver(self, selector: #selector(boundary(_:)), name: NSApplication.willTerminateNotification, object: nil)
            for event in [NSWindow.didDeminiaturizeNotification, NSWindow.didExitFullScreenNotification,
                          NSWindow.didEndSheetNotification, NSWindow.didBecomeKeyNotification] {
                center.addObserver(self, selector: #selector(refreshNotification(_:)), name: event, object: window)
            }
            refresh()
        }

        private var available: Bool {
            guard let window, window.screen != nil, window.isVisible, !window.isMiniaturized,
                  window.attachedSheet == nil, window.sheetParent == nil, !(window is NSPanel),
                  !window.styleMask.contains(.fullScreen), valid != nil else { return false }
            return pin.active ? window.level == .floating : window.level.rawValue < NSWindow.Level.floating.rawValue
        }

        @objc private func togglePin() {
            guard let window else { return }
            if pin.active { retire() }
            else if pin.claim(host: ObjectIdentifier(window), lease: lease, level: window.level.rawValue,
                              floating: NSWindow.Level.floating.rawValue, allowed: available && valid?() == true) {
                window.level = .floating
            }
            refresh()
        }

        @objc private func boundary(_ note: Notification) {
            retire()
            isHidden = true
            if note.name == NSWindow.didChangeScreenNotification { refresh() }
        }

        @objc private func refreshNotification(_ note: Notification) { refresh() }

        func retire() {
            guard let window, let original = pin.restore(host: ObjectIdentifier(window), lease: lease,
                                                        level: window.level.rawValue) else { return }
            window.level = NSWindow.Level(rawValue: original)
        }

        func refresh() {
            if !available { retire() }
            isHidden = !available
            let text = pin.active ? String(localized: "Stop keeping player on top") : String(localized: "Keep player on top")
            guard toolTip != text else { return }
            image = NSImage(systemSymbolName: pin.active ? "pin.slash.fill" : "pin", accessibilityDescription: text)
            setAccessibilityLabel(text)
            toolTip = text
        }
    }
}
#endif

/// Only already visible, resident catalogue pages are eligible. This secondary surface never
/// requests pagination, looks up a source or reads Continue Watching or library history.
@MainActor enum MiniPlayerHome {
    static func titles(for viewer: PlaybackMutationTarget, excluding current: PlaybackMeta) -> [MetaPreview] {
        let store = HomeCatalogueStore.shared
        let core = CoreBridge.shared
        guard store.owner?.target == viewer, core.homeCatalogueAdmitted,
              !HomeRailPreferences.shared.isHidden(.addonCatalogs),
              store.layout.watching.visibility != .hide,
              let mask = RecommendationFeedback.shared.mask else { return [] }
        let hidden = CatalogPrefsStore.hidden()
        let allowed = Set(core.allCatalogs.map(\.key)).subtracting(hidden)
        let layout = store.layout
        let board = HomeCataloguePresentation(board: core.boardRows, layout: layout, hidden: hidden,
                                              demand: core.homeCatalogueDemand)
        let region = CatalogPreferences.shared.homeCatalogueRegion
        let rows = board.visibleRows(expanded: store.window.expanded).filter {
            ($0.type == "movie" || $0.type == "series") && allowed.contains($0.id)
                && layout.visible(HomeCatalogueLayout.catalogue($0.id))
        }
        let currentID = PlayerBrowseMenu.catalogID(for: current) ?? current.libraryId
        var seen: Set<String> = [current.type + ":" + PlayerBrowsePolicy.comparisonID(currentID, type: current.type)]
        var cards: [MetaPreview] = []
        for index in 0..<12 {
            for row in rows where row.items.indices.contains(index) {
                let item = row.items[index]
                guard item.type == row.type,
                      PlayerBrowsePolicy.publicID(item.id, type: item.type),
                      HomeCatalogueCards.eligible(item, region: region),
                      mask.allows(type: item.type, id: item.id),
                      seen.insert(item.type + ":" + PlayerBrowsePolicy.comparisonID(item.id, type: item.type)).inserted else { continue }
                cards.append(.init(id: item.id, type: item.type, name: item.name, poster: item.poster,
                                   posterShape: item.posterShape, popularity: nil))
                if cards.count == 48 { return cards }
            }
        }
        return cards
    }
}

/// Refresh the expensive native adult check at viewer boundaries and at every command.
struct MiniPlayerBoundaries: View {
    let player: (any PlayerEngine)?
    let changed: () -> Void
    let routeLost: () -> Void
    private let sync = VortXSyncManager.shared

    var body: some View {
        Color.clear
            .onAppear(perform: changed)
            .onReceive(FullscreenPlaybackGate.shared.$activePlayers.dropFirst().receive(on: DispatchQueue.main)) { _ in changed() }
            .onReceive(CoreBridge.shared.homeProfilePublished.receive(on: DispatchQueue.main)) { _ in changed() }
            .onReceive(ProfileStore.shared.$profiles.dropFirst().receive(on: DispatchQueue.main)) { _ in changed() }
            .onReceive(ProfileStore.shared.$pickedThisLaunch.dropFirst().receive(on: DispatchQueue.main)) { _ in changed() }
            .onReceive(ProfileStore.shared.$activeID.dropFirst().receive(on: DispatchQueue.main)) { _ in changed() }
            .onReceive(ProfileStore.shared.$nativeProfileError.dropFirst().receive(on: DispatchQueue.main)) { _ in changed() }
            .onReceive(sync.$isSignedIn.dropFirst().receive(on: DispatchQueue.main)) { _ in changed() }
            .onReceive(sync.$account.dropFirst().receive(on: DispatchQueue.main)) { _ in changed() }
            .onReceive(sync.$accountRestoreState.dropFirst().receive(on: DispatchQueue.main)) { _ in changed() }
            .onReceive(sync.accountReconnectChanges.merge(with: sync.backupUploadReconnectChanges)
                .dropFirst(2).receive(on: DispatchQueue.main)) { _ in changed() }
            .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
                .merge(with: NotificationCenter.default.publisher(for: CoreBridge.xperienceContextChangedNote))
                .receive(on: DispatchQueue.main)) { _ in changed() }
            .background {
                if let direct = player as? AVPlayerEngineController {
                    Color.clear.onReceive(direct.player.publisher(for: \.isExternalPlaybackActive)
                        .removeDuplicates().dropFirst().receive(on: DispatchQueue.main)) { active in
                            if active { routeLost() }
                            changed()
                        }
                }
            }
            #if os(iOS) || os(tvOS)
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
                .receive(on: DispatchQueue.main)) { note in
                    guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                          AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
                    routeLost()
                    changed()
                }
            #endif
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
