import SwiftUI

/// Give each visit a fresh identity, including a return to a previously opened station.
/// A backup always carries the original primary, never a transitive chain of links.
struct LiveStationRoute: Equatable {
    let id = UUID()
    let channel: LiveGuideChannel
    let primary: LiveGuideChannel?
    var authorization: LiveAlternativeAuthorization?
}

/// The detail and source chooser can stay open after the picker has gone away.
/// Recheck parental controls and pending visibility edits before any delayed action.
struct LiveAlternativeAuthorization: Equatable {
    let revision: UUID
    let hidden: Set<String>
    let disabled: Set<String>

    @MainActor func allows(_ access: LiveStationAccess, backup: Bool) -> Bool {
        access.allowsAlternatives && (!backup || LiveTVPreferences.shared.alternativeRevision == revision) &&
            hidden == CatalogPrefsStore.hidden() && disabled == ProfileStore.activeDisabledAddons()
    }
}

/// Build once when a viewer opens the picker. Never look up channels by name, number or
/// provider-free ID. A station appearing on multiple rails is still one selectable item.
struct LiveAlternativeDirectory {
    struct Entry: Identifiable, Equatable {
        let channel: LiveGuideChannel
        let detail: String
        var id: String { channel.key }
    }

    private(set) var entries: [Entry] = []
    private(set) var byKey: [String: Entry] = [:]
    private(set) var groups: Set<String> = []

    init(board: LiveStationBoard, installed: [CoreDescriptor], hidden: Set<String>, disabled: Set<String>,
         includeEvents: Bool = false) {
        let sources = Dictionary(grouping: installed, by: { LiveGuideChannel.digest($0.transportUrl) })
        var groups: [String: String] = [:]
        var disputed = Set<String>()
        for (playlist, records) in sources {
            guard records.count == 1, let source = records.first, source.providesMeta, source.providesStreams,
                  !disabled.contains(ProfileAddonPreferencesPolicy.identity(source.transportUrl)) else { continue }
            for catalog in source.manifest.catalogs where LiveTypes.contains(catalog.type) {
                let key = "\(source.transportUrl)|\(catalog.type)|\(catalog.id)"
                let group = "rail." + LiveGuideChannel.digest(key)
                guard catalog.permitsHome, !hidden.contains(key), groups[group] == nil else {
                    disputed.insert(group)
                    continue
                }
                groups[group] = playlist
            }
        }
        for group in board.rows {
            guard !disputed.contains(group.id), groups[group.id] == group.playlist,
                  let source = sources[group.playlist]?.first else { continue }
            self.groups.insert(group.id)
            for item in group.items {
                let station = item.channel
                guard byKey[item.id] == nil, !board.disputedStations.contains(item.id),
                      station.isLinearStation || (includeEvents && station.isEventListing), !station.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !station.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      station.addonBase.utf8.elementsEqual(source.transportUrl.utf8),
                      Self.canResolve(station, with: source),
                      let visible = board.byKey[item.id], visible.channel == station,
                      visible.name == item.name else { continue }
                // The ordinal distinguishes even identical station, playlist and group names.
                let detail = "\(entries.count + 1) · \(source.manifest.name) · \(group.title)"
                let entry = Entry(channel: station, detail: detail)
                entries.append(entry)
                byKey[item.id] = entry
            }
        }
    }

    /// An installation can support movies while listing channels for other sources.
    /// Both requests made by the bound Live detail must match this particular station.
    private static func canResolve(_ station: LiveGuideChannel, with source: CoreDescriptor) -> Bool {
        let manifest = source.manifest
        func matches(_ type: String) -> Bool { type.utf8.elementsEqual(station.type.utf8) }
        guard let resources = manifest.resources, manifest.types?.contains(where: matches) != false else { return false }
        func supports(_ name: String) -> Bool {
            resources.contains { resource in
                guard resource.name == name, !resource.invalidTypes,
                      resource.types?.contains(where: matches) != false else { return false }
                guard let prefixes = resource.idPrefixes ?? manifest.idPrefixes else { return true }
                return prefixes.contains { !$0.isEmpty && station.id.utf8.starts(with: $0.utf8) }
            }
        }
        return supports("meta") && supports("stream")
    }

    func search(_ query: String, excluding primary: String) -> [Entry] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return entries.filter {
            $0.id != primary && (text.isEmpty || $0.channel.matchesLabel(text) ||
                                 $0.detail.localizedStandardContains(text))
        }
    }
}

