import SwiftUI

/// Reuse the people row's own response. A display name from an add-on never creates a person ID.
@MainActor struct TitleSearchPersonHint {
    private let query: String
    private let viewer = RecommendationFeedback.shared.viewer
    private let registry = CoreBridge.shared.nativeRegistryBinding?.generation
    private let settings = CoreBridge.shared.installedSearchRevision
    private var person: TMDBClient.PersonResult?

    init(query: String) { self.query = query }

    mutating func accept(_ people: [TMDBClient.PersonResult]) {
        guard people.count <= 128, let id = TitleSearchRefinement.nearbyPerson(query,
            in: people.map({ ($0.id, $0.name) })) else { person = nil; return }
        person = people.first { $0.id == id }
    }

    func current(for term: String) -> TMDBClient.PersonResult? {
        guard let person, let viewer, let registry, query == term.trimmingCharacters(in: .whitespacesAndNewlines),
              viewer == RecommendationFeedback.shared.viewer,
              registry == CoreBridge.shared.nativeRegistryBinding?.generation,
              settings == CoreBridge.shared.installedSearchRevision else { return nil }
        return person
    }
}

/// No extra searches, saved lookups or title parsing on the first-result path.
struct TitleSearchRefinementLink: View {
    let query: String
    @VisibleCore private var core
    @ObservedObject private var feedback = RecommendationFeedback.shared

    var body: some View {
        if let viewer = feedback.viewer, let revision = core.titleSearchRevision(for: query) {
            NavigationLink {
                TitleSearchRefinementView(query: query, viewer: viewer, owner: revision.owner)
            } label: {
                Label("Refine titles", systemImage: "line.3.horizontal.decrease.circle")
                    .frame(minHeight: 32)
            }
            .buttonStyle(ChipButtonStyle())
            .accessibilityHint("Filter loaded titles by year, type, season, region or another name.")
        }
    }
}

private struct TitleSearchRefinementView: View {
    typealias Index = TitleSearchRefinement
    private struct Revision: Equatable {
        let request: CoreBridge.TitleSearchRevision
        let feedback: UInt64
        let privacy, protection: UUID
        let hidden, disabled: Set<String>
        let region: String?
    }

    // Pin the original visit even if a retained NavigationLink redraws for a replacement account.
    @State var query: String
    @State var viewer: RecommendationFeedback.Viewer
    @State var owner: CoreBridge.TitleSearchRevision.Owner
    @VisibleCore private var core
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var preferences = CatalogPreferences.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var privacy = LiveStationPrivacy.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: (revision: Revision, index: Index)?
    @State private var filter = Index.Filter()
    @State private var selection: Index.Hit?
    @State private var showConflict = false
    @FocusState private var titleFocused: Bool

    private var current: Revision? {
        guard feedback.viewer == viewer, !profiles.needsPicker, profiles.active?.isKids == false,
              let request = core.titleSearchRevision(for: query), request.owner == owner else { return nil }
        return Revision(request: request, feedback: feedback.revision, privacy: privacy.revision,
                        protection: live.protectionRevision, hidden: preferences.hidden,
                        disabled: ProfileStore.activeDisabledAddons(),
                        region: preferences.regionOverride ?? Locale.autoupdatingCurrent.region?.identifier)
    }

