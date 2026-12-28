import SwiftUI

@MainActor private final class EpisodeLinkUpdates: ObservableObject {
    static let shared = EpisodeLinkUpdates()
    @Published var revision = UUID()
}

/// One accepted detail page and one local viewer. Neither an account switch nor
/// another window's edits may silently retarget an open confirmation.
@MainActor private struct EpisodeLinksSession: Identifiable {
    let id = UUID()
    let access: RandomPickUIAccess
    let target: MetaLoadTarget
    let viewer: RecommendationFeedback.Viewer
    let meta: CoreMetaItem
    let provider: String
    let providerName: String
    let key: String

    struct Snapshot {
        let revision: UUID
        let data: Data?
        let book: EpisodeLinks.Book?
    }

    private static func installation(_ base: String, core: CoreBridge) -> CoreDescriptor? {
        let matches = core.addons.filter {
            ProfileAddonPreferencesPolicy.identity($0.transportUrl) == ProfileAddonPreferencesPolicy.identity(base)
        }
        guard matches.count == 1, matches[0].transportUrl.utf8.elementsEqual(base.utf8),
              matches[0].providesMeta else { return nil }
        return matches[0]
    }

    init?(title: String, videos: [CoreVideo], core: CoreBridge, profiles: ProfileStore) {
        guard let access = RandomPickUIAccess.capture(profiles: profiles, core: core),
              let viewer = RecommendationFeedback.shared.viewer, viewer.target == access.target,
              let target = core.currentMetaLoadTarget, target.metaID.utf8.elementsEqual(title.utf8),
              let details = core.metaDetails, let (base, meta) = EpisodeLinks.Catalogue.current(details, title: title),
              meta.videos == videos, let addon = Self.installation(base, core: core) else { return nil }
        self.access = access
        self.viewer = viewer
        self.meta = meta
        self.target = target
        provider = base
        let name = addon.manifest.name
        providerName = name.range(of: #"^[\p{L}\p{N}][\p{L}\p{N} &+\-]{0,43}\z"#, options: .regularExpression) != nil
            ? name : String(localized: "Provider")
        key = "vortx.local.episodeLinks.v1." + access.profile.id.uuidString + "." + viewer.stamp
        guard isCurrent() else { return nil }
    }

    func isCurrent() -> Bool {
        let core = CoreBridge.shared, profiles = ProfileStore.shared, sync = VortXSyncManager.shared
        guard !core.playerActive, !FullscreenPlaybackGate.shared.playerActive, !WatchPartyLobby.shared.connected,
              profiles.nativeProfileError == nil, profiles.profiles.filter({ $0.id == access.profile.id }).count == 1,
              profiles.profiles.filter(\.isOwner).count == 1,
              sync.accountRestoreState == .ready, !sync.accountSignInAgainRequired,
              viewer == RecommendationFeedback.shared.viewer,
              access.isCurrent(profiles: profiles, core: core), access.isNavigationCurrent(profiles: profiles, core: core),
              core.isUnrestrictedActiveAdult(access.target),
              PlayerAutomaticCaptionChoice.preferenceProfile(access.target, core: core) == access.profile.id,
              core.currentMetaLoadTarget == target, let details = core.metaDetails,
              details.selected?.streamPath?.id == target.streamID,
              let (base, current) = EpisodeLinks.Catalogue.current(details, title: meta.id),
              base.utf8.elementsEqual(provider.utf8), Self.installation(base, core: core) != nil,
              current.hasSamePresentation(as: meta) else { return false }
        return true
    }

    func snapshot() -> Snapshot? {
        guard isCurrent() else { return nil }
        let value = UserDefaults.standard.object(forKey: key)
        guard value == nil || value is Data else { return nil }
        let data = value as? Data
        return Snapshot(revision: EpisodeLinkUpdates.shared.revision, data: data, book: EpisodeLinks.Book.read(data))
    }

    func matches(_ saved: Snapshot) -> Bool {
        guard saved.revision == EpisodeLinkUpdates.shared.revision, isCurrent() else { return false }
        let value = UserDefaults.standard.object(forKey: key)
        return (value == nil || value is Data) && (value as? Data) == saved.data
    }

    func save(_ book: EpisodeLinks.Book, replacing snapshot: Snapshot) -> Snapshot? {
        guard matches(snapshot),
              let encoded = try? JSONEncoder().encode(book), EpisodeLinks.Book.read(encoded) == book else { return nil }
        let data = book.isEmpty ? nil : encoded
        VortXSyncManager.suppressHousekeeping {
            if let data { UserDefaults.standard.set(data, forKey: self.key) }
            else { UserDefaults.standard.removeObject(forKey: self.key) }
        }
        EpisodeLinkUpdates.shared.revision = UUID()
        guard let updated = self.snapshot(), updated.data == data else { return nil }
        return updated
    }
}

/// Cards keep the original spoiler-safe title. Only exact, still-current links may
/// contribute a numeric subtitle. The player's episode inventory never sees this text.
@MainActor struct EpisodeNumberLabels {
    fileprivate let session: EpisodeLinksSession
    fileprivate let revision: UUID
    fileprivate let labels: [String: [EpisodeLinks.Order: [EpisodeLinks.Number]]]

