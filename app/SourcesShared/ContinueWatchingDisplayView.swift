import SwiftUI

extension CWAirInventory {
    init?(meta: CoreMetaItem) {
        guard meta.type == "series", !meta.indicatesLive, meta.permitsAirInventory,
              let videos = meta.videos, videos.count <= 10_000 else { return nil }
        self.init(titleID: meta.id, episodes: videos.map {
            .init(id: $0.id, season: $0.season, number: $0.episode,
                  released: $0.released, admitted: $0.permitsAirInventory && $0.labelScope.allows(meta.id))
        })
    }
}

@MainActor extension HomeCatalogueStore {
    var watchingOwner: Owner? {
        guard ProfileStore.shared.pickerPresentation().pinChallenge == nil else { return nil }
        return owner
    }

    var watchingDisplay: CWDisplayOptions {
        guard let owner = watchingOwner, let data = UserDefaults.standard.data(forKey: owner.watchingKey),
              data.count < 1024, let options = try? JSONDecoder().decode(CWDisplayOptions.self, from: data)
        else { return .init() }
        return options
    }

    /// A picker may return after a profile or account round trip. Keep the original viewer and
    /// change only the chosen field, without changing history, the provider or the Home layout.
    func watchingChoice<T>(_ key: WritableKeyPath<CWDisplayOptions, T>, for original: Owner) -> Binding<T> {
        let initial = watchingDisplay[keyPath: key]
        return Binding(get: { self.watchingOwner == original ? self.watchingDisplay[keyPath: key] : initial },
                       set: { value in
            guard self.watchingOwner == original else { return }
            var next = self.watchingDisplay
            next[keyPath: key] = value
            guard let data = try? JSONEncoder().encode(next), self.owner == original else { return }
            self.objectWillChange.send()
            guard self.watchingOwner == original else { return }
            UserDefaults.standard.set(data, forKey: original.watchingKey)
        })
    }
}

extension CWDisplayOptions.Mode {
    var label: String {
        switch self {
        case .all: String(localized: "Recent activity")
        case .minutes30: String(localized: "Finish within 30 min")
        case .minutes60: String(localized: "Finish within 60 min")
        case .minutes120: String(localized: "Finish within 120 min")
        case .idle: String(localized: "Idle for 30+ days")
        case .lastAir: String(localized: "Latest air date")
        }
    }
}

struct CWDisplaySettings: View {
    @ObservedObject private var store = HomeCatalogueStore.shared

