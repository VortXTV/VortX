import SwiftUI

/// Keep only file IDs and measurements in the review. A profile, foreground or volume change
/// invalidates the previous inventory before any new file or watched state is displayed.
struct DownloadTripView: View {
    let list: DownloadTripList
    let viewer: DownloadTripViewer

    @ObservedObject private var audience = RecommendationFeedback.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var core = CoreBridge.shared
    @ObservedObject private var store = DownloadStore.shared
    @ObservedObject private var settings = DownloadTripSettings.shared
    @ObservedObject private var originals = ServerOriginalStore.shared
    @ObservedObject private var offline = OfflineLibrary.shared
    @ObservedObject private var connectivity = ConnectivityMonitor.shared
    #if os(macOS)
    @ObservedObject private var locations = MacDownloadLocations.shared
    #endif
    @Environment(\.scenePhase) private var scenePhase

    @State private var completed: Files?
    @State private var reviewed = Set<UUID>()
    @State private var excluded = Set<UUID>()
    @State private var selected = Set<DownloadTrip.Key>()
    @State private var failed = false
    @State private var refresh = UUID()

    private struct Query: Equatable {
        let time: DownloadTimeQuery
        let server: [ServerSavedOriginal]
        let offlineViewer: OfflineViewer?
        let revision: UUID
        let refresh: UUID
    }

    private struct Files {
        let query: Query
        var saved = [DownloadTrip.PlayingCopy]()
        var ready = Set<UUID>()
        var server = Set<UUID>()
        var sizes = [UUID: Int64]()
        var measured = [UUID: UInt64]()
    }

    private var query: Query {
        let member = OfflineViewer.current
        let active = scenePhase == .active && viewer.isCurrent && member?.target == viewer.publication.target
        return Query(time: DownloadTimeQuery(core: core, profiles: profiles, store: store, active: active),
                     server: active ? originals.copies : [], offlineViewer: active ? member : nil,
                     revision: offline.revision, refresh: refresh)
    }

