import SwiftUI

struct LiveOnDemandLink: View {
    var body: some View {
        let access = LiveStationAccess()
        if access.allowsAlternatives, LiveStationPrivacy.current != nil {
            NavigationLink {
                LiveOnDemandView(access: access)
            } label: {
                Label("On demand", systemImage: "play.rectangle.on.rectangle")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .accessibilityIdentifier("live.onDemand")
        }
    }
}

@MainActor struct LiveOnDemandSnapshot {
    struct Source: Identifiable {
        let id: String
        let label: String
        let report: LiveSourceReport
    }

    let access: LiveStationAccess
    let catalogue: UUID
    let country: String
    let rows: [CoreBoardRow]
    let index: LiveOnDemandIndex
    let sources: [Source]
    let scope: LiveChannelLayout.Scope

    init?(access: LiveStationAccess) {
        guard access.allowsAlternatives, let catalogue = access.catalogue,
              let scope = access.layoutScope(for: LiveStationGroups.partition),
              LiveStationPrivacy.current != nil else { return nil }
        self.scope = scope
        self.access = access
        self.catalogue = catalogue.id
        country = LiveViewerLease.region
        let core = CoreBridge.shared
        rows = core.liveOnDemandRows
        index = LiveOnDemandIndex(rows: rows, installed: core.addons, hidden: CatalogPrefsStore.hidden(),
                                  disabled: ProfileStore.activeDisabledAddons(), membership: catalogue.visible.membership,
                                  layouts: catalogue.layouts, country: country)
        let liveSources = Set(catalogue.visible.rows.map(\.playlist))
        let visible = liveSources.union(index.sources.keys)
        let reports = Dictionary(grouping: core.rawAddonDescriptorsOrdered(), by: { $0["transportUrl"] as? String })
        sources = core.addons.enumerated().compactMap { position, addon in
            let key = LiveGuideChannel.digest(addon.transportUrl)
            guard visible.contains(key), let values = reports[addon.transportUrl], values.count == 1,
                  let raw = values.first, let exact = raw["transportUrl"] as? String,
                  exact.utf8.elementsEqual(addon.transportUrl.utf8) else { return nil }
            return Source(id: key, label: LiveOnDemandIndex.label(addon, index: position), report: .init(raw))
        }
    }

    var current: Bool {
        access.allowsAlternatives && access.catalogue?.id == catalogue && country == LiveViewerLease.region &&
            LiveStationIndex.sameRows(rows, CoreBridge.shared.liveOnDemandRows)
    }

    func selected(_ entry: LiveOnDemandIndex.Entry) -> Bool {
        guard current, entry.canOpen, index.entries.contains(entry) else { return false }
        guard let report = sources.first(where: { $0.id == entry.source })?.report else { return true }
        return report.expiry.map { $0 > Date() } != false &&
            (report.status == nil || report.status == .active || report.status == .trial)
    }
}

private struct LiveOnDemandView: View {
    @State var access: LiveStationAccess
    @ObservedObject private var core = CoreBridge.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var preferences = CatalogPreferences.shared
    @ObservedObject private var party = WatchPartyLobby.shared
    @AppStorage(TabBarPrefs.hideLive) private var hidden = false
    @State private var snapshot: LiveOnDemandSnapshot?
    @State private var separate: Set<String> = []
    @State private var failed = false
    @State private var query = ""
    @State private var kind = ""
    @State private var source: String?
    @State private var limit = 80