    var body: some View {
        if let owner = store.watchingOwner {
            #if os(tvOS)
            let primary = String(localized: "Continue Watching · Select")
            #elseif os(macOS)
            let primary = String(localized: "Continue Watching · Click or Return")
            #else
            let primary = String(localized: "Continue Watching · Tap")
            #endif
            Picker(primary, selection: store.watchingChoice(\.activation, for: owner)) {
                Text("Play or resume").tag(CWDisplayOptions.Activation.play)
                Text("Details").tag(CWDisplayOptions.Activation.details)
                Text("Choose source").tag(CWDisplayOptions.Activation.sources)
            }
            Picker("Continue Watching artwork", selection: store.watchingChoice(\.art, for: owner)) {
                Text("Follow poster style").tag(CWDisplayOptions.Art.inherit)
                Text("Poster").tag(CWDisplayOptions.Art.poster)
                Text("Title only").tag(CWDisplayOptions.Art.title)
            }
            Picker("Continue Watching labels", selection: store.watchingChoice(\.labels, for: owner)) {
                Text("Follow poster style").tag(CWDisplayOptions.Labels.inherit)
                Text("Show").tag(CWDisplayOptions.Labels.show)
                Text("Hide").tag(CWDisplayOptions.Labels.hide)
            }
            Toggle("Continue Watching status badges", isOn: store.watchingChoice(\.badges, for: owner))
            Text("These choices stay on this device for this profile. Choose source opens details for private service rows. Episode counts use dated regular episodes in the available catalogue.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct CWDisplayBar: View {
    let display: CWDisplayProjection
    let hasMatches: Bool
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var store = HomeCatalogueStore.shared

    var body: some View {
        if let owner = store.watchingOwner, display.target == owner.target {
            let selection = store.watchingChoice(\.mode, for: owner)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                #if os(tvOS)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Space.sm) {
                        ForEach(CWDisplayOptions.Mode.allCases, id: \.self) { mode in
                            Button(mode.label) { selection.wrappedValue = mode }
                                .buttonStyle(ChipButtonStyle(selected: display.options.mode == mode))
                                .accessibilityLabel(Text("Continue Watching · \(mode.label)"))
                                .accessibilityAddTraits(display.options.mode == mode ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, Theme.Space.screenEdge)
                    .padding(.vertical, Theme.Space.sm)
                }
                #else
                Menu {
                    Picker("Continue Watching", selection: selection) {
                        ForEach(CWDisplayOptions.Mode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                } label: {
                    Label(display.options.mode.label, systemImage: "line.3.horizontal.decrease.circle")
                        .frame(minHeight: 44)
                }
                .buttonStyle(ChipButtonStyle(selected: display.options.mode != .all, menu: true))
                .accessibilityLabel(Text("Continue Watching · \(display.options.mode.label)"))
                .padding(.horizontal, Theme.Space.md)
                #endif
                if !hasMatches, display.options.mode != .all {
                    Text("No matching titles in this Continue Watching range.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                        .padding(.horizontal, Theme.Space.screenInset)
                }
            }
            // Only a visible, active queue needs a changing clock. Repaint the existing local
            // projection at minute boundaries without requesting a fresh history or calendar.
            .task(id: phase == .active && display.needsClock ? owner.id : nil) {
                guard phase == .active, display.needsClock else { return }
                while !Task.isCancelled {
                    let delay = 60 - Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 60)
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                    guard !Task.isCancelled, store.watchingOwner == owner else { return }
                    store.objectWillChange.send()
                }
            }
        }
    }
}

protocol CWDisplayCard: HomeWatchCard {
    var watchingVideo: String? { get }
    var watchingPoint: CWDisplayPoint { get }
}

extension CoreCWItem: CWDisplayCard {
    var watchingVideo: String? { state.videoId }
    var watchingPoint: CWDisplayPoint {
        let valid = type == "movie" || (type == "series" && state.videoId?.isEmpty == false && state.videoId != id)
        return .init(offset: state.timeOffset, duration: valid ? state.duration : 0,
                     activity: state.lastWatched, upNext: isUpNext)
    }
}

#if !os(tvOS)
extension RailItem: CWDisplayCard {
    var watchingVideo: String? { cwVideoId }
    var watchingPoint: CWDisplayPoint {
        let valid = type == "movie" || (type == "series" && cwVideoId?.isEmpty == false && cwVideoId != id)
        return .init(offset: cwState?.timeOffset ?? 0, duration: valid ? (cwState?.duration ?? 0) : 0,
                     activity: cwState?.lastWatched, upNext: cwUpNext)
    }
}
#endif

/// Read the calendar and watched index once per presentation. A private service row is never
/// joined to another history or used as an input to a lookup. Calendar keys are already local.
struct CWDisplayProjection {
    var options = CWDisplayOptions()
    var target: PlaybackMutationTarget?
    private var inventories: [String: CWAirInventory] = [:]
    private var watched: [String: Set<String>] = [:]
    private(set) var needsClock = false
    private var local = false
    private var now = Date()

    @MainActor init(source: ContinueWatchingService, target: PlaybackMutationTarget?,
                    calendar: ReleaseCalendarModel? = nil, active: Bool) {
        let store = HomeCatalogueStore.shared
        guard let owner = store.watchingOwner, owner.target == target else { return }
        self.target = owner.target
        self.options = store.watchingDisplay
        local = source == .local
        needsClock = active && options.mode == .idle
        guard active, local else { return }
        if let calendar, calendar.owner?.target == owner.target, calendar.isCurrent {
            inventories = calendar.continueWatchingInventories
        }
        let core = CoreBridge.shared
        if let details = core.metaDetails, let meta = details.advisoryMetadata, meta.type == "series",
           details.appleCWTerminalFullMeta(for: meta.id) != nil {
            inventories[meta.id] = CWAirInventory(meta: meta)
        }
        guard !inventories.isEmpty else { return }
        if case .object(let index) = core.nativePlaybackSnapshot()?["watchedVideoIdsByTitle"] {
            for id in inventories.keys {
                guard let value = index[id] else { watched[id] = []; continue }
                guard let rows = value.array else { continue }
                let strings = rows.compactMap(\.stringValue)
                if strings.count == rows.count { watched[id] = Set(strings) }
            }
        }
        if store.watchingOwner != owner { inventories = [:]; watched = [:]; return }
        needsClock = needsClock || inventories.values.contains { $0.hasFuture(after: now) }
    }

    func groups<Card: CWDisplayCard>(_ items: [Card]) -> CWDisplayGroups<Card> {
        CWDisplayGroups(items, mode: options.mode, now: now, point: { $0.watchingPoint.forDisplay(local: local) },
                        lastAir: { summary($0).latest })
    }

    private func summary(_ item: some CWDisplayCard) -> CWAirInventory.Summary {
        guard item.type == "series", let inventory = inventories[item.id] else { return .init() }
        return inventory.summary(videoID: item.watchingVideo, upNext: item.watchingPoint.upNext,
                                 watched: watched[item.id], now: now)
    }

    func decoration(_ item: some CWDisplayCard) -> CWDisplayDecoration {
        .init(options: options, point: item.watchingPoint.forDisplay(local: local), air: summary(item),
              canChooseSource: local && (item.type == "movie" || item.type == "series"), now: now)
    }

    func unknownSections<Card: HomeWatchCard>(_ unknown: [Card]) -> [HomeContinueSection<Card>] {
        guard !unknown.isEmpty else { return [] }
        let kind: HomeContinueSection<Card>.Kind = switch options.mode {
        case .idle: .unknownActivity
        case .lastAir: .unknownAir
        default: .unknownTime
        }
        return [.init(id: kind, items: unknown)]
    }
}

private enum CWDisplayEnvironment: EnvironmentKey {
    static let defaultValue: CWDisplayProjection? = nil
}
extension EnvironmentValues {
    var cwDisplay: CWDisplayProjection? {
        get { self[CWDisplayEnvironment.self] }
        set { self[CWDisplayEnvironment.self] = newValue }
    }
}

struct CWDisplayDecoration {
    let options: CWDisplayOptions
    let point: CWDisplayPoint
    let air: CWAirInventory.Summary
    let canChooseSource: Bool
    let now: Date

    func hidesLabels(_ inherited: Bool) -> Bool {
        options.labels == .inherit ? inherited : options.labels == .hide
    }

    var showsTimecode: Bool { options.badges && point.offset > 0 }

    var status: String? {
        if point.upNext { return String(localized: "Up next") }
        if let minutes = point.remainingMinutes { return String(localized: "\(minutes) min left") }
        return nil
    }

    var episodeLabel: String? {
        var details: [String] = []
        if let count = air.unwatched {
            details.append(count == 1 ? String(localized: "1 aired episode left") : String(localized: "\(count) aired episodes left"))
        }
        if let next = air.next, let days = next.days(from: now) {
            let date: String
            if next.dayOnly {
                date = next.date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: .gmt))
            } else {
                date = next.date.formatted(date: .abbreviated, time: .shortened)
            }
            let duration: String
            if next.dayOnly {
                duration = days == 1 ? String(localized: "Tomorrow") : String(localized: "In \(days) days")
            } else {
                duration = RelativeDateTimeFormatter().localizedString(for: next.date, relativeTo: now)
            }
            details.append(String(localized: "Next · \(date) · \(duration)"))
        } else if options.mode == .lastAir, let latest = air.latest {
            let date = latest.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: .gmt))
            details.append(String(localized: "Last aired · \(date)"))
        }
        return details.isEmpty ? nil : details.joined(separator: " · ")
    }

