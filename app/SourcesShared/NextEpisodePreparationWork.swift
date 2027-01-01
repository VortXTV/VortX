import Foundation

/// One player-owned next-episode attempt. The request is created from the retry policy at the playback tick
/// that admitted the work, then passed unchanged through the detail view and provider rotation. Keeping the
/// sequence and absolute deadline in this value prevents every retry from silently behaving like attempt one.
struct NextEpisodePreparationRequest: Equatable, Sendable {
    let episodeID: String
    let attemptSequence: Int
    let deadline: TimeInterval
    let nearCredits: Bool
    /// A season-pack preload may share the engine that is feeding the current episode. Cleanup must not remove
    /// that hash; the ordinary source-switch/exit lifecycle remains its owner.
    let protectedTorrentHash: String?
    /// Player-owned generation minted before source work begins. Unlike the source deadline, this
    /// identity survives while an already-selected local AVPlayer remux waits for the one producer slot.
    let preparedRemuxGeneration: UInt64
    let resumeOnNext: Bool
    /// Snapshot of the mounted playback route. The detail resolver has no player controller of its own, so it
    /// may prepare an on-device AVPlayer transport only when the player that requested this work says so.
    let prepareLocalAVPlayerRemux: Bool
    /// Refresh attempts only: the raw-torrent lease of the ready value this refresh would replace. A refresh
    /// that ranks the same torrent again gets a second lease on that engine; its cleanup must leave the engine
    /// to the retained value (or the advance that consumed it) for as long as that lease is live.
    let retainedTorrentLease: PreparedTorrentEngineLease?

    init(
        episodeID: String,
        attemptSequence: Int,
        deadline: TimeInterval,
        nearCredits: Bool,
        protectedTorrentHash: String?,
        preparedRemuxGeneration: UInt64 = 0,
        resumeOnNext: Bool = false,
        prepareLocalAVPlayerRemux: Bool = false,
        retainedTorrentLease: PreparedTorrentEngineLease? = nil
    ) {
        self.episodeID = episodeID
        self.attemptSequence = attemptSequence
        self.deadline = deadline
        self.nearCredits = nearCredits
        self.protectedTorrentHash = protectedTorrentHash
        self.preparedRemuxGeneration = preparedRemuxGeneration
        self.resumeOnNext = resumeOnNext
        self.prepareLocalAVPlayerRemux = prepareLocalAVPlayerRemux
        self.retainedTorrentLease = retainedTorrentLease
    }
}

/// A cancellation-aware sliding window for next-episode add-on work. Only `limit` operations can run at
/// once, completed values retain input order, and the deadline returns every result that finished before it.
enum BoundedPreloadWorkPool {
    static func map<Input: Sendable, Output: Sendable>(
        _ inputs: [Input],
        limit: Int,
        timeoutNanoseconds: UInt64,
        operationTimeoutNanoseconds: UInt64? = nil,
        operationTimeoutFor: (@Sendable (Input) -> UInt64?)? = nil,
        operation: @escaping @Sendable (Input) async -> Output?
    ) async -> [Output?] {
        guard !inputs.isEmpty else { return [] }
        let width = max(1, min(limit, inputs.count))
        return await withTaskGroup(of: (Int, Output?).self) { group in
            var results = Array<Output?>(repeating: nil, count: inputs.count)
            var nextIndex = 0
            var completedCount = 0

            func launch(_ index: Int) {
                let input = inputs[index]
                let perOperationTimeout = operationTimeoutFor?(input) ?? operationTimeoutNanoseconds
                group.addTask {
                    guard !Task.isCancelled else { return (index, nil) }
                    return (
                        index,
                        await valueBeforeTimeout(
                            perOperationTimeout,
                            operation: { await operation(input) }
                        )
                    )
                }
            }

            for _ in 0..<width {
                launch(nextIndex)
                nextIndex += 1
            }
            group.addTask {
                do {
                    try await Task<Never, Never>.sleep(nanoseconds: timeoutNanoseconds)
                } catch {
                    return (-2, nil)
                }
                return (-1, nil)
            }

            while let (index, output) = await group.next() {
                if index == -1 {
                    group.cancelAll()
                    break
                }
                if index == -2 {
                    if Task.isCancelled {
                        group.cancelAll()
                        break
                    }
                    continue
                }
                results[index] = output
                completedCount += 1
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                if completedCount == inputs.count {
                    group.cancelAll()
                    break
                }
                if nextIndex < inputs.count {
                    launch(nextIndex)
                    nextIndex += 1
                }
            }
            group.cancelAll()
            return results
        }
    }

