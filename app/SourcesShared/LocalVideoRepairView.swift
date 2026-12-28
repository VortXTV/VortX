import SwiftUI
#if !os(tvOS)
import UniformTypeIdentifiers
#endif

struct LocalVideoRepairView: View {
    private typealias Row = LocalVideoRepairSession.Row
    private typealias Target = LocalVideoMatch.Target
    private struct Confirmation {
        let row: Row
        let change: LocalVideoRepairSession.Change
    }

    private let viewer: OfflineViewer
    @StateObject private var session: LocalVideoRepairSession
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var store = DownloadStore.shared
    @ObservedObject private var offline = OfflineLibrary.shared
    @ObservedObject private var playback = FullscreenPlaybackGate.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    @State private var editing: Row?
    @State private var search = ""
    @State private var confirmation: Confirmation?
    @State private var failure = false
    @State private var backgrounded = false
    @FocusState private var cancelFocused: Bool
    #if os(tvOS)
    @EnvironmentObject private var presenter: PlayerPresenter
    #else
    @State private var player: PrivatePlaybackSession?
    @State private var picker = UUID()
    @State private var choosing = false
    @State private var pickerFailed = false
    @State private var reconnect: Row?
    @State private var validation: Task<Void, Never>?
    #endif

    init(viewer: OfflineViewer) {
        self.viewer = viewer
        _session = StateObject(wrappedValue: LocalVideoRepairSession(viewer: viewer))
    }

    var body: some View {
        ScrollViewReader { proxy in
            review.onValueChange(of: editing?.id) { id in
                if id != nil { proxy.scrollTo("match-heading", anchor: .top) }
            }
        }
    }

