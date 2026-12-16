import SwiftUI
import Combine

extension LiveGuideChannel {
    /// The guide's channels: every live catalog row's items, unique, in row order. A row id is
    /// `<add-on manifest URL>|<type>|<catalog>`, which names the add-on that serves each channel's schedule.
    static func channels(from rows: [CoreBoardRow]) -> [LiveGuideChannel] {
        LiveGuidePolicy.channels(from: rows.map { row in
            (base: String(row.id.split(separator: "|", maxSplits: 1).first ?? ""),
             items: row.items.map { (id: $0.id, type: $0.type, name: $0.name, logo: $0.logo ?? $0.poster) })
        })
    }
}

/// Changes stay on the Live tab's original navigation stack, including when the
/// player itself is presented by a separate window. Each station gets fresh detail state.
struct LiveChannelPage: View {
    let id: String
    let type: String
    var title: String = ""
    var backdrop: String? = nil
    var logo: String? = nil
    @State private var replacement: LiveGuideChannel?

    var body: some View {
        let currentID = replacement?.id ?? id
        let currentType = replacement?.type ?? type
        Group {
            #if os(tvOS)
            DetailView(type: currentType, id: currentID)
            #else
            iOSDetailView(id: currentID, type: currentType, title: replacement?.name ?? title,
                          seedBackdrop: replacement == nil ? backdrop : nil,
                          seedLogo: replacement == nil ? logo : replacement?.logo)
            #endif
        }
        .id(LiveChannelKey.make(type: currentType, id: currentID))
        .environment(\.liveChannelPage, LiveChannelDestination(type: currentType, id: currentID, selection: $replacement))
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
    let type: String
    let id: String
    let selection: Binding<LiveGuideChannel?>

    @MainActor func navigation(type: String, id: String, schedule: LiveProgrammeSchedule? = nil) -> LiveChannelNavigation? {
        guard type == self.type, id == self.id else { return nil }
        let core = CoreBridge.shared
        let owner = PlaybackMutationTarget.capture(core: core)
        guard let registry = core.nativeRegistryBinding,
              let viewer = ProfileStore.shared.activeID, registry.profileID == viewer.uuidString,
              ProfileStore.shared.active?.isKids == false, !ProfileStore.shared.needsPicker,
              owner.stillOwnsCurrentContext(core: core),
              let steps = LiveGuidePolicy.channelSteps(in: LiveGuideChannel.channels(from: core.liveBoardRows),
                                                      type: type, id: id, includingSingle: schedule != nil) else { return nil }
        let navigation = LiveChannelNavigation(steps: steps, registry: registry, owner: owner,
                                               original: selection.wrappedValue, selection: selection,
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

    var schedule: LiveProgrammeSchedule? = nil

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
        let live = LiveTVPreferences.shared
        guard isCurrent, steps.permits(station, in: LiveGuideChannel.channels(from: CoreBridge.shared.liveBoardRows)),
              isCurrent else { return false }
        leave()
        guard isCurrent else { return false }
        live.recordOpened(station.key)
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

    @StateObject private var model = LiveGuideModel()
    @StateObject private var numberEntry = LiveChannelNumberModel()
    @ObservedObject private var live = LiveTVPreferences.shared
    @State private var window = LiveGuidePolicy.window(now: Date(), hours: LiveGuideMetrics.hours)
    @State private var now = Date()
    @State private var favouritesOnly = false
    private let tick = Timer.publish(every: 60, on: .main, in: .common).autoconnect()

    var body: some View {
        let numbers = LiveChannelNumbers.numbers(for: channels)
        let shown = favouritesOnly ? channels.filter { live.isFavourite($0.key) } : channels
        let reminderIDs = Set(live.reminders.map(\.id))
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            controls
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
                                    LiveGuideRow(channel: channel, number: numbers[channel.key],
                                                 isFavourite: live.isFavourite(channel.key),
                                                 reminders: reminderIDs,
                                                 schedule: model.schedules[channel], window: window,
                                                 pointsPerMinute: pointsPerMinute, trackWidth: trackWidth, now: now, onOpen: open)
                                        .id(channel) // retire old preview actions on a same-key provider replacement
                                        .task(id: channel) { model.request(channel) }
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
        .modifier(LiveChannelNumberKeys(model: numberEntry, channels: channels, open: open))
#endif
        .onReceive(tick) { now = $0 }
    }

    /// Opening a channel from the guide, by programme, number or the previous-channel chip, also files it in
    /// the profile's recent channels.
    private func open(_ channel: LiveGuideChannel) {
        live.recordOpened(channel.key)
        onOpen(channel)
    }

    private var previous: LiveGuideChannel? {
        live.previousKey.flatMap { key in channels.first { $0.key == key } }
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
    static let numberWidth: CGFloat = 40
#else
    static let hours = 2.0
    static let channelWidth: CGFloat = 156
    static let rowHeight: CGFloat = 72
    static let numberWidth: CGFloat = 22
#endif
    static let rowSpacing: CGFloat = 8
    static let pageHalfHours = 3
}

/// One channel: its number, logo, name and favourite star, then its programmes laid along the window.
private struct LiveGuideRow: View {
    let channel: LiveGuideChannel
    let number: Int?
    let isFavourite: Bool
    /// Reminder ids (`LiveReminderPolicy.id`) set for this profile, so a reminded programme shows its bell.
    let reminders: Set<String>
    @State private var preview: LiveGuideProgramme?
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
        let reminded = reminders.contains(LiveReminderPolicy.id(channelKey: channel.key, start: cell.programme.start))
        return Button { onOpen(channel) } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if reminded {
                        Image(systemName: "bell.fill").font(Theme.Typography.label).foregroundStyle(Theme.Palette.accent)
                    }
                    Text(cell.programme.title).font(Theme.Typography.label.weight(.semibold))
                        .foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
                }
                Text(timeRange(cell.programme)).font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
            }
            .padding(.horizontal, Theme.Space.xs)
            .frame(width: max(cell.width - 4, 0), height: LiveGuideMetrics.rowHeight - 6, alignment: .leading)
            .vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .vortxGlassActive(onAir, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .padding(.horizontal, 2)
        }
        .guideCellStyle()
        .accessibilityLabel(Text("\(cell.programme.title), \(timeRange(cell.programme))\(onAir ? ", on now" : "")\(reminded ? ", reminder set" : "")"))
        .liveChannelMenu(key: channel.key, name: channel.name, programme: cell.programme, now: now,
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
        .liveChannelMenu(key: channel.key, name: channel.name, onWatch: { onOpen(channel) })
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
