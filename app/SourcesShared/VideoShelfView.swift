import SwiftUI

struct VideoShelfViewer: Hashable {
    let grant: RecommendationFeedback.Viewer
    let selection: UInt64
    let key: String
    func hash(into hasher: inout Hasher) { hasher.combine(key); hasher.combine(selection) }

    @MainActor static var current: Self? {
        let core = CoreBridge.shared, sync = VortXSyncManager.shared
        guard !core.playerActive, !FullscreenPlaybackGate.shared.playerActive, !WatchPartyLobby.shared.connected,
              sync.accountRestoreState == .ready, !sync.accountSignInAgainRequired,
              ProfileStore.shared.nativeProfileError == nil, let grant = RecommendationFeedback.shared.viewer,
              core.isUnrestrictedActiveAdult(grant.target),
              let profile = PlayerAutomaticCaptionChoice.preferenceProfile(grant.target, core: core) else { return nil }
        return Self(grant: grant, selection: ContinueWatchingPreferences.selectionEpoch,
                    key: RecommendationFeedback.videoShelfPrefix + profile.uuidString + "." + grant.stamp)
    }
}

@MainActor struct VideoShelfView: View {
    let viewer: VideoShelfViewer
    private typealias Shelf = VideoShelf<VideoShelfViewer>
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var sync = VortXSyncManager.shared
    @ObservedObject private var gate = FullscreenPlaybackGate.shared
    @ObservedObject private var party = WatchPartyLobby.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var visible = false
    @State private var rows: [VideoLink]?
    @State private var input = ""
    @State private var label = ""
    @State private var search = ""
    @State private var message: String?
    @State private var handoff: UUID?
    @State private var clearing = false
    @State private var deleting: VideoLink?

    private var shelf: Shelf {
        Shelf(owner: viewer, key: viewer.key, current: { visible && phase == .active ? .current : nil })
    }

    var body: some View {
        let admitted = viewer == VideoShelfViewer.current
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                Label("Videos", systemImage: "play.square.stack").font(Theme.Typography.screenTitle)
                if admitted && visible && phase != .background {
                    if let rows { library(rows) }
                    else if phase == .active {
                        Text("Couldn’t read your saved links on this device.")
                        Button("Retry") { rows = shelf.read() }
                    }
                    if rows?.isEmpty != true {
                        Button("Clear all links", role: .destructive) { clearing = true }
                    }
                }
            }
            .buttonStyle(ChipButtonStyle())
            .padding(Theme.Space.md)
            .frame(maxWidth: 1100, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(macOS)
        .macBackAffordance(reservingSpace: true)
        #endif
        .onAppear { visible = true; refresh() }
        .onDisappear { visible = false; reset() }
        .onValueChange(of: admitted) { if !$0 { refresh() } }
        .onValueChange(of: phase) { if $0 == .background { reset() } else if $0 == .active { refresh() } }
        .onReceive(CoreBridge.shared.$revision.receive(on: DispatchQueue.main)) { _ in
            if visible && viewer != VideoShelfViewer.current { refresh() }
        }
        .confirmationDialog("Clear all saved videos, channels and playlists?", isPresented: $clearing, titleVisibility: .visible) {
            Button("Clear all links", role: .destructive) { edit(.clear) }
        }
        .confirmationDialog("Delete link", isPresented: Binding(get: { deleting != nil },
            set: { if !$0 { deleting = nil } }), titleVisibility: .visible, presenting: deleting) { link in
            Button("Delete link", role: .destructive) { edit(.remove(link)) }
        } message: { link in
            Text(verbatim: link.label.isEmpty ? link.code : link.label)
        }
        .alert("Videos", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(verbatim: message ?? "") }
    }

    private func reset() {
        rows = nil; input = ""; label = ""; search = ""; message = nil; clearing = false; deleting = nil; handoff = nil
    }

    private func refresh() {
        guard viewer == VideoShelfViewer.current else { reset(); dismiss(); return }
        rows = shelf.read()
    }

