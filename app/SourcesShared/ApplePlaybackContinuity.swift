import Foundation

/// One full-screen presentation owns the process audio session and any already-open local listener.
/// Re-read the viewer, physical load and transport before every delayed effect. Never retain a player
/// or media URL in a timer, and never start a new listener, source request or transfer here.
@MainActor
final class ApplePlaybackContinuity<Owner: Equatable> {
    struct Host {
        let url: URL
        let publication: UUID
        var proxy = false
    }

    enum HostRecovery {
        case none, waiting, proxy, local

        /// The OS can reuse the old port. A new publication proves a replacement listener,
        /// but its authority must match the re-derived local URL before it can be opened.
        func replacement(current: URL?, derived: URL?, published: URL?) -> URL? {
            switch self {
            case .waiting: return nil
            case .proxy: return current
            case .none: return derived != current ? derived : nil
            case .local:
                guard let published, let derived, derived.scheme == "http",
                      derived.host == published.host, let port = published.port, port > 0,
                      derived.port == port, derived.user == nil, derived.password == nil else { return nil }
                return derived
            }
        }
    }

    struct Input {
        var owner: Owner
        var authorized = true
        var playing = true
        var viewerPaused = false
        var audible = true
        var backgroundAudio = true
        var pictureInPicture = false
        var startingPictureInPicture = false
        var restoreAfterPark = false
        var restoreVideo: (@MainActor (@escaping @MainActor (Bool) -> Bool) -> Void)?
        var host: Host?
        var pause: @MainActor () -> Void = {}
        var play: @MainActor () -> Void = {}
        var activate: @MainActor () -> Void = {}

        var activeAudio: Bool { authorized && playing && !viewerPaused && audible }
    }

    private struct Background {
        let owner: Owner
        let publication: UUID?
        let deadline: Double
        let startDeadline: Double
        var pip: Bool
    }

    private let begin: (URL, @escaping @MainActor () -> Void) -> Bool
    private let end: () -> Void
    private let stop: () -> Void
    private var screen: UUID?
    private var current: (() -> Input?)?
    private var interrupted: Owner?
    private var lastEpisode: Owner?
    private var parked: (owner: Owner, publication: UUID?)?
    private var awaitingAudio: Owner?
    private var backgroundVideo: Owner?
    private var continuation: Background?
    private var grant: UUID?
    private(set) var inBackground = false
    private var hostStopped = false
    private var localMount: (owner: Owner, publication: UUID, proxy: Bool)?

    init(begin: @escaping (URL, @escaping @MainActor () -> Void) -> Bool,
         end: @escaping () -> Void, stop: @escaping () -> Void) {
        self.begin = begin
        self.end = end
        self.stop = stop
    }

    func mount(_ id: UUID, current: @escaping () -> Input?) {
        if let screen, screen != id { unmount(screen) }
        screen = id
        self.current = current
    }

    func owns(_ id: UUID) -> Bool { screen == id }

    var currentOwner: Owner? { current?()?.owner }

    func unmount(_ id: UUID) {
        guard screen == id else { return }
        screen = nil
        current = nil
        interrupted = nil
        lastEpisode = nil
        backgroundVideo = nil
        localMount = nil
        cancelResume()
        if inBackground { retire() }
    }

    func episode(_ id: UUID, owner: Owner) {
        guard screen == id, owner != lastEpisode, let input = current?(), input.owner == owner else { return }
        lastEpisode = owner
        guard !inBackground, interrupted == nil, input.activeAudio else { return }
        input.activate()
    }

    func interruptionBegan() {
        cancelResume()
        guard let input = current?(), input.activeAudio else { interrupted = nil; return }
        interrupted = input.owner
    }

    func interruptionEnded(shouldResume: Bool, active: Bool) {
        let prior = interrupted
        interrupted = nil
        guard shouldResume, active, !inBackground, let prior,
              let input = current?(), input.owner == prior, input.activeAudio else { return }
        input.activate()
    }

    var needsCheck: Bool { continuation != nil }

    func hostRecovery(_ id: UUID, publication: UUID?) -> HostRecovery {
        guard screen == id, hostStopped, let localMount, let input = current?(),
              input.authorized, input.owner == localMount.owner else { return .none }
        guard let publication, publication != localMount.publication else { return .waiting }
        return localMount.proxy ? .proxy : .local
    }

