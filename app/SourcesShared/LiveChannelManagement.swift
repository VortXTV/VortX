import SwiftUI
import Combine

/// The editor uses the complete inventory. Everything that can select a channel uses the
/// projection instead, including the capability checked again by delayed playback actions.
struct LiveStationCatalogue {
    let id = UUID()
    let alternatives = LiveAlternativeIndex()
    let agenda = LiveAlternativeIndex(includeEvents: true)
    let complete: LiveStationBoard
    let visible: LiveStationBoard
    let layouts: [String: LiveChannelLayout]
    let revision: UUID

    /// During a partial refresh, a missing station may belong to a hidden rail. Leave
    /// its reminder saved and dormant until the viewer can see the exact listing again.
    func allowsReminder(_ key: String) -> Bool {
        !visible.hiddenKeys.contains(key) &&
            (visible.byKey[key] != nil || !layouts.values.contains(where: \.filtersVisibility))
    }

    /// Only substitute the presentation text. Watch and Dismiss need the saved value unchanged.
    func reminderName(_ reminder: LiveReminder) -> String? {
        guard allowsReminder(reminder.channelKey) else { return nil }
        return visible.byKey[reminder.channelKey]?.name ?? reminder.channelName
    }

    struct Playlist: Identifiable {
        let id: String
        let name: String
        let groups: [LiveStationBoard.Rail]
        let stations: [LiveStationBoard.Listing]
        let known: Set<String>

        init(id: String, name: String, groups: [LiveStationBoard.Rail], declared: Set<String>) {
            self.id = id
            self.name = name
            self.groups = groups
            known = declared.union(groups.map(\.id))
            var seen = Set<String>()
            stations = groups.flatMap { $0.items.filter { seen.insert($0.id).inserted } }
        }
    }

    /// Include declared groups that have not finished loading yet in the opt-in baseline.
    @MainActor var playlists: [Playlist] {
        let sources = Dictionary(grouping: complete.rows, by: \.playlist)
        var seen = Set<String>()
        return CoreBridge.shared.addons.compactMap { addon in
            let base = addon.transportUrl
            let key = LiveGuideChannel.digest(base)
            guard let groups = sources[key], seen.insert(key).inserted else { return nil }
            let declared = Set(addon.manifest.catalogs.map { catalog in
                "rail." + LiveGuideChannel.digest("\(base)|\(catalog.type)|\(catalog.id)")
            })
            return Playlist(id: key, name: addon.manifest.name, groups: groups, declared: declared)
        }
    }
}

/// Reuse the immutable rows published by the bridge. Scrolling, typing, menu checks and
/// guide callbacks must not continually rehash or sort thousands of station identities.
@MainActor final class LiveStationIndex {
    static let shared = LiveStationIndex()

    private var rows: [CoreBoardRow] = []
    private var installed: [CoreDescriptor] = []
    private var raw: LiveStationBoard?
    private var cached: LiveStationCatalogue?
    private var viewer: LiveStationAccess?
    private var observation: AnyCancellable?

    private init() {
        observation = LiveTVPreferences.shared.$layoutRevision.dropFirst().sink { [weak self] _ in
            self?.cached = nil
            if self?.viewer?.isCurrent != true {
                self?.rows = []
                self?.installed = []
                self?.raw = nil
                self?.viewer = nil
            }
        }
    }

    /// Compare backing buffers only while both arrays are retained. A replacement page
    /// (including a same-count metadata change) has to publish a fresh array.
    private static func sameBuffer<Item>(_ lhs: [Item], _ rhs: [Item]) -> Bool {
        lhs.count == rhs.count && lhs.withUnsafeBufferPointer { left in
            rhs.withUnsafeBufferPointer { right in left.baseAddress == right.baseAddress }
        }
    }

    static func sameRows(_ lhs: [CoreBoardRow], _ rhs: [CoreBoardRow]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { a, b in
            a.id.utf8.elementsEqual(b.id.utf8) && a.title == b.title &&
                a.type == b.type && sameBuffer(a.items, b.items)
        }
    }

