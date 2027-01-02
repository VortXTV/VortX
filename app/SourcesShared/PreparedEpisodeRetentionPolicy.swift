import Foundation

/// Pure identity policy for retaining a prepared next episode across the player transition.
/// The value itself remains view-owned; this policy makes the generation and target fences testable.
enum PreparedEpisodeRetentionPolicy {
    static func ownsCompletion(
        capturedGeneration: Int,
        currentGeneration: Int,
        capturedOriginEpisodeID: String?,
        currentOriginEpisodeID: String?,
        canceled: Bool
    ) -> Bool {
        !canceled
            && capturedGeneration == currentGeneration
            && capturedOriginEpisodeID == currentOriginEpisodeID
    }

    static func admitsPreparedValue(
        requestedEpisodeID: String,
        returnedEpisodeID: String?
    ) -> Bool {
        requestedEpisodeID == returnedEpisodeID
    }

    static func consumes(requestedEpisodeID: String, preparedEpisodeID: String?) -> Bool {
        requestedEpisodeID == preparedEpisodeID
    }

    /// The exact CoreBridge stream identity that must be advanced before admitting a retained source.
    /// A mismatched value produces no target, so failover can never remain scoped to the outgoing episode.
    static func sourceIdentityTarget(
        requestedEpisodeID: String,
        preparedEpisodeID: String?
    ) -> String? {
        consumes(requestedEpisodeID: requestedEpisodeID, preparedEpisodeID: preparedEpisodeID)
            ? requestedEpisodeID : nil
    }

    /// A second request for the exact issued, still-live pending episode is a reentry, not a superseding
    /// transition. It must leave the retained slot untouched instead of consuming it into work that no-ops.
    static func isPendingReentry(
        requestedEpisodeID: String,
        pendingEpisodeID: String?,
        pendingIssued: Bool,
        pendingTerminal: Bool,
        activeLoadMatches: Bool
    ) -> Bool {
        requestedEpisodeID == pendingEpisodeID
            && pendingIssued
            && !pendingTerminal
            && activeLoadMatches
    }

    /// A refresh re-warms the value the viewer will advance into; it may renew that source's link and
    /// transport but never change the source. A refreshed value naming any other source is refused, so a
    /// refresh can never trade a debrid, usenet or direct link for a raw P2P torrent, or one release for
    /// another (2026-12-12: a 75 percent refresh replaced a ready debrid link with a raw torrent that
    /// decoded at 640x480).
    static func admitsRefreshReplacement(
        retained: PreparedSourceIdentity,
        refreshed: PreparedSourceIdentity
    ) -> Bool {
        retained == refreshed
    }
}

/// The source a prepared next-episode value streams from, independent of the link minted for it. A raw
/// torrent is its info hash and file; a debrid-resolved torrent is its service, info hash and file; every
/// other value (a direct or debrid add-on link, a usenet NZB, a media server) is the add-on row's own
/// locator, falling back to the playback URL. A debrid-resolved torrent and the same hash streamed raw are
/// different sources.
struct PreparedSourceIdentity: Equatable, Sendable {
    enum FileSelector: Equatable, Sendable {
        case index(Int)
        case providerFile(Int)
        case unspecified
    }

    enum Kind: Equatable, Sendable {
        case rawTorrent(infoHash: String, fileIdx: Int?)
        case debrid(service: String, infoHash: String, file: FileSelector)
        case link(String)
    }

    let kind: Kind

    /// `sourceURL` is the add-on row's own locator (its `url`, else its first NZB link); `playbackURL` is the
    /// link the value plays. A usenet reference carries no info hash, so it is keyed by its NZB link.
    init(
        sourceURL: String?,
        infoHash: String?,
        fileIdx: Int?,
        debridService: String? = nil,
        debridInfoHash: String? = nil,
        debridFileIdx: Int? = nil,
        debridFileId: Int? = nil,
        playbackURL: String
    ) {
        if let debridService, let debridInfoHash, !debridInfoHash.isEmpty {
            let file: FileSelector
            if let debridFileIdx {
                file = .index(debridFileIdx)
            } else if let debridFileId {
                file = .providerFile(debridFileId)
            } else {
                file = .unspecified
            }
            kind = .debrid(service: debridService, infoHash: debridInfoHash.lowercased(), file: file)
        } else if debridService == nil, sourceURL == nil, let infoHash, !infoHash.isEmpty {
            kind = .rawTorrent(infoHash: infoHash.lowercased(), fileIdx: fileIdx)
        } else {
            kind = .link(sourceURL ?? playbackURL)
        }
    }
}

