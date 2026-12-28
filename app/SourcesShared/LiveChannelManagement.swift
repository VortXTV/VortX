import SwiftUI
import Combine

/// The editor uses the complete inventory. Everything that can select a channel uses the
/// projection instead, including the capability checked again by delayed playback actions.
struct LiveStationCatalogue {
    let id = UUID()
    let alternatives = LiveAlternativeIndex()
    let agenda = LiveAlternativeIndex(includeEvents: true)
    private let search = Search()

    private final class Search {
        var last: (String, [LiveStationBoard.Listing])?
        var revision: UUID?
        var allowed = Set<String>()
    }

    @MainActor func shelf(_ source: LiveStationShelf.Source) -> LiveStationBoard.Rail? {
        switch source {
        case .home: return visible.homeRow
        case .provider(let rawID):
            let id = "rail." + LiveGuideChannel.digest(rawID)
            return visible.rows.first { $0.id == id }
        case .search(let text):
            let core = CoreBridge.shared
            if search.revision != core.installedSearchRevision {
                var grants: [String: (String) -> Bool] = [:]
                for addon in core.addons {
                    guard let choice = core.installedSearchChoice(for: addon.transportUrl), !choice.explicitOnly else { continue }
                    for catalog in addon.manifest.catalogs where LiveTypes.contains(catalog.type) && choice.allows(catalog.type) {
                        let key = "rail." + LiveGuideChannel.digest("\(addon.transportUrl)|\(catalog.type)|\(catalog.id)")
                        grants[key] = choice.allows
                    }
                }
                search.allowed = visible.searchableKeys { _, group, type in grants[group]?(type) == true }
                search.last = nil
                search.revision = core.installedSearchRevision
            }
            if search.last?.0 != text { search.last = (text, visible.search(text, allowed: search.allowed)) }
            guard let items = search.last?.1, !items.isEmpty else { return nil }
            return .init(id: "live.search", title: String(localized: "Live TV"), items: items)
        }
    }
    let complete: LiveStationBoard
    let visible: LiveStationBoard
    let layouts: [String: LiveChannelLayout]
    let revision: UUID
    var unavailable = Set<String>()
    var groupRepair: LiveChannelLayout.Scope?

