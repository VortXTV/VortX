import SwiftUI

/// The choices are rebuilt only at a grant boundary. Opening a sheet is the
/// explicit action that starts browsing. Home and Person never scan a server.
private struct ServerChoices<Content: View>: View {
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var store = MediaServerStore.shared
    @State private var choices = [ServerLibraryChoice]()
    @ViewBuilder let content: ([ServerLibraryChoice]) -> Content

    var body: some View {
        if !store.servers.isEmpty, let owner = MediaServerOwner.current {
            let current = choices.filter { ServerLibraryChoice.current($0.owner, $0.id) }
            Group {
                if !current.isEmpty { content(current) }
                else { Color.clear.frame(width: 0, height: 0).accessibilityHidden(true) }
            }
            .onAppear { choices = ServerLibraryChoice.options() }
            .onValueChange(of: owner) { _ in choices = ServerLibraryChoice.options() }
        }
    }
}

struct ServerLibraryLinks: View {
    var body: some View {
        ServerChoices { choices in
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                ForEach(choices) { ServerLibraryLink(choice: $0) }
            }
        }
    }
}

private struct ServerLibraryLink: View {
    let choice: ServerLibraryChoice
    @State private var presented = false
    @FocusState private var focused: Bool

    var body: some View {
        Button {
            if ServerLibraryChoice.current(choice.owner, choice.id) { presented = true }
        } label: {
            Label("Browse \(choice.name.addonDisplayText)", systemImage: "rectangle.stack")
                .multilineTextAlignment(.leading)
        }
        .buttonStyle(ChipButtonStyle(selected: false))
        .focused($focused)
        .sheet(isPresented: $presented, onDismiss: { focused = true }) {
            NavigationStack { ServerLibraryView(choice: choice) }
                #if os(macOS)
                .frame(minWidth: 560, idealWidth: 800, minHeight: 480, idealHeight: 720)
                #endif
        }
    }
}

struct ServerCreditFilter: View {
    @Binding var selection: ServerLibraryChoice?
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var store = MediaServerStore.shared

    var body: some View {
        ServerChoices { choices in
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                ServerOptions(title: "Credits on server", values: [nil] + choices.map(Optional.some),
                              selected: selection, titleFor: { $0?.name ?? String(localized: "All credits") }) {
                    selection = $0
                }
                if let selection, choices.contains(selection) {
                    Text("Only exact title IDs from pages you browsed in this session are included. Other titles may also be available.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    ServerLibraryLink(choice: selection)
                }
            }
        }
        .onValueChange(of: selection.map { $0.owner.allows($0.id) }) { valid in
            if valid == false { selection = nil }
        }
    }
}

/// A detail opened from a filtered filmography stays attached to that exact
/// typed credit, including while the navigation stack covers the Person page.
struct ServerCreditDestination: View {
    let role: ServerLibraryRole
    let item: MetaPreview
    @ObservedObject private var memory = ServerLibraryMemory.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var core = CoreBridge.shared
    @ObservedObject private var store = MediaServerStore.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let admitted = role.current(in: memory)
        Group {
            if admitted {
                #if os(tvOS)
                DetailView(type: item.type, id: item.id, suppressPreferenceAutoPlay: true)
                #else
                iOSDetailView(id: item.id, type: item.type, title: item.name).macBackAffordance()
                #endif
            } else {
                Text("This server title is no longer available.").onAppear { dismiss() }
            }
        }
    }
}

private struct ServerOptions<Option: Hashable>: View {
    let title: LocalizedStringKey
    let values: [Option]
    let selected: Option
    let titleFor: (Option) -> String
    let select: (Option) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.xs) {
                Text(title).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                ForEach(values, id: \.self) { option in
                    Button { select(option) } label: { Text(verbatim: titleFor(option)) }
                        .buttonStyle(ChipButtonStyle(selected: selected == option))
                        .accessibilityAddTraits(selected == option ? .isSelected : [])
                }
            }
            .padding(.vertical, Theme.Space.xs)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(title))
        #if os(tvOS)
        .focusSection()
        #endif
    }
}