/// Outcome rules for re-warming a retained next-episode value in place.
enum PreparedEpisodeRewarmPolicy {
    /// What one refused warm of a retained link says about that link.
    enum Verdict: Equatable, Sendable {
        /// 404 or 410: the link is gone. The value is dropped and the advance resolves cold.
        case dead
        /// 403: dead only when a second probe answers 403 again. One refusal can be a busy edge or a rate
        /// limit that answers 403.
        case deadIfConfirmed
        /// 408, 425, 429 or any 5xx: the server is busy or failing, not the link. The value is kept and
        /// warmed once more after a backoff (2026-12-13: one 429 or 503 on the 75 percent rewarm dropped the
        /// prepared episode, blocked further preparation, and the advance resolved cold).
        case transient
        /// No status (a timeout, a cancellation, a transport error) or any other status, a server that
        /// ignored the range (200) included: proves nothing, and the value is kept.
        case inconclusive
    }

    static func verdict(statusCode: Int?) -> Verdict {
        guard let statusCode else { return .inconclusive }
        switch statusCode {
        case 404, 410: return .dead
        case 403: return .deadIfConfirmed
        case 408, 425, 429, 500...599: return .transient
        default: return .inconclusive
        }
    }

    /// What the player does after one refused warm of a retained value.
    enum Refusal: Equatable, Sendable {
        /// Drop the value; no further preparation runs for the target.
        case deadLink
        /// Keep the value and warm it once more at `at` (policy clock).
        case retryScheduled(at: TimeInterval)
        /// Keep the value; nothing else runs.
        case kept
    }

    /// The one retry a target gets after a refused warm of its retained value. A transient status and a first
    /// 403 share it, so a link is never probed more than twice for one target.
    struct RetryBudget: Equatable, Sendable {
        /// Backoff before the retry: long enough for a rate limit or a restarting server, short enough to land
        /// well inside the last three minutes the rewarm window covers.
        static let delay: TimeInterval = 20

        private(set) var retryAt: TimeInterval?
        private(set) var retryConfirmsForbidden = false
        private(set) var spent = false

        /// `confirmingForbidden` says the refused warm was itself the second probe of an earlier 403.
        mutating func refused(statusCode: Int?, confirmingForbidden: Bool, now: TimeInterval) -> Refusal {
            switch PreparedEpisodeRewarmPolicy.verdict(statusCode: statusCode) {
            case .dead:
                return .deadLink
            case .deadIfConfirmed:
                return confirmingForbidden ? .deadLink : scheduleRetry(confirmsForbidden: true, now: now)
            case .transient:
                return scheduleRetry(confirmsForbidden: false, now: now)
            case .inconclusive:
                return .kept
            }
        }

        /// Consumes a retry that is due: true when it is the 403 confirmation, nil when none is due.
        mutating func takeDueRetry(now: TimeInterval) -> Bool? {
            guard let retryAt, now >= retryAt else { return nil }
            self.retryAt = nil
            return retryConfirmsForbidden
        }

        /// The retained value died or was replaced: nothing stays scheduled.
        mutating func cancel() {
            retryAt = nil
            retryConfirmsForbidden = false
        }

        private mutating func scheduleRetry(confirmsForbidden: Bool, now: TimeInterval) -> Refusal {
            guard !spent else { return .kept }
            spent = true
            retryAt = now + Self.delay
            retryConfirmsForbidden = confirmsForbidden
            return .retryScheduled(at: now + Self.delay)
        }
    }
}

