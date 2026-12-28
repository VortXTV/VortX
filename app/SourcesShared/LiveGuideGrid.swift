import SwiftUI
import Combine

/// Provider identities use exact UTF-8 bytes. Swift String equality folds canonically
/// equivalent spellings which can still identify different stations on the same feed.
private struct LiveStationIdentity: Hashable {
    let source: Data
    let type: Data
    let id: Data

    init(_ source: String, _ type: String, _ id: String) {
        self.source = Data(source.utf8)
        self.type = Data(type.utf8)
        self.id = Data(id.utf8)
    }
}

extension LiveGuideChannel {
    /// The guide's channels: every live catalog row's items, unique, in row order. A row id is
    /// `<add-on manifest URL>|<type>|<catalog>`, which names the add-on that serves each channel's schedule.
    static func channels(from rows: [CoreBoardRow], matching station: LiveGuideChannel? = nil) -> [LiveGuideChannel] {
        LiveGuidePolicy.numberedChannels(from: rows.map { row in
            (base: base(of: row),
             items: row.items.compactMap { item in
                 // Recheck the row and every provider that can claim its alias without hashing
                 // the entire guide for each individual response.
                 if let station, station.id != item.id || station.type != item.type { return nil }
                 return (id: item.id, type: item.type, name: item.name, logo: item.logo ?? item.poster, numbers: item.providerNumbers)
             })
        })
    }
    /// A refusal on any rail applies only to the exact provider, type and channel ID.
    /// Keep it separate from station equality so an updated hint cannot break live playback.
    static func disabledSchedules(in rows: [CoreBoardRow], matching station: LiveGuideChannel? = nil) -> Set<String> {
        var disabled = Set<String>()
        for row in rows {
            let base = base(of: row)
            guard !base.isEmpty, station == nil || station?.addonBase == base else { continue }
            for item in row.items where item.scheduleDisabled {
                if let station {
                    if item.id == station.id && item.type == station.type { return [station.stationKey] }
                } else {
                    disabled.insert(LiveGuideChannel(id: item.id, type: item.type, name: item.name,
                                                     logo: item.logo, addonBase: base).stationKey)
                }
            }
        }
        return disabled
    }

    /// Merge genre and rail evidence without changing station identity or legacy favourite aliases.
    static func eventKinds(from rows: [CoreBoardRow], channels: [LiveGuideChannel],
                           visibleGroups: Set<String>? = nil) -> [String: LiveGuideDiscovery.Kind] {
        var matches: [LiveStationIdentity: LiveGuideDiscovery.Kind] = [:]
        for row in rows {
            let base = base(of: row)
            guard !base.isEmpty else { continue }
            if let visibleGroups, !visibleGroups.contains("rail." + digest(row.id)) { continue }
            let rail = LiveGuideDiscovery.kind(row.type, category: true)
                .combining(LiveGuideDiscovery.kind(row.title, category: true))
            for item in row.items {
                let kind = (item.genres ?? []).reduce(rail) {
                    $0.combining(LiveGuideDiscovery.kind($1, category: true))
                }
                guard kind != .other else { continue }
                let key = LiveStationIdentity(base, item.type, item.id)
                matches[key] = (matches[key] ?? .other).combining(kind)
            }
        }
        var result: [String: LiveGuideDiscovery.Kind] = [:]
        for channel in channels {
            result[channel.stationKey] = matches[LiveStationIdentity(channel.addonBase, channel.type, channel.id)]
        }
        return result
    }

    static func base(of row: CoreBoardRow) -> String {
        let parts = row.id.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, parts[0] != "/manifest.json",
              !parts[1].isEmpty, !parts[2].isEmpty else { return "" }
        return String(parts[0])
    }
}

/// Keep the original poster and its exact station together, including in the memory rails.
struct LiveStationBoard {
    struct Listing: Identifiable {
        let channel: LiveGuideChannel
        let meta: CoreMeta
        var id: String { channel.key }
        var name: String { channel.localName ?? meta.name }
    }
    struct Rail: Identifiable {
        let id: String
        let title: String
        let items: [Listing]
        var playlist = ""
        var foldedAliases: [String: [String]] = [:]
    }
    private(set) var channels: [LiveGuideChannel]
    private(set) var rows: [Rail] = []
    private(set) var byKey: [String: Listing] = [:]
    private(set) var hiddenKeys = Set<String>()
    private(set) var collections = LiveStationGroups()
    private(set) var explicit: [String: Int] = [:]
    private(set) var requiresProvider = false
    private var incompleteGroups = Set<String>()
    private(set) var membership = LiveStationMembership(policy: .init())
    private var ambiguousIDs = Set<String>()
    private(set) var disputedStations = Set<String>()
    var groupKeys: Set<String> { Set(rows.map(\.id)) }

    init(_ source: [CoreBoardRow]) {
        channels = LiveGuideChannel.channels(from: source)
        var ids = Set<String>()
        for channel in channels where !ids.insert(channel.id).inserted { ambiguousIDs.insert(channel.id) }
        // An exact provider fence can separate overlapping IDs across installations, but
        // not two distinct byte sequences that compare equal within a single provider.
        var routes: [[String]: String] = [:]
        for channel in channels where channel.legacyKey == nil {
            let route = [channel.addonBase, channel.type, channel.id]
            if let previous = routes[route] {
                disputedStations.insert(previous)
                disputedStations.insert(channel.key)
            } else { routes[route] = channel.key }
        }
        let exact = Dictionary(channels.map { (LiveStationIdentity($0.addonBase, $0.type, $0.id), $0) },
                               uniquingKeysWith: { first, _ in first })
        for row in source {
            if row.pageFailed || row.pageIncomplete { incompleteGroups.insert("rail." + LiveGuideChannel.digest(row.id)) }
            let base = LiveGuideChannel.base(of: row)
            var seen: [String: String] = [:]
            var foldedAliases: [String: [String]] = [:]
            let items = row.items.compactMap { meta -> Listing? in
                guard let channel = exact[LiveStationIdentity(base, meta.type, meta.id)] else { return nil }
                if let name = seen[channel.key] {
                    if name != meta.name { disputedStations.insert(channel.key) }
                    let aliases = meta.stationAliases
                    if !aliases.isEmpty { foldedAliases[channel.key, default: []] += aliases }
                    return nil
                }
                seen[channel.key] = meta.name
                let listing = Listing(channel: channel, meta: meta)
                if byKey[channel.key] == nil {
                    byKey[channel.key] = listing
                    if let old = channel.legacyKey { byKey[old] = listing }
                }
                return listing
            }
            if !items.isEmpty {
                rows.append(.init(id: "rail." + LiveGuideChannel.digest(row.id), title: row.title,
                                  items: items, playlist: base.isEmpty ? "" : LiveGuideChannel.digest(base),
                                  foldedAliases: foldedAliases))
            }
        }
    }

    /// The board omits empty and loading catalogues. Retain the current viewer's
    /// choices for each installed live source even while its stations are absent.
    func layoutSources(in addons: [CoreDescriptor]) -> Set<String> {
        var sources = Set(rows.map(\.playlist))
        for addon in addons where addon.manifest.catalogs.contains(where: { LiveTypes.contains($0.type) }) {
            sources.insert(LiveGuideChannel.digest(addon.transportUrl))
        }
        sources.remove("")
        return sources
    }

    func sourcesAvailable(in manifests: [String]) -> Bool {
        let installed = Set(manifests.map(LiveGuideChannel.digest))
        return rows.allSatisfy { $0.playlist.isEmpty || installed.contains($0.playlist) }
    }

