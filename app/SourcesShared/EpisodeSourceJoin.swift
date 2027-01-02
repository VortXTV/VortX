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
              replaceWaiting: Bool = false, resume: @escaping @MainActor () -> Void) -> Bool {
        guard self.episodeID == episodeID, self.generation == generation,
              !Task.isCancelled, isCurrent?() == true else { return false }
        if isWaiting {
            // A deliberate list pick can replace Next without extending the original wait.
            if replaceWaiting { self.resume = resume }
            return true
        }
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

    private func deliver() {
        let advance = isCurrent?() == true ? resume : nil
        wake = nil
        cancel()
        advance?()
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
        return target
    }

    func cancel() {
        finished = true
        wake?.cancel()
        wake = nil
        resume = nil
        isCurrent = nil
    }
}
