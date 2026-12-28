#if !CINEMA_UI_SMOKE_RENDERER
import AVFoundation
import Combine
import Foundation

@MainActor
struct LiveRecordingAuthority {
    let owner: String
    let channels: [LiveGuideChannel]
    let current: () -> Bool
    let visible: (LiveGuideChannel) -> Bool
    let schedules: (LiveGuideChannel) -> Bool
    let claim: () -> Bool
    let release: () -> Void

    func channel(_ key: String) -> LiveGuideChannel? {
        guard current(), let channel = channels.first(where: { $0.stationKey == key }), visible(channel) else { return nil }
        return channel
    }
}

/// A fresh permission is required for each selected stream. The app never wakes a
/// provider for a timer. A rule can only save bytes from this one foreground reader.
@MainActor
final class LiveRecordingSession: ObservableObject, Identifiable {
    enum Page { case opening, library, sources, live, saved, stopping, closed }
    private enum Capture { case manual, scheduled(LiveRecordingPlan) }

    @Published private(set) var page: Page = .opening
    @Published private(set) var library = LiveRecordingVault.Library()
    @Published private(set) var selected: LiveGuideChannel?
    @Published private(set) var sources: [LiveRecordingSource] = []
    @Published private(set) var shows: [LiveRecordingShow] = []
    @Published private(set) var loading = false
    @Published private(set) var buffer = 0.0
    @Published private(set) var savedBytes = 0
    @Published private(set) var playing = false
    @Published private(set) var ready = false
    @Published private(set) var recording = false
    @Published private(set) var conflict = false
    @Published var failure: LiveRecordingFailure?

    let player = AVPlayer()
    let authority: LiveRecordingAuthority
    private var client: LiveRecordingClient
    private let vault: LiveRecordingVault
    private let clock: @MainActor () -> Date
    private var held = false
    private var generation = UUID()
    private var mount: UUID?
    private var output: LiveRecordingPlayback?
    private var runner: Task<Void, Never>?
    private var lookup: Task<Void, Never>?
    private var teardown: Task<Void, Never>?
    private var guideTime: Date?
    private var schedule: LiveRecordingShow.Schedule?
    private var capture: Capture?
    private var manual = false
    private var interrupted = Set<String>()
    private var savedClip: LiveRecordingVault.Clip?
    private var beganWaiting: Date?

    init(authority: LiveRecordingAuthority, root: URL, client: LiveRecordingClient = .init(),
         clock: @escaping @MainActor () -> Date = Date.init) {
        self.clock = clock
        self.authority = authority
        self.client = client
        vault = LiveRecordingVault(root: root, owner: authority.owner)
        player.allowsExternalPlayback = false
    }

    var current: Bool {
        held && page != .closed && authority.current() && selected.map(authority.visible) != false
    }

    var selectedRules: [LiveRecordingRule] {
        library.rules.filter { $0.station == selected?.stationKey }
    }

    func open() async {
        guard page == .opening, !held else { return }
        guard authority.current(), authority.claim() else { failure = .conflict; page = .closed; return }
        held = true
        do {
            let result = try await vault.open(now: clock())
            guard current else { close(); return }
            library = result
            page = .library
        } catch { failure = .unavailable; close() }
    }

    func select(_ channel: LiveGuideChannel) async {
        guard page == .library, current, authority.channel(channel.stationKey) == channel else { return }
        generation = UUID()
        let token = generation
        selected = channel
        client.station = channel.stationKey
        page = .sources
        loading = true
        failure = nil
        lookup = Task {
            defer { if generation == token { loading = false } }
            do {
                guard current else { return }
                let choices = try await client.sources(channel)
                guard generation == token, current, !Task.isCancelled else { return }
                sources = choices
                if choices.isEmpty { failure = .restricted }
            } catch { if generation == token { failure = .unavailable } }
        }
        await lookup?.value
    }

    func loadGuide() async {
        guard page == .sources, !loading, current, let selected, authority.schedules(selected) else { return }
        let token = generation
        loading = true
        failure = nil
        lookup = Task {
            defer { if generation == token { loading = false } }
            do { try await refreshGuide(selected, token: token) }
            catch {
                guard generation == token else { return }
                shows = []
                guideTime = nil
                failure = error as? LiveRecordingFailure ?? .unavailable
                if failure == .restricted { sources = [] }
            }
        }
        await lookup?.value
    }

    private func refreshGuide(_ channel: LiveGuideChannel, token: UUID) async throws {
        guard current, generation == token, authority.schedules(channel) else { throw LiveRecordingFailure.changed }
        let result = try await client.guide(channel)
        guard generation == token, current, authority.schedules(channel), !Task.isCancelled else { throw LiveRecordingFailure.changed }
        schedule = result
        shows = result.shows
        guideTime = clock()
    }

