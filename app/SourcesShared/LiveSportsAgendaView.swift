import SwiftUI

/// A closed-over menu must not recover a channel from an older catalogue, a
/// different viewer, a pending visibility edit, or a changed favourites filter.
@MainActor private struct LiveAgendaAccess {
    struct Identity: Hashable {
        let catalogue: UUID
        let stamp: String
        let revision: UInt64
        let hidden: Set<String>
        let disabled: Set<String>
        let excluded: Set<String>
        let listed: [String]
    }

    let id: Identity
    let viewer: RecommendationFeedback.Viewer
    let access: LiveStationAccess
    let scope: LiveChannelLayout.Scope
    let stations: [LiveGuideChannel]
    let visible: [String: LiveGuideChannel]
    let directory: LiveAlternativeDirectory

    init?(channels: [LiveGuideChannel], excluded: Set<String>) {
        let access = LiveStationAccess()
        let feedback = RecommendationFeedback.shared
        guard access.allowsAlternatives, let catalogue = access.catalogue, let viewer = feedback.viewer,
              let scope = access.layoutScope(for: LiveAgendaPreferences.partition, viewerStamp: viewer.stamp) else { return nil }
        self.viewer = viewer
        let hidden = CatalogPrefsStore.hidden(), disabled = ProfileStore.activeDisabledAddons()
        let directory = catalogue.agenda.directory(for: catalogue.visible, hidden: hidden, disabled: disabled)
        let eligible = channels.filter { !excluded.contains($0.key) && directory.byKey[$0.key]?.channel == $0 }
        self.id = Identity(catalogue: catalogue.id, stamp: viewer.stamp, revision: feedback.revision, hidden: hidden, disabled: disabled, excluded: excluded,
                           listed: eligible.map(\.key))
        self.access = access
        self.scope = scope
        self.directory = directory
        self.stations = eligible
        self.visible = Dictionary(eligible.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var current: Bool {
        RecommendationFeedback.shared.viewer == viewer && access.allowsAlternatives && access.catalogue?.id == id.catalogue &&
            CatalogPrefsStore.hidden() == id.hidden && ProfileStore.activeDisabledAddons() == id.disabled
    }

    func accepts(_ channel: LiveGuideChannel) -> Bool {
        current && visible[channel.key] == channel && access.allowsSchedule(channel)
    }
}

struct LiveSportsAgendaView: View {
    let channels: [LiveGuideChannel]
    let disabled: Set<String>
    @ObservedObject var model: LiveGuideModel
    let now: Date
    let close: () -> Void
    let onOpen: (LiveGuideChannel) -> Void
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @AppStorage(TabBarPrefs.hideLive) private var hidden = false

    var body: some View {
        if !hidden, feedback.viewer != nil, model.current(), let grant = LiveAgendaAccess(channels: channels, excluded: disabled) {
            LiveAgendaScreen(grant: grant, model: model, now: now, close: close, onOpen: onOpen)
                .id(grant.id)
        } else {
            Text("The guide is unavailable for this profile.")
                .foregroundStyle(Theme.Palette.textSecondary)
            Button("Done", action: close).buttonStyle(ChipButtonStyle(selected: false))
        }
    }
}

private struct LiveAgendaScreen: View {
    let grant: LiveAgendaAccess
    @ObservedObject var model: LiveGuideModel
    let now: Date
    let close: () -> Void
    let onOpen: (LiveGuideChannel) -> Void

    private enum Page: Hashable { case list, teams, leagues, event(String), channels(String) }
    private enum Focus: Hashable { case back, search, card(String), teams, leagues, correction }
    private struct Request: Equatable {
        let day: LiveAgendaDay
        let revision: UInt64
    }
    @ObservedObject private var live = LiveTVPreferences.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.calendar) private var calendar
    @Environment(\.timeZone) private var timeZone
    @FocusState private var focus: Focus?
    @State private var page = Page.list
    @State private var selectedDay: Date?
    @State private var index: (request: Request, value: LiveAgendaIndex)?
    @State private var preferences: LiveAgendaPreferences?
    @State private var team: LiveAgendaFacet?
    @State private var league: LiveAgendaFacet?
    @State private var following = false
    @State private var query = ""
    @State private var filter = ""
    @State private var revealed = false
    @State private var presented = false
    @State private var unavailable = false

    private var request: Request {
        var local = calendar
        local.timeZone = timeZone
        return .init(day: .init(selected: selectedDay, now: now, calendar: local), revision: model.scheduleRevision)
    }

    private var current: Bool {
        presented && scenePhase == .active && model.current() && grant.current && index?.request == request
    }

    var body: some View {
        let target = request
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack(spacing: Theme.Space.xs) {
                Button(action: back) {
                    if page == .list { Text("Done") }
                    else { Label("Back", systemImage: "chevron.backward") }
                }
                .buttonStyle(ChipButtonStyle(selected: false)).focused($focus, equals: .back)
                if page == .list {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: Theme.Space.xs) { dayControls(target.day) }
                            .padding(.vertical, Theme.Space.xs)
                    }
                }
                else { heading(pageTitle) }
            }
            if let index, index.request == target, grant.current {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Space.sm) {
                        content(index.value)
                    }
                    .padding(.vertical, Theme.Space.xs)
                    .padding(.horizontal, Theme.Space.xs)
                }
                .id(page)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: target) { await load(target) }
        .onAppear { presented = true; reload() }
        .onValueChange(of: live.agendaRevision) { _ in reload() }
        .onValueChange(of: scenePhase) { phase in
            if phase == .active { reload() }
            else { revealed = false }
        }
        .onValueChange(of: target.day) { _ in page = .list; revealed = false }
        .onValueChange(of: target.revision) { _ in revealed = false }
        .onDisappear { presented = false; revealed = false }
        #if os(tvOS) || os(macOS)
        .onExitCommand { if focus == .search { focus = .back } else { back() } }
        #endif
        .alert("This change is unavailable. Check the guide and try again.", isPresented: $unavailable) {
            Button("Done", role: .cancel) {}
        }
    }

    private var pageTitle: LocalizedStringKey {
        switch page {
        case .list: return "Sports schedule"
        case .event: return "Event channels"
        case .teams: return "Teams"
        case .leagues: return "Leagues"
        case .channels: return "Set event channel"
        }
    }

    @ViewBuilder private func dayControls(_ day: LiveAgendaDay) -> some View {
        Button { selectedDay = day.previous } label: { Image(systemName: "chevron.left") }
            .buttonStyle(ChipButtonStyle(selected: false)).accessibilityLabel(Text("Previous day"))
        Button { selectedDay = nil } label: { Text("Today") }
            .buttonStyle(ChipButtonStyle(selected: selectedDay == nil))
            .accessibilityAddTraits(selectedDay == nil ? .isSelected : [])
        Button { selectedDay = day.next } label: { Image(systemName: "chevron.right") }
            .buttonStyle(ChipButtonStyle(selected: false)).accessibilityLabel(Text("Next day"))
    }

    private func heading(_ key: LocalizedStringKey) -> some View {
        Text(key).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            .accessibilityAddTraits(.isHeader)
    }

    private func note(_ key: LocalizedStringKey) -> some View {
        Text(key).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func search(_ text: Binding<String>) -> some View {
        HStack(spacing: Theme.Space.xs) {
            TextField("Search schedule", text: text).focused($focus, equals: .search)
                .submitLabel(.search).onSubmit { focus = nil }
                #if !os(tvOS)
                .textFieldStyle(.roundedBorder)
                #endif
            if !text.wrappedValue.isEmpty {
                Button { text.wrappedValue = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(ChipButtonStyle(selected: false)).accessibilityLabel(Text("Clear search"))
            }
        }
    }

    @ViewBuilder private func content(_ index: LiveAgendaIndex) -> some View {
        switch page {
        case .list: schedule(index)
        case .teams: filters(index.teams, teams: true)
        case .leagues: filters(index.leagues, teams: false)
        case .event(let id), .channels(let id):
            if let event = index.events.first(where: { $0.id == id }) {
                if page == .event(id) { detail(event) }
                else if canCorrect(event) { corrections(event) }
                else { note("This event is no longer in the guide.") }
            } else {
                note("This event is no longer in the guide.")
            }
        }
    }

    @ViewBuilder private func schedule(_ index: LiveAgendaIndex) -> some View {
        let followed = preferences?.followed ?? []
        let items = index.matches(team: team?.id, league: league?.id, query: query,
                                  followed: followed, onlyFollowing: following)
        Text(request.day.start.formatted(.dateTime.weekday(.wide).day().month(.wide).year()))
            .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            .accessibilityAddTraits(.isHeader)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.xs) {
                Button { go(.teams) } label: {
                    if let team { Text(verbatim: team.name) } else { Text("Teams") }
                }
                .buttonStyle(ChipButtonStyle(selected: team != nil)).focused($focus, equals: .teams)
                .accessibilityLabel(Text("Teams")).accessibilityValue(Text(verbatim: team?.name ?? ""))
                Button { go(.leagues) } label: {
                    if let league { Text(verbatim: league.name) } else { Text("Leagues") }
                }
                .buttonStyle(ChipButtonStyle(selected: league != nil)).focused($focus, equals: .leagues)
                .accessibilityLabel(Text("Leagues")).accessibilityValue(Text(verbatim: league?.name ?? ""))
                if preferences != nil {
                    Button { following.toggle() } label: { Label("Following", systemImage: "pin") }
                        .buttonStyle(ChipButtonStyle(selected: following))
                        .accessibilityAddTraits(following ? .isSelected : [])
                }
                if team != nil || league != nil || following || !query.isEmpty {
                    Button("Clear filters") { team = nil; league = nil; following = false; query = "" }
                        .buttonStyle(ChipButtonStyle(selected: false))
                }
            }
            .padding(.vertical, Theme.Space.xs)
        }
        search($query)
        note("Only loaded guide entries appear here. Times are local. Scores are hidden.")
        if index.truncated { note("Only part of this schedule is shown. Try filtering by favourite channels.") }
        if preferences == nil { note("Saved teams and event channels are unavailable on this device.") }
        if items.isEmpty {
            if index.events.isEmpty {
                note("No sports or events loaded for this day. Browse channels in the TV guide or choose another day.")
            } else { note("No events match these filters.") }
        }
        ForEach(items) { event in
            Button { go(.event(event.id)) } label: {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    if event.followed(by: followed) {
                        Label("Following", systemImage: "pin.fill").font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.accent)
                    }
                    Text(verbatim: event.title).font(Theme.Typography.cardTitle)
                        .foregroundStyle(Theme.Palette.textPrimary).lineLimit(2)
                    if let league = event.league {
                        Text(verbatim: league.name).font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textSecondary)
                    }
                    slot(event.representative(at: now).programme)
                    if let preferred = preferences?.channel(for: event.id, visible: grant.visible) {
                        Label { Text(verbatim: preferred.guideName) } icon: { Image(systemName: "pin") }
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textPrimary)
                    } else {
                        let names = event.broadcasts.prefix(3).map { $0.channel.guideName }
                        Text(verbatim: names.joined(separator: " · ")).font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textSecondary).lineLimit(2)
                    }
                }
                .padding(Theme.Space.sm).frame(maxWidth: .infinity, alignment: .leading)
                .vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .accessibilityElement(children: .combine)
            }
            #if os(tvOS)
            .vortxCardButton(radius: Theme.Radius.control)
            #else
            .buttonStyle(.plain)
            #endif
            .accessibilityHint(Text("Event channels"))
            .focused($focus, equals: .card(event.id))
        }
    }

    private func slot(_ programme: LiveGuideProgramme) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: programme.guideTime).font(Theme.Typography.label.monospacedDigit())
                .foregroundStyle(Theme.Palette.textPrimary)
            if programme.estimatedEnd { note("End time unknown") }
            else if programme.isOn(at: now) { note("On now") }
            else if programme.start > now { note("Upcoming") }
            else { note("Ended") }
        }
    }

    @ViewBuilder private func filters(_ values: [LiveAgendaFacet], teams: Bool) -> some View {
        let selected = teams ? team : league
        let matches = values.filter { filter.isEmpty || $0.name.localizedStandardContains(filter) }
        search($filter)
        Button("All") {
            if teams { team = nil } else { league = nil }
            back()
        }.buttonStyle(ChipButtonStyle(selected: selected == nil))
        if matches.isEmpty { note("No matching labels in this day’s guide.") }
        ForEach(matches) { facet in
            Button {
                if teams { team = facet } else { league = facet }
                back()
            } label: {
                Text(verbatim: facet.name).frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(ChipButtonStyle(selected: selected == facet))
            .accessibilityAddTraits(selected == facet ? .isSelected : [])
        }
    }

    @ViewBuilder private func detail(_ event: LiveAgendaEvent) -> some View {
        let preferred = preferences?.channel(for: event.id, visible: grant.visible)
        let first = event.representative(at: now).programme
        Text(verbatim: event.title).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            .accessibilityAddTraits(.isHeader)
        slot(first)
        if event.fromTitle { note("Team and league labels come from the guide title.") }
        if let preferences {
            if !event.facets.isEmpty { note("Following pins matching events for this profile on this device.") }
            ForEach(event.facets) { facet in
                let pinned = preferences.followed.contains(facet.id)
                Button {
                    save(event) { $0.toggle(facet.id) }
                } label: {
                    if facet.id == event.league?.id {
                        if pinned { Label("Unfollow league \(facet.name)", systemImage: "pin.slash") }
                        else { Label("Follow league \(facet.name)", systemImage: "pin") }
                    } else {
                        if pinned { Label("Unfollow team \(facet.name)", systemImage: "pin.slash") }
                        else { Label("Follow team \(facet.name)", systemImage: "pin") }
                    }
                }
                .buttonStyle(ChipButtonStyle(selected: pinned))
            }
        }
        heading("Event channels")
        note("Choose a channel to see its live sources.")
        if let preferred {
            let broadcast = event.broadcasts.first { $0.channel == preferred }
            channelChoice(preferred, event: event, broadcast: broadcast, preferred: true)
        }
        ForEach(event.broadcasts.filter { $0.channel != preferred }) { broadcast in
            channelChoice(broadcast.channel, event: event, broadcast: broadcast, preferred: false)
        }
        if let preferences {
            if canCorrect(event) {
                Button("Set event channel") { go(.channels(event.id)) }
                    .focused($focus, equals: .correction)
                    .buttonStyle(ChipButtonStyle(selected: false))
            }
            if preferences.corrections[event.id] != nil {
                if preferred == nil { note("The saved channel is unavailable.") }
                Button("Clear event channel") { save(event) { $0.correct(event.id, channel: nil) } }
                    .buttonStyle(ChipButtonStyle(selected: false))
            }
        }
        if first.title != event.title || first.overview?.isEmpty == false {
            Button { revealed.toggle() } label: {
                if revealed { Text("Hide provider details") } else { Text("Show provider details and possible scores") }
            }
            .buttonStyle(ChipButtonStyle(selected: revealed))
            if revealed {
                Text(verbatim: first.title).font(Theme.Typography.body).foregroundStyle(Theme.Palette.textPrimary)
                if let overview = first.overview {
                    Text(verbatim: String(overview.prefix(500))).font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
            }
        }
    }

    @ViewBuilder private func channelChoice(_ station: LiveGuideChannel, event: LiveAgendaEvent,
                                             broadcast: LiveAgendaBroadcast?, preferred: Bool) -> some View {
        let choices = broadcast.map { [$0] } ?? event.broadcasts
        let eligible = choices.contains { canOpen($0, at: now) }
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            if preferred { note("Your event channel") }
            stationLabel(station)
            if let broadcast { slot(broadcast.programme) }
            if eligible {
                Button("Choose live source") { open(station, choices: choices, event: event, corrected: broadcast == nil) }
                    .buttonStyle(ChipButtonStyle(selected: preferred))
                    .accessibilityHint(Text(verbatim: station.guideName))
            } else { note("No confirmed live slot right now.") }
        }
        .padding(Theme.Space.sm).frame(maxWidth: .infinity, alignment: .leading)
        .vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }

    private func stationLabel(_ channel: LiveGuideChannel) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: channel.guideName).font(Theme.Typography.cardTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            if let entry = grant.directory.byKey[channel.key] {
                Text(verbatim: LiveAgendaCaption.safe(entry.detail)).font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
        }
    }

    @ViewBuilder private func corrections(_ event: LiveAgendaEvent) -> some View {
        let results = Array(grant.stations.lazy.filter { channel in
            channel.isLinearStation && (filter.isEmpty ||
                channel.guideName.localizedStandardContains(filter))
        }.prefix(151))
        note("Save a channel for this event on this device. Nothing plays automatically.")
        search($filter)
        if results.isEmpty { note("No matching channels.") }
        ForEach(results.prefix(150), id: \.key) { channel in
            let selected = preferences?.corrections[event.id] == channel.key
            Button {
                guard page == .channels(event.id), grant.accepts(channel), canCorrect(event) else {
                    unavailable = true
                    return
                }
                if save(event, edit: { $0.correct(event.id, channel: channel.key) }) { back() }
            } label: { stationLabel(channel).frame(maxWidth: .infinity, alignment: .leading) }
            .buttonStyle(ChipButtonStyle(selected: selected))
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
        if results.count > 150 { note("Search to narrow the channel list.") }
    }

    private func go(_ destination: Page) {
        filter = ""
        revealed = false
        page = destination
        focus = .back
    }

    private func back() {
        switch page {
        case .list: close()
        case .teams: go(.list); focus = .teams
        case .leagues: go(.list); focus = .leagues
        case .event(let id): go(.list); focus = .card(id)
        case .channels(let id): go(.event(id)); focus = .correction
        }
    }

    private func load(_ target: Request) async {
        guard grant.current, !Task.isCancelled else { return }
        let stations = grant.stations, schedules = model.schedules
        let kinds = LiveGuideChannel.eventKinds(from: CoreBridge.shared.liveBoardRows, channels: stations,
                                                visibleGroups: grant.directory.groups)
        let worker = Task.detached(priority: .userInitiated) {
            LiveAgendaIndex(channels: stations, events: kinds, schedules: schedules, disabled: [], day: target.day,
                            cancelled: { Task.isCancelled })
        }
        let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
        guard !Task.isCancelled, grant.current, target == request else { return }
        index = (target, result)
    }

    private func reload() {
        preferences = live.agenda(for: grant.scope, current: { grant.current })
        if preferences == nil { following = false }
    }

    private func canCorrect(_ event: LiveAgendaEvent) -> Bool {
        event.broadcasts.contains { $0.canCorrect(using: model) && grant.accepts($0.channel) }
    }

    private func canOpen(_ choice: LiveAgendaBroadcast, at date: Date) -> Bool {
        guard choice.programme.isOn(at: date), choice.canCorrect(using: model), grant.accepts(choice.channel),
              case let .loaded(rows) = model.schedules[choice.channel] else { return false }
        return choice.canOpen(in: rows, now: date)
    }

    @discardableResult private func save(_ event: LiveAgendaEvent, edit: (inout LiveAgendaPreferences) -> Void) -> Bool {
        guard current, page == .event(event.id) || page == .channels(event.id),
              let prior = preferences, index?.value.events.contains(event) == true,
              event.broadcasts.contains(where: { grant.accepts($0.channel) }) else { unavailable = true; return false }
        var next = prior
        edit(&next)
        guard live.saveAgenda(next, replacing: prior, scope: grant.scope, current: { current }) else {
            reload()
            unavailable = true
            return false
        }
        preferences = next
        return true
    }

    private func open(_ channel: LiveGuideChannel, choices: [LiveAgendaBroadcast], event: LiveAgendaEvent, corrected: Bool) {
        guard current, page == .event(event.id), index?.value.events.contains(event) == true, grant.accepts(channel),
              !corrected || live.agenda(for: grant.scope, current: { current })?.channel(for: event.id, visible: grant.visible) == channel,
              choices.contains(where: { canOpen($0, at: Date()) }), current else { unavailable = true; return }
        onOpen(channel)
    }
}