    /// During a partial refresh, a missing station may belong to a hidden rail. Leave
    /// its reminder saved and dormant until the viewer can see the exact listing again.
    func allowsReminder(_ key: String) -> Bool {
        !visible.hiddenKeys.contains(key) &&
            (visible.byKey[key] != nil || (!visible.requiresProvider && !layouts.values.contains(where: \.filtersVisibility)))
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
        let sources = Dictionary(grouping: complete.rows.filter { !unavailable.contains($0.id) }, by: \.playlist)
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
    private var ignored = Set<String>()
    private var disabled = Set<String>()
    private var adult = false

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
                a.type == b.type && a.engineIndex == b.engineIndex && a.pageGeneration == b.pageGeneration && a.pageFailed == b.pageFailed &&
                a.pageIncomplete == b.pageIncomplete && sameBuffer(a.items, b.items)
        }
    }

    /// Before PIN approval the chooser receives no playlist names or membership.
    func lockChoices(_ access: LiveStationAccess) -> [String] {
        guard access.canBrowseGuide, let policy = LiveStationPrivacy.current else { return [] }
        let installed = CoreBridge.shared.addons.map { LiveGuideChannel.digest($0.transportUrl) }
        let rows = access.catalogue != nil ? Set(raw?.rows.map(\.playlist) ?? []) : []
        return policy.editorSources(available: installed.filter(rows.contains))
    }

    func lockEditor(_ challenge: LivePINRequest, playlist: String) -> LiveStationCatalogue.Playlist? {
        guard challenge.permits(.playlist(playlist)) else { return nil }
        let groups = raw?.rows.filter { $0.playlist == playlist } ?? []
        if LiveStationAccess().catalogue != nil, !groups.isEmpty, Set(groups.map(\.id)).count == groups.count,
           let addon = CoreBridge.shared.addons.first(where: { LiveGuideChannel.digest($0.transportUrl) == playlist }) {
            return .init(id: playlist, name: addon.manifest.name, groups: groups, declared: [])
        }
        guard challenge.previous?.playlists[playlist] != nil else { return nil }
        return .init(id: playlist, name: String(localized: "Unavailable playlist"), groups: [], declared: [])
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
        let pending = CatalogPrefsStore.hidden()
        let excluded = ProfileStore.activeDisabledAddons()
        let canEdit = access.allowsAlternatives
        if let cached, cached.revision == live.layoutRevision, Self.sameBuffer(installed, addons),
           pending == ignored, excluded == disabled, adult == canEdit { return cached }
        // A roster publication can remove a source before the replacement rows arrive.
        guard raw.sourcesAvailable(in: addons.map(\.transportUrl)) else { return nil }
        var layouts: [String: LiveChannelLayout] = [:]
        for id in raw.layoutSources(in: addons) {
            guard let scope = access.layoutScope(for: id),
                  let layout = live.layout(for: scope, current: {
                      access.isCurrent && !ProfileStore.shared.needsPicker &&
                          Self.sameBuffer(addons, CoreBridge.shared.addons)
                  }) else { return nil }
            if layout != LiveChannelLayout() { layouts[id] = canEdit ? layout : layout.withoutPersonalLabels }
        }
        let blocked = Set(source.compactMap { row -> String? in
            let base = LiveGuideChannel.base(of: row)
            guard pending.contains(row.id) || excluded.contains(ProfileAddonPreferencesPolicy.identity(base)) else { return nil }
            return "rail." + LiveGuideChannel.digest(row.id)
        })
        var groups = LiveStationGroups()
        var groupRepair: LiveChannelLayout.Scope?
        if canEdit, let scope = access.layoutScope(for: LiveStationGroups.partition) {
            if let saved = live.groups(for: scope, current: { access.allowsAlternatives }) {
                groups = saved
            } else {
                groupRepair = scope
            }
        }
        let policy = LiveStationPrivacy.current
        var pageable = Set<String>()
        if let policy, policy.playlists.values.contains(where: { !$0.groups.isEmpty }) {
            for row in source where CoreBridge.shared.canLoadHomeWatchPage(row) {
                pageable.insert("rail." + LiveGuideChannel.digest(row.id))
            }
        }
        let permitted = raw.protected(by: policy, pageable: pageable, unavailable: blocked,
                                      installed: addons, previous: LiveStationPrivacy.shared.previous).applying([:])
        let visible = permitted.applying(layouts, groups: groups, unavailable: blocked)
        let snapshot = LiveStationCatalogue(complete: permitted, visible: visible, layouts: layouts,
                                             revision: live.layoutRevision, unavailable: blocked, groupRepair: groupRepair)
        guard access.isCurrent, canEdit == access.allowsAlternatives else { return nil }
        installed = addons
        ignored = pending
        disabled = excluded
        adult = canEdit
        cached = snapshot
        return snapshot
    }
}

extension LiveStationCatalogue.Playlist {
    struct Entry: Identifiable {
        let id: String
        let original: String
        var name: String
        let hiddenByGroup: Bool
        let linear: Bool
        let ordinal: Int
        var duplicate = false

        var title: String {
            let text = LiveAgendaCaption.safe(name)
            return duplicate ? "\(ordinal) · \(text)" : text
        }
    }

    /// Compare exactly the membership presented for editing. A refresh with identical
    /// content is fine, but changed membership or a replacement source needs a fresh draft.
    func matches(_ other: Self) -> Bool {
        guard id == other.id, known == other.known, name == other.name,
              groups.count == other.groups.count else { return false }
        return zip(groups, other.groups).allSatisfy { lhs, rhs in
            lhs.id == rhs.id && lhs.title == rhs.title && lhs.items.count == rhs.items.count &&
                zip(lhs.items, rhs.items).allSatisfy { $0.channel == $1.channel && $0.name == $1.name }
        }
    }