final class LiveAlternativeIndex {
    private let includeEvents: Bool

    init(includeEvents: Bool = false) { self.includeEvents = includeEvents }

    private var cached: (hidden: Set<String>, disabled: Set<String>, directory: LiveAlternativeDirectory)?

    @MainActor func directory(for board: LiveStationBoard, hidden: Set<String>, disabled: Set<String>) -> LiveAlternativeDirectory {
        if let cached, cached.hidden == hidden, cached.disabled == disabled { return cached.directory }
        let result = LiveAlternativeDirectory(board: board, installed: CoreBridge.shared.addons, hidden: hidden,
                                              disabled: disabled, includeEvents: includeEvents)
        cached = (hidden, disabled, result)
        return result
    }
}

struct LiveAlternativeList {
    typealias Entry = LiveAlternativeDirectory.Entry
    let directory: LiveAlternativeDirectory
    let primary: Entry
    let current: Entry
    let saved: [String]
    let choices: [Entry]

    init?(directory: LiveAlternativeDirectory, primary: LiveGuideChannel, current: LiveGuideChannel, saved: [String]) {
        guard let root = directory.byKey[primary.key], root.channel == primary,
              let playing = directory.byKey[current.key], playing.channel == current,
              Set(saved).count == saved.count, !saved.contains(root.id),
              playing == root || saved.contains(playing.id) else { return nil }
        self.directory = directory
        self.primary = root
        self.current = playing
        self.saved = saved
        choices = ([root.id] + saved).compactMap { $0 == playing.id ? nil : directory.byKey[$0] }
    }

    /// Dormant links survive unrelated edits but can be removed without exposing hidden names.
    func permitsEdit(_ keys: [String]) -> Bool {
        let existing = Set(saved)
        return Set(keys).count == keys.count && !keys.contains(primary.id) &&
            keys.allSatisfy { existing.contains($0) || directory.byKey[$0] != nil }
    }

    func open(_ key: String, current fresh: () -> Self?, leave: () -> Void, select: (LiveStationRoute) -> Void) -> Bool {
        guard let selected = choices.first(where: { $0.id == key }) else { return false }
        func permitted() -> Bool {
            guard let now = fresh() else { return false }
            return primary == now.primary && current == now.current && saved == now.saved && now.choices.contains(selected)
        }
        guard permitted() else { return false }
        leave()
        guard permitted() else { return false }
        select(LiveStationRoute(channel: selected.channel, primary: selected == primary ? nil : primary.channel))
        return true
    }
}

extension LiveStationAccess {
    /// Reuse the directory for repeated detail and source admission. Visibility preferences
    /// may change before the bridge publishes the corresponding replacement board.
    func permitsAlternative(_ channel: LiveGuideChannel) -> Bool {
        guard let catalogue else { return false }
        let directory = catalogue.alternatives.directory(for: catalogue.visible, hidden: CatalogPrefsStore.hidden(),
                                                            disabled: ProfileStore.activeDisabledAddons())
        return directory.byKey[channel.key]?.channel == channel
    }

    var allowsAlternatives: Bool {
        allowsLinearDetail && ProfileStore.shared.active?.isKids == false
    }
}

/// The board and settings may both change while the user is searching or choosing a source.
@MainActor struct LiveAlternativeRequest: Identifiable {
    let id = UUID()
    let list: LiveAlternativeList
    let record: LiveTVPreferences.AlternativeRecord
    private let access: LiveStationAccess
    private let scope: LiveChannelLayout.Scope
    private let catalogueID: UUID
    private let authorization: LiveAlternativeAuthorization

    init?(channel: LiveGuideChannel, primary: LiveGuideChannel? = nil, access: LiveStationAccess) {
        let root = primary ?? channel
        let live = LiveTVPreferences.shared
        guard access.allowsAlternatives, let catalogue = access.catalogue,
              let scope = access.layoutScope(for: LiveGuideChannel.digest(root.addonBase)) else { return nil }
        self.access = access
        self.scope = scope
        catalogueID = catalogue.id
        authorization = .init(revision: live.alternativeRevision, hidden: CatalogPrefsStore.hidden(),
                              disabled: ProfileStore.activeDisabledAddons())
        let directory = catalogue.alternatives.directory(for: catalogue.visible, hidden: authorization.hidden,
                                                            disabled: authorization.disabled)
        guard let record = live.alternatives(for: root, scope: scope, current: { access.allowsAlternatives }),
              let list = LiveAlternativeList(directory: directory, primary: root, current: channel, saved: record.keys)
        else { return nil }
        self.record = record
        self.list = list
        guard isCurrent else { return nil }
    }