    @ViewBuilder private func library(_ rows: [VideoLink]) -> some View {
        Text("Save YouTube links for this profile on this device. Opening a link takes you to YouTube. Channel links don’t change your subscriptions.")
            .foregroundStyle(Theme.Palette.textSecondary)
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            TextField("YouTube link or video ID", text: $input)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never).keyboardType(.URL)
                #endif
            TextField("Label (optional)", text: $label)
            Button { save(rows) } label: { Label("Save link", systemImage: "plus") }
                .disabled(input.isEmpty)
            if !rows.isEmpty { TextField("Find a saved link", text: $search) }
        }
        #if !os(tvOS)
        .textFieldStyle(.roundedBorder)
        #endif
        if !rows.isEmpty && !rows.contains(where: { $0.matches(search) }) { Text("No matching links.") }
        ForEach(VideoLink.Kind.allCases, id: \.self) { kind in
            let group = VideoLink.group(rows, kind: kind, search: search)
            if !group.isEmpty {
                Text(kind.heading).font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                ForEach(group) { link in row(link, group: group) }
            }
        }
    }

    private func row(_ link: VideoLink, group: [VideoLink]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            if !link.label.isEmpty { Text(verbatim: link.label).font(Theme.Typography.cardTitle) }
            Text(verbatim: link.code).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            Button { open(link) } label: {
                #if os(tvOS)
                if link.isVideo { Label("Open in YouTube", systemImage: "arrow.up.right.square") }
                else { Label("Show YouTube link", systemImage: "link") }
                #else
                Label("Open in YouTube", systemImage: "arrow.up.right.square")
                #endif
            }
            if link.isVideo {
                Button { edit(.queue(link)) } label: {
                    if link.kind == .next { Label("Remove from Up Next", systemImage: "minus.circle") }
                    else { Label("Add to Up Next", systemImage: "text.badge.plus") }
                }
            }
            HStack(spacing: 0) {
                if link.kind != .next {
                    Button { edit(.pin(link)) } label: {
                        if link.pinned { Label("Unpin link", systemImage: "pin.slash") }
                        else { Label("Pin link", systemImage: "pin") }
                    }
                }
                let section = link.kind == .next ? group : group.filter { $0.pinned == link.pinned }
                if search.isEmpty && section.count > 1 {
                    Button { edit(.move(link, -1)) } label: { Label("Move up", systemImage: "arrow.up") }
                        .disabled(link == section.first)
                    Button { edit(.move(link, 1)) } label: { Label("Move down", systemImage: "arrow.down") }
                        .disabled(link == section.last)
                }
                Button(role: .destructive) { deleting = link } label: { Label("Delete link", systemImage: "trash") }
            }
            .labelStyle(.iconOnly)
        }
        .padding(Theme.Space.xs).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Palette.surface1, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
        .accessibilityElement(children: .contain)
    }

    private func save(_ rows: [VideoLink]) {
        guard let item = VideoLink(input, label: label) else {
            message = String(localized: "Enter a YouTube video ID or an HTTPS link to a video, channel or playlist. Use up to 80 characters for the label.")
            return
        }
        guard !rows.contains(where: { $0.id == item.id }) else { message = String(localized: "Already saved."); return }
        guard rows.count < 100 else { message = String(localized: "Remove a link to save another. The limit is 100."); return }
        edit(.save(item))
    }

    private func edit(_ change: Shelf.Edit) {
        guard shelf.active else { return }
        VortXSyncManager.suppressHousekeeping {
            guard let updated = shelf.apply(change, replacing: rows) else {
                refresh()
                message = String(localized: "Couldn’t update your links. Check the list and try again.")
                return
            }
            rows = updated
            if case .save = change { input = ""; label = ""; search = "" }
        }
    }

    private func open(_ link: VideoLink) {
        guard let url = shelf.destination(link) else { refresh(); return }
        let request = UUID()
        handoff = request
        func completed(_ opened: Bool) {
            guard handoff == request, shelf.destination(link) == url else { return }
            handoff = nil
            if !opened { message = String(localized: "Open this YouTube link on another device.") + "\n" + url.absoluteString }
        }
        #if os(tvOS)
        if link.isVideo { YouTubeAppOpener.openTrailer(youTubeID: link.code, completion: completed) }
        else { completed(false) }
        #else
        openURL(url) { accepted in completed(accepted) }
        #endif
    }
}

private extension VideoLink {
    var isVideo: Bool { kind == .video || kind == .next }
}

private extension VideoLink.Kind {
    var heading: LocalizedStringKey {
        switch self {
        case .next: "Up Next"
        case .video: "Saved videos"
        case .channel: "Channels"
        case .playlist: "Playlists"
        }
    }
}