    /// A locked group dominates every alias on the same playlist. An incomplete board
    /// cannot establish current membership, so wait for the protected groups to arrive.
    func protected(by policy: LiveStationProtection?, pageable: Set<String> = [],
                   unavailable: Set<String> = [], installed: [CoreDescriptor]? = nil,
                   previous: LiveStationMembership? = nil) -> LiveStationBoard {
        if policy?.restrictsListings == false { return self }
        var result = self
        result.requiresProvider = true
        let membership = LiveStationMembership(policy: policy, rails: rows,
            unavailable: incompleteGroups.union(pageable).union(unavailable), installed: installed, previous: previous)
        result.membership = membership
        var filters: [String: LiveChannelLayout] = [:]
        for (source, rails) in Dictionary(grouping: rows, by: \.playlist) {
            let locks = policy?.playlists[source] ?? .init()
            var hiddenStations = Set<String>()
            var layout = LiveChannelLayout()
            for rail in rails {
                if membership.unavailable(source) || policy == nil || source.isEmpty || locks.groups[rail.id] != nil {
                    if !layout.hidesGroup(rail.id) { layout.toggleGroup(rail.id) }
                }
                for item in rail.items where (!item.channel.isLinearStation && !item.channel.isEventListing)
                    || membership.withholds(item.channel.id, provider: source) {
                    hiddenStations.insert(item.id)
                }
            }
            for key in hiddenStations { layout.toggleChannel(key) }
            filters[source] = layout
        }
        return result.applying(filters)
    }

    /// Sort each playlist within its own positions. Form the guide from these same rails,
    /// retaining station identities, provider-number claims and legacy ambiguity from the full board.
    func applying(_ layouts: [String: LiveChannelLayout], groups: LiveStationGroups = .init(),
                  unavailable: Set<String> = []) -> LiveStationBoard {
        // The unfiltered inventory still supplies every alias to PIN checks. Only declared
        // stations and events may enter a guide, favourite, recent or provider channel rail.
        guard !layouts.isEmpty || groups != LiveStationGroups() || !unavailable.isEmpty ||
              channels.contains(where: { !$0.isLinearStation && !$0.isEventListing }) else { return self }
        var result = self
        result.collections = groups
        for (playlist, layout) in layouts {
            for (key, number) in layout.explicit {
                // Never accept a cross-playlist override from a damaged preference.
                if let item = byKey[key], LiveGuideChannel.digest(item.channel.addonBase) != playlist { continue }
                result.explicit[key] = number
            }
        }
        let claims = result.explicit.isEmpty ? nil : LiveChannelNumbers.lineup(channels, explicit: result.explicit)
        var ordered = rows
        let positions = Dictionary(grouping: rows.indices, by: { rows[$0].playlist })
        for (playlist, layout) in layouts where layout.groupOrder != .playlist || layout.hasMoves(groups: true) {
            guard let indices = positions[playlist] else { continue }
            let sorted = layout.arranged(indices.map { rows[$0] }, groups: true,
                                         by: { layout.title($0.id, original: $0.title) })
            for (index, rail) in zip(indices, sorted) { ordered[index] = rail }
        }
        result.rows = []
        result.channels = []
        result.byKey = [:]
        for rail in ordered {
            let layout = layouts[rail.playlist]
            guard !unavailable.contains(rail.id), layout?.hidesGroup(rail.id) != true else { continue }
            var items = rail.items.filter { $0.channel.isLinearStation || $0.channel.isEventListing }
            if let layout {
                items = layout.arranged(items.filter { !layout.hidesChannel($0.id) }, groups: false, by: {
                    $0.channel.isLinearStation ? layout.title($0.id, original: $0.meta.name) : $0.meta.name
                })
            }
            guard !items.isEmpty else { continue }
            for index in items.indices {
                let item = items[index]
                var channel: LiveGuideChannel
                if let existing = result.byKey[item.id] {
                    channel = existing.channel
                } else {
                    channel = item.channel.presenting(name: item.meta.name, logo: item.meta.logo ?? item.meta.poster)
                    if let layout, channel.isLinearStation {
                        let name = layout.title(item.id, original: channel.name)
                        if name != channel.name { channel.localName = name }
                        if let number = result.explicit[item.id], claims?.byKey[item.id] == number {
                            channel.localNumber = number
                        }
                    }
                }
                if requiresProvider { channel = channel.requiringProvider() }
                if channel != item.channel { items[index] = Listing(channel: channel, meta: item.meta) }
                if result.byKey[item.id] == nil {
                    result.channels.append(channel)
                    result.byKey[item.id] = items[index]
                    if let old = channel.legacyKey { result.byKey[old] = items[index] }
                }
            }
            let title = layout?.title(rail.id, original: rail.title) ?? rail.title
            result.rows.append(Rail(id: rail.id, title: title, items: items, playlist: rail.playlist))
        }
        for station in channels where result.byKey[station.key] == nil {
            result.hiddenKeys.insert(station.key)
            result.hiddenKeys.insert("\(station.type)|\(station.id)")
        }
        // Resolve every custom row against the filtered board. Never add members to
        // the underlying guide order or use one user group as another group's source.
        let custom = result.customRows(groups)
        result.rows.insert(contentsOf: custom, at: 0)
        return result
    }

    func customRows(_ groups: LiveStationGroups) -> [Rail] {
        guard !groups.items.isEmpty else { return [] }
        let provider = Dictionary(rows.filter { !$0.playlist.isEmpty }.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        var followed: [String: [Listing]] = [:]
        return groups.items.compactMap { group -> Rail? in
            let items: [Listing]
            if let key = group.following {
                if let cached = followed[key] {
                    items = cached
                } else {
                    items = saved(provider[key]?.items.map(\.id) ?? []).filter(eligible)
                    followed[key] = items
                }
            } else {
                items = saved(group.members).filter(eligible)
            }
            return items.isEmpty ? nil : Rail(id: group.id, title: group.name, items: items)
        }
    }

    func eligible(_ item: Listing) -> Bool {
        item.channel.isLinearStation && !item.channel.addonBase.isEmpty && !disputedStations.contains(item.id) &&
            !item.channel.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !item.channel.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var homeRow: Rail? {
        guard let id = collections.home, let row = rows.first(where: { $0.id == id }) else { return nil }
        let items = row.items.filter(eligible)
        return items.isEmpty ? nil : Rail(id: row.id, title: row.title, items: items, playlist: row.playlist)
    }

    func favourites(_ keys: [String], order: [String]? = nil) -> [Listing] {
        let selected = saved(keys)
        let order = order ?? collections.favouriteOrder
        guard !order.isEmpty else { return selected }
        let live = Set(selected.map(\.id))
        let priority = order.filter(live.contains)
        let ranked = Set(priority)
        return saved(priority) + selected.filter { !ranked.contains($0.id) }
    }

    func favouriteChannels(_ keys: [String], in channels: [LiveGuideChannel]) -> [LiveGuideChannel] {
        let visible = Set(channels.map(\.key))
        return favourites(keys).map(\.channel).filter { visible.contains($0.key) }
    }

    /// A hand-picked row cannot make a disabled or explicit-only provider searchable.
    func searchableKeys(allow: (String, String, String) -> Bool) -> Set<String> {
        var keys = Set<String>()
        for row in rows where !row.playlist.isEmpty {
            for item in row.items where eligible(item) && allow(item.channel.addonBase, row.id, item.channel.type) {
                keys.insert(item.id)
            }
        }
        return keys
    }

    /// Only the active viewer's already-visible linear stations participate in
    /// local discovery. No address, private ID or hidden group name is indexed.
    func search(_ query: String, allowed: Set<String>? = nil, limit: Int = 100) -> [Listing] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, limit > 0 else { return [] }
        var seen = Set<String>()
        var found: [Listing] = []
        for row in rows where LiveAgendaCaption.safe(row.title).localizedStandardContains(text) {
            for item in row.items where allowed?.contains(item.id) != false && eligible(item) && seen.insert(item.id).inserted {
                found.append(item)
                if found.count == limit { return found }
            }
        }
        for channel in channels where channel.isLinearStation && !seen.contains(channel.key) {
            guard allowed?.contains(channel.key) != false, let item = byKey[channel.key],
                  eligible(item), channel.matchesLabel(text) else { continue }
            found.append(item)
            if found.count == limit { break }
        }
        return found
    }

    /// A hidden provider must not make an overlapping neighbour safe to select by bare ID.
    func channelSteps(for station: LiveGuideChannel) -> LiveGuidePolicy.ChannelSteps? {
        guard let steps = LiveGuidePolicy.channelSteps(in: channels, type: station.type, id: station.id,
                                                       stationKey: station.key, includingSingle: true),
              steps.current == station else { return nil }
        func permitted(_ channel: LiveGuideChannel?) -> LiveGuideChannel? {
            guard let channel, !ambiguousIDs.contains(channel.id) else { return nil }
            return channel
        }
        return .init(current: station, previous: permitted(steps.previous), next: permitted(steps.next))
    }

    func saved(_ keys: [String]) -> [Listing] {
        var seen = Set<String>()
        return keys.compactMap { byKey[$0] }.filter { seen.insert($0.id).inserted }
    }
}

/// Keep the exact listing and viewer from the tap. Only an opaque visit ID enters navigation identity.
struct LiveStationChoice: Hashable {
    private let visit = UUID()
    let channel: LiveGuideChannel
    let access: LiveStationAccess

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.visit == rhs.visit }
    func hash(into hasher: inout Hasher) { hasher.combine(visit) }
}