    var body: some View {
        let request = query
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Trip planner")
                    .font(Theme.Typography.sectionTitle)
                    .accessibilityAddTraits(.isHeader)
                if request.time.enabled, let current = settings.read(viewer) {
                    DownloadTripBudgetControls(current: current, seriesKey: list.seriesKey) { save($0, from: current) }
                    DownloadTripQualityControl(current: current) { save($0, from: current) }
                    if failed {
                        Text("Couldn’t save your download choices. Reopen this page and try again.")
                    }
                    if let completed, completed.query == request {
                        if let snapshot = viewer.snapshot() {
                            review(completed, history: snapshot.history, time: snapshot.time, settings: current.preferences)
                        } else {
                            Text("Waiting for confirmed watch history.")
                        }
                    } else {
                        ProgressView("Checking local files…")
                    }
                    Button("Check again") { refresh = UUID() }
                        .buttonStyle(ChipButtonStyle())
                } else {
                    Text("This download plan is no longer available for this profile.")
                }
            }
            .foregroundStyle(Theme.Palette.textPrimary)
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.lg)
            #if !os(tvOS)
            .frame(maxWidth: Theme.Space.contentColumn)
            #endif
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(macOS)
        .macBackAffordance()
        #elseif os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: request) { await checkFiles(request) }
        .onReceive(NotificationCenter.default.publisher(for: SceneCareAccess.ownerChanged)) { _ in
            completed = nil
            reviewed = []
            refresh = UUID()
        }
        .onDisappear { completed = nil }
    }

    private func save(_ updated: DownloadTrip.Preferences, from snapshot: DownloadTripSettings.Snapshot) {
        failed = !settings.save(updated, from: snapshot)
    }

    @MainActor private func checkFiles(_ request: Query) async {
        guard !Task.isCancelled else { return }
        completed = nil
        guard request.time.enabled, viewer.isCurrent,
              let member = request.offlineViewer, member.currentlyAdmitted else { return }
        originals.refresh()
        guard request == query else { return }
        var files = Files(query: request)
        for row in request.time.completed where member.includes(row) && row.visibleInTrip(by: viewer.owner) {
            await Task.yield()
            guard !Task.isCancelled, viewer.isCurrent, member.currentlyAdmitted else { return }
            guard await store.isAvailableInReady(row), store.record(id: row.id) == row,
                  let file = store.playableDownload(id: row.id, expected: row.playbackMeta)?.url,
                  let stamp = OfflineFileStamp(file, record: row) else { continue }
            let measured = await store.tripDuration(row)
            guard !Task.isCancelled, viewer.isCurrent, member.currentlyAdmitted else { return }
            guard store.record(id: row.id) == row,
                  store.playableDownload(id: row.id, expected: row.playbackMeta)?.url == file,
                  OfflineFileStamp(file, record: row) == stamp else { continue }
            files.ready.insert(row.id)
            files.measured[row.id] = measured
            files.sizes[row.id] = store.tripBytes(row)
        }
        for copy in offline.copies(for: member) {
            guard !Task.isCancelled, viewer.isCurrent, member.currentlyAdmitted else { return }
            guard let url = offline.open(copy, viewer: member),
                  let stamp = ServerOriginalStamp(url), stamp.bytes == copy.bytes,
                  let checked = DownloadTrip.PlayingCopy(record: copy.offlineRecord,
                      bytes: stamp.bytes, duration: copy.offlineDuration) else { continue }
            files.saved.append(checked)
        }
        for copy in request.server {
            guard !Task.isCancelled, viewer.isCurrent else { return }
            guard let playback = originals.playback(id: copy.id, expected: copy.downloadRecord.playbackMeta),
                  playback.record == copy.downloadRecord else { continue }
            files.server.insert(copy.id)
            files.sizes[copy.id] = copy.bytes
        }
        guard !Task.isCancelled, request == query, viewer.isCurrent else { return }
        completed = files
    }

    @ViewBuilder private func review(_ files: Files, history: DownloadTrip.History, time: WatchTimePlan,
                                     settings: DownloadTrip.Preferences) -> some View {
        let keep = list.seriesKey.flatMap { settings.keep[$0] } ?? 0
        let records = store.records + files.query.server.map(\.downloadRecord)
            + [originals.transfer?.downloadRecord].compactMap { $0 }
        let all = records + files.saved.map(\.record)
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let transfers = store.records.filter { $0.state != .completed && $0.ownedForTrip(by: viewer.owner) }
        let available = DownloadManager.shared.tripSpace(for: transfers)
        let inventory = DownloadTrip.Inventory(records: records, ready: files.ready, server: files.server,
            owner: viewer.owner, time: time, measured: files.measured, sizes: files.sizes, space: available,
            fromPlayer: files.saved)
        let rows = list.rows(in: inventory, records: byID, history: history, keep: keep)
        let facts = Dictionary(inventory.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let plan = DownloadTrip.plan(rows.compactMap { $0.match.id.flatMap { facts[$0] } },
                                     budget: settings.budget, reviewed: reviewed, excluded: excluded)
        summary(plan)
        if rows.isEmpty {
            Text("No eligible titles to review.")
                .font(Theme.Typography.body)
        } else {
            Text("Ready copies count first. Select pending files individually to include their estimated size. Unknown values cannot fill that budget.")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
            if case .device = list {
                Text("Changing this plan never pauses, deletes or starts a transfer.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
            } else {
                reviewNotice
            }
            ForEach(rows) { row in
                let title = DownloadDisk.title(row.title)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(verbatim: title)
                        .font(Theme.Typography.cardTitle).fixedSize(horizontal: false, vertical: true)
                    if let id = row.match.id, let item = facts[id] {
                        existing(item, title: title, reason: plan.reason[id])
                    } else if row.match == .checkDownloads {
                        Text("Check Downloads before choosing another copy.")
                            .font(Theme.Typography.label)
                            #if os(tvOS)
                            .focusable()
                            #endif
                    } else if let destination = row.destination {
                        requested(row, title: title, destination: destination, keep: keep)
                    }
                }
                .padding(Theme.Space.md)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.Palette.surface1, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
                #if os(tvOS)
                .focusSection()
                #endif
            }
        }
    }

    private func summary(_ plan: DownloadTrip.Plan) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            if plan.playable > 0 {
                Text("Ready offline · \(watchTimeLabel(plan.playable)) playable · \(watchTimeLabel(plan.remaining)) left")
                    .font(Theme.Typography.body)
            }
            if plan.unknownReady > 0 { Text("Ready downloads with unknown duration · \(plan.unknownReady)") }
            Text("In your plan · \(plan.chosen.count)")
                .font(Theme.Typography.cardTitle)
                .accessibilityAddTraits(.isHeader)
            Text("\(watchTimeLabel(plan.left)) left · \(tripSize(plan.bytes))")
                .font(Theme.Typography.body)
            if plan.pending > 0 { Text("Pending transfers included · \(plan.pending)") }
            if plan.unknownTime > 0 { Text("Duration unknown (\(plan.unknownTime))") }
            if plan.unknownSize > 0 { Text("Size unknown (\(plan.unknownSize))") }
        }
        .font(Theme.Typography.label)
        .accessibilityElement(children: .combine)
    }

    private var reviewNotice: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("Review only. A new download needs a fresh source and your confirmation. Automatic transfers are unavailable.")
            Text("Open sources on an unmetered connection. Manual downloads use the regular queue and may use mobile data if the connection changes.")
            if !connectivity.permitsSourceFocus {
                Text("Connect to an unmetered network and check again.")
                    .font(Theme.Typography.cardTitle)
            }
        }
        .font(Theme.Typography.label)
        .foregroundStyle(Theme.Palette.textSecondary)
    }

    @ViewBuilder private func existing(_ item: DownloadTrip.Item, title: String, reason: DownloadTrip.Reason?) -> some View {
        let time = item.left.map(watchTimeLabel) ?? String(localized: "Duration unknown")
        let size = item.bytes.map(tripSize) ?? String(localized: "Size unknown")
        if item.ready {
            Text("Ready · \(time) · \(size)").font(Theme.Typography.label)
        } else {
            Text("Pending · \(time) · \(size)").font(Theme.Typography.label)
        }
        Group {
            switch reason {
            case .none: Label("Included", systemImage: "checkmark.circle.fill")
            case .space: Text("Transfer size or available space could not be confirmed.")
            case .over: Text("Over budget")
            case .unknown: Text("Unknown for this budget")
            case .review: Text("Review this transfer before including it.")
            case .excluded: Text("Left out of this plan")
            }
        }
        .font(Theme.Typography.label)
        .foregroundStyle(Theme.Palette.textSecondary)
        let on = item.ready ? !excluded.contains(item.id) : reviewed.contains(item.id)
        Button {
            guard viewer.isCurrent else { return }
            if item.ready {
                if on { excluded.insert(item.id) } else { excluded.remove(item.id) }
            } else if on {
                reviewed.remove(item.id)
            } else if let transfer = store.record(id: item.id), transfer.ownedForTrip(by: viewer.owner) {
                reviewed.insert(item.id)
            }
        } label: {
            if on { Label("Leave out", systemImage: "minus.circle") }
            else { Label("Consider for trip", systemImage: "plus.circle") }
        }
        .buttonStyle(ChipButtonStyle())
        .accessibilityHint(Text(verbatim: title))
    }

    @ViewBuilder private func requested(_ row: DownloadTripList.Row, title: String,
                                        destination: DownloadTripList.Destination,
                                        keep: Int) -> some View {
        let included = keep > 0 || selected.contains(row.id)
        if keep == 0 {
            Button {
                guard viewer.isCurrent else { return }
                if included { selected.remove(row.id) } else { selected.insert(row.id) }
            } label: {
                if included { Label("Remove from review", systemImage: "checkmark.circle") }
                else { Label("Add to review", systemImage: "plus.circle") }
            }
            .buttonStyle(ChipButtonStyle(selected: included))
            .accessibilityAddTraits(included ? .isSelected : [])
            .accessibilityHint(Text(verbatim: title))
        }
        if included {
            Text("Needs a source · Not counted in your budget")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
            NavigationLink {
                DownloadTripSource(viewer: viewer, list: list, destination: destination)
            } label: {
                Label("Review sources", systemImage: "list.bullet.rectangle")
            }
            .buttonStyle(ChipButtonStyle())
            .accessibilityHint(Text(verbatim: title))
            .disabled(!connectivity.permitsSourceFocus)
        }
    }
}

