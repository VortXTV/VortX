import SwiftUI

#if os(tvOS)
struct WatchStatsLink: View {
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var sync = VortXSyncManager.shared

    var body: some View {
        if let visit = WatchStatsModel.Visit.current {
            NavigationLink { WatchHistoryScreen(visit: visit) } label: {
                Label("Watch Stats", systemImage: "chart.bar.xaxis")
            }
            .buttonStyle(ChipButtonStyle())
        }
    }
}
#endif

/// A history publication retires the entire presentation, including search text,
/// focused title and page. This works even when the optional Home rail is off.
struct WatchHistoryScreen: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var sync = VortXSyncManager.shared
    @StateObject private var session: WatchStatsSession
    @State private var showLive = false
    @ObservedObject private var storage = LiveWatchDeviceStorage.shared
    @AppStorage(TabBarPrefs.hideLive) private var hideLive = false

    init(visit: WatchStatsModel.Visit) {
        _session = StateObject(wrappedValue: WatchStatsSession(visit: visit))
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    #if !os(iOS)
                    Text("Watch Stats").font(Theme.Typography.screenTitle).accessibilityAddTraits(.isHeader)
                    #endif
                    if phase == .active && session.visit.isCurrent {
                        let liveAvailable = !hideLive || LiveWatchTimeStore(session.visit)?.hasData == true
                        if liveAvailable {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: Theme.Space.sm) { sources }.fixedSize(horizontal: true, vertical: false)
                                VStack(alignment: .leading, spacing: Theme.Space.sm) { sources }
                            }
                        }
                        if showLive && liveAvailable {
                            LiveWatchStatsPanel(visit: session.visit)
                        } else if let history = session.current {
                            if let latest = history.rows.first {
                                WatchHistoryPanel(history: history, latest: latest.day, proxy: proxy)
                                    .id(session.revision)
                            } else {
                                Label("No dated history yet", systemImage: "calendar")
                                Text("Only saved marks and progress with a valid date appear here.")
                                    .foregroundStyle(Theme.Palette.textSecondary)
                            }
                        } else if session.failed {
                            Text("Couldn’t load this profile’s history.")
                            Button("Try Again", action: session.retire).buttonStyle(ChipButtonStyle())
                        } else {
                            ProgressView("Loading history…")
                        }
                    } else if phase == .active {
                        Text("Reopen Watch Stats from the active adult profile.")
                    }
                    #if os(tvOS)
                    Button("Back") { dismiss() }.buttonStyle(ChipButtonStyle())
                    #endif
                }
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                #if os(tvOS)
                .frame(maxWidth: 1280, alignment: .leading)
                .padding(.vertical, Theme.Space.xl)
                #else
                .frame(maxWidth: Theme.Space.readableColumn, alignment: .leading)
                .padding(.vertical, Theme.Space.md)
                #if os(macOS)
                .padding(.top, Theme.Space.xl)
                #endif
                #endif
                .padding(.horizontal, Theme.Space.md)
                .frame(maxWidth: .infinity)
                .privacySensitive()
            }
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onReceive(CoreBridge.shared.homeProfilePublished) { _ in
            if !session.visit.isCurrent || session.failed { session.retire() }
        }
        .onReceive(NotificationCenter.default.publisher(for: LegacyWatchOwnership.sessionDidChange)) { _ in
            if !session.visit.isCurrent { session.retire() }
        }
        .onValueChange(of: phase) { _ in session.retire() }
        .onValueChange(of: session.visit.isCurrent) { _ in session.retire() }
        .onDisappear { session.retire() }
        .task(id: session.revision) {
            if phase == .active { await session.load() }
        }
    }

    @ViewBuilder private var sources: some View {
        Button { showLive = false } label: { Label("On demand", systemImage: "play.rectangle") }
            .buttonStyle(ChipButtonStyle(selected: !showLive))
            .accessibilityAddTraits(showLive ? [] : .isSelected)
        Button { showLive = true } label: { Label("Live TV", systemImage: "antenna.radiowaves.left.and.right") }
            .buttonStyle(ChipButtonStyle(selected: showLive))
            .accessibilityAddTraits(showLive ? .isSelected : [])
    }
}

private struct WatchHistoryPanel: View {
    typealias History = WatchHistoryCalendar
    private enum Mode { case calendar, titles, summary }
    private enum Anchor: Hashable { case top, records, row(Int), allTitles, search, day(Int) }
    private struct Query: Equatable {
        let text: String
        let title: History.Title?
        let locale: Locale
    }