/// Changes stay on the Live tab's original navigation stack, including when the
/// player itself is presented by a separate window. Each station gets fresh detail state.
struct LiveChannelPage: View {
    let choice: LiveStationChoice
    var title: String = ""
    var backdrop: String? = nil
    var logo: String? = nil
    var releaseAdmission: (@MainActor () -> Bool)? = nil
    @State private var replacement: LiveStationRoute?
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var profiles = ProfileStore.shared

    var body: some View {
        let channel = replacement?.channel ?? choice.channel
        let destination = LiveChannelDestination(channel: channel, access: choice.access,
            original: replacement, selection: $replacement, releaseAdmission: releaseAdmission)
        Group {
            if !destination.isCurrent || !choice.access.accepts(channel) ||
                (channel.isLinearStation || channel.isEventListing) && !choice.access.allowsLinearDetail {
                Text("The channel list has changed. Open Live TV to choose a channel.")
            } else {
                #if os(tvOS)
                DetailView(type: channel.type, id: channel.id)
                #else
                iOSDetailView(id: channel.id, type: channel.type, title: channel.localName ?? replacement?.channel.guideName ?? title,
                              seedBackdrop: replacement == nil ? backdrop : nil,
                              seedLogo: replacement == nil ? logo : replacement?.channel.logo)
                #endif
            }
        }
        .safeAreaInset(edge: .bottom) {
            if releaseAdmission == nil { LiveAlternativeButton(page: destination) }
        }
        .id(channel.stationKey + (destination.provider == nil ? ".open" : ".bound"))
        .environment(\.liveChannelPage, channel.isLinearStation || channel.isEventListing ? destination : nil)
    }
}

private enum LiveChannelPageKey: EnvironmentKey {
    static var defaultValue: LiveChannelDestination? { nil }
}

extension EnvironmentValues {
    var liveChannelPage: LiveChannelDestination? {
        get { self[LiveChannelPageKey.self] }
        set { self[LiveChannelPageKey.self] = newValue }
    }
}

struct LiveChannelDestination {
    let channel: LiveGuideChannel
    let access: LiveStationAccess
    let original: LiveStationRoute?
    let selection: Binding<LiveStationRoute?>

    private let revision: UUID
    private let hasAlternatives: Bool
    private let damagedAlternatives: Bool
    private let releaseAdmission: (@MainActor () -> Bool)?

    @MainActor init(channel: LiveGuideChannel, access: LiveStationAccess, original: LiveStationRoute?,
                    selection: Binding<LiveStationRoute?>, releaseAdmission: (@MainActor () -> Bool)? = nil) {
        self.releaseAdmission = releaseAdmission
        self.channel = channel
        self.access = access
        self.original = original
        self.selection = selection
        let live = LiveTVPreferences.shared
        revision = live.alternativeRevision
        let root = original?.primary ?? channel
        let linked = access.layoutScope(for: LiveGuideChannel.digest(root.addonBase)).flatMap { scope in
            live.alternatives(for: root, scope: scope, current: { access.allowsAlternatives })
        }
        hasAlternatives = linked?.keys.isEmpty == false
        damagedAlternatives = linked == .damaged
    }

    /// An explicitly linked channel never authorises a lookup on a peer. Unlinked,
    /// unambiguous catalogue-only stations keep their normal independent sources.
    private var boundAlternative: Bool { damagedAlternatives || hasAlternatives || original?.authorization != nil }
    var provider: String? {
        channel.legacyKey == nil || boundAlternative || releaseAdmission != nil ? LiveGuideChannel.digest(channel.addonBase) : nil
    }

    @MainActor var isCurrent: Bool {
        guard releaseAdmission?() != false, selection.wrappedValue == original, access.accepts(channel),
              !channel.isLinearStation || access.allowsLinearDetail,
              !channel.isEventListing || access.allowsLinearDetail,
              revision == LiveTVPreferences.shared.alternativeRevision else { return false }
        if boundAlternative {
            guard access.allowsAlternatives, access.permitsAlternative(channel) else { return false }
        }
        guard let authorization = original?.authorization else { return original?.primary == nil }
        guard authorization.allows(access, backup: original?.primary != nil) else { return false }
        return original?.primary.map(access.accepts) ?? true
    }

    @MainActor func admitsPlayback(type: String?, id: String?, origin: String?, selected: String?) -> Bool {
        guard isCurrent, let type, let id, channel.type.utf8.elementsEqual(type.utf8),
              channel.id.utf8.elementsEqual(id.utf8), provider == selected else { return false }
        return provider == nil || origin?.utf8.elementsEqual(channel.addonBase.utf8) == true
    }

    @MainActor func navigation(type: String, id: String, stationOrigin: SourceOrigin? = nil,
                               schedule: LiveProgrammeSchedule? = nil) -> LiveChannelNavigation? {
        guard isCurrent, type == channel.type, id == channel.id else { return nil }
        let core = CoreBridge.shared
        let owner = PlaybackMutationTarget.capture(core: core)
        guard let registry = core.nativeRegistryBinding,
              let viewer = ProfileStore.shared.activeID, registry.profileID == viewer.uuidString,
              ProfileStore.shared.active?.isKids == false, !ProfileStore.shared.needsPicker,
              owner.stillOwnsCurrentContext(core: core),
              let steps = access.catalogue?.visible.channelSteps(for: channel) else { return nil }
        let sameProvider = stationOrigin?.engineBase?.utf8.elementsEqual(channel.addonBase.utf8) == true
        let navigation = LiveChannelNavigation(steps: steps, registry: registry, owner: owner,
                                               hasAlternatives: hasAlternatives,
                                               layoutRevision: LiveTVPreferences.shared.layoutRevision,
                                               original: selection.wrappedValue, selection: selection,
                                               visit: LiveTVPreferences.shared.beginPlayback(steps.current),
                                               schedule: schedule?.base == steps.current.addonBase ? schedule : nil,
                                               stationViewer: sameProvider ? LiveStationHistory.currentViewer : nil)
        return navigation.isCurrent ? navigation : nil
    }
}

