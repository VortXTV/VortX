import SwiftUI

/// The source ledger owns the evidence. Upcoming never asks for sources and
/// never treats a release date as a playback or availability claim.
struct ReleaseQualityBadge: View {
    let media: LiveReleaseReference
    let owner: ReleaseCalendarModel.Scope
    @ObservedObject private var notes = SourcePlaybackNotes.shared
    @ObservedObject private var center = EpisodeReminderCenter.shared

    private var quality: SourcePlaybackNotes.Quality? {
        guard center.owns(owner), let consent = center.qualityConsent else { return nil }
        return notes.firstQuality(viewer: .current, type: media.episodeID == nil ? "movie" : "series",
            titleID: media.titleID, videoID: media.episodeID ?? media.titleID, consent: consent, registry: owner.registry)
    }

    var body: some View {
        if quality != nil {
            let now = Date()
            TimelineView(.explicit([now] + notes.qualityDeadlines.filter { $0 > now })) { _ in
                if let quality {
                    if quality == .ultraHD { Label("4K verified on this device", systemImage: "checkmark.seal") }
                    else { Label("HD verified on this device", systemImage: "checkmark.seal") }
                }
            }
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.accent)
        }
    }
}

/// Every actionable occurrence comes from a fresh, unmodified read of its
/// own station. Retained schedules, substitutions and offsets are display-only.
struct ReleaseProgrammeLinks: View {
    typealias Match = LiveReleaseListings.Match
    let media: LiveReleaseReference
    let provider: String
    let date: Date
    let current: @MainActor () -> Bool
    @Environment(\.calendar) private var calendar
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var listings = LiveReleaseListings.shared
    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var privacy = LiveStationPrivacy.shared
    @AppStorage(TabBarPrefs.hideLive) private var hidden = false
    @State private var open: Match?
    @State private var unavailable = false

    private var preference: String { media.stationPreference(provider: provider) }

    private func matches(_ now: Date, grant: LiveGuideSettingsRequest) -> [Match] {
        guard !hidden, phase == .active, grant.current, current() else { return [] }
        let projection = grant.projection(grant.initial)
        return listings.matches(media, provider: provider, day: date, calendar: calendar, now: now) { station in
            grant.admitted[station.key] == station && grant.access.allowsSchedule(station)
                && grant.initial.listings[station.key] == nil && projection.minutes(for: station) == 0
        }
    }

    private func valid(_ match: Match, grant: LiveGuideSettingsRequest, watching: Bool = false) -> Bool {
        let now = Date()
        return (!watching || match.canWatch(at: now)) && matches(now, grant: grant).contains(match)
    }

    var body: some View {
        if !hidden, phase == .active, listings.contains(media), let grant = LiveGuideSettingsRequest() {
            let now = Date()
            let items = matches(now, grant: grant)
            if !items.isEmpty {
                let times = items.flatMap { [$0.row.start, $0.deadline] }.filter { $0 > now }.sorted()
                TimelineView(.explicit([now] + times)) { context in
                    channels(matches(max(context.date, Date()), grant: grant), grant: grant)
                }
                .sheet(item: $open) { match in
                    NavigationStack {
                        if valid(match, grant: grant, watching: true) {
                            LiveChannelPage(choice: .init(channel: match.channel, access: grant.access),
                                title: match.channel.guideName, releaseAdmission: {
                                    valid(match, grant: grant, watching: true)
                                })
                        } else {
                            Text("This event is no longer in the guide.")
                            Button("Done") { open = nil }.buttonStyle(ChipButtonStyle())
                        }
                    }
                }
                .alert("This change is unavailable. Check the guide and try again.", isPresented: $unavailable) {
                    Button("Done", role: .cancel) {}
                }
            }
        }
    }