    func add(_ rule: LiveRecordingRule, show: LiveRecordingShow) async throws {
        guard page == .sources, !loading, current, let selected, authority.schedules(selected),
              show.station == selected.stationKey, rule.matches(show), rule.anchor == show.programme.start,
              shows.contains(where: { $0.event == show.event && $0.programme == show.programme }),
              let guideTime, (0..<900).contains(clock().timeIntervalSince(guideTime)),
              show.programme.end > clock(), !library.rules.contains(where: {
                  $0.station == rule.station && $0.kind == rule.kind && $0.matches(show) && $0.identity == rule.identity
              }) else { throw LiveRecordingFailure.changed }
        try await updateRules(library.rules + [rule])
    }

    func remove(_ rule: LiveRecordingRule) async throws {
        guard page == .library || page == .sources, !loading, current, authority.channel(rule.station) != nil,
              library.rules.contains(rule) else { throw LiveRecordingFailure.changed }
        try await updateRules(library.rules.filter { $0.id != rule.id })
    }

    private func updateRules(_ rules: [LiveRecordingRule]) async throws {
        loading = true
        defer { loading = false }
        try await vault.save(rules)
        guard current else { throw LiveRecordingFailure.changed }
        library.rules = rules
    }

    func start(_ source: LiveRecordingSource, permission: Bool) {
        guard page == .sources, !loading, current, let selected, permission, sources.contains(source) else { return }
        let id = UUID()
        mount = id
        page = .live
        sources = []
        failure = nil
        runner = Task {
            do { try await follow(source, channel: selected, id: id) }
            catch { fail(id, error: error) }
        }
    }

    private func check(_ id: UUID) throws {
        guard mount == id, current, !Task.isCancelled else { throw LiveRecordingFailure.changed }
        if page == .live, schedule != nil || !selectedRules.isEmpty, let selected, !authority.schedules(selected) {
            throw LiveRecordingFailure.changed
        }
    }

    private func follow(_ source: LiveRecordingSource, channel: LiveGuideChannel, id: UUID) async throws {
        var previous: LiveRecordingPlaylist?
        var progress = clock(), lastCheck = Date.distantPast
        while true {
            try check(id)
            let now = clock()
            if !(0..<30).contains(now.timeIntervalSince(lastCheck)) {
                guard try await client.sources(channel).contains(source) else { throw LiveRecordingFailure.restricted }
                try check(id)
                lastCheck = now
            }
            if authority.schedules(channel) {
                if !(0..<300).contains(now.timeIntervalSince(guideTime ?? .distantPast)) {
                    try await refreshGuide(channel, token: generation)
                    try check(id)
                }
            }
            let playlist = try await client.playlist(source)
            try check(id)
            if previous == nil {
                try await vault.begin(id, station: channel.stationKey, target: playlist.target)
                try check(id)
            }
            let additions = try playlist.newSegments(after: previous)
            guard (0..<Double(playlist.target * 4 + 12)).contains(clock().timeIntervalSince(progress)) else {
                throw LiveRecordingFailure.missing
            }
            for segment in additions {
                try check(id)
                guard schedule?.permits(segment, now: clock()) != false else { throw LiveRecordingFailure.restricted }
                let data = try await client.segment(segment)
                try check(id)
                guard schedule?.permits(segment, now: clock()) != false else { throw LiveRecordingFailure.restricted }
                try await updateCapture(id, now: clock(), mediaDate: segment.date)
                try check(id)
                guard schedule?.permits(segment, now: clock()) != false else { throw LiveRecordingFailure.restricted }
                let window = try await vault.append(data, seconds: segment.seconds, mount: id)
                try check(id)
                progress = clock()
                buffer = window.seconds
                savedBytes = window.saving
                if window.ready && output == nil { try await present(id) }
            }
            previous = playlist
            try await Task.sleep(for: .seconds(Double(playlist.target) / 2))
        }
    }

    func toggleRecording() {
        guard page == .live, current else { return }
        if recording {
            if case let .scheduled(plan) = capture { interrupted.insert(plan.event) }
            manual = false
            recording = false
        } else {
            manual = true
            recording = true
        }
    }

    private func updateCapture(_ id: UUID, now: Date, mediaDate: Date?) async throws {
        let due = LiveRecordingPlan.due(rules: selectedRules, shows: shows, at: mediaDate ?? now,
                                        completed: library.completed.union(interrupted))
        if let capture {
            let end: Bool
            switch capture {
            case .manual: end = !manual
            case .scheduled(let plan): end = !due.contains(plan) || manual
            }
            if end {
                let result = try await vault.finish(id, keep: true)
                try check(id)
                library = result
                self.capture = nil
                savedBytes = 0
            }
        }
        if capture == nil {
            if manual {
                try await vault.record(id, plan: nil, now: now)
                try check(id)
                capture = .manual
            } else if let plan = due.first {
                try await vault.record(id, plan: plan, now: now)
                try check(id)
                capture = .scheduled(plan)
            }
        }
        recording = capture != nil
        conflict = due.count > (manual ? 0 : 1)
    }

