import SwiftUI

/// Opening a local detail panel must supersede an unresolved automatic launch, just like
/// the page's advisory and source review actions. The mounting page owns cancellation.
private struct DetailInteractionKey: EnvironmentKey {
    static let defaultValue: @MainActor () -> Void = {}
}

extension EnvironmentValues {
    var detailInteraction: @MainActor () -> Void {
        get { self[DetailInteractionKey.self] }
        set { self[DetailInteractionKey.self] = newValue }
    }
}

extension RecommendationFeedback {
    var detailOptions: DetailPresentation {
        DetailPresentation.read(viewer.flatMap { detailData(for: $0) })
    }
}

/// Only the page that received a season may pass its facts into a pushed episode.
struct DetailSeasonSelection {
    let viewer: RecommendationFeedback.Viewer?
    let request: RatingRequestKey
    let season: Int
    let result: DetailSeason

    @MainActor func facts(for id: String, season: Int) -> DetailSeason {
        guard viewer != nil, viewer == RecommendationFeedback.shared.viewer,
              request == RatingRequestKey(id: id, type: "series"), self.season == season else { return .init() }
        return result
    }
}

private struct DetailPanel<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder var content: () -> Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                Text(title).font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(ChipButtonStyle())
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.md) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, Theme.Space.lg)
            }
        }
        .font(Theme.Typography.body)
        .foregroundStyle(Theme.Palette.textPrimary)
        .padding(.horizontal, Theme.Space.screenInset)
        .padding(.top, Theme.Space.md)
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 680, minHeight: 320, idealHeight: 540)
        #elseif os(tvOS)
        .onExitCommand { dismiss() }
        #endif
        .vortxDialogSurface()
    }
}

struct DetailSynopsisButton: View {
    @Environment(\.detailInteraction) private var beginInteraction
    let synopsis: String?
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @State private var showing = false
    @FocusState private var focused: Bool

    private var label: LocalizedStringKey { feedback.detailOptions.hideSynopsis ? "Show synopsis" : "Full synopsis" }

    var body: some View {
        if let synopsis, !synopsis.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button { beginInteraction(); showing = true } label: {
                Label(label, systemImage: "text.alignleft")
            }
            .buttonStyle(ChipButtonStyle())
            .focused($focused)
            .sheet(isPresented: $showing, onDismiss: { focused = true }) {
                DetailPanel(title: "Full synopsis") {
                    let parts = DetailPresentation.paragraphs(AddonDisplayText.fullSynopsis(synopsis))
                        .map(AddonDisplayText.isolate)
                    #if os(tvOS)
                    // Each focus stop fits a remote scroll step, including a long single paragraph.
                    ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                        Text(verbatim: part).lineSpacing(3).fixedSize(horizontal: false, vertical: true).focusable()
                    }
                    #else
                    Text(verbatim: parts.joined()).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                    #endif
                }
            }
            .onValueChange(of: feedback.viewer) { _ in showing = false }
            .onValueChange(of: feedback.detailOptions.hideSynopsis) { _ in showing = false }
            .onValueChange(of: synopsis) { _ in showing = false }
        }
    }
}

extension DetailPresentation.Section {
    var label: String {
        switch self {
        case .cast: String(localized: "Cast & Crew")
        case .providers: String(localized: "Where to Watch")
        case .collection: String(localized: "Collection")
        case .relations: String(localized: "Related Titles")
        case .extras: String(localized: "Extras")
        case .related: String(localized: "More Like This")
        }
    }
}

struct DetailOptionsButton: View {
    @Environment(\.detailInteraction) private var beginInteraction
    var offersOriginal = false
    var showsOrder = true
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @State private var showing = false
    @State private var failed = false
    @FocusState private var focused: Bool

