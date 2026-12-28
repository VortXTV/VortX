import SwiftUI

/// A local-only inventory. A displayed row pins the exact file and receipt, never a title
/// lookup or a remote fallback. The regular queue continues to own unfinished downloads.
struct OfflineHome: View {
    let viewer: OfflineViewer
    @VisibleCore private var core
    @Environment(\.scenePhase) private var phase
    @Environment(\.engineObservationActive) private var visible
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var store = DownloadStore.shared
    @ObservedObject private var server = ServerOriginalStore.shared
    @ObservedObject private var offline = OfflineLibrary.shared
    #if os(tvOS)
    @EnvironmentObject private var presenter: PlayerPresenter
    #else
    @EnvironmentObject private var account: StremioAccount
    @State private var player: iOSPlayerLaunch?
    #if os(macOS)
    @ObservedObject private var volumes = MacDownloadLocations.shared
    #endif
    #endif

    private enum Origin: Equatable {
        case download(OfflineFileStamp)
        case playing(ServerSavedOriginal)
        case server(ServerSavedOriginal)
    }
    private struct Entry: Identifiable, Equatable {
        let record: DownloadRecord
        let file: URL
        let origin: Origin
        var id: UUID { record.id }
        var title: String {
            OfflineSource.safeTitle(record.displayTitle) ? record.displayTitle : String(localized: "Saved video")
        }
    }
    private struct Query: Equatable {
        let inventory: DownloadTimeQuery
        let originals: [ServerSavedOriginal]
        let revision: UUID
        let refresh: UUID
        let permitted: Bool
    }
    @State private var checked: Query?
    @State private var entries: [Entry] = []
    @State private var refreshing = UUID()
    @State private var free: Int64?
    @State private var pendingDelete: Entry?
    @State private var clearing: ServerOriginalArchive.Interrupted?
    @State private var launch: Task<Void, Never>?
    @State private var launching: UUID?
    @State private var failure = false