struct LiveChannelNavigation {
    let steps: LiveGuidePolicy.ChannelSteps
    let registry: VortxNativeCoreFacade.RegistryBinding
    let owner: PlaybackMutationTarget
    let hasAlternatives: Bool
    let layoutRevision: UUID
    let original: LiveStationRoute?
    let selection: Binding<LiveStationRoute?>

    let visit: LiveTVPreferences.Visit
    var schedule: LiveProgrammeSchedule? = nil
    var stationViewer: RecommendationFeedback.Viewer? = nil

    @MainActor func confirmPlayback(_ meta: PlaybackMeta?) {
        let access = LiveStationAccess()
        guard let meta, isCurrent, let stationViewer, stationViewer == LiveStationHistory.currentViewer,
              access.allowsAlternatives, let catalogue = access.catalogue,
              LiveStationHistory.allows(steps.current, access: access,
                  denied: LiveStationHistory.refusals(catalogue.id, region: LiveViewerLease.region)),
              LiveGuideChannel.channels(from: CoreBridge.shared.liveBoardRows, matching: steps.current)
                .contains(where: { $0.key == steps.current.key }), isCurrent else { return }
        LiveTVPreferences.shared.confirmPlayback(visit, type: meta.type, libraryID: meta.libraryId, videoID: meta.videoId)
    }

    /// An add-on replacement can rotate authority before the corresponding board update arrives.
    @MainActor var isCurrent: Bool {
        let core = CoreBridge.shared
        return ProfileStore.shared.activeID?.uuidString == registry.profileID &&
            ProfileStore.shared.active?.isKids == false && !ProfileStore.shared.needsPicker &&
            LiveTVPreferences.shared.profileID == registry.profileID && selection.wrappedValue == original &&
            LiveTVPreferences.shared.layoutRevision == layoutRevision &&
            owner.stillOwnsCurrentContext(core: core) && core.nativeRegistryBinding == registry
    }

    /// The destination is the normal source picker. There is no speculative stream lookup
    /// and the previous stream is torn down before the new detail page is selected.
    @MainActor func open(_ station: LiveGuideChannel, leave: () -> Void) -> Bool {
        guard isCurrent, let board = LiveStationAccess().catalogue?.visible,
              let fresh = board.channelSteps(for: steps.current), station == fresh.previous || station == fresh.next,
              steps.permits(station, in: board.channels), isCurrent else { return false }
        leave()
        guard isCurrent else { return false }
        selection.wrappedValue = LiveStationRoute(channel: station, primary: nil)
        return true
    }
}

/// Channels and time share an axis on Apple TV, iPhone, iPad and Mac. Discovery reads
/// only the current viewer's board and already-loaded schedules.
struct LiveGuideGrid: View {
    let channels: [LiveGuideChannel]
    let onOpen: (LiveGuideChannel) -> Void
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var core = CoreBridge.shared
    @ObservedObject private var profiles = ProfileStore.shared

    @AppStorage(TabBarPrefs.hideLive) private var hidden = false

    private struct Viewer: Hashable {
        let binding: UUID
        let registry: UUID?
        let revision: UUID
    }

    var body: some View {
        let access = LiveStationAccess()
        if !hidden, profiles.active?.isKids == false, !profiles.needsPicker, access.canBrowseGuide, access.allowsLinearDetail,
           let catalogue = access.catalogue {
            let board = catalogue.visible
            let rows = core.liveBoardRows
            let listed = Set(channels)
            let visible = board.channels.filter(listed.contains)
            let disabled = LiveGuideChannel.disabledSchedules(in: rows)
                .union(live.declinedSchedules(registry: core.nativeRegistryBinding?.generation))
            let events = LiveGuideChannel.eventKinds(from: rows, channels: visible, visibleGroups: board.groupKeys)
            ViewerGuideGrid(channels: visible, events: events, disabled: disabled, catalogue: catalogue.id, onOpen: onOpen)
                .id(Viewer(binding: live.binding, registry: core.nativeRegistryBinding?.generation,
                           revision: live.layoutRevision))
        } else {
            Text("The guide is unavailable for this profile.")
                .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
        }
    }
}

private struct ViewerGuideGrid: View {
    let channels: [LiveGuideChannel]
    let events: [String: LiveGuideDiscovery.Kind]
    let disabled: Set<String>
    let onOpen: (LiveGuideChannel) -> Void

    let catalogue: UUID
    @StateObject private var model: LiveGuideModel
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @State private var settings: LiveGuideSettingsRequest?
    @State private var showAll = false
    init(channels: [LiveGuideChannel], events: [String: LiveGuideDiscovery.Kind], disabled: Set<String>,
         catalogue: UUID, onOpen: @escaping (LiveGuideChannel) -> Void) {
        self.catalogue = catalogue
        self.channels = channels
        self.events = events
        self.disabled = disabled
        self.onOpen = onOpen
        let access = LiveStationAccess()
        let live = LiveTVPreferences.shared
        let binding = live.binding
        let registry = CoreBridge.shared.nativeRegistryBinding?.generation
        _model = StateObject(wrappedValue: LiveGuideModel(current: { access.canBrowseGuide }, listed: { channel in
            access.accepts(channel)
        }, enabled: { access.allowsSchedule($0) }, onDisabled: { channel in
            guard let registry, access.canBrowseGuide, access.accepts(channel) else { return }
            live.declineSchedule(channel, binding: binding, registry: registry)
        }, releaseListings: .shared, onLoaded: { channel, rows, now in
            guard access.allowsSchedule(channel), access.accepts(channel) else { return }
            live.reconcile(channel, programmes: rows, binding: binding, now: now)
        }))
    }
    @ObservedObject private var historyViewer = RecommendationFeedback.shared
    @ObservedObject private var historyParty = WatchPartyLobby.shared
    @StateObject private var numberEntry = LiveChannelNumberModel()
    @State private var numbers = LiveChannelNumbers.Lineup()
    @State private var numberedCatalogue: UUID?
    @ObservedObject private var live = LiveTVPreferences.shared
    @EnvironmentObject private var theme: ThemeManager
    @AppStorage(LiveGuideDensity.storageKey) private var density: LiveGuideDensity = .standard
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @State private var choosingSize = false
    @State private var timeline = LiveGuideTimeline(now: Date(), hours: LiveGuideMetrics.hours)
    @State private var now = Date()
    @State private var favouritesOnly = false
    @State private var finding = false
    @State private var agenda = false
    @State private var sportsOnly = false
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    #if os(tvOS)
    @FocusState private var eventsFocused: Bool
    @FocusState private var agendaFocused: Bool
    #endif
    @State private var preview: Preview?
    @State private var overlap: Preview?
    @State private var chosen: Preview?
    private let tick = Timer.publish(every: 60, on: .main, in: .common).autoconnect()
    #if os(iOS)
    @Environment(\.cinemaCompactBottomInset) private var compactBottomInset
    @Environment(\.horizontalSizeClass) private var widthClass
    private var narrow: Bool { widthClass == .compact }
    #else
    private var compactBottomInset: CGFloat { 0 }
    private var narrow: Bool { false }
    #endif