/// Bounded retry state for the retained next-episode preparation on iOS and macOS. The player calls
/// `evaluate` on every accepted playback tick, but one active attempt, two delayed retries, and one final
/// near-credits attempt are the only work it can admit for a target. A ready value may additionally be
/// re-warmed in place once in the transport re-warm window, once more inside the near-credits window when it
/// is a raw torrent, and, after it expires, a bounded number of times; a re-warm keeps the same source, the old
/// value stays ready while it runs, and only a successful one renews it.
struct PreparedEpisodeAttemptPolicy: Equatable {
    struct Attempt: Equatable {
        let targetEpisodeID: String
        let sequence: Int
        let nearCredits: Bool
        /// True for a re-warm or freshness refresh of a value that is already ready.
        let refreshesReadyValue: Bool
        let deadline: TimeInterval
        /// True for the second probe of a retained link that answered 403; a second 403 proves it dead.
        var confirmsForbidden = false

        func preparationRequest(
            protectedTorrentHash: String?,
            preparedRemuxGeneration: UInt64 = 0,
            resumeOnNext: Bool = false,
            prepareLocalAVPlayerRemux: Bool = false,
            retainedTorrentLease: PreparedTorrentEngineLease? = nil
        ) -> NextEpisodePreparationRequest {
            NextEpisodePreparationRequest(
                episodeID: targetEpisodeID,
                attemptSequence: sequence,
                deadline: deadline,
                nearCredits: nearCredits,
                protectedTorrentHash: protectedTorrentHash,
                preparedRemuxGeneration: preparedRemuxGeneration,
                resumeOnNext: resumeOnNext,
                prepareLocalAVPlayerRemux: prepareLocalAVPlayerRemux,
                retainedTorrentLease: refreshesReadyValue ? retainedTorrentLease : nil
            )
        }
    }

    enum Completion: Equatable {
        case ready
        case retryScheduled
        case exhausted
        case stale
        /// A re-warm or refresh failed; the previously ready value is still the retained value.
        case keptPrevious
    }

    static let maxRegularAttempts = 3
    static let retryDelays: [TimeInterval] = [20, 60]
    /// Same gate as the tvOS `NextEpisodePreloadPolicy`: forty percent, or ninety seconds when durationless.
    static let halfwayFraction = 0.4
    static let durationlessStartSeconds = 90.0
    static let nearCreditsRemainingSeconds = 100.0
    static let durationlessNearCreditsSeconds = 300.0
    /// A value that became ready this recently is already fresh for the re-warm window.
    static let transportRewarmMinimumAge: TimeInterval = 120
    /// A retained HTTP link is refreshed once in this many final seconds, so the final URL the advance may
    /// hand to the player (`PreparedTransportPolicy`) is minutes old, well inside its ten minute limit.
    static let transportRefreshRemainingSeconds = 150.0
    /// A prepared value older than this is never consumed; the player refreshes it or falls back.
    static let preparedValueMaxAge: TimeInterval = 30 * 60
    static let refreshRetryDelay: TimeInterval = 120
    static let maxRefreshFailures = 2
    /// Backoff before the one retry of a rewarm that a busy server refused.
    static let rewarmRetryDelay = PreparedEpisodeRewarmPolicy.RetryBudget.delay

    private(set) var targetEpisodeID: String?
    private(set) var activeAttempt: Attempt?
    private(set) var regularAttempts = 0
    private(set) var nearCreditsAttempted = false
    private var renewedSignedLink = false
    private(set) var nextRetryAt: TimeInterval?
    private(set) var ready = false
    /// Policy-clock time the retained value became ready (uptime, the same clock as `now`).
    private(set) var readyAt: TimeInterval?
    private(set) var transportRewarmSettled = false
    /// The near-credits keep warm of a retained raw torrent has run (or can no longer run) for this target.
    private(set) var torrentKeepWarmSettled = false
    /// The near-credits refresh of a retained HTTP link has run (or can no longer run) for this target.
    private(set) var transportRefreshSettled = false
    private(set) var refreshDue = false
    private(set) var refreshFailures = 0
    /// The one retry this target gets after a refused rewarm (a busy server, or a 403 to confirm).
    private(set) var rewarmRetry = PreparedEpisodeRewarmPolicy.RetryBudget()
    private var nextSequence = 0