    func title(_ original: String, video: CoreVideo) -> String? {
        guard let numbers = labels[video.id], revision == EpisodeLinkUpdates.shared.revision,
              session.isCurrent() else { return nil }
        let mapped = EpisodeLinks.Order.allCases.compactMap { kind -> String? in
            guard let rows = numbers[kind] else { return nil }
            return kind.label + " " + rows.map(\.label).joined(separator: ", ")
        }
        return (mapped + [original]).joined(separator: " · ")
    }
}

struct EpisodeLinksControl: View {
    let title: String
    let videos: [CoreVideo]
    let season: Int
    let begin: () -> Void
    let jump: (EpisodeChartJump) -> Void
    @Binding var labels: EpisodeNumberLabels?
    @VisibleCore private var core
    @EnvironmentObject private var profiles: ProfileStore
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var updates = EpisodeLinkUpdates.shared
    @State private var session: EpisodeLinksSession?
    @State private var selection: EpisodeChartJump?
    @State private var unavailable = false
    @FocusState private var focused: Bool

    private struct DisplayRequest: Equatable {
        let revision: UUID
        let viewer: RecommendationFeedback.Viewer?
        let base: String?
        let videos: [CoreVideo]
        let orders: [CoreMetaItem.DeclaredOrder]?
    }

    private func refreshLabels() async {
        guard let item = EpisodeLinksSession(title: title, videos: videos, core: core, profiles: profiles),
              let prior = item.snapshot(), let book = prior.book, !book.isEmpty,
              let details = core.metaDetails else {
            if labels != nil { labels = nil }
            return
        }
        let index = await Self.index(book, details: details, title: title)
        guard !Task.isCancelled, item.matches(prior) else { return }
        labels = index.isEmpty ? nil : .init(session: item, revision: prior.revision, labels: index)
    }

    private nonisolated static func index(_ book: EpisodeLinks.Book, details: CoreMetaDetails, title: String) async
        -> [String: [EpisodeLinks.Order: [EpisodeLinks.Number]]] {
        guard let catalog = EpisodeLinks.Catalogue(details: details, title: title) else { return [:] }
        return book.labels(in: catalog)
    }

    private func open() {
        selection = nil
        guard phase == .active, let item = EpisodeLinksSession(title: title, videos: videos, core: core, profiles: profiles)
        else { unavailable = true; return }
        begin()
        session = item
    }

    private func finish() {
        guard let chosen = selection else { focused = true; return }
        selection = nil
        guard phase == .active, chosen.target.title == title,
              chosen.isCurrent(core: core, profiles: profiles, offer: nil) else { unavailable = true; return }
        jump(chosen)
    }

