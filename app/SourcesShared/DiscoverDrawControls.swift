import SwiftUI

/// A sheet keeps a private draft. A delayed Done must still belong to the same
/// viewer and catalogue. Only the established classic fields use profile sync.
@MainActor final class DiscoverDrawSession: ObservableObject {
    struct Editor: Identifiable {
        let id = UUID()
        let viewer: SearchHistoryStore.Viewer
        let owner: RecommendationFeedback.Viewer?
        let root: String?
        let query: DiscoverQuery
    }

    @Published var editor: Editor?
    @Published var route: HomeSurpriseRoute?
    @Published private var selection: (viewer: SearchHistoryStore.Viewer, owner: RecommendationFeedback.Viewer?, query: DiscoverQuery)?
    private let results = DiscoverResultPage()
    private let prefs = CatalogPreferences.shared

    var query: DiscoverQuery {
        if let selection, selection.viewer == SearchHistoryStore.currentViewer(includingKids: true),
           selection.owner == RecommendationFeedback.shared.viewer {
            return selection.query
        }
        return DiscoverQuery(filters: prefs.discoverFilters)
    }

    func matching(_ discover: CoreDiscover) -> [CoreMeta] {
        results.matches(discover.items, generation: discover.pageGeneration, query: query, now: Date())
    }

    var expiration: Date? { results.expires }

    func refreshAtBoundary() async {
        guard let expiration else { return }
        while self.expiration == expiration, !Task.isCancelled {
            let remaining = expiration.timeIntervalSinceNow
            if remaining <= 0 { objectWillChange.send(); return }
            do { try await Task.sleep(for: .seconds(max(0.05, min(86_400, remaining)))) }
            catch { return }
        }
    }

    func edit() {
        guard let viewer = SearchHistoryStore.currentViewer(includingKids: true),
              let discover = CoreBridge.shared.discover else { return }
        editor = Editor(viewer: viewer, owner: RecommendationFeedback.shared.viewer,
                        root: discover.catalog.first?.pageGeneration, query: query)
    }

    func accepts(_ draft: Editor) -> Bool {
        editor?.id == draft.id && draft.viewer == SearchHistoryStore.currentViewer(includingKids: true)
            && draft.owner == RecommendationFeedback.shared.viewer && draft.query == query
            && CoreBridge.shared.discover != nil && draft.root == CoreBridge.shared.discover?.catalog.first?.pageGeneration
    }

    func apply(_ query: DiscoverQuery, from draft: Editor) {
        guard !Task.isCancelled, accepts(draft) else { editor = nil; return }
        editor = nil
        if query.permitsAutomaticPaging {
            selection = nil
            if prefs.discoverFilters != query.filters { prefs.discoverFilters = query.filters }
        } else {
            selection = (draft.viewer, draft.owner, query)
        }
    }

    func clear(for viewer: SearchHistoryStore.Viewer?) {
        guard let viewer, viewer == SearchHistoryStore.currentViewer(includingKids: true) else { return }
        selection = nil
        if prefs.discoverFilters.isActive { prefs.discoverFilters = .empty }
    }

    func validate() {
        if let editor, !accepts(editor) { self.editor = nil }
        if let selection, selection.viewer != SearchHistoryStore.currentViewer(includingKids: true)
            || selection.owner != RecommendationFeedback.shared.viewer {
            self.selection = nil
        }
        if let route, !route.access.isNavigationCurrent(profiles: .shared, core: .shared) { self.route = nil }
    }
}

struct DiscoverDrawDestination: ViewModifier {
    @ObservedObject var draws: DiscoverDrawSession
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var account: StremioAccount
    private var core: CoreBridge { .shared }