    /// The retained value's URL cannot change again before the advance: it is ready for `targetEpisodeID`, no
    /// attempt runs or waits for a retry, no refresh is due, and the rewarm (and the near-credits refresh of a
    /// link this policy refreshes) has run or can no longer run. The libmpv prefetch handoff arms only then, so
    /// the URL it freezes is the one the advance opens.
    func isTransportSettled(targetEpisodeID: String, retainedRefreshesTransport: Bool) -> Bool {
        self.targetEpisodeID == targetEpisodeID && ready && activeAttempt == nil && rewarmRetry.retryAt == nil
            && !refreshDue && transportRewarmSettled && (!retainedRefreshesTransport || transportRefreshSettled)
    }

    static func isCommitted(position: Double, duration: Double) -> Bool {
        duration > 0
            ? position / duration >= halfwayFraction
                || NextEpisodePreparationBudget.inVideoWindow(position: position, duration: duration)
            : position >= durationlessStartSeconds
    }

    static func isNearCredits(position: Double, duration: Double) -> Bool {
        duration > 0
            ? duration - position <= nearCreditsRemainingSeconds
            : position >= durationlessNearCreditsSeconds
    }

    /// The last `transportRefreshRemainingSeconds`, or the five minute gate without a duration.
    static func isTransportRefreshWindow(position: Double, duration: Double) -> Bool {
        guard position.isFinite, duration.isFinite, position >= 0, duration >= 0 else { return false }
        return duration > 0
            ? duration - position <= transportRefreshRemainingSeconds
            : position >= durationlessNearCreditsSeconds
    }

    /// Mirrors `NextEpisodePreloadPolicy.isTransportWarmEligible`. No scheduling side effects.
    static func isTransportRewarmEligible(position: Double, duration: Double) -> Bool {
        NextEpisodePreparationBudget.inVideoWindow(position: position, duration: duration)
    }

    /// Wall-clock freshness for consuming a prepared value. Uptime stops while a Mac sleeps, so the age
    /// that decides whether a link may still be used is measured on the wall clock; a clock that moved
    /// backwards cannot prove anything and reads as stale.
    static func preparedValueIsFresh(preparedAt: Date?, now: Date) -> Bool {
        guard let preparedAt else { return false }
        let age = now.timeIntervalSince(preparedAt)
        return age >= 0 && age <= preparedValueMaxAge
    }

    // A signed link needs to survive both the countdown and the first uncached reads.
    static let initialReadMargin: TimeInterval = 120
    static let handoffMargin = initialReadMargin + 8

    /// Keep the existing age limit. Reserve time for the countdown and source admission as well as playback.
    static func needsNewSelection(preparedAt: Date?, now: Date, position: Double, duration: Double) -> Bool {
        guard NextEpisodePreparationBudget.inVideoWindow(position: position, duration: duration) else { return false }
        guard preparedValueIsFresh(preparedAt: preparedAt, now: now), let preparedAt else { return true }
        return now.timeIntervalSince(preparedAt) + (duration - position) + 15 >= preparedValueMaxAge
    }

    /// A fresh selection from the six-minute age check can itself have a shorter lifetime.
    static func needsSignedRenewal(preparedAt: Date?, now: Date, position: Double, duration: Double,
                                   sourceExpiry: @autoclosure () -> Date?) -> Bool {
        guard NextEpisodePreparationBudget.inVideoWindow(position: position, duration: duration),
              let preparedAt, let sourceExpiry = sourceExpiry() else { return false }
        let remaining = duration - position
        guard sourceExpiry.timeIntervalSince(now) <= remaining + handoffMargin else { return false }
        // Reserve the final attempt until a link of the observed lifetime can last through the
        // switch. For very short lifetimes leave the normal add-on lookup time before the end.
        let lifetime = sourceExpiry.timeIntervalSince(preparedAt)
        return remaining <= max(NextEpisodePreparationBudget.attemptTimeout, lifetime - handoffMargin)
    }

