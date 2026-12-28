import SwiftUI

/// A chart selection only moves focus on the original Detail page. Nothing in this
/// route resolves a stream or carries a play intent.
struct EpisodeChartJump: Identifiable {
    let id = UUID()
    let target: EpisodeChart.Target
    let access: RandomPickUIAccess
    var additionalValidation: (@MainActor () -> Bool)? = nil

    @MainActor
    func isCurrent(core: CoreBridge, profiles: ProfileStore, offer: TraktNextEpisodeOffer?) -> Bool {
        guard additionalValidation?() != false, access.isNavigationCurrent(profiles: profiles, core: core), !core.playerActive,
              let details = core.metaDetails, let meta = details.meta, meta.type == "series",
              meta.behaviorHints?.hasScheduledVideos != true, let videos = meta.videos,
              target.isCurrent(title: meta.id, videos: videos) else { return false }
        if let offer { return offer.matchingVideo(details: details)?.id == target.videoID }
        return true
    }
}

struct EpisodeChartControl: View {
    let title: String
    let viewer: String
    let videos: [CoreVideo]
    let watched: () -> Set<String>?
    let scores: EpisodeChart.Scores
    let offer: TraktNextEpisodeOffer?
    let begin: () -> Void
    let jump: (EpisodeChartJump) -> Void

    private struct Session: Identifiable {
        let id = UUID()
        let scope: EpisodeChart.Scope
        let access: RandomPickUIAccess
    }

    @VisibleCore private var core
    @EnvironmentObject private var profiles: ProfileStore
    @AppStorage("vortx.detail.spoilerSafe") private var spoilerSafe = true
    @State private var session: Session?
    @State private var selection: EpisodeChartJump?
    @State private var unavailable = false
    @FocusState private var focused: Bool

    private var scope: EpisodeChart.Scope { .init(title: title, viewer: viewer) }

    private func current(_ item: Session) -> Bool {
        guard !core.playerActive, item.scope == scope,
              item.access.isNavigationCurrent(profiles: profiles, core: core),
              let details = core.metaDetails, let meta = details.meta,
              meta.id == title, meta.type == "series", meta.videos == videos,
              meta.behaviorHints?.hasScheduledVideos != true else { return false }
        return offer == nil || offer?.matchingVideo(details: details) != nil
    }

    private func open() {
        selection = nil
        guard let access = RandomPickUIAccess.capture(profiles: profiles, core: core) else {
            unavailable = true
            return
        }
        let item = Session(scope: scope, access: access)
        guard current(item) else { unavailable = true; return }
        begin()
        session = item
    }

    private func finish() {
        guard let selection else { focused = true; return }
        self.selection = nil
        guard selection.target.title == title,
              selection.isCurrent(core: core, profiles: profiles, offer: offer) else { return }
        jump(selection)
    }

    var body: some View {
        Button(action: open) {
            Label("Episode chart", systemImage: "chart.bar.xaxis")
        }
        .buttonStyle(ChipButtonStyle())
        .focused($focused)
        .accessibilityHint("Compare ratings and watched episodes by season.")
        .alert("Episode chart unavailable", isPresented: $unavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check the active profile and series, then try again.")
        }
        .sheet(item: $session, onDismiss: finish) { item in
            if current(item) {
                // A locked next-episode handoff admits exactly one coordinate.
                let admitted = offer.map { lock in videos.filter { $0.id == lock.target.videoID } } ?? videos
                EpisodeChartSheet(input: .init(title: title, videos: admitted, watched: watched(),
                                                spoilerSafe: spoilerSafe, ratings: scores.values(in: item.scope))) { target in
                    guard session?.id == item.id, current(item) else { session = nil; return }
                    selection = EpisodeChartJump(target: target, access: item.access)
                    session = nil
                }
                .vortxDialogSurface()
            }
        }
        .onValueChange(of: session.map(current) ?? true) { valid in
            if !valid { selection = nil; session = nil }
        }
    }
}

private struct EpisodeChartSheet: View {
    let input: EpisodeChart.Input
    let select: (EpisodeChart.Target) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var projection: (input: EpisodeChart.Input, rows: [EpisodeChart.Season])?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                Text("Episode chart").font(Theme.Typography.sectionTitle)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(ChipButtonStyle())
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            .padding(.horizontal, Theme.Space.screenInset)
            if let projection, projection.input == input {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                        if projection.rows.isEmpty {
                            Text("No numbered episodes are available yet.")
                        } else {
                            legend
                            ForEach(projection.rows) { row in
                                EpisodeChartRow(row: row, select: select)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Space.screenInset)
                    .padding(.bottom, Theme.Space.lg)
                }
            } else {
                ProgressView("Preparing episode chart…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.top, Theme.Space.md)
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 780, minHeight: 360, idealHeight: 600)
        #elseif os(tvOS)
        .onExitCommand { dismiss() }
        #endif
        .task(id: input) {
            guard let rows = try? await Self.project(input), !Task.isCancelled else { return }
            projection = (input, rows)
        }
    }

    private nonisolated static func project(_ input: EpisodeChart.Input) async throws -> [EpisodeChart.Season] {
        try EpisodeChart.rows(input, now: Date())
    }

    private var legend: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("Only listed episodes appear here. Scores out of 10 come from seasons you visit.")
                .font(Theme.Typography.body)
            FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                Label("Watched", systemImage: "checkmark.circle.fill")
                if input.spoilerSafe { Label("Spoiler hidden", systemImage: "eye.slash") }
                Label("No score", systemImage: "minus")
                Label("Upcoming", systemImage: "calendar")
                Label("Unavailable", systemImage: "exclamationmark.triangle")
            }
            Text("Progress includes undated episodes and excludes upcoming or unavailable episodes.")
                .foregroundStyle(Theme.Palette.textSecondary)
            if input.watched == nil { Text("Watch history is unavailable.") }
        }
        .font(Theme.Typography.label)
    }
}

