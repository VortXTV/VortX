import SwiftUI

/// Viewer-wide edits stay in one draft. Only Save writes the custom rows, the
/// favourite order and the single Home choice, even across several playlists.
struct LiveStationGroupEditor: View {
    let board: LiveStationBoard
    let favourites: [String]
    let cancel: () -> Void
    let save: (LiveStationGroups) -> Void
    private enum Page { case groups, favourites, home }
    private enum Focus: Hashable { case add, group(String), favourite(String), home(String) }
    @FocusState private var focus: Focus?
    @State private var page = Page.groups
    @State private var draft: LiveStationGroups
    @State private var undo: LiveStationGroups?
    @State private var editing: LiveStationGroups.Group?
    @State private var removing: LiveStationGroups.Group?
    @State private var limit = 100

    init(board: LiveStationBoard, favourites: [String], cancel: @escaping () -> Void,
         save: @escaping (LiveStationGroups) -> Void) {
        self.board = board
        self.favourites = favourites
        self.cancel = cancel
        self.save = save
        _draft = State(initialValue: board.collections)
    }

    var body: some View {
        if let editing {
            LiveGroupMembers(board: board, current: draft, initial: editing, cancel: { close(editing.id) }) { group in
                undo = draft
                if let index = draft.items.firstIndex(where: { $0.id == group.id }) {
                    draft.items[index] = group
                } else {
                    draft.items.append(group)
                }
                close(group.id)
            }
            .id(editing.id)
        } else {
            browser
        }
    }

