import SwiftUI

/// No shared search state, suggestions, per-title enrichment, history or artwork calls.
struct HomeBingeCatView: View {
    let owner: HomeCatalogueStore.Owner
    let search: Bool
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = HomeCatalogueStore.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var prefs = CatalogPreferences.shared
    @State private var sources: [BingeCatCatalogue] = []
    @State private var selection: BingeCatCatalogue?
    @State private var query = ""
    @ObservedObject private var liveProtection = LiveTVPreferences.shared
    @ObservedObject private var stationPrivacy = LiveStationPrivacy.shared
    @State private var items: [CoreMeta] = []
    @State private var offset: Int?
    @State private var task: Task<Void, Never>?
    @State private var requestID = UUID()
    @State private var message: String?
    private var core: CoreBridge { .shared }

    var body: some View {
        ScrollView {
            if profiles.active?.isKids == false, owner == store.owner {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    Text(search ? "Search BingeCat" : "Browse BingeCat").screenTitleStyle()
                    if sources.isEmpty {
                        Text("No matching BingeCat catalogues are available. Check your add-ons and visibility settings.")
                    } else {
                        Text(search ? "Only the catalogue you choose receives your search." : "Choose a catalogue to browse.")
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                        FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                            ForEach(sources) { source in
                                Button {
                                    retire()
                                    selection = source
                                    if !search { load() }
                                } label: {
                                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                                        Text(verbatim: source.title.addonDisplayText)
                                        Text("Installed instance \(source.instance)").font(Theme.Typography.label)
                                    }
                                }
                                .buttonStyle(ChipButtonStyle(selected: selection == source))
                            }
                        }
                        if search {
                            TextField("Title", text: $query)
                                .privacySensitive()
                                .autocorrectionDisabled(true)
                                .onSubmit { load() }
                                .onValueChange(of: query) { _ in retire() }
                            Button("Search BingeCat") { load() }
                                .buttonStyle(ChipButtonStyle(selected: true))
                                .disabled(selection == nil || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    if task != nil {
                        ProgressView().accessibilityLabel("Loading catalogue")
                        Button("Cancel") { cancel() }.buttonStyle(ChipButtonStyle())
                    }
                    if let message { Text(message).foregroundStyle(Theme.Palette.textSecondary) }
                    grid
                    if let offset, task == nil {
                        Button("Load more") { load(skip: offset) }.buttonStyle(ChipButtonStyle())
                    }
                }
                .padding(Theme.Space.screenInset)
                .frame(maxWidth: 1200, alignment: .leading)
            }
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onAppear { refresh() }
        .onDisappear { cancel() }
        .onReceive(core.$addons.receive(on: DispatchQueue.main)) { _ in refresh() }
        .onReceive(core.homeProfilePublished) { _ in refresh() }
        .onReceive(core.$installedSearchRevision.dropFirst()) { _ in
            if search { retire(); refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
            .receive(on: DispatchQueue.main)) { _ in refresh() }
        .onValueChange(of: store.revision) { _ in refresh() }
        .onValueChange(of: prefs.hidden) { _ in refresh() }
        .onValueChange(of: liveProtection.protectionRevision) { _ in refresh() }
    }

    private var grid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 300))], spacing: Theme.Space.md) {
            ForEach(items.excludingUnboundLive(LiveStationPrivacy.membership), id: \.catalogIdentity) { item in
                NavigationLink {
                    if owner == store.owner, ![item].excludingUnboundLive(LiveStationPrivacy.membership).isEmpty {
                        #if os(tvOS)
                        DetailView(type: item.type, id: item.id)
                        #else
                        iOSDetailView(id: item.id, type: item.type, title: item.name)
                            #if os(macOS)
                            .macBackAffordance()
                            #endif
                        #endif
                    }
                } label: {
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        Image(systemName: item.type == "series" ? "tv" : "film")
                            .foregroundStyle(Theme.Palette.accent).accessibilityHidden(true)
                        Text(verbatim: item.name.addonDisplayText).font(Theme.Typography.cardTitle).lineLimit(3)
                        if let year = item.releaseInfo { Text(verbatim: year.addonDisplayText).font(Theme.Typography.label) }
                    }
                    .frame(maxWidth: .infinity, minHeight: 124, alignment: .leading)
                    .padding(Theme.Space.md).vortxSettingsCard()
                }
                .buttonStyle(RowFocusStyle())
                .posterTitleMenu(type: item.type, id: item.id, title: item.name)
                .posterTrailerWhile { [selection] in
                    owner == store.owner && self.selection == selection
                        && items.contains { $0.catalogIdentity == item.catalogIdentity }
                }
            }
        }
    }

    private func refresh() {
        guard owner == store.owner else { retire(); query = ""; dismiss(); return }
        let next = BingeCatCatalogue.choices(installed: core.addons,
            disabled: ProfileStore.activeDisabledAddons(), hidden: CatalogPrefsStore.hidden(),
            layout: store.layout, searchAllowed: { core.installedSearchChoice(for: $0)?.allows($1) == true })
            .filter { search ? $0.searchable : $0.browseable }
            .excludingUnboundLive(LiveStationPrivacy.restrictsListings, type: \.type)
        if let selection, !next.contains(selection) { retire(); self.selection = nil }
        if selection == nil && next.count == 1 { selection = next.first }
        sources = next
    }

    private func cancel() {
        task?.cancel()
        task = nil
        requestID = UUID()
    }

    private func retire() {
        cancel()
        items.removeAll()
        message = nil
        offset = nil
    }

    private func route(_ source: BingeCatCatalogue, skip: Int?) -> URL? {
        guard owner == store.owner, selection == source,
              !LiveTypes.contains(source.type) || !LiveStationPrivacy.restrictsListings else { return nil }
        return source.url(installed: core.addons, disabled: ProfileStore.activeDisabledAddons(),
                          hidden: CatalogPrefsStore.hidden(), layout: store.layout,
                          query: search ? query : nil, skip: skip,
                          searchAllowed: { core.installedSearchChoice(for: $0)?.allows($1) == true })
    }

    private func load(skip: Int? = nil) {
        if skip == nil { retire() } else { cancel() }
        guard let source = selection, let url = route(source, skip: skip),
              let capability = core.captureNativePlaybackReadCapability(owner.target) else {
            message = String(localized: "Choose an available catalogue and a supported search term.")
            return
        }
        let original = requestID
        message = nil
        let provider = LiveGuideChannel.digest(core.addons[source.instance - 1].transportUrl)
        let permission = search ? core.captureInstalledSearch(for: core.addons[source.instance - 1].transportUrl) : nil
        let needsSearch = search
        let permitted: @Sendable () -> Bool = {
            capability.isCurrent() && !ProfileStore.activeIsKids() && (!needsSearch || permission?(source.type) == true)
        }
        task = Task { @MainActor in
            defer { if requestID == original { task = nil } }
            do {
                let page = try await Self.fetch(url, permitted: permitted)
                guard !Task.isCancelled, requestID == original, permitted(), route(source, skip: skip) == url else { return }
                var seen = Set(items.map(\.catalogIdentity))
                let batch = page.filter {
                    (!needsSearch || permission?($0.type) == true) && seen.insert($0.catalogIdentity).inserted
                }
                let count = (skip ?? 0) + page.count
                for var item in batch.prefix(max(0, XperienceCatalogClient.maximumItems - items.count)) {
                    item.listingProvider = provider
                    items.append(item)
                }
                offset = !batch.isEmpty && count < XperienceCatalogClient.maximumItems &&
                    route(source, skip: count) != nil ? count : nil
                if items.isEmpty { message = String(localized: "No matching titles.") }
                else if count >= XperienceCatalogClient.maximumItems {
                    message = String(localized: "Showing the first \(items.count) titles. Refine your search for more specific results.")
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, requestID == original, permitted(), route(source, skip: skip) == url else { return }
                message = String(localized: "BingeCat couldn’t load these titles. Try again.")
            }
        }
    }

    private nonisolated static func fetch(_ url: URL, permitted: @escaping @Sendable () -> Bool) async throws -> [CoreMeta] {
        guard permitted() else { throw CancellationError() }
        let response = try await AddonURLGuard.fetch(url, context: .xperienceCatalog,
            followRedirects: false, permitted: permitted)
        guard permitted(), response.finalURL == url else { throw CancellationError() }
        return try XperienceCatalogClient.decode(response.data)
    }
}