    static func shouldRearmAfterSourceSwitch(
        hasPendingAdvance: Bool,
        isEpisodePlayback: Bool,
        position: Double,
        duration: Double
    ) -> Bool {
        !hasPendingAdvance
            && isEpisodePlayback
            && isCommitted(position: position, duration: duration)
    }

    /// `advanceInFlightTo` names the episode an advance is loading. While any advance is in flight the
    /// player's current identity still names the outgoing episode, so the requested target is either the
    /// episode already loading or derived from stale inputs; neither may launch work or spend budget.
    /// `retainedIsRawTorrent` says the ready value streams from a raw P2P torrent, which earns it one keep
    /// warm inside the near-credits window. `retainedRefreshesTransport` says it is an HTTP link whose final
    /// URL the advance may open, which earns it one small refresh in the last 150 s.
    mutating func evaluate(
        targetEpisodeID requestedTarget: String,
        position: Double,
        duration: Double,
        now: TimeInterval,
        advanceInFlightTo: String? = nil,
        retainedIsRawTorrent: Bool = false,
        retainedRefreshesTransport: Bool = false,
        replaceForAdvance: Bool = false,
        renewSignedLink: Bool = false
    ) -> Attempt? {
        guard advanceInFlightTo == nil else { return nil }
        if targetEpisodeID != requestedTarget { reset(for: requestedTarget) }
        guard activeAttempt == nil,
              Self.isCommitted(position: position, duration: duration) else { return nil }
        let replaceAgedValue = replaceForAdvance && (!nearCreditsAttempted || refreshDue)
        let replaceSignedLink = renewSignedLink && !renewedSignedLink
        if ready && (replaceAgedValue || replaceSignedLink) &&
            NextEpisodePreparationBudget.inVideoWindow(position: position, duration: duration) {
            if replaceSignedLink { renewedSignedLink = true }
            // A fresh selection must pass all of the original release and owner checks. Re-warming
            // the old URL could produce usable bytes for a selection the advance is about to discard.
            retainedValueDied()
            return launch(target: requestedTarget, nearCredits: true, refresh: false, now: now)
        }
        if ready {
            return refreshAttemptIfDue(
                target: requestedTarget, position: position, duration: duration, now: now,
                retainedIsRawTorrent: retainedIsRawTorrent,
                retainedRefreshesTransport: retainedRefreshesTransport
            )
        }

        if regularAttempts < Self.maxRegularAttempts {
            if let nextRetryAt, now < nextRetryAt {
                // A late resume can leave less time than the ordinary backoff plus resolution.
                // Spend the one remaining credits attempt now and close the regular budget.
                guard !nearCreditsAttempted, duration > position, Self.isNearCredits(position: position, duration: duration),
                      duration - position <= nextRetryAt - now + NextEpisodePreparationBudget.minimumResolutionBudget
                else { return nil }
                regularAttempts = Self.maxRegularAttempts
                nearCreditsAttempted = true
                self.nextRetryAt = nil
                return launch(target: requestedTarget, nearCredits: true, refresh: false, now: now)
            }
            regularAttempts += 1
            self.nextRetryAt = nil
            return launch(target: requestedTarget, nearCredits: false, refresh: false, now: now)
        }

        guard !nearCreditsAttempted,
              Self.isNearCredits(position: position, duration: duration) else { return nil }
        nearCreditsAttempted = true
        return launch(target: requestedTarget, nearCredits: true, refresh: false, now: now)
    }

    /// The consumer found the ready value older than `preparedValueMaxAge`. The next evaluation re-resolves
    /// it (bounded by `maxRefreshFailures`); until then the consumer's own freshness check rejects it.
    mutating func preparedValueExpired() {
        guard ready else { return }
        refreshDue = true
    }

