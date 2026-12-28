import SwiftUI
#if !os(tvOS)
import UserNotifications

@MainActor
private final class LocalEpisodeQueue: EpisodeReminderQueue {
    private let center = UNUserNotificationCenter.current()
    private(set) var status: UNAuthorizationStatus = .notDetermined
    var clearDelivered = false

    func inspect() async -> (Bool, Set<String>) {
        status = await center.notificationSettings().authorizationStatus
        var allowed = status == .authorized || status == .provisional
        #if os(iOS)
        allowed = allowed || status == .ephemeral
        #endif
        if clearDelivered || !allowed {
            clearDelivered = false
            let ids = await center.deliveredNotifications().map(\.request.identifier).filter {
                $0.hasPrefix(EpisodeReminders.prefix)
            }
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
        return (allowed, Set(await center.pendingNotificationRequests().map(\.identifier)))
    }

    func remove(_ ids: Set<String>) {
        if !ids.isEmpty { center.removePendingNotificationRequests(withIdentifiers: Array(ids)) }
    }

    func add(_ slot: EpisodeReminders.Slot) async -> Bool {
        // A locked screen or a shared device must not disclose the title or its episode number.
        let content = UNMutableNotificationContent()
        if slot.movie == true {
            content.title = String(localized: "Movie reminder")
            content.body = String(localized: "A movie you follow is scheduled for release. Check the title for availability.")
        } else {
            content.title = String(localized: "New episode reminder")
            content.body = String(localized: "An episode you follow is scheduled for now. Check the series for availability.")
        }
        content.sound = .default
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let parts = utc.dateComponents([.calendar, .timeZone, .year, .month, .day, .hour, .minute, .second], from: slot.fire)
        let trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
        guard trigger.nextTriggerDate() == slot.fire else { return false }
        do {
            try await center.add(UNNotificationRequest(identifier: slot.identifier, content: content, trigger: trigger))
            return true
        } catch { return false }
    }
}
#endif

/// All windows share one writer. Only the calendar's verified responses and
/// metadata already on a series page supply dates. No reminder fetches or polling.
@MainActor
final class EpisodeReminderCenter: ObservableObject {
    static let shared = EpisodeReminderCenter()
    typealias Scope = ReleaseCalendarModel.Scope
    @Published private(set) var owner: Scope?
    @Published private(set) var plan: EpisodeReminders?
    @Published private(set) var failed = false
    private(set) var saved = Set<String>()
    private(set) var eligibleMovies = Set<String>()
    // Separate from the alert plan. Flipping this switch must never reconcile
    // notifications. Only the random consent generation persists on the device.
    @Published private var consent: UUID?
    private func consentKey(_ scope: Scope) -> String {
        "vortx.episodeReminders.quality." + scope.profileKey
    }

    private func readConsent(_ scope: Scope) -> UUID? {
        UserDefaults.standard.string(forKey: consentKey(scope)).flatMap(UUID.init(uuidString:))
    }

    var qualityConsent: UUID? {
        guard let consent, let active, consent == readConsent(active) else { return nil }
        return consent
    }

    func setQuality(_ enabled: Bool, for scope: Scope) {
        guard owns(scope), consent == readConsent(scope), enabled != (consent != nil) else { return }
        let next = enabled ? UUID() : nil
        UserDefaults.standard.set(next?.uuidString, forKey: consentKey(scope))
        consent = readConsent(scope)
    }
    var active: Scope? { owner.flatMap { owns($0) ? $0 : nil } }
    private var current: (() -> Bool)?
    private var stored: Data?
    #if !os(tvOS)
    private lazy var queue = LocalEpisodeQueue()
    private var job: Task<Void, Never>?
    @Published private(set) var permission: UNAuthorizationStatus?
    @Published private(set) var requesting = false
    private var requestToken: UUID?
    #endif