    var body: some View {
        if let viewer = feedback.viewer {
            Button { beginInteraction(); failed = false; showing = true } label: {
                Label("Detail settings", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(ChipButtonStyle())
            .focused($focused)
            .sheet(isPresented: $showing, onDismiss: { focused = true }) {
                if viewer == feedback.viewer {
                    DetailPanel(title: "Detail settings") {
                        Text("Applies to this profile on this device. Playback settings stay the same.")
                            .foregroundStyle(Theme.Palette.textSecondary)
                        Toggle("Hide synopses", isOn: option(\.hideSynopsis, viewer))
                        Toggle("Hide cast and guest stars", isOn: option(\.hideCast, viewer))
                        if offersOriginal || feedback.detailOptions.preferOriginalArtwork {
                            Toggle("Prefer original-language logos", isOn: option(\.preferOriginalArtwork, viewer))
                        }
                        if showsOrder { order(viewer) }
                        if failed { Text("Couldn’t save detail settings. Try again.") }
                    }
                }
            }
            .onValueChange(of: feedback.viewer) { _ in showing = false }
        }
    }

    private func order(_ viewer: RecommendationFeedback.Viewer) -> some View {
        let sections = feedback.detailOptions.order
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Section order").font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
            ForEach(sections, id: \.self) { section in
                HStack {
                    Text(verbatim: section.label).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    ForEach([-1, 1], id: \.self) { direction in
                        Button { update(viewer) { $0.move(section, by: direction) } } label: {
                            Image(systemName: direction == -1 ? "arrow.up" : "arrow.down").frame(minWidth: 30, minHeight: 30)
                        }
                        .accessibilityLabel(direction == -1 ? Text("Move \(section.label) up") : Text("Move \(section.label) down"))
                        .disabled((direction == -1 ? sections.first : sections.last) == section)
                        .buttonStyle(ChipButtonStyle())
                    }
                }
            }
            Button("Reset section order") { update(viewer) { $0.order = DetailPresentation.Section.allCases } }
                .buttonStyle(ChipButtonStyle())
        }
    }

    private func option(_ key: WritableKeyPath<DetailPresentation, Bool>,
                        _ viewer: RecommendationFeedback.Viewer) -> Binding<Bool> {
        Binding(get: { feedback.detailOptions[keyPath: key] },
                set: { value in update(viewer) { $0[keyPath: key] = value } })
    }

    private func update(_ viewer: RecommendationFeedback.Viewer, change: (inout DetailPresentation) -> Void) {
        guard viewer == feedback.viewer else { showing = false; return }
        var value = feedback.detailOptions
        change(&value)
        guard let data = try? JSONEncoder().encode(value) else { failed = true; return }
        failed = !feedback.saveDetailData(data, for: viewer)
    }
}

struct DetailMoneyRow: View {
    let amounts: CoreMetaItem.BoxOffice

    var body: some View {
        FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
            if let budget = amounts.budget { Text("Budget \(amounts.currency) \(budget.formatted())") }
            if let revenue = amounts.revenue { Text("Box office \(amounts.currency) \(revenue.formatted())") }
        }
        .font(Theme.Typography.label)
        .foregroundStyle(Theme.Palette.textSecondary)
    }
}

struct DetailRelatedPages<Item, Content: View>: View {
    @Environment(\.detailInteraction) private var beginInteraction
    let items: [Item]
    @ViewBuilder var content: (ArraySlice<Item>) -> Content
    @State private var index = 0

    var body: some View {
        let page = DetailPresentation.page(index, count: items.count)
        let current = page.lowerBound / 20
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if items.count > 20 {
                FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                    Button { beginInteraction(); index = current - 1 } label: { Label("Previous", systemImage: "chevron.left") }
                        .disabled(page.lowerBound == 0)
                    Text("\(page.lowerBound + 1)–\(page.upperBound) of \(items.count)").monospacedDigit()
                    Button { beginInteraction(); index = current + 1 } label: { Label("Next", systemImage: "chevron.right") }
                        .disabled(page.upperBound == items.count)
                }
                .font(Theme.Typography.label)
                .buttonStyle(ChipButtonStyle())
                .padding(.horizontal, Theme.Space.screenInset)
            }
            content(items[page]).id(current)
        }
    }
}