    private var browser: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                Button("Cancel", action: cancel)
                Spacer()
                if let undo {
                    Button("Undo") { draft = undo; self.undo = nil }
                }
                Button("Save") { save(draft) }.buttonStyle(ChipButtonStyle(selected: true))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Text("My groups, favourites and Home").font(Theme.Typography.sectionTitle)
                        .accessibilityAddTraits(.isHeader)
                    Text("Only visible channels are shown. Your choices stay on this device for this profile.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Theme.Space.sm) {
                            section("My groups", .groups)
                            section("Favourites", .favourites)
                            section("Home row", .home)
                        }
                        .padding(.vertical, Theme.Space.xs)
                    }
                    switch page {
                    case .groups: groupRows
                    case .favourites: favouriteRows
                    case .home: homeRows
                    }
                }
                .padding(Theme.Space.sm)
            }
        }
        .confirmationDialog("Delete this group?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { group in
            Button("Delete group", role: .destructive) {
                undo = draft
                draft.items.removeAll { $0.id == group.id }
                if draft.home == group.id { draft.home = nil }
                focus = .add
            }
            Button("Cancel", role: .cancel) {}
        }
        #if os(tvOS) || os(macOS)
        .onExitCommand(perform: cancel)
        #endif
    }

    private func section(_ title: LocalizedStringKey, _ target: Page) -> some View {
        Button(title) { page = target; limit = 100 }
            .buttonStyle(ChipButtonStyle(selected: page == target))
            .accessibilityAddTraits(page == target ? .isSelected : [])
    }

    private func close(_ id: String) {
        editing = nil
        focus = draft.items.contains(where: { $0.id == id }) ? .group(id) : .add
    }

    @ViewBuilder private var groupRows: some View {
        Button { editing = LiveStationGroups.Group(name: "") } label: {
            Label("Create group", systemImage: "plus")
        }
        .buttonStyle(.bordered)
        .disabled(draft.items.count >= LiveStationGroups.groupLimit)
        .focused($focus, equals: .add)
        if draft.items.isEmpty {
            Text("Follow a provider group as it changes or choose channels from your playlists.")
                .font(Theme.Typography.body)
        }
        ForEach(Array(draft.items.enumerated()), id: \.element.id) { index, group in
            HStack(spacing: Theme.Space.xs) {
                Button { editing = group } label: {
                    Label {
                        Text(verbatim: LiveAgendaCaption.safe(group.name)).lineLimit(2)
                    } icon: {
                        Image(systemName: group.following == nil ? "checklist" : "link")
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .focused($focus, equals: .group(group.id))
                LiveOrderButtons(name: group.name, index: index, count: draft.items.count) { target in
                    undo = draft
                    draft.items.swapAt(index, target)
                    focus = .group(group.id)
                }
                Button { removing = group } label: {
                    Image(systemName: "trash").frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(Text("Delete \(group.name)"))
            }
            .buttonStyle(.bordered)
        }
    }

    @ViewBuilder private var favouriteRows: some View {
        let choices = board.favourites(favourites, order: draft.favouriteOrder)
        if choices.isEmpty {
            Text("No favourite channels yet. Open a channel's menu in the guide or on Live TV and choose Add to favourites.")
        } else {
            Button("Restore favourite order") {
                undo = draft
                draft.favouriteOrder = []
            }
            .buttonStyle(.bordered).disabled(draft.favouriteOrder.isEmpty)
            ForEach(Array(choices.prefix(limit).enumerated()), id: \.element.id) { index, item in
                HStack(spacing: Theme.Space.sm) {
                    Text(verbatim: item.channel.tileName).font(Theme.Typography.body)
                        .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                    LiveOrderButtons(name: item.channel.tileName, index: index, count: choices.count) { target in
                        undo = draft
                        var keys = choices.map(\.id)
                        keys.swapAt(index, target)
                        let preserve = draft.favouriteOrder.filter { favourites.contains($0) || board.byKey[$0] == nil }
                        let next = LiveStationGroups.replacingVisible(preserve, visible: Set(keys), with: keys)
                        draft.favouriteOrder = next.count <= LiveTVLibraryPolicy.favouriteLimit ? next : keys
                        if target >= limit { limit += 100 }
                        focus = .favourite(item.id)
                    }
                    .focused($focus, equals: .favourite(item.id))
                }
                .buttonStyle(.bordered)
            }
            more(choices.count)
        }
    }

    @ViewBuilder private var homeRows: some View {
        let eligible = board.rows.filter { !$0.playlist.isEmpty && $0.items.contains(where: board.eligible) }
        let choices = board.customRows(draft) + eligible
        Text("Choose one group to show on Home when its channels are available.")
            .font(Theme.Typography.label)
        Button { undo = draft; draft.home = nil } label: {
            Label("Off", systemImage: draft.home == nil ? "checkmark.circle.fill" : "circle")
        }
        .buttonStyle(.bordered).accessibilityAddTraits(draft.home == nil ? .isSelected : [])
        ForEach(Array(choices.prefix(limit).enumerated()), id: \.element.id) { index, row in
            Button {
                undo = draft
                draft.home = row.id
                focus = .home(row.id)
            } label: {
                LiveGroupChoice(index: index, row: row, selected: draft.home == row.id)
            }
            .buttonStyle(.bordered)
            .focused($focus, equals: .home(row.id))
            .accessibilityAddTraits(draft.home == row.id ? .isSelected : [])
        }
        more(choices.count)
    }

    @ViewBuilder private func more(_ count: Int) -> some View {
        if count > limit { Button("Show more") { limit += 100 }.buttonStyle(.bordered) }
    }
}

private struct LiveGroupChoice: View {
    let index: Int
    let row: LiveStationBoard.Rail
    let selected: Bool

    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: selected ? "checkmark.circle.fill" : "circle").accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(verbatim: "\(index + 1) · \(LiveAgendaCaption.safe(row.title))").font(Theme.Typography.cardTitle)
                Text(verbatim: row.items.lazy.filter { $0.channel.isLinearStation }.prefix(3)
                    .map { $0.channel.guideName }.joined(separator: " · "))
                    .font(Theme.Typography.label).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
}

private struct LiveOrderButtons: View {
    let name: String
    let index: Int
    let count: Int
    let move: (Int) -> Void

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            Button { if index > 0 { move(index - 1) } } label: {
                Image(systemName: "chevron.up").frame(minWidth: 44, minHeight: 44)
            }
            .disabled(index == 0)
            .accessibilityLabel(Text("Move \(name) up"))
            Button { if index + 1 < count { move(index + 1) } } label: {
                Image(systemName: "chevron.down").frame(minWidth: 44, minHeight: 44)
            }
            .disabled(index + 1 >= count)
            .accessibilityLabel(Text("Move \(name) down"))
        }
    }
}