    func background(now: Double) {
        guard !inBackground else { return }
        inBackground = true
        hostStopped = false
        localMount = nil
        cancelResume()
        guard let input = current?() else { retire(); return }
        backgroundVideo = input.authorized && input.restoreVideo != nil ? input.owner : nil
        if let host = input.host, input.authorized {
            localMount = (input.owner, host.publication, host.proxy)
        }
        let pip = input.pictureInPicture || input.startingPictureInPicture
        guard input.authorized, input.playing, !input.viewerPaused, input.audible || pip else {
            if input.playing { input.pause() }
            retire()
            return
        }
        guard pip || input.backgroundAudio else {
            park(input)
            return
        }
        continuation = Background(owner: input.owner, publication: input.host?.publication,
                                  deadline: now + 15, startDeadline: now + 2, pip: pip)
        guard let host = input.host else {
            stopHost()
            return
        }
        // AVKit's active PiP owns its own execution. Never claim an additional task for it.
        guard !pip else { return }
        let token = UUID()
        grant = token
        let permitted = begin(host.url) { [weak self] in
            guard let self, self.grant == token else { return }
            self.check(now: .infinity)
        }
        if !permitted, grant == token { check(now: .infinity) }
    }

    func check(now: Double) {
        guard let session = continuation else { return }
        guard let input = current?(), input.owner == session.owner else { retire(); return }
        guard input.authorized, input.playing, !input.viewerPaused,
              input.host?.publication == session.publication else {
            if input.playing { input.pause() }
            retire()
            return
        }
        if input.pictureInPicture || (input.startingPictureInPicture && now < session.startDeadline) {
            continuation?.pip = true
            releaseGrant()
            return
        }
        guard !session.pip, input.audible, input.backgroundAudio else {
            input.pause()
            retire()
            return
        }
        if session.publication != nil && (grant == nil || now >= session.deadline) { park(input) }
    }

    func foreground() {
        guard inBackground else { return }
        // A revoked viewer or closed PiP may return before the scheduled monitor runs.
        // A surviving listener is already usable on return, even if a suspended timer ran late.
        check(now: -.infinity)
        inBackground = false
        continuation = nil
        releaseGrant()
        // A viewer-paused video needs its picture back too. Do not send Play until the
        // SDK has reclaimed the parked selection. A replaced listener needs a new URL.
        defer { backgroundVideo = nil }
        guard let owner = backgroundVideo, let screen, canRestoreVideo(owner, playing: false) else { return }
        current?()?.restoreVideo? { [weak self] playing in
            self?.screen == screen && self?.canRestoreVideo(owner, playing: playing) == true
        }
    }

    private func canRestoreVideo(_ owner: Owner, playing: Bool) -> Bool {
        guard !inBackground, interrupted == nil, let input = current?(), input.owner == owner,
              input.authorized, !input.startingPictureInPicture, !input.pictureInPicture,
              !(hostStopped && localMount?.owner == owner) else { return false }
        return !playing || !input.viewerPaused
    }

    func cancelResume() {
        parked = nil
        awaitingAudio = nil
    }

    /// Only the scene's ordinary foreground startup can replace a stopped listener. Wait for
    /// its actual publication, including when the OS reused the same port, before unpausing.
    func resumeWhenReady(publication: UUID?) -> Bool {
        guard !inBackground, let parked else { return false }
        guard interrupted == nil, let input = current?(), input.owner == parked.owner,
              input.authorized, !input.viewerPaused, !input.playing, input.audible else {
            cancelResume()
            return false
        }
        if let prior = parked.publication, publication == nil || publication == prior { return true }
        self.parked = nil
        if input.restoreAfterPark { awaitingAudio = input.owner }
        input.play()
        if let screen { confirmPlaying(screen) }
        return false
    }

    func confirmPlaying(_ id: UUID) {
        guard screen == id, let owner = awaitingAudio else { return }
        guard let input = current?(), input.owner == owner, !inBackground, interrupted == nil,
              input.authorized, !input.viewerPaused, input.audible else { awaitingAudio = nil; return }
        guard input.playing else { return }
        awaitingAudio = nil
        input.activate()
    }

    private func park(_ input: Input) {
        parked = interrupted == nil ? (input.owner, input.host?.publication) : nil
        input.pause()
        retire()
    }

    private func stopHost() {
        guard !hostStopped else { return }
        hostStopped = true
        stop()
    }

    private func releaseGrant() {
        guard grant != nil else { return }
        grant = nil
        end()
    }

    private func retire() {
        continuation = nil
        stopHost()
        releaseGrant()
    }
}