    static func viewer(_ core: CoreBridge, _ account: StremioAccount, _ profiles: ProfileStore,
                       _ sync: VortXSyncManager) -> Scope? {
        guard sync.isSignedIn, let id = sync.account?.id,
              let scope = ReleaseCalendarModel.scope(core, account, profiles),
              case let .native(binding?) = scope.target,
              CredentialScope(canonicalRemoteAccountID: id) == binding.credential.scope else { return nil }
        return scope
    }

    func owns(_ scope: Scope) -> Bool {
        owner == scope && current?() == true
    }

    func bind(_ scope: Scope?, current: @escaping () -> Bool) {
        let now = Date()
        let changed = owner?.target != scope?.target || owner?.account != scope?.account
        if changed, let old = owner, var prior = plan, unchanged(old) {
            prior.trim(source: nil, saved: [], now: now)
            persist(prior, for: old)
        }
        #if !os(tvOS)
        if changed {
            requestToken = nil
            requesting = false
            permission = nil
        }
        queue.clearDelivered = queue.clearDelivered || changed || scope == nil
        #endif
        self.current = current
        owner = scope
        consent = scope.flatMap(readConsent)
        saved = Set((scope?.library ?? []).compactMap { pair in
            pair.count == 2 && pair[0] == "series" ? EpisodeReminders.series(pair[1]) : nil
        })
        eligibleMovies = Set((scope?.library ?? []).compactMap { pair in
            pair.count == 2 && pair[0] == "movie" ? EpisodeReminders.movie(pair[1]) : nil
        })
        if scope != nil {
            eligibleMovies.formUnion(LibraryAutoAdd.watchlistedIDs(ofType: "movie").map(EpisodeReminders.movie))
        }
        let defaults = UserDefaults.standard
        let raw = scope.flatMap { defaults.object(forKey: EpisodeReminders.key($0.profileKey)) }
        stored = raw as? Data
        let loaded = scope.flatMap { _ in
            EpisodeReminders.restore(raw, legacy: defaults.object(forKey: EpisodeReminders.legacyKey))
        }
        refresh(loaded)
    }

    private func unchanged(_ scope: Scope) -> Bool {
        let raw = UserDefaults.standard.object(forKey: EpisodeReminders.key(scope.profileKey))
        return raw == nil ? stored == nil : stored != nil && raw as? Data == stored
    }

    private func persist(_ next: EpisodeReminders, for scope: Scope) {
        if let stored, let existing = try? JSONDecoder().decode(EpisodeReminders.self, from: stored),
           existing == next { return }
        guard let data = try? JSONEncoder().encode(next) else { return }
        UserDefaults.standard.set(data, forKey: EpisodeReminders.key(scope.profileKey))
        stored = data
    }

    func edit(_ scope: Scope, _ body: (inout EpisodeReminders) -> Void) {
        guard owns(scope), var next = plan, unchanged(scope) else { return }
        body(&next)
        if next != plan { refresh(next) }
    }

    func reset(_ scope: Scope) {
        guard owns(scope), plan == nil else { return }
        refresh(EpisodeReminders(enabled: false))
    }

    #if !os(tvOS)
    func retry(_ scope: Scope) {
        guard owns(scope), unchanged(scope) else { return }
        refresh(plan)
    }

    /// The only permission request is a deliberate action in Settings.
    func enable(_ scope: Scope) {
        guard owns(scope), plan != nil, !requesting, unchanged(scope) else { return }
        let token = UUID()
        requestToken = token
        requesting = true
        Task {
            defer {
                if token == requestToken {
                    requesting = false
                    requestToken = nil
                }
            }
            guard token == requestToken, owns(scope), unchanged(scope) else { return }
            let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) == true
            guard token == requestToken, owns(scope), var next = plan, unchanged(scope) else { return }
            next.enabled = granted
            refresh(next)
        }
    }
    #endif

