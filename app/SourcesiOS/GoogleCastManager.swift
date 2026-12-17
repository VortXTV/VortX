#if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
import Foundation
import Combine
import UIKit
@preconcurrency import GoogleCast

/// Real SDK adapter, main-thread confined. Never adopts an arbitrary resumed session and never loads a
/// URL until the user presses Cast. The presented player remains the account/source/lifetime owner.
@MainActor final class GoogleCastManager: NSObject, ObservableObject, @preconcurrency GCKSessionManagerListener,
                                            @preconcurrency GCKRemoteMediaClientListener, @preconcurrency GCKRequestDelegate {
    static let shared = GoogleCastManager()
    private override init() { super.init() }
    struct Item {
        let owner: UUID
        let url: URL
        let title: String
        let episode: GoogleCastEpisode?
        let transport: () -> (position: Double, duration: Double, paused: Bool)?
        let torrent: Bool
        let selectedServer: URL?
        let nativeBase: URL?
        let isCurrent: () -> Bool
        let caption: GoogleCastCaptionPolicy.Selection
        let currentCaption: () -> GoogleCastCaptionPolicy.Selection
        let preview: InfuseSelectedCaption?
        let takeOver: () -> Void
        let progress: (Double, Double) -> Void
        let returnLocal: (Double, Bool) -> Void
    }
    struct State {
        var owned = false
        var connecting = false
        var suspended = false
        var paused = false
        var position: Double = 0
        var duration: Double = 0
        var device = "Google Cast"
        var message: String?
        var caption = GoogleCastCaptionPolicy.Action.off
        var choosingCaption = false
        var approval: GoogleCastLoadApproval?
        var verifyingPreview = false
    }
    @Published private(set) var state = State()
    private var item: Item?
    private var policy = GoogleCastPlaybackPolicy()
    private var client: GCKRemoteMediaClient?
    private var bindingGeneration = UUID()
    private var captionRequest: GCKRequest?
    private static let publicTrackID = 1
    private var sharedAddress: String?
    private var allowsCaptions = false
    private var captionDeadline: TimeInterval?
    private var loadRequest: GCKRequest?
    private var loadRequestBinding: UUID?
    private var loadPauseGeneration: UInt64?
    private var transportRequest: GCKRequest?
    private var transportRequestBinding: UUID?
    private var transportPauseGeneration: UInt64?
    private var statusSequence: UInt64 = 0
    private var pauseAckStatusSequence: UInt64?
    private var relay: CastTorrentRelay?
    private var preparation: Task<Void, Never>?
    private var clock: Timer?
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private weak var boundSession: GCKCastSession?
    private weak var pendingSession: GCKSession?
    private weak var resumeCandidate: GCKCastSession?
    private var pendingLocalReturn: (() -> Void)?
    private var attached = false
    private var loadIssued = false
    private var receivedPlayableState = false
    private var generation = UUID()
    private var seekingUntil: Date?
    private var progressAt = Date.distantPast
    private var loadDeadline: Date?
    private struct RetiredLoad {
        let session: GCKCastSession
        let client: GCKRemoteMediaClient
        let owner: UUID
        let expires: Date
        var nextStopAttempt = Date.distantPast
    }
    private var retiredLoads: [UUID: RetiredLoad] = [:]

    /// Called once during iOS launch before the first button/session manager is touched. Compiling iOS
    /// requires GoogleCast; there is deliberately no canImport/no-op fallback hiding a missing dependency.
    static func configure() {
        let criteria = GCKDiscoveryCriteria(applicationID: kGCKDefaultMediaReceiverApplicationID)
        let options = GCKCastOptions(discoveryCriteria: criteria)
        GCKCastContext.setSharedInstanceWith(options)
        GCKCastContext.sharedInstance().useDefaultExpandedMediaControls = true
        // Do not install GCKLogger: its messages can contain private stream URLs and capability tokens.
    }
    func attach() {
        guard !attached else { return }; attached = true
        GCKCastContext.sharedInstance().sessionManager.add(self)
        backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                                     object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.relay != nil else { return }
                // The native server stops in background. Revoke the relay and stop remote playback; iOS
                // background execution is not a promise that a phone-owned torrent can keep streaming.
                self.finish(resumeLocal: true, stopReceiver: true,
                            message: "Phone-hosted Cast stopped when VortX entered the background. Keep VortX open or choose a LAN/debrid source.")
            }
        }
        foregroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                                    object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let callback = self.pendingLocalReturn; self.pendingLocalReturn = nil; callback?()
            }
        }
        if clock == nil { clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        } }
    }
    func retire() {
        pendingLocalReturn = nil
        finish(resumeLocal: false, stopReceiver: true, message: nil)
    }
    func detach() {
        retire()
        if attached { GCKCastContext.sharedInstance().sessionManager.remove(self) }
        attached = false
        if retiredLoads.isEmpty { clock?.invalidate(); clock = nil }
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        backgroundObserver = nil
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
        foregroundObserver = nil
    }
    func dismissMessage() { state.message = nil }

    func cast(_ item: Item) {
        guard item.isCurrent() else { return }
        guard retiredLoads.count < 8 else { state.message = "Waiting for the previous receiver load to stop. Try Cast again shortly."; return }
        pendingLocalReturn = nil
        finish(resumeLocal: false, stopReceiver: true, message: nil)
        self.item = item; generation = UUID()
        let generation = generation
        state.connecting = true
        loadDeadline = Date().addingTimeInterval(60)
        preparation = Task { [weak self] in
            guard let self else { return }
            do {
                let probe = CastMediaProbe(selectedServer: item.selectedServer, torrent: item.torrent,
                                           localTorrentBase: item.nativeBase)
                let (prepared, mime, allowsCaptions) = try await probe.prepare(item.url) { [weak self] in
                    self?.generation == generation && self?.item?.isCurrent() == true
                }
                var url = prepared, type = mime
                try Task.checkCancellation()
                guard self.generation == generation, item.isCurrent() else { return }
                if let nativeBase = item.nativeBase {
                    let relay = try CastTorrentRelay(source: url, nativeBase: nativeBase)
                    self.relay = relay
                    url = try await relay.start(); type = "video/mp4"
                    try Task.checkCancellation()
                    guard self.generation == generation, item.isCurrent() else { relay.stop(); return }
                }
                self.preparedURL = url; self.preparedType = type
                self.allowsCaptions = allowsCaptions
                if let session = GCKCastContext.sharedInstance().sessionManager.currentCastSession,
                   self.pendingSession == nil || self.pendingSession === session {
                    self.bind(session); self.offerLoad()
                }
                // Discovery can return an already connected device. Only the named
                // receiver confirmation below authorises a load, even in that case.
            } catch is CancellationError {
                if self.generation == generation { self.finish(resumeLocal: false, stopReceiver: false, message: nil) }
            } catch {
                guard self.generation == generation else { return }
                guard item.isCurrent() else { self.retire(); return }
                // Fixed user messages only. NSError descriptions/URLs can reveal a debrid capability.
                let message = (error as? CastMediaProbe.Failure)?.errorDescription ?? "Google Cast could not prepare this source. Check Wi-Fi or choose another source."
                self.finish(resumeLocal: false, stopReceiver: false, message: message)
            }
        }
    }
    private var preparedURL: URL?
    private var preparedType: String?
    private func bind(_ session: GCKCastSession) {
        // Identical SDK objects can reconnect. Their old failure callbacks still belong to
        // the preceding binding, while successful ACKs retain their existing pause-generation fence.
        clearCaptionRequest()
        bindingGeneration = UUID()
        state.approval = nil
        state.verifyingPreview = false
        pendingSession = nil; resumeCandidate = nil
        policy.resume()
        if client !== session.remoteMediaClient {
            if let client, !retiredLoads.values.contains(where: { $0.client === client }) { client.remove(self) }
            client = session.remoteMediaClient
            if let client, !retiredLoads.values.contains(where: { $0.client === client }) { client.add(self) }
        }
        boundSession = session
        state.device = session.device.friendlyName ?? "Google Cast"
    }
    private func canSendVideo(to session: GCKCastSession) -> Bool {
        let device = session.device
        return GoogleCastFormatPolicy.canSendVideo(audioOut: device.hasCapabilities(.audioOut),
                                                   videoOut: device.hasCapabilities(.videoOut))
    }

    private func offerLoad() {
        guard !loadIssued, let item, item.isCurrent(), preparedURL != nil, preparedType != nil,
              let session = boundSession, let client, session.remoteMediaClient === client,
              session === GCKCastContext.sharedInstance().sessionManager.currentCastSession else { return }
        guard canSendVideo(to: session) else {
            finish(resumeLocal: false, stopReceiver: false,
                   message: "This device only supports audio. Choose a TV or another video receiver.")
            return
        }
        let preview = item.preview.flatMap { choice -> UUID? in
            guard allowsCaptions, choice.proof.allowsCast, choice.proof.usable(at: Date().timeIntervalSinceReferenceDate),
                  item.caption == .shared(choice.id), item.currentCaption() == item.caption else { return nil }
            return choice.id
        }
        state.approval = .init(owner: item.owner, binding: bindingGeneration, preview: preview)
    }

    private func permitsLoad(_ approval: GoogleCastLoadApproval, sharing: Bool) -> Bool {
        guard !loadIssued, state.approval == approval, let item, item.isCurrent(), let session = boundSession,
              let client, let loadDeadline, Date() < loadDeadline, UIApplication.shared.applicationState == .active
        else { return false }
        let selected: UUID?
        if case let .shared(id) = item.currentCaption() { selected = id } else { selected = nil }
        return canSendVideo(to: session) && approval.permits(owner: item.owner, binding: bindingGeneration,
            currentSession: session === GCKCastContext.sharedInstance().sessionManager.currentCastSession,
            currentClient: session.remoteMediaClient === client, selected: selected, sharing: sharing)
    }

    func confirmLoad(_ approval: GoogleCastLoadApproval, sharing: Bool) {
        guard state.approval == approval, !state.verifyingPreview else { return }
        guard permitsLoad(approval, sharing: sharing) else { retire(); return }
        guard sharing else { loadExplicitItem(approval, subtitle: nil); return }
        guard let preview = item?.preview, preview.id == approval.preview, allowsCaptions else { retire(); return }
        state.verifyingPreview = true
        preparation = Task { [weak self] in
            guard let self else { return }
            let subtitle = await preview.release(consent: true, current: {
                self.permitsLoad(approval, sharing: true)
            }, forCast: true)
            guard !Task.isCancelled, self.state.approval == approval else { return }
            guard let subtitle, self.permitsLoad(approval, sharing: true) else {
                self.finish(resumeLocal: false, stopReceiver: false,
                            message: "The receiver or selected subtitles changed. Nothing was sent. Choose Cast again.")
                return
            }
            self.loadExplicitItem(approval, subtitle: subtitle)
        }
    }

    func cancelLoad(_ approval: GoogleCastLoadApproval) {
        guard state.approval == approval else { return }
        retire()
    }

    private func loadExplicitItem(_ approval: GoogleCastLoadApproval, subtitle: ExternalSubtitle?) {
        guard permitsLoad(approval, sharing: subtitle != nil), let item, let transport = item.transport(),
              let url = preparedURL, let type = preparedType, let client else { retire(); return }
        let metadata = GCKMediaMetadata(metadataType: item.episode == nil ? .movie : .tvShow)
        metadata.setString(item.title, forKey: kGCKMetadataKeyTitle)
        if let season = item.episode?.season { metadata.setInteger(season, forKey: kGCKMetadataKeySeasonNumber) }
        if let episode = item.episode?.episode { metadata.setInteger(episode, forKey: kGCKMetadataKeyEpisodeNumber) }
        // No artwork, provider tracks or local files are exported.
        let media = GCKMediaInformationBuilder(contentURL: url)
        media.streamType = .buffered; media.contentType = type; media.metadata = metadata
        media.customData = ["vortxLoad": item.owner.uuidString]
        let options = GCKMediaLoadOptions()
        if let subtitle {
            guard let preview = item.preview, preview.proof.allowsCast, subtitle.url == preview.proof.url,
                  subtitle.isFresh(at: Date().timeIntervalSinceReferenceDate),
                  let track = GCKMediaTrack(identifier: Self.publicTrackID, contentIdentifier: subtitle.url.absoluteString,
                      contentType: "text/vtt", type: .text, textSubtype: .subtitles, name: "Selected captions",
                      languageCode: preview.proof.language, customData: nil) else {
                finish(resumeLocal: false, stopReceiver: false, message: "Could not share these captions. Choose Cast again.")
                return
            }
            sharedAddress = subtitle.url.absoluteString
            media.mediaTracks = [track]
            options.activeTrackIDs = [NSNumber(value: Self.publicTrackID)]
        }
        options.playPosition = transport.position.isFinite ? min(604800, max(0, transport.position)) : 0
        // Keep the receiver silent while its caption catalog catches up with the video.
        options.autoplay = !transport.paused && subtitle == nil
        policy.begin(owner: item.owner, position: options.playPosition, duration: transport.duration,
                     sharingCaption: subtitle != nil)
        loadPauseGeneration = policy.requestPaused(!options.autoplay)
        state.position = policy.confirmedPosition; state.duration = policy.duration; state.paused = transport.paused
        guard permitsLoad(approval, sharing: subtitle != nil) else { retire(); return }
        loadIssued = true
        state.approval = nil; state.verifyingPreview = false
        loadDeadline = Date().addingTimeInterval(GoogleCastStartPolicy.loadTimeout)
        let requestBinding = bindingGeneration
        let request = client.loadMedia(media.build(), with: options)
        loadRequest = request; loadRequestBinding = requestBinding; request.delegate = self
        // A matching receiver status, rather than an optimistic load call, pauses the local engine.
    }
    func togglePause() {
        guard state.owned, item?.isCurrent() == true else { return }
        setPaused(!(policy.pendingPaused ?? state.paused))
    }
    func setPaused(_ paused: Bool) {
        guard let client = currentCommandClient() else { return }
        transportPauseGeneration = policy.requestPaused(paused)
        pauseAckStatusSequence = nil
        transportRequest?.delegate = nil
        let requestBinding = bindingGeneration
        transportRequest = paused ? client.pause() : client.play()
        transportRequestBinding = requestBinding
        transportRequest?.delegate = self
    }
    func seek(by seconds: Double) {
        guard let target = policy.relativeTarget(by: seconds) else { return }
        seek(to: target)
    }
    func seek(to position: Double) {
        guard let client = currentCommandClient(), policy.seek(position) else { return }
        let options = GCKMediaSeekOptions(); options.interval = policy.resumePosition
        client.seek(with: options)
        seekingUntil = Date().addingTimeInterval(15)
        // Do not persist the requested target as observed receiver progress.
    }
    private func currentCommandClient() -> GCKRemoteMediaClient? {
        guard state.owned else { return nil }
        return clientForCurrentLoad()
    }
    private func clientForCurrentLoad() -> GCKRemoteMediaClient? {
        guard loadIssued, let item, item.isCurrent(), let session = boundSession,
              let client, let status = client.mediaStatus,
              [.playing, .paused, .buffering].contains(status.playerState),
              policy.permitsReceiverCommand(
                echoedOwner: (status.mediaInformation?.customData as? [String: Any])?["vortxLoad"] as? String,
                onCurrentSession: session === GCKCastContext.sharedInstance().sessionManager.currentCastSession,
                onBoundClient: session.remoteMediaClient === client) else { return nil }
        return client
    }
    // A shared file is active only after the receiver echoes the exact track in this load.
    private func captionAction(_ item: Item, status: GCKMediaStatus,
                               current: GoogleCastCaptionPolicy.Selection) -> GoogleCastCaptionPolicy.Action {
        guard current != .off else { return .off }
        guard let tracks = status.mediaInformation?.mediaTracks, tracks.count <= 128,
              let active = status.activeTrackIDs, active.count <= tracks.count,
              active.allSatisfy({ NSNumber(value: $0.intValue) == $0 }) else { return .unavailable }
        let catalog = tracks.map { track -> GoogleCastCaptionPolicy.Track in
            if let sharedAddress, track.identifier == Self.publicTrackID,
               track.type == .text, track.textSubtype == .subtitles, track.contentType == "text/vtt",
               track.contentIdentifier == sharedAddress {
                return .init(id: track.identifier, kind: .shared)
            }
            let nativeCaption = (track.textSubtype == .subtitles || track.textSubtype == .captions)
                && (track.contentIdentifier?.isEmpty ?? true)
            return .init(id: track.identifier, kind: track.type != .text ? .other : nativeCaption ? .caption : .text,
                         language: track.languageCode ?? "", title: track.name ?? "")
        }
        return GoogleCastCaptionPolicy.action(for: item.caption, current: current, owner: item.owner,
                                              tracks: catalog, active: active.map(\.intValue))
    }

    func useSelectedCaption(_ offer: GoogleCastCaptionPolicy.Action) {
        guard case let .offer(owner, ids) = offer, let item, owner == item.owner,
              !state.choosingCaption, let client = currentCommandClient(), let status = client.mediaStatus else { return }
        let current = item.currentCaption()
        guard GoogleCastCaptionPolicy.permits(offer, now: captionAction(item, status: status, current: current),
                selected: item.caption, current: current) else {
            state.message = "The caption selection changed. Choose captions on the receiver."
            return
        }
        state.choosingCaption = true
        captionDeadline = ProcessInfo.processInfo.systemUptime + 10
        captionRequest = client.setActiveTrackIDs(ids.map { NSNumber(value: $0) })
        captionRequest?.delegate = self
    }

    private func clearCaptionRequest(failed: Bool = false) {
        let previous = captionRequest
        captionRequest = nil
        captionDeadline = nil
        previous?.delegate = nil
        previous?.cancel()
        if state.choosingCaption { state.choosingCaption = false }
        if failed, currentCommandClient() != nil {
            state.message = "The receiver did not confirm these captions. You can still choose a track on the receiver."
        }
    }

    func stopCasting() { finish(resumeLocal: true, stopReceiver: true, message: nil) }
    private func rejectSharedLoad() {
        finish(resumeLocal: false, stopReceiver: true,
               message: "The receiver did not confirm the selected captions and playback position. Playback stays on this device.")
    }
    private func finishUnconfirmedCaption(at uptime: TimeInterval) -> Bool {
        guard let deadline = policy.initialCaptionDeadline, let item else { return false }
        let changed = policy.initialCaptionPaused.map { item.transport()?.paused != $0 } == true
        guard changed || uptime >= deadline || item.currentCaption() != item.caption ||
              loadDeadline.map({ Date() >= $0 }) == true else { return false }
        rejectSharedLoad()
        return true
    }
    private func sharedLoadReady(_ caption: GoogleCastCaptionPolicy.Action, item: Item, status: GCKMediaStatus,
                                 client: GCKRemoteMediaClient, at uptime: TimeInterval) -> Bool {
        guard policy.initialCaptionDeadline != nil else { return true }
        guard let local = item.transport() else { rejectSharedLoad(); return false }
        switch policy.initialCaptionStep(caption, localPosition: local.position, localPaused: local.paused,
            receiverPosition: client.approximateStreamPosition(), receiverPaused: status.playerState == .paused, at: uptime) {
        case .wait: return false
        case .transfer: return true
        case .reject: rejectSharedLoad(); return false
        case let .align(position, paused):
            guard clientForCurrentLoad() === client, let current = client.mediaStatus, current.playerState == .paused,
                  captionAction(item, status: current, current: item.currentCaption()) == .active else {
                rejectSharedLoad()
                return false
            }
            let options = GCKMediaSeekOptions()
            options.interval = position
            options.resumeState = paused ? .pause : .play
            transportPauseGeneration = policy.requestPaused(paused)
            pauseAckStatusSequence = nil
            let requestBinding = bindingGeneration
            transportRequest = client.seek(with: options)
            transportRequestBinding = requestBinding
            transportRequest?.delegate = self
            return false
        }
    }
    private func finishExpiredReconnect(at uptime: TimeInterval) -> Bool {
        guard policy.reconnectExpired(at: uptime) else { return false }
        // A delayed resume callback can run ahead of the timer while a staged Play is in flight.
        finish(resumeLocal: true, stopReceiver: policy.initialCaptionDeadline != nil,
               message: "The resumed receiver did not confirm this video. Continuing locally.")
        return true
    }
    @discardableResult private func bindResumedCandidate(at uptime: TimeInterval) -> Bool {
        guard let item, item.isCurrent(), let candidate = resumeCandidate,
              let candidateClient = candidate.remoteMediaClient,
              policy.permitsReconnect(session: candidate, client: candidateClient,
                echoedOwner: (candidateClient.mediaStatus?.mediaInformation?.customData as? [String: Any])?["vortxLoad"] as? String,
                onCurrentSession: candidate === GCKCastContext.sharedInstance().sessionManager.currentCastSession,
                onCurrentClient: candidate.remoteMediaClient === candidateClient, at: uptime) else { return false }
        bind(candidate); state.suspended = false
        return true
    }
    private func tick() {
        observeRetiredLoads()
        guard let item else { return }
        guard item.isCurrent() else { retire(); return }
        let uptime = ProcessInfo.processInfo.systemUptime
        // Expiry wins even when a matching status arrives on this same tick. Weak candidate loss
        // and repeated callbacks cannot extend the policy's original monotonic attempt.
        if finishUnconfirmedCaption(at: uptime) || finishExpiredReconnect(at: uptime) { return }
        bindResumedCandidate(at: uptime)
        if !receivedPlayableState, let deadline = loadDeadline, Date() >= deadline {
            if state.approval != nil { retire(); return }
            let message = GoogleCastStartPolicy.timeout(
                attemptedConnection: pendingSession != nil || boundSession != nil, loadIssued: loadIssued)
            finish(resumeLocal: true, stopReceiver: true, message: message)
            return
        }
        if let deadline = seekingUntil, Date() >= deadline, policy.pendingSeek != nil {
            finish(resumeLocal: true, stopReceiver: true,
                   message: "The receiver did not confirm that seek. Continuing locally at your requested position.")
            return
        }
        observeStatus()
        if let captionDeadline, uptime >= captionDeadline { clearCaptionRequest(failed: true) }
    }
    private func observeStatus(freshStatus: Bool = false) {
        guard loadIssued, let item, item.isCurrent(), !state.suspended,
              let session = boundSession, session === GCKCastContext.sharedInstance().sessionManager.currentCastSession,
              let client, session.remoteMediaClient === client, let status = client.mediaStatus else { return }
        let data = status.mediaInformation?.customData as? [String: Any]
        guard data?["vortxLoad"] as? String == item.owner.uuidString else {
            if state.owned {
                // Park this local video at our last accepted Cast position without interrupting
                // the other sender or starting a second player automatically.
                finish(resumeLocal: true, stopReceiver: false,
                       message: "The receiver is now playing different media.", playLocally: false)
            }
            return
        }
        if status.playerState == .idle {
            // EOF is not translated into the local player's completion/episode-advance path without the
            // existing asset/dwell/completion evidence. Save the last confirmed remote point, then return.
            if status.idleReason == .error {
                finish(resumeLocal: true, stopReceiver: false,
                       message: "The receiver could not play this video. Try an SDR MP4 or HLS source.")
            } else if state.owned || status.idleReason == .cancelled || status.idleReason == .interrupted {
                finish(resumeLocal: true, stopReceiver: false, message: nil)
            }
            return
        }
        guard [.playing, .paused, .buffering].contains(status.playerState) else { return }
        let caption = captionAction(item, status: status, current: item.currentCaption())
        if !state.owned {
            let uptime = ProcessInfo.processInfo.systemUptime
            guard GoogleCastStartPolicy.canTransfer(playing: status.playerState == .playing,
                paused: status.playerState == .paused, currentReceipt: policy.owner == item.owner),
                !finishUnconfirmedCaption(at: uptime),
                sharedLoadReady(caption, item: item, status: status, client: client, at: uptime) else { return }
            state.owned = true; state.connecting = false
            item.takeOver()
        }
        if state.caption != caption { state.caption = caption }
        if state.choosingCaption, caption == .active || caption == .off || caption == .unavailable {
            clearCaptionRequest()
        }
        if status.playerState == .playing || status.playerState == .paused {
            receivedPlayableState = true; loadDeadline = nil
            state.paused = status.playerState == .paused
            policy.observePaused(state.paused, freshAfterAcknowledgement:
                freshStatus && pauseAckStatusSequence.map { statusSequence > $0 } == true)
        }
        if status.playerState != .buffering, policy.sample(owner: item.owner, position: client.approximateStreamPosition(),
                         duration: status.mediaInformation?.streamDuration ?? 0) {
            state.position = policy.confirmedPosition; state.duration = policy.duration
            if policy.pendingSeek == nil { seekingUntil = nil }
            if Date().timeIntervalSince(progressAt) >= 5 {
                progressAt = Date(); item.progress(policy.confirmedPosition, policy.duration)
            }
        }
    }
    private func finish(resumeLocal: Bool, stopReceiver: Bool, message: String?, playLocally: Bool? = nil) {
        let oldItem = item
        let owned = state.owned
        let returnPosition = policy.resumePosition
        let returnPlaying = playLocally ?? !(policy.pendingPaused ?? state.paused)
        let currentSession = GCKCastContext.sharedInstance().sessionManager.currentCastSession
        let echoedOwner = (client?.mediaStatus?.mediaInformation?.customData as? [String: Any])?["vortxLoad"] as? String
        let mayStopReceiver = loadIssued && boundSession === currentSession && client != nil
            && currentSession?.remoteMediaClient === client && echoedOwner == oldItem?.owner.uuidString
        // Before a receiver echoes our load, cancel the local request. A session whose media has been
        // replaced by another sender never grants us authority to stop that sender's new media.
        generation = UUID(); preparation?.cancel(); preparation = nil
        relay?.stop(); relay = nil
        // Canceling a sender GCKRequest is not a remote LOAD cancellation guarantee. Retain a bounded,
        // session-and-UUID-scoped observer for an unacknowledged direct load; a late echo is stopped only
        // through that exact session's client. It must never stop replacement media from another sender.
        let retirementSession = resumeCandidate ?? boundSession
        let retirementClient = resumeCandidate?.remoteMediaClient ?? client
        let watchLateEcho = !owned && (!mayStopReceiver || policy.initialCaptionPaused == false)
        if stopReceiver, loadIssued, watchLateEcho || resumeCandidate != nil,
           let oldItem, let retirementSession, let retirementClient {
            if client !== retirementClient, !retiredLoads.values.contains(where: { $0.client === retirementClient }) { retirementClient.add(self) }
            retiredLoads[oldItem.owner] = RetiredLoad(session: retirementSession, client: retirementClient,
                                                      owner: oldItem.owner, expires: Date().addingTimeInterval(120))
        }
        if let client, !retiredLoads.values.contains(where: { $0.client === client }) { client.remove(self) }
        client = nil
        retireRequestCallbacks()
        boundSession = nil; pendingSession = nil; resumeCandidate = nil
        item = nil; preparedURL = nil; preparedType = nil; loadIssued = false; receivedPlayableState = false; seekingUntil = nil
        sharedAddress = nil; allowsCaptions = false
        loadDeadline = nil
        policy.retire(); state = State(message: message)
        if stopReceiver, mayStopReceiver { GCKCastContext.sharedInstance().sessionManager.endSessionAndStopCasting(true) }
        guard let oldItem, owned, oldItem.isCurrent() else { return }
        if resumeLocal {
            let callback = { if oldItem.isCurrent() { oldItem.returnLocal(returnPosition, returnPlaying) } }
            if UIApplication.shared.applicationState == .active { callback() }
            else { pendingLocalReturn = callback }
        }
    }

    private func retireRequestCallbacks() {
        clearCaptionRequest()
        let previousLoad = loadRequest, previousTransport = transportRequest
        // Revoke identities before SDK cancellation can deliver an already queued callback.
        loadRequest = nil; loadRequestBinding = nil
        transportRequest = nil; transportRequestBinding = nil
        loadPauseGeneration = nil; transportPauseGeneration = nil; pauseAckStatusSequence = nil
        previousLoad?.delegate = nil; previousTransport?.delegate = nil
        previousLoad?.cancel()
        if !state.owned { previousTransport?.cancel() }
    }
    func requestDidComplete(_ request: GCKRequest) {
        if loadRequest === request {
            loadRequest = nil; loadRequestBinding = nil
            if let generation = loadPauseGeneration, policy.acknowledgePause(generation: generation) { pauseAckStatusSequence = statusSequence }
            loadPauseGeneration = nil
            observeStatus()
        } else if transportRequest === request {
            if let generation = transportPauseGeneration, policy.acknowledgePause(generation: generation) { pauseAckStatusSequence = statusSequence }
            transportRequest = nil; transportRequestBinding = nil; transportPauseGeneration = nil
        }
    }
    func request(_ request: GCKRequest, didFailWithError error: GCKError) {
        if captionRequest === request { clearCaptionRequest(failed: true); return }
        let currentLoad = loadRequest === request && loadRequestBinding == bindingGeneration
        let currentTransport = transportRequest === request && transportRequestBinding == bindingGeneration
        guard !policy.suspended, currentLoad || currentTransport else { return }
        guard item?.isCurrent() == true else { retire(); return }
        let message = currentLoad
            ? "The receiver could not play this source. Try an SDR MP4 or HLS source."
            : "The receiver did not accept the playback control. Check the Cast connection."
        finish(resumeLocal: true, stopReceiver: true, message: cancelled(error) ? nil : message)
    }
    private func cancelled(_ error: Error) -> Bool {
        let castError = error as NSError
        return castError.domain == kGCKErrorDomain &&
            (castError.code == GCKErrorCode.cancelled.rawValue || castError.code == GCKErrorCode.launchRequestCancelled.rawValue)
    }
    private func observeRetiredLoads() {
        for (key, var retired) in Array(retiredLoads) {
            let status = retired.client.mediaStatus
            let owner = (status?.mediaInformation?.customData as? [String: Any])?["vortxLoad"] as? String
            if Date() >= retired.expires || owner == retired.owner.uuidString && status?.playerState == .idle {
                retiredLoads.removeValue(forKey: key)
                if client !== retired.client, !retiredLoads.values.contains(where: { $0.client === retired.client }) { retired.client.remove(self) }
            } else if owner == retired.owner.uuidString, Date() >= retired.nextStopAttempt,
                      retired.session === GCKCastContext.sharedInstance().sessionManager.currentCastSession,
                      retired.session.remoteMediaClient === retired.client {
                retired.client.stop()
                retired.nextStopAttempt = Date().addingTimeInterval(5)
                retiredLoads[key] = retired
            }
        }
        if !attached, retiredLoads.isEmpty { clock?.invalidate(); clock = nil }
    }
    func remoteMediaClient(_ client: GCKRemoteMediaClient, didUpdate mediaStatus: GCKMediaStatus?) {
        observeRetiredLoads()
        if self.client === client { statusSequence &+= 1; observeStatus(freshStatus: true) }
    }
    func sessionManager(_ sessionManager: GCKSessionManager, willStart session: GCKSession) {
        guard item?.isCurrent() == true, !loadIssued else { return }
        state.approval = nil; state.verifyingPreview = false
        pendingSession = session
    }
    func sessionManager(_ sessionManager: GCKSessionManager, didStart session: GCKSession) {
        guard !loadIssued, let session = session as? GCKCastSession, session === sessionManager.currentCastSession,
              pendingSession == nil || pendingSession === session, item?.isCurrent() == true else { return }
        bind(session); offerLoad()
    }
    func sessionManager(_ sessionManager: GCKSessionManager, willResume session: GCKSession) {
        if !loadIssued, state.approval != nil { retire(); return }
        guard loadIssued, let session = session as? GCKCastSession, item?.isCurrent() == true else { return }
        // This is an actual GCKSessionManagerListener callback. Tracking the attempt grants no media
        // authority: didResume readiness and the echoed load UUID are both required before bind.
        resumeCandidate = session
        state.suspended = true; policy.suspend(at: ProcessInfo.processInfo.systemUptime)
    }
    func sessionManager(_ sessionManager: GCKSessionManager, didResume session: GCKSession) {
        if !loadIssued, state.approval != nil { retire(); return }
        guard loadIssued, let session = session as? GCKCastSession, session === sessionManager.currentCastSession,
              let item, item.isCurrent() else { return }
        let resumedClient = session.remoteMediaClient
        let echoedOwner = (resumedClient?.mediaStatus?.mediaInformation?.customData as? [String: Any])?["vortxLoad"] as? String
        if state.owned, !policy.suspended, session === boundSession, resumedClient === client,
           echoedOwner == item.owner.uuidString {
            // A duplicate completion for the already-bound load must not reset a newer request's
            // binding or acknowledgement. A real pending attempt or changed pair still takes the gate below.
            observeStatus()
            return
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        resumeCandidate = session; state.suspended = true
        policy.didResume(session: session, client: session.remoteMediaClient, at: uptime)
        if finishExpiredReconnect(at: uptime) { return }
        if bindResumedCandidate(at: uptime) { observeStatus() }
        // Resume observes the matching receipt; it never reloads from a stale local playhead.
    }
    func sessionManager(_ sessionManager: GCKSessionManager, didSuspend session: GCKSession, with reason: GCKConnectionSuspendReason) {
        if !loadIssued, session === boundSession { retire(); return }
        guard loadIssued, session === boundSession else { return }
        state.suspended = true; policy.suspend(at: ProcessInfo.processInfo.systemUptime)
    }
    func sessionManager(_ sessionManager: GCKSessionManager, didEnd session: GCKSession, withError error: Error?) {
        if let candidate = resumeCandidate, candidate !== session, candidate === sessionManager.currentCastSession { return }
        guard session === boundSession || session === pendingSession || session === resumeCandidate else { return }
        guard item?.isCurrent() == true else { retire(); return }
        finish(resumeLocal: true, stopReceiver: false,
               message: error.map { !cancelled($0) } == true ? "The Cast connection ended. Playback stays on this device." : nil)
    }
    func sessionManager(_ sessionManager: GCKSessionManager, didFailToStart session: GCKSession, withError error: Error) {
        guard session === pendingSession else { return }
        guard item?.isCurrent() == true else { retire(); return }
        finish(resumeLocal: false, stopReceiver: false, message: cancelled(error) ? nil :
            GoogleCastStartPolicy.timeout(attemptedConnection: true, loadIssued: false))
    }
}
#endif
