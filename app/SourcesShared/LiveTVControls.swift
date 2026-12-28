import SwiftUI
import Combine

// The Live TV list and guide controls shared by Apple TV, iPhone, iPad and Mac: the profile binding for the
// Live TV memory, the channel menu (favourites and reminders), the reminder banner and the typed channel
// number. The rules live in LiveTVPreferences.swift.

extension View {
    /// Keeps the Live TV memory on the active profile; favourites, recents and reminders are per profile.
    func liveTVProfileBinding() -> some View { modifier(LiveTVProfileBinding()) }

    /// The channel's menu: add or remove the favourite, and for a programme that has not started, a reminder.
    /// A long press on Apple TV and iPhone, a right click on Mac, and the same choices as VoiceOver actions.
    func liveChannelMenu(_ channel: LiveGuideChannel, programme: LiveGuideProgramme? = nil, now: Date = Date(),
                         guide: LiveGuideModel? = nil, onPreview: (() -> Void)? = nil, onWatch: (() -> Void)? = nil) -> some View {
        modifier(LiveChannelMenu(channel: channel, programme: programme, now: now, guide: guide,
                                 onPreview: onPreview, onWatch: onWatch))
    }
}

private struct LiveTVProfileBinding: ViewModifier {
    func body(content: Content) -> some View {
        content.onReceive(ProfileStore.shared.$activeID) { id in
            LiveTVPreferences.shared.bind(profileID: id?.uuidString ?? "default")
        }
    }
}

/// A menu can outlive the viewer or the line-up that supplied its legacy alias.
@MainActor struct LiveStationAccess {
    private let binding = LiveTVPreferences.shared.binding
    private let protection = LiveTVPreferences.shared.protectionRevision
    private let kidsAtSelection = ProfileStore.shared.active?.isKids
    private let registry = CoreBridge.shared.nativeRegistryBinding
    private let owner = PlaybackMutationTarget.capture(core: CoreBridge.shared)

    var isCurrent: Bool { isCurrentViewer && LiveTVPreferences.shared.protectionRevision == protection }

    var isCurrentViewer: Bool {
        let live = LiveTVPreferences.shared
        return live.binding == binding && live.profileID == (ProfileStore.shared.activeID?.uuidString ?? "default") &&
            registry != nil && CoreBridge.shared.nativeRegistryBinding == registry && owner.stillOwnsCurrentContext(core: CoreBridge.shared)
    }

    /// A retained adult page must not become a generic, unbound lookup when Kids
    /// mode or a PIN prompt revokes its ability to read the original link policy.
    /// A normal channel selected within an existing Kids session stays independent.
    var allowsLinearDetail: Bool {
        let profiles = ProfileStore.shared
        guard let kidsAtSelection, profiles.active?.isKids == kidsAtSelection, !profiles.needsPicker,
              profiles.pickerPresentation().pinChallenge == nil,
              !UserDefaults.standard.bool(forKey: TabBarPrefs.hideLive) else { return false }
        return kidsAtSelection || (canBrowseGuide && !ProfileStore.activeIsKids())
    }

    var canBrowseGuide: Bool {
        let profiles = ProfileStore.shared
        return isCurrent && Self.allowsGuide(active: profiles.activeID, kids: profiles.active?.isKids,
                                              needsPicker: profiles.needsPicker, registered: registry?.profileID)
    }

    static func allowsGuide(active: UUID?, kids: Bool?, needsPicker: Bool, registered: String?) -> Bool {
        guard let active, kids == false, !needsPicker else { return false }
        return registered == active.uuidString
    }

    var catalogue: LiveStationCatalogue? { LiveStationIndex.shared.catalogue(self) }

    func layoutScope(for playlist: String, viewerStamp: String? = nil) -> LiveChannelLayout.Scope? {
        guard isCurrent, case .native(let target?) = owner,
              target.profileID == ProfileStore.shared.activeID, target.profileID.uuidString == registry?.profileID,
              !ProfileStore.shared.needsPicker else { return nil }
        let namespace = target.credential.namespace
        guard !namespace.isEmpty else { return nil }
        let partition = viewerStamp.map { namespace + "." + $0 } ?? namespace
        return .init(binding: binding, viewer: target.profileID, owner: partition, playlist: playlist)
    }

