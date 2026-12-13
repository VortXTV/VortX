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
                                ForEach(shown) { channel in
                                    LiveGuideRow(channel: channel, number: numbers[channel.key],
                                                 isFavourite: live.isFavourite(channel.key),
                                                 reminders: reminderIDs,
                                                 schedule: model.schedules[channel.id], window: window,
                                                 pointsPerMinute: pointsPerMinute, trackWidth: trackWidth, now: now, onOpen: open)
                                        .onAppear { model.request(channel) }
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
            .background(onAir ? Theme.Palette.accent.opacity(0.24) : Theme.Palette.surface1,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .padding(.horizontal, 2)
        }
        .guideCellStyle()
        .accessibilityLabel(Text("\(cell.programme.title), \(timeRange(cell.programme))\(onAir ? ", on now" : "")\(reminded ? ", reminder set" : "")"))
        .liveChannelMenu(key: channel.key, name: channel.name, programme: cell.programme, now: now) { onOpen(channel) }
    }

    private func watchLive(_ title: String) -> some View {
        Button { onOpen(channel) } label: {
            Text(title).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                .padding(.horizontal, Theme.Space.sm)
                .frame(width: max(trackWidth - 4, 0), height: LiveGuideMetrics.rowHeight - 6, alignment: .leading)
                .background(Theme.Palette.surface1, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .padding(.horizontal, 2)
        }
        .guideCellStyle()
        .liveChannelMenu(key: channel.key, name: channel.name) { onOpen(channel) }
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