    var isCurrent: Bool {
        authorization.allows(access, backup: true) && access.catalogue?.id == catalogueID
    }

    func save(_ keys: [String]) -> Bool {
        guard !LiveStationPrivacy.settingsLocked, isCurrent, list.permitsEdit(keys) else { return false }
        return LiveTVPreferences.shared.saveAlternatives(keys, replacing: record, for: list.primary.channel,
                                                          scope: scope, current: { isCurrent })
    }

    func open(_ key: String, whilePresented: () -> Bool, leave: () -> Void, select: (LiveStationRoute) -> Void) -> Bool {
        list.open(key, current: {
            guard whilePresented(), isCurrent,
                  LiveTVPreferences.shared.alternatives(for: list.primary.channel, scope: scope,
                                                        current: { isCurrent }) == record else { return nil }
            return list
        }, leave: leave) { route in
            var admitted = route
            admitted.authorization = authorization
            select(admitted)
        }
    }
}

struct LiveAlternativePicker: Identifiable {
    let id = UUID()
    let request: LiveAlternativeRequest
    let source: Int
    let episode: Int
    let load: PlayerLoadToken?
    let failed: Bool

    func matches(source: Int, episode: Int, load: PlayerLoadToken?, failed: Bool) -> Bool {
        self.source == source && self.episode == episode && self.load == load && self.failed == failed
    }
}

extension LiveChannelNavigation {
    @MainActor var canChooseAlternative: Bool {
        hasAlternatives && isCurrent && LiveStationAccess().allowsAlternatives
    }

    @MainActor func alternativePicker(source: Int, episode: Int, load: PlayerLoadToken?, failed: Bool) -> LiveAlternativePicker? {
        guard canChooseAlternative,
              let request = LiveAlternativeRequest(channel: steps.current, primary: original?.primary, access: LiveStationAccess()),
              isCurrent else { return nil }
        return LiveAlternativePicker(request: request, source: source, episode: episode, load: load, failed: failed)
    }

    @MainActor func openAlternative(_ key: String, picker: LiveAlternativePicker, leave: () -> Void) -> Bool {
        guard picker.request.list.current.channel == steps.current,
              picker.request.list.primary.channel == (original?.primary ?? steps.current) else { return false }
        return picker.request.open(key, whilePresented: { isCurrent }, leave: leave, select: { selection.wrappedValue = $0 })
    }
}

/// Also available when provider details or the channel's source list fail to load.
struct LiveAlternativeButton: View {
    let page: LiveChannelDestination
    @State private var request: LiveAlternativeRequest?
    @State private var unavailable = false
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var live = LiveTVPreferences.shared

    var body: some View {
        if page.channel.isLinearStation, page.access.allowsAlternatives, page.isCurrent {
            Button {
                guard page.isCurrent, let choice = LiveAlternativeRequest(channel: page.channel,
                    primary: page.original?.primary, access: page.access) else { unavailable = true; return }
                request = choice
            } label: {
                Label("Alternative channels", systemImage: "arrow.triangle.swap")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .accessibilityIdentifier("live.alternatives")
            .padding(.vertical, Theme.Space.xs)
            .frame(maxWidth: .infinity)
            .background(Theme.Palette.canvas)
            .sheet(item: $request) { opened in
                LiveAlternativeEditor(request: opened) { key in
                    opened.open(key, whilePresented: { request?.id == opened.id && page.isCurrent }, leave: {}) { route in
                        request = nil
                        page.selection.wrappedValue = route
                    }
                }
            }
            .alert("The channel list has changed. Open Live TV to choose a channel.", isPresented: $unavailable) {
                Button("Done", role: .cancel) {}
            }
        }
    }
}

struct LiveAlternativeEditor: View {
    let request: LiveAlternativeRequest
    let open: ((String) -> Bool)?
    @ObservedObject private var core = CoreBridge.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    @Environment(\.dismiss) private var dismiss
    @State private var editing: Bool
    @State private var draft: [String]
    @State private var linked: Set<String>
    @State private var query = ""
    @State private var results: [LiveAlternativeDirectory.Entry] = []
    @State private var failed = false
    private enum Focus: Hashable { case cancel, search, row(String) }
    @FocusState private var focus: Focus?