/// A review can only enter an existing, non-autoplay manual route. Recheck the current path
/// at the destination, since an interface change need not have changed the offline banner.
private struct DownloadTripSource: View {
    let viewer: DownloadTripViewer
    let list: DownloadTripList
    let destination: DownloadTripList.Destination
    @ObservedObject private var audience = RecommendationFeedback.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var connectivity = ConnectivityMonitor.shared
    @ObservedObject private var store = DownloadStore.shared

    var body: some View {
        if viewer.isCurrent, connectivity.permitsSourceFocus, available {
            switch destination {
            case .movie(let film):
                #if os(tvOS)
                DetailView(type: "movie", id: film.id, suppressPreferenceAutoPlay: true)
                #else
                iOSDetailView(id: film.id, type: "movie", title: film.title, autoPlayOnAppear: false)
                #endif
            case .episode(let video):
                if case .series(let meta, _) = list, let season = video.season {
                    #if os(tvOS)
                    CoreEpisodeStreams(meta: meta, video: video, season: season,
                                       episodes: (meta.videos ?? []).orderedBySeasonEpisode,
                                       suppressPreferenceAutoPlay: true, keepsDownloadEpisode: true)
                    #else
                    iOSEpisodeStreams(meta: meta, video: video, season: season,
                                      seasonEpisodes: (meta.videos ?? []).orderedBySeasonEpisode,
                                      suppressPreferenceAutoPlay: true, keepsDownloadEpisode: true)
                    #endif
                }
            }
        } else {
            Text("Return to the plan and check this title or connection again.")
                #if os(macOS)
                .macBackAffordance()
                #endif
        }
    }

