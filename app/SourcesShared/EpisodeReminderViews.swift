import SwiftUI
#if !os(tvOS)
import UserNotifications
#endif

struct EpisodeReminderSettings: View {
    @ObservedObject private var center = EpisodeReminderCenter.shared

    var body: some View {
        if let scope = center.active {
            if let plan = center.plan {
                controls(plan, scope)
            } else {
                Text("Episode reminders are paused because their settings couldn’t be read.")
                Button("Reset reminder settings") { center.reset(scope) }
            }
        } else {
            Text("Episode reminders are unavailable for this profile.")
        }
    }

    @ViewBuilder private func controls(_ plan: EpisodeReminders, _ scope: EpisodeReminderCenter.Scope) -> some View {
        Toggle("New episode alerts", isOn: Binding(get: { plan.enabled }, set: { value in
            #if !os(tvOS)
            if value { center.enable(scope); return }
            #endif
            center.edit(scope) { $0.enabled = value }
        }))
        .tint(Theme.Palette.accent)
        #if os(tvOS)
        .toggleStyle(.switch)
        #else
        .disabled(center.requesting)
        #endif
        #if os(tvOS)
        Text("Reminders appear in Upcoming on this Apple TV for ten minutes after the scheduled time.")
            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        #else
        if center.permission == .denied {
            Text("Allow notifications for VortX in system settings to receive episode alerts.")
        } else if plan.enabled && center.permission == .notDetermined {
            Button("Allow notifications") { center.enable(scope) }.disabled(center.requesting)
        }
        if center.failed {
            Text("Some reminders couldn’t be scheduled. Check notification settings and try again.")
            Button("Try again") { center.retry(scope) }
        }
        #endif
        if plan.enabled {
            let limit = binding(plan, scope, \.limit)
            #if os(tvOS)
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text("Daily limit").font(Theme.Typography.cardTitle)
                HStack(spacing: Theme.Space.sm) {
                    ForEach(EpisodeReminders.limits, id: \.self) { count in
                        Button(limitTitle(count)) { limit.wrappedValue = count }
                            .buttonStyle(ChipButtonStyle(selected: count == plan.limit))
                            .accessibilityAddTraits(count == plan.limit ? .isSelected : [])
                    }
                }
            }
            .focusSection()
            #else
            Picker("Daily limit", selection: limit) {
                ForEach(EpisodeReminders.limits, id: \.self) { count in Text(limitTitle(count)).tag(count) }
            }
            #endif
            Toggle("Quiet hours", isOn: binding(plan, scope, \.quiet)).tint(Theme.Palette.accent)
                #if os(tvOS)
                .toggleStyle(.switch)
                #endif
            if plan.quiet {
                hour("Quiet hours start", binding(plan, scope, \.start), excluding: plan.end)
                hour("Quiet hours end", binding(plan, scope, \.end), excluding: plan.start)
                Text("Alerts during quiet hours are skipped. Times use this device’s local clock.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            Text("Saved series are included automatically. In Upcoming, you can mute a series or request a movie reminder. Both use the same daily limit and quiet hours. Only releases with a time qualify. Choices stay on this device for this profile.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        }
    }

    private func binding<Value>(_ plan: EpisodeReminders, _ scope: EpisodeReminderCenter.Scope,
                                _ key: WritableKeyPath<EpisodeReminders, Value>) -> Binding<Value> {
        Binding(get: { plan[keyPath: key] }, set: { value in center.edit(scope) { $0[keyPath: key] = value } })
    }

    private func limitTitle(_ count: Int) -> String { count == 0 ? String(localized: "No limit") : String(count) }

    private func hour(_ title: LocalizedStringKey, _ value: Binding<Int>, excluding other: Int) -> some View {
        #if os(tvOS)
        let current = value.wrappedValue
        let previous = (current + 23) % 24
        let next = (current + 1) % 24
        return HStack(spacing: Theme.Space.md) {
            Text(title).font(Theme.Typography.cardTitle)
            Spacer()
            Button { value.wrappedValue = previous == other ? (previous + 23) % 24 : previous } label: {
                Image(systemName: "minus")
            }
            .accessibilityLabel("Earlier")
            .accessibilityHint(Text(title))
            .accessibilityValue(Text(String(format: "%02d:00", current)))
            Text(String(format: "%02d:00", current)).monospacedDigit()
            Button { value.wrappedValue = next == other ? (next + 1) % 24 : next } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel("Later")
            .accessibilityHint(Text(title))
            .accessibilityValue(Text(String(format: "%02d:00", current)))
        }.focusSection()
        #else
        return Picker(title, selection: value) {
            ForEach((0..<24).filter { $0 != other }, id: \.self) { h in
                Text(String(format: "%02d:00", h)).tag(h)
            }
        }
        #endif
    }
}

struct SeriesReminderButton: View {
    let meta: CoreMetaItem
    @ObservedObject private var center = EpisodeReminderCenter.shared
    @State private var mounted: PlaybackMutationTarget?
    @State private var accountGeneration: UInt64?
    @State private var needsSettings = false

    var body: some View {
        if let scope = center.active, let plan = center.plan, meta.type == "series",
           mounted == nil || (mounted == scope.target && accountGeneration == scope.account),
           !meta.id.isEmpty, meta.permitsRelease, !meta.indicatesLive, !LiveStationPrivacy.membership.withholds(meta.id) {
            let key = EpisodeReminders.series(meta.id)
            let on = plan.follows(key, saved: center.saved.contains(key))
            Button {
                guard mounted == scope.target, center.owns(scope) else { return }
                guard plan.enabled else { needsSettings = true; return }
                center.update(meta, following: !on, for: scope)
                #if !os(tvOS)
                if !on && (center.permission == .denied || center.permission == .notDetermined) { needsSettings = true }
                #endif
            } label: {
                Label("Episode alerts", systemImage: on && plan.enabled ? "bell.fill" : "bell.slash")
            }
            .buttonStyle(ChipButtonStyle(selected: on && plan.enabled))
            .accessibilityValue(on && plan.enabled ? Text("On") : Text("Off"))
            .accessibilityAddTraits(on && plan.enabled ? .isSelected : [])
            .onAppear {
                guard mounted == nil || mounted == scope.target else { return }
                accountGeneration = scope.account
                mounted = scope.target
                center.update(meta, for: scope)
            }
            .onValueChange(of: meta.videos) { _ in
                if mounted == scope.target { center.update(meta, for: scope) }
            }
            .alert("Check new episode alerts in Settings", isPresented: $needsSettings) {
                Button("OK", role: .cancel) { }
            }
        }
    }
}

#if os(tvOS)
/// A single local notice in Upcoming. It expires without changing the calendar
/// rows, requesting system permission, or implying that playback is available.
struct UpcomingEpisodeReminder: View {
    let scope: EpisodeReminderCenter.Scope
    @ObservedObject private var center = EpisodeReminderCenter.shared

    var body: some View {
        if let plan = center.plan, plan.enabled, !plan.reservations.isEmpty, center.owns(scope) {
            TimelineView(.periodic(from: .now, by: 60)) { context in
                if center.owns(scope),
                   let recent = plan.recent(saved: center.saved, now: context.date, calendar: .current) {
                    HStack {
                        if recent.movie == true { Label("Movie reminder", systemImage: "bell.fill") }
                        else { Label("New episode reminder", systemImage: "bell.fill") }
                        Text(recent.fire, style: .time)
                    }
                    .foregroundStyle(Theme.Palette.accent)
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}
#endif