    private var review: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Match local videos").font(.title.bold()).accessibilityAddTraits(.isHeader).id("match-heading")
                if !session.current {
                    note("Return to Offline with the adult profile that saved these files.")
                } else if let editing, editing.revision == session.revision {
                    editor(editing)
                } else {
                    inventory
                }
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.lg)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity)
            .foregroundStyle(Theme.Palette.textPrimary)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .task(id: session.revision) {
            guard phase == .active, session.current else { return }
            await session.review()
        }
        .onDisappear { suspend() }
        .onReceive(feedback.$revision.dropFirst()) { _ in checkOwner() }
        .onReceive(NotificationCenter.default.publisher(for: SceneCareAccess.ownerChanged)) { _ in checkOwner() }
        .onValueChange(of: phase) { next in
            if next == .background { backgrounded = true; suspend() }
            if next == .active && backgrounded { backgrounded = false; refresh() }
        }
        .onValueChange(of: store.records.filter { $0.state == .completed }) { _ in refresh() }
        .onValueChange(of: store.recentlyRemoved) { _ in refresh() }
        .onValueChange(of: offline.revision) { _ in refresh() }
        .onValueChange(of: playback.playerActive) { if !$0 { refresh() } }
        .alert("Update local match?", isPresented: Binding(
            get: { confirmation != nil && session.current },
            set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { item in
            Button("Cancel", role: .cancel) {}
            Button("Confirm") {
                guard phase == .active, session.current else { return }
                editing = nil
                search = ""
                session.apply(item.change, to: item.row)
            }
        } message: { item in
            switch item.change {
            case .match(let target):
                Text("Link this copy to \(target.label) on this device? The file and watch history won’t change.")
            case .undo:
                if let previous = item.row.link?.previous { Text("Restore the previous link to \(previous.label)?") }
                else { Text("Remove this correction and return to the original file details?") }
            case .forget:
                Text("Forget this local link and its undo information? The file and download are unchanged.")
            }
        }
        .alert("Couldn’t open this local video", isPresented: $failure) {
            Button("OK", role: .cancel) { refresh() }
        } message: {
            Text("Check the file and title, stop casting and leave Watch Party, then try again.")
        }
        #if os(tvOS)
        .onExitCommand { if editing != nil { closeEditor() } else { dismiss() } }
        #else
        .macBackAffordance()
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.movie], allowsMultipleSelection: false) {
            [picker, reconnect] result in
            guard self.picker == picker, session.current, phase != .background else { return }
            self.reconnect = nil
            if case .failure(let error) = result {
                if (error as NSError).code != NSUserCancelledError { pickerFailed = true }
                return
            }
            guard case .success(let files) = result, files.count == 1, let url = files.first else { return }
            validation?.cancel()
            validation = Task { @MainActor in await session.pick(url, reconnecting: reconnect) }
        }
        .alert("Couldn’t select this file", isPresented: $pickerFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check that the original video is on a local drive and try again.")
        }
        .episodePlayerCover(item: $player) { session in
            PlayerScreen(url: session.url, title: String(localized: "Private playback"),
                         privatePlayback: session, startedFromExplicitPick: true, onClose: {
                guard player?.id == session.id else { return }
                player = nil
            })
            .ignoresSafeArea()
            .id(session.id)
        }
        #endif
    }

    @ViewBuilder private var inventory: some View {
        note("Match one copy at a time. Corrections apply here only. Private playback starts at the beginning and never reads or saves watch history.")
        #if os(tvOS)
        note("Apple TV can check saved videos only. Storage may be reclaimed by the system.")
        #else
        Button { choose(nil) } label: { Label("Choose a local video", systemImage: "doc.badge.plus") }
            .buttonStyle(ChipButtonStyle()).disabled(session.checking)
        note("Choose a local MP4, M4V or MOV you own. Pick the same file again after leaving this page. No path or access permission is saved.")
        #endif
        if let notice = session.notice {
            Text(verbatim: notice).font(Theme.Typography.body).accessibilityAddTraits(.updatesFrequently)
        }
        if session.checking {
            ProgressView("Checking local files…")
            Button("Cancel", role: .cancel) {
                #if !os(tvOS)
                validation?.cancel()
                #endif
                suspend()
                dismiss()
            }
            .buttonStyle(ChipButtonStyle())
        } else {
            Button { refresh() } label: { Label("Check local files again", systemImage: "arrow.clockwise") }
                .buttonStyle(ChipButtonStyle())
            if session.rows.isEmpty && session.notice == nil {
                note("No eligible files. Completed videos saved by this profile appear here. System packages and server downloads keep their original links.")
            }
            ForEach(Array(session.rows.enumerated()), id: \.element.id) { index, row in
                card(row, number: index + 1)
            }
        }
    }

    private func card(_ row: Row, number: Int) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text("Copy \(number)").font(Theme.Typography.label)
                if let target = row.link?.target {
                    if row.state == .ready { Text(verbatim: target.label).font(Theme.Typography.cardTitle) }
                    else { Text("Previous match · \(target.label)").font(Theme.Typography.cardTitle) }
                } else if let original = row.original {
                    Text(verbatim: original.label).font(Theme.Typography.cardTitle)
                } else { Text("No confirmed match").font(Theme.Typography.cardTitle) }
                if let original = row.original, row.link != nil { Text("Original · \(original.label)") }
                if let record = row.source.record {
                    if case .player = row.source { Text("Saved from player") }
                    else { Text("Download") }
                    Text(record.addedAt, style: .date)
                } else if row.kind == .picked { Text("Selected file") }
                if let size = row.pin?.bytes ?? row.link?.pin.bytes {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                }
                switch row.state {
                case .ready: EmptyView()
                case .retired: note("This copy is no longer active. Check Recently Removed in Manage storage.")
                case .replaced: note("The file changed. This match can’t be used for its replacement.")
                case .unavailable:
                    if row.kind == .picked { note("Choose the original file to reconnect this match.") }
                    else { note("File unavailable. Reconnect the original drive or restore the file, then check again.") }
                case .unknown: note("The linked title or episode can’t be confirmed. Choose a current match.")
                }
            }
            .accessibilityElement(children: .combine)
            if row.canMatch {
                Button {
                    editing = row
                    search = ""
                } label: { Label("Match title or episode", systemImage: "link") }
                    .buttonStyle(ChipButtonStyle()).accessibilityHint(Text("Copy \(number)"))
                if row.state == .ready {
                    Button { play(row) } label: { Label("Play privately", systemImage: "eye.slash") }
                        .buttonStyle(ChipButtonStyle()).accessibilityHint(Text("Copy \(number)"))
                }
                if row.link != nil {
                    Button { confirmation = Confirmation(row: row, change: .undo) } label: {
                        Label("Undo match", systemImage: "arrow.uturn.backward")
                    }
                    .buttonStyle(ChipButtonStyle()).accessibilityHint(Text("Copy \(number)"))
                }
            } else if row.state == .unavailable && row.kind != .picked {
                Button("Reconnect") { session.reconnect(row) }.buttonStyle(ChipButtonStyle())
                    .accessibilityHint(Text("Copy \(number)"))
            }
            #if !os(tvOS)
            if row.kind == .picked && !row.canMatch && row.link != nil {
                Button("Reconnect") { choose(row) }.buttonStyle(ChipButtonStyle())
                    .accessibilityHint(Text("Copy \(number)"))
            } else if case .picked = row.source, row.link == nil {
                Button("Close selected file") { session.cancelPick() }.buttonStyle(ChipButtonStyle())
            }
            #endif
            if row.link != nil && (row.state != .ready || row.link?.previous != nil) {
                Button("Forget local match") { confirmation = Confirmation(row: row, change: .forget) }
                    .buttonStyle(ChipButtonStyle()).accessibilityHint(Text("Copy \(number)"))
            }
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vortxSettingsCard()
        #if os(tvOS)
        .focusable(!row.canMatch && row.link == nil && row.state != .unavailable)
        #endif
    }

    @ViewBuilder private func editor(_ row: Row) -> some View {
        Button("Cancel", role: .cancel, action: closeEditor)
            .buttonStyle(ChipButtonStyle()).focused($cancelFocused)
            .onAppear { cancelFocused = true }
            #if os(macOS)
            .keyboardShortcut(.cancelAction)
            #endif
        if let current = row.link?.target ?? row.original { Text("Current link · \(current.label)") }
        if case .picked(let handle) = row.source {
            if let suggestion = LocalVideoMatch.suggestion(handle.url.deletingPathExtension().lastPathComponent, in: session.choices) {
                Text("Possible filename match · \(suggestion.label)")
            } else { note("No single filename match. Choose the exact movie or episode below.") }
        }
        note("Choose from saved movies, known episodes and loaded title details. Identical labels are hidden. Open a title first if its episodes are missing.")
        TextField("Find a title or episode", text: $search).accessibilityLabel("Find a title or episode")
            #if !os(tvOS)
            .textFieldStyle(.roundedBorder)
            #endif
        let current = row.link?.target ?? row.original
        let results = session.choices.filter { target in
            target != current && (search.isEmpty || target.label.localizedCaseInsensitiveContains(search))
        }
        if results.isEmpty { note("No other known titles or episodes match.") }
        ForEach(results) { target in
            Button { confirmation = Confirmation(row: row, change: .match(target)) } label: {
                Text(verbatim: target.label)
                    .multilineTextAlignment(.leading).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .buttonStyle(ChipButtonStyle())
        }
    }

    private func note(_ text: LocalizedStringKey) -> some View {
        Text(text).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func closeEditor() { editing = nil; search = ""; confirmation = nil }

    private func checkOwner() {
        guard !viewer.currentlyAdmitted else { return }
        suspend()
        session.retire()
    }

    private func refresh() {
        guard session.current else { return }
        closeEditor()
        session.refresh()
    }

    private func suspend() {
        closeEditor()
        failure = false
        #if !os(tvOS)
        picker = UUID()
        pickerFailed = false
        choosing = false
        reconnect = nil
        validation?.cancel()
        validation = nil
        #endif
        session.suspend()
    }

    #if !os(tvOS)
    private func choose(_ row: Row?) {
        guard session.current, phase == .active else { return }
        picker = UUID()
        reconnect = row
        choosing = true
    }
    #endif

    private func play(_ row: Row) {
        guard phase == .active, let session = session.play(row) else { failure = true; return }
        #if os(tvOS)
        guard presenter.request == nil else { session.end(); return }
        presenter.request = PlaybackRequest(url: session.url, title: String(localized: "Private playback"),
                                            wasExplicitPick: true, startFromZero: true, privatePlayback: session)
        #else
        guard player == nil else { session.end(); return }
        player = session
        #endif
    }
}