    init(request: LiveAlternativeRequest, open: ((String) -> Bool)? = nil) {
        self.request = request
        self.open = open
        _editing = State(initialValue: open == nil || request.list.choices.isEmpty)
        _draft = State(initialValue: request.list.saved)
        _linked = State(initialValue: Set(request.list.saved))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if !request.isCurrent || (editing && LiveStationPrivacy.settingsLocked) {
                Text("The channel list has changed. Open Live TV to choose a channel.")
                Button("Done") { dismiss() }
            } else {
                HStack {
                    Button("Cancel") { dismiss() }.focused($focus, equals: .cancel)
                    Spacer()
                    if editing {
                        Button("Save") {
                            if request.save(draft) { dismiss() } else { failed = true }
                        }
                        .buttonStyle(ChipButtonStyle(selected: true))
                    } else if !LiveStationPrivacy.settingsLocked && request.list.primary == request.list.current {
                        Button("Edit links") { editing = true; query = ""; refresh() }
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
                        Text("Alternative channels").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                        Text(verbatim: request.list.primary.channel.tileName).font(Theme.Typography.cardTitle)
                        Text(verbatim: request.list.primary.detail).font(Theme.Typography.label)
                        if editing {
                            Text("Link channels for this profile on this device. Switching always asks you to choose a source.")
                                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                            if request.record == .damaged {
                                Text("Saved links are unreadable. Save to replace them or cancel to keep them.")
                                    .font(Theme.Typography.body)
                            }
                            if !draft.isEmpty {
                                Button("Unlink all") { linked.removeAll(); draft.removeAll() }
                            }
                        } else {
                            Text("Choose a channel to see its live sources.").font(Theme.Typography.label)
                        }
                        TextField("Find a channel or playlist", text: $query)
                            .focused($focus, equals: .search)
                            .onSubmit { focus = results.first.map { .row($0.id) } ?? .cancel }
                            .padding(Theme.Space.sm)
                            .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control))
                        if results.isEmpty {
                            Text("No matching channels.").font(Theme.Typography.body)
                        }
                        ForEach(results) { entry in row(entry) }
                    }
                    .padding(Theme.Space.sm)
                }
            }
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 600, minHeight: 420, idealHeight: 600)
        #endif
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .foregroundStyle(Theme.Palette.textPrimary)
        .onAppear {
            refresh()
            if let entry = results.first { focus = .row(entry.id) } else { focus = .cancel }
        }
        .onValueChange(of: query) { _ in refresh() }
        #if os(tvOS) || os(macOS)
        .onExitCommand {
            if focus == .search { focus = .cancel } else { dismiss() }
        }
        #endif
        .alert("Couldn’t update alternative channels. Reopen the channel and try again.", isPresented: $failed) {
            Button("Done", role: .cancel) {}
        }
    }

    private func refresh() {
        let list = request.list
        if editing {
            let matches = list.directory.search(query, excluding: list.primary.id)
            results = matches.filter { linked.contains($0.id) } + matches.filter { !linked.contains($0.id) }
        } else {
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            results = list.choices.filter {
                text.isEmpty || $0.channel.matchesLabel(text) || $0.detail.localizedStandardContains(text)
            }
        }
    }

    private func row(_ entry: LiveAlternativeDirectory.Entry) -> some View {
        let selected = linked.contains(entry.id)
        let returning = entry == request.list.primary
        let label: LocalizedStringKey = editing ? (selected ? "Unlink channel" : "Link channel") :
            (returning ? "Return to primary" : "Choose source")
        return Button {
            guard request.isCurrent else { failed = true; return }
            if editing {
                if linked.remove(entry.id) != nil { draft.removeAll { $0 == entry.id } }
                else { linked.insert(entry.id); draft.append(entry.id) }
            } else if open?(entry.id) != true { failed = true }
        } label: {
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: editing ? (selected ? "checkmark.circle.fill" : "circle") :
                    (returning ? "arrow.uturn.backward" : "play.fill")).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    if returning { Text("Return to primary").font(Theme.Typography.label) }
                    Text(verbatim: entry.channel.tileName).font(Theme.Typography.body).lineLimit(2)
                    Text(verbatim: entry.detail).font(Theme.Typography.label).lineLimit(2)
                }
            }
            .padding(.vertical, Theme.Space.xs)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .buttonStyle(.bordered)
        .focused($focus, equals: .row(entry.id))
        .accessibilityLabel(Text(verbatim: "\(entry.channel.tileName), \(entry.detail)"))
        .accessibilityValue(Text(label))
        .accessibilityAddTraits(editing && selected ? .isSelected : [])
    }
}
