import Combine
import Foundation

@MainActor
protocol LiveMultiviewOutput: AnyObject, Sendable {
    func start(_ report: @escaping @MainActor (LiveMultiviewSession.Event) -> Bool)
    func setMuted(_ muted: Bool)
    func stop()
}

/// Own the audio handoff and all capacity reservations on the same actor. A pane
/// number can move or be reused. Only a fresh load token can still deliver events.
@MainActor
final class LiveMultiviewSession: ObservableObject {
    enum Problem: Equatable {
        case unavailable, unsupported, duplicate, busy, capacity, pending, occupied
    }
    enum Status: Equatable {
        case resolving, loading, playing, buffering, failed(Problem)
    }
    enum Event {
        case checkpoint, limit(Int), direct(identity: String, limit: Int?), playing, buffering, failed(Problem)
    }
    struct Pane {
        let channel: String
        let token = UUID()
        var identity: String?
        var status = Status.resolving
        var hasPlayed = false
    }

    private let owner = UUID()
    private let current: @MainActor () -> Bool
    private let hardware: @MainActor () -> Int
    private let allowance: @MainActor (String) -> Int?
    private let create: @MainActor (String) -> (any LiveMultiviewOutput)?
    private var outputs: [UUID: any LiveMultiviewOutput] = [:]
    private var order: [UUID] = []
    private var providerLimit = 4
    private var confirmed = 1
    private var suspended = false
    @Published private(set) var ceiling = 4
    @Published private(set) var count = 2
    @Published private(set) var panes = [Pane?](repeating: nil, count: 4)
    @Published private(set) var selected = 0
    @Published private(set) var muted = false
    @Published private(set) var expanded = false
    @Published private(set) var ended = false
    @Published private(set) var issue: Problem?

    var limit: Int { min(confirmed, ceiling) }
    var valid: Bool { !ended && current() }
    var active: Int { outputs.count }

    init(current: @escaping @MainActor () -> Bool, hardware: @escaping @MainActor () -> Int,
         allowance: @escaping @MainActor (String) -> Int? = { _ in nil },
         create: @escaping @MainActor (String) -> (any LiveMultiviewOutput)?) {
        self.current = current
        self.hardware = hardware
        self.allowance = allowance
        self.create = create
        ceiling = max(0, min(hardware(), 4))
    }

    deinit {
        let remaining = outputs
        let id = owner
        guard !remaining.isEmpty else { return }
        Task { @MainActor in
            for output in remaining.values { output.setMuted(true); output.stop() }
            FullscreenPlaybackGate.shared.playerDidDisappear(id)
            LiveViewerLease.shared.release(id)
        }
    }

    func output(at index: Int) -> (any LiveMultiviewOutput)? {
        guard panes.indices.contains(index), let pane = panes[index] else { return nil }
        return outputs[pane.token]
    }

    @discardableResult
    func confirm(_ value: Int) -> Bool {
        recheck()
        guard !ended, value >= 1, value >= active, value <= ceiling else { return reject(.capacity) }
        confirmed = value
        issue = nil
        return true
    }

    @discardableResult
    func setCount(_ value: Int) -> Bool {
        guard valid, value == 2 || value == 4 else { return false }
        guard !panes.dropFirst(value).contains(where: { $0 != nil }) else { return reject(.occupied) }
        issue = nil
        if selected >= value { select(0) }
        count = value
        return true
    }

    @discardableResult
    func play(_ channel: String, in index: Int) -> Bool {
        recheck()
        guard !ended, (0..<count).contains(index), !channel.isEmpty else { return false }
        let replacing = output(at: index) != nil
        guard !panes.enumerated().contains(where: { $0.element?.channel == channel &&
            ($0.offset != index || replacing) }) else { return reject(.duplicate) }
        // Keep the initial media checks serial. Some providers supply their
        // actual allowance on the playlist or first segment, after discovery.
        for slot in panes.indices where slot != index {
            if let pane = panes[slot], !pane.hasPlayed, outputs[pane.token] != nil { return reject(.pending) }
        }
        let available = min(limit, allowance(channel) ?? limit)
        guard active - (replacing ? 1 : 0) < available else { return reject(.capacity) }
        let gate = FullscreenPlaybackGate.shared
        guard gate.activePlayers == (outputs.isEmpty ? 0 : 1), LiveViewerLease.shared.claim(owner) else { return reject(.busy) }
        guard let output = create(channel) else {
            if outputs.isEmpty { LiveViewerLease.shared.release(owner) }
            return reject(.unsupported)
        }
        if let cap = allowance(channel) {
            providerLimit = min(providerLimit, cap)
            ceiling = min(ceiling, cap)
        }
        silence()
        if let old = panes[index] { detach(old.token) }
        let pane = Pane(channel: channel)
        panes[index] = pane
        selected = index
        issue = nil
        output.setMuted(true)
        outputs[pane.token] = output
        order.append(pane.token)
        gate.playerDidAppear(owner)
        output.start { [weak self] event in self?.receive(event, token: pane.token) ?? false }
        return true
    }

