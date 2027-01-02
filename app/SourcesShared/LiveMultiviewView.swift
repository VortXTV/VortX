#if !CINEMA_UI_SMOKE_RENDERER
import Combine
import SwiftUI

struct LiveMultiviewChoices {
    struct Entry: Identifiable {
        let channel: LiveGuideChannel
        let title: String
        let subtitle: String
        var id: String { channel.key }
    }

    let entries: [Entry]
    let byID: [String: Entry]

    init(_ directory: LiveAlternativeDirectory, refused: Set<String> = []) {
        var supported: [String: Bool] = [:]
        entries = directory.entries.enumerated().compactMap { index, entry in
            let channel = entry.channel
            if supported[channel.addonBase] == nil {
                supported[channel.addonBase] = LiveMultiviewDirect.supportsManifest(channel.addonBase)
            }
            guard channel.isLinearStation, !refused.contains(channel.key), supported[channel.addonBase] == true,
                  LiveMultiviewDirect.supportsID(channel.id) else { return nil }
            let fallback = String(localized: "Channel \(index + 1)")
            return Entry(channel: channel, title: Self.caption(channel.guideName) ?? fallback,
                         subtitle: Self.caption(entry.detail) ?? fallback)
        }
        byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
    }

    func search(_ value: String, excluding selected: Set<String>) -> [Entry] {
        let query = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter { !selected.contains($0.id) && (query.isEmpty ||
            $0.title.localizedStandardContains(query) || $0.subtitle.localizedStandardContains(query)) }
    }

    private static func caption(_ text: String) -> String? {
        guard text.utf8.count <= 256, !text.contains(where: { "/\\@?=&%".contains($0) }),
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return LiveAgendaCaption.safe(text)
    }
}

/// Capture the displayed lineup once, including pending edits not yet reflected
/// by the board. A late callback must still own this exact viewer and installation.
@MainActor
private struct LiveMultiviewRequest: Identifiable {
    let id = UUID()
    let access: LiveStationAccess
    let catalogueID: UUID
    let region: String
    let hidden: Set<String>
    let disabled: Set<String>
    let choices: LiveMultiviewChoices
    let allowances: [String: CoreMeta.LiveAllowance]

    init?(_ access: LiveStationAccess) {
        guard access.allowsAlternatives, let catalogue = access.catalogue else { return nil }
        self.access = access
        catalogueID = catalogue.id
        region = LiveViewerLease.region
        hidden = CatalogPrefsStore.hidden()
        disabled = ProfileStore.activeDisabledAddons()
        let rows = CoreBridge.shared.liveBoardRows
        allowances = LiveViewerLease.allowances(in: rows, installed: CoreBridge.shared.addons)
        var refused = LiveViewerLease.refusedChannels(in: rows, region: region)
        for (key, allowance) in allowances where allowance.remaining == 0 { refused.insert(key) }
        choices = LiveMultiviewChoices(catalogue.alternatives.directory(for: catalogue.visible,
            hidden: hidden, disabled: disabled), refused: refused)
        guard current else { return nil }
    }

    var current: Bool {
        #if os(iOS)
        let cast = GoogleCastManager.shared.state
        guard !cast.owned, !cast.connecting, !cast.suspended else { return false }
        #endif
        return access.allowsAlternatives && !WatchPartyLobby.shared.connected &&
            hidden == CatalogPrefsStore.hidden() && disabled == ProfileStore.activeDisabledAddons() &&
            region == LiveViewerLease.region && access.catalogue?.id == catalogueID
    }

    func makePlayer(_ key: String) -> LiveMultiviewPlayer? {
        guard current, let channel = choices.byID[key]?.channel,
              access.accepts(channel), access.permitsAlternative(channel) else { return nil }
        return LiveMultiviewPlayer(channel: channel, supplied: allowances[key] ?? .init())
    }
}

struct LiveMultiviewButton: View {
    @State private var request: LiveMultiviewRequest?
    @State private var unavailable = false
    @ObservedObject private var profiles = ProfileStore.shared