    /// A same-source re-warm proved the retained link dead. The value is dropped and no further attempt runs
    /// for this target, so the advance resolves cold instead of loading a dead link or re-selecting early.
    mutating func retainedValueDied() {
        activeAttempt = nil
        rewarmRetry.cancel()
        ready = false
        readyAt = nil
        refreshDue = false
        transportRewarmSettled = true
        torrentKeepWarmSettled = true
        transportRefreshSettled = true
        regularAttempts = Self.maxRegularAttempts
        nearCreditsAttempted = true
        nextRetryAt = nil
    }

    private mutating func refreshAttemptIfDue(
        target: String,
        position: Double,
        duration: Double,
        now: TimeInterval,
        retainedIsRawTorrent: Bool,
        retainedRefreshesTransport: Bool
    ) -> Attempt? {
        if let confirmsForbidden = rewarmRetry.takeDueRetry(now: now) {
            return launch(target: target, nearCredits: false, refresh: true, now: now,
                          confirmsForbidden: confirmsForbidden)
        }
        if let nextRetryAt, now < nextRetryAt { return nil }
        // A raw torrent's engine holds no demand once a warm read ends, so its peers idle until the advance
        // opens it. One same-source re-warm inside the near-credits window reads the head again and a bounded
        // tail (`nearCredits` tells the preparer), close enough to the advance to matter (2026-12-12: a
        // prepared torrent sat 24.6 s in open).
        let keepsTorrentWarm = retainedIsRawTorrent && !torrentKeepWarmSettled
            && Self.isNearCredits(position: position, duration: duration)
        // A retained HTTP link is refreshed once in the last 150 s (a small read, `nearCredits` tells the
        // preparer), so the final URL it resolves to is fresh when the advance opens it.
        let refreshesTransport = retainedRefreshesTransport && !transportRefreshSettled
            && Self.isTransportRefreshWindow(position: position, duration: duration)
        let readyMomentsAgo = readyAt.map { now - $0 < Self.transportRewarmMinimumAge } ?? false
        if !transportRewarmSettled, Self.isTransportRewarmEligible(position: position, duration: duration) {
            // The first in-window evaluation decides: a value that became ready moments ago is already the
            // fresh transport this window wants, so it is never resolved twice in a row.
            transportRewarmSettled = true
            if refreshesTransport { transportRefreshSettled = true }
            if readyMomentsAgo {
                return nil
            }
            // Reached first inside the credits (a seek), this one re-warm is also the keep warm or the refresh.
            if keepsTorrentWarm { torrentKeepWarmSettled = true }
            return launch(target: target, nearCredits: keepsTorrentWarm || refreshesTransport, refresh: true,
                          now: now)
        }
        if keepsTorrentWarm {
            torrentKeepWarmSettled = true
            return launch(target: target, nearCredits: true, refresh: true, now: now)
        }
        if refreshesTransport {
            // Its first in-window evaluation decides too: a link resolved moments ago is already fresh.
            transportRefreshSettled = true
            if readyMomentsAgo { return nil }
            return launch(target: target, nearCredits: true, refresh: true, now: now)
        }
        guard refreshDue, refreshFailures < Self.maxRefreshFailures else { return nil }
        return launch(target: target, nearCredits: false, refresh: true, now: now)
    }

    private mutating func launch(
        target: String,
        nearCredits: Bool,
        refresh: Bool,
        now: TimeInterval,
        confirmsForbidden: Bool = false
    ) -> Attempt {
        nextSequence += 1
        let attempt = Attempt(
            targetEpisodeID: target,
            sequence: nextSequence,
            nearCredits: nearCredits,
            refreshesReadyValue: refresh,
            deadline: now + NextEpisodePreparationBudget.attemptTimeout,
            confirmsForbidden: confirmsForbidden
        )
        activeAttempt = attempt
        return attempt
    }

    /// A completed rewarm of the ready value was refused with `statusCode`. A 404 or 410, or a 403 its second
    /// probe repeated, is a dead link (the caller drops the value with `retainedValueDied`). A busy server or a
    /// first 403 keeps the value and schedules this target's one retry; anything else keeps it as it is.
    mutating func rewarmRefused(_ attempt: Attempt, statusCode: Int?, now: TimeInterval) -> PreparedEpisodeRewarmPolicy.Refusal {
        guard attempt.refreshesReadyValue, targetEpisodeID == attempt.targetEpisodeID, ready else { return .kept }
        return rewarmRetry.refused(statusCode: statusCode, confirmingForbidden: attempt.confirmsForbidden, now: now)
    }