    func hint(play: Bool) -> Text {
        if options.activation == .sources && canChooseSource { return Text("Opens source selection") }
        guard options.activation == .play, play else { return Text("Opens details") }
        return point.upNext ? Text("Plays the next episode") : Text("Resumes playback")
    }

    func value(_ progress: Double) -> String {
        let percent = progress.isFinite && progress > 0
            ? String(localized: "\(Int(min(1, progress) * 100)) percent watched") : nil
        return [percent, status, episodeLabel].compactMap { $0 }.joined(separator: ", ")
    }
}

struct CWStatusBadge: View {
    let decoration: CWDisplayDecoration?
    var body: some View {
        if let decoration, decoration.options.badges, let text = decoration.status {
            Text(text)
                #if os(tvOS)
                // Match the resume timecode rather than the much larger tvOS caption style.
                .font(.system(size: 15, weight: .semibold).monospacedDigit())
                .lineLimit(1).minimumScaleFactor(0.85)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.badgeFillAlpha, shadow: .flat, role: .badge)
                #else
                .font(.caption.weight(.semibold)).monospacedDigit().lineLimit(2)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.black.opacity(0.82), in: Capsule())
                #endif
                .foregroundStyle(.white)
                .padding(Theme.Space.xs)
                .allowsHitTesting(false)
        }
    }
}
