import Foundation

/// The old controller can disappear before its replacement is constructed. Carry the exact
/// handoff context, but read Play/Pause at construction/admission so input during teardown wins.
struct AppleEngineSurfaceTransfer<Owner: Equatable, Context: Equatable> {
    let retiringOwner: Owner
    let context: Context

    func startsPaused(requestedPause: Bool, currentContext: Context, playbackExited: Bool) -> Bool {
        !playbackExited && requestedPause && context == currentContext
    }

    func accepts(observedOwner: Owner, activeOwner: Owner?, currentContext: Context) -> Bool {
        observedOwner != retiringOwner && observedOwner == activeOwner && context == currentContext
    }
}

/// Direct starts and asynchronously attached remuxes have distinct, bounded startup phases.
/// Keep polling the current mount so a healthy late attach cannot be demoted by a one-shot sample.
enum AppleAVStartWatchdogPolicy {
    static let remoteAttachSchedulingMarginSeconds: Double = 3
    static let nativePreflightTimeoutSeconds: Double = 10

    /// Native DV metadata is preparation, not decoding. Only the engine's successful exact-item attach
    /// moves this state forward; a timeout uses the existing no-criteria fail-soft attach, never guessed HDR.
    struct NativePreflightState {
        enum Phase: Equatable {
            case notRequired
            case preparing(generation: UInt64)
            case attached(generation: UInt64, uptime: Double)
            case retired
        }

        private(set) var phase: Phase = .notRequired

        mutating func begin(generation: UInt64) { phase = .preparing(generation: generation) }
        func isPreparing(generation: UInt64) -> Bool { phase == .preparing(generation: generation) }

        mutating func didAttach(generation: UInt64, uptime: Double) {
            guard isPreparing(generation: generation) else { return }
            phase = .attached(generation: generation, uptime: uptime)
        }

        mutating func retire() { phase = .retired }

        func currentPhase(generation: UInt64, terminal: Bool) -> Phase {
            guard !terminal else { return .retired }
            switch phase {
            case .preparing(let owner), .attached(let owner, _):
                return owner == generation ? phase : .retired
            case .notRequired, .retired:
                return phase
            }
        }
    }

    /// Charge only active time after the real attach. The first sample can straddle a viewer pause, for
    /// which the UI clock deliberately retains no history. Subtracting the entire pre-attach interval is
    /// conservative in that one sample: it may undercharge, but can never bill metadata or paused time as
    /// decoding. Normal 250ms polling is exact; subsequent samples cannot reset the accumulated budget.
    struct NativeDecodeClock {
        private var previousUptime: Double
        private var previousActiveTime: Double
        private var accumulated = 0.0

        init(uptime: Double, activeTime: Double) {
            previousUptime = uptime
            previousActiveTime = activeTime
        }

        mutating func elapsed(
            phase: NativePreflightState.Phase,
            uptime: Double,
            activeTime: Double
        ) -> Double? {
            defer {
                previousUptime = uptime
                previousActiveTime = activeTime
            }
            guard case .attached(_, let attachedAt) = phase else { return nil }
            let activeDelta = max(0, activeTime - previousActiveTime)
            let beforeAttach = max(0, attachedAt - previousUptime)
            accumulated += max(0, activeDelta - beforeAttach)
            return accumulated
        }
    }

    enum AwaitingMountDecision: Equatable {
        case cancel
        case keepWaiting
        case monitorRemux
        case demote
    }

    static func awaitingMountDecision(
        elapsed: Double,
        ownerCurrent: Bool,
        remuxMounted: Bool,
        remuxExpected: Bool,
        directTimeout: Double,
        remuxAttachTimeout: Double,
        nativePhase: NativePreflightState.Phase = .notRequired,
        nativeDecodeElapsed: Double? = nil
    ) -> AwaitingMountDecision {
        guard ownerCurrent else { return .cancel }
        if nativePhase == .retired { return .cancel }
        if remuxMounted { return .monitorRemux }
        switch nativePhase {
        case .preparing:
            // The independent engine deadline bounds preparation even if asset.load ignores cancellation.
            return .keepWaiting
        case .attached:
            return (nativeDecodeElapsed ?? 0) < directTimeout ? .keepWaiting : .demote
        case .notRequired, .retired:
            break
        }
        if elapsed < directTimeout { return .keepWaiting }
        if remuxExpected, elapsed < remuxAttachTimeout { return .keepWaiting }
        return .demote
    }

