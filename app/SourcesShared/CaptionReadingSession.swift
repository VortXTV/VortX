import Combine
import Foundation

/// Everything except explicitly saved words lives only for this physical player and
/// title. A retry can reuse a logical load token, so also keep its original lifetime.
@MainActor final class CaptionReadingSession: Identifiable {
    struct Scope: Equatable {
        let viewer: PlaybackMutationTarget
        let session: String
        let source: Int
        var episode: Int
        let video: String?
        let engine: ObjectIdentifier
        let load: PlayerLoadToken
    }

    let id = UUID()
    let playback: CaptionReadingPlayback
    private var maskUpdates: AnyCancellable?
    private var language = ""
    let scope: Scope
    let permitsUse: @Sendable () -> Bool
    private weak var player: (any PlayerEngine)?
    private var lastClock: Double?
    private var retired = false
    private let glossary: CaptionGlossary

    static func eligible(_ viewer: PlaybackMutationTarget) -> Bool {
        let profiles = ProfileStore.shared
        guard case .native(let binding?) = viewer,
              profiles.activeID == binding.profileID, profiles.active?.id == binding.profileID,
              profiles.active?.isKids == false, !ProfileStore.activeIsKids(),
              !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil else { return false }
        return viewer.stillOwnsCurrentContext(core: .shared) && RecommendationFeedback.shared.readingKey(for: viewer) != nil
    }

    init?(scope: Scope, player: any PlayerEngine, mask: @escaping @MainActor (String) -> String = { $0 }) {
        guard ObjectIdentifier(player) == scope.engine, player.activeLoadToken == scope.load,
              case .native(let binding?) = scope.viewer, Self.eligible(scope.viewer),
              let key = RecommendationFeedback.shared.readingKey(for: scope.viewer),
              let epoch = LegacyWatchOwnership.captureApplicationEpoch(),
              let access = CoreBridge.shared.captureNativePlaybackReadCapability(scope.viewer),
              let lifetime = player.captureSubtitleContributionLoad(for: scope.load) else { return nil }
        let sync = VortXSyncManager.shared
        let owner: String
        switch binding.credential.scope {
        case .account(let account):
            owner = account.uuidString.lowercased()
            guard sync.isSignedIn, sync.account?.id == owner else { return nil }
        case .signedOutDevice:
            guard !sync.isSignedIn, sync.account == nil else { return nil }
            owner = DevicePlaybackMemory.signedOutOwner
        }
        playback = CaptionReadingPlayback(mask: mask)
        self.scope = scope
        self.player = player
        permitsUse = { lifetime.isCurrent && LegacyWatchOwnership.applicationEpochIsCurrent(epoch) && access.isCurrent() }
        glossary = CaptionGlossary(key: key, owner: owner)
    }

    /// Use the incoming value directly. Published emits before the producer's
    /// stored property changes, including during a paused review.
    func observeMask<Value: Equatable>(_ values: Published<Value>.Publisher,
                                       display: @escaping @MainActor (Value, String) -> String) {
        maskUpdates = values.removeDuplicates().sink { [weak self] value in
            guard let self, !retired else { return }
            playback.updateMask { display(value, $0) }
            refresh(language: language)
        }
    }

    private var inline: Bool {
        if let av = player as? AVPlayerEngineController {
            return !av.player.isExternalPlaybackActive && !av.isPictureInPictureActive && !av.isPictureInPictureTransitioning
        }
        #if (os(iOS) || os(tvOS)) && VORTX_AETHER_ENGINE
        if let bridge = player as? AetherEngineController {
            return !bridge.pictureInPicture.isPictureInPictureActive && !bridge.pictureInPicture.isPictureInPictureTransitioning
        }
        #endif
        return true
    }

    func matches(_ candidate: Scope?) -> Bool {
        !retired && inline && candidate == scope && player?.activeLoadToken == scope.load &&
            permitsUse() && scope.viewer.stillOwnsCurrentContext(core: .shared) &&
            RecommendationFeedback.shared.readingKey(for: scope.viewer) == glossary.key
    }

    var reviewText: String? {
        guard matches(scope) else { return nil }
        return visibleText()
    }

    func permits(_ word: CaptionReading.Word) -> Bool {
        playback.mask(word.han) == word.han && playback.mask(word.pinyin) == word.pinyin
    }

    private func visibleText() -> String? {
        guard let text = primaryText(), text.utf8.count <= 2048 else { return nil }
        return playback.mask(text)
    }

    private func primaryText() -> String? {
        if let mpv = player as? MPVMetalViewController { return mpv.readingCaptionText }
        if let av = player as? AVPlayerEngineController { return av.readingCaptionText }
        #if VORTX_AETHER_ENGINE
        if let bridge = player as? AetherEngineController { return bridge.subtitleOverlay.readingCaptionText }
        #endif
        return nil
    }

    var nativeSecond: Bool { (player?.secondarySubtitleID ?? -1) >= 0 }

    /// Called on accepted, coalesced position events, never from a display link.
    func sample(clock: Double, language: String) {
        guard playback.enabled || playback.hasCompanion, clock.isFinite, clock >= 0 else { return }
        if let lastClock, clock >= lastClock, clock - lastClock < 0.08 { return }
        lastClock = clock
        self.language = language
        guard matches(scope) else { retire(); return }
        playback.refresh(clock: clock, language: language, hasNativeSecond: nativeSecond, read: visibleText)
    }

    func refresh(language: String) {
        lastClock = nil
        guard let player else { return }
        sample(clock: player.playbackPositionSeconds, language: language)
    }

    var savedWords: [CaptionReading.Word]? { matches(scope) ? glossary.words()?.filter { permits($0) } : nil }

    func save(_ word: CaptionReading.Word, saved: Bool) -> [CaptionReading.Word]? {
        guard matches(scope) else { return nil }
        guard permits(word) else { return nil }
        var result: [CaptionReading.Word]?
        VortXSyncManager.suppressHousekeeping { [glossary] in
            result = glossary.set(word, saved: saved)
        }
        return result?.filter { permits($0) }
    }

    func retire() {
        guard !retired else { return }
        retired = true
        maskUpdates = nil
        playback.retire()
        player = nil
    }
}
