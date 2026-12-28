import Foundation
import MediaPlayer
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The cheap inputs observed during rendering and transport. Source and viewer authority and
/// episode inventory are resolved only when this context changes or a publisher invalidates it.
struct NowPlayingNextTrackContext: Equatable {
    let load: PlayerLoadToken
    let episodeGeneration: Int
    let sourceGeneration: Int
    let episodeID: String
    let videoReady: Bool
    let sourceAnchored: Bool
    let paused: Bool
    let endPromptPossible: Bool
}

struct NowPlayingNextTrackOffer: Equatable {
    let load: PlayerLoadToken
    let episodeGeneration: Int
    let sourceGeneration: Int
    let episodeID: String

    /// A manual button can wait for inventory or resolve legacy IDs. System Next requires a
    /// unique, numbered neighbour in the already accepted manual order.
    static func successor(of currentID: String, inventory: [AppleManualEpisodeNavigationCandidate]) -> String? {
        guard let index = inventory.firstIndex(where: { $0.id == currentID }),
              index + 1 < inventory.count else { return nil }
        let target = inventory[index + 1].id
        guard WatchedRelease.isSuccessor(target, after: currentID,
                in: inventory.map { ($0.id, $0.season, $0.episode) }) else { return nil }
        return target
    }
}

/// A callback belongs to one uninterrupted offer. Retain both positive and negative admission
/// across steady playback. Dispatch checks current playback again, bypassing the observation.
@MainActor
final class NowPlayingNextTrackRegistration {
    private struct Observation: Equatable {
        let owner: UUID
        let context: NowPlayingNextTrackContext
    }

    private struct Target {
        let owner: UUID
        let offer: NowPlayingNextTrackOffer
        let generation: UUID
        let current: @MainActor @Sendable () -> NowPlayingNextTrackOffer?
        let perform: @MainActor @Sendable () -> Bool
    }

    private var observation: Observation?
    private var target: Target?
    var generation: UUID? { target?.generation }

    func update(owner: UUID, context: NowPlayingNextTrackContext?, revalidate: Bool = false,
                current: @escaping @MainActor @Sendable () -> NowPlayingNextTrackOffer?,
                perform: @escaping @MainActor @Sendable () -> Bool) -> UUID? {
        guard let context else {
            clear(owner: owner)
            return generation
        }
        let observed = Observation(owner: owner, context: context)
        guard revalidate || observation != observed else { return generation }
        observation = observed
        guard let offer = current() else { target = nil; return nil }
        let generation = UUID()
        target = .init(owner: owner, offer: offer, generation: generation, current: current, perform: perform)
        return generation
    }

    func dispatch(_ generation: UUID, revokeTarget: () -> Void) -> Bool {
        guard let target, target.generation == generation else { return false }
        let current = target.current()
        clear(owner: target.owner)
        revokeTarget()
        guard current == target.offer else { return false }
        return target.perform()
    }

    func clear(owner: UUID) {
        if observation?.owner == owner { observation = nil }
        if target?.owner == owner { target = nil }
    }
}

/// Drives the system Now Playing surface and routes its remote controls back into the player, on EVERY Apple
/// surface: the Apple TV Control Center "Now Playing" card and Siri Remote transport (tvOS), the Lock Screen
/// and Control Center (iOS), and the menu-bar / media-key surface (macOS).
///
/// #157: tvOS was registering nothing at all. The audio session was already correct on both engines
/// (`MPVMetalViewController.configureAudioSession` for libmpv, `AVPlayerAudioSession.activateForMovie` for
/// AVPlayer), but this type - the ONLY caller of `MPNowPlayingInfoCenter` / `MPRemoteCommandCenter` in the
/// app - was wired solely from `Sources/PlayerScreen.swift`, which the tvOS targets do not compile. So tvOS
/// held an active `.playback` session while telling the system nothing was playing: no Now Playing card, no
/// system-level transport, no media state for the routing overlays.
///
/// This is deliberately ENGINE-AGNOSTIC. Both players emit the same `MPVProperty.timePos` / `.pause`
/// property stream (libmpv natively, `AVPlayerEngineController` by synthesising it), so one wiring in each
/// player chrome covers libmpv AND AVPlayer, including the Dolby Vision remux lane, with no engine branch.
///
/// Main-actor-owned presentation. The system does NOT promise main-actor remote-command delivery:
/// each handler synchronously enters the main executor, validates its original wire generation, then
/// invokes its UI action. No remote event or platform image crosses an unstructured Task.
@MainActor
enum NowPlayingCenter {

    // MARK: - State (main thread only)