    var body: some View {
        if feedback.viewer != nil {
            Button(action: open) {
                Label("Episode numbering", systemImage: "arrow.left.arrow.right")
            }
            .buttonStyle(ChipButtonStyle())
            .focused($focused)
            .accessibilityHint("Review episode numbers and find linked episodes.")
            .alert("Episode numbering unavailable", isPresented: $unavailable) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Check the active profile and series, then try again.")
            }
            .sheet(item: $session, onDismiss: finish) { item in
                EpisodeLinksPanel(session: item, season: season) { target, saved in
                    guard session?.id == item.id, phase == .active, item.isCurrent() else { session = nil; return }
                    selection = EpisodeChartJump(target: target, access: item.access,
                                                 additionalValidation: { item.matches(saved) })
                    session = nil
                }
                .vortxDialogSurface()
            }
            .onValueChange(of: phase) { if $0 != .active { selection = nil; session = nil } }
            .onValueChange(of: session?.isCurrent() ?? true) { valid in
                if !valid { selection = nil; session = nil }
            }
            .task(id: DisplayRequest(revision: updates.revision, viewer: feedback.viewer,
                                     base: core.metaDetails?.selectedEpisodeProvider, videos: videos,
                                     orders: core.metaDetails?.meta?.episodeOrders)) {
                await refreshLabels()
            }
        }
    }
}

private extension EpisodeLinks.Order {
    var label: String {
        switch self {
        case .aired: String(localized: "Aired")
        case .dvd: String(localized: "DVD")
        case .absolute: String(localized: "Absolute")
        }
    }
}

private extension EpisodeLinks.Number {
    var label: String {
        if let season { return String(localized: "S\(season) E\(episode)") }
        return String(localized: "Episode \(episode)")
    }
}

private struct EpisodeLinksPanel: View {
    let session: EpisodeLinksSession
    let season: Int
    let select: (EpisodeChart.Target, EpisodeLinksSession.Snapshot) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var catalog: EpisodeLinks.Catalogue?
    @State private var snapshot: EpisodeLinksSession.Snapshot?
    @State private var failed = false
    @State private var reset = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                Text("Episode numbering").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(ChipButtonStyle())
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            .padding(.horizontal, Theme.Space.screenInset)
            if failed {
                Text("Episode numbers couldn’t be verified. Reopen the series to try again.")
                    .padding(.horizontal, Theme.Space.screenInset)
            } else if let catalog, let snapshot {
                if let book = snapshot.book {
                    EpisodeNumberReview(catalog: catalog, season: season, source: session.providerName, book: book,
                        save: { next in
                            guard phase == .active, let updated = session.save(next, replacing: snapshot) else {
                                failed = true
                                return
                            }
                            self.snapshot = updated
                        }, show: { link, number in
                            guard phase == .active, session.matches(snapshot),
                                  let target = book.target(link, number: number, in: catalog),
                                  target.isCurrent(title: catalog.title, videos: session.meta.videos ?? [])
                            else { failed = true; return }
                            select(target, snapshot)
                        })
                } else {
                    VStack(alignment: .leading) {
                        Text("This profile’s saved links couldn’t be read.")
                        Button("Reset all episode links", role: .destructive) { reset = true }
                            .buttonStyle(ChipButtonStyle())
                            .confirmationDialog("Clear links for every series on this device?", isPresented: $reset,
                                                titleVisibility: .visible) {
                                Button("Reset all episode links", role: .destructive) {
                                    guard phase == .active, let fresh = session.save(.init(), replacing: snapshot)
                                    else { failed = true; return }
                                    self.snapshot = fresh
                                }
                                Button("Cancel", role: .cancel) {}
                            }
                    }
                    .padding(.horizontal, Theme.Space.screenInset)
                }
            } else {
                ProgressView("Checking episode numbers…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.vertical, Theme.Space.md)
        #if os(macOS)
        .frame(minWidth: 460, idealWidth: 720, minHeight: 410, idealHeight: 640)
        #endif
        .task {
            guard let details = CoreBridge.shared.metaDetails, session.isCurrent() else { failed = true; return }
            let result = await Self.project(details, title: session.meta.id)
            guard !Task.isCancelled else { return }
            guard let result, let saved = session.snapshot() else { failed = true; return }
            catalog = result
            snapshot = saved
        }
    }

    private nonisolated static func project(_ details: CoreMetaDetails, title: String) async -> EpisodeLinks.Catalogue? {
        EpisodeLinks.Catalogue(details: details, title: title)
    }
}

private struct EpisodeNumberReview: View {
    typealias Number = EpisodeLinks.Number
    typealias Link = EpisodeLinks.Link
    private enum Change { case add(Link), remove(Link), reset }
    let source: String
    let book: EpisodeLinks.Book
    let save: (EpisodeLinks.Book) -> Void
    let show: (Link, Number) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var review: EpisodeLinks.Review
    @State private var pending: Change?
    @State private var saved = false
    @State private var choosingRange = false
    @State private var status: String?
    @AccessibilityFocusState private var announced: Bool
    @FocusState private var tileFocus: Int?