    mutating func complete(
        _ attempt: Attempt,
        succeeded: Bool,
        now: TimeInterval
    ) -> Completion {
        guard activeAttempt == attempt,
              targetEpisodeID == attempt.targetEpisodeID else { return .stale }
        activeAttempt = nil
        if attempt.refreshesReadyValue {
            if succeeded {
                readyAt = now
                refreshDue = false
                refreshFailures = 0
                nextRetryAt = nil
                return .ready
            }
            if refreshDue {
                refreshFailures += 1
                nextRetryAt = now + Self.refreshRetryDelay
            }
            return .keptPrevious
        }
        if succeeded {
            ready = true
            readyAt = now
            nextRetryAt = nil
            return .ready
        }
        if !attempt.nearCredits, regularAttempts < Self.maxRegularAttempts {
            let delayIndex = regularAttempts - 1
            nextRetryAt = now + Self.retryDelays[delayIndex]
            return .retryScheduled
        }
        nextRetryAt = nil
        return .exhausted
    }

    mutating func reset() {
        targetEpisodeID = nil
        activeAttempt = nil
        regularAttempts = 0
        nearCreditsAttempted = false
        renewedSignedLink = false
        nextRetryAt = nil
        ready = false
        readyAt = nil
        transportRewarmSettled = false
        torrentKeepWarmSettled = false
        transportRefreshSettled = false
        refreshDue = false
        refreshFailures = 0
        rewarmRetry = PreparedEpisodeRewarmPolicy.RetryBudget()
        nextSequence = 0
    }

    private mutating func reset(for target: String) {
        reset()
        targetEpisodeID = target
    }
}

/// Lifetime and readiness receipt for one tracker-bearing raw-torrent create issued during iOS/macOS
/// next-episode preparation. The view owns the network request; this lock-protected value owns exactly-once
/// cleanup and exact-target adoption across cancellation, replacement and player admission.
final class PreparedTorrentEngineLease: @unchecked Sendable {
    enum Disposition: Equatable {
        case active
        case adopted
        case abandoned
    }

    let request: NextEpisodePreparationRequest
    let hash: String
    private let lock = NSLock()
    private var disposition: Disposition = .active
    private var createSucceeded = false

    init(request: NextEpisodePreparationRequest, hash: String) {
        self.request = request
        self.hash = hash.lowercased()
    }

    @discardableResult
    func markCreateSucceeded() -> Bool {
        lock.withLock {
            guard disposition == .active, !createSucceeded else { return false }
            createSucceeded = true
            return true
        }
    }

    func canWarm(for candidate: NextEpisodePreparationRequest) -> Bool {
        lock.withLock {
            disposition == .active
                && createSucceeded
                && request == candidate
        }
    }

    func canAdmit(episodeID: String, attemptSequence: Int) -> Bool {
        lock.withLock {
            disposition == .active
                && createSucceeded
                && request.episodeID == episodeID
                && request.attemptSequence == attemptSequence
        }
    }

    @discardableResult
    func adopt(episodeID: String, attemptSequence: Int) -> Bool {
        lock.withLock {
            guard disposition == .active,
                  createSucceeded,
                  request.episodeID == episodeID,
                  request.attemptSequence == attemptSequence else { return false }
            disposition = .adopted
            return true
        }
    }

    /// Returns true exactly once. The caller uses that transition to issue at most one `/remove` request.
    @discardableResult
    func abandon() -> Bool {
        lock.withLock {
            guard disposition == .active else { return false }
            disposition = .abandoned
            return true
        }
    }