    var body: some View {
        Group {
            if hidden || !access.allowsAlternatives || LiveStationPrivacy.current == nil || access.catalogue == nil {
                Text("The guide is unavailable for this profile.")
            } else if let snapshot, snapshot.current {
                browser(snapshot)
            } else if failed {
                Text("Couldn’t read the on-demand library for this profile.")
                Button("Try again") { failed = false }
            } else {
                ProgressView("Preparing your library")
                    .task {
                        guard !Task.isCancelled, let next = LiveOnDemandSnapshot(access: access),
                              let values = live.onDemandSeparations(scope: next.scope, current: { next.current }),
                              next.current else { failed = !Task.isCancelled; return }
                        separate = values
                        snapshot = next
                    }
            }
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
    }

    private func browser(_ snapshot: LiveOnDemandSnapshot) -> some View {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let results = snapshot.index.groups(separate: separate).filter { group in
            group.entries.contains { entry in
                (kind.isEmpty || kind == entry.type) && (source == nil || source == entry.source) &&
                    (needle.isEmpty || entry.title.addonDisplayText.localizedStandardContains(needle) ||
                        entry.origin.addonDisplayText.localizedStandardContains(needle))
            }
        }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text("On demand").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                TextField("Search movies, series or sources", text: $query)
                    .autocorrectionDisabled().frame(minHeight: 44)
                    .onValueChange(of: query) { _ in limit = 80 }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Space.sm) {
                        filter("All", "")
                        filter("Movies", "movie")
                        filter("Series", "series")
                        if !LiveStationPrivacy.settingsLocked, !party.connected {
                            Button("Sources") { kind = "sources" }
                                .buttonStyle(ChipButtonStyle(selected: kind == "sources"))
                                .accessibilityAddTraits(kind == "sources" ? .isSelected : [])
                        }
                    }
                    .padding(Theme.Space.xs)
                }
                if let source {
                    Button {
                        self.source = nil
                        limit = 80
                    } label: {
                        Label { Text(verbatim: snapshot.index.sources[source] ?? String(localized: "Clear source")) }
                            icon: { Image(systemName: "xmark.circle") }
                    }
                    .accessibilityHint("Clear source")
                }
                if kind == "sources" && !LiveStationPrivacy.settingsLocked && !party.connected {
                    sourceList(snapshot)
                } else {
                    if results.isEmpty {
                        Text("No matching titles in the loaded catalogues.")
                            .foregroundStyle(Theme.Palette.textSecondary)
                    }
                    ForEach(results.prefix(limit)) { group in
                        if let entry = group.entries.first(where: { source == nil || $0.source == source }) {
                            NavigationLink {
                                LiveOnDemandPreview(snapshot: snapshot, entry: entry, separate: $separate)
                            } label: {
                                listing(entry, count: group.entries.count)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    if results.count > limit {
                        Button("Show more") { limit += 80 }
                    } else {
                        pages(snapshot)
                    }
                }
            }
            .padding(Theme.Space.md)
        }
    }

    private func filter(_ label: LocalizedStringKey, _ value: String) -> some View {
        Button(label) { kind = value; limit = 80 }
            .buttonStyle(ChipButtonStyle(selected: kind == value))
            .accessibilityAddTraits(kind == value ? .isSelected : [])
    }