    /// The item currently published, so an ordinary position tick can be told apart from a real item change
    /// (a binge advance, an in-player source hop) that must re-push title + artwork immediately.
    private static var publishedIdentity: String?
    /// Wall clock of the last real push, for the refresh throttle.
    private static var lastPushAt: Double = 0
    /// The last (rate, duration) pushed, so a play/pause or a newly-known duration is never throttled away.
    private static var lastRate: Double = -1
    private static var lastDuration: Double = -1
    /// The last position pushed. With `lastPushAt` and `lastRate` this reconstructs the play head the system
    /// is currently extrapolating, which is how every seek path re-publishes without announcing itself.
    private static var lastElapsed: Double = 0

    /// The resolved artwork and the URL it was resolved from, so the poster is fetched ONCE per item and
    /// re-attached to every subsequent push for free.
    private static var artwork: MPMediaItemArtwork?
    private static var artworkURL: String?
    private static var artworkTask: Task<Void, Never>?
    private static var commandGeneration: UUID?
    private static var commandOwner: UUID?
    private static let nextTrack = NowPlayingNextTrackRegistration()
    private static var nextTrackTarget: Any?

    // MARK: - Publishing

    /// Publish (or refresh) what is playing. Safe to call on every player tick: an unchanged item is throttled
    /// to `NowPlayingPolicy.refreshInterval`, and anything the system cannot extrapolate (a pause, a speed
    /// change, a newly-known duration, a different episode) pushes immediately.
    ///
    /// - Parameter force: push regardless of the throttle. Pass `true` right after a committed seek, where
    ///   the system's extrapolated position is now wrong by the whole seek distance.
    static func update(item: NowPlayingItem,
                       elapsed: Double,
                       duration: Double,
                       paused: Bool,
                       speed: Double = 1.0,
                       force: Bool = false) {
        let rate = NowPlayingPolicy.rate(paused: paused, speed: speed)
        let publishedDuration = NowPlayingPolicy.publishableDuration(duration, isLive: item.isLive)
        let publishedElapsed = NowPlayingPolicy.publishableElapsed(elapsed, duration: publishedDuration)
        let identity = item.identity
        let itemChanged = identity != publishedIdentity
        let now = Date().timeIntervalSinceReferenceDate
        // A seek of any kind (skip buttons, scrub commit, skip-intro pill, chapter jump, restart) shows up
        // here as the published play head diverging from what the system is extrapolating, so NO seek call
        // site has to announce itself: they are all covered by this one check.
        let drifted = NowPlayingPolicy.positionDrifted(elapsed: publishedElapsed,
                                                       lastElapsed: lastElapsed,
                                                       lastPush: lastPushAt,
                                                       now: now,
                                                       rate: lastRate)
        let stateChanged = rate != lastRate || (publishedDuration ?? 0) != lastDuration || drifted

        if itemChanged { beginArtwork(for: item) }

        guard NowPlayingPolicy.shouldPush(now: now,
                                          lastPush: lastPushAt,
                                          itemChanged: itemChanged,
                                          stateChanged: stateChanged,
                                          force: force) else { return }

        publishedIdentity = identity
        lastPushAt = now
        lastRate = rate
        lastDuration = publishedDuration ?? 0
        lastElapsed = publishedElapsed
        push(item: item, elapsed: publishedElapsed, duration: publishedDuration, rate: rate)
    }