    func allowsSchedule(_ channel: LiveGuideChannel) -> Bool {
        canBrowseGuide && accepts(channel) && !LiveTVPreferences.shared.declinedSchedules(registry: registry?.generation).contains(channel.key) &&
            LiveGuideChannel.disabledSchedules(in: CoreBridge.shared.liveBoardRows, matching: channel).isEmpty
    }

    func allowsReminder(_ reminder: LiveReminder) -> Bool {
        guard canBrowseGuide, let catalogue, catalogue.allowsReminder(reminder.channelKey) else { return false }
        let rows = CoreBridge.shared.liveBoardRows
        let disabled = LiveGuideChannel.disabledSchedules(in: rows)
            .union(LiveTVPreferences.shared.declinedSchedules(registry: registry?.generation))
        return LiveReminderPolicy.allowed(key: reminder.channelKey, disabled: disabled,
                                          stations: catalogue.complete.channels)
    }

    func accepts(_ channel: LiveGuideChannel) -> Bool {
        isCurrent && catalogue?.visible.byKey[channel.key]?.channel == channel
    }
}

private struct LiveChannelMenu: ViewModifier {
    let channel: LiveGuideChannel
    let programme: LiveGuideProgramme?
    let now: Date
    let guide: LiveGuideModel?
    let onPreview: (() -> Void)?
    let onWatch: (() -> Void)?
    @ObservedObject private var live = LiveTVPreferences.shared

    @State private var alternativeEditor: LiveAlternativeRequest?
    @State private var alternativeUnavailable = false

    private func editAlternatives(_ access: LiveStationAccess) {
        guard let editor = LiveAlternativeRequest(channel: channel, access: access) else {
            alternativeUnavailable = true
            return
        }
        alternativeEditor = editor
    }

    private var remindable: LiveGuideProgramme? {
        guard let programme, LiveReminderPolicy.canRemind(programme, now: now) else { return nil }
        return programme
    }

    func body(content: Content) -> some View {
        let access = LiveStationAccess()
        let key = live.favouriteKey(for: channel)
        let favourite = live.isFavourite(key)
        let candidate = remindable.flatMap { LiveReminderPolicy.reminder(for: channel, programme: $0, in: live.reminders) }
        let reminded = candidate.map { LiveReminderPolicy.slot($0, in: live.reminders) == .set } ?? false
        return content
            .contextMenu {
                if let onWatch {
                    Button { if access.accepts(channel) { onWatch() } } label: { Label("Watch now", systemImage: "play.fill") }
                }
                if let onPreview {
                    Button { if access.accepts(channel) { onPreview() } } label: { Label("Programme details", systemImage: "info.circle") }
                }
                if let candidate {
                    Button { if access.accepts(channel) { toggleReminder(candidate, wasSet: reminded) } } label: {
                        reminded ? Label("Cancel reminder", systemImage: "bell.slash") : Label("Remind me", systemImage: "bell")
                    }
                }
                Button {
                    if access.accepts(channel) { live.toggleFavourite(channel.key, legacy: channel.legacyKey) }
                } label: {
                    favourite ? Label("Remove from favourites", systemImage: "star.slash")
                        : Label("Add to favourites", systemImage: "star")
                }
                if channel.isLinearStation, access.allowsAlternatives, !LiveStationPrivacy.settingsLocked {
                    Button { editAlternatives(access) } label: {
                        Label("Alternative channels", systemImage: "arrow.triangle.swap")
                    }
                }
            }
            .sheet(item: $alternativeEditor) { request in LiveAlternativeEditor(request: request) }
            .alert("The channel list has changed. Open Live TV to choose a channel.", isPresented: $alternativeUnavailable) {
                Button("Done", role: .cancel) {}
            }
            .accessibilityActions {
                if let onPreview {
                    Button { if access.accepts(channel) { onPreview() } } label: { Text("Programme details") }
                }
                if let candidate {
                    Button { if access.accepts(channel) { toggleReminder(candidate, wasSet: reminded) } } label: { reminded ? Text("Cancel reminder") : Text("Remind me") }
                }
                Button {
                    if access.accepts(channel) { live.toggleFavourite(channel.key, legacy: channel.legacyKey) }
                } label: {
                    favourite ? Text("Remove from favourites") : Text("Add to favourites")
                }
                if channel.isLinearStation, access.allowsAlternatives, !LiveStationPrivacy.settingsLocked {
                    Button("Alternative channels") { editAlternatives(access) }
                }
            }
    }