    func body(content: Content) -> some View {
        content
            .navigationDestination(isPresented: Binding(get: { draws.route != nil }, set: { if !$0 { draws.route = nil } })) {
                if let route = draws.route { HomeSurpriseDestination(route: route).id(route.id) }
            }
            .onValueChange(of: feedback.revision) { _ in draws.validate() }
            .onValueChange(of: core.discover?.catalog.first?.pageGeneration) { _ in draws.validate() }
            .onReceive(profiles.$activeID) { incoming in
                if let route = draws.route, route.access.profile.id != incoming { draws.route = nil }
            }
            .onReceive(profiles.$profiles) { roster in
                if let route = draws.route,
                   !route.access.matchesPublishedNavigationProfiles(roster, pickedThisLaunch: profiles.pickedThisLaunch) {
                    draws.route = nil
                }
            }
            .onReceive(profiles.$pickedThisLaunch) { picked in
                if !picked, profiles.profiles.count > 1 { draws.route = nil }
            }
            .onReceive(core.$revision) { _ in if draws.route != nil { draws.validate() } }
            .onValueChange(of: account.credentialBoundaryGeneration) { _ in
                draws.route = nil
                draws.editor = nil
                draws.validate()
            }
    }
}

struct DiscoverFilterEditor<Classic: View>: View {
    let draft: DiscoverDrawSession.Editor
    @ObservedObject var draws: DiscoverDrawSession
    @ViewBuilder let classic: (Binding<DiscoverFilters>) -> Classic
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @State private var filters: DiscoverFilters
    @State private var fields: DiscoverTermInput
    @State private var saved: [DiscoverDraws.Saved] = []
    @State private var name = ""
    @State private var message: LocalizedStringKey?
    @State private var deleting: DiscoverDraws.Saved?
    @State private var editing: DiscoverDraws.Saved?
    @Environment(\.dismiss) private var dismiss

    init(draft: DiscoverDrawSession.Editor, draws: DiscoverDrawSession,
         @ViewBuilder classic: @escaping (Binding<DiscoverFilters>) -> Classic) {
        self.draft = draft
        self.draws = draws
        self.classic = classic
        _filters = State(initialValue: draft.query.filters)
        _fields = State(initialValue: DiscoverTermInput(draft.query.terms))
    }