    func catalogue(_ access: LiveStationAccess) -> LiveStationCatalogue? {
        guard access.isCurrent, ProfileStore.shared.active != nil, !ProfileStore.shared.needsPicker else { return nil }
        let source = CoreBridge.shared.liveBoardRows
        let live = LiveTVPreferences.shared
        if viewer?.isCurrent != true || !Self.sameRows(rows, source) {
            viewer = access
            rows = source
            raw = LiveStationBoard(source)
            cached = nil
        }
        guard let raw else { return nil }
        let addons = CoreBridge.shared.addons
        if let cached, cached.revision == live.layoutRevision, Self.sameBuffer(installed, addons) { return cached }
        // A roster publication can remove a source before the replacement rows arrive.
        guard raw.sourcesAvailable(in: addons.map(\.transportUrl)) else { return nil }
        installed = addons
        var layouts: [String: LiveChannelLayout] = [:]
        for id in raw.layoutSources(in: addons) {
            guard let scope = access.layoutScope(for: id),
                  let layout = live.layout(for: scope, current: {
                      access.isCurrent && !ProfileStore.shared.needsPicker &&
                          Self.sameBuffer(addons, CoreBridge.shared.addons)
                  }) else { return nil }
            if layout != LiveChannelLayout() { layouts[id] = layout }
        }
        let snapshot = LiveStationCatalogue(complete: raw, visible: raw.applying(layouts), layouts: layouts,
                                             revision: live.layoutRevision)
        guard access.isCurrent else { return nil }
        cached = snapshot
        return snapshot
    }
}

extension LiveStationCatalogue.Playlist {
    struct Entry: Identifiable {
        let id: String
        let name: String
        let hiddenByGroup: Bool
    }

    /// Compare exactly the membership presented for editing. A refresh with identical
    /// content is fine, but changed membership or a replacement source needs a fresh draft.
    func matches(_ other: Self) -> Bool {
        guard id == other.id, known == other.known, name == other.name,
              groups.count == other.groups.count else { return false }
        return zip(groups, other.groups).allSatisfy { lhs, rhs in
            lhs.id == rhs.id && lhs.title == rhs.title && lhs.items.count == rhs.items.count &&
                zip(lhs.items, rhs.items).allSatisfy { $0.id == $1.id && $0.name == $1.name }
        }
    }

    /// Include hidden items in editor search. An individual station can occur in several rails.
    func entries(groups showGroups: Bool, layout: LiveChannelLayout, query: String) -> [Entry] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func matches(_ name: String) -> Bool { text.isEmpty || name.localizedStandardContains(text) }
        if showGroups {
            let rows = groups.filter { matches($0.title) }
            return layout.arranged(rows, groups: true, by: { $0.title }).map {
                Entry(id: $0.id, name: $0.title, hiddenByGroup: false)
            }
        }
        // Match the guide's first visible alias, including draft group moves. Keep
        // the original name searchable when every occurrence is in a hidden group.
        let shown = groups.filter { !layout.hidesGroup($0.id) }
        var names: [String: String] = [:]
        for group in layout.arranged(shown, groups: true, by: { $0.title }) {
            for item in group.items where names[item.id] == nil { names[item.id] = item.name }
        }
        let rows = stations.compactMap { station -> Entry? in
            let alias = names[station.id]
            let name = alias ?? station.name
            guard matches(name) else { return nil }
            return Entry(id: station.id, name: name, hiddenByGroup: alias == nil)
        }
        return layout.arranged(rows, groups: false, by: { $0.name })
    }
}

private struct LiveChannelEditRequest: Identifiable {
    let id = UUID()
    let access: LiveStationAccess
    let revision: UUID
    let playlists: [LiveStationCatalogue.Playlist]
    let layouts: [String: LiveChannelLayout]

    @MainActor func permits(_ playlist: String) -> Bool {
        let core = CoreBridge.shared
        return access.canBrowseGuide &&
            core.addons.contains { LiveGuideChannel.digest($0.transportUrl) == playlist } &&
            core.liveBoardRows.contains { LiveGuideChannel.digest(LiveGuideChannel.base(of: $0)) == playlist }
    }
}

struct LiveChannelManagementButton: View {
    @State private var editing: LiveChannelEditRequest?
    @State private var unavailable = false

    var body: some View {
        let access = LiveStationAccess()
        if access.canBrowseGuide {
            Button {
                guard access.canBrowseGuide, let catalogue = access.catalogue else { unavailable = true; return }
                let playlists = catalogue.playlists
                guard !playlists.isEmpty else { unavailable = true; return }
                editing = LiveChannelEditRequest(access: access, revision: catalogue.revision, playlists: playlists,
                                                 layouts: catalogue.layouts)
            } label: {
                Label("Manage channels", systemImage: "list.bullet.indent")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .accessibilityIdentifier("live.manageChannels")
            .sheet(item: $editing) { request in
                LiveChannelManager(request: request)
            }
            .alert("The channel list has changed. Open Live TV to choose a channel.", isPresented: $unavailable) {
                Button("Done", role: .cancel) {}
            }
        }
    }
}

private struct LiveChannelManager: View {
    let request: LiveChannelEditRequest
    @ObservedObject private var core = CoreBridge.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    @Environment(\.dismiss) private var dismiss
    @State private var selection: String?
    @State private var failed = false