    static func remoteAttachTimeout(
        controlResourceTimeout: Double,
        signallingTimeout: Double
    ) -> Double {
        max(0, controlResourceTimeout) + max(0, signallingTimeout)
            + remoteAttachSchedulingMarginSeconds
    }
}

/// Startup and recovery rules shared by every Apple player surface. A timer belongs to the source
/// that armed it, and AVPlayer can prove its first rendered frame while its media clock is still zero.
enum ApplePlaybackStartPolicy {
    struct AVPlayerEvidence: Equatable {
        let requiresVideoFrame: Bool
        let renderedVideoFrame: Bool
        let settledNativeClockAdvanced: Bool
        var positionSettled = true
        var outputObscured = false
    }

    /// Native audio-only/HLS playback may never expose video tracks or a player-layer frame. Preserve that
    /// route with observed native-clock advancement, never an initial resume position or a seek target.
    /// Known video routes (DV and remux) still require the exact item's existing picture receipt.
    struct NativeClockProgress: Equatable {
        private var generation: UInt64?
        private var previousPosition: Double?
        private var advanced = false
        private var pendingSeekRequest: UInt64?

        mutating func reset(generation: UInt64?) {
            self.generation = generation
            previousPosition = nil
            advanced = false
            pendingSeekRequest = nil
        }

        mutating func beginSeek(generation: UInt64, requestID: UInt64) {
            guard self.generation == generation else { return }
            previousPosition = nil
            advanced = false
            pendingSeekRequest = requestID
        }

        mutating func finishSeek(generation: UInt64, requestID: UInt64) {
            guard self.generation == generation, pendingSeekRequest == requestID else { return }
            pendingSeekRequest = nil
            previousPosition = nil
        }

        func isSeekPending(generation: UInt64) -> Bool {
            self.generation == generation && pendingSeekRequest != nil
        }

        mutating func observe(generation: UInt64, playerSeconds: Double,
                              transportRunning: Bool, positionSettled: Bool) {
            guard self.generation == generation else { return }
            guard pendingSeekRequest == nil, playerSeconds.isFinite, playerSeconds >= 0,
                  transportRunning, positionSettled else {
                previousPosition = nil
                return
            }
            if let previousPosition, playerSeconds > previousPosition { advanced = true }
            previousPosition = playerSeconds
        }

        func hasAdvanced(generation: UInt64) -> Bool {
            self.generation == generation && advanced
        }
    }

    static func hasStarted(positionSeconds: Double, positionSettled: Bool = true,
                           avPlayerEvidence: AVPlayerEvidence? = nil) -> Bool {
        guard positionSeconds.isFinite, positionSeconds >= 0, positionSettled else { return false }
        guard let avPlayerEvidence else { return positionSeconds > 0 }
        guard avPlayerEvidence.positionSettled, !avPlayerEvidence.outputObscured else { return false }
        return avPlayerEvidence.renderedVideoFrame
            || (!avPlayerEvidence.requiresVideoFrame && avPlayerEvidence.settledNativeClockAdvanced)
    }

    static func shouldIgnoreIssuedAdvanceTick(
        positionSeconds: Double,
        positionSettled: Bool = true,
        avPlayerEvidence: AVPlayerEvidence? = nil
    ) -> Bool {
        !hasStarted(positionSeconds: positionSeconds, positionSettled: positionSettled,
                    avPlayerEvidence: avPlayerEvidence)
    }

    static func genericLoadTimeoutDefersToRemuxWatchdog(
        avPlayerActive: Bool,
        remuxPendingOrMounted: Bool
    ) -> Bool {
        avPlayerActive && remuxPendingOrMounted
    }