    var body: some View {
        Group {
            if draws.accepts(draft) {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    ViewThatFits(in: .horizontal) {
                        HStack { Text("Filters").font(Theme.Typography.cardTitle); Spacer(); actions }
                        HStack { actions }
                    }
                    ScrollView {
                        VStack(alignment: .leading, spacing: Theme.Space.lg) {
                            if let owner = draft.owner {
                                savedDraws(owner)
                                DiscoverTasteFields(fields: $fields, owner: owner)
                            }
                            termFields
                            statusFields
                            classic($filters)
                            if let owner = draft.owner { saveControls(owner) }
                            Button("Clear all") { fields = .init(); filters = .empty; message = nil }
                                .buttonStyle(ChipButtonStyle())
                        }
                        .padding(.vertical, Theme.Space.sm)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(Theme.Space.md)
                .foregroundStyle(Theme.Palette.textPrimary)
                .onAppear { if let owner = draft.owner { saved = DiscoverDraws.local.read(for: owner) } }
            } else {
                Text("The profile or catalog changed. Reopen Filters.").onAppear { dismiss() }
            }
        }
        .vortxDialogSurface()
        #if os(iOS)
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        #elseif os(macOS)
        .frame(minWidth: 420, idealWidth: 640, minHeight: 360, idealHeight: 680)
        #endif
        .alert("Delete saved filters?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { item in
            Button("Delete", role: .destructive) { remove(item) }
            Button("Cancel", role: .cancel) {}
        } message: { item in Text(verbatim: item.name) }
    }

    @ViewBuilder private var actions: some View {
        Button("Cancel") { dismiss() }
            .buttonStyle(ChipButtonStyle())
            #if !os(tvOS)
            .keyboardShortcut(.cancelAction)
            #endif
        Button("Done") {
            guard let terms = fields.validated else { return }
            draws.apply(DiscoverQuery(filters: filters, terms: terms, restored: draft.query.restored && filters.isActive), from: draft)
        }
        .buttonStyle(ChipButtonStyle(selected: true))
        .disabled(fields.validated == nil)
        #if !os(tvOS)
        .keyboardShortcut(.defaultAction)
        #endif
    }

    private var termFields: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Title, description, genres and keywords").font(Theme.Typography.cardTitle)
            hint("Separate phrases with commas. Searches only the loaded catalog.")
            field("All terms", text: $fields.all)
            field("Any of these terms", text: $fields.any)
            field("Exclude terms", text: $fields.exclude)
            field("Minimum votes", text: $fields.votes)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            if fields.validated == nil {
                hint("Use up to 8 phrases per field, up to 80 characters each, and up to 9 digits for votes.")
            }
        }
    }

    private var statusFields: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Series status").font(Theme.Typography.cardTitle)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    statusChip("Returning", .returning)
                    statusChip("Ended", .ended)
                    statusChip("Cancelled", .cancelled)
                    statusChip("Running", .running)
                    statusChip("Planned", .planned)
                    statusChip("In production", .production)
                    statusChip("Pilot", .pilot)
                }.padding(.vertical, Theme.Space.xs)
            }
            Text("Movie release stage").font(Theme.Typography.cardTitle)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    stageChip("Announced", .announced)
                    stageChip("Theatrical", .theatrical)
                    stageChip("Home release", .home)
                }.padding(.vertical, Theme.Space.xs)
            }
            hint("Choose a series status or a movie stage. Select again to clear. Unknown votes, status or stage cannot match.")
        }
    }

    private func statusChip(_ label: LocalizedStringKey, _ status: DiscoverTerms.Status) -> some View {
        let selected = fields.status == status
        return Button(label) {
                fields.stage = nil
                if fields.taste.kind == .movie { fields.taste.kind = nil }
                fields.status = selected ? nil : status
            }
            .buttonStyle(ChipButtonStyle(selected: selected))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func stageChip(_ label: LocalizedStringKey, _ stage: DiscoverTerms.Stage) -> some View {
        let selected = fields.stage == stage
        return Button(label) {
                fields.status = nil
                if fields.taste.kind == .series { fields.taste.kind = nil }
                fields.stage = selected ? nil : stage
            }
            .buttonStyle(ChipButtonStyle(selected: selected))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func field(_ label: LocalizedStringKey, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(label).font(Theme.Typography.label)
            TextField(label, text: text)
                .accessibilityLabel(Text(label))
                .autocorrectionDisabled()
                .font(Theme.Typography.body)
                #if !os(tvOS)
                .textFieldStyle(.plain)
                .padding(Theme.Space.sm)
                .frame(minHeight: 44)
                .vortxGlassField(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                #endif
        }
    }

    private func hint(_ text: LocalizedStringKey) -> some View {
        Text(text).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func savedDraws(_ owner: RecommendationFeedback.Viewer) -> some View {
        if !saved.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text("Saved filters").font(Theme.Typography.cardTitle)
                hint("Apply a saved set to the current catalog on this device.")
                ForEach(saved) { item in
                    HStack {
                        Button {
                            guard DiscoverDraws.local.read(for: owner).contains(item) else { return }
                            draws.apply(item.restored, from: draft)
                        } label: {
                            Label { Text(verbatim: item.name).lineLimit(2) } icon: { Image(systemName: item.onHome ? "house.fill" : "line.3.horizontal.decrease.circle") }
                        }
                        .buttonStyle(ChipButtonStyle())
                        Spacer(minLength: 0)
                        Button {
                            guard draws.accepts(draft), DiscoverDraws.local.read(for: owner).contains(item) else { return }
                            editing = item
                            name = item.name
                            filters = item.query.filters
                            fields = DiscoverTermInput(item.query.terms)
                            message = nil
                        } label: { Image(systemName: "pencil").frame(minWidth: 24, minHeight: 24) }
                            .buttonStyle(ChipButtonStyle(selected: editing?.id == item.id))
                            .accessibilityLabel("Edit saved filters")
                            .accessibilityValue(Text(verbatim: item.name))
                        Button { deleting = item } label: { Image(systemName: "trash").frame(minWidth: 24, minHeight: 24) }
                            .buttonStyle(ChipButtonStyle())
                            .accessibilityLabel("Delete saved filters")
                            .accessibilityValue(Text(verbatim: item.name))
                    }
                }
            }
        }
    }

    private func saveControls(_ owner: RecommendationFeedback.Viewer) -> some View {
        let full = editing == nil && saved.count >= DiscoverDraws.limit
        let invalid = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || fields.validated == nil
            || (!filters.isActive && fields.validated == DiscoverTerms()) || full
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            field("Filter set name", text: $name)
            if let editing {
                Button { save(owner, home: editing.onHome) } label: {
                    Label("Update saved filters", systemImage: "checkmark")
                }
                .buttonStyle(ChipButtonStyle(selected: true))
                .disabled(invalid)
                Button("Save as a new set") { self.editing = nil; name = ""; message = nil }
                    .buttonStyle(ChipButtonStyle())
            } else {
                Button { save(owner, home: false) } label: { Label("Save filters", systemImage: "bookmark") }
                    .buttonStyle(ChipButtonStyle())
                    .disabled(invalid)
                Button { save(owner, home: true) } label: { Label("Save to Home", systemImage: "house") }
                    .buttonStyle(ChipButtonStyle())
                    .disabled(invalid)
            }
            hint("Home uses these filters across visible public catalogues on this device. Shelves update as titles load. Arrange them in Home layout.")
            if full { hint("Delete a saved set before adding another.") }
            if let message { hint(message) }
        }
    }

    private func save(_ owner: RecommendationFeedback.Viewer, home: Bool) {
        guard let terms = fields.validated, draws.accepts(draft) else { return }
        let query = DiscoverQuery(filters: filters, terms: terms)
        let stored: Bool
        if let editing {
            stored = DiscoverDraws.local.update(editing, name: name, query: query, for: owner, replacing: saved)
        } else {
            stored = DiscoverDraws.local.save(name, query: query, home: home, for: owner, replacing: saved)
        }
        guard stored else {
            message = "Couldn’t save. Choose a unique short name without links and check your filters."
            return
        }
        name = ""
        editing = nil
        saved = DiscoverDraws.local.read(for: owner)
        message = home ? "Home shelf saved on this device." : "Saved on this device."
    }

    private func remove(_ item: DiscoverDraws.Saved) {
        guard let owner = draft.owner, draws.accepts(draft) else { return }
        guard DiscoverDraws.local.remove(item, for: owner, replacing: saved) else {
            message = "Couldn’t delete these filters. Reopen Filters and try again."
            return
        }
        if editing?.id == item.id { editing = nil; name = "" }
        saved = DiscoverDraws.local.read(for: owner)
        message = nil
    }
}