    /// Include hidden items in editor search. An individual station can occur in several rails.
    func entries(groups showGroups: Bool, layout: LiveChannelLayout, query: String) -> [Entry] {
        var rows: [Entry] = []
        if showGroups {
            for (index, group) in groups.enumerated() {
                rows.append(Entry(id: group.id, original: group.title, name: layout.title(group.id, original: group.title),
                                  hiddenByGroup: false, linear: false, ordinal: index + 1))
            }
        } else {
            // Follow the first visible alias. A private alias on a hidden group
            // must never become an alternate search term for a visible station.
            let shown = groups.filter { !layout.hidesGroup($0.id) }
            var names: [String: String] = [:]
            for group in layout.arranged(shown, groups: true, by: { layout.title($0.id, original: $0.title) }) {
                for item in group.items where names[item.id] == nil { names[item.id] = item.name }
            }
            for (index, station) in stations.enumerated() {
                let original = names[station.id] ?? station.name
                let linear = station.channel.isLinearStation
                let name = linear ? layout.title(station.id, original: original) : original
                rows.append(Entry(id: station.id, original: original, name: name, hiddenByGroup: names[station.id] == nil,
                                  linear: linear, ordinal: index + 1))
            }
        }
        var counts: [String: Int] = [:]
        for row in rows { counts[LiveChannelLayout.folded(row.name), default: 0] += 1 }
        for index in rows.indices {
            rows[index].duplicate = counts[LiveChannelLayout.folded(rows[index].name), default: 0] > 1
        }
        let arranged = layout.arranged(rows, groups: showGroups, by: { $0.name })
        return matching(arranged, layout: layout, query: query)
    }

    func matching(_ rows: [Entry], layout: LiveChannelLayout, query: String) -> [Entry] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return rows }
        return rows.filter {
            $0.name.localizedStandardContains(text) || $0.original.localizedStandardContains(text) ||
                layout.explicit[$0.id].map { String($0) == text } == true
        }
    }

    /// Compare with the original label, even when revising an existing prefix.
    func preview(_ rows: [Entry], layout: LiveChannelLayout, prefix: String) -> [Entry] {
        var next = layout
        next.prefix = prefix
        var result: [Entry] = []
        for var row in rows where row.linear && !row.hiddenByGroup && !layout.hidesChannel(row.id) && layout.alias(row.id) == nil {
            row.name = next.title(row.id, original: row.original)
            if row.name != row.original { result.append(row) }
            if result.count == 6 { break }
        }
        return result
    }

    /// Reserve even hidden provider and manual numbers. Automatic shortcuts
    /// are free to move and recover their original slot on reset.
    func permits(_ edits: LiveChannelLayout, in catalogue: LiveStationCatalogue) -> Bool {
        let prior = catalogue.layouts[id] ?? LiveChannelLayout()
        let changed = edits.explicit.filter { prior.explicit[$0.key] != $0.value }
        guard !changed.isEmpty else { return true }
        let taken = Set(catalogue.layouts.filter { $0.key != id }.flatMap { $0.value.explicit.values })
        let inventory = Set(stations.filter { $0.channel.isLinearStation }.map(\.id))
        let lineup = LiveChannelNumbers.lineup(catalogue.complete.channels, explicit: edits.explicit)
        return Set(edits.explicit.values).count == edits.explicit.count && changed.allSatisfy {
            inventory.contains($0.key) && !taken.contains($0.value) &&
                !catalogue.complete.disputedStations.contains($0.key) && lineup.byKey[$0.key] == $0.value
        }
    }
}

private struct LiveChannelEditRequest: Identifiable {
    let id = UUID()
    let access: LiveStationAccess
    let catalogue: LiveStationCatalogue
    let playlists: [LiveStationCatalogue.Playlist]
    let favourites: [String]
    var revision: UUID { catalogue.revision }
    var layouts: [String: LiveChannelLayout] { catalogue.layouts }

    @MainActor func permits(_ playlist: String) -> Bool {
        let core = CoreBridge.shared
        return !LiveStationPrivacy.settingsLocked && access.canBrowseGuide && access.allowsAlternatives &&
            core.addons.contains { LiveGuideChannel.digest($0.transportUrl) == playlist } &&
            core.liveBoardRows.contains { LiveGuideChannel.digest(LiveGuideChannel.base(of: $0)) == playlist }
    }
}

/// Keep recovery reachable when unreadable hiding rules prevent rendering the board.
/// A partial load or a missing provider is never itself a reason to reset anything.
struct LiveStationRepairButton: View {
    var group: LiveChannelLayout.Scope?
    @State private var target: LiveChannelLayout.Scope?
    @State private var failed = false

    @MainActor private func damaged(in access: LiveStationAccess) -> LiveChannelLayout.Scope? {
        let live = LiveTVPreferences.shared
        if let group {
            return live.needsRepair(group, current: { access.allowsAlternatives }) ? group : nil
        }
        for addon in CoreBridge.shared.addons {
            let key = LiveGuideChannel.digest(addon.transportUrl)
            if let scope = access.layoutScope(for: key), live.needsRepair(scope, current: { access.allowsAlternatives }) {
                return scope
            }
        }
        return nil
    }