    static func loadTimeoutOwnerIsCurrent<Token: Equatable>(
        capturedEpisodeGeneration: Int,
        currentEpisodeGeneration: Int,
        capturedSourceGeneration: Int,
        currentSourceGeneration: Int,
        capturedResumeGeneration: Int,
        currentResumeGeneration: Int,
        capturedLoadToken: Token?,
        currentLoadToken: Token?
    ) -> Bool {
        let loadOwnerCurrent = capturedLoadToken == nil || capturedLoadToken == currentLoadToken
        return capturedEpisodeGeneration == currentEpisodeGeneration
            && capturedSourceGeneration == currentSourceGeneration
            && capturedResumeGeneration == currentResumeGeneration
            && loadOwnerCurrent
    }
}

/// Track inventories arrive in stages. Keep explicit choices pending until their own media type
/// can act, rather than converting an early empty subtitle inventory into a permanent Off choice.
enum AppleTrackRecoveryPolicy {
    /// An explicit mix is scoped to this series and presentation. Give the new episode's
    /// existing language gate first say, and only supply a mix that the new inventory proves.
    struct EpisodeMix {
        private let series: String
        private let choice: PlayerRecoveryAudioChoice

        init?(series: String?, track: MPVTrack) {
            guard let series, !series.isEmpty, track.isSelectable else { return nil }
            self.series = series
            choice = .init(language: track.lang, title: track.title)
        }

        func matchingChoice(series: String, desired: String, tracks: [MPVTrack]) -> PlayerRecoveryAudioChoice? {
            guard self.series == series,
                  PlayerRecoveryAudioChoice.identity(desired) == PlayerRecoveryAudioChoice.identity(choice.language),
                  case .reapply = AppleTrackRecoveryPolicy.audioAction(choice: choice, tracks: tracks, automaticID: nil)
            else { return nil }
            return choice
        }
    }

    enum AudioAction: Equatable {
        case retain
        case reapply(Int)
        case automatic(Int)
    }

    enum SubtitleAction: Equatable {
        case retain
        case selectEmbedded(Int)
        case applyImmediately
        case automatic
    }

    static func audioAction(
        choice: PlayerRecoveryAudioChoice,
        tracks: [MPVTrack],
        automaticID: Int?
    ) -> AudioAction {
        let candidates = tracks.map {
            PlayerRecoveryAudioChoice.Candidate(
                id: $0.id, language: $0.lang, title: $0.title, selectable: $0.isSelectable)
        }
        guard candidates.contains(where: \.selectable) else { return .retain }
        if let id = PlayerRecoveryAudioChoice.matchingID(for: choice, in: candidates) {
            return .reapply(id)
        }
        return choice.fallbackID(automaticID, in: candidates).map(AudioAction.automatic) ?? .retain
    }

    /// The selection callback and the first-frame gate may arrive in either
    /// order. AVKit can publish the prior selection even after accepting a new
    /// one. Protect the exact issued row from the other automatic pass without
    /// claiming that AVKit has confirmed it, or resending it on each callback.
    struct IssuedAudio<Owner: Equatable> {
        private let owner: Owner
        private let row: MPVTrack

        init?(owner: Owner?, track: MPVTrack?) {
            guard let owner, let track, track.isSelectable else { return nil }
            self.owner = owner
            row = track
        }

        func belongs(to owner: Owner?) -> Bool { owner == self.owner }

        func currentID(owner: Owner?, tracks: [MPVTrack]) -> Int? {
            guard owner == self.owner, tracks.contains(where: {
                $0.isSelectable && $0.id == row.id && $0.lang == row.lang && $0.title == row.title
            }) else { return nil }
            return row.id
        }
    }

    struct AdmissionAudioAction: Equatable {
        var id: Int?
        var restoredID: Int?
        var waitingForMix = false
        var otherMain = false
    }