    private struct Read: Equatable {
        let now: Date
        let disabled: Bool
        let provider: String?
    }

    private struct Preview {
        let channel: LiveGuideChannel
        let programme: LiveGuideProgramme
    }

    private var metrics: LiveGuideMetrics {
        LiveGuideMetrics(density: density, textScale: CGFloat(theme.effectiveTextScale))
    }

    private var projection: LiveGuideProjection {
        if let settings, settings.current, settings.excluded == disabled {
            var display = settings.projection(settings.initial)
            display.events = events
            return display
        }
        return .init(edits: .init(), admitted: [:], disabled: disabled)
    }

    private func refreshSettings() {
        settings = LiveGuideSettingsRequest()
        preview = nil
        overlap = nil
        chosen = nil
    }

    private var filtered: Bool {
        guard let settings, settings.current else { return false }
        return settings.initial.populatedOnly || settings.initial.openingGroup != nil
    }

    private func guideChannels(_ shown: [LiveGuideChannel]) -> [LiveGuideChannel] {
        guard !showAll, filtered, let settings else { return shown }
        return projection.filter(shown, members: settings.openingMembers, in: model.schedules, past: model.pastListings)
    }

    private func schedule(_ channel: LiveGuideChannel) -> LiveGuideModel.Schedule? {
        projection.schedule(for: channel, in: model.schedules, past: model.pastListings)
    }

