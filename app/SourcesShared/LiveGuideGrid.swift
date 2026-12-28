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
        var name: String { meta.name }
    }
    struct Rail: Identifiable {
        let id: String
        let title: String
        let items: [Listing]
        var playlist = ""
    }
    private(set) var channels: [LiveGuideChannel]
    private(set) var rows: [Rail] = []
    private(set) var byKey: [String: Listing] = [:]
    private(set) var hiddenKeys = Set<String>()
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
            let base = LiveGuideChannel.base(of: row)
            var seen: [String: String] = [:]
            let items = row.items.compactMap { meta -> Listing? in
                guard let channel = exact[LiveStationIdentity(base, meta.type, meta.id)] else { return nil }
                if let name = seen[channel.key] {
                    if name != meta.name { disputedStations.insert(channel.key) }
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
                                  items: items, playlist: base.isEmpty ? "" : LiveGuideChannel.digest(base)))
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

    /// Sort each playlist within its own positions. Form the guide from these same rails,
    /// retaining station identities, provider-number claims and legacy ambiguity from the full board.
    func applying(_ layouts: [String: LiveChannelLayout]) -> LiveStationBoard {
        guard !layouts.isEmpty else { return self }
        var ordered = rows
        let positions = Dictionary(grouping: rows.indices, by: { rows[$0].playlist })
        for (playlist, layout) in layouts where layout.groupOrder != .playlist || layout.hasMoves(groups: true) {
            guard let indices = positions[playlist] else { continue }
            let sorted = layout.arranged(indices.map { rows[$0] }, groups: true, by: { $0.title })
            for (index, rail) in zip(indices, sorted) { ordered[index] = rail }
        }
        var result = self
        result.rows = []
        result.channels = []
        result.byKey = [:]
        for rail in ordered {
            var items = rail.items
            if let layout = layouts[rail.playlist] {
                guard !layout.hidesGroup(rail.id) else { continue }
                items = layout.arranged(items.filter { !layout.hidesChannel($0.id) }, groups: false, by: { $0.name })
            }
            guard !items.isEmpty else { continue }
            for index in items.indices {
                let item = items[index]
                let channel = result.byKey[item.id]?.channel ??
                    item.channel.presenting(name: item.meta.name, logo: item.meta.logo ?? item.meta.poster)
                if channel != item.channel { items[index] = Listing(channel: channel, meta: item.meta) }
                if result.byKey[item.id] == nil {
                    result.channels.append(channel)
                    result.byKey[item.id] = items[index]
                    if let old = channel.legacyKey { result.byKey[old] = items[index] }
                }
            }
            result.rows.append(Rail(id: rail.id, title: rail.title, items: items, playlist: rail.playlist))
        }
        for station in channels where result.byKey[station.key] == nil {
            result.hiddenKeys.insert(station.key)
            result.hiddenKeys.insert("\(station.type)|\(station.id)")
        }
        return result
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
    @State private var replacement: LiveStationRoute?
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var profiles = ProfileStore.shared

    var body: some View {
        let channel = replacement?.channel ?? choice.channel
        let destination = LiveChannelDestination(channel: channel, access: choice.access,
            original: replacement, selection: $replacement)
        Group {
            if (channel.isLinearStation || channel.isEventListing) && !choice.access.allowsLinearDetail {
                Text("The channel list has changed. Open Live TV to choose a channel.")
            } else {
                #if os(tvOS)
                DetailView(type: channel.type, id: channel.id)
                #else
                iOSDetailView(id: channel.id, type: channel.type, title: replacement?.channel.name ?? title,
                              seedBackdrop: replacement == nil ? backdrop : nil,
                              seedLogo: replacement == nil ? logo : replacement?.channel.logo)
                #endif
            }
        }
        .safeAreaInset(edge: .bottom) {
            LiveAlternativeButton(page: destination)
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

    @MainActor init(channel: LiveGuideChannel, access: LiveStationAccess, original: LiveStationRoute?,
                    selection: Binding<LiveStationRoute?>) {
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
        channel.legacyKey == nil || boundAlternative ? LiveGuideChannel.digest(channel.addonBase) : nil
    }

    @MainActor var isCurrent: Bool {
        guard selection.wrappedValue == original, access.accepts(channel),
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

    @MainActor func navigation(type: String, id: String, schedule: LiveProgrammeSchedule? = nil) -> LiveChannelNavigation? {
        guard isCurrent, type == channel.type, id == channel.id else { return nil }
        let core = CoreBridge.shared
        let owner = PlaybackMutationTarget.capture(core: core)
        guard let registry = core.nativeRegistryBinding,
              let viewer = ProfileStore.shared.activeID, registry.profileID == viewer.uuidString,
              ProfileStore.shared.active?.isKids == false, !ProfileStore.shared.needsPicker,
              owner.stillOwnsCurrentContext(core: core),
              let steps = access.catalogue?.visible.channelSteps(for: channel) else { return nil }
        let navigation = LiveChannelNavigation(steps: steps, registry: registry, owner: owner,
                                               hasAlternatives: hasAlternatives,
                                               layoutRevision: LiveTVPreferences.shared.layoutRevision,
                                               original: selection.wrappedValue, selection: selection,
                                               visit: LiveTVPreferences.shared.beginPlayback(steps.current),
                                               schedule: schedule?.base == steps.current.addonBase ? schedule : nil)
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

    @MainActor func confirmPlayback(_ meta: PlaybackMeta?) {
        guard let meta, isCurrent,
              LiveStationAccess().accepts(steps.current),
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

    private struct Viewer: Hashable {
        let binding: UUID
        let registry: UUID?
    }

    var body: some View {
        if profiles.active?.isKids == false && !profiles.needsPicker && LiveStationAccess().canBrowseGuide,
           let board = LiveStationAccess().catalogue?.visible {
            let rows = core.liveBoardRows
            let listed = Set(channels)
            let visible = board.channels.filter(listed.contains)
            let disabled = LiveGuideChannel.disabledSchedules(in: rows)
                .union(live.declinedSchedules(registry: core.nativeRegistryBinding?.generation))
            let events = LiveGuideChannel.eventKinds(from: rows, channels: visible, visibleGroups: board.groupKeys)
            ViewerGuideGrid(channels: visible, events: events, disabled: disabled, onOpen: onOpen)
                .id(Viewer(binding: live.binding, registry: core.nativeRegistryBinding?.generation))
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

    @StateObject private var model: LiveGuideModel
    init(channels: [LiveGuideChannel], events: [String: LiveGuideDiscovery.Kind], disabled: Set<String>,
         onOpen: @escaping (LiveGuideChannel) -> Void) {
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
        }, onLoaded: { channel, rows, now in
            guard access.allowsSchedule(channel), access.accepts(channel) else { return }
            live.reconcile(channel, programmes: rows, binding: binding, now: now)
        }))
    }
    @StateObject private var numberEntry = LiveChannelNumberModel()
    @State private var numbers = LiveChannelNumbers.Lineup()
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
    }

    private struct Preview {
        let channel: LiveGuideChannel
        let programme: LiveGuideProgramme
    }

    private var metrics: LiveGuideMetrics {
        LiveGuideMetrics(density: density, textScale: CGFloat(theme.effectiveTextScale))
    }

    var body: some View {
        let shown = favouritesOnly ? channels.filter { live.isFavourite(live.favouriteKey(for: $0)) } : channels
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
            } else if agenda {
                LiveSportsAgendaView(channels: shown, disabled: disabled, model: model, now: now,
                                     close: closeSearch, onOpen: open)
            } else if finding {
                discovery(shown)
            } else {
                grid(shown)
            }
        }
        .overlay(alignment: .topTrailing) { LiveChannelNumberOverlay(model: numberEntry) }
        #if os(macOS)
        .modifier(LiveChannelNumberKeys(model: numberEntry, numbers: numbers, open: open, enabled: !finding))
        #endif
        #if os(tvOS) || os(macOS)
        .onExitCommand(perform: searchExitAction)
        #endif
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
        .onAppear { resize(); refreshNumbers() }
        .onValueChange(of: narrow) { _ in resize() }
        .onValueChange(of: scenePhase) { phase in
            if phase == .active { refresh(Date()) }
            if phase == .background { numberEntry.cancel(); model.suspendReads() }
        }
        .onValueChange(of: channels) { _ in refreshNumbers() }
        .onValueChange(of: disabled) { keys in
            model.suppressSchedules(keys)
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
                            LiveGuideRow(channel: channel, number: numbers.byKey[channel.key],
                                         isFavourite: live.isFavourite(live.favouriteKey(for: channel)),
                                         reminders: live.reminders, model: model,
                                         schedule: excluded ? .disabled : model.schedules[channel], window: timeline.window,
                                         pointsPerMinute: pointsPerMinute, trackWidth: trackWidth, now: now,
                                         metrics: metrics, onOpen: open, onPreview: { show($0, on: channel) },
                                         category: events[channel.key])
                                .id(channel.presentationID)
                                .task(id: Read(now: now, disabled: excluded)) {
                                    if scenePhase == .active && !Task.isCancelled && !excluded { model.request(channel) }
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
        guard model.current(), let catalogue = LiveStationAccess().catalogue else { numbers = .init(); return }
        let complete = live.numbering(for: catalogue.complete.channels, binding: live.binding)
        numbers = complete.restricted(to: channels)
    }

    private var open: (LiveGuideChannel) -> Void {
        let access = LiveStationAccess()
        return { channel in
            guard access.canBrowseGuide, access.accepts(channel) else { return }
            onOpen(channel)
        }
    }

    private var previous: LiveGuideChannel? {
        live.previousKey.flatMap { key in channels.first { $0.matches(key) } }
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
                    sizeButton
                    if !finding, let previous {
                        let open = self.open
                        Button { open(previous) } label: {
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
        let matches = LiveGuideDiscovery(channels: shown, events: events, schedules: model.schedules,
                                         sportsOnly: sportsOnly, query: query, now: now, disabled: disabled)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: metrics.rowSpacing) {
                    Text("Search covers channels and programmes already loaded in the guide.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                        .id("guide-search-top")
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

    private func show(_ programme: LiveGuideProgramme, on channel: LiveGuideChannel) {
        guard model.current(), LiveStationAccess().allowsSchedule(channel), channels.contains(channel),
              case .loaded(let rows) = model.schedules[channel],
              rows.contains(programme) else { return }
        searchFocused = false
        preview = Preview(channel: channel, programme: programme)
    }

    private var currentPreview: Preview? {
        guard let preview, model.current(), !disabled.contains(preview.channel.stationKey), channels.contains(preview.channel),
              case .loaded(let rows) = model.schedules[preview.channel],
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
        if case .loaded(let programmes) = model.schedules[channel] {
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
                    Text(mark, format: Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone))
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

extension LiveGuideProgramme {
    var guideTime: String {
        let from = start.formatted(date: .abbreviated, time: .shortened)
        guard !estimatedEnd else { return from }
        let to = end.formatted(date: Calendar.current.isDate(start, inSameDayAs: end) ? .omitted : .abbreviated,
                               time: .shortened)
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
            AsyncImage(url: channel.isEventListing ? nil : channel.logo.flatMap(URL.init(string:))) { phase in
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
                        case .cell(let cell): programmeButton(cell)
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

    private func programmeButton(_ cell: LiveGuideCell) -> some View {
        let title = cell.programme.guideTitle(on: channel, category: category)
        let onAir = !cell.programme.estimatedEnd && cell.programme.isOn(at: now)
        let candidate = LiveReminderPolicy.reminder(for: channel, programme: cell.programme, in: reminders)
        let reminded = candidate.map { LiveReminderPolicy.slot($0, in: reminders) == .set } ?? false
        return Button { onPreview(cell.programme) } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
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
        .accessibilityHint(Text("Programme details"))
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
        let start = programme.start.formatted(date: .omitted, time: .shortened)
        return programme.estimatedEnd ? start : "\(start) – \(programme.end.formatted(date: .omitted, time: .shortened))"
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