    private func refresh(_ incoming: EpisodeReminders?) {
        let scope = owner
        let now = Date()
        var next = incoming
        next?.trim(source: scope?.cacheKey, saved: saved, now: now, eligibleMovies: eligibleMovies)
        let desired = next?.admitted(saved: saved, now: now, calendar: .current) ?? []
        failed = false
        #if os(tvOS)
        next?.reservations.removeAll { $0.fire > now }
        next?.reservations.append(contentsOf: desired)
        #endif
        plan = next
        if let scope, let next { persist(next, for: scope) }
        #if !os(tvOS)
        let previous = job
        previous?.cancel()
        if next?.enabled != true { queue.clearDelivered = true }
        job = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            let booked = await EpisodeReminders.reconcile(desired, queue: queue, now: { Date() }) {
                !Task.isCancelled && (scope.map { self.owns($0) && (next == nil || self.unchanged($0)) } ?? true)
            }
            guard let booked, let scope, var confirmed = next, owns(scope), !Task.isCancelled else { return }
            permission = queue.status
            failed = confirmed.enabled && queue.status != .denied && queue.status != .notDetermined
                && booked.count != desired.count
            confirmed.reservations.removeAll { $0.fire > now }
            confirmed.reservations.append(contentsOf: booked)
            if confirmed != plan {
                plan = confirmed
                persist(confirmed, for: scope)
            }
        }
        #endif
    }

    /// Failures leave a previously confirmed date alone. Successful empty
    /// responses, including a change to date-only metadata, retire that series.
    func replaceCalendar(_ rows: [ReleaseCalendarModel.UpcomingEpisode], checked: Set<String>, for scope: Scope) {
        edit(scope) { next in
            let keys = Set(checked.map(EpisodeReminders.series))
            next.candidates.removeAll { keys.contains($0.series) }
            for row in rows where checked.contains(row.seriesId) && row.verifiedIdentity && !row.video.id.isEmpty {
                guard case .instant(let fire) = row.stamp else { continue }
                next.candidates.append(.init(owner: scope.profileKey, seriesID: row.seriesId,
                                             episodeID: row.video.id, fire: fire))
            }
        }
    }

    // Do not request permission from the calendar. A viewer may always
    // withdraw a choice, even if system permission was subsequently revoked.
    var permitsScheduling: Bool {
        guard plan?.enabled == true else { return false }
        #if os(tvOS)
        return true
        #else
        var allowed = permission == .authorized || permission == .provisional
        #if os(iOS)
        allowed = allowed || permission == .ephemeral
        #endif
        return allowed && !requesting
        #endif
    }

    func setRelease(_ slot: EpisodeReminders.Slot, following: Bool, for scope: Scope) {
        guard !following || (permitsScheduling && slot.fire > Date()),
              slot.movie != true || eligibleMovies.contains(slot.series) else { return }
        edit(scope) { next in
            next.setRelease(slot, following: following, saved: saved.contains(slot.series))
        }
    }

    /// A matching fresh response can reschedule a requested movie. A date-only
    /// response or withdrawal cancels the old prediction. No movie auto-enrols.
    func replaceMovies(_ rows: [ReleaseCalendarModel.UpcomingMovie], checked: Set<String>, for scope: Scope) {
        guard let subscribed = plan?.movies, !subscribed.isEmpty else { return }
        edit(scope) { next in
            let keys = Set(checked.map(EpisodeReminders.movie)).intersection(subscribed)
            next.candidates.removeAll { keys.contains($0.series) }
            for row in rows where keys.contains(EpisodeReminders.movie(row.id)) {
                guard row.coverage.provider != nil, case .instant(let fire) = row.stamp else { continue }
                next.candidates.append(.init(owner: scope.profileKey, movieID: row.id, fire: fire))
            }
        }
    }

    func update(_ meta: CoreMetaItem, following: Bool? = nil, for scope: Scope) {
        guard !meta.id.isEmpty, meta.type == "series" else { return }
        let series = EpisodeReminders.series(meta.id)
        let isSaved = saved.contains(series)
        edit(scope) { next in
            let membership = LiveStationPrivacy.membership
            if meta.behaviorHints?.hasScheduledVideos == true || meta.indicatesLive || !meta.permitsRelease ||
                membership.withholds(meta.id) {
                next.withdraw(series)
                return
            }
            if let following {
                guard !following || next.enabled else { return }
                next.setFollowing(following, series: series, saved: isSaved)
            }
            guard next.follows(series, saved: isSaved) else { return }
            next.candidates.removeAll { $0.series == series }
            let now = Date()
            // Historical seasons can contain thousands of entries. Keep one
            // extra UTC day for local timestamps with a positive or negative offset.
            let oldest = ReleaseAgenda.Stamp.utcDay.format(now.addingTimeInterval(-86_400))
            let until = ReleaseAgenda.horizon(from: now, calendar: .current)
            var soonest: (String, Date)?
            let verified = ReleaseGrid.verified(meta)
            for (index, video) in (meta.videos ?? []).enumerated() where verified.contains(index) {
                guard !membership.withholds(video.id), let raw = video.released, raw.utf8.count <= 48, raw.prefix(10) >= oldest,
                      case .instant(let date) = ReleaseAgenda.Stamp.parse(raw),
                      date > now, date < until, date < (soonest?.1 ?? until) else { continue }
                soonest = (video.id, date)
            }
            if let (episode, date) = soonest {
                next.candidates.append(.init(owner: scope.profileKey, seriesID: meta.id, episodeID: episode, fire: date))
            }
        }
    }
}