    init(catalog: EpisodeLinks.Catalogue, season: Int, source: String, book: EpisodeLinks.Book,
         save: @escaping (EpisodeLinks.Book) -> Void, show: @escaping (Link, Number) -> Void) {
        _review = State(initialValue: .init(catalog, season: season))
        self.source = source
        self.book = book
        self.save = save
        self.show = show
    }

    private var catalog: EpisodeLinks.Catalogue { review.catalog }
    private var links: [Link] { book.links(for: catalog) }
    private var provider: String { String(localized: "Provider") }
    private var sideLabel: String { review.side == .provider ? provider : review.order.label }
    private func numbers(_ values: [Number]) -> String { values.map(\.label).joined(separator: ", ") }
    private func summary(_ link: Link) -> String {
        provider + " " + numbers(link.provider) + " ↔ " + link.order.label + " " + numbers(link.alternate)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text(verbatim: source + " · " + String(catalog.source.prefix(8)).uppercased())
                    .font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
                Text("Links stay on this device for this profile. They only change how you find episodes. Playback order and watched status stay the same.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                if let status {
                    Text(status).font(Theme.Typography.label).accessibilityFocused($announced)
                }
                if !review.editing && !links.isEmpty {
                    FlowLayout(spacing: Theme.Space.xs, constrainOversizedItems: true) {
                        Button(saved ? String(localized: "Browse episodes") : String(localized: "Saved links")) {
                            saved.toggle()
                            status = nil
                        }
                        .buttonStyle(ChipButtonStyle(selected: saved))
                        if saved {
                            Button("Reset series links", role: .destructive) { pending = .reset }
                                .buttonStyle(ChipButtonStyle())
                        }
                    }
                }
                if saved { savedLinks } else { browser }
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.bottom, Theme.Space.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(Theme.Palette.textPrimary)
        .confirmationDialog("Review episode links", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), titleVisibility: .visible, presenting: pending) { change in
            switch change {
            case .add: Button("Save link") { commit(change) }
            case .remove: Button("Remove link", role: .destructive) { commit(change) }
            case .reset: Button("Reset series links", role: .destructive) { commit(change) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { change in
            switch change {
            case .add(let link), .remove(let link): Text(verbatim: summary(link))
            case .reset: Text("Clear every saved number link for this series and profile on this device?")
            }
        }
        #if os(tvOS)
        .onExitCommand {
            if review.editing { review.cancel() }
            else if saved { saved = false }
            else { dismiss() }
        }
        #endif
    }

    private func commit(_ change: Change) {
        var next = book
        switch change {
        case .add(let link):
            guard review.proposal == link, next.insert(link, in: catalog) else { return }
            review.cancel()
            status = String(localized: "Link saved.")
        case .remove(let link):
            guard next.remove(link) else { return }
            status = String(localized: "Link removed.")
        case .reset:
            next.reset(series: catalog.series)
            status = String(localized: "Series links cleared.")
        }
        if next.links(for: catalog).isEmpty { saved = false }
        save(next)
        announced = true
    }

    @ViewBuilder private var savedLinks: some View {
        LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
            ForEach(links, id: \.self) { link in
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(verbatim: summary(link)).font(Theme.Typography.cardTitle).monospacedDigit()
                    if link.current(in: catalog) {
                        destinations(link)
                    } else {
                        Text("The catalogue changed. Remove this link before choosing new numbers.")
                            .foregroundStyle(Theme.Palette.textSecondary)
                        Text(verbatim: provider + " · " + String(link.source.prefix(8)).uppercased())
                            .font(Theme.Typography.label)
                    }
                    Button("Remove link", role: .destructive) { pending = .remove(link) }
                        .buttonStyle(ChipButtonStyle())
                        .accessibilityLabel(Text("Remove link \(summary(link))"))
                }
                Divider()
            }
        }
    }