    var body: some View {
        let shown = favouritesOnly ? (LiveStationAccess().catalogue?.visible.favouriteChannels(live.favourites, in: channels) ?? []) : channels
        let displayed = guideChannels(shown)
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            controls
            if !finding && numbers.conflict {
                Text("Conflicting channel numbers use local shortcuts.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            if !model.current() || channels.isEmpty {
                empty(Text("The channel list has changed. Open Live TV to choose a channel."))
            } else if shown.isEmpty {
                empty(Text("No favourite channels yet. Open a channel's menu in the guide or on Live TV and choose Add to favourites."))
            } else if displayed.isEmpty {
                empty(Text("No listings match these filters. Show all channels to load more schedules."))
            } else if agenda {
                LiveSportsAgendaView(channels: displayed, disabled: disabled, model: model, now: now,
                                     close: closeSearch, onOpen: open)
            } else if finding {
                discovery(displayed)
            } else {
                grid(displayed)
            }
        }
        .overlay(alignment: .topTrailing) { LiveChannelNumberOverlay(model: numberEntry) }
        #if os(macOS)
        .modifier(LiveChannelNumberKeys(model: numberEntry, numbers: numbers, open: openNumber, enabled: !finding && numberedCatalogue == catalogue))
        #endif
        #if os(tvOS) || os(macOS)
        .onExitCommand(perform: searchExitAction)
        #endif
        .sheet(isPresented: Binding(get: { overlap != nil && !overlapRows.isEmpty }, set: { if !$0 { overlap = nil } }),
               onDismiss: {
            if let chosen { show(chosen.programme, on: chosen.channel) }
            chosen = nil
        }) {
            if let overlap {
                LiveGuideOverlapList(channel: overlap.channel, rows: overlapRows, category: events[overlap.channel.key]) { row in
                    if let row, overlapRows.contains(row) { chosen = Preview(channel: overlap.channel, programme: row) }
                    self.overlap = nil
                }
            }
        }
        .alert(Text(verbatim: preview?.channel.guideName ?? ""), isPresented: Binding(
            get: { currentPreview != nil }, set: { if !$0 { preview = nil } }
        ), presenting: currentPreview) { selection in
            if canOpenLive(selection) {
                Button("Choose live source") {
                    if canOpenLive(selection) { open(selection.channel) }
                }
            }
            Button("Done", role: .cancel) {}
        } message: { selection in
            Text(verbatim: programmeDetails(selection.programme, channel: selection.channel))
        }
        .onReceive(tick) { if scenePhase == .active { refresh($0) } }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            if scenePhase == .active { refresh(Date()) }
        }
        .onAppear { resize(); refreshNumbers(); refreshSettings() }
        .onValueChange(of: live.guideRevision) { _ in showAll = false; refreshSettings() }
        .onValueChange(of: feedback.revision) { _ in refreshSettings() }
        .onValueChange(of: catalogue) { _ in refreshNumbers(); refreshSettings() }
        .onValueChange(of: narrow) { _ in resize() }
        .onValueChange(of: scenePhase) { phase in
            if phase == .active { refresh(Date()) }
            if phase == .background { numberEntry.cancel(); model.suspendReads() }
        }
        .onValueChange(of: channels) { _ in refreshNumbers() }
        .onValueChange(of: disabled) { keys in
            model.suppressSchedules(keys)
            refreshSettings()
            if let preview, keys.contains(preview.channel.stationKey) { self.preview = nil }
        }
        .onDisappear { numberEntry.cancel(); model.suspendReads() }
    }

    private func empty(_ message: Text) -> some View {
        message.font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func grid(_ shown: [LiveGuideChannel]) -> some View {
        let metrics = self.metrics
        let projection = self.projection
        return GeometryReader { geometry in
            let trackWidth = max(geometry.size.width - LiveGuideMetrics.channelWidth, 1)
            let pointsPerMinute = trackWidth / (timeline.hours * 60)
            let marker = timeline.marker(at: now, locale: locale, timeZone: timeZone)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                ruler(pointsPerMinute: pointsPerMinute, marker: marker)
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: metrics.rowSpacing) {
                        ForEach(shown, id: \.key) { channel in
                            let excluded = disabled.contains(channel.stationKey)
                            let provider = projection.provider(for: channel)
                            LiveGuideRow(channel: channel, number: numbers.byKey[channel.key],
                                         isFavourite: live.isFavourite(live.favouriteKey(for: channel)),
                                         reminders: live.reminders, model: model,
                                         schedule: projection.schedule(for: channel, in: model.schedules, past: model.pastListings),
                                         window: timeline.window,
                                         pointsPerMinute: pointsPerMinute, trackWidth: trackWidth, now: now,
                                         metrics: metrics, onOpen: open, onPreview: { show($0, on: channel, choose: true) },
                                         category: events[channel.key], guideLogo: projection.logo(for: channel))
                                .id(channel.presentationID)
                                .task(id: Read(now: now, disabled: excluded, provider: provider?.presentationID)) {
                                    if scenePhase == .active && !Task.isCancelled && !excluded, let provider,
                                       self.projection.provider(for: channel) == provider { model.request(provider) }
                                }
                        }
                    }
                    .overlay(alignment: .topLeading) { nowLine(pointsPerMinute: pointsPerMinute, marker: marker) }
                    .padding(.bottom, metrics.bottomInset(compact: compactBottomInset, safeArea: geometry.safeAreaInsets.bottom))
                }
            }
        }
    }

    private func resize() {
        let date = Date()
        timeline.resize(hours: narrow ? 1 : LiveGuideMetrics.hours, now: date)
        refresh(date)
    }

    private func refresh(_ date: Date) {
        now = date
        timeline.refresh(now: date)
    }

    private func refreshNumbers() {
        numberEntry.cancel()
        guard model.current(), let catalogue = LiveStationAccess().catalogue, catalogue.id == self.catalogue else {
            numbers = .init()
            numberedCatalogue = nil
            return
        }
        numberedCatalogue = catalogue.id
        let complete = live.numbering(for: catalogue.complete.channels, binding: live.binding,
                                      explicit: catalogue.visible.explicit)
        numbers = complete.restricted(to: channels)
    }

    #if os(macOS)
    // A hidden station can claim a shortcut without changing any visible channel.
    // Capture the generation when the digits are typed, before the delayed commit.
    private var openNumber: (LiveGuideChannel) -> Void {
        let generation = numberedCatalogue
        let action = open
        return { channel in
            guard let generation, LiveStationAccess().catalogue?.id == generation else { return }
            action(channel)
        }
    }
    #endif

    private var open: (LiveGuideChannel) -> Void {
        let access = LiveStationAccess()
        return { channel in
            guard access.canBrowseGuide, access.accepts(channel) else { return }
            onOpen(channel)
        }
    }

    private var previous: LiveGuideChannel? {
        guard let key = live.previousKey, LiveStationHistory().keys.contains(key) else { return nil }
        return channels.first { $0.key == key }
    }

    #if os(tvOS) || os(macOS)
    private var searchExitAction: (() -> Void)? {
        guard finding && !agenda else { return nil }
        return { closeSearch() }
    }
    #endif

    private func closeSearch() {
        searchFocused = false
        query = ""
        sportsOnly = false
        finding = false
        #if os(tvOS)
        if agenda { agendaFocused = true } else { eventsFocused = true }
        #endif
        agenda = false
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.xs) {
                    if !finding && !narrow { paging }
                    Button {
                        numberEntry.cancel()
                        agenda = false
                        sportsOnly.toggle()
                        finding = true
                    } label: { Label("Sports & events", systemImage: "trophy") }
                    .buttonStyle(ChipButtonStyle(selected: sportsOnly))
                    #if os(tvOS)
                    .focused($eventsFocused)
                    #endif
                    .accessibilityAddTraits(sportsOnly ? .isSelected : [])
                    Button {
                        if agenda { closeSearch() }
                        else {
                            numberEntry.cancel()
                            searchFocused = false
                            sportsOnly = false
                            finding = true
                            agenda = true
                        }
                    } label: { Label("Sports schedule", systemImage: "calendar.badge.clock") }
                    .buttonStyle(ChipButtonStyle(selected: agenda))
                    .accessibilityAddTraits(agenda ? .isSelected : [])
                    #if os(tvOS)
                    .focused($agendaFocused)
                    #endif
                    if !finding {
                        Button {
                            numberEntry.cancel()
                            finding = true
                            searchFocused = true
                        } label: { Label("Search", systemImage: "magnifyingglass") }
                        .buttonStyle(ChipButtonStyle(selected: false))
                    }
                    if !live.favourites.isEmpty || favouritesOnly {
                        Button { favouritesOnly.toggle() } label: {
                            Label("Favourites", systemImage: favouritesOnly ? "star.fill" : "star")
                        }
                        .buttonStyle(ChipButtonStyle(selected: favouritesOnly))
                        .accessibilityAddTraits(favouritesOnly ? .isSelected : [])
                    }
                    if filtered {
                        Button { showAll.toggle() } label: {
                            if showAll { Label("Use saved guide filters", systemImage: "line.3.horizontal.decrease.circle") }
                            else { Label("Show all channels", systemImage: "list.bullet") }
                        }
                        .buttonStyle(ChipButtonStyle(selected: !showAll))
                        .accessibilityAddTraits(showAll ? [] : .isSelected)
                    }
                    LiveGuideSettingsButton(model: model, begin: { numberEntry.cancel(); searchFocused = false })
                    sizeButton
                    if !finding, let previous {
                        let open = self.open
                        let history = LiveStationHistory()
                        Button { if history.permits(previous, previous: true) { open(previous) } } label: {
                            Label { Text("Previous: \(previous.guideName)") } icon: { Image(systemName: "arrow.uturn.backward") }
                        }
                        .buttonStyle(ChipButtonStyle(selected: false))
                        .accessibilityLabel(Text("Previous channel, \(previous.guideName)"))
                    }
                }
                .padding(.vertical, Theme.Space.xs)
            }
            if finding && !agenda {
                HStack(spacing: Theme.Space.xs) {
                    TextField("Channel or programme", text: $query)
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .onSubmit { searchFocused = false }
                        #if !os(tvOS)
                        .textFieldStyle(.roundedBorder)
                        #endif
                    if !query.isEmpty {
                        Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(ChipButtonStyle(selected: false))
                            .accessibilityLabel(Text("Clear search"))
                    }
                    Button("Done", action: closeSearch).buttonStyle(ChipButtonStyle(selected: false))
                }
            } else if narrow && !agenda {
                HStack(spacing: 0) { paging }
            }
        }
    }

    @ViewBuilder private var paging: some View {
        Button { timeline.page(later: false) } label: {
            Image(systemName: "chevron.left")
        }
        .buttonStyle(ChipButtonStyle(selected: false))
        .accessibilityLabel(Text("Earlier"))
        Button {
            let date = Date()
            now = date
            timeline.reset(now: date)
        } label: { Text("Now") }
        .buttonStyle(ChipButtonStyle(selected: timeline.following))
        .accessibilityAddTraits(timeline.following ? .isSelected : [])
        Button { timeline.page(later: true) } label: {
            Image(systemName: "chevron.right")
        }
        .buttonStyle(ChipButtonStyle(selected: false))
        .accessibilityLabel(Text("Later"))
        Text(timeline.window.lowerBound.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated)))
            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            .lineLimit(2)
    }

    private var sizeButton: some View {
        Button { choosingSize = true } label: {
            Label { Text(density.title) } icon: { Image(systemName: "textformat.size") }
        }
        .buttonStyle(ChipButtonStyle(selected: density != .standard))
        .accessibilityLabel(Text("Guide size"))
        .accessibilityValue(Text(density.title))
        .confirmationDialog("Guide size", isPresented: $choosingSize, titleVisibility: .visible) {
            Button("Compact") { density = .compact }
            Button("Standard") { density = .standard }
            Button("Large") { density = .large }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Choose Standard to reset the guide size on this device.")
        }
    }

    private func discovery(_ shown: [LiveGuideChannel]) -> some View {
        let projection = self.projection
        let index = projection.discoverySchedules(shown, in: model.schedules, past: model.pastListings)
        let matches = LiveGuideDiscovery(channels: shown, events: events, schedules: index.schedules,
                                         sportsOnly: sportsOnly, query: query, now: now, disabled: disabled, includePast: true)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: metrics.rowSpacing) {
                    Text("Search covers channels and programmes already loaded in the guide.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                        .id("guide-search-top")
                    if index.limited {
                        empty(Text("This guide is large. Choose a smaller opening group to search more listings."))
                    }
                    if matches.isEmpty {
                        if sportsOnly {
                            empty(Text("No matching sports or events. Try another name or turn off Sports & events."))
                        } else {
                            empty(Text("No matches. Try another channel or programme title."))
                        }
                    }
                    section("On now", matches.current)
                    section("Upcoming", matches.upcoming)
                    section("End time unknown", matches.startOnly)
                    section("Earlier programmes", matches.past)
                    if !matches.stations.isEmpty {
                        heading("Channels & events")
                        ForEach(matches.stations, id: \.key) { channel in
                            Button { open(channel) } label: {
                                result(title: channel.guideName, subtitle: nil)
                            }
                            .guideCellStyle()
                            .liveChannelMenu(channel)
                        }
                    }
                }
                .padding(.vertical, Theme.Space.xs)
            }
            .onValueChange(of: query) { _ in proxy.scrollTo("guide-search-top", anchor: .top) }
            .onValueChange(of: sportsOnly) { _ in proxy.scrollTo("guide-search-top", anchor: .top) }
            .onValueChange(of: favouritesOnly) { _ in proxy.scrollTo("guide-search-top", anchor: .top) }
        }
    }

    private func heading(_ title: LocalizedStringKey) -> some View {
        Text(title).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            .padding(.top, Theme.Space.sm).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, _ hits: [LiveGuideDiscovery.Hit]) -> some View {
        if !hits.isEmpty {
            heading(title)
            ForEach(hits) { hit in
                let select = { show(hit.programme, on: hit.channel) }
                Button(action: select) {
                    result(title: hit.programme.guideTitle(on: hit.channel, category: events[hit.channel.key]),
                           subtitle: "\(hit.channel.guideName) · \(hit.programme.guideTime)")
                }
                .guideCellStyle()
                .accessibilityHint(Text("Programme details"))
                .liveChannelMenu(hit.channel, programme: hit.programme, now: now, guide: model, onPreview: select)
            }
        }
    }

    private func result(title: String, subtitle: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(metrics.titleFont).foregroundStyle(Theme.Palette.textPrimary).lineLimit(2)
            if let subtitle {
                Text(subtitle).font(metrics.labelFont).foregroundStyle(Theme.Palette.textSecondary).lineLimit(2)
            }
        }
        .padding(.horizontal, Theme.Space.sm)
        .frame(maxWidth: .infinity, minHeight: metrics.rowHeight, alignment: .leading)
        .vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }

    private var overlapRows: [LiveGuideProgramme] {
        guard let overlap, model.current(), LiveStationAccess().allowsSchedule(overlap.channel), channels.contains(overlap.channel),
              case .loaded(let rows) = schedule(overlap.channel), rows.contains(overlap.programme) else { return [] }
        return LiveGuidePolicy.overlapping(overlap.programme, in: rows)
    }

    private func show(_ programme: LiveGuideProgramme, on channel: LiveGuideChannel, choose: Bool = false) {
        guard model.current(), LiveStationAccess().allowsSchedule(channel), channels.contains(channel),
              case .loaded(let rows) = schedule(channel),
              rows.contains(programme) else { return }
        searchFocused = false
        let selection = Preview(channel: channel, programme: programme)
        if choose, LiveGuidePolicy.overlapping(programme, in: rows).count > 1 {
            numberEntry.cancel()
            overlap = selection
        } else { preview = selection }
    }

    private var currentPreview: Preview? {
        guard let preview, model.current(), !disabled.contains(preview.channel.stationKey), channels.contains(preview.channel),
              case .loaded(let rows) = schedule(preview.channel),
              rows.contains(preview.programme) else { return nil }
        return preview
    }

    private func canOpenLive(_ selection: Preview) -> Bool {
        let channel = selection.channel
        guard model.admitsReminder(selection.programme, for: channel),
              case .loaded(let rows) = model.schedules[channel] else { return false }
        return selection.programme.canChooseLive(on: channel, in: rows, now: Date())
    }

    private func programmeDetails(_ selected: LiveGuideProgramme, channel: LiveGuideChannel) -> String {
        let date = Date()
        let category = events[channel.key]
        var lines = [selected.guideTitle(on: channel, category: category), selected.guideTime]
        if !selected.isGuideEvent(on: channel, category: category), !LiveAgendaCaption.protected(selected.title),
           let summary = selected.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty,
           !LiveAgendaCaption.protected(summary) {
            lines.append(String(summary.prefix(420)))
        }
        if case .loaded(let programmes) = schedule(channel) {
            let listing = LiveGuidePolicy.nowAndNext(programmes, at: date)
            if let current = listing.current, !current.estimatedEnd {
                let title = current.guideTitle(on: channel, category: category)
                lines.append(String(localized: "Now \(title)"))
            }
            if let next = listing.next {
                let time = next.start.formatted(date: .omitted, time: .shortened)
                let title = next.guideTitle(on: channel, category: category)
                lines.append(String(localized: "Next at \(time)  \(title)"))
            }
            if selected.end <= date && !selected.estimatedEnd {
                lines.append(String(localized: "No catch-up link or recording is available in the guide."))
            } else if selected.estimatedEnd {
                lines.append(String(localized: "The provider supplied a start time only."))
            } else if channel.isLinearStation && canOpenLive(.init(channel: channel, programme: selected)) {
                lines.append(String(localized: "During playback, check Player settings for programme restart. Availability depends on the live source."))
            }
        }
        return lines.joined(separator: "\n")
    }

    private func ruler(pointsPerMinute: Double, marker: LiveGuideTimeline.Marker?) -> some View {
        let step = 30 * pointsPerMinute
        let stride = step < 60 * metrics.textScale ? 2 : 1
        return HStack(spacing: 0) {
            Group {
                if let marker {
                    Text(verbatim: marker.label)
                        .font(Theme.Typography.label.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Theme.Palette.accent)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .accessibilityLabel(Text("Now"))
                        .accessibilityValue(Text(verbatim: marker.label))
                } else {
                    Color.clear.frame(height: 1).accessibilityHidden(true)
                }
            }
            .frame(width: LiveGuideMetrics.channelWidth, alignment: .leading)
            ForEach(Array(LiveGuidePolicy.marks(timeline.window).enumerated()), id: \.element) { index, mark in
                if index.isMultiple(of: stride) {
                    Text(verbatim: LiveGuideTimeline.label(mark, locale: locale, timeZone: timeZone))
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                        .lineLimit(1)
                        .frame(width: step * Double(stride), alignment: .leading)
                        .accessibilityHidden(true)
                }
            }
        }
    }

    @ViewBuilder private func nowLine(pointsPerMinute: Double, marker: LiveGuideTimeline.Marker?) -> some View {
        if let marker {
            Rectangle().fill(Theme.Palette.accent).frame(width: 2)
                .frame(maxHeight: .infinity)
                .offset(x: LiveGuideMetrics.channelWidth + marker.minutes * pointsPerMinute)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct LiveGuideOverlapList: View {
    let channel: LiveGuideChannel
    let rows: [LiveGuideProgramme]
    let category: LiveGuideDiscovery.Kind?
    let choose: (LiveGuideProgramme?) -> Void
    @FocusState private var closeFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                Text("Overlapping listings").font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Cancel") { choose(nil) }.focused($closeFocused)
            }
            Text(verbatim: channel.guideName).font(Theme.Typography.cardTitle)
            ScrollView {
                LazyVStack(spacing: Theme.Space.sm) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                        Button { choose(row) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: "\(index + 1) · \(row.guideTitle(on: channel, category: category))")
                                    .font(Theme.Typography.body)
                                Text(verbatim: row.guideTime).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .buttonStyle(.bordered).accessibilityHint(Text("Programme details"))
                    }
                }
                .padding(Theme.Space.sm)
            }
        }
        .padding(Theme.Space.md)
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 620, minHeight: 340, idealHeight: 520)
        #endif
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .foregroundStyle(Theme.Palette.textPrimary)
        .onAppear { closeFocused = true }
        #if os(tvOS) || os(macOS)
        .onExitCommand { choose(nil) }
        #endif
    }
}