    /// True when retiring this lease must not remove its engine: the current episode plays from it (season
    /// pack), or this is a refresh lease on the engine the retained value streams from while that retained
    /// lease is still live (retained, or adopted by the advance that consumed it). Once the retained lease
    /// is abandoned (invalidated, or replaced by this lease) this lease is the engine's last owner.
    var protectsPlayingEngine: Bool {
        if request.protectedTorrentHash?.caseInsensitiveCompare(hash) == .orderedSame { return true }
        guard let retained = request.retainedTorrentLease,
              retained !== self,
              retained.hash == hash else { return false }
        return retained.currentDisposition != .abandoned
    }

    var currentDisposition: Disposition {
        lock.withLock { disposition }
    }
}

/// A lease is an ownership receipt, so two leases are the same only when they are the same receipt.
extension PreparedTorrentEngineLease: Equatable {
    static func == (lhs: PreparedTorrentEngineLease, rhs: PreparedTorrentEngineLease) -> Bool {
        lhs === rhs
    }
}

enum PreparedTorrentAdmissionPolicy {
    /// An accepted player command transfers practical ownership to normal playback even if the diagnostic
    /// lease transition unexpectedly fails. Removing the engine after acceptance would tear down live media.
    static func shouldRetireLease(playerCommandIssued: Bool, leaseAdopted: Bool) -> Bool {
        !playerCommandIssued && !leaseAdopted
    }

    /// A raw torrent whose tracker-aware preload lease was adopted already has the exact live engine. Calling
    /// the ordinary playback prime again would issue a duplicate `/create`; only a cold raw torrent needs it.
    static func shouldIssuePlaybackCreate(rawTorrent: Bool, leaseAdopted: Bool) -> Bool {
        rawTorrent && !leaseAdopted
    }

    /// The head a prepared raw torrent warms on iOS and macOS, and the longest that read may take.
    static let warmHeadBytes = 8 * 1_024 * 1_024
    static let warmHeadMaxSeconds: TimeInterval = 6

    /// The bounded end-of-file read of the near-credits keep warm.
    static let keepWarmTailBytes = 4 * 1_024 * 1_024

    /// The byte range the keep warm reads after re-reading the head: the last `tailBytes` of the file, never
    /// bytes the head already covered. nil when the size is unknown or the head covered the whole file.
    static func keepWarmTailRange(
        totalLength: Int?,
        headBytes: Int,
        tailBytes: Int = keepWarmTailBytes
    ) -> ClosedRange<Int>? {
        guard let totalLength, headBytes >= 0, tailBytes > 0, totalLength > headBytes else { return nil }
        return max(headBytes, totalLength - tailBytes)...(totalLength - 1)
    }

    /// tvOS: whether the prepared raw torrent whose head warm was admitted gets its one keep warm now, inside
    /// the same near-credits window as the iOS and macOS attempt policy.
    static func keepsWarmNow(
        warmedRawTorrent: Bool,
        alreadyKeptWarm: Bool,
        position: Double,
        duration: Double
    ) -> Bool {
        guard warmedRawTorrent, !alreadyKeptWarm,
              position.isFinite, duration.isFinite, position >= 0, duration >= 0 else { return false }
        return PreparedEpisodeAttemptPolicy.isNearCredits(position: position, duration: duration)
    }

    /// Whether a bounded head warm proves a raw torrent fast enough to keep as the prepared next episode. A
    /// swarm that delivers less than 8 MiB in 6 s, or a head that came back short of `requestedBytes`, would
    /// open slowly at the advance, so the value is not kept and the attempt fails into the normal retries
    /// (2026-12-12: an 8 MiB head took 14.3 s and the advance then sat 24.6 s in open). A larger head (tvOS
    /// reads 32 MiB) is held to the same rate. HTTP values (debrid, usenet, direct links) are never gated.
    static func admitsWarm(
        rawTorrent: Bool,
        bytes: Int,
        elapsed: TimeInterval,
        requestedBytes: Int = warmHeadBytes
    ) -> Bool {
        guard rawTorrent else { return true }
        guard requestedBytes > 0, bytes >= requestedBytes,
              elapsed.isFinite, elapsed >= 0 else { return false }
        return elapsed <= warmHeadMaxSeconds * Double(requestedBytes) / Double(warmHeadBytes)
    }
}