/// One full, untruncated list for the cast rail or the episode's guests. Only verified IDs
/// enter Person. Guest links return through the page's normal chart focus route.
struct DetailCreditsButton: View {
    @Environment(\.detailInteraction) private var beginInteraction
    let rows: [DetailSeason.Appearance]
    var guests = false
    var jump: ((EpisodeChartJump) -> Void)?
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @EnvironmentObject private var profiles: ProfileStore
    @VisibleCore private var core
    @State private var showing = false
    @State private var selection: EpisodeChartJump?
    @FocusState private var focused: Bool

    private var label: LocalizedStringKey { guests ? "Guest stars" : "All roles" }

    var body: some View {
        if !rows.isEmpty, !feedback.detailOptions.hideCast {
            Button { beginInteraction(); selection = nil; showing = true } label: {
                Label(label, systemImage: "person.2")
            }
            .buttonStyle(ChipButtonStyle())
            .focused($focused)
            .sheet(isPresented: $showing, onDismiss: finish) {
                NavigationStack {
                    DetailPanel(title: label) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            let member = row.member
                            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                                if member.id > 0, let viewer = feedback.viewer {
                                    NavigationLink {
                                        if viewer == feedback.viewer && !feedback.detailOptions.hideCast {
                                            PersonView(personID: member.id, name: member.name, profileURL: member.profileURL)
                                                #if os(macOS)
                                                .macBackAffordance()
                                                #endif
                                        }
                                    } label: {
                                        Label { Text(verbatim: member.name.addonDisplayText) } icon: { Image(systemName: "person.crop.circle") }
                                    }
                                    .buttonStyle(ChipButtonStyle())
                                } else {
                                    Text(verbatim: member.name.addonDisplayText).font(Theme.Typography.cardTitle)
                                        #if os(tvOS)
                                        .focusable()
                                        #endif
                                }
                                if !member.roleNames.isEmpty {
                                    let roles = member.roleNames.map(\.addonDisplayText).joined(separator: " · ")
                                    #if os(tvOS)
                                    ForEach(Array(DetailPresentation.paragraphs(roles.withoutDisplayIsolates).enumerated()), id: \.offset) { _, part in
                                        Text(verbatim: AddonDisplayText.isolate(part)).fixedSize(horizontal: false, vertical: true)
                                            .foregroundStyle(Theme.Palette.textSecondary).focusable()
                                    }
                                    #else
                                    Text(verbatim: roles).fixedSize(horizontal: false, vertical: true)
                                        .foregroundStyle(Theme.Palette.textSecondary)
                                    #endif
                                }
                                if jump != nil {
                                    FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                                        ForEach(row.targets, id: \.videoID) { target in
                                            Button("S\(target.season) · E\(target.episode)") { select(target) }
                                                .buttonStyle(ChipButtonStyle())
                                                .accessibilityLabel("Season \(target.season), episode \(target.episode)")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .vortxDialogSurface()
            }
            .onValueChange(of: feedback.viewer) { _ in selection = nil; showing = false }
            .onValueChange(of: rows) { _ in selection = nil; showing = false }
            .onValueChange(of: feedback.detailOptions.hideCast) { _ in selection = nil; showing = false }
        }
    }

    private func select(_ target: EpisodeChart.Target) {
        guard !feedback.detailOptions.hideCast, feedback.viewer != nil,
              let access = RandomPickUIAccess.capture(profiles: profiles, core: core) else { showing = false; return }
        selection = EpisodeChartJump(target: target, access: access)
        showing = false
    }

    private func finish() {
        guard let selection, rows.contains(where: { $0.targets.contains(selection.target) }),
              !feedback.detailOptions.hideCast, feedback.viewer != nil else { focused = true; return }
        self.selection = nil
        jump?(selection)
    }
}

struct DetailGuestButton: View {
    let item: CoreMetaItem
    let season: Int
    let source: DetailSeasonSelection?
    let watched: Set<String>
    var revealed: Set<String> = []
    let hidden: Set<String>
    let spoilerSafe: Bool
    let jump: (EpisodeChartJump) -> Void
    @ObservedObject private var feedback = RecommendationFeedback.shared

    var body: some View {
        if feedback.viewer != nil, !feedback.detailOptions.hideCast {
            let details = source?.facts(for: item.id, season: season) ?? .init()
            let rows = details.rows(for: item, season: season, watched: watched, revealed: revealed,
                                    hidden: hidden, spoilerSafe: spoilerSafe)
            DetailCreditsButton(rows: rows, guests: true, jump: jump)
        }
    }
}

/// A row was already revealed before its manual navigation. Direct entries, a recovered
/// source list and a later binge episode have no such proof, so they retain the normal veil.
@MainActor struct DetailEpisodeReveal {
    let subject: DetailPresentation.Reveal
    let target: PlaybackMutationTarget

    init(item: CoreMetaItem, video: CoreVideo) {
        subject = .init(title: item.id, video: video, profile: ProfileStore.shared.activeID)
        target = .capture(core: .shared)
    }

    static func hidden(item: CoreMetaItem, video: CoreVideo, row: Self?, revealed: Self?) -> Bool {
        guard item.type == "series" else { return false }
        for proof in [row, revealed].compactMap({ $0 }) {
            if proof.subject.matches(title: item.id, video: video, profile: ProfileStore.shared.activeID),
               proof.target.stillOwnsCurrentContext(core: .shared) { return false }
        }
        return EpisodeEndPreferences.conceal(video.id, series: item.id, viewer: .capture(core: .shared), core: .shared)
    }
}

struct DetailEpisodeInformation: View {
    @Environment(\.detailInteraction) private var beginInteraction
    let item: CoreMetaItem
    let video: CoreVideo
    let source: DetailSeasonSelection?
    let hidden: Bool
    let reveal: () -> Void
    @ObservedObject private var feedback = RecommendationFeedback.shared

    var body: some View {
        if hidden {
            Button { beginInteraction(); reveal() } label: {
                Label("Reveal episode details", systemImage: "eye")
            }
            .buttonStyle(ChipButtonStyle())
            .accessibilityHint("Shows this episode’s title and artwork. Your cast and text settings still apply.")
        } else {
            information
        }
    }

    private var information: some View {
        let options = feedback.detailOptions
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if item.showDetailCredits, video.permitsDetailPreview,
               item.type == "series", !item.indicatesLive, let videos = item.videos,
               let season = video.season, let number = video.episode, video.advisoryScope.allows(item.id),
               EpisodeChart.Target(title: item.id, videoID: video.id, season: season, episode: number)
                   .isCurrent(title: item.id, videos: videos) {
                let facts = source?.facts(for: item.id, season: season) ?? .init()
                if let score = facts.scores[number] {
                    FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                        Text("Episode ratings")
                        ForEach(Array(RatingsFormat.tokens(score.ratings).enumerated()), id: \.offset) { _, token in
                            Text(verbatim: token.label + " " + token.value)
                        }
                    }
                    .font(Theme.Typography.label)
                }
                if !options.hideCast, feedback.viewer != nil {
                    let cast = facts.cast(in: item, episode: number, id: video.id)
                    DetailCreditsButton(rows: cast.map { .init(member: $0, targets: []) }, guests: true)
                }
            }
            #if !os(tvOS)
            if !options.hideSynopsis, let overview = video.overview, !overview.isEmpty {
                Text(verbatim: overview.addonDisplayParagraph).lineLimit(3).font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .frame(maxWidth: Theme.Space.readableColumn, alignment: .leading)
            }
            #endif
            FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                DetailSynopsisButton(synopsis: video.overview)
                DetailOptionsButton(showsOrder: false)
            }
        }
        .id(video.id)
    }
}