extension LiveGuideProgramme {
    var guideTime: String {
        let from = LiveGuideTimeline.label(start, withDate: true)
        guard !estimatedEnd else { return from }
        let to = LiveGuideTimeline.label(end, withDate: !Calendar.current.isDate(start, inSameDayAs: end))
        return "\(from) – \(to)"
    }
}

private extension LiveGuideDensity {
    var title: LocalizedStringKey {
        switch self {
        case .compact: return "Compact"
        case .standard: return "Standard"
        case .large: return "Large"
        }
    }
}

struct LiveGuideMetrics {
    let density: LiveGuideDensity
    let textScale: CGFloat
    #if os(tvOS)
    static let hours = 3.0
    static let channelWidth: CGFloat = 340
    private static let tv = true
    #else
    static let hours = 2.0
    static let channelWidth: CGFloat = 156
    private static let tv = false
    #endif
    func bottomInset(compact: CGFloat, safeArea: CGFloat) -> CGFloat {
        density.bottomInset(tv: Self.tv, textScale: textScale, compactInset: compact, safeArea: safeArea)
    }
    var rowHeight: CGFloat { (density.height(tv: Self.tv) * max(1, textScale)).rounded() }
    var rowSpacing: CGFloat { density == .compact ? 4 : (density == .large ? 12 : 8) }
    @MainActor var labelFont: Font { density == .large ? Theme.Typography.body : Theme.Typography.label }
    @MainActor var titleFont: Font { labelFont.weight(.semibold) }
}