    var body: some View {
        let playlist = request.playlists.count == 1 ? request.playlists.first : request.playlists.first { $0.id == selection }
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            if !request.access.canBrowseGuide || live.layoutRevision != request.revision ||
                (playlist.map { !request.permits($0.id) } ?? false) {
                Text("The channel list has changed. Open Live TV to choose a channel.")
                Button("Done") { dismiss() }
            } else if let playlist {
                LivePlaylistEditor(playlist: playlist, initial: request.layouts[playlist.id] ?? LiveChannelLayout(),
                                   cancel: { dismiss() }, save: { save($0, for: playlist.id) })
                    .id(playlist.id)
            } else {
                HStack {
                    Text("Choose a playlist").font(Theme.Typography.sectionTitle)
                    Spacer()
                    Button("Cancel") { dismiss() }
                }
                ScrollView {
                    LazyVStack(spacing: Theme.Space.sm) {
                        ForEach(Array(request.playlists.enumerated()), id: \.element.id) { index, item in
                            Button { selection = item.id } label: {
                                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                                    Text(verbatim: "\(index + 1) · \(item.name)").font(Theme.Typography.cardTitle)
                                    Text(verbatim: item.groups.prefix(3).map(\.title).joined(separator: " · "))
                                        .font(Theme.Typography.label).lineLimit(2)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, Theme.Space.xs)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    .padding(Theme.Space.sm)
                }
            }
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        #if os(macOS)
        .frame(minWidth: 500, idealWidth: 640, minHeight: 460, idealHeight: 640)
        #endif
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .foregroundStyle(Theme.Palette.textPrimary)
        .alert("Couldn’t save channel changes. Reopen Manage channels and try again.", isPresented: $failed) {
            Button("Done", role: .cancel) {}
        }
    }

    private func save(_ next: LiveChannelLayout, for playlist: String) {
        guard request.revision == live.layoutRevision, request.permits(playlist),
              let opened = request.playlists.first(where: { $0.id == playlist }),
              let current = request.access.catalogue?.playlists.first(where: { $0.id == playlist }),
              opened.matches(current), let scope = request.access.layoutScope(for: playlist),
              live.save(next, replacing: request.layouts[playlist] ?? LiveChannelLayout(), for: scope,
                        current: { request.permits(playlist) }) else { failed = true; return }
        dismiss()
    }
}

private struct LivePlaylistEditor: View {
    typealias Playlist = LiveStationCatalogue.Playlist
    let playlist: Playlist
    let cancel: () -> Void
    let save: (LiveChannelLayout) -> Void
    @State private var draft: LiveChannelLayout
    @State private var groups = true
    @State private var sorting = false
    @State private var query = ""
    @State private var entries: [Playlist.Entry] = []
    private enum Focus: Hashable { case groups, channels, search, row(String), move(String) }
    @FocusState private var focus: Focus?

    init(playlist: Playlist, initial: LiveChannelLayout, cancel: @escaping () -> Void,
         save: @escaping (LiveChannelLayout) -> Void) {
        self.playlist = playlist
        _draft = State(initialValue: initial)
        self.cancel = cancel
        self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack(spacing: Theme.Space.sm) {
                Button("Cancel", action: cancel)
                Spacer()
                Text(verbatim: playlist.name).font(Theme.Typography.cardTitle).lineLimit(1)
                Spacer()
                Button("Save") { save(draft) }.buttonStyle(ChipButtonStyle(selected: true))
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Text("Manage channels").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                    Text("Changes apply to this playlist and profile on this device. Hiding a channel is not a parental control.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    HStack(spacing: Theme.Space.sm) {
                        Button("Groups") { changeSection(true) }
                            .buttonStyle(ChipButtonStyle(selected: groups)).focused($focus, equals: .groups)
                            .accessibilityAddTraits(groups ? .isSelected : [])
                        Button("Channels") { changeSection(false) }
                            .buttonStyle(ChipButtonStyle(selected: !groups)).focused($focus, equals: .channels)
                            .accessibilityAddTraits(!groups ? .isSelected : [])
                    }
                    orderButton
                    if groups {
                        Button {
                            draft.setHideNew(!draft.hideNew, current: playlist.known)
                        } label: {
                            Label("Hide new groups", systemImage: draft.hideNew ? "checkmark.square.fill" : "square")
                        }
                        .buttonStyle(ChipButtonStyle(selected: draft.hideNew))
                        .accessibilityValue(draft.hideNew ? Text("On") : Text("Off"))
                        Text("Channels in another visible group stay listed. Hide a channel to remove it from every group.")
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    } else {
                        Text("Channel order applies inside each group.")
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    }
                    Button("Reset playlist layout") {
                        draft = LiveChannelLayout()
                        query = ""
                        refresh()
                    }
                    .buttonStyle(ChipButtonStyle(selected: false))
                    TextField("Find a group or channel", text: $query)
                        .focused($focus, equals: .search)
                        .padding(Theme.Space.sm)
                        .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                    if entries.isEmpty {
                        Text("No matching groups or channels.").font(Theme.Typography.body)
                    }
                    ForEach(entries) { item in
                        row(item)
                    }
                }
                .padding(Theme.Space.sm)
            }
        }
        .onAppear { refresh(); focus = .groups }
        .onValueChange(of: query) { _ in refresh() }
        #if os(tvOS) || os(macOS)
        .onExitCommand {
            if focus == .search { focus = groups ? .groups : .channels } else { cancel() }
        }
        #endif
    }