    var body: some View {
        let access = LiveStationAccess()
        if access.allowsAlternatives {
            Button {
                guard !FullscreenPlaybackGate.shared.playerActive,
                      let opened = LiveMultiviewRequest(access) else { unavailable = true; return }
                request = opened
            } label: {
                Label("Multiview", systemImage: "rectangle.split.2x2")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .accessibilityIdentifier("live.multiview")
            #if os(tvOS)
            .fullScreenCover(item: $request) { opened in screen(opened) }
            #else
            .platformFullScreenPlayerCover(item: $request) { opened in screen(opened) }
            #endif
            .alert("Multiview unavailable", isPresented: $unavailable) {
                Button("Done", role: .cancel) {}
            } message: {
                Text("Check your profile and Live TV lineup. Close other playback, casting or Watch Party first.")
            }
        }
    }

    private func screen(_ opened: LiveMultiviewRequest) -> some View {
        LiveMultiviewScreen(request: opened) {
            if request?.id == opened.id { request = nil }
        }
    }
}

private struct LiveMultiviewScreen: View {
    private enum Page: Equatable { case grid, choose(Int), allowance }
    private enum Focus: Hashable { case back, search, channel(String), limit(Int) }
    let request: LiveMultiviewRequest
    @StateObject private var session: LiveMultiviewSession
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var core = CoreBridge.shared
    @ObservedObject private var gate = FullscreenPlaybackGate.shared
    private let dismiss: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(TabBarPrefs.hideLive) private var hidden = false
    @FocusState private var focus: Focus?
    @State private var page = Page.grid
    @State private var query = ""
    @State private var proposed = 1
    @State private var large = false
    @State private var presented = false

    init(request: LiveMultiviewRequest, dismiss: @escaping () -> Void) {
        self.request = request
        self.dismiss = dismiss
        _session = StateObject(wrappedValue: LiveMultiviewSession(current: { request.current },
            hardware: LiveMultiviewPlayer.capacity, allowance: { request.allowances[$0]?.remaining },
            create: request.makePlayer))
    }

    private var available: Bool { !hidden && session.valid }
    private var active: Bool { presented && available && scenePhase == .active }

    var body: some View {
        Group {
            if !available {
                Color.black.onAppear(perform: close)
            } else if session.expanded {
                grid
                    .background(Color.black.ignoresSafeArea())
                    .overlay(alignment: .topLeading) {
                        backButton.padding(Theme.Space.sm)
                    }
            } else {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    HStack(spacing: Theme.Space.sm) {
                        backButton
                        if page == .grid { layoutControls }
                        else {
                            Text(page == .allowance ? LocalizedStringKey("Stream limit") : LocalizedStringKey("Choose a channel"))
                                .font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                        }
                    }
                    switch page {
                    case .grid:
                        if request.choices.entries.isEmpty {
                            Text("No supported channels. Multiview needs a visible live channel with a direct, unencrypted HLS stream.")
                                .font(Theme.Typography.body)
                            Spacer()
                        } else {
                            grid
                            if let issue = session.issue { message(issue.message) }
                            else if case let .failed(problem) = session.panes[session.selected]?.status {
                                message(problem.message)
                            } else if session.active == 0 {
                                message(String(localized: "Choose a pane, then press Play. Confirm your stream limit to watch more than one channel."))
                            }
                            playbackControls
                        }
                    case .choose(let index): picker(index)
                    case .allowance: allowance
                    }
                }
                .padding(Theme.Space.sm)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .foregroundStyle(Theme.Palette.textPrimary)
        .onAppear { presented = true }
        .onDisappear { presented = false; session.close() }
        .onValueChange(of: scenePhase) { phase in if phase != .active { close() } }
        .onValueChange(of: gate.activePlayers) { _ in session.recheck() }
        .onValueChange(of: available) { value in if !value { close() } }
        .onReceive(ProfileStore.shared.$activeID.removeDuplicates().dropFirst()) { _ in close() }
        .onReceive(WatchPartyLobby.shared.$connected) { if $0 { close() } }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                session.recheck()
                if !active { close(); return }
            }
        }
        #if os(macOS) || os(tvOS)
        .onExitCommand(perform: back)
        #endif
    }

    private var grid: some View {
        LiveMultiviewGrid(session: session, choices: request.choices, large: large, choose: choose)
    }

    private var backButton: some View {
        Button(action: back) {
            if page == .grid && !session.expanded { Label("Close", systemImage: "xmark") }
            else { Label("Back", systemImage: "chevron.backward") }
        }
        .buttonStyle(ChipButtonStyle(selected: false))
        .focused($focus, equals: .back)
        #if os(iOS)
        .keyboardShortcut(.cancelAction)
        #elseif os(macOS)
        .padding(.leading, 76)
        #endif
    }