/// The station opens its live page. A programme opens its own dated details.
struct LiveGuideRow: View {
    let channel: LiveGuideChannel
    let number: Int?
    let isFavourite: Bool
    let reminders: [LiveReminder]
    let model: LiveGuideModel
    let schedule: LiveGuideModel.Schedule?
    let window: ClosedRange<Date>
    let pointsPerMinute: Double
    let trackWidth: Double
    let now: Date
    let metrics: LiveGuideMetrics
    let onOpen: (LiveGuideChannel) -> Void
    let onPreview: (LiveGuideProgramme) -> Void
    var category: LiveGuideDiscovery.Kind? = nil
    var guideLogo: String? = nil

    var body: some View {
        HStack(spacing: 0) {
            Button { onOpen(channel) } label: { channelLabel }
                .guideCellStyle()
                .accessibilityHint(Text("Choose live source"))
                .liveChannelMenu(channel)
            track.frame(width: trackWidth, height: metrics.rowHeight, alignment: .leading)
        }
    }

    private var channelLabel: some View {
        HStack(spacing: Theme.Space.xs) {
            AsyncImage(url: channel.isEventListing ? nil : (guideLogo ?? channel.logo).flatMap(URL.init(string:))) { phase in
                if case .success(let image) = phase {
                    image.resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(Theme.Palette.textTertiary)
                }
            }
            .frame(width: logoSize, height: logoSize)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if let number {
                        Text(verbatim: String(number)).font(metrics.labelFont.monospacedDigit())
                            .foregroundStyle(Theme.Palette.textTertiary)
                            .accessibilityLabel(Text("Channel \(String(number))"))
                    }
                    if isFavourite {
                        Image(systemName: "star.fill").font(metrics.labelFont).foregroundStyle(Theme.Palette.accent)
                            .accessibilityLabel(Text("Favourite"))
                    }
                }
                Text(verbatim: channel.guideName).font(metrics.titleFont).foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(metrics.density == .compact ? 1 : 2)
            }
        }
        .accessibilityElement(children: .combine)
        .frame(width: LiveGuideMetrics.channelWidth - Theme.Space.xs, height: metrics.rowHeight, alignment: .leading)
        .padding(.trailing, Theme.Space.xs)
        .contentShape(Rectangle())
    }

    private var logoSize: CGFloat { min(metrics.rowHeight * 0.5, LiveGuideMetrics.channelWidth * 0.24) }

    @ViewBuilder private var track: some View {
        switch schedule {
        case .loaded(let programmes):
            let segments = LiveGuidePolicy.segments(LiveGuidePolicy.cells(programmes, window: window, pointsPerMinute: pointsPerMinute))
            if segments.isEmpty {
                watchLive(String(localized: "Nothing scheduled in this window · Watch live"))
            } else {
                HStack(spacing: 0) {
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                        switch segment {
                        case .gap(let width): Color.clear.frame(width: width)
                        case .cell(let cell): programmeButton(cell, rows: programmes)
                        }
                    }
                }
            }
        case .unavailable, .disabled:
            watchLive(String(localized: "No guide for this channel · Watch live"))
        case .loading, .none:
            Text("Loading guide…").font(Theme.Typography.label).foregroundStyle(Theme.Palette.textTertiary)
                .padding(.horizontal, Theme.Space.sm)
        }
    }

    private func programmeButton(_ cell: LiveGuideCell, rows: [LiveGuideProgramme]) -> some View {
        let count = LiveGuidePolicy.overlapping(cell.programme, in: rows).count
        let title = cell.programme.guideTitle(on: channel, category: category)
        let onAir = !cell.programme.estimatedEnd && cell.programme.isOn(at: now)
        let candidate = LiveReminderPolicy.reminder(for: channel, programme: cell.programme, in: reminders)
        let reminded = candidate.map { LiveReminderPolicy.slot($0, in: reminders) == .set } ?? false
        return Button { onPreview(cell.programme) } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if count > 1 {
                        Label { Text(verbatim: String(count)) } icon: { Image(systemName: "square.stack") }
                            .font(Theme.Typography.label).foregroundStyle(onAir ? Theme.Palette.onAccent : Theme.Palette.accent)
                    }
                    if reminded {
                        Image(systemName: "bell.fill").font(Theme.Typography.label).foregroundStyle(onAir ? Theme.Palette.onAccent : Theme.Palette.accent)
                    }
                    Text(verbatim: title).font(metrics.titleFont)
                        .foregroundStyle(onAir ? Theme.Palette.onAccent : Theme.Palette.textPrimary).lineLimit(metrics.density == .large ? 2 : 1)
                }
                Text(timeRange(cell.programme)).font(metrics.labelFont)
                    .foregroundStyle(onAir ? Theme.Palette.onAccent : Theme.Palette.textSecondary).lineLimit(1)
            }
            .padding(.horizontal, Theme.Space.xs)
            .frame(width: max(cell.width - 4, 0), height: metrics.rowHeight - 6, alignment: .leading)
            .vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .vortxGlassActive(onAir, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .padding(.horizontal, 2)
        }
        .guideCellStyle()
        .accessibilityLabel(Text("\(title), \(timeRange(cell.programme))\(onAir ? ", on now" : "")\(reminded ? ", reminder set" : "")"))
        .accessibilityHint(count > 1 ? Text("Choose from \(String(count)) overlapping listings") : Text("Programme details"))
        .liveChannelMenu(channel, programme: cell.programme, now: now, guide: model,
                         onPreview: { onPreview(cell.programme) })
    }

    private func watchLive(_ title: String) -> some View {
        Button { onOpen(channel) } label: {
            Text(title).font(metrics.labelFont).foregroundStyle(Theme.Palette.textSecondary)
                .lineLimit(metrics.density == .compact ? 1 : 2)
                .padding(.horizontal, Theme.Space.sm)
                .frame(width: max(trackWidth - 4, 0), height: metrics.rowHeight - 6, alignment: .leading)
                .vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .padding(.horizontal, 2)
        }
        .guideCellStyle()
        .liveChannelMenu(channel, onWatch: { onOpen(channel) })
    }

    private func timeRange(_ programme: LiveGuideProgramme) -> String {
        let start = LiveGuideTimeline.label(programme.start)
        return programme.estimatedEnd ? start : "\(start) – \(LiveGuideTimeline.label(programme.end))"
    }
}

private extension View {
    @ViewBuilder func guideCellStyle() -> some View {
#if os(tvOS)
        vortxCardButton(radius: Theme.Radius.control)
#else
        buttonStyle(.plain)
#endif
    }
}