    @ObservedObject private var originals = ServerOriginalStore.shared
    @ObservedObject private var offline = OfflineLibrary.shared
    #if !os(tvOS)
    @ObservedObject private var batch = BatchDownloadCoordinator.shared
    #endif

    private var available: Bool {
        guard let member = OfflineViewer.current, member.target == viewer.publication.target,
              member.currentlyAdmitted else { return false }
        let records = store.records + originals.copies.map(\.downloadRecord)
            + offline.copies(for: member).map(\.offlineRecord)
            + [originals.transfer?.downloadRecord].compactMap { $0 }
        switch destination {
        case .movie(let film):
            guard let history = viewer.snapshot()?.history,
                  !film.watchIDs.contains(where: history.watchedMovie) else { return false }
            return !records.contains { $0.state != .failed && film.aliases.contains($0.contentId) && $0.type == "movie" }
        case .episode(let video):
            guard case .series(let meta, _) = list, let season = video.season, let number = video.episode,
                  let date = ReleaseAgenda.automaticEpisodeDate(video.released), date <= Date(),
                  viewer.snapshot()?.history.watchedEpisodes(meta.id).contains(video.id) == false else { return false }
            #if !os(tvOS)
            guard !batch.containsPending(videoID: video.id) else { return false }
            #endif
            return !records.contains {
                $0.state != .failed && ($0.videoId == video.id || DownloadTrip.Key($0) == .episode(meta.id, season, number))
            }
        }
    }
}