struct EpisodeReminderLifecycle: ViewModifier {
    @EnvironmentObject private var core: CoreBridge
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var sync: VortXSyncManager
    @Environment(\.scenePhase) private var phase

    private var scope: EpisodeReminderCenter.Scope? { EpisodeReminderCenter.viewer(core, account, profiles, sync) }

    private func refresh(changedOnly: Bool = false) {
        #if !CINEMA_UI_SMOKE_RENDERER
        let context = ProcessInfo.processInfo
        guard !context.arguments.contains("-tv-selftest"), !context.arguments.contains("-tv-playertest"),
              context.environment["XCTestConfigurationFilePath"] == nil,
              context.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else { return }
        let expected = scope
        if changedOnly && EpisodeReminderCenter.shared.owner == expected { return }
        EpisodeReminderCenter.shared.bind(expected) { [weak core, weak account, weak profiles, weak sync] in
            guard let core, let account, let profiles, let sync else { return false }
            return EpisodeReminderCenter.viewer(core, account, profiles, sync) == expected
        }
        retireLiveSchedule(core.metaDetails?.meta)
        #endif
    }

    private func retireLiveSchedule(_ meta: CoreMetaItem?) {
        guard let meta, meta.type == "series", meta.indicatesLive || !meta.permitsRelease,
              let owner = EpisodeReminderCenter.shared.active else { return }
        EpisodeReminderCenter.shared.update(meta, for: owner)
    }

    func body(content: Content) -> some View {
        content
            .onAppear { refresh() }
            .onValueChange(of: scope) { _ in refresh() }
            // The detail bell disappears for live schedules. Retire the previous
            // forecast even when a reclassification leaves the video list unchanged.
            .onReceive(core.metaDetailsPublisher) { details in retireLiveSchedule(details?.meta) }
            .onValueChange(of: phase) { if $0 == .active { refresh() } }
            .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
                .receive(on: DispatchQueue.main)) { _ in refresh(changedOnly: true) }
            .onReceive(NotificationCenter.default.publisher(for: CoreBridge.xperienceContextChangedNote)
                .receive(on: DispatchQueue.main)) { _ in refresh(changedOnly: true) }
            .onReceive(NotificationCenter.default.publisher(for: LibraryAutoAdd.watchlistChangedNote)) { _ in refresh() }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in refresh() }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in refresh() }
    }
}