    func select(_ index: Int) {
        recheck()
        guard !ended, (0..<count).contains(index) else { return }
        silence()
        selected = index
        issue = nil
        restoreAudio()
    }

    func toggleMute() {
        recheck()
        guard !ended else { return }
        silence()
        muted.toggle()
        restoreAudio()
    }

    func suspendAudio(_ value: Bool) {
        silence()
        suspended = value
        restoreAudio()
    }

    func toggleExpanded() {
        guard valid, expanded || panes[selected] != nil else { return }
        expanded.toggle()
    }

    func swapWithFirst() {
        recheck()
        guard !ended, selected != 0, panes[selected] != nil else { return }
        silence()
        panes.swapAt(0, selected)
        selected = 0
        issue = nil
        restoreAudio()
    }

    func remove(_ index: Int) {
        guard panes.indices.contains(index), let pane = panes[index] else { return }
        silence()
        detach(pane.token)
        panes[index] = nil
        if selected == index { expanded = false }
        issue = nil
        releaseIfEmpty()
        restoreAudio()
    }

    func recheck() {
        guard valid, outputs.isEmpty || FullscreenPlaybackGate.shared.activePlayers == 1 else { close(); return }
        let cap = max(0, min(providerLimit, hardware()))
        if ceiling != cap { ceiling = cap }
        while active > limit, let latest = order.last { fail(latest, .capacity) }
    }

    func close() {
        guard !ended else { return }
        ended = true
        silence()
        for token in order { detach(token) }
        panes = Array(repeating: nil, count: 4)
        releaseIfEmpty()
    }

    private func receive(_ event: Event, token: UUID) -> Bool {
        guard outputs[token] != nil else { return false }
        recheck()
        guard !ended, outputs[token] != nil,
              let slot = panes.firstIndex(where: { $0?.token == token }) else { return false }
        switch event {
        case .checkpoint: break
        case let .limit(cap):
            providerLimit = min(providerLimit, max(0, cap))
            recheck()
            return outputs[token] != nil
        case let .direct(identity, cap):
            guard panes[slot]?.status == .resolving else { return false }
            if let cap {
                providerLimit = min(providerLimit, max(0, cap))
                recheck()
                guard outputs[token] != nil else { return false }
            }
            guard !identity.isEmpty, !panes.contains(where: { $0?.identity == identity }) else {
                fail(token, .duplicate)
                return false
            }
            panes[slot]?.identity = identity
            panes[slot]?.status = .loading
        case .playing, .buffering:
            guard panes[slot]?.identity != nil else { return false }
            let next: Status = if case .playing = event { .playing } else { .buffering }
            if panes[slot]?.status != next {
                if selected == slot { silence() }
                panes[slot]?.status = next
                if next == .playing { panes[slot]?.hasPlayed = true }
                if selected == slot { restoreAudio() }
            }
        case let .failed(problem):
            fail(token, problem)
            return false
        }
        return true
    }

    private func fail(_ token: UUID, _ problem: Problem) {
        guard let index = panes.firstIndex(where: { $0?.token == token }) else { return }
        detach(token)
        panes[index]?.identity = nil
        panes[index]?.status = .failed(problem)
        releaseIfEmpty()
    }

    private func reject(_ problem: Problem) -> Bool {
        issue = problem
        return false
    }

    private func detach(_ token: UUID) {
        order.removeAll { $0 == token }
        guard let output = outputs.removeValue(forKey: token) else { return }
        output.setMuted(true)
        output.stop()
    }

    private func releaseIfEmpty() {
        guard outputs.isEmpty else { return }
        FullscreenPlaybackGate.shared.playerDidDisappear(owner)
        LiveViewerLease.shared.release(owner)
    }

    private func silence() {
        for output in outputs.values { output.setMuted(true) }
    }

    private func restoreAudio() {
        guard valid, FullscreenPlaybackGate.shared.activePlayers == 1,
              !muted, !suspended, panes[selected]?.status == .playing else { return }
        output(at: selected)?.setMuted(false)
    }
}