    let history: History
    let proxy: ScrollViewProxy
    @Environment(\.locale) private var locale
    @State private var mode: Mode = .calendar
    @State private var selectedDay: Int
    @State private var yearly = false
    @State private var selectedTitle: Int?
    @State private var search = ""
    @State private var matches: (query: Query, rows: [Int])?
    @State private var page = 0
    @State private var jump: Anchor?
    @FocusState private var focus: Anchor?

    init(history: History, latest: Int, proxy: ScrollViewProxy) {
        self.history = history
        self.proxy = proxy
        _selectedDay = State(initialValue: latest)
    }

    private var month: History.Month { .init(day: selectedDay) }
    private var clock: Calendar {
        var value = WatchStats.calendar
        value.locale = locale
        return value
    }

    private func date(_ day: Int, monthOnly: Bool = false) -> String {
        var style = Date.FormatStyle(locale: locale, calendar: clock, timeZone: clock.timeZone).month(.wide)
        if !monthOnly { style = style.day().year() }
        return History.Month.date(day).formatted(style)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Theme.Space.xs) { modes }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: Theme.Space.xs) { modes }
            }
            .id(Anchor.top)
            Text("Each item shows its latest saved mark or progress in UTC. Marks can be manual or imported. Watch time and individual sessions are unavailable.")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            switch mode {
            case .calendar: calendarPanel
            case .titles: titlePanel
            case .summary: summaryPanel
            }
        }
        .task(id: jump) {
            guard let jump else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            if case .row = jump {
                proxy.scrollTo(Anchor.records, anchor: .top)
            } else {
                proxy.scrollTo(Anchor.top, anchor: .top)
            }
            focus = jump
            self.jump = nil
        }
    }

    @ViewBuilder private var modes: some View {
        modeButton(.calendar, "Calendar", "calendar")
        modeButton(.titles, "Titles", "magnifyingglass")
        modeButton(.summary, "Overview", "chart.bar")
    }

    private func modeButton(_ choice: Mode, _ name: LocalizedStringKey, _ icon: String) -> some View {
        Button {
            if mode != choice { page = 0; mode = choice }
        } label: {
            Label(name, systemImage: icon)
        }
        .buttonStyle(ChipButtonStyle(selected: mode == choice))
        .accessibilityAddTraits(mode == choice ? .isSelected : [])
    }

    private var yearControl: some View {
        let year = month.year
        let previous = history.years.first { $0 < year }.flatMap { history.latestDay[$0] }
        let next = history.years.last { $0 > year }.flatMap { history.latestDay[$0] }
        return navigation(String(year), previous: previous, next: next,
                          back: "Previous year with history", forward: "Next year with history")
    }

    private func navigation(_ text: String, previous: Int?, next: Int?,
                            back: LocalizedStringKey, forward: LocalizedStringKey) -> some View {
        HStack {
            arrow("chevron.backward", back, destination: previous)
            Spacer()
            Text(text).font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
            Spacer()
            arrow("chevron.forward", forward, destination: next)
        }
    }

    private func arrow(_ icon: String, _ label: LocalizedStringKey, destination: Int?) -> some View {
        Button {
            if let destination { selectedDay = destination; page = 0 }
        } label: {
            Image(systemName: icon).frame(minWidth: 24, minHeight: 28)
        }
        .buttonStyle(ChipButtonStyle())
        .accessibilityLabel(Text(label))
        .disabled(destination == nil)
        .opacity(destination == nil ? 0.4 : 1)
    }

    private func adjacent(_ offset: Int) -> Int? {
        let candidate = month.offset(offset)
        guard let oldest = history.rows.last?.day, let latest = history.rows.first?.day,
              candidate.days.upperBound > oldest, candidate.days.lowerBound <= latest else { return nil }
        return candidate.days.last { !history.range(on: $0).isEmpty } ?? candidate.days.lowerBound
    }

    private var calendarPanel: some View {
        let month = self.month
        let first = clock.firstWeekday
        let symbols = clock.veryShortStandaloneWeekdaySymbols
        let range = history.range(on: selectedDay)
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            yearControl
            navigation(date(selectedDay, monthOnly: true), previous: adjacent(-1), next: adjacent(1),
                       back: "Previous month", forward: "Next month")
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 7), spacing: 4) {
                ForEach(0..<7, id: \.self) { i in
                    Text(symbols[(first - 1 + i) % 7]).font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textSecondary).accessibilityHidden(true)
                }
                ForEach(0..<month.leadingSpaces(firstWeekday: first), id: \.self) { _ in
                    Color.clear.frame(height: 1).accessibilityHidden(true)
                }
                ForEach(month.days, id: \.self) { day in
                    dayButton(day, number: day - month.days.lowerBound + 1)
                }
            }
            Text(date(selectedDay)).font(Theme.Typography.sectionTitle)
                .accessibilityAddTraits(.isHeader).id(Anchor.records)
            if range.isEmpty {
                Text("No records on this day.").foregroundStyle(Theme.Palette.textSecondary)
            } else {
                let counts = history.breakdown(on: selectedDay)
                Text("Marked as watched · \(counts.marks)    Saved progress · \(counts.progress)")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                resultList(range)
            }
        }
    }

    private func dayButton(_ day: Int, number: Int) -> some View {
        let count = history.range(on: day).count
        let selected = day == selectedDay
        return Button {
            selectedDay = day
            page = 0
            if let row = history.range(on: day).first { jump = .row(row) }
        } label: {
            VStack(spacing: 1) {
                Text(number.formatted()).font(Theme.Typography.cardTitle.monospacedDigit())
                Text(count > 0 ? count.formatted() : " ")
                    .font(Theme.Typography.label.monospacedDigit())
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
            .lineLimit(1).minimumScaleFactor(0.5)
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.vertical, 3)
            .background(count > 0 ? Theme.Palette.surface2 : Color.clear, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Theme.Palette.textPrimary, lineWidth: selected ? 2 : 0))
        }
        .vortxCardButton(radius: 9)
        .focused($focus, equals: .day(day))
        .accessibilityLabel(Text(date(day)))
        .accessibilityValue(Text("Records · \(count)"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var query: Query {
        Query(text: search.trimmingCharacters(in: .whitespacesAndNewlines),
              title: selectedTitle.map { history.rows[$0].title }, locale: locale)
    }

    private var titlePanel: some View {
        let query = self.query
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if let selectedTitle {
                Text(history.rows[selectedTitle].name).font(Theme.Typography.sectionTitle)
                    .accessibilityAddTraits(.isHeader)
                Button("All titles") {
                    self.selectedTitle = nil
                    search = ""
                    page = 0
                    jump = .search
                }
                .buttonStyle(ChipButtonStyle())
                .focused($focus, equals: .allTitles)
            }
            HStack {
                TextField("Search titles or episodes", text: $search)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .search)
                    .accessibilityLabel("Search titles or episodes")
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(ChipButtonStyle()).accessibilityLabel("Clear search")
                }
            }
            .padding(Theme.Space.sm)
            .vortxSettingsCard()
            Text("Try a title, S2 for a season, or E3 or S2E3 for an episode.").font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary).id(Anchor.records)
            if query.text.isEmpty && query.title == nil {
                resultList(history.titles)
            } else if let matches, matches.query == query {
                if matches.rows.isEmpty { Text("No matching records.") }
                else { resultList(matches.rows) }
            } else {
                ProgressView("Searching history…")
            }
        }
        .task(id: query) {
            page = 0
            matches = nil
            guard !query.text.isEmpty || query.title != nil else { return }
            if !query.text.isEmpty { try? await Task.sleep(for: .milliseconds(160)) }
            guard !Task.isCancelled else { return }
            let history = history
            let rows = await withTaskGroup(of: [Int]?.self) { group in
                group.addTask(priority: .userInitiated) {
                    try? history.search(query.text, title: query.title, locale: query.locale)
                }
                return await group.next() ?? nil
            }
            if let rows, !Task.isCancelled, query == self.query { matches = (query, rows) }
        }
    }

    private func resultList<Rows: RandomAccessCollection>(_ indices: Rows) -> some View where Rows.Element == Int {
        let size = 20
        let lastPage = (indices.count - 1) / size
        let current = min(lastPage, page)
        let visible = Array(indices.dropFirst(current * size).prefix(size))
        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            if mode == .titles && selectedTitle == nil && query.text.isEmpty {
                Text("Titles · \(indices.count)").font(Theme.Typography.label)
            } else {
                Text("Records · \(indices.count)").font(Theme.Typography.label)
            }
            ForEach(visible, id: \.self) { index in
                record(index, showDate: mode == .titles)
            }
            if lastPage > 0 {
                HStack {
                    pageButton("chevron.backward", "Previous page", current - 1, indices, size)
                    Spacer()
                    Text("Page \(current + 1) of \(lastPage + 1)").font(Theme.Typography.label)
                    Spacer()
                    pageButton("chevron.forward", "Next page", current + 1, indices, size)
                }
            }
        }
    }

    private func pageButton<Rows: RandomAccessCollection>(_ icon: String, _ label: LocalizedStringKey,
        _ destination: Int, _ indices: Rows, _ size: Int) -> some View where Rows.Element == Int {
        let start = destination * size
        let available = start >= 0 && start < indices.count
        return Button {
            guard available else { return }
            page = destination
            jump = .row(indices[indices.index(indices.startIndex, offsetBy: start)])
        } label: {
            Image(systemName: icon).frame(minWidth: 24, minHeight: 28)
        }
        .buttonStyle(ChipButtonStyle()).accessibilityLabel(Text(label))
        .disabled(!available).opacity(available ? 1 : 0.4)
    }

    private func record(_ index: Int, showDate: Bool, count: Int? = nil, rank: Int? = nil) -> some View {
        let entry = history.rows[index]
        let openDay = mode == .titles && selectedTitle != nil
        return Button {
            page = 0
            if openDay {
                selectedDay = entry.day
                mode = .calendar
                jump = .day(entry.day)
            } else {
                selectedTitle = index
                search = ""
                mode = .titles
                jump = .allTitles
            }
        } label: {
            HStack(spacing: Theme.Space.sm) {
                if let rank {
                    Text(rank.formatted()).font(Theme.Typography.cardTitle.monospacedDigit())
                        .accessibilityLabel(Text("Rank \(rank)"))
                }
                Image(systemName: entry.title.type == "series" ? "tv" : "film").accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: entry.name).font(Theme.Typography.cardTitle)
                    Group {
                        if let count {
                            if entry.title.type == "movie" { Text("Movie") } else { Text("Series") }
                            Text("Records · \(count)")
                        } else {
                            if let season = entry.season, let episode = entry.episode {
                                Text("Season \(season) · Episode \(episode)")
                            } else if let episode = entry.episode {
                                Text("Episode \(episode)")
                            } else if entry.title.type == "movie" {
                                Text("Movie")
                            } else if entry.video == entry.title.id {
                                Text("Series")
                            } else {
                                Text("Episode number unavailable")
                            }
                            if entry.marked { Text("Marked as watched") } else { Text("Saved progress") }
                            if showDate { Text(date(entry.day)) }
                        }
                    }.font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                }
                .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: openDay ? "calendar" : "chevron.forward").accessibilityHidden(true)
            }
            .padding(Theme.Space.sm)
            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
            .vortxSettingsCard()
        }
        .vortxCardButton()
        .focused($focus, equals: .row(index))
        .accessibilityElement(children: .combine)
        .accessibilityHint(openDay ? Text("Show this day") : Text("Show all records for this title"))
    }

    private var summaryPanel: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Button { yearly.toggle() } label: {
                if yearly { Text("All time") } else { Text("By year") }
            }.buttonStyle(ChipButtonStyle())
            if yearly { yearControl }
            else { Text("All time").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader) }
            if let stats = yearly ? history.annual[month.year] : history.overall {
                VStack(spacing: Theme.Space.sm) {
                    metric("Titles", stats.titles)
                    metric("Movies", stats.movies)
                    metric("Series", stats.series)
                    metric("Numbered episodes", stats.episodes)
                    Divider()
                    metric("Marked as watched", stats.marks)
                    metric("Saved progress", stats.progress)
                }
                .padding(Theme.Space.md).vortxSettingsCard()
                Text("Numbered episodes include saved progress. A record for episode 10 counts as one episode.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                if !stats.genres.isEmpty {
                    Text("Genres by title").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                    Text("Titles with saved genres · \(stats.genreCoverage)").font(Theme.Typography.label)
                    Text("Each saved genre counts a title once. Time by genre is unavailable.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    ForEach(stats.genres, id: \.name) { tag in
                        HStack { Text(verbatim: tag.name); Spacer(); Text(tag.count.formatted()) }
                            .accessibilityElement(children: .combine)
                    }
                } else {
                    Text("Genre data is unavailable for these titles.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                }
                Text("Titles with the most records").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                ForEach(Array(stats.mostRecorded.enumerated()), id: \.element.row) { index, item in
                    record(item.row, showDate: false, count: item.count, rank: index + 1)
                }
            } else {
                Text("No records in this year.")
            }
        }
    }

    private func metric(_ label: LocalizedStringKey, _ count: Int) -> some View {
        HStack {
            Text(label).foregroundStyle(Theme.Palette.textSecondary)
            Spacer()
            Text(count.formatted()).font(Theme.Typography.cardTitle.monospacedDigit())
        }.accessibilityElement(children: .combine)
    }
}