private struct LiveGroupMembers: View {
    let board: LiveStationBoard
    let current: LiveStationGroups
    let initial: LiveStationGroups.Group
    let cancel: () -> Void
    let apply: (LiveStationGroups.Group) -> Void
    @State private var name = ""
    @State private var following: String?
    @State private var linked = false
    @State private var picked: [String] = []
    @State private var selected = Set<String>()
    @State private var query = ""
    @State private var matches: [LiveStationBoard.Listing] = []
    @State private var limit = 100
    @State private var issue: LocalizedStringKey?
    @State private var ordering = false
    private enum Focus: Hashable { case name, search, pick, station(String), provider(String) }
    @FocusState private var focus: Focus?

    private var providers: [LiveStationBoard.Rail] {
        board.rows.filter { !$0.playlist.isEmpty && $0.items.contains(where: board.eligible) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                Button("Cancel", action: cancel)
                Spacer()
                Button("Apply", action: submit).buttonStyle(ChipButtonStyle(selected: true))
            }
            if let issue { Text(issue).font(Theme.Typography.label).accessibilityAddTraits(.isHeader) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
                    TextField("Group name", text: $name)
                        .padding(Theme.Space.sm)
                        .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                        .focused($focus, equals: .name)
                    Button { linked = false } label: {
                        Label("Pick channels", systemImage: linked ? "circle" : "checkmark.circle.fill")
                    }
                    .buttonStyle(ChipButtonStyle(selected: !linked))
                    .accessibilityAddTraits(linked ? [] : .isSelected)
                    .focused($focus, equals: .pick)
                    Button { linked = true } label: {
                        Label("Follow a provider group", systemImage: linked ? "checkmark.circle.fill" : "circle")
                    }
                    .buttonStyle(ChipButtonStyle(selected: linked))
                    .accessibilityAddTraits(linked ? .isSelected : [])
                    if linked { providerChoices } else { memberChoices }
                }
                .padding(Theme.Space.sm)
            }
        }
        .onAppear {
            name = initial.name
            following = initial.following
            linked = initial.following != nil
            picked = initial.members
            selected = Set(picked)
            focus = .name
        }
        .task(id: query) {
            if !query.isEmpty { try? await Task.sleep(nanoseconds: 180_000_000) }
            guard !Task.isCancelled else { return }
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            matches = board.channels.compactMap { channel in
                guard let item = board.byKey[channel.key], board.eligible(item),
                      text.isEmpty || channel.matchesLabel(text) else { return nil }
                return item
            }
            limit = 100
        }
        #if os(tvOS) || os(macOS)
        .onExitCommand {
            if focus == .name || focus == .search { focus = .pick }
            else if ordering { ordering = false }
            else { cancel() }
        }
        #endif
    }

    @ViewBuilder private var providerChoices: some View {
        let choices = providers
        if choices.isEmpty { Text("No matching groups or channels.") }
        ForEach(Array(choices.prefix(limit).enumerated()), id: \.element.id) { index, row in
            Button { following = row.id; issue = nil } label: {
                LiveGroupChoice(index: index, row: row, selected: following == row.id)
            }
            .buttonStyle(.bordered)
            .focused($focus, equals: .provider(row.id))
            .accessibilityAddTraits(following == row.id ? .isSelected : [])
        }
        if choices.count > limit { Button("Show more") { limit += 100 }.buttonStyle(.bordered) }
    }

    @ViewBuilder private var memberChoices: some View {
        Button(ordering ? "All channels" : "Order selected channels") { ordering.toggle(); limit = 100 }
            .buttonStyle(ChipButtonStyle(selected: ordering))
        if !ordering {
            TextField("Find a group or channel", text: $query)
                .padding(Theme.Space.sm)
                .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                .focused($focus, equals: .search)
        }
        let visible = ordering ? board.saved(picked).filter(board.eligible) : matches
        if visible.isEmpty { Text("No matching groups or channels.") }
        ForEach(Array(visible.prefix(limit).enumerated()), id: \.element.id) { index, item in
            HStack(spacing: Theme.Space.xs) {
                Button { toggle(item.id) } label: {
                    Label {
                        Text(verbatim: "\(index + 1) · \(item.channel.tileName)").lineLimit(2)
                    } icon: {
                        Image(systemName: selected.contains(item.id) ? "checkmark.square.fill" : "square")
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .focused($focus, equals: .station(item.id))
                .accessibilityAddTraits(selected.contains(item.id) ? .isSelected : [])
                if ordering {
                    LiveOrderButtons(name: item.channel.tileName, index: index, count: visible.count) { target in
                        var keys = visible.map(\.id)
                        keys.swapAt(index, target)
                        picked = LiveStationGroups.replacingVisible(picked, visible: Set(keys), with: keys)
                        if target >= limit { limit += 100 }
                        focus = .station(item.id)
                    }
                }
            }
            .buttonStyle(.bordered)
        }
        if visible.count > limit { Button("Show more") { limit += 100 }.buttonStyle(.bordered) }
    }

    private func toggle(_ key: String) {
        issue = nil
        if selected.contains(key) {
            selected.remove(key)
            picked.removeAll { $0 == key }
        } else if picked.count < LiveStationGroups.memberLimit {
            picked.append(key)
            selected.insert(key)
        } else { issue = "This group has reached the channel limit." }
    }

    private func submit() {
        guard let label = LiveChannelLayout.label(name) else {
            issue = "Choose a plain name of up to 80 characters without links or credentials."
            return
        }
        let folded = LiveChannelLayout.folded(label)
        guard !current.items.contains(where: { $0.id != initial.id && LiveChannelLayout.folded($0.name) == folded }),
              label == initial.name || !providers.contains(where: { LiveChannelLayout.folded($0.title) == folded }) else {
            issue = "That name is already in use."
            return
        }
        var next = initial
        next.name = label
        next.following = linked ? following : nil
        next.members = linked ? [] : picked
        guard next.valid else {
            issue = linked ? "Choose a provider group." : "Select at least one channel."
            return
        }
        apply(next)
    }
}

/// Home and Search use the same filtered listings and guarded route as Live.
/// A generic title card only carries an ID and could select a different provider.
struct LiveStationShelf: View {
    enum Source: Equatable { case home, search(String), provider(String) }
    let source: Source
    var active = true
    var matched: ((Bool) -> Void)?
    var loadMore: (() -> Void)?
    let onOpen: (LiveStationChoice) -> Void
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var core = CoreBridge.shared
    @AppStorage(TabBarPrefs.hideLive) private var hidden = false

    #if os(macOS)
    private var keyboardRail: String? {
        switch source {
        case .home: return LiveStationKeyboard.pinned
        case .provider(let row): return LiveStationKeyboard.provider(row)
        case .search: return nil
        }
    }
    #endif

    private struct Load: Equatable {
        let revision: UUID
        let registry: UUID?
        let enabled: Bool
        let count: Int
    }

    var body: some View {
        let access = LiveStationAccess()
        let enabled = active && !hidden && access.allowsAlternatives
        let catalogue = enabled ? access.catalogue : nil
        let row = catalogue.flatMap { $0.shelf(source) }
        let searchRevision = core.installedSearchRevision
        Group {
            if let row, let catalogue {
                let open: (LiveStationBoard.Listing) -> Void = { item in
                    guard access.allowsAlternatives, access.catalogue?.id == catalogue.id,
                          access.accepts(item.channel) else { return }
                    if case .search = source {
                        guard searchRevision == core.installedSearchRevision,
                              let choice = core.installedSearchChoice(for: item.channel.addonBase),
                              !choice.explicitOnly, choice.allows(item.channel.type) else { return }
                    }
                    onOpen(LiveStationChoice(channel: item.channel, access: access))
                }
                #if os(tvOS)
                CoreChannelRowView(row: row, onOpen: open, onReachEnd: loadMore)
                #elseif os(macOS)
                ChannelRail(title: row.title, items: row.items, onTap: open, onReachEnd: loadMore,
                            keyboardRail: keyboardRail)
                #else
                ChannelRail(title: row.title, items: row.items, onTap: open, onReachEnd: loadMore)
                #endif
            } else if source == .home, catalogue?.visible.collections.home != nil {
                // Keep the opted-in demand mounted before the first provider page.
                Color.clear.frame(height: 0).accessibilityHidden(true)
            }
        }
        .onAppear { matched?(row != nil) }
        .onValueChange(of: row != nil) { matched?($0) }
        .task(id: Load(revision: live.layoutRevision, registry: core.nativeRegistryBinding?.generation,
                       enabled: enabled, count: core.addons.count)) {
            // Use the existing Live board demand only after an explicit Home opt-in.
            guard source == .home, enabled, !Task.isCancelled, access.allowsAlternatives,
                  access.catalogue?.visible.collections.home != nil else { return }
            core.ensureLiveCatalogsLoaded()
        }
    }
}
