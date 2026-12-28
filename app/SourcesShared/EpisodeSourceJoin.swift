import Foundation

/// A single handoff from an existing source producer to the real Next command.
/// Never own media or await the producer itself. The original admission path
/// consumes any value it published, or immediately resolves cold on timeout.
@MainActor final class EpisodeSourceJoin {
    @TaskLocal static var current: EpisodeSourceJoin?
    let episodeID: String
    private let generation: Int
    private let sourceDeadline: TimeInterval
    private var isCurrent: (@MainActor () -> Bool)?
    private var resume: (@MainActor () -> Void)?
    private var wake: Task<Void, Never>?
    private var deferredPause: (@MainActor () -> Void)?
    private var finished = false
    var isWaiting: Bool { resume != nil }

    init(episodeID: String, generation: Int, sourceDeadline: TimeInterval,
         isCurrent: @escaping @MainActor () -> Bool) {
        self.episodeID = episodeID
        self.generation = generation
        self.sourceDeadline = sourceDeadline
        self.isCurrent = isCurrent
    }

    static func cutoff(startedAt: TimeInterval, sourceDeadline: TimeInterval,
                       admissionDeadline: TimeInterval) -> TimeInterval {
        min(startedAt + 0.350, sourceDeadline, admissionDeadline)
    }

    func join(episodeID: String, generation: Int, startedAt: TimeInterval, admissionDeadline: TimeInterval,
              resume: @escaping @MainActor () -> Void) -> Bool {
        guard self.episodeID == episodeID, self.generation == generation,
              !Task.isCancelled, isCurrent?() == true else { return false }
        if isWaiting { return true } // Play Now and EOF share one press and one deadline.
        let end = Self.cutoff(startedAt: startedAt, sourceDeadline: sourceDeadline,
                              admissionDeadline: admissionDeadline)
        guard !finished, end > ProcessInfo.processInfo.systemUptime else { return false }
        self.resume = resume
        wake = Task { @MainActor [weak self] in
            let remaining = end - ProcessInfo.processInfo.systemUptime
            if remaining > 0 {
                do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            self?.deliver()
        }
        return true
    }

    func finish() {
        guard !finished else { return }
        finished = true
        guard isWaiting else { isCurrent = nil; return }
        wake?.cancel()
        // Taking the ready value cancels its producer. Never run admission inside that task.
        wake = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            self?.deliver()
        }
    }

    /// A data limit can arrive after Play Next claimed the source. Let that press go
    /// first, then recheck whether its exact lookup is still speculative.
    func afterWaiting(_ pause: @escaping @MainActor () -> Void) {
        if isWaiting { deferredPause = pause }
    }

    private func deliver() {
        let advance = isCurrent?() == true ? resume : nil
        let pause = deferredPause
        wake = nil
        cancel()
        advance?()
        pause?()
    }

    /// Supersede the queued press without discarding a usable preparation.
    /// Only an interruption of this exact player can offer Continue on return.
    @discardableResult
    func withdraw() -> String? {
        guard isWaiting else { return nil }
        let target = isCurrent?() == true ? episodeID : nil
        wake?.cancel()
        wake = nil
        resume = nil
        if finished { isCurrent = nil }
        let pause = deferredPause
        deferredPause = nil
        pause?()
        return target
    }

    func cancel() {
        finished = true
        wake?.cancel()
        wake = nil
        resume = nil
        deferredPause = nil
        isCurrent = nil
    }
}