    @ViewBuilder private var browser: some View {
        if review.hasEvidence {
            if !review.editing {
                FlowLayout(spacing: Theme.Space.xs, constrainOversizedItems: true) {
                    ForEach(EpisodeLinks.Order.allCases, id: \.self) { order in
                        if !catalog.rows(order).isEmpty {
                            Button(order.label) { review.select(order); status = nil }
                                .buttonStyle(ChipButtonStyle(selected: order == review.order))
                                .accessibilityAddTraits(order == review.order ? .isSelected : [])
                        }
                    }
                }
            }
            Text("\(catalog.provider.count) provider episodes · \(catalog.rows(review.order).count) in \(review.order.label) order")
                .font(Theme.Typography.label).monospacedDigit()
            if review.editing { editor } else { inspection }
            Divider()
            Text(review.editing ? String(localized: "Choose episodes from both lists") : String(localized: "Find by number"))
                .font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
            FlowLayout(spacing: Theme.Space.xs, constrainOversizedItems: true) {
                ForEach([EpisodeLinks.Side.provider, .alternate], id: \.self) { side in
                    Button(side == .provider ? provider : review.order.label) { review.browse(side) }
                        .buttonStyle(ChipButtonStyle(selected: side == review.side))
                        .accessibilityAddTraits(side == review.side ? .isSelected : [])
                }
            }
        } else {
            Text("This provider hasn’t supplied a verified aired, DVD or absolute order. The original numbers are shown below.")
                .font(Theme.Typography.body)
        }
        if review.rows.count > 8 { pager }
        tiles
    }

    @ViewBuilder private var inspection: some View {
        if let current = review.highlighted {
            let link = book.match(review.order, side: review.side, number: current.number, in: catalog)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(verbatim: sideLabel + " " + current.number.label)
                    .font(Theme.Typography.cardTitle).monospacedDigit().accessibilityAddTraits(.isHeader)
                if let link {
                    Text(verbatim: summary(link)).monospacedDigit()
                    destinations(link)
                } else if let declared = catalog.declared(review.order, side: review.side, number: current.number) {
                    let other = review.side == .provider ? review.order.label : provider
                    Text("The provider also lists this record as \(other) \(declared.label). Review it before linking.")
                } else if current.available {
                    Text("No verified link for this number.").foregroundStyle(Theme.Palette.textSecondary)
                } else {
                    Text("Unavailable").foregroundStyle(Theme.Palette.textSecondary)
                }
                FlowLayout(spacing: Theme.Space.xs, constrainOversizedItems: true) {
                    Button("Earlier") { review.move(-1); status = nil }
                        .buttonStyle(ChipButtonStyle()).disabled(review.position == 0)
                    Button("Later") { review.move(1); status = nil }
                        .buttonStyle(ChipButtonStyle()).disabled(review.position + 1 >= review.rows.count)
                    if let link {
                        Button("Remove link", role: .destructive) { pending = .remove(link) }
                            .buttonStyle(ChipButtonStyle())
                    } else if current.available {
                        Button("Link episodes") {
                            review.start()
                            review.toggle(current.number)
                            review.browse(review.side == .provider ? .alternate : .provider)
                            status = nil
                        }
                        .buttonStyle(ChipButtonStyle())
                    }
                }
            }
        }
    }