    /// The first-frame callback must not replace a restored mix with row zero.
    /// An unresolved manual choice uses the inventory's existing grace period
    /// rather than admitting a different language or guessing between dubs.
    static func admissionAudio(
        desired: String, tracks: [MPVTrack], pending: PlayerRecoveryAudioChoice?, issuedID: Int? = nil,
        allowOtherMain: Bool = false, mixWaitElapsed: Bool = false
    ) -> AdmissionAudioAction {
        let language = PlayerRecoveryAudioChoice.identity(desired)
        guard !language.isEmpty else { return .init() }
        let matches = tracks.filter { $0.isSelectable && PlayerRecoveryAudioChoice.identity($0.lang) == language }
        if matches.isEmpty {
            guard allowOtherMain else { return .init() }
            var main = tracks.filter { $0.type == "audio" && $0.isSelectable && $0.id >= 0 &&
                !PlayerRecoveryAudioChoice.requiresTitle($0.title) }
            // After a player change the saved mix may be the alternate audio
            // that was actually playing on this admitted file.
            if let pending {
                guard !PlayerRecoveryAudioChoice.requiresTitle(pending.title) else { return .init() }
                let saved = PlayerRecoveryAudioChoice.identity(pending.language)
                main = main.filter { PlayerRecoveryAudioChoice.identity($0.lang) == saved }
                if case let .reapply(id) = audioAction(choice: pending, tracks: main, automaticID: nil) {
                    main = main.filter { $0.id == id }
                }
            } else if let issuedID {
                main = main.filter { $0.id == issuedID }
            }
            guard let track = main.first(where: \.selected) ?? main.first else { return .init() }
            let settled = track.selected && tracks.filter(\.selected).count == 1
            return .init(id: settled ? nil : track.id, restoredID: pending == nil ? nil : track.id,
                         otherMain: true)
        }
        if let pending {
            if case let .reapply(id) = audioAction(choice: pending, tracks: matches, automaticID: nil) {
                let selected = matches.contains { $0.id == id && $0.selected }
                return .init(id: selected ? nil : id, restoredID: id)
            }
            // A second ordinary mix does not mean the requested language is missing.
            // Identically labelled mixes are interchangeable. Give distinct dubs
            // time to resolve, but never substitute an ordinary mix for commentary.
            guard PlayerRecoveryAudioChoice.identity(pending.language) == language,
                  !PlayerRecoveryAudioChoice.requiresTitle(pending.title) else { return .init(waitingForMix: true) }
            let ordinary = matches.filter {
                $0.type == "audio" && $0.id >= 0 && !PlayerRecoveryAudioChoice.requiresTitle($0.title)
            }
            let equivalent = ordinary.filter {
                $0.title.caseInsensitiveCompare(pending.title) == .orderedSame &&
                    TrackLanguage($0.lang)?.code == TrackLanguage(pending.language)?.code
            }
            let pool = equivalent.isEmpty && mixWaitElapsed ? ordinary : equivalent
            guard let track = pool.first(where: \.selected) ?? pool.first else { return .init(waitingForMix: true) }
            return .init(id: track.selected ? nil : track.id, restoredID: track.id)
        }
        guard !matches.contains(where: { $0.selected || $0.id == issuedID }) else { return .init() }
        return .init(id: (matches.first { !PlayerRecoveryAudioChoice.requiresTitle($0.title) } ?? matches.first)?.id)
    }

    static func subtitleAction(
        choice: SubtitleChoice,
        tracks: [MPVTrack],
        pooledChoiceAvailable: Bool,
        playbackStarted: Bool = false
    ) -> SubtitleAction {
        switch choice {
        case .off, .external:
            return .applyImmediately
        case .pooled:
            return pooledChoiceAvailable ? .applyImmediately : .retain
        case let .embedded(lang, title), let .label(lang, title):
            let language = TrackLanguage.resolve(lang, title: title)?.code ?? lang.lowercased()
            let matches = tracks.filter {
                $0.type == "sub" && $0.isSelectable && !$0.isAddedSubtitle && $0.id >= 0 &&
                    (TrackLanguage.resolve($0.lang, title: $0.title)?.code ?? $0.lang.lowercased()) == language
            }
            let exact = matches.first { $0.title.caseInsensitiveCompare(title) == .orderedSame }
            if case .label = choice {
                // Never infer a language from the first unlabelled row. Split inventories may publish
                // audio first, so give the actual subtitle inventory a chance before releasing Auto.
                let untagged = ["", "und", "unknown"].contains(language)
                if let match = untagged ? (title.isEmpty ? nil : exact) : (exact ?? matches.first) {
                    return .selectEmbedded(match.id)
                }
                return tracks.isEmpty && !playbackStarted ? .retain : .automatic
            }
            return (exact ?? matches.first).map { .selectEmbedded($0.id) } ?? .retain
        }
    }
}