    private func changeSection(_ showGroups: Bool) {
        groups = showGroups
        query = ""
        refresh()
    }

    /// Row visibility does not affect membership in editor search. Rebuild only for a
    /// new section, query, sort or reset, never for each press of Select.
    private func refresh() {
        entries = playlist.entries(groups: groups, layout: draft, query: query)
    }

    private var orderButton: some View {
        let order = groups ? draft.groupOrder : draft.channelOrder
        let title: LocalizedStringKey = groups ? "Group order" : "Channel order"
        let value: LocalizedStringKey = draft.hasMoves(groups: groups) ? "Custom order" : order.title
        return Button { sorting = true } label: {
            HStack {
                Label(title, systemImage: "arrow.up.arrow.down")
                Text(value)
            }
        }
        .buttonStyle(ChipButtonStyle(selected: false))
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(value))
        .confirmationDialog(title, isPresented: $sorting, titleVisibility: .visible) {
            ForEach(LiveChannelLayout.Order.allCases, id: \.self) { value in
                Button(value.title) {
                    if groups { draft.groupOrder = value } else { draft.channelOrder = value }
                    refresh()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func row(_ item: Playlist.Entry) -> some View {
        let hidden = groups ? draft.hidesGroup(item.id) : draft.hidesChannel(item.id)
        let label = LiveChannelEntryLabel(name: item.name, hidden: hidden, hiddenByGroup: item.hiddenByGroup)
        return HStack(spacing: Theme.Space.sm) {
            Button {
                if groups { draft.toggleGroup(item.id) } else { draft.toggleChannel(item.id) }
            } label: { label }
            .buttonStyle(.bordered)
            .focused($focus, equals: .row(item.id))
            .accessibilityLabel(Text(verbatim: item.name))
            .accessibilityValue(Text(label.status))
            .accessibilityHint(hidden ? Text("Show") : Text("Hide"))
            Button {
                draft.moveFirst(item.id, groups: groups)
                refresh()
                focus = .row(item.id)
            } label: {
                Image(systemName: "arrow.up.to.line").frame(minWidth: 44, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .focused($focus, equals: .move(item.id))
            .accessibilityLabel(Text("Move \(item.name) to top"))
            .help(Text("Move to top"))
        }
    }
}

struct LiveChannelEntryLabel: View {
    let name: String
    let hidden: Bool
    let hiddenByGroup: Bool

    var status: LocalizedStringKey {
        hidden ? "Hidden" : (hiddenByGroup ? "Hidden by group" : "Shown")
    }

    var body: some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: hidden || hiddenByGroup ? "eye.slash" : "eye").accessibilityHidden(true)
            Text(verbatim: name).font(Theme.Typography.body).lineLimit(2)
            Spacer(minLength: Theme.Space.xs)
            Text(status).font(Theme.Typography.label).lineLimit(2)
        }
        .padding(.vertical, Theme.Space.xs)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
}

private extension LiveChannelLayout.Order {
    var title: LocalizedStringKey {
        switch self {
        case .playlist: return "Playlist order"
        case .ascending: return "Name A–Z"
        case .descending: return "Name Z–A"
        }
    }
}