    private func toggleReminder(_ candidate: LiveReminder, wasSet: Bool) {
        guard let programme, programme.attribution == .local || guide?.admitsReminder(programme, for: channel) == true,
              candidate.start > Date(),
              LiveReminderPolicy.slot(candidate, in: live.reminders) == (wasSet ? .set : .free) else { return }
        live.toggleReminder(candidate)
    }
}

/// The banner for a reminded programme, from two minutes before it starts until it ends: Watch opens the
/// channel, Dismiss forgets the reminder. Watch shows only while the channel is listed (its catalog may still be
/// loading, or its add-on was removed), and the screen uses the reminder up only once the channel opens
/// (`LiveTVPreferences.watchReminder`). In-app only, with no notification permission. VoiceOver hears it once.
struct LiveReminderBanner: View {
    /// Whether the channel with this key is listed right now, so Watch can open it.
    let canWatch: (String) -> Bool
    let onWatch: (LiveReminder) -> Void

    @ObservedObject private var live = LiveTVPreferences.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var core = CoreBridge.shared
    @State private var now = Date()
    @State private var announced: Set<String> = []
    private let tick = Timer.publish(every: 15, on: .main, in: .common).autoconnect()

    var body: some View {
        Group {
            let access = LiveStationAccess()
            if access.canBrowseGuide, let reminder = live.dueReminders(now: now).first(where: access.allowsReminder),
               let channelName = access.catalogue?.reminderName(reminder) {
                banner(reminder, channelName: channelName)
            }
        }
        .onReceive(tick) { now = $0 }
        .onAppear { now = Date() }
        .onValueChange(of: profiles.activeID) { _ in announced.removeAll() }
        .onValueChange(of: core.nativeRegistryBinding?.generation) { _ in announced.removeAll() }
    }

    private func banner(_ reminder: LiveReminder, channelName: String) -> some View {
        let access = LiveStationAccess()
        let started = reminder.start <= now
        let caption = presentation(reminder, on: channelName, access: access)
        let watchable = canWatch(reminder.channelKey)
        let time = reminder.start.formatted(date: .omitted, time: .shortened)
        return HStack(spacing: Theme.Space.sm) {
            Image(systemName: "bell.fill").foregroundStyle(Theme.Palette.accent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                (started ? Text("On now") : Text("Starting soon"))
                    .font(Theme.Typography.label.weight(.semibold)).foregroundStyle(Theme.Palette.accent)
                Text(verbatim: caption.title).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
                Text("\(caption.name) at \(time)").font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
                if !watchable {
                    Text("This channel is not available right now").font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary).lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: Theme.Space.sm)
            if canWatch(reminder.channelKey) {
                Button { if access.allowsReminder(reminder) { onWatch(reminder) } } label: { Label("Watch", systemImage: "play.fill") }
                    .buttonStyle(ChipButtonStyle(selected: true))
            }
            Button { if access.allowsReminder(reminder) { live.dismissReminder(reminder) } } label: { Label("Dismiss", systemImage: "xmark") }
                .buttonStyle(ChipButtonStyle(selected: !watchable))
        }
        .padding(Theme.Space.sm)
        .vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .onAppear {
            if access.allowsReminder(reminder) && live.reminders.contains(reminder) {
                announce(reminder, started: started, access: access)
            }
        }
    }

    private func presentation(_ reminder: LiveReminder, on name: String, access: LiveStationAccess) -> (title: String, name: String) {
        let channel = access.catalogue?.visible.byKey[reminder.channelKey]?.channel
        let event = channel?.isEventListing == true || LiveGuideDiscovery.kind(name, category: true) == .event ||
            LiveGuideDiscovery.kind(reminder.title) == .event
        return (LiveAgendaCaption.safe(reminder.title, event: event), LiveAgendaCaption.safe(name, event: channel?.isEventListing == true))
    }

