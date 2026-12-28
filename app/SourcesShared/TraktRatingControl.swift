import SwiftUI

/// Present only actions the exact, visible detail can still support. A new route or account retires the sheet.
struct TrackerActionsButton: View {
    let expectedID: String
    let expectedType: String
    var videoID: String?
    var season: Int?
    var episode: Int?
    let onOpen: () -> Void

    @VisibleCore private var core
    @EnvironmentObject private var profiles: ProfileStore
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var playback = FullscreenPlaybackGate.shared
    @AppStorage(ExternalSyncToggle.traktRatings) private var traktRatings = true
    @AppStorage(ExternalSyncToggle.simklRatings) private var simklRatings = true
    @AppStorage(ExternalSyncToggle.simklWatchlist) private var simklWatchlist = true
    @State private var opening: Opening?
    @FocusState private var focused: Bool
    @State private var revision = 0

    private struct Opening: Identifiable {
        let id = UUID()
        let target: TrackerRatingTarget
        let title: String
        let destinations: [TrackerDestination]
    }

    private var target: TrackerRatingTarget? {
        guard !profiles.needsPicker, profiles.active?.isKids == false, !playback.playerActive, !core.playerActive,
              let details = core.metaDetails, let selection = details.selected, selection.liveProvider == nil,
              selection.metaPath.resource == "meta", selection.metaPath.id == expectedID, selection.metaPath.type == expectedType,
              let meta = details.advisoryMetadata, meta.id == expectedID, meta.type == expectedType,
              meta.showDetailCredits, meta.permitsRelease,
              meta.behaviorHints?.hasScheduledVideos != true,
              let target = TrackerRatingTarget(catalogID: expectedID, type: expectedType, season: season, episode: episode)
        else { return nil }
        if let videoID {
            guard let stream = selection.streamPath, stream.resource == "stream", stream.id == videoID,
                  stream.type == expectedType, let videos = meta.videos,
                  target.matches(videoID: videoID, rows: videos.map {
                      ($0.id, $0.season, $0.episode, $0.permitsDetailPreview && $0.permitsRelease && $0.labelScope.allows(expectedID))
                  }) else { return nil }
        } else if target.isEpisode { return nil }
        return target
    }

    private func routes(_ target: TrackerRatingTarget) -> [TrackerDestination] {
        var list: [TrackerDestination] = []
        if traktRatings, let trakt = TrackerDestination.capture(.trakt) { list.append(trakt) }
        if !target.isEpisode {
            if simklRatings, let simkl = TrackerDestination.capture(.simkl) { list.append(simkl) }
            if target.isSeries, simklWatchlist, let drop = TrackerDestination.capture(.simkl, drop: true) { list.append(drop) }
        }
        return list
    }

    private func current(_ item: Opening) -> Bool {
        opening?.id == item.id && target == item.target && phase != .background &&
            item.destinations.allSatisfy { $0.current }
    }

    var body: some View {
        let _ = revision
        Group {
            let shown = target
            let displayed = shown.map(routes) ?? []
            if let shown, !displayed.isEmpty {
                Button {
                    guard opening == nil, phase == .active, target == shown, displayed == routes(shown),
                          let title = core.metaDetails?.meta?.name else { return }
                    onOpen()
                    opening = Opening(target: shown, title: String(title.prefix(160)), destinations: displayed)
                } label: {
                    Label(label(shown, displayed), systemImage: "star")
                }
                .buttonStyle(ChipButtonStyle())
                .privacySensitive()
                .focused($focused)
                .sheet(item: $opening, onDismiss: { focused = true }) { item in
                    if current(item) {
                        TrackerActionsSheet(title: item.title, item: item.target, destinations: item.destinations,
                                            current: { current(item) })
                            .id(item.id)
                            .vortxDialogSurface()
                    }
                }
            } else if shown?.isEpisode == true, simklRatings, TrackerDestination.capture(.simkl) != nil {
                Label("SIMKL rates whole series only", systemImage: "info.circle")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: TraktAuth.sessionDidSettle)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: SIMKLAuth.sessionDidSettle)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: TraktRatingsStore.changedNote)) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: SIMKLRatingsStore.changedNote)) { _ in refresh() }
        .onValueChange(of: opening.map(current) ?? true) { if !$0 { opening = nil } }
        .onDisappear { if let item = opening, !current(item) { opening = nil } }
    }

    private func refresh() {
        revision &+= 1
        if let item = opening, !current(item) { opening = nil }
    }

    private func label(_ target: TrackerRatingTarget, _ list: [TrackerDestination]) -> String {
        let ratings = list.filter { !$0.drop }
        if ratings.isEmpty { return String(localized: "Series status · SIMKL") }
        let names = ratings.map { route in
            let name = route.name
            guard let entry = route.entry(target) else { return name }
            if !entry.pushed {
                return entry.unsent == true ? String(localized: "\(name) · Pending") : String(localized: "\(name) · Uncertain")
            }
            if let value = entry.rating { return String(localized: "\(name) · \(value)") }
            return name
        }.joined(separator: " · ")
        if target.isEpisode { return String(localized: "Rate episode · \(names)") }
        if target.isSeries && list.contains(where: \.drop) && !ratings.contains(where: { $0.service == .simkl }) {
            return String(localized: "Rate on Trakt · SIMKL status")
        }
        return target.isSeries ? String(localized: "Track series · \(names)") : String(localized: "Rate · \(names)")
    }
}

