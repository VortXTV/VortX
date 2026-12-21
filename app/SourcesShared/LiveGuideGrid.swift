import SwiftUI
import Combine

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
    }
    let channels: [LiveGuideChannel]
    var rows: [Rail] = []
    var byKey: [String: Listing] = [:]

    init(_ source: [CoreBoardRow]) {
        channels = LiveGuideChannel.channels(from: source)
        let exact = Dictionary(channels.map { ([$0.addonBase, $0.type, $0.id], $0) }, uniquingKeysWith: { first, _ in first })
        for row in source {
            let base = LiveGuideChannel.base(of: row)
            var seen = Set<String>()
            let items = row.items.compactMap { meta -> Listing? in
                guard let channel = exact[[base, meta.type, meta.id]], seen.insert(channel.key).inserted else { return nil }
                let listing = Listing(channel: channel, meta: meta)
                if byKey[channel.key] == nil {
                    byKey[channel.key] = listing
                    if let old = channel.legacyKey { byKey[old] = listing }
                }
                return listing
            }
            if !items.isEmpty {
                rows.append(.init(id: "rail." + LiveGuideChannel.digest(row.id), title: row.title, items: items))
            }
        }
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
    @State private var replacement: LiveGuideChannel?

    var body: some View {
        let channel = replacement ?? choice.channel
        let destination = LiveChannelDestination(channel: channel, access: choice.access,
            original: replacement, selection: $replacement)
        Group {
            #if os(tvOS)
            DetailView(type: channel.type, id: channel.id)
            #else
            iOSDetailView(id: channel.id, type: channel.type, title: replacement?.name ?? title,
                          seedBackdrop: replacement == nil ? backdrop : nil,
                          seedLogo: replacement == nil ? logo : replacement?.logo)
            #endif
        }
        .id(channel.stationKey)
        .environment(\.liveChannelPage, channel.isLinearStation ? destination : nil)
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
    let original: LiveGuideChannel?
    let selection: Binding<LiveGuideChannel?>

    /// Catalogue-only stations still use independent source add-ons when the listing is unambiguous.
    var provider: String? { channel.legacyKey == nil ? LiveGuideChannel.digest(channel.addonBase) : nil }
    @MainActor var isCurrent: Bool {
        selection.wrappedValue == original && access.accepts(channel)
    }

    @MainActor func admitsPlayback(type: String?, id: String?, origin: String?, selected: String?) -> Bool {
        guard isCurrent, channel.type == type, channel.id == id, provider == selected else { return false }
        return provider == nil || origin == channel.addonBase
    }

    @MainActor func navigation(type: String, id: String, schedule: LiveProgrammeSchedule? = nil) -> LiveChannelNavigation? {
        guard isCurrent, type == channel.type, id == channel.id else { return nil }
        let core = CoreBridge.shared
        let owner = PlaybackMutationTarget.capture(core: core)
        guard let registry = core.nativeRegistryBinding,
              let viewer = ProfileStore.shared.activeID, registry.profileID == viewer.uuidString,
              ProfileStore.shared.active?.isKids == false, !ProfileStore.shared.needsPicker,
              owner.stillOwnsCurrentContext(core: core),
              let steps = LiveGuidePolicy.channelSteps(in: LiveGuideChannel.channels(from: core.liveBoardRows),
                                                      type: type, id: id, stationKey: channel.stationKey,
                                                      includingSingle: true) else { return nil }
        let navigation = LiveChannelNavigation(steps: steps, registry: registry, owner: owner,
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
    let original: LiveGuideChannel?
    let selection: Binding<LiveGuideChannel?>

    let visit: LiveTVPreferences.Visit
    var schedule: LiveProgrammeSchedule? = nil

    @MainActor func confirmPlayback(_ meta: PlaybackMeta?) {
        guard let meta, isCurrent,
              LiveGuideChannel.channels(from: CoreBridge.shared.liveBoardRows, matching: steps.current)
                .contains(steps.current), isCurrent else { return }
        LiveTVPreferences.shared.confirmPlayback(visit, type: meta.type, libraryID: meta.libraryId, videoID: meta.videoId)
    }

    /// An add-on replacement can rotate authority before the corresponding board update arrives.
    @MainActor var isCurrent: Bool {
        let core = CoreBridge.shared
        return ProfileStore.shared.activeID?.uuidString == registry.profileID &&
            ProfileStore.shared.active?.isKids == false && !ProfileStore.shared.needsPicker &&
            LiveTVPreferences.shared.profileID == registry.profileID && selection.wrappedValue == original &&
            owner.stillOwnsCurrentContext(core: core) && core.nativeRegistryBinding == registry
    }

    /// The destination is the normal source picker. There is no speculative stream lookup
    /// and the previous stream is torn down before the new detail page is selected.
    @MainActor func open(_ station: LiveGuideChannel, leave: () -> Void) -> Bool {
        guard isCurrent, steps.permits(station, in: LiveGuideChannel.channels(from: CoreBridge.shared.liveBoardRows)),
              isCurrent else { return false }
        leave()
        guard isCurrent else { return false }
        selection.wrappedValue = station
        return true
    }
}

/// The TV guide grid shared by Apple TV, iPhone, iPad and Mac: channels down the side, a paged window of
/// programmes across (Earlier / Now / Later), a line at the current time. Each row asks for its channel's
/// schedule only when it scrolls into view. Selecting any programme opens that channel; its menu adds the
/// channel to favourites or sets a reminder. Channels carry their number (list position for now), the
/// Favourites chip narrows the guide to them, and the previous channel is one press away. On a Mac, typing a
/// channel number jumps straight to it.
struct LiveGuideGrid: View {
    let channels: [LiveGuideChannel]
    let onOpen: (LiveGuideChannel) -> Void
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var core = CoreBridge.shared

    private struct Viewer: Hashable {
        let binding: UUID
        let registry: UUID?
    }

    var body: some View {
        let listed = Set(LiveGuideChannel.channels(from: core.liveBoardRows))
        ViewerGuideGrid(channels: channels.filter(listed.contains), onOpen: onOpen)
            .id(Viewer(binding: live.binding, registry: core.nativeRegistryBinding?.generation))
    }
}

private struct ViewerGuideGrid: View {
    let channels: [LiveGuideChannel]
    let onOpen: (LiveGuideChannel) -> Void

    @StateObject private var model: LiveGuideModel
    init(channels: [LiveGuideChannel], onOpen: @escaping (LiveGuideChannel) -> Void) {
        self.channels = channels
        self.onOpen = onOpen
        let access = LiveStationAccess()
        let binding = LiveTVPreferences.shared.binding
        _model = StateObject(wrappedValue: LiveGuideModel(current: { access.isCurrent }, listed: { channel in
            LiveGuideChannel.channels(from: CoreBridge.shared.liveBoardRows, matching: channel).contains(channel)
        }, onLoaded: { channel, rows, now in
            guard access.accepts(channel) else { return }
            LiveTVPreferences.shared.reconcile(channel, programmes: rows, binding: binding, now: now)
        }))
    }
    @StateObject private var numberEntry = LiveChannelNumberModel()
    @State private var numbers = LiveChannelNumbers.Lineup()
    @ObservedObject private var live = LiveTVPreferences.shared
    @State private var window = LiveGuidePolicy.window(now: Date(), hours: LiveGuideMetrics.hours)
    @State private var now = Date()
    @State private var favouritesOnly = false
    private let tick = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    var body: some View {
        let admitted = model.current()
        let shown = favouritesOnly ? channels.filter { live.isFavourite(live.favouriteKey(for: $0)) } : channels
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            controls
            if numbers.conflict {
                Text("Conflicting channel numbers use local shortcuts.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            if shown.isEmpty {
                Text("No favourite channels yet. Open a channel's menu in the guide or on Live TV and choose Add to favourites.")
                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                GeometryReader { geometry in
                    let trackWidth = max(geometry.size.width - LiveGuideMetrics.channelWidth, 1)
                    let pointsPerMinute = trackWidth / (LiveGuideMetrics.hours * 60)
                    VStack(alignment: .leading, spacing: Theme.Space.xs) {
                        ruler(pointsPerMinute: pointsPerMinute)
                        ScrollView(.vertical) {
                            LazyVStack(alignment: .leading, spacing: LiveGuideMetrics.rowSpacing) {
                                ForEach(shown, id: \.key) { channel in
                                    LiveGuideRow(channel: channel, number: numbers.byKey[channel.key],
                                                 isFavourite: live.isFavourite(live.favouriteKey(for: channel)),
                                                 reminders: live.reminders, model: model,
                                                 schedule: admitted ? model.schedules[channel] : nil, window: window,
                                                 pointsPerMinute: pointsPerMinute, trackWidth: trackWidth, now: now, onOpen: open)
                                        .id(channel.presentationID)
                                        .task(id: now) { if !Task.isCancelled { model.request(channel) } }
                                }
                            }
                            .overlay(alignment: .topLeading) { nowLine(pointsPerMinute: pointsPerMinute) }
                        }
                    }
                }
            }
        }
        .overlay(alignment: .topTrailing) { LiveChannelNumberOverlay(model: numberEntry) }
#if os(macOS)
        .modifier(LiveChannelNumberKeys(model: numberEntry, numbers: numbers, open: open))
#endif
        .onReceive(tick) { now = $0 }
        .onAppear { refreshNumbers() }
        .onValueChange(of: channels) { _ in refreshNumbers() }
        .onDisappear { numberEntry.cancel(); model.suspendReads() }
    }

    private func refreshNumbers() {
        numberEntry.cancel()
        numbers = model.current() ? live.numbering(for: channels, binding: live.binding) : .init()
    }

    /// Programme, number and Previous all go to source selection before a visit can count.
    private var open: (LiveGuideChannel) -> Void {
        let access = LiveStationAccess()
        return { channel in
            guard access.accepts(channel) else { return }
            onOpen(channel)
        }
    }

    private var previous: LiveGuideChannel? {
        live.previousKey.flatMap { key in channels.first { $0.matches(key) } }
    }

    private var controls: some View {
        ScrollView(.horizontal, showsIndicators: false) { controlChips }
    }

    private var controlChips: some View {
        HStack(spacing: Theme.Space.sm) {
            Button { window = LiveGuidePolicy.shifted(window, halfHours: -LiveGuideMetrics.pageHalfHours) } label: {
                Label("Earlier", systemImage: "chevron.left")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            Button { window = LiveGuidePolicy.window(now: Date(), hours: LiveGuideMetrics.hours) } label: { Text("Now") }
                .buttonStyle(ChipButtonStyle(selected: window.contains(now)))
            Button { window = LiveGuidePolicy.shifted(window, halfHours: LiveGuideMetrics.pageHalfHours) } label: {
                Label("Later", systemImage: "chevron.right")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            if !live.favourites.isEmpty || favouritesOnly {
                Button { favouritesOnly.toggle() } label: {
                    Label("Favourites", systemImage: favouritesOnly ? "star.fill" : "star")
                }
                .buttonStyle(ChipButtonStyle(selected: favouritesOnly))
                .accessibilityAddTraits(favouritesOnly ? .isSelected : [])
            }
            if let previous {
                let open = self.open
                Button { open(previous) } label: {
                    Label { Text("Previous: \(previous.name)") } icon: { Image(systemName: "arrow.uturn.backward") }
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                .accessibilityLabel(Text("Previous channel, \(previous.name)"))
            }
            Text(window.lowerBound.formatted(.dateTime.weekday(.wide).day().month()))
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        }
        .padding(.vertical, Theme.Space.xs)   // room for the chips' focus lift
    }

    private func ruler(pointsPerMinute: Double) -> some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: LiveGuideMetrics.channelWidth, height: 1)
            ForEach(LiveGuidePolicy.marks(window), id: \.self) { mark in
                Text(mark.formatted(date: .omitted, time: .shortened))
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    .frame(width: 30 * pointsPerMinute, alignment: .leading)
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private func nowLine(pointsPerMinute: Double) -> some View {
        if window.contains(now) {
            Rectangle().fill(Theme.Palette.accent).frame(width: 2)
                .frame(maxHeight: .infinity)
                .offset(x: LiveGuideMetrics.channelWidth + now.timeIntervalSince(window.lowerBound) / 60 * pointsPerMinute)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

enum LiveGuideMetrics {
#if os(tvOS)
    static let hours = 3.0
    static let channelWidth: CGFloat = 340
    static let rowHeight: CGFloat = 104
    /// Room for a three-digit channel number before the logo.
    static let numberWidth: CGFloat = 60
#else
    static let hours = 2.0
    static let channelWidth: CGFloat = 156
    static let rowHeight: CGFloat = 72
    static let numberWidth: CGFloat = 38
#endif
    static let rowSpacing: CGFloat = 8
    static let pageHalfHours = 3
}

/// One channel: its number, logo, name and favourite star, then its programmes laid along the window.
private struct LiveGuideRow: View {
    let channel: LiveGuideChannel
    let number: Int?
    let isFavourite: Bool
    let reminders: [LiveReminder]
    @State private var preview: LiveGuideProgramme?
    let model: LiveGuideModel
    let schedule: LiveGuideModel.Schedule?
    let window: ClosedRange<Date>
    let pointsPerMinute: Double
    let trackWidth: Double
    let now: Date
    let onOpen: (LiveGuideChannel) -> Void

    var body: some View {
        HStack(spacing: 0) {
            channelLabel
            track.frame(width: trackWidth, height: LiveGuideMetrics.rowHeight, alignment: .leading)
        }
        .alert(Text(verbatim: channel.name), isPresented: Binding(
            get: { preview != nil }, set: { if !$0 { preview = nil } }
        ), presenting: preview) { _ in
            Button("Done", role: .cancel) {}
        } message: { programme in
            Text(verbatim: programmeDetails(programme))
        }
    }

    private func programmeDetails(_ selected: LiveGuideProgramme) -> String {
        var lines = [selected.title, timeRange(selected)]
        if case .loaded(let programmes) = schedule {
            let listing = LiveGuidePolicy.nowAndNext(programmes, at: Date())
            if let current = listing.current { lines.append(String(localized: "Now \(current.title)")) }
            if let next = listing.next {
                let time = next.start.formatted(date: .omitted, time: .shortened)
                lines.append(String(localized: "Next at \(time)  \(next.title)"))
            }
        }
        if let summary = selected.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            lines.append(String(summary.prefix(420)))
        }
        return lines.joined(separator: "\n")
    }

    private var channelLabel: some View {
        HStack(spacing: Theme.Space.xs) {
            if let number {
                Text(verbatim: String(number)).font(Theme.Typography.label.monospacedDigit())
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .frame(minWidth: LiveGuideMetrics.numberWidth, alignment: .trailing)
                    .accessibilityLabel(Text("Channel \(String(number))"))
            }
            AsyncImage(url: channel.logo.flatMap(URL.init(string:))) { phase in
                if case .success(let image) = phase {
                    image.resizable().aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right").foregroundStyle(Theme.Palette.textTertiary)
                }
            }
            .frame(width: LiveGuideMetrics.rowHeight * 0.5, height: LiveGuideMetrics.rowHeight * 0.5)
            Text(channel.name).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textPrimary).lineLimit(2)
            if isFavourite {
                Image(systemName: "star.fill").font(Theme.Typography.label).foregroundStyle(Theme.Palette.accent)
                    .accessibilityLabel(Text("Favourite"))
            }
        }
        .accessibilityElement(children: .combine)
        .frame(width: LiveGuideMetrics.channelWidth - Theme.Space.xs, alignment: .leading)
        .padding(.trailing, Theme.Space.xs)
    }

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
        case .unavailable:
            watchLive(String(localized: "No guide for this channel · Watch live"))
        case .loading, .none:
            Text("Loading guide…").font(Theme.Typography.label).foregroundStyle(Theme.Palette.textTertiary)
                .padding(.horizontal, Theme.Space.sm)
        }
    }

    private func programmeButton(_ cell: LiveGuideCell) -> some View {
        let onAir = cell.programme.isOn(at: now)
        let candidate = LiveReminderPolicy.reminder(for: channel, programme: cell.programme, in: reminders)
        let reminded = candidate.map { LiveReminderPolicy.slot($0, in: reminders) == .set } ?? false
        return Button { onOpen(channel) } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if reminded {
                        Image(systemName: "bell.fill").font(Theme.Typography.label).foregroundStyle(onAir ? Theme.Palette.onAccent : Theme.Palette.accent)
                    }
                    Text(cell.programme.title).font(Theme.Typography.label.weight(.semibold))
                        .foregroundStyle(onAir ? Theme.Palette.onAccent : Theme.Palette.textPrimary).lineLimit(1)
                }
                Text(timeRange(cell.programme)).font(Theme.Typography.label)
                    .foregroundStyle(onAir ? Theme.Palette.onAccent : Theme.Palette.textSecondary).lineLimit(1)
            }
            .padding(.horizontal, Theme.Space.xs)
            .frame(width: max(cell.width - 4, 0), height: LiveGuideMetrics.rowHeight - 6, alignment: .leading)
            .vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .vortxGlassActive(onAir, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .padding(.horizontal, 2)
        }
        .guideCellStyle()
        .accessibilityLabel(Text("\(cell.programme.title), \(timeRange(cell.programme))\(onAir ? ", on now" : "")\(reminded ? ", reminder set" : "")"))
        .liveChannelMenu(channel, programme: cell.programme, now: now, guide: model,
                         onPreview: { preview = cell.programme }, onWatch: { onOpen(channel) })
    }

    private func watchLive(_ title: String) -> some View {
        Button { onOpen(channel) } label: {
            Text(title).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                .padding(.horizontal, Theme.Space.sm)
                .frame(width: max(trackWidth - 4, 0), height: LiveGuideMetrics.rowHeight - 6, alignment: .leading)
                .vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .padding(.horizontal, 2)
        }
        .guideCellStyle()
        .liveChannelMenu(channel, onWatch: { onOpen(channel) })
    }

    private func timeRange(_ programme: LiveGuideProgramme) -> String {
        "\(programme.start.formatted(date: .omitted, time: .shortened)) – \(programme.end.formatted(date: .omitted, time: .shortened))"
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