    var body: some View {
        let revision = phase == .active ? current : nil
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Refine titles").screenTitleStyle().accessibilityAddTraits(.isHeader)
                if let revision {
                    if let snapshot, snapshot.revision == revision {
                        content(snapshot.index, revision: revision)
                    } else {
                        ProgressView().accessibilityLabel("Checking loaded titles")
                    }
                    if core.searchIsLoading {
                        ProgressView().accessibilityLabel("Searching…")
                    }
                    SearchCatalogActions(query: query)
                } else {
                    Text("The search changed. Return to Search and try again.")
                }
                #if os(tvOS)
                Button("Back") { dismiss() }.buttonStyle(ChipButtonStyle())
                #endif
            }
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Palette.textPrimary)
            .frame(maxWidth: Theme.Space.contentColumn, alignment: .leading)
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.lg)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(macOS)
        .macBackAffordance(reservingSpace: true)
        #elseif os(iOS)
        .toolbar(.visible, for: .navigationBar)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        #endif
        .task(id: revision) {
            snapshot = nil
            guard let revision else { filter = .init(); return }
            await project(revision)
        }
        .onDisappear { snapshot = nil }
        .alert("This title link is shared by different editions.", isPresented: $showConflict) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The link can’t open the selected edition separately. Choose another result with its own link.")
        }
        .navigationDestination(isPresented: Binding(get: { selection != nil }, set: {
            if !$0 { selection = nil }
        })) {
            if let hit = selection, current != nil {
                #if os(tvOS)
                DetailView(type: hit.type, id: hit.route)
                #else
                iOSDetailView(id: hit.route, type: hit.type, title: hit.name)
                #endif
            }
        }
    }

    private func project(_ revision: Revision) async {
        guard current == revision, let mask = feedback.mask,
              let (results, saved) = core.titleSearchInputs(for: query, revision: revision.request) else { return }
        var sources: [String: Index.Provider] = [:]
        for addon in core.addons {
            guard let choice = core.installedSearchChoice(for: addon.transportUrl), !choice.explicitOnly else { continue }
            let types = Set(["movie", "series"].filter(choice.allows))
            let name = Index.label(addon.manifest.name) ?? String(localized: "Add-on")
            sources[LiveGuideChannel.digest(addon.transportUrl)] = .init(name: name, types: types)
        }
        let providers = sources, term = query, hidden = Set(revision.hidden.map(LiveGuideChannel.digest))
        let index = await withTaskGroup(of: Index.self) { group in
            group.addTask(priority: .userInitiated) {
                Index(query: term, results: results, saved: saved, providers: providers,
                      hidden: hidden, region: revision.region, allows: mask.allows)
            }
            return await group.next()
        }
        guard let index, !Task.isCancelled, current == revision else { return }
        if let person = filter.person, person != index.suggestion { filter.person = nil }
        snapshot = (revision, index)
    }

    @ViewBuilder private func content(_ index: Index, revision: Revision) -> some View {
        Text("Filter loaded movies, series and matching saved titles on this device. Only supplied details match a filter.")
            .foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        TextField("Title or alternate name", text: $filter.title)
            .focused($titleFocused)
            .onSubmit { titleFocused = false }
            .accessibilityLabel("Title or alternate name")
            #if !os(tvOS)
            .textFieldStyle(.plain)
            .padding(.horizontal, Theme.Space.md)
            .frame(minHeight: 48)
            .background(Theme.Palette.surface1, in: RoundedRectangle(cornerRadius: 12))
            #endif
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) {
                Button {
                    filter = .init()
                    titleFocused = false
                } label: { Label("Reset filters", systemImage: "arrow.counterclockwise").frame(minHeight: 32) }
                .buttonStyle(ChipButtonStyle())
                toggle("Match search text", selected: filter.title == query) {
                    filter.title = filter.title == query ? "" : query
                }
                if let person = index.suggestion, let displayName = displayLabel(person) {
                    toggle("Did you mean \(displayName)?", selected: filter.person == person) {
                        filter.person = filter.person == person ? nil : person
                    }
                    .accessibilityHint("Shows titles with this performer.")
                }
            }
            .padding(Theme.Space.sm)
        }
        facet("Media type", values: ["movie", "series"], selection: $filter.kind) {
            $0 == "movie" ? String(localized: "Movies") : String(localized: "Series")
        }
        facet("Year", values: index.years, selection: $filter.year) { $0 }
        facet("Season", values: index.seasons, selection: $filter.season) { String($0) }
        facet("Region", values: index.regions, selection: $filter.region) { code in
            let region = code.utf8.count == 2 ? Locale.current.localizedString(forRegionCode: code) : nil
            return region ?? displayLabel(code) ?? String(localized: "Region")
        }
        if index.truncated {
            Text("Refinement covers the first 4,096 loaded results and 4,096 visible Library entries.")
                .foregroundStyle(Theme.Palette.textSecondary)
        }
        let hits = index.matches(filter)
        if hits.isEmpty {
            if !core.searchIsLoading { Text("No matching titles. Reset filters or load more results.") }
        } else {
            Text("Matching titles").sectionTitleStyle().accessibilityAddTraits(.isHeader)
            LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                ForEach(hits) { hit in
                    Button {
                        guard let snapshot, snapshot.revision == revision, current == snapshot.revision,
                              selection == nil else { return }
                        titleFocused = false
                        guard snapshot.index.allowsDetails(for: hit) else { showConflict = true; return }
                        selection = hit
                    } label: {
                        row(hit, selectable: index.allowsDetails(for: hit))
                    }
                    #if os(tvOS)
                    .buttonStyle(CardFocusStyle())
                    #else
                    .buttonStyle(.plain)
                    #endif
                    .accessibilityHint(index.allowsDetails(for: hit) ? "Opens title details" : "Explains why this edition can’t open separately.")
                }
            }
        }
    }

    @ViewBuilder private func facet<Value: Hashable>(_ title: LocalizedStringKey, values: [Value],
                                                    selection: Binding<Value?>, label: @escaping (Value) -> String) -> some View {
        if !values.isEmpty || selection.wrappedValue != nil {
            Text(title).sectionTitleStyle().accessibilityAddTraits(.isHeader)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: Theme.Space.sm) {
                    toggle("All", selected: selection.wrappedValue == nil) { selection.wrappedValue = nil }
                    ForEach(values, id: \.self) { value in
                        let selected = selection.wrappedValue == value
                        toggle("\(label(value))", selected: selected) { selection.wrappedValue = selected ? nil : value }
                    }
                }
                .padding(Theme.Space.sm)
            }
            #if os(tvOS)
            .focusSection()
            #endif
        }
    }

    private func toggle(_ title: LocalizedStringKey, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            titleFocused = false
            action()
        } label: {
            HStack {
                if selected { Image(systemName: "checkmark").accessibilityHidden(true) }
                Text(title)
            }
            .frame(minHeight: 32)
        }
        .buttonStyle(ChipButtonStyle(selected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func displayLabel(_ raw: String) -> String? {
        let value = raw.addonDisplayText
        guard Index.label(value.withoutDisplayIsolates) != nil else { return nil }
        return value
    }

    private func row(_ hit: Index.Hit, selectable: Bool) -> some View {
        let type = hit.type == "movie" ? String(localized: "Movie") : String(localized: "Series")
        let source = hit.source.map { displayLabel($0) ?? String(localized: "Add-on") } ?? String(localized: "Library")
        let regions = hit.regions.compactMap(displayLabel)
        let aliases = hit.names.dropFirst().compactMap(displayLabel)
        return HStack {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(verbatim: displayLabel(hit.name) ?? type).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                Text([type, hit.year ?? String(localized: "Year unknown"), hit.edition.flatMap(displayLabel), source]
                        .compactMap { $0 }.joined(separator: " · "))
                if !selectable { Label("Shared title link", systemImage: "exclamationmark.circle") }
                if !regions.isEmpty { Text("Region · \(regions.joined(separator: ", "))") }
                if !hit.seasons.isEmpty { Text("Seasons · \(hit.seasons.map(String.init).joined(separator: ", "))") }
                if !aliases.isEmpty {
                    Text("Also known as \(aliases.joined(separator: " · "))")
                }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Theme.Space.sm)
            Image(systemName: "chevron.forward").accessibilityHidden(true)
        }
        .font(Theme.Typography.label)
        .foregroundStyle(Theme.Palette.textSecondary)
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
        .background(Theme.Palette.surface1, in: RoundedRectangle(cornerRadius: 16))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