/// The sheet owns a revocable preview. It never opens a source, looks up a
/// candidate or dispatches a catalogue request. Open accepts only the same row
/// in the current visible projection, rechecked after the sheet has dismissed.
struct DiscoverPickButton: View {
    @ObservedObject var draws: DiscoverDrawSession
    let page: String?
    let query: DiscoverQuery
    let isActive: Bool
    @EnvironmentObject private var profiles: ProfileStore
    private var core: CoreBridge { .shared }
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var rails = HomeRailPreferences.shared
    @ObservedObject private var layout = HomeCatalogueStore.shared
    @ObservedObject private var prefs = CatalogPreferences.shared
    @State private var session = RandomPickPolicy.Session()
    @State private var viewer: RecommendationFeedback.Viewer?
    @State private var access: RandomPickUIAccess?
    @State private var visit: PickTogetherAccess?
    @State private var preview = false
    @State private var open = false
    @State private var empty = false

    var body: some View {
        if let owner = feedback.viewer, let page {
            Button { choose(for: owner, page: page) } label: { Label("Random pick", systemImage: "shuffle") }
                .buttonStyle(ChipButtonStyle())
                .disabled(!isActive)
                .accessibilityHint("Preview a random movie or series from the filtered results")
                .alert("No eligible titles", isPresented: $empty) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text("Try another filter or load more titles. Hidden rows and recommendations are skipped.")
                }
                .sheet(isPresented: $preview, onDismiss: finish) {
                    if let ticket = session.ticket, viewer == feedback.viewer, let visit, visit.isCurrent {
                        VStack {
                            RandomPickPreviewCard(ticket: ticket, onOpen: {
                                guard session.ticket == ticket else { return }
                                open = true
                                preview = false
                            }, onPickAgain: {
                                guard session.ticket == ticket else { return }
                                choose(for: owner, page: page)
                            })
                            Button("Cancel") { cancel() }
                                .buttonStyle(ChipButtonStyle())
                                #if !os(tvOS)
                                .keyboardShortcut(.cancelAction)
                                #endif
                                .padding(.bottom, Theme.Space.md)
                        }
                        .vortxDialogSurface()
                        .onReceive(visit.$retired) { if $0 { cancel() } }
                        #if os(macOS)
                        .frame(minWidth: 360, idealWidth: 540, minHeight: 360, idealHeight: 480)
                        #endif
                    } else {
                        // The visit can retire after presentation is requested but before the sheet appears.
                        Color.clear.onAppear { cancel() }
                    }
                }
                .onValueChange(of: feedback.revision) { _ in cancel() }
                .onValueChange(of: layout.revision) { _ in cancel() }
                .onValueChange(of: rails.hidden) { _ in cancel() }
                .onValueChange(of: prefs.hidden) { _ in cancel() }
                .onValueChange(of: isActive) { active in if !active { cancel() } }
                .onValueChange(of: query) { _ in cancel() }
                .onValueChange(of: self.page) { _ in cancel() }
                .onDisappear { cancel() }
        }
    }

    private func choose(for owner: RecommendationFeedback.Viewer, page: String) {
        guard feedback.viewer == owner, self.page == page, core.discover?.pageGeneration == page,
              isActive, draws.query == query, visit?.isCurrent != false else { cancel(); return }
        if let access {
            guard access.isCurrent(profiles: profiles, core: core), viewer == owner else { cancel(); return }
        } else {
            guard let captured = RandomPickUIAccess.capture(profiles: profiles, core: core) else { empty = true; return }
            access = captured
            viewer = owner
        }
        guard let newVisit = PickTogetherAccess(draws: draws) else { cancel(); empty = true; return }
        visit = newVisit
        let records = DiscoverPicks.records(newVisit.titles)
        var generator = SystemRandomNumberGenerator()
        guard session.select(records, profileID: profiles.activeID, scope: page, using: &generator) != nil else {
            cancel()
            empty = true
            return
        }
        open = false
        preview = true
    }

    private func finish() {
        defer { cancel() }
        guard open, let ticket = session.ticket, let viewer, let access else { return }
        guard isActive, viewer == feedback.viewer, core.discover?.pageGeneration == ticket.scope,
              draws.query == query, let visit,
              let choice = visit.titles.first(where: {
                  $0.meta.type == ticket.record.identity.type && $0.meta.id.utf8.elementsEqual(ticket.record.identity.id.utf8)
              }), let current = visit.open(choice), session.accepts(ticket, profileID: profiles.activeID, scope: page ?? "",
                ownerIsCurrent: access.isCurrent(profiles: profiles, core: core),
                currentRecord: DiscoverPicks.records([choice]).first) else { return }
        draws.route = HomeSurpriseRoute(item: HomeSurpriseItem(current), access: access)
    }

    private func cancel() {
        session.clear()
        preview = false
        open = false
        access = nil
        visit = nil
        viewer = nil
    }
}