    private func channels(_ items: [Match], grant: LiveGuideSettingsRequest) -> some View {
        let scope = grant.access.layoutScope(for: LiveAgendaPreferences.partition, viewerStamp: grant.viewer.stamp)
        let choices = scope.flatMap { live.agenda(for: $0, current: { grant.current }) }
        let preferred = choices?.corrections[preference]
        let ordered = items.filter { $0.channel.key == preferred } + items.filter { $0.channel.key != preferred }
        return ForEach(ordered) { match in
            let station = match.channel
            let remembered = preferred == station.key
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Label {
                    Text(verbatim: ReleaseGrid.stationName(station))
                } icon: { Image(systemName: remembered ? "pin.fill" : "tv") }
                .font(Theme.Typography.cardTitle)
                if let detail = grant.entries.first(where: { $0.id == station.key })?.detail,
                   let name = ReleaseGrid.liveCaption(detail, event: station.isEventListing, limit: 128) {
                    Text(verbatim: name)
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                }
                Text(verbatim: LiveGuideTimeline.label(match.row.start, withDate: true))
                    .font(Theme.Typography.label.monospacedDigit())
                if match.canWatch(at: Date()) {
                    Button {
                        guard valid(match, grant: grant, watching: true) else { unavailable = true; return }
                        open = match
                    } label: { Label("Choose live source", systemImage: "play.fill") }
                    .buttonStyle(ChipButtonStyle(selected: true))
                    .accessibilityHint(Text(verbatim: ReleaseGrid.stationName(station)))
                } else {
                    reminder(match, grant: grant)
                }
                if let choices, let scope, !LiveStationPrivacy.settingsLocked {
                    Button {
                        guard !LiveStationPrivacy.settingsLocked, valid(match, grant: grant) else { unavailable = true; return }
                        var next = choices
                        next.correct(preference, channel: remembered ? nil : station.key)
                        if !live.saveAgenda(next, replacing: choices, scope: scope, current: {
                            !LiveStationPrivacy.settingsLocked && valid(match, grant: grant)
                        }) { unavailable = true }
                    } label: {
                        if remembered { Label("Forget station", systemImage: "pin.slash") }
                        else { Label("Remember station", systemImage: "pin") }
                    }
                    .buttonStyle(ChipButtonStyle(selected: remembered))
                    .accessibilityHint(Text(verbatim: ReleaseGrid.stationName(station)))
                    .accessibilityAddTraits(remembered ? .isSelected : [])
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Space.sm)
            .vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            #if !os(iOS)
            .focusSection()
            #endif
        }
    }

    @ViewBuilder private func reminder(_ match: Match, grant: LiveGuideSettingsRequest) -> some View {
        let station = match.channel
        if LiveReminderPolicy.canRemind(match.row, now: Date()),
           let candidate = LiveReminderPolicy.reminder(for: station, programme: match.row, in: live.reminders),
           candidate.channelKey == station.key, candidate.event == match.row.occurrence?.event,
           grant.access.allowsReminder(candidate) {
            let existing = LiveReminderPolicy.slot(candidate, in: live.reminders) == .set
            if existing && !live.reminders.contains(candidate) {
                Text("Check this reminder in the guide.").font(Theme.Typography.label)
            } else if !existing && LiveReminderPolicy.pruned(live.reminders, now: Date()).count >= LiveReminderPolicy.limit {
                Text("Programme reminder limit reached.").font(Theme.Typography.label)
            } else {
                Button {
                    let now = Date()
                    guard valid(match, grant: grant), candidate.start > now, grant.access.allowsReminder(candidate),
                          LiveReminderPolicy.reminder(for: station, programme: match.row, in: live.reminders) == candidate,
                          LiveReminderPolicy.slot(candidate, in: live.reminders) == (existing ? .set : .free),
                          existing ? live.reminders.contains(candidate) :
                            LiveReminderPolicy.pruned(live.reminders, now: now).count < LiveReminderPolicy.limit
                    else { unavailable = true; return }
                    live.toggleReminder(candidate, now: now)
                } label: {
                    if existing { Label("Cancel reminder", systemImage: "bell.slash") }
                    else { Label("Remind me in Live TV", systemImage: "bell") }
                }
                .buttonStyle(ChipButtonStyle(selected: existing))
                .accessibilityHint(Text(verbatim: ReleaseGrid.stationName(station)))
            }
        }
    }
}