    /// Build the dictionary and hand it to the system. Split out so `artworkArrived` can re-push the SAME
    /// item once the poster decodes without re-deriving any of the decisions above.
    private static func push(item: NowPlayingItem, elapsed: Double, duration: Double?, rate: Double) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: NowPlayingPolicy.primaryTitle(for: item),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: rate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            // Without this the system treats the session as AUDIO and renders the card with music chrome
            // instead of presenting it as a video Now Playing session.
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: item.isLive,
        ]
        if let secondary = NowPlayingPolicy.secondaryLine(for: item) {
            info[MPMediaItemPropertyArtist] = secondary
        }
        if let season = NowPlayingPolicy.seasonLine(for: item) {
            info[MPMediaItemPropertyAlbumTitle] = season
        }
        if let duration { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        #if os(macOS)
        // macOS ONLY, and required there: MPNowPlayingInfoCenter's own header states that playback state
        // "cannot be determined by the application's audio session" on macOS and that this property must be
        // set every time the app begins or halts playback, or remote control may not work as expected. iOS
        // and tvOS derive the same state from the active AVAudioSession, so setting it there is redundant.
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
        #endif
    }

    // MARK: - Artwork

    /// Kick off (or skip) the poster fetch for a newly published item. The fetch happens off the main thread
    /// in `PosterImageLoader` (dedicated cache + bounded concurrency), so a missing or slow poster NEVER
    /// delays the Now Playing card: the card publishes immediately and the art is attached when it lands.
    private static func beginArtwork(for item: NowPlayingItem) {
        let url = item.artworkURL
        guard url != artworkURL else { return }   // same art as the outgoing item: keep it, no refetch
        artworkTask?.cancel()
        artworkTask = nil
        artwork = nil
        artworkURL = url
        guard let url, !url.isEmpty else { return }
        let identity = item.identity
        artworkTask = Task { @MainActor in
            guard let image = await PosterImageLoader.load(url, maxPixel: 600) else { return }
            guard !Task.isCancelled, identity == publishedIdentity else { return }   // item moved on: drop it
            // Artwork request callbacks are external too. Capture immutable owned bytes, never
            // a shared UI/AppKit image; each request receives a newly decoded local image.
            let size = image.size
            #if canImport(UIKit)
            guard let bytes = image.pngData() else { return }
            artwork = MPMediaItemArtwork(boundsSize: size) { @Sendable _ in UIImage(data: bytes) ?? UIImage() }
            #elseif canImport(AppKit)
            guard let bytes = image.tiffRepresentation else { return }
            artwork = MPMediaItemArtwork(boundsSize: size) { @Sendable _ in NSImage(data: bytes) ?? NSImage(size: .zero) }
            #endif
            artworkArrived()
        }
    }

    /// Re-push the CURRENT dictionary with the artwork attached. Mutating the published dictionary (rather
    /// than rebuilding it) means a late poster cannot disturb the published position or rate.
    private static func artworkArrived() {
        guard let artwork, var info = MPNowPlayingInfoCenter.default().nowPlayingInfo else { return }
        info[MPMediaItemPropertyArtwork] = artwork
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    // MARK: - Remote commands

    /// Wire the system transport (Control Center, the Siri Remote's play/pause, Lock Screen buttons, media
    /// keys) to the player. Call once per playback, at first frame.
    ///
    /// `play` and `pause` are DISTINCT from `togglePause` on purpose. They used to all run the same toggle,
    /// which meant an explicit "play" from Control Center while already playing PAUSED the film (and the
    /// reverse), because the system sends the command it wants, never a toggle.
    ///
    /// - Parameters:
    ///   - seekBy: signed delta in seconds, for the skip buttons.
    ///   - seekTo: absolute position, for a drag on the system progress bar.
    ///   - canScrub: whether position control is meaningful (false for live / durationless streams, where the
    ///     commands stay disabled instead of silently swallowing the input).
    static func wireCommands(owner: UUID,
                             play: @escaping @MainActor @Sendable () -> Void,
                             pause: @escaping @MainActor @Sendable () -> Void,
                             togglePause: @escaping @MainActor @Sendable () -> Void,
                             seekBy: @escaping @MainActor @Sendable (Double) -> Void,
                             seekTo: @escaping @MainActor @Sendable (Double) -> Void,
                             stepSeconds: Double,
                             canScrub: Bool) {
        if let commandOwner { disableNextTrack(owner: commandOwner) }
        commandOwner = owner
        let original = UUID()
        commandGeneration = original
        let c = MPRemoteCommandCenter.shared()

        c.playCommand.removeTarget(nil)
        c.playCommand.isEnabled = true
        c.playCommand.addTarget { @Sendable _ in performCommand(original: original, action: play) }

        c.pauseCommand.removeTarget(nil)
        c.pauseCommand.isEnabled = true
        c.pauseCommand.addTarget { @Sendable _ in performCommand(original: original, action: pause) }

        c.togglePlayPauseCommand.removeTarget(nil)
        c.togglePlayPauseCommand.isEnabled = true
        c.togglePlayPauseCommand.addTarget { @Sendable _ in performCommand(original: original, action: togglePause) }

        let step = [NSNumber(value: stepSeconds)]
        c.skipForwardCommand.preferredIntervals = step
        c.skipForwardCommand.removeTarget(nil)
        c.skipForwardCommand.isEnabled = canScrub
        c.skipForwardCommand.addTarget { @Sendable _ in
            performCommand(original: original) { seekBy(stepSeconds) }
        }

        c.skipBackwardCommand.preferredIntervals = step
        c.skipBackwardCommand.removeTarget(nil)
        c.skipBackwardCommand.isEnabled = canScrub
        c.skipBackwardCommand.addTarget { @Sendable _ in
            performCommand(original: original) { seekBy(-stepSeconds) }
        }

        // The system progress bar's own drag. Without this the Now Playing card draws a scrub bar that does
        // nothing when moved.
        c.changePlaybackPositionCommand.removeTarget(nil)
        c.changePlaybackPositionCommand.isEnabled = canScrub
        c.changePlaybackPositionCommand.addTarget { @Sendable event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = event.positionTime
            guard position.isFinite, position >= 0 else { return .commandFailed }
            return performCommand(original: original) { seekTo(position) }
        }

        // The player enables Next separately once its committed load has a manual episode successor.
        c.nextTrackCommand.isEnabled = false
        c.previousTrackCommand.isEnabled = false
        c.seekForwardCommand.isEnabled = false
        c.seekBackwardCommand.isEnabled = false
    }

    static func setNextTrack(owner: UUID, context: NowPlayingNextTrackContext?, revalidate: Bool = false,
                             current: @escaping @MainActor @Sendable () -> NowPlayingNextTrackOffer?,
                             perform: @escaping @MainActor @Sendable () -> Bool) {
        guard owner == commandOwner else { return }
        let previous = nextTrack.generation
        let generation = nextTrack.update(owner: owner, context: context, revalidate: revalidate,
                                          current: current, perform: perform)
        guard generation != previous else { return }
        removeNextTrackTarget()
        guard let generation, let original = commandGeneration else { return }
        let command = MPRemoteCommandCenter.shared().nextTrackCommand
        nextTrackTarget = command.addTarget { @Sendable _ in
            performCommand(original: original, accepting: {
                nextTrack.dispatch(generation) {
                    // The command is already invalid. Change MediaPlayer's target list after its
                    // current callback can return, and leave any replacement registered in that turn.
                    DispatchQueue.main.async {
                        if nextTrack.generation == nil { removeNextTrackTarget() }
                    }
                }
            })
        }
        command.isEnabled = true
    }

    static func disableNextTrack(owner: UUID) {
        guard owner == commandOwner else { return }
        nextTrack.clear(owner: owner)
        removeNextTrackTarget()
    }

    private static func removeNextTrackTarget() {
        let command = MPRemoteCommandCenter.shared().nextTrackCommand
        command.isEnabled = false
        if let target = nextTrackTarget { command.removeTarget(target) }
        nextTrackTarget = nil
    }

    /// Preserve synchronous command status/action ordering without assuming MediaPlayer's callback queue.
    /// Darwin main-thread ingress must not sync-dispatch onto itself. Foreign-thread ingress executes
    /// on DispatchQueue.main before the checked actor assertion. Rewire/clear revoke old callbacks.
    private nonisolated static func performCommand(
        original: UUID, action: @escaping @MainActor @Sendable () -> Void
    ) -> MPRemoteCommandHandlerStatus {
        performCommand(original: original, accepting: {
            action()
            return true
        })
    }

    private nonisolated static func performCommand(
        original: UUID, accepting action: @escaping @MainActor @Sendable () -> Bool
    ) -> MPRemoteCommandHandlerStatus {
        let perform: @MainActor @Sendable () -> MPRemoteCommandHandlerStatus = {
            guard commandGeneration == original, action() else { return .commandFailed }
            return .success
        }
        if Thread.isMainThread {
            return MainActor.assumeIsolated { perform() }
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated { perform() }
        }
    }

    /// Update ONLY the position-command enablement, for the case where a stream's duration arrives after
    /// first frame (durationless debrid MKVs) and position control becomes meaningful mid-playback.
    static func setScrubbingEnabled(_ enabled: Bool) {
        let c = MPRemoteCommandCenter.shared()
        guard c.changePlaybackPositionCommand.isEnabled != enabled else { return }
        c.changePlaybackPositionCommand.isEnabled = enabled
        c.skipForwardCommand.isEnabled = enabled
        c.skipBackwardCommand.isEnabled = enabled
    }

    // MARK: - Teardown

    /// Tear the Now Playing session down when the player closes. Clearing the info dictionary is what removes
    /// the card from Control Center; dropping the targets is what stops a stale closure holding the last
    /// player alive and swallowing transport presses meant for whatever plays next.
    static func clear(owner: UUID) {
        guard owner == commandOwner else { return }
        disableNextTrack(owner: owner)
        commandOwner = nil
        commandGeneration = nil
        artworkTask?.cancel(); artworkTask = nil
        artwork = nil; artworkURL = nil
        publishedIdentity = nil
        lastPushAt = 0; lastRate = -1; lastDuration = -1; lastElapsed = 0

        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        #if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        #endif
        let c = MPRemoteCommandCenter.shared()
        [c.playCommand, c.pauseCommand, c.togglePlayPauseCommand,
         c.skipForwardCommand, c.skipBackwardCommand,
         c.changePlaybackPositionCommand].forEach { $0.removeTarget(nil) }
    }
}