    /// A question that got lost never gets an answer. After `delay` the same question goes out once more beside it, and
    /// the first useful answer counts. An answer before that ends it, whatever it says.
    static func askingAgain<Output: Sendable>(
        after delay: TimeInterval,
        isUseful: @escaping @Sendable (Output) -> Bool,
        ask: @escaping @Sendable (_ isSecond: Bool) async -> Output
    ) async -> Output? {
        await withTaskGroup(of: (isAnswer: Bool, value: Output?).self) { group in
            group.addTask { (true, await ask(false)) }
            group.addTask {
                try? await Task.sleep(for: .seconds(delay))
                return (false, nil)
            }
            var open = 1, last: Output?
            for await (isAnswer, value) in group {
                if isAnswer {
                    open -= 1
                    last = value
                    if open == 0 || value.map(isUseful) == true { break }
                } else if !Task.isCancelled {
                    open += 1
                    group.addTask { (true, await ask(true)) }
                }
            }
            group.cancelAll()
            return last
        }
    }

    private static func valueBeforeTimeout<Output: Sendable>(
        _ timeoutNanoseconds: UInt64?,
        operation: @escaping @Sendable () async -> Output?
    ) async -> Output? {
        guard let timeoutNanoseconds else { return await operation() }
        return await withTaskGroup(of: (Bool, Output?).self) { group in
            group.addTask {
                guard !Task.isCancelled else { return (true, nil) }
                return (true, await operation())
            }
            group.addTask {
                do {
                    try await Task<Never, Never>.sleep(nanoseconds: timeoutNanoseconds)
                } catch {
                    return (false, nil)
                }
                return (false, nil)
            }
            let first = await group.next()
            group.cancelAll()
            guard first?.0 == true else { return nil }
            return first?.1
        }
    }

    /// Race one phase against its generation owner's absolute uptime deadline. Structured task-group
    /// cancellation reaches the losing operation, so no provider or resolver survives invalidation.
    static func valueBeforeDeadline<Output: Sendable>(
        _ deadline: TimeInterval,
        operation: @escaping @Sendable () async -> Output
    ) async -> Output? {
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0, !Task.isCancelled else { return nil }
        return await withTaskGroup(of: (Bool, Output?).self) { group in
            group.addTask {
                guard !Task.isCancelled else { return (false, nil) }
                return (true, await operation())
            }
            group.addTask {
                do {
                    try await Task<Never, Never>.sleep(
                        nanoseconds: UInt64(remaining * 1_000_000_000)
                    )
                } catch {
                    return (false, nil)
                }
                return (false, nil)
            }
            let first = await group.next()
            group.cancelAll()
            guard first?.0 == true else { return nil }
            return first?.1
        }
    }
}

/// Rotates account add-ons for bounded attempts, optionally putting the user's sticky source into the first
/// window, then maps completed values back to account order before ranking.
enum PreloadProviderRotation {
    static func order(
        count: Int,
        request: NextEpisodePreparationRequest,
        stride: Int,
        prioritizedIndex: Int? = nil
    ) -> [Int] {
        order(
            count: count,
            attemptSequence: request.attemptSequence,
            stride: stride,
            prioritizedIndex: prioritizedIndex
        )
    }

    static func order(
        count: Int,
        attemptSequence: Int,
        stride: Int,
        prioritizedIndex: Int? = nil
    ) -> [Int] {
        guard count > 0 else { return [] }
        let attemptIndex = max(0, attemptSequence - 1) % count
        let offset = (attemptIndex * (stride % count)) % count
        let rotated = (0..<count).map { (offset + $0) % count }
        guard let prioritizedIndex,
              (0..<count).contains(prioritizedIndex) else { return rotated }
        return [prioritizedIndex] + rotated.filter { $0 != prioritizedIndex }
    }

    static func restoreOriginalOrder<Value>(
        _ rotatedValues: [Value?],
        order: [Int],
        count: Int
    ) -> [Value?] {
        guard count > 0 else { return [] }
        var restored = Array<Value?>(repeating: nil, count: count)
        for (rotatedIndex, originalIndex) in order.enumerated()
        where rotatedValues.indices.contains(rotatedIndex)
            && restored.indices.contains(originalIndex) {
            restored[originalIndex] = rotatedValues[rotatedIndex]
        }
        return restored
    }
}

/// Shared source and phase budgets for tvOS and iOS/macOS next-episode preparation.
enum NextEpisodePreparationBudget {
    /// Source discovery can run earlier. Video bytes need a known end time
    /// and an active predecessor in the last six minutes.
    static func inVideoWindow(position: Double, duration: Double) -> Bool {
        duration.isFinite && position > 0 && position < duration && duration - position <= 6 * 60
    }

