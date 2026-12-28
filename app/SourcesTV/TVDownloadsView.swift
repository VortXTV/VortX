import SwiftUI

/// Offline downloads, Apple TV edition (#30). A focus-driven list of the device's downloaded titles with
/// per-item state (Downloading %, Paused, Downloaded, Failed + error), a play-from-local action, a delete
/// action, the total storage used, and the storage-eviction caption. It mirrors the iOS `DownloadsView`
/// behaviour and the shared `DownloadManager` / `DownloadStore`, but lays everything out for the TV focus
/// engine (full-width focusable rows with an explicit per-row action bar, no swipe gestures).
///
/// Device-local only: a download is a physical file on ONE device plus a row in the local JSON index. This
/// view never syncs the list and never touches `libraryItem` documents. Play-from-local rebuilds the same
/// engine `PlaybackMeta` a streamed source uses, so progress / Continue Watching record identically.
///
/// Surfaced from `LibraryView` as a section ABOVE the saved-titles grid, shown only when at least one
/// download exists (so a user with no downloads never sees an empty section).
struct TVDownloadsView: View {
    @EnvironmentObject private var presenter: PlayerPresenter   // root-replacement player presentation (play-from-local)
    @VisibleCore private var core
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var serverDownloads = ServerOriginalStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.engineObservationActive) private var visible
    @State private var finishWithin: FinishWithin = .off
    @State private var readyFor: DownloadTimeQuery?
    @State private var readyGroups: [DownloadGroup] = []
    @ObservedObject private var store = DownloadStore.shared
    @State private var downloadLaunchID: UUID?
    @State private var missingDownload = false
    private enum RetryFocus: Hashable { case action(UUID), unavailable(UUID) }
    @FocusState private var retryFocus: RetryFocus?
    @ObservedObject private var manager = DownloadManager.shared

    var body: some View {
        let query = DownloadTimeQuery(core: core, profiles: profiles, store: store, active: visible && scenePhase == .active)
        let checked = readyFor == query && query.enabled
        let available = checked ? readyGroups : []
        let plan = WatchTimePlan.current(core: core, profiles: profiles, enabled: !available.isEmpty)
        let offline = plan.offline(ready: available, serverCount: serverDownloads.copies.count, checked: checked)
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            header
            // The eviction warning, always visible while the section is shown: tvOS can reclaim app storage
            // under pressure, so a saved download is not guaranteed to persist.
            Text("Apple TV can reclaim app storage when the device runs low, so a saved download may be removed by the system. Re-download it any time it is gone.")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textTertiary)
                .frame(maxWidth: 1100, alignment: .leading)
                .padding(.horizontal, Theme.Space.screenEdge)
            if query.enabled {
                DownloadTimeSummary(offline: offline, limit: $finishWithin, checking: !checked && !query.completed.isEmpty)
                    .padding(.horizontal, Theme.Space.screenEdge)
                DownloadTripLink(list: .device)
                    .padding(.horizontal, Theme.Space.screenEdge)
            }
            // Grouped: each series is ONE folder holding its episodes sorted by season then episode
            // (regardless of download order); a movie renders as a standalone row. The grouping is derived
            // from the shared store, so the iOS downloads screen renders the same folders from the same API.
            LazyVStack(spacing: Theme.Space.md) {
                ServerOriginalDownloads(onPlay: play)
                ForEach(offline.groups(store.groupedDownloads(), limit: finishWithin)) { group in
                    if group.isShow {
                        showFolder(group, offline: offline)
                    } else if let movie = group.records.first {
                        row(movie, offline: offline)
                    }
                }
            }
            .padding(.horizontal, Theme.Space.screenEdge)
        }
        .onValueChange(of: query.owner) { _ in finishWithin = .off }
        .onValueChange(of: query.profile) { _ in finishWithin = .off }
        .task(id: query) {
            guard !Task.isCancelled else { return }
            readyFor = nil
            readyGroups = []
            guard query.enabled else { return }
            let available = await store.readyDownloads()
            guard !Task.isCancelled else { return }
            readyGroups = available
            readyFor = query
        }
        .onDisappear { downloadLaunchID = nil; readyFor = nil; readyGroups = [] }
        .alert("Download unavailable", isPresented: $missingDownload) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Open Manage storage to check this file. Its download entry has been kept.")
        }
    }

    /// Section title + the total storage used by completed downloads, right-aligned.
    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Downloads").sectionTitleStyle()
            Spacer(minLength: Theme.Space.md)
            DownloadDiskButton()
            Text(store.formattedTotalSize())
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textTertiary)
        }
        .padding(.horizontal, Theme.Space.screenEdge)
    }

    // MARK: Show folder

    /// One show's downloads as a folder: a folder header (title + episode count + size) with its episodes
    /// listed underneath, already sorted by season then episode. Always expanded (no disclosure control) so
    /// the TV focus engine can reach every episode's action chips directly, which a collapsed section would
    /// hide. Each episode reuses the standard row but titled by its "S1E2" label (the folder header carries
    /// the show name, so repeating it per episode would be noise).
    @ViewBuilder private func showFolder(_ group: DownloadGroup, offline: WatchTimePlan.Offline) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            folderHeader(group)
            VStack(spacing: Theme.Space.sm) {
                ForEach(group.records) { record in
                    row(record, title: episodeTitle(record), offline: offline)
                }
            }
            .padding(.leading, Theme.Space.lg)   // indent the episodes under their folder
        }
    }

    /// The folder's header: a folder glyph, the show title, and a "N episodes · size" caption. A static label
    /// (not focusable): the focusable targets are the per-episode action chips below it.
    private func folderHeader(_ group: DownloadGroup) -> some View {
        HStack(alignment: .center, spacing: Theme.Space.md) {
            Image(systemName: "folder.fill")
                .font(.system(size: 30))
                .foregroundStyle(Theme.Palette.accent)
            VStack(alignment: .leading, spacing: 4) {
                Text(group.title)
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                Text(folderCaption(group))
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
            Spacer(minLength: Theme.Space.md)
        }
        .padding(.horizontal, Theme.Space.md)
    }

    private func folderCaption(_ group: DownloadGroup) -> String {
        let episodes = group.count == 1
            ? String(localized: "1 episode")
            : String(localized: "\(group.count) episodes")
        return "\(episodes)  ·  \(store.recordedSize(of: group.records))"
    }

    /// The per-episode title inside a folder: "S1E2" (or "E2" with no season), falling back to the full
    /// display title for a record with no episode numbering.
    private func episodeTitle(_ record: DownloadRecord) -> String {
        if let s = record.season, let e = record.episode { return "S\(s)E\(e)" }
        if let e = record.episode { return "E\(e)" }
        return record.displayTitle
    }

    // MARK: Row

    /// One download row: a state glyph, the title + subtitle (quality / progress / error) with a progress
    /// bar while active, then the per-state action bar. The actions are focusable chips (Play for a
    /// completed row, Pause / Resume for an in-flight or failed one) so the TV focus engine always has a
    /// clear target; Delete is always available. No tap-the-whole-row gesture, which is a touch idiom.
    /// `title` overrides the row heading (used by a show folder to title each episode "S1E2" instead of
    /// repeating the show name); nil uses the record's own display title (movies + standalone rows).
    @ViewBuilder private func row(_ record: DownloadRecord, title: String? = nil, offline: WatchTimePlan.Offline) -> some View {
        HStack(alignment: .center, spacing: Theme.Space.lg) {
            content(record, title: title, offline: offline)
            Spacer(minLength: Theme.Space.md)
            controls(record)
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func content(_ record: DownloadRecord, title: String? = nil, offline: WatchTimePlan.Offline) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.md) {
            leadingGlyph(record)
            VStack(alignment: .leading, spacing: 8) {
                Text(title ?? record.displayTitle)
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(2)
                subtitle(record)
                DownloadTimeLabel(record: record, offline: offline)
                if record.state == .downloading { DownloadRateLabel(record: record) }
                if record.state == .downloading || record.state == .paused {
                    ProgressView(value: record.fractionComplete)
                        .tint(Theme.Palette.accent)
                        .frame(maxWidth: 460)
                        .padding(.top, 2)
                }
            }
        }
    }

    private func leadingGlyph(_ record: DownloadRecord) -> some View {
        let symbol: String = {
            switch record.state {
            case .completed: return "play.circle.fill"
            case .failed:    return "exclamationmark.triangle.fill"
            case .paused:    return "pause.circle"
            default:         return "arrow.down.circle"
            }
        }()
        return Image(systemName: symbol)
            .font(.system(size: 34))
            .foregroundStyle(record.state == .failed ? Theme.Palette.textTertiary : Theme.Palette.accent)
    }

    @ViewBuilder private func subtitle(_ record: DownloadRecord) -> some View {
        let parts: [String] = {
            switch record.state {
            case .completed:
                let size = store.recordedSize(of: [record])
                return [record.sourceName, record.qualityText, size].compactMap { $0 }
            case .downloading:
                let pct = Int(record.fractionComplete * 100)
                return [String(localized: "Downloading \(pct)%")]
            case .paused:
                // Held for the account that started it: resume waits for that account, so say so.
                return [record.heldForOwner == true ? DownloadManager.heldForAccountNote : String(localized: "Paused")]
            case .failed:
                return [record.errorText ?? String(localized: "Failed")]
            case .queued:
                return [String(localized: "Queued")]
            }
        }()
        if !parts.isEmpty {
            Text(parts.joined(separator: "  ·  "))
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textTertiary)
                .lineLimit(2)
        }
        if let note = manager.retryAction(for: record)?.note {
            Text(note)
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The per-state action bar: Play (completed) / Pause (downloading) / Resume (paused or failed), then a
    /// Delete that is always present. Each is a focusable, focus-styled chip so the TV focus engine has a
    /// clear target on every row.
    @ViewBuilder private func controls(_ record: DownloadRecord) -> some View {
        HStack(spacing: Theme.Space.sm) {
            switch record.state {
            case .completed:
                actionChip("Play", "play.fill") { play(record) }
            case .downloading:
                actionChip("Pause", "pause.fill") { manager.pause(id: record.id) }
            case .paused, .failed:
                let retry = manager.retryAction(for: record)
                Group {
                    if let action = retry {
                        actionChip(action.rawValue, "arrow.clockwise") {
                            manager.perform(action, for: record)
                        }
                        .focused($retryFocus, equals: .action(record.id))
                    } else if let selection = manager.peerReturn(for: record) {
                        NavigationLink {
                            PeerDownloadDestination(selection: selection)
                        } label: {
                            Label("Choose source", systemImage: "list.bullet.rectangle")
                        }
                        .buttonStyle(ChipButtonStyle())
                        .focused($retryFocus, equals: .unavailable(record.id))
                    } else {
                        // Keep a harmless focus target in the revoked action's place, next to Delete.
                        Label("Unavailable", systemImage: "lock.fill")
                            .font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textSecondary)
                            .padding(Theme.Space.sm)
                            .overlay(Capsule().stroke(Theme.Palette.accent,
                                                       lineWidth: retryFocus == .unavailable(record.id) ? 3 : 0))
                            .focusable()
                            .focused($retryFocus, equals: .unavailable(record.id))
                    }
                }
                .onValueChange(of: retry) { next in
                    if next == nil, retryFocus == .action(record.id) {
                        retryFocus = .unavailable(record.id)
                    } else if next != nil, retryFocus == .unavailable(record.id) {
                        retryFocus = .action(record.id)
                    }
                }
            case .queued:
                EmptyView()
            }
            if record.state == .completed {
                DownloadDiskButton(record: record)
            } else {
                actionChip("Delete", "trash", role: .destructive) { manager.cancelPending(record) }
            }
        }
    }

    private func actionChip(_ label: String, _ symbol: String, role: ButtonRole? = nil,
                            _ action: @escaping () -> Void) -> some View {
        Button(role: role, action: action) {
            Label(label, systemImage: symbol)
        }
        .buttonStyle(ChipButtonStyle())
    }

    // MARK: Play-from-local

    /// Play a completed download from its LOCAL file. Rebuilds the engine `PlaybackMeta` so progress /
    /// Continue Watching record exactly as for a streamed source; the request is presented `torrent: false`
    /// because a finished file plays directly (never back through the loopback torrent server).
    /// Leave a missing file in the index for an explicit storage review.
    private func play(_ record: DownloadRecord) {
        guard store.permitsLibrary else { return }
        guard record.state == .completed, store.fileExists(for: record) else {
            if record.remoteURL == "vortx-offline://server" { ServerOriginalStore.shared.refresh(); return }
            if record.state == .completed { missingDownload = true }
            return
        }
        guard let playback = store.playableDownload(id: record.id, expected: record.playbackMeta) else { return }
        let launchID = UUID()
        downloadLaunchID = launchID
        presenter.presentDownloaded(playback, core: CoreBridge.shared, stillCurrent: { downloadLaunchID == launchID })
    }
}