    func play(_ clip: LiveRecordingVault.Clip) {
        guard page == .library, !loading, current, library.clips.contains(clip),
              let channel = authority.channel(clip.station) else { return }
        let id = UUID()
        mount = id
        savedClip = clip
        selected = channel
        page = .saved
        failure = nil
        runner = Task {
            do {
                try check(id)
                try await vault.play(clip, mount: id, now: clock())
                try check(id)
                try await present(id)
            } catch { fail(id, error: error) }
        }
    }

    private func present(_ id: UUID) async throws {
        let server = LiveRecordingPlayback(mount: id, vault: vault) { [weak self] in
            guard let self else { return false }
            return self.mount == id && self.current && self.savedClip?.retained(self.clock()) != false
        }
        output = server
        let url = try await server.start()
        try check(id)
        #if os(iOS) || os(tvOS)
        AVPlayerAudioSession.activateForMovie()
        #endif
        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 12
        player.replaceCurrentItem(with: item)
        player.play()
        playing = true
        beganWaiting = clock()
    }

    func togglePlayback() {
        guard current, mount != nil, ready else { return }
        if playing { player.pause() } else { player.play() }
        playing.toggle()
    }

    func seek(_ action: LiveRecordingSeek) {
        guard current, mount != nil, ready, let item = player.currentItem,
              let range = item.seekableTimeRanges.last?.timeRangeValue,
              let target = action.target(first: range.start.seconds, position: item.currentTime().seconds, end: range.end.seconds)
        else { return }
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        if action == .live { player.play(); playing = true }
    }

    func export(_ clip: LiveRecordingVault.Clip) async throws -> URL {
        guard current, page == .library, authority.channel(clip.station) != nil else { throw LiveRecordingFailure.changed }
        let url = try await vault.export(clip, now: clock())
        guard current, page == .library, authority.channel(clip.station) != nil else { throw LiveRecordingFailure.changed }
        return url
    }

    func delete(_ clip: LiveRecordingVault.Clip) async throws {
        guard current, page == .library, !loading, authority.channel(clip.station) != nil else { throw LiveRecordingFailure.changed }
        loading = true
        defer { loading = false }
        let result = try await vault.delete(clip)
        if current { library = result }
    }

    func validate() {
        guard held, page != .closed else { return }
        guard current else { close(); return }
        if let selected, (guideTime != nil || !selectedRules.isEmpty), !authority.schedules(selected) {
            shows = []
            guideTime = nil
            if page == .live { failure = .restricted; stop(keep: false); return }
        }
        if page == .live, schedule?.denied.contains(where: { $0.contains(clock()) }) == true {
            failure = .restricted
            stop(keep: false)
            return
        }
        guard let id = mount, let item = player.currentItem else { return }
        if savedClip?.retained(clock()) == false || player.isExternalPlaybackActive || item.status == .failed || player.status == .failed {
            fail(id, error: LiveRecordingFailure.missing)
            return
        }
        if ready != (item.status == .readyToPlay) { ready = item.status == .readyToPlay }
        if page == .saved && item.duration.seconds.isFinite && item.currentTime().seconds >= item.duration.seconds - 0.05 {
            stop(keep: true)
        } else if playing && player.timeControlStatus != .playing {
            if let beganWaiting, clock().timeIntervalSince(beganWaiting) > 30 { fail(id, error: LiveRecordingFailure.missing) }
            else if beganWaiting == nil { beganWaiting = clock() }
        } else { beganWaiting = nil }
    }

    private func fail(_ id: UUID, error: Error) {
        guard mount == id else { return }
        failure = error as? LiveRecordingFailure ?? .unavailable
        stop(keep: failure != .restricted && failure != .changed)
    }

    func stop(keep: Bool) {
        guard page != .closed, page != .stopping else { return }
        let id = mount
        let task = runner
        let save = keep && current
        generation = UUID()
        mount = nil
        runner = nil
        task?.cancel()
        lookup?.cancel()
        lookup = nil
        output?.stop()
        output = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        selected = nil
        sources = []
        shows = []
        guideTime = nil
        schedule = nil
        loading = false
        savedClip = nil
        manual = false
        interrupted = []
        playing = false
        ready = false
        recording = false
        conflict = false
        capture = nil
        buffer = 0
        savedBytes = 0
        guard let id else { page = .library; return }
        page = .stopping
        teardown = Task {
            await task?.value
            let result: LiveRecordingVault.Library?
            do { result = try await vault.stop(id, keep: save && authority.current()) }
            catch LiveRecordingFailure.changed { result = nil } // selection cancelled before the first playlist
            catch { result = nil; failure = .unavailable }
            if page == .stopping {
                if current, let result { library = result }
                page = .library
            }
        }
    }

    func close() {
        guard page != .closed else { return }
        stop(keep: current)
        page = .closed
        library = .init()
        let finishing = teardown
        teardown = Task {
            await finishing?.value
            if held { authority.release(); held = false }
        }
    }

    func drained() async { await teardown?.value }
}
#endif