    var body: some View {
        let access = LiveStationAccess()
        if !LiveStationPrivacy.settingsLocked, access.allowsAlternatives, let scope = damaged(in: access) {
            Button("Reset unreadable channel settings") { target = scope }
                .buttonStyle(ChipButtonStyle(selected: false))
                .confirmationDialog("Reset unreadable channel settings?", isPresented: Binding(
                    get: { target != nil }, set: { if !$0 { target = nil } }
                ), titleVisibility: .visible, presenting: target) { selected in
                    Button("Reset", role: .destructive) {
                        failed = !LiveTVPreferences.shared.repair(selected, current: { !LiveStationPrivacy.settingsLocked && access.allowsAlternatives })
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("Only the damaged settings for this profile will be removed. Previously hidden channels may appear again. Favourites and reminders stay unchanged.")
                }
                .alert("Couldn’t save channel changes. Reopen Manage channels and try again.", isPresented: $failed) {
                    Button("Done", role: .cancel) {}
                }
        }
    }
}

struct LiveChannelManagementButton: View {
    @State private var editing: LiveChannelEditRequest?
    @State private var unavailable = false

    var body: some View {
        let access = LiveStationAccess()
        if access.canBrowseGuide { LiveStationLockButton() }
        if access.canBrowseGuide && access.allowsAlternatives && !LiveStationPrivacy.settingsLocked {
            if let scope = access.catalogue?.groupRepair { LiveStationRepairButton(group: scope) }
            Button {
                guard !LiveStationPrivacy.settingsLocked, access.canBrowseGuide, access.allowsAlternatives, let catalogue = access.catalogue else { unavailable = true; return }
                let playlists = catalogue.playlists
                guard !playlists.isEmpty else { unavailable = true; return }
                editing = LiveChannelEditRequest(access: access, catalogue: catalogue, playlists: playlists,
                                                 favourites: LiveTVPreferences.shared.favourites)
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
    @State private var managingGroups = false

    var body: some View {
        let playlist = request.playlists.first { $0.id == selection }
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            if !request.access.canBrowseGuide || !request.access.allowsAlternatives ||
                live.layoutRevision != request.revision || request.access.catalogue?.id != request.catalogue.id ||
                (managingGroups && live.favourites != request.favourites) {
                Text("The channel list has changed. Open Live TV to choose a channel.")
                Button("Done") { dismiss() }
            } else if managingGroups {
                LiveStationGroupEditor(board: request.catalogue.visible, favourites: request.favourites,
                                       cancel: { managingGroups = false }, save: saveGroups)
            } else if let playlist {
                LivePlaylistEditor(playlist: playlist, catalogue: request.catalogue,
                                   cancel: { selection = nil }, save: { save($0, for: playlist.id) })
                    .id(playlist.id)
            } else {
                HStack {
                    Text("Manage channels").font(Theme.Typography.sectionTitle)
                    Spacer()
                    Button("Cancel") { dismiss() }
                }
                ScrollView {
                    LazyVStack(spacing: Theme.Space.sm) {
                        Button { managingGroups = true } label: {
                            Label("My groups, favourites and Home", systemImage: "rectangle.stack")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .buttonStyle(.bordered)
                        .disabled(request.catalogue.groupRepair != nil)
                        Text("Choose a playlist").font(Theme.Typography.cardTitle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, Theme.Space.sm)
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

    private func saveGroups(_ next: LiveStationGroups) {
        guard let scope = request.access.layoutScope(for: LiveStationGroups.partition),
              live.saveGroups(next, replacing: request.catalogue.visible.collections, scope: scope, current: {
                  request.access.allowsAlternatives && live.favourites == request.favourites &&
                      request.access.catalogue?.id == request.catalogue.id
              }) else { failed = true; return }
        dismiss()
    }

    private func save(_ next: LiveChannelLayout, for playlist: String) {
        guard request.revision == live.layoutRevision, request.permits(playlist),
              let opened = request.playlists.first(where: { $0.id == playlist }),
              let fresh = request.access.catalogue, let current = fresh.playlists.first(where: { $0.id == playlist }),
              opened.matches(current), current.permits(next, in: fresh),
              let scope = request.access.layoutScope(for: playlist),
              live.save(next, replacing: request.layouts[playlist] ?? LiveChannelLayout(), for: scope,
                        current: { request.permits(playlist) }) else { failed = true; return }
        dismiss()
    }
}

private struct LivePlaylistEditor: View {
    typealias Playlist = LiveStationCatalogue.Playlist
    let playlist: Playlist
    let catalogue: LiveStationCatalogue
    let cancel: () -> Void
    let save: (LiveChannelLayout) -> Void
    @State private var draft: LiveChannelLayout
    @State private var undo: LiveChannelLayout?
    @State private var groups = true
    @State private var sorting = false
    @State private var query = ""
    @State private var inventory: [Playlist.Entry] = []
    @State private var entries: [Playlist.Entry] = []
    @State private var appliedQuery = ""
    @State private var visibleCount = 100
    @State private var selecting = false
    @State private var selection = Set<String>()
    @State private var editing: Playlist.Entry?
    @State private var stripping = false
    private enum Focus: Hashable { case groups, channels, search, row(String), move(String), edit(String), prefix }
    @FocusState private var focus: Focus?

    init(playlist: Playlist, catalogue: LiveStationCatalogue, cancel: @escaping () -> Void,
         save: @escaping (LiveChannelLayout) -> Void) {
        self.playlist = playlist
        self.catalogue = catalogue
        _draft = State(initialValue: catalogue.layouts[playlist.id] ?? LiveChannelLayout())
        self.cancel = cancel
        self.save = save
    }

    var body: some View {
        if let editing {
            LiveStationLabelEditor(item: editing, playlist: playlist, catalogue: catalogue, layout: draft, inventory: inventory,
                                   cancel: { closeEditor(editing.id) }, apply: { next in
                apply(next)
                closeEditor(editing.id)
            })
        } else if stripping {
            LiveStationLabelEditor(item: nil, playlist: playlist, catalogue: catalogue, layout: draft, inventory: inventory,
                                   cancel: { stripping = false; focus = .prefix }, apply: { next in
                apply(next)
                stripping = false
                focus = .prefix
            })
        } else {
            browser
        }
    }

    private var browser: some View {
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
                    actions
                    if groups {
                        Button {
                            undo = draft
                            draft.setHideNew(!draft.hideNew, current: playlist.known)
                        } label: {
                            Label("Hide new groups", systemImage: draft.hideNew ? "checkmark.square.fill" : "square")
                        }
                        .buttonStyle(ChipButtonStyle(selected: draft.hideNew))
                        .accessibilityValue(draft.hideNew ? Text("On") : Text("Off"))
                        Text("Channels in another visible group stay listed. Hide a channel to remove it from every group.")
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    } else {
                        Button { stripping = true } label: {
                            Label("Remove a name prefix", systemImage: "textformat")
                        }
                        .buttonStyle(ChipButtonStyle(selected: draft.prefix != nil)).focused($focus, equals: .prefix)
                        Text("Channel order applies inside each group.")
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    }
                    TextField("Find a group or channel", text: $query)
                        .focused($focus, equals: .search)
                        .padding(Theme.Space.sm)
                        .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                    if selecting { batchActions }
                    if entries.isEmpty {
                        Text("No matching groups or channels.").font(Theme.Typography.body)
                    }
                    ForEach(entries.prefix(visibleCount)) { item in row(item) }
                    if entries.count > visibleCount {
                        Button("Show more") { visibleCount += 100 }.buttonStyle(.bordered)
                    }
                }
                .padding(Theme.Space.sm)
            }
        }
        .onAppear {
            if inventory.isEmpty { refresh() }
            if focus == nil { focus = groups ? .groups : .channels }
        }
        .task(id: query) {
            guard appliedQuery != query else { return }
            if !query.isEmpty { try? await Task.sleep(nanoseconds: 180_000_000) }
            guard !Task.isCancelled else { return }
            filter()
        }
        #if os(tvOS) || os(macOS)
        .onExitCommand {
            if focus == .search { focus = groups ? .groups : .channels }
            else if selecting { clearSelection() }
            else { cancel() }
        }
        #endif
    }

    private var actions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) {
                Button(selecting ? "End selection" : "Select") {
                    if selecting { clearSelection() } else { selecting = true }
                }
                .buttonStyle(ChipButtonStyle(selected: selecting))
                if let undo {
                    Button("Undo") { draft = undo; self.undo = nil; clearSelection(); refresh() }
                        .buttonStyle(ChipButtonStyle(selected: false))
                }
                orderButton
                Button("Reset playlist layout") {
                    apply(LiveChannelLayout())
                    query = ""
                    clearSelection()
                }
                .buttonStyle(ChipButtonStyle(selected: false))
            }
            .padding(.vertical, Theme.Space.xs)
        }
    }

    private var batchActions: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text("\(selection.count) selected").font(Theme.Typography.label)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) {
                    Button("Select all matches") { selection = Set(entries.map(\.id)) }
                        .disabled(appliedQuery != query || entries.isEmpty || entries.count > 8_000)
                    Button("Clear") { selection = [] }.disabled(selection.isEmpty)
                    Button("Show") { setHidden(false) }.disabled(selection.isEmpty)
                    Button("Hide") { setHidden(true) }.disabled(selection.isEmpty)
                }
                .buttonStyle(.bordered)
                .padding(.vertical, Theme.Space.xs)
            }
            if entries.count > 8_000 {
                Text("Narrow your search to select up to 8,000 items at a time.").font(Theme.Typography.label)
            }
        }
    }

    private func setHidden(_ hidden: Bool) {
        undo = draft
        draft.setHidden(hidden, keys: selection, groups: groups)
        clearSelection()
    }

    private func clearSelection() {
        selecting = false
        selection.removeAll()
    }

    private func apply(_ next: LiveChannelLayout) {
        if draft != next { undo = draft; draft = next }
        refresh()
    }

    private func closeEditor(_ key: String) {
        editing = nil
        focus = entries.contains(where: { $0.id == key }) ? .edit(key) : .search
    }

    private func changeSection(_ showGroups: Bool) {
        groups = showGroups
        query = ""
        clearSelection()
        refresh()
    }

    private func refresh() {
        inventory = playlist.entries(groups: groups, layout: draft, query: "")
        filter()
    }

    private func filter() {
        appliedQuery = query
        visibleCount = 100
        entries = playlist.matching(inventory, layout: draft, query: query)
    }

    private var orderButton: some View {
        let order = groups ? draft.groupOrder : draft.channelOrder
        let title: LocalizedStringKey = groups ? "Group order" : "Channel order"
        let value: LocalizedStringKey = draft.hasMoves(groups: groups) ? "Custom order" : order.title
        return Button { sorting = true } label: {
            HStack { Label(title, systemImage: "arrow.up.arrow.down"); Text(value) }
        }
        .buttonStyle(ChipButtonStyle(selected: false))
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text(value))
        .confirmationDialog(title, isPresented: $sorting, titleVisibility: .visible) {
            ForEach(LiveChannelLayout.Order.allCases, id: \.self) { value in
                Button(value.title) {
                    undo = draft
                    if groups { draft.groupOrder = value } else { draft.channelOrder = value }
                    refresh()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func row(_ item: Playlist.Entry) -> some View {
        let hidden = groups ? draft.hidesGroup(item.id) : draft.hidesChannel(item.id)
        let name = draft.explicit[item.id].map { "\($0) · \(item.title)" } ?? item.title
        let label = LiveChannelEntryLabel(name: name, hidden: hidden, hiddenByGroup: item.hiddenByGroup)
        let selected = selection.contains(item.id)
        return HStack(spacing: Theme.Space.sm) {
            Button {
                if selecting {
                    if selected { selection.remove(item.id) }
                    else if selection.count < 8_000 { selection.insert(item.id) }
                } else {
                    undo = draft
                    if groups { draft.toggleGroup(item.id) } else { draft.toggleChannel(item.id) }
                }
            } label: {
                if selecting { Image(systemName: selected ? "checkmark.square.fill" : "square") }
                label
            }
            .buttonStyle(.bordered)
            .focused($focus, equals: .row(item.id))
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityValue(Text(label.status))
            .accessibilityAddTraits(selecting && selected ? .isSelected : [])
            .accessibilityHint(selecting ? Text("Select") : (hidden ? Text("Show") : Text("Hide")))
            if !selecting {
                if groups || item.linear {
                    Button { editing = item } label: {
                        Image(systemName: "pencil").frame(minWidth: 44, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .focused($focus, equals: .edit(item.id))
                    .accessibilityLabel(Text("Edit \(name)"))
                    .help(Text("Edit"))
                }
                Button {
                    undo = draft
                    draft.moveFirst(item.id, groups: groups)
                    refresh()
                    focus = .row(item.id)
                } label: {
                    Image(systemName: "arrow.up.to.line").frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .focused($focus, equals: .move(item.id))
                .accessibilityLabel(Text("Move \(name) to top"))
                .help(Text("Move to top"))
            }
        }
    }
}

private struct LiveStationLabelEditor: View {
    typealias Playlist = LiveStationCatalogue.Playlist
    let item: Playlist.Entry?
    let playlist: Playlist
    let catalogue: LiveStationCatalogue
    let layout: LiveChannelLayout
    let inventory: [Playlist.Entry]
    let cancel: () -> Void
    let apply: (LiveChannelLayout) -> Void
    @State private var name = ""
    @State private var number = ""
    @State private var samples: [Playlist.Entry] = []
    @State private var issue: LocalizedStringKey?
    @FocusState private var fieldFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            HStack {
                Button("Cancel", action: cancel)
                Spacer()
                Button("Apply", action: submit).buttonStyle(ChipButtonStyle(selected: true))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    if let item {
                        Text(verbatim: LiveAgendaCaption.safe(item.original))
                            .font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                        TextField("Local name", text: $name)
                            .padding(Theme.Space.sm)
                            .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                            .focused($fieldFocused)
                        if item.linear {
                            TextField("Channel number (1–9999)", text: $number)
                                #if os(iOS)
                                .keyboardType(.numberPad)
                                #endif
                                .padding(Theme.Space.sm)
                                .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                            Text("Use a unique number from 1 to 9999. Automatic shortcuts may move.")
                                .font(Theme.Typography.label)
                        }
                        Text("Leave a field empty to use its default.").font(Theme.Typography.label)
                    } else {
                        Text("Remove a name prefix").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                        TextField("Prefix to remove", text: $name)
                            .padding(Theme.Space.sm)
                            .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                            .focused($fieldFocused)
                        Text("Only matching channel names change. Your own names take priority.")
                            .font(Theme.Typography.label)
                        preview
                    }
                    if let issue { Text(issue).font(Theme.Typography.body).accessibilityAddTraits(.isHeader) }
                    Button("Restore defaults") { name = ""; number = ""; issue = nil }
                        .buttonStyle(.bordered)
                }
                .padding(Theme.Space.sm)
            }
        }
        .onAppear {
            if let item {
                name = layout.alias(item.id) ?? ""
                number = layout.explicit[item.id].map(String.init) ?? ""
            } else { name = layout.prefix ?? "" }
        }
        .task(id: name) {
            guard item == nil, let prefix = LiveChannelLayout.label(name) else { samples = []; return }
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            samples = playlist.preview(inventory, layout: layout, prefix: prefix)
        }
        #if os(tvOS) || os(macOS)
        .onExitCommand { if fieldFocused { fieldFocused = false } else { cancel() } }
        #endif
    }

    @ViewBuilder private var preview: some View {
        if LiveChannelLayout.label(name) != nil {
            Text("Preview").font(Theme.Typography.cardTitle)
            if samples.isEmpty { Text("No matching channels.").font(Theme.Typography.label) }
            ForEach(samples) { row in
                Text(verbatim: "\(LiveAgendaCaption.safe(row.original)) → \(LiveAgendaCaption.safe(row.name))")
                    .font(Theme.Typography.body)
            }
        }
    }

    private func submit() {
        var next = layout
        let value = LiveChannelLayout.label(name)
        guard name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || value != nil else {
            issue = "Choose a plain name of up to 80 characters without links or credentials."
            return
        }
        guard let item else { next.prefix = value; apply(next); return }
        if let value, value != layout.alias(item.id) {
            let folded = LiveChannelLayout.folded(value)
            guard !inventory.contains(where: { $0.id != item.id && LiveChannelLayout.folded($0.name) == folded }) else {
                issue = "That name is already in use."
                return
            }
        }
        next.setName(value, for: item.id)
        if item.linear {
            let text = number.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { next.setNumber(nil, for: item.id) }
            else {
                guard text.utf8.count <= 4, text.utf8.allSatisfy({ (48...57).contains($0) }),
                      let n = Int(text), (1...9999).contains(n) else {
                    issue = "Enter a number from 1 to 9999."
                    return
                }
                next.setNumber(n, for: item.id)
                guard playlist.permits(next, in: catalogue) else {
                    issue = "That number is unavailable. Choose another number."
                    return
                }
            }
        }
        apply(next)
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