private struct EpisodeChartRow: View {
    let row: EpisodeChart.Season
    let select: (EpisodeChart.Target) -> Void
    @State private var page = 0
    @State private var picking = false
    #if os(tvOS)
    @FocusState private var statusFocus: Int?
    private let minimum: CGFloat = 132
    #else
    private let minimum: CGFloat = 70
    #endif

    private var heading: String {
        row.id == 0 ? String(localized: "Specials") : String(localized: "Season \(row.id)")
    }

    private var current: Int { max(0, min(page, row.pageCount - 1)) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                Text(heading).font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
                if row.listedCount == 0 {
                    Text("No episodes to count yet")
                } else if let count = row.watchedCount {
                    Text("\(count) of \(row.listedCount) watched").monospacedDigit()
                } else {
                    Text("\(row.listedCount) listed").monospacedDigit()
                }
            }
            .font(Theme.Typography.label)
            if row.listedCount > 0, let count = row.watchedCount {
                GeometryReader { bar in
                    Capsule().fill(Theme.Palette.surface3)
                        .overlay(alignment: .leading) {
                            Capsule().fill(Theme.Palette.accent)
                                .frame(width: bar.size.width * CGFloat(count) / CGFloat(row.listedCount))
                        }
                }
                .frame(height: 5)
                .accessibilityHidden(true)
            }
            if row.pageCount > 1 { pager }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), spacing: Theme.Space.xs)],
                      alignment: .leading, spacing: Theme.Space.xs) {
                ForEach(row.page(current), id: \.number) { cell in
                    if let target = cell.target {
                        Button { select(target) } label: { tile(cell) }
                            .vortxCardButton(radius: Theme.Radius.chip)
                            .accessibilityLabel(description(cell))
                            .accessibilityHint("Shows this episode in the episode list.")
                    } else {
                        tile(cell)
                            #if os(tvOS)
                            .focusable()
                            .focused($statusFocus, equals: cell.number)
                            .overlay {
                                if statusFocus == cell.number {
                                    RoundedRectangle(cornerRadius: Theme.Radius.chip)
                                        .strokeBorder(Theme.Palette.accent, lineWidth: 3)
                                }
                            }
                            #endif
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(description(cell))
                    }
                }
            }
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    private func tile(_ cell: EpisodeChart.Cell) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 3) {
                if cell.watched == true { Image(systemName: "checkmark.circle.fill") }
                Text("E\(cell.number)").lineLimit(1).minimumScaleFactor(0.7)
            }
            .font(Theme.Typography.label)
            Group {
                switch cell.detail {
                case .score(let score): Text(score, format: .number.precision(.fractionLength(1)))
                case .hidden: Image(systemName: "eye.slash")
                case .unrated: Image(systemName: "minus")
                case .upcoming: Image(systemName: "calendar")
                case .unavailable: Image(systemName: "exclamationmark.triangle")
                }
            }
            .font(Theme.Typography.cardTitle)
        }
        .monospacedDigit()
        .padding(.vertical, Theme.Space.xs)
        .frame(maxWidth: .infinity, minHeight: 54)
        .background(cell.watched == true ? Theme.Palette.accentSoft : Theme.Palette.surface2,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
    }

    private func description(_ cell: EpisodeChart.Cell) -> Text {
        var parts = [heading, String(localized: "Episode \(cell.number)")]
        if let watched = cell.watched {
            parts.append(watched ? String(localized: "Watched") : String(localized: "Unwatched"))
        }
        if cell.undated { parts.append(String(localized: "Air date unknown")) }
        switch cell.detail {
        case .score(let score):
            let value = score.formatted(.number.precision(.fractionLength(1)))
            parts.append(String(localized: "\(value) out of 10"))
        case .hidden: parts.append(String(localized: "Spoiler hidden"))
        case .unrated: parts.append(String(localized: "No score"))
        case .upcoming: parts.append(String(localized: "Upcoming"))
        case .unavailable: parts.append(String(localized: "Unavailable"))
        }
        return Text(verbatim: parts.joined(separator: ", "))
    }

    private func rangeTitle(_ index: Int) -> String {
        let slice = row.page(index)
        guard let first = slice.first, let last = slice.last else { return "" }
        if first.number == last.number { return String(localized: "Episode \(first.number)") }
        return String(localized: "E\(first.number)–\(last.number)")
    }

    private var pager: some View {
        HStack(spacing: Theme.Space.xs) {
            Button { page = current - 1 } label: {
                Image(systemName: "chevron.backward").frame(width: 44, height: 44)
            }
            .vortxChipButton()
            .disabled(current == 0)
            .accessibilityLabel("Previous episodes")
            Button { picking = true } label: {
                Label(rangeTitle(current), systemImage: "number").monospacedDigit().lineLimit(1)
            }
            .buttonStyle(ChipButtonStyle())
            .accessibilityLabel("Episode range")
            .accessibilityValue(Text(rangeTitle(current)))
            .confirmationDialog("Episode range", isPresented: $picking, titleVisibility: .visible) {
                ForEach(0..<row.pageCount, id: \.self) { index in
                    Button(rangeTitle(index)) { page = index }
                }
            }
            Button { page = current + 1 } label: {
                Image(systemName: "chevron.forward").frame(width: 44, height: 44)
            }
            .vortxChipButton()
            .disabled(current == row.pageCount - 1)
            .accessibilityLabel("Next episodes")
        }
    }
}