    private func destinations(_ link: Link) -> some View {
        FlowLayout(spacing: Theme.Space.xs, constrainOversizedItems: true) {
            ForEach(link.provider, id: \.self) { number in
                Button("Show \(number.label)") { show(link, number) }
                    .buttonStyle(ChipButtonStyle())
                    .accessibilityHint("Shows this episode in the episode list.")
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("Choose the same episode in each list. For a split or combined episode, select all parts on one side.")
            let left = review.choices(.provider), right = review.choices(.alternate)
            Text(verbatim: provider + " · " + (left.isEmpty ? "—" : numbers(left))).monospacedDigit()
            Text(verbatim: review.order.label + " · " + (right.isEmpty ? "—" : numbers(right))).monospacedDigit()
            let candidate = review.proposal
            let available = candidate.map { book.canInsert($0, in: catalog) } == true
            if !left.isEmpty && !right.isEmpty && !available {
                if candidate == nil {
                    Text("Choose matching records. Only one list may have multiple parts.")
                } else {
                    Text("A selected number already has a link. Remove its saved link first.")
                }
            }
            FlowLayout(spacing: Theme.Space.xs, constrainOversizedItems: true) {
                Button("Review link") { if let candidate { pending = .add(candidate) } }
                    .buttonStyle(ChipButtonStyle(selected: available)).disabled(!available)
                Button("Cancel") { review.cancel() }.buttonStyle(ChipButtonStyle())
            }
        }
        .font(Theme.Typography.body)
    }

    private var tiles: some View {
        let checked = review.choices(review.side)
        #if os(tvOS)
        let minimum: CGFloat = 280
        #else
        let minimum: CGFloat = 124
        #endif
        return LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: Theme.Space.sm)],
                         alignment: .leading, spacing: Theme.Space.sm) {
            ForEach(review.page, id: \.self) { index in
                let row = review.rows[index]
                let selected = review.editing ? checked.contains(row.number) : review.position == index
                let link = book.match(review.order, side: review.side, number: row.number, in: catalog)
                let note = note(for: row, link: link)
                Button {
                    if review.editing { review.toggle(row.number) }
                    else { review.locate(index) }
                    status = nil
                } label: {
                    VStack(spacing: Theme.Space.xs) {
                        HStack(spacing: 4) {
                            if selected { Image(systemName: "checkmark.circle.fill") }
                            Text(row.number.label).font(Theme.Typography.cardTitle).monospacedDigit()
                        }
                        Text(note).font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textSecondary)
                    }
                    .padding(Theme.Space.xs)
                    .frame(maxWidth: .infinity, minHeight: 66)
                    .background(selected ? Theme.Palette.accentSoft : Theme.Palette.surface2,
                                in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
                }
                .vortxCardButton(radius: Theme.Radius.chip)
                .focused($tileFocus, equals: index)
                .disabled(review.editing && !row.available)
                .accessibilityLabel(Text(verbatim: sideLabel + " " + row.number.label + ", " + note))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    private func note(for row: EpisodeLinks.Record, link: Link?) -> String {
        guard row.available else { return String(localized: "Unavailable") }
        let other = review.side == .provider ? review.order.label : provider
        guard let link else {
            if review.editing, let declared = catalog.declared(review.order, side: review.side, number: row.number) {
                return String(localized: "Listed as \(other) \(declared.label)")
            }
            return String(localized: "Not linked")
        }
        return other + " " + numbers(review.side == .provider ? link.alternate : link.provider)
    }

    private func range(_ first: Int) -> String {
        let last = min(first + 7, review.rows.count - 1)
        let from = review.rows[first].number.label
        return first == last ? from : from + " – " + review.rows[last].number.label
    }

    private var pager: some View {
        FlowLayout(spacing: Theme.Space.xs, constrainOversizedItems: true) {
            Button {
                review.locate(review.page.lowerBound - 8)
                tileFocus = review.position
            } label: { Image(systemName: "chevron.backward").frame(width: 44, height: 44) }
                .vortxChipButton().disabled(review.page.lowerBound == 0).accessibilityLabel("Previous episodes")
            Button(range(review.page.lowerBound)) { choosingRange = true }
                .buttonStyle(ChipButtonStyle()).accessibilityLabel("Episode range")
                .accessibilityValue(Text(range(review.page.lowerBound)))
                .confirmationDialog("Episode range", isPresented: $choosingRange, titleVisibility: .visible) {
                    ForEach(Array(stride(from: 0, to: review.rows.count, by: 8)), id: \.self) { start in
                        Button(range(start)) { review.locate(start); tileFocus = review.position }
                    }
                }
            Button {
                review.locate(review.page.upperBound)
                tileFocus = review.position
            } label: { Image(systemName: "chevron.forward").frame(width: 44, height: 44) }
                .vortxChipButton().disabled(review.page.upperBound == review.rows.count).accessibilityLabel("Next episodes")
        }
    }
}