private struct ServerLibraryView: View {
    let choice: ServerLibraryChoice
    @StateObject private var session: ServerLibrarySession
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var core = CoreBridge.shared
    @ObservedObject private var store = MediaServerStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var started = false
    @State private var filter = ServerLibrary.Filter()
    @State private var showFilters = false
    @State private var jump = ""
    @State private var invalidJump = false
    @State private var detail: ServerLibrary.Row?
    @State private var missingLink = false
    @FocusState private var focused: String?
    @AccessibilityFocusState private var announced: String?

    init(choice: ServerLibraryChoice) {
        self.choice = choice
        _session = StateObject(wrappedValue: ServerLibrarySession(owner: choice.owner, server: choice.id))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                if session.current {
                    Text(verbatim: choice.name.addonDisplayText).font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
                }
                Spacer()
                Button("Close") { session.close(); dismiss() }
                    .buttonStyle(ChipButtonStyle(selected: false))
                    #if !os(tvOS)
                    .keyboardShortcut(.cancelAction)
                    #endif
            }
            if session.current {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: Theme.Space.sm) {
                            controls
                            if session.loading {
                                HStack {
                                    ProgressView()
                                    Button("Cancel") { session.cancel() }.buttonStyle(ChipButtonStyle(selected: false))
                                }
                            } else if let page = session.page {
                                results(page, proxy: proxy)
                            } else {
                                if let failure = session.failure {
                                    if failure == .denied || failure == .reconnect { Text(verbatim: failure.message) }
                                    else { Text("Couldn’t load this server page.") }
                                } else { Text("Browsing paused.") }
                                Button("Retry") { session.load(session.query) }.buttonStyle(ChipButtonStyle(selected: false))
                                if session.query.offset > 0 || !session.query.search.isEmpty { firstPage }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(Theme.Space.xs)
                    }
                    .onValueChange(of: session.loading) { loading in
                        guard !loading, let page = session.page else { return }
                        let saved = session.position
                        let resume = session.query.search.isEmpty && session.query.order == .title &&
                            saved.offset == session.query.offset ? saved.anchor : nil
                        let rows = ServerLibrary.Projection(page.rows, filter: filter).rows
                        if let target = rows.first(where: { $0.id == resume }) {
                            move(to: target.id, proxy: proxy)
                        } else {
                            proxy.scrollTo("library.controls", anchor: .top)
                        }
                    }
                }
            } else {
                Text("Sign in again in Media servers.")
            }
        }
        .padding(Theme.Space.md)
        .foregroundStyle(Theme.Palette.textPrimary)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onAppear {
            guard !started, session.current else { return }
            started = true
            session.open()
        }
        .onDisappear {
            if detail == nil { session.close() } else { session.cancel() }
        }
        .onValueChange(of: focused) { id in
            if let id { session.remember(id) }
        }
        .onValueChange(of: session.current) { current in
            if !current { session.close(); detail = nil; reset(); dismiss() }
        }
        .alert("This title has no verified detail link.", isPresented: $missingLink) { Button("OK") {} }
        .navigationDestination(isPresented: Binding(get: { detail != nil }, set: { if !$0 { detail = nil } })) {
            if session.current, let detail, let id = detail.route,
               session.page?.rows.contains(detail) == true {
                #if os(tvOS)
                DetailView(type: session.query.kind.rawValue, id: id, suppressPreferenceAutoPlay: true)
                #else
                iOSDetailView(id: id, type: session.query.kind.rawValue, title: detail.title).macBackAffordance()
                #endif
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            ServerOptions(title: "Library", values: ServerLibrary.Kind.allCases, selected: session.query.kind,
                          titleFor: { $0 == .movie ? String(localized: "Movies") : String(localized: "Shows") }) { kind in
                reset()
                session.open(kind)
            }
            HStack {
                TextField("Filter titles on this page", text: Binding(get: { filter.search }, set: { value in
                    if session.loading && !session.query.search.isEmpty { session.cancel() }
                    filter.prefix = false
                    filter.search = value
                }))
                .submitLabel(.search)
                .onSubmit { search() }
                #if !os(tvOS)
                .textFieldStyle(.roundedBorder)
                #endif
                if !filter.search.isEmpty {
                    Button {
                        if session.loading && !session.query.search.isEmpty { session.cancel() }
                        filter.search = ""
                        filter.prefix = false
                    } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(ChipButtonStyle(selected: false)).accessibilityLabel(Text("Clear search"))
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.xs) {
                    if !filter.search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button("Search server") { search() }
                        if filter.search.trimmingCharacters(in: .whitespacesAndNewlines).count == 1 {
                            Button("Find by initial") { search(prefix: true) }
                                .buttonStyle(ChipButtonStyle(selected: filter.prefix))
                        }
                    }
                    if !session.query.search.isEmpty || session.query.offset > 0 { firstPage }
                    Button("Filter and sort") { showFilters.toggle() }
                        .buttonStyle(ChipButtonStyle(selected: showFilters))
                    if filter != .init() { Button("Clear filters") { reset() } }
                }
                .buttonStyle(ChipButtonStyle(selected: false))
            }
            if !session.query.search.isEmpty {
                Text("Server search for “\(session.query.search)”").font(Theme.Typography.label)
            }
            if showFilters { filters }
            note("Filters and the title index apply to this page. Browsing does not import progress or change watched status.")
        }
        .id("library.controls")
    }

    private var firstPage: some View {
        Button("Start of library") {
            reset()
            session.load(.init(kind: session.query.kind))
        }
        .buttonStyle(ChipButtonStyle(selected: false))
    }

    private var filters: some View {
        Group {
            if session.query.search.isEmpty {
                ServerOptions(title: "Server order", values: ServerLibrary.Order.allCases,
                              selected: session.query.order, titleFor: \.label) { order in
                    session.load(.init(kind: session.query.kind, order: order))
                }
            }
            let genres = ServerLibrary.Projection(session.page?.rows ?? [], filter: filter).genres
            ServerOptions(title: "Genre", values: [.all, .unknown] + genres.map(ServerLibrary.Genre.named),
                          selected: filter.genre, titleFor: \.label) { filter.genre = $0 }
            ServerOptions(title: "Date", values: ServerLibrary.Recency.allCases,
                          selected: filter.date, titleFor: \.label) { filter.date = $0 }
            if session.owner == MediaServerOwner.watchOwner {
                ServerOptions(title: "Watch status", values: ServerLibrary.Watch.allCases,
                              selected: filter.watch, titleFor: \.label) { filter.watch = $0 }
            }
        }
    }

    @ViewBuilder private func results(_ page: ServerLibrary.Page, proxy: ScrollViewProxy) -> some View {
        let visible = ServerLibrary.Projection(page.rows, filter: filter)
        Text("Titles shown · \(visible.rows.count)").font(Theme.Typography.label).accessibilityAddTraits(.isHeader)
        paging(page)
        if visible.rows.isEmpty {
            note("No matching titles on this page.")
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.xs) {
                    ForEach(visible.initials, id: \.self) { initial in
                        Button {
                            if let id = visible.firstID(for: initial) { move(to: id, proxy: proxy) }
                        } label: { Text(verbatim: initial).frame(minWidth: 24, minHeight: 28) }
                        .buttonStyle(ChipButtonStyle(selected: false))
                        .accessibilityLabel(initial == "#" ? Text("Jump to numbers and symbols") : Text("Jump to \(initial)"))
                    }
                }
                .padding(.vertical, Theme.Space.xs)
            }
            .accessibilityElement(children: .contain).accessibilityLabel(Text("Title index"))
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                ForEach(visible.rows) { row in
                    Button {
                        guard session.current, session.page?.rows.contains(row) == true else { return }
                        session.remember(row.id)
                        if row.route != nil { detail = row } else { missingLink = true }
                    } label: { card(row) }
                    .vortxCardButton()
                    .id(row.id)
                    .focused($focused, equals: row.id)
                    .accessibilityFocused($announced, equals: row.id)
                }
            }
            if visible.rows.count > 5 { pageButtons(page) }
        }
    }

    private func card(_ row: ServerLibrary.Row) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(verbatim: row.title.addonDisplayText).font(Theme.Typography.cardTitle)
            if !row.genres.isEmpty { note(Text(verbatim: row.genres.map(\.addonDisplayText).joined(separator: " · "))) }
            if let date = row.added { note(Text("Added \(display(date))")) }
            if let date = row.released { note(Text("Released \(display(date))")) }
            if session.owner == MediaServerOwner.watchOwner {
                let status: ServerLibrary.Watch = row.played.map { $0 ? .played : .unwatched } ?? .unknown
                note(Text(verbatim: status.label))
            }
            if row.route == nil { note("No detail link") }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.md)
        .vortxSettingsCard()
        .accessibilityElement(children: .combine)
    }

    private func display(_ date: Date) -> String {
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
        style.timeZone = .gmt
        return date.formatted(style)
    }

    private func note(_ key: LocalizedStringKey) -> some View { note(Text(key)) }
    private func note(_ text: Text) -> some View {
        text.font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func paging(_ page: ServerLibrary.Page) -> some View {
        pageButtons(page)
        if let total = page.total, total > ServerLibrary.limit {
            HStack {
                TextField("Title number", text: $jump)
                    #if !os(tvOS)
                    .textFieldStyle(.roundedBorder)
                    #endif
                    .onSubmit { jumpToTitle(total: total) }
                Text("of \(total)").font(Theme.Typography.label)
                Button("Go") { jumpToTitle(total: total) }.buttonStyle(ChipButtonStyle(selected: false))
            }
            if invalidJump { note("Enter a title number in this library.") }
        }
    }

    @ViewBuilder private func pageButtons(_ page: ServerLibrary.Page) -> some View {
        if session.query.offset > 0 || page.next != nil {
            HStack(spacing: Theme.Space.xs) {
                if session.query.offset > 0 { Button("Previous") { go(session.previousOffset) } }
                Text("From \(session.query.offset + 1)").font(Theme.Typography.label)
                if let next = page.next { Button("Next") { go(next) } }
            }
            .buttonStyle(ChipButtonStyle(selected: false))
        }
    }

    private func move(to id: String, proxy: ScrollViewProxy) {
        proxy.scrollTo(id, anchor: .top)
        focused = id
        announced = id
        session.remember(id)
    }

    private func reset() {
        if session.loading && !session.query.search.isEmpty { session.cancel() }
        filter = .init()
        jump = ""
        invalidJump = false
    }

    private func jumpToTitle(total: Int) {
        guard let index = Int(jump), index > 0, index <= total else { invalidJump = true; return }
        go(index - 1)
    }

    private func go(_ offset: Int) {
        invalidJump = false
        jump = ""
        var target = session.query
        target.offset = offset
        session.load(target)
    }

    private func search(prefix: Bool = false) {
        let term = filter.search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        filter.prefix = prefix
        session.load(.init(kind: session.query.kind, search: term))
    }
}

private extension ServerLibrary.Genre {
    var label: String {
        switch self {
        case .all: String(localized: "All genres")
        case .unknown: String(localized: "Unknown genre")
        case .named(let name): name.addonDisplayText
        }
    }
}

private extension ServerLibrary.Order {
    var label: String {
        switch self {
        case .title: String(localized: "Title")
        case .added: String(localized: "Newest additions")
        case .released: String(localized: "Newest releases")
        }
    }
}

private extension ServerLibrary.Recency {
    var label: String {
        switch self {
        case .all: String(localized: "All dates")
        case .added: String(localized: "Added in the last 30 days")
        case .released: String(localized: "Released in the last 30 days")
        case .unknownAdded: String(localized: "Unknown addition date")
        case .unknownRelease: String(localized: "Unknown release date")
        }
    }
}

private extension ServerLibrary.Watch {
    var label: String {
        switch self {
        case .all: String(localized: "Any status")
        case .played: String(localized: "Played")
        case .unwatched: String(localized: "Unwatched")
        case .unknown: String(localized: "Unknown watch status")
        }
    }
}