extension TrackerDestination {
    var name: String { service == .trakt ? "Trakt" : "SIMKL" }
}

extension TrackerLibrarySelection {
    var menuLabel: String {
        guard removing else { return label }
        return trakt == nil ? String(localized: "Remove from Library") : String(localized: "Remove from Library · Trakt")
    }

    var label: String {
        if removing {
            return trakt == nil ? String(localized: "In Library") : String(localized: "In Library · Trakt")
        }
        switch (trakt != nil, simkl != nil) {
        case (true, true): return String(localized: "Add to Library · Trakt + SIMKL")
        case (true, false): return String(localized: "Add to Library · Trakt")
        case (false, true): return String(localized: "Add to Library · SIMKL")
        case (false, false): return String(localized: "Add to Library")
        }
    }
    @MainActor var current: Bool { Self.capture(id: id, type: type, removing: removing, localOnly: localOnly) == self }
}

/// One persistent button remains the tvOS secondary focus anchor.
struct TrackerLibraryAction: View {
    let saved: Bool
    let id: String
    let type: String
    var failed = false
    let perform: (TrackerLibrarySelection) -> Void
    @VisibleCore private var core
    @Environment(\.liveChannelPage) private var liveChannelPage
    @ObservedObject private var playback = FullscreenPlaybackGate.shared
    @State private var confirmation: TrackerLibrarySelection?
    @State private var revision = 0
    @AppStorage(ExternalSyncToggle.traktWatchlist) private var trakt = true
    @AppStorage(ExternalSyncToggle.simklWatchlist) private var simkl = true

    private var selection: TrackerLibrarySelection {
        let details = core.metaDetails
        let restricted = liveChannelPage != nil || playback.playerActive || core.playerActive ||
            details?.selected?.liveProvider != nil || details?.meta?.behaviorHints?.hasScheduledVideos == true ||
            details?.selected?.metaPath.id != id || details?.selected?.metaPath.type != type
        return .capture(id: id, type: type, removing: saved, localOnly: restricted)
    }

    var body: some View {
        let _ = (revision, trakt, simkl)
        let routes = selection
        Button {
            guard routes.current, routes == selection else { return }
            if saved { confirmation = routes } else { perform(routes) }
        } label: {
            if failed {
                Label(String(localized: "Try again · \(routes.menuLabel)"), systemImage: "exclamationmark.circle")
            } else {
                Label(routes.label, systemImage: saved ? "bookmark.fill" : "bookmark")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: TraktAuth.sessionDidSettle)) { _ in revision &+= 1 }
        .onReceive(NotificationCenter.default.publisher(for: SIMKLAuth.sessionDidSettle)) { _ in revision &+= 1 }
        .trackerLibraryConfirmation($confirmation, id: id, type: type) { original in
            guard saved, original == routes, original == selection else { return }
            perform(original)
        }
    }
}

extension View {
    func trackerLibraryConfirmation(_ pending: Binding<TrackerLibrarySelection?>, id: String, type: String,
                                    perform: @escaping (TrackerLibrarySelection) -> Void) -> some View {
        confirmationDialog("Remove from Library?", isPresented: Binding(
            get: { pending.wrappedValue != nil },
            set: { if !$0 { pending.wrappedValue = nil } }
        ), titleVisibility: .visible, presenting: pending.wrappedValue) { original in
            Button("Remove from Library", role: .destructive) {
                guard original.id == id, original.type == type, original.current else { return }
                perform(original)
            }
            Button("Cancel", role: .cancel) {}
        } message: { original in
            if original.trakt != nil {
                Text("This also removes the title from your Trakt watchlist. Your watch history and SIMKL list stay unchanged.")
            } else {
                Text("This removes the saved title from your Library. No external list will change.")
            }
        }
    }
}