    var body: some View {
        let query = Query(inventory: DownloadTimeQuery(core: core, profiles: profiles, store: store, active: visible && phase == .active),
                          originals: server.copies, revision: offline.revision, refresh: refreshing,
                          permitted: viewer.currentlyAdmitted)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Offline").font(.title.bold()).accessibilityAddTraits(.isHeader)
                if !query.permitted {
                    Text("Return to Library to check offline videos for this profile.")
                } else {
                    #if os(tvOS)
                    Text("Apple TV may remove saved videos when storage is low.")
                        .font(Theme.Typography.label)
                    #endif
                    #if !os(tvOS)
                    LocalMusicLink(viewer: viewer)
                    #endif
                    NavigationLink { LocalVideoRepairView(viewer: viewer) } label: {
                        Label("Match local videos", systemImage: "link")
                    }
                    .buttonStyle(ChipButtonStyle())
                    DownloadDiskButton(offlineViewer: viewer)
                    DownloadTripLink(list: .device)
                    transferControls
                    if checked == query {
                        summary
                        if entries.isEmpty {
                            Label("No videos ready offline", systemImage: "arrow.down.circle")
                                .font(Theme.Typography.cardTitle)
                            Text("Open Player Settings on an eligible video and choose Save for offline. Manage other downloads in Library.")
                                .foregroundStyle(Theme.Palette.textSecondary)
                        }
                        ForEach(entries) { entry in row(entry) }
                    } else {
                        ProgressView("Checking saved videos…")
                    }
                }
            }
            .foregroundStyle(Theme.Palette.textPrimary)
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.lg)
            .frame(maxWidth: 1120, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .task(id: query) { await check(query) }
        .onDisappear { retire() }
        .onReceive(NotificationCenter.default.publisher(for: SceneCareAccess.ownerChanged)) { _ in
            if !viewer.currentlyAdmitted { retire() }
        }
        .alert("Delete this offline video?", isPresented: Binding(
            get: { pendingDelete != nil && viewer.currentlyAdmitted },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { entry in
            Button("Delete", role: .destructive) { remove(entry) }
            Button("Cancel", role: .cancel) {}
        } message: { entry in
            Text("\(entry.title)\nOnly the copy on this device will be deleted.")
        }
        .alert("Clear interrupted saves?", isPresented: Binding(
            get: { clearing != nil && viewer.currentlyAdmitted },
            set: { if !$0 { clearing = nil } }
        ), presenting: clearing) { snapshot in
            Button("Clear", role: .destructive) {
                if !offline.clear(snapshot, viewer: viewer) { failed() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Completed videos will stay on this device.")
        }
        .alert("This copy is unavailable", isPresented: $failure) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check the download location and available storage, then try again.")
        }
        #if os(tvOS)
        .onValueChange(of: presenter.request?.id) { _ in cancelLaunch() }
        #else
        .macBackAffordance()
        .iOSPlayerCover($player, account: account, core: core)
        #endif
    }

    @ViewBuilder private var transferControls: some View {
        if let transfer = offline.transfer(for: viewer) {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                if let total = transfer.total {
                    ProgressView(value: Double(transfer.received), total: Double(total))
                    DownloadRateLabel(transfer: transfer.id, bytes: transfer.received)
                    Text("\(size(transfer.received)) of \(size(total))")
                } else {
                    ProgressView("Preparing offline save…")
                }
                Button("Cancel offline save", role: .cancel) { offline.cancel(transfer.id, viewer: viewer) }
                    .buttonStyle(ChipButtonStyle())
            }
        } else {
            if let notice = offline.notice(for: viewer) { Text(notice).font(Theme.Typography.label) }
            if let partial = offline.interrupted(for: viewer) {
                Button("Clear interrupted saves", role: .destructive) { clearing = partial }
                    .buttonStyle(ChipButtonStyle())
            }
        }
    }

    private var summary: some View {
        let total = OfflineInventorySize(entries.map(bytes))
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Ready to watch · \(entries.count)").font(Theme.Typography.cardTitle)
            if let known = total.known {
                if total.unknown > 0 {
                    if total.unknown < entries.count { Text("Known size · \(size(known))") }
                    Text("Some video sizes are unavailable.")
                } else {
                    Text("Saved videos · \(size(known))")
                }
            } else {
                Text("Total size unavailable")
            }
            if let free { Text("Free on this device · \(size(free))") }
            else { Text("Free space unavailable") }
            Button { refreshing = UUID() } label: { Label("Check storage", systemImage: "arrow.clockwise") }
                .buttonStyle(ChipButtonStyle())
        }
        .font(Theme.Typography.body)
    }

    private func bytes(_ entry: Entry) -> Int64? {
        switch entry.origin {
        case .download(.file(let stamp)): return stamp.bytes
        case .download(.package): return store.packageBytes(entry.record)
        case .server(let receipt), .playing(let receipt): return receipt.bytes
        }
    }

    private func size(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

    private func row(_ entry: Entry) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(verbatim: entry.title).font(Theme.Typography.cardTitle).lineLimit(3)
            HStack(spacing: Theme.Space.sm) {
                if case .server = entry.origin { Text("Server original") }
                if case .playing = entry.origin { Text("Saved from player") }
                if let count = bytes(entry) { Text(size(count)) }
                else { Text("Size unknown") }
            }
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textSecondary)
            HStack(spacing: Theme.Space.md) {
                Button { play(entry) } label: { Label("Play", systemImage: "play.fill") }
                    .buttonStyle(ChipButtonStyle())
                    .accessibilityLabel(Text("Play \(entry.title)"))
                if case .server = entry.origin {
                    Button(role: .destructive) { pendingDelete = entry } label: { Label("Delete", systemImage: "trash") }
                        .buttonStyle(ChipButtonStyle())
                        .accessibilityLabel(Text("Delete \(entry.title)"))
                } else {
                    DownloadDiskButton(record: entry.record, offlineViewer: viewer)
                }
                if launching == entry.id { ProgressView() }
            }
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Palette.surface1, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
    }

    private func check(_ query: Query) async {
        checked = nil
        entries = []
        guard query.permitted, query.inventory.enabled, !Task.isCancelled, viewer.currentlyAdmitted else { return }
        server.refresh()
        var eligible = [Entry]()
        for row in query.inventory.completed where viewer.includes(row) {
            guard !Task.isCancelled, viewer.currentlyAdmitted else { return }
            guard await store.isAvailableInReady(row), store.record(id: row.id) == row,
                  let file = store.playableDownload(id: row.id, expected: row.playbackMeta)?.url else { continue }
            guard let stamp = OfflineFileStamp(file, record: row) else { continue }
            eligible.append(Entry(record: row, file: file, origin: .download(stamp)))
            await Task.yield()
        }
        for saved in offline.copies(for: viewer) {
            if let file = offline.open(saved, viewer: viewer) {
                eligible.append(Entry(record: saved.offlineRecord, file: file, origin: .playing(saved)))
            }
        }
        for saved in server.copies {
            let row = saved.downloadRecord
            if let accepted = server.playback(id: saved.id, expected: row.playbackMeta), accepted.record == row {
                eligible.append(Entry(record: row, file: accepted.url, origin: .server(saved)))
            }
        }
        guard !Task.isCancelled, viewer.currentlyAdmitted else { return }
        let counts = Dictionary(grouping: eligible, by: \.id)
        entries = eligible.filter { counts[$0.id]?.count == 1 }.sorted { $0.record.addedAt > $1.record.addedAt }
        let volume = try? FileManager.default.attributesOfFileSystem(forPath: DownloadSubtitleFile.applicationSupport.path)
        free = (volume?[.systemFreeSize] as? NSNumber)?.int64Value
        checked = query
    }

    private func admitted(_ entry: Entry) -> AppleDownloadedPlayback? {
        guard viewer.currentlyAdmitted, entries.contains(entry) else { return nil }
        let row = entry.record
        let copy: AppleDownloadedPlayback?
        switch entry.origin {
        case .playing(let receipt):
            guard offline.open(receipt, viewer: viewer) == entry.file else { return nil }
            return AppleDownloadedPlayback(record: row, url: entry.file).forOfflineViewer(viewer, source: receipt)
        case .server(let receipt):
            guard server.copies.contains(receipt) else { return nil }
            copy = server.playback(id: row.id, expected: row.playbackMeta)
        case .download(let stamp):
            guard viewer.includes(row), store.record(id: row.id) == row,
                  OfflineFileStamp(entry.file, record: row) == stamp else { return nil }
            copy = store.playableDownload(id: row.id, expected: row.playbackMeta)
        }
        guard let copy, copy.record == row, copy.url == entry.file else { return nil }
        return copy.forOfflineViewer(viewer)
    }

    private func play(_ entry: Entry) {
        cancelLaunch()
        guard visible, phase == .active, let candidate = admitted(entry) else { failed(); return }
        launching = entry.id
        launch = Task { @MainActor in
            defer { if !Task.isCancelled { launching = nil; launch = nil } }
            guard !Task.isCancelled, viewer.currentlyAdmitted else { return }
            if entry.record.isHLSPackage, !(await store.isAvailableInReady(entry.record)) {
                if !Task.isCancelled { failed() }
                return
            }
            let prepared = await candidate.prepareForPlayback(core: core, refreshSeasonBoundary: false)
            guard !Task.isCancelled, launching == entry.id, visible, phase == .active, viewer.currentlyAdmitted else { return }
            guard let prepared, prepared.copy.url == entry.file, prepared.copy.record == entry.record,
                  admitted(entry) != nil else { failed(); return }
            #if os(tvOS)
            guard presenter.request == nil else { return }
            presenter.request = .downloaded(prepared.copy, resume: prepared.resume)
            #else
            guard player == nil else { return }
            player = .downloaded(prepared.copy, resume: prepared.resume)
            #endif
        }
    }

    private func remove(_ entry: Entry) {
        cancelLaunch()
        guard case .server(let receipt) = entry.origin, !FullscreenPlaybackGate.shared.playerActive,
              !CoreBridge.shared.playerActive, admitted(entry) != nil else { failed(); return }
        server.remove(receipt)
        if server.copies.contains(receipt) { failed(); return }
        refreshing = UUID()
    }

    private func failed() { failure = true; refreshing = UUID() }
    private func cancelLaunch() { launch?.cancel(); launch = nil; launching = nil }
    private func retire() {
        cancelLaunch()
        pendingDelete = nil
        clearing = nil
        entries = []
        checked = nil
    }
}