    @ViewBuilder private func pages(_ snapshot: LiveOnDemandSnapshot) -> some View {
        ForEach(snapshot.index.pages, id: \.engineIndex) { row in
            let key = LiveGuideChannel.digest(LiveGuideChannel.base(of: row))
            if (source == nil || source == key), (kind.isEmpty || kind == row.type),
               row.pageFailed || core.canLoadHomeWatchPage(row) {
                Button {
                    if snapshot.current { core.loadBoardRowNextPage(row, retry: row.pageFailed) }
                } label: {
                    let name = LiveOnDemandIndex.publicLabel(row.title)?.addonDisplayText ?? String(localized: "Catalogue")
                    if row.pageFailed { Text("Retry \(name)") } else { Text("Load more from \(name)") }
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func listing(_ entry: LiveOnDemandIndex.Entry, count: Int) -> some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: entry.type == "movie" ? "film" : "tv")
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(verbatim: entry.title.addonDisplayText).font(Theme.Typography.cardTitle)
                HStack {
                    if entry.type == "movie" { Text("Movie") } else { Text("Series") }
                    if let year = entry.year { Text(verbatim: year) }
                    if count > 1 { Text("\(count) listings") }
                    else { Text(verbatim: entry.origin.addonDisplayText) }
                }
                .font(Theme.Typography.label)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func sourceList(_ snapshot: LiveOnDemandSnapshot) -> some View {
        Text("Account details appear only when the source reports them.")
            .foregroundStyle(Theme.Palette.textSecondary)
        ForEach(snapshot.sources) { item in
            let report = item.report
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(verbatim: item.label.addonDisplayText).font(Theme.Typography.cardTitle)
                if let status = report.status {
                    switch status {
                    case .active: Text("Active")
                    case .inactive: Text("Inactive")
                    case .expired: Text("Expired")
                    case .banned: Text("Banned")
                    case .disabled: Text("Disabled")
                    case .trial: Text("Trial")
                    }
                }
                if let expiry = report.expiry { Text("Expiry · \(expiry.formatted(date: .abbreviated, time: .shortened))") }
                if let active = report.active { Text("Active connections · \(active)") }
                if let reserved = report.reserved { Text("Reserved connections · \(reserved)") }
                if let maximum = report.maximum { Text("Connection limit · \(maximum)") }
                if !report.transports.isEmpty { Text("Formats · \(report.transports.joined(separator: ", "))") }
                if snapshot.index.sources[item.id] != nil {
                    Button("Browse this source") { source = item.id; kind = ""; limit = 80 }
                        .buttonStyle(.bordered)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Space.sm)
            .background(Theme.Palette.surface1, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
            #if os(tvOS)
            .focusable(snapshot.index.sources[item.id] == nil)
            #endif
        }
    }
}

private struct LiveOnDemandPreview: View {
    let snapshot: LiveOnDemandSnapshot
    let entry: LiveOnDemandIndex.Entry
    @Binding var separate: Set<String>
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var core = CoreBridge.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var party = WatchPartyLobby.shared
    @State private var failed = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                if snapshot.current {
                    Text(verbatim: entry.title.addonDisplayText).font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                    Text("Choose a source to see its available videos.")
                        .foregroundStyle(Theme.Palette.textSecondary)
                    let matches = snapshot.index.entries.filter { $0.id == entry.id ||
                        (entry.association != nil && $0.association == entry.association) }
                    let split = entry.association.map(separate.contains) ?? false
                    ForEach(matches) { listing in
                        if !split || entry.id == listing.id {
                            if snapshot.selected(listing) {
                                NavigationLink {
                                    LiveOnDemandDestination(snapshot: snapshot, entry: listing)
                                } label: {
                                    Label { Text(verbatim: listing.origin.addonDisplayText) } icon: { Image(systemName: "info.circle") }
                                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                }
                                .buttonStyle(.bordered)
                            } else {
                                Text(verbatim: listing.origin.addonDisplayText)
                                Text("This listing can’t open safely. Check its source and title ID.")
                            }
                        } else {
                            Text(verbatim: listing.origin.addonDisplayText).foregroundStyle(Theme.Palette.textSecondary)
                        }
                    }
                    if matches.count > 1, let id = entry.association, !LiveStationPrivacy.settingsLocked, !party.connected {
                        if split {
                            Text("Revert to show these listings as one title again.")
                            Button("Revert separation") { change(id, splitting: false) }.buttonStyle(.bordered)
                        } else {
                            Text("Separate these listings into individual titles for this profile on this device. You can revert the change here.")
                            Button("Separate listings") { change(id, splitting: true) }.buttonStyle(.bordered)
                        }
                    }
                    if failed { Text("Couldn’t save this change. Reopen On demand and try again.") }
                    Button("Done") { dismiss() }.buttonStyle(.bordered)
                } else { Text("The channel list has changed. Open Live TV to choose a channel.") }
            }
            .padding(Theme.Space.md)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
    }

    private func change(_ id: String, splitting: Bool) {
        var next = separate
        if splitting { next.insert(id) } else { next.remove(id) }
        guard live.changeOnDemandSeparations(next, replacing: separate, scope: snapshot.scope, current: {
            snapshot.current && !LiveStationPrivacy.settingsLocked && !party.connected
        }) else { failed = true; return }
        separate = next
        dismiss()
    }
}