    private var layoutControls: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.xs) {
                Button {
                    guard active else { return }
                    proposed = max(1, session.limit)
                    session.suspendAudio(true)
                    page = .allowance
                    focus = .limit(proposed)
                } label: {
                    Label("Streams \(session.active) of \(session.limit)", systemImage: "slider.horizontal.3")
                }
                .accessibilityHint("Confirm the stream limit for this session.")
                .buttonStyle(ChipButtonStyle(selected: false))
                Button { session.setCount(session.count == 2 ? 4 : 2) } label: {
                    if session.count == 2 { Label("Four panes", systemImage: "rectangle.split.2x2") }
                    else { Label("Two panes", systemImage: "rectangle.split.2x1") }
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                Button { large.toggle() } label: {
                    if large { Label("Equal sizes", systemImage: "square.grid.2x2") }
                    else { Label("Enlarge selected pane", systemImage: "arrow.up.left.and.arrow.down.right") }
                }
                .buttonStyle(ChipButtonStyle(selected: large))
            }.padding(.vertical, Theme.Space.xs)
        }
    }

    private var playbackControls: some View {
        let index = session.selected
        let pane = session.panes[index]
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.xs) {
                if let pane {
                    if case .failed = pane.status {
                        Button {
                            guard active, session.panes[index]?.token == pane.token else { return }
                            session.play(pane.channel, in: index)
                        } label: { Label("Retry", systemImage: "arrow.clockwise") }
                    } else {
                        Button { session.toggleMute() } label: {
                            if session.muted { Label("Unmute", systemImage: "speaker.wave.2") }
                            else { Label("Mute", systemImage: "speaker.slash") }
                        }
                        Button { session.toggleExpanded() } label: {
                            Label("Full screen", systemImage: "arrow.up.left.and.arrow.down.right")
                        }
                    }
                    Button { choose(index) } label: { Label("Replace channel", systemImage: "arrow.triangle.2.circlepath") }
                    if index != 0 {
                        Button { session.swapWithFirst() } label: {
                            Label("Swap with first pane", systemImage: "arrow.left.arrow.right")
                        }
                    }
                    Button {
                        if session.panes[index]?.token == pane.token { session.remove(index) }
                    } label: { Label("Remove", systemImage: "minus.circle") }
                } else {
                    Button { choose(index) } label: { Label("Add channel", systemImage: "plus.circle") }
                }
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .padding(.vertical, Theme.Space.xs)
        }
    }

    private func picker(_ index: Int) -> some View {
        let used = Set(session.panes.compactMap { $0?.channel })
        let entries = request.choices.search(query, excluding: used)
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            TextField("Find a channel or playlist", text: $query)
                .padding(Theme.Space.sm)
                .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                .focused($focus, equals: .search)
                .onSubmit { focus = entries.first.map { .channel($0.id) } ?? .back }
            if entries.isEmpty { message(String(localized: "No matching channels.")) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
                    ForEach(entries) { entry in
                        Button {
                            guard active, page == .choose(index) else { return }
                            session.play(entry.id, in: index)
                            showGrid()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: entry.title).font(Theme.Typography.cardTitle).lineLimit(2)
                                    Text(verbatim: entry.subtitle).font(Theme.Typography.label).lineLimit(2)
                                }
                                Spacer()
                                Label("Play", systemImage: "play.fill")
                            }
                            .frame(minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .focused($focus, equals: .channel(entry.id))
                        .accessibilityLabel(Text("Play \(entry.title), \(entry.subtitle)"))
                    }
                }
                .padding(Theme.Space.sm)
            }
        }
    }

    private var allowance: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("How many streams can you use at once?")
                    .font(Theme.Typography.sectionTitle)
                Text("Check your provider’s limit and count streams already in use on other devices. Each pane uses one stream. This choice lasts only until you close Multiview.")
                Text("Device and provider limits can reduce the number available. Remove active channels before lowering the limit.")
                    .foregroundStyle(Theme.Palette.textSecondary)
                HStack(spacing: Theme.Space.sm) {
                    ForEach(1...4, id: \.self) { number in
                        Button { proposed = number } label: {
                            Text(verbatim: String(number))
                                #if os(tvOS)
                                .frame(minWidth: 44, minHeight: 44)
                                #endif
                        }
                        .buttonStyle(ChipButtonStyle(selected: proposed == number))
                        .accessibilityAddTraits(proposed == number ? .isSelected : [])
                        .focused($focus, equals: .limit(number))
                        .disabled(number > session.ceiling || number < session.active)
                    }
                }
                Button {
                    guard active, page == .allowance else { return }
                    if session.confirm(proposed) { showGrid() }
                } label: { Label("Confirm stream limit", systemImage: "checkmark") }
                .buttonStyle(ChipButtonStyle(selected: true))
                .disabled(proposed > session.ceiling || proposed < session.active)
            }
            .font(Theme.Typography.body)
            .frame(maxWidth: 840, alignment: .leading)
            .padding(Theme.Space.md)
        }
        .frame(maxWidth: .infinity)
    }

    private func message(_ value: String) -> some View {
        Text(verbatim: value).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func choose(_ index: Int) {
        guard active, page == .grid else { return }
        session.suspendAudio(true)
        query = ""
        page = .choose(index)
        focus = .search
    }

    private func showGrid() {
        query = ""
        page = .grid
        session.suspendAudio(false)
    }

    private func back() {
        if page != .grid { showGrid() }
        else if session.expanded { session.toggleExpanded() }
        else { close() }
    }

    private func close() {
        presented = false
        session.close()
        dismiss()
    }
}
#endif