    /// Background preparation's window for the remembered add-on, inside its attempt deadline.
    static let wantedAddonFetchBudget: TimeInterval = 40
    static let attemptTimeout = wantedAddonFetchBudget + wantedAddonResolutionReserve
    /// The viewer is waiting during a cold advance. The remembered add-on gets at most this much of the
    /// episode resolution budget, so about 40 of its 65 s stay for resolving and starting the source.
    static let foregroundWantedAddonFetchBudget: TimeInterval = 25
    /// The settlement window of a foreground (cold) episode resolution. Every caller is a cold advance or an
    /// in-player alternatives fill measured from `EpisodeResolutionBudget.startedAt`.
    static func sourceWindow(wantedAddon: String?, ordinary: TimeInterval) -> TimeInterval {
        guard let wantedAddon, !wantedAddon.isEmpty else { return ordinary }
        return max(ordinary, foregroundWantedAddonFetchBudget)
    }

    static let addonConcurrencyLimit = 5
    static let addonFetchBudget: TimeInterval = 14
    static let minimumResolutionBudget: TimeInterval = 20
    /// Per-add-on fetch budget for a NON-wanted source during preload/fallback settle (A3). Raised to 6s
    /// (was 2s) so a stream-type debrid add-on has time to answer before the settlement window closes: its
    /// measured tail is 9-12s, so a 2s budget routinely gave up before the source ever arrived, which is the
    /// "wanted X, got Y" drift. Still well under the whole-batch `addonFetchBudget` (14s) and the shared
    /// settle cap (`SourceSettlementPolicy.maximumWait`, 20s), and the remembered manual source keeps the
    /// longer `stickyAddonRequestTimeout` (13s) instead.
    static let addonRequestTimeout: TimeInterval = 6
    static let stickyAddonRequestTimeout: TimeInterval = 13
    static let providerRotationStride = addonConcurrencyLimit * 4
    /// Seconds of a preparation attempt held back for ranking, resolving and warming the winner when the
    /// remembered add-on may answer after the shared batch. Inside the 50 s attempt it leaves that add-on about
    /// 40 s, instead of 13 s, against aggregator lists measured at 16 to 36 s. Every other add-on keeps the 6 s
    /// request cap and the 14 s batch.
    static let wantedAddonResolutionReserve: TimeInterval = 10

    /// How long the remembered add-on may answer: the time to the attempt deadline less the resolution
    /// reserve. Nil when there is no reserve or that window would not outlast the shared batch, in which case
    /// the remembered add-on stays in the batch with `stickyAddonRequestTimeout`.
    static func wantedAddonWindow(batch: TimeInterval, untilDeadline: TimeInterval,
                                  reserve: TimeInterval?) -> TimeInterval? {
        guard let reserve else { return nil }
        let window = untilDeadline - reserve
        return window > batch ? window : nil
    }

    static func requestTimeout(addon: String, wantedAddon: String?) -> TimeInterval {
        let isWanted = wantedAddon.map {
            !$0.isEmpty && addon.caseInsensitiveCompare($0) == .orderedSame
        } ?? false
        return isWanted ? stickyAddonRequestTimeout : addonRequestTimeout
    }
}

/// The engine and the player watchdog can both offer an accepted playhead.
/// Bound repeated catalogue/ownership checks without delaying a jump into a
/// new window. This clock never grants work or consumes the retry budget.
@MainActor
final class NextEpisodePreparationClock {
    enum Block: String { case committed, offline, suppressed, inventory, registry, release, successor, provider, ownership, timeout, selection, buffer }
    private var generation: Int?
    private var nextPoll: TimeInterval = 0
    private var window = 0
    private var logged = Set<Block>()

    private func resetIfNeeded(_ value: Int) {
        guard value != generation else { return }
        generation = value
        nextPoll = 0
        window = 0
        logged.removeAll()
    }

    func claim(generation: Int, position: Double, duration: Double, now: TimeInterval) -> Bool {
        guard position.isFinite, duration.isFinite, now.isFinite, position >= 0 else { return false }
        resetIfNeeded(generation)
        let media = NextEpisodePreparationBudget.inVideoWindow(position: position, duration: duration)
        let credits = duration > 0 ? duration - position <= 100 : position >= 300
        let stage = credits ? 2 : (media ? 1 : 0)
        guard stage != window || now >= nextPoll else { return false }
        window = stage
        nextPoll = now + 2
        return true
    }

    func first(_ block: Block, generation: Int) -> Bool {
        resetIfNeeded(generation)
        return logged.insert(block).inserted
    }
}