    private func announce(_ reminder: LiveReminder, started: Bool, access: LiveStationAccess) {
        guard let channelName = access.catalogue?.reminderName(reminder),
              announced.insert(reminder.id).inserted else { return }
        let (title, name) = presentation(reminder, on: channelName, access: access)
        let text = started ? String(localized: "On now: \(title) on \(name)")
            : String(localized: "Starting soon: \(title) on \(name)")
        if #available(iOS 17.0, macOS 14.0, tvOS 17.0, *) {
            AccessibilityNotification.Announcement(text).post()
        }
    }
}

/// The digits being typed for a channel number, and what they will open. Typing pauses for a moment, or a
/// number that cannot grow any longer, opens the channel; a number with no channel says so briefly.
@MainActor
final class LiveChannelNumberModel: ObservableObject {
    @Published private(set) var entry = LiveChannelNumberEntry()
    @Published private(set) var missing: Int?

    private var numbers = LiveChannelNumbers.Lineup()
    private var open: ((LiveGuideChannel) -> Void)?
    private var waiting: Task<Void, Never>?
    private var clearing: Task<Void, Never>?

    var isShowing: Bool { entry.isActive || missing != nil }

    /// The channel the digits typed so far would open, for the on-screen preview.
    var preview: LiveGuideChannel? { entry.number.flatMap { numbers.byNumber[$0] } }

    func type(_ digit: Int, numbers: LiveChannelNumbers.Lineup, open: @escaping (LiveGuideChannel) -> Void) {
        self.numbers = numbers
        self.open = open
        missing = nil
        switch entry.type(digit, now: Date(), channelCount: numbers.byKey.count, prefixes: numbers.prefixes) {
        case .ready: commit()
        case .waiting: wait()
        }
    }

    func deleteLast() {
        entry.deleteLast()
        if entry.isActive { wait() } else { waiting?.cancel() }
    }

    func cancel() {
        waiting?.cancel()
        clearing?.cancel()
        entry.clear()
        numbers = .init()
        open = nil
        missing = nil
    }

    func commit() {
        waiting?.cancel()
        guard let number = entry.take() else { return }
        if let channel = numbers.byNumber[number] {
            open?(channel)
        } else {
            missing = number
            clearing?.cancel()
            clearing = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
                self?.missing = nil
            }
        }
    }

    private func wait() {
        waiting?.cancel()
        waiting = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(LiveChannelNumberEntry.timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.commit()
        }
    }
}

/// The typed number in the corner: the digits, and the channel they open or that no channel has that number.
struct LiveChannelNumberOverlay: View {
    @ObservedObject var model: LiveChannelNumberModel

    var body: some View {
        if model.isShowing {
            VStack(alignment: .trailing, spacing: 2) {
                Text(verbatim: model.entry.isActive ? model.entry.digits : String(model.missing ?? 0))
                    .font(.system(size: 40, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(Theme.Palette.textPrimary)
                caption.font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
            }
            .padding(Theme.Space.sm)
            .vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
            .allowsHitTesting(false)
        }
    }

    private var caption: Text {
        if let missing = model.missing { return Text("No channel \(String(missing))") }
        if let channel = model.preview { return Text(verbatim: channel.guideName) }
        return Text("Channel number")
    }
}

#if os(macOS)
/// Typing digits on a Mac keyboard in the guide jumps to that channel number; Return opens it at once, Delete
/// takes back a digit and Escape clears the number (and is left alone when nothing is being typed).
struct LiveChannelNumberKeys: ViewModifier {
    @ObservedObject var model: LiveChannelNumberModel
    let numbers: LiveChannelNumbers.Lineup
    let open: (LiveGuideChannel) -> Void
    let enabled: Bool
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .focusable(enabled)
            .focusEffectDisabled()
            .focused($focused)
            .onKeyPress(characters: .decimalDigits, phases: .down) { press in
                guard enabled, let digit = press.characters.first?.wholeNumberValue else { return .ignored }
                model.type(digit, numbers: numbers, open: open)
                return .handled
            }
            .onKeyPress(.return) {
                guard model.entry.isActive else { return .ignored }
                model.commit()
                return .handled
            }
            .onKeyPress(.delete) {
                guard model.entry.isActive else { return .ignored }
                model.deleteLast()
                return .handled
            }
            .onKeyPress(.escape) {
                guard model.isShowing else { return .ignored }
                model.cancel()
                return .handled
            }
            .onAppear { focused = enabled }
            .onValueChange(of: enabled) { focused = $0 }
    }
}
#endif
