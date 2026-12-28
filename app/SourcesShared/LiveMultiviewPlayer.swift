#if !CINEMA_UI_SMOKE_RENDERER
import AVFoundation
import Foundation
import VideoToolbox

/// Each pane owns one local playback route. No source-list mutation, tracker,
/// recent channel, remote player, speculative fetch or external video handoff.
@MainActor
final class LiveMultiviewPlayer: LiveMultiviewOutput {
    let player = AVPlayer()
    private let channel: LiveGuideChannel
    private let resource: URL
    private let supplied: CoreMeta.LiveAllowance
    private var gateway: CommunityStreamGateway?
    private var media: LiveMultiviewMedia?
    private var asset: AVURLAsset?
    private var work: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var report: (@MainActor (LiveMultiviewSession.Event) -> Bool)?

    static func capacity() -> Int {
        let system = ProcessInfo.processInfo
        return LiveMultiviewPlayback.capacity(memory: system.physicalMemory, cores: system.activeProcessorCount,
            hardware: VTIsHardwareDecodeSupported(kCMVideoCodecType_H264), thermal: system.thermalState)
    }

    init?(channel: LiveGuideChannel, supplied: CoreMeta.LiveAllowance) {
        guard channel.isLinearStation,
              let resource = LiveMultiviewDirect.resource(manifest: channel.addonBase, type: channel.type, id: channel.id)
        else { return nil }
        self.channel = channel
        self.supplied = supplied
        self.resource = resource
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = true
    }

    func start(_ report: @escaping @MainActor (LiveMultiviewSession.Event) -> Bool) {
        guard work == nil else { return }
        self.report = report
        deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            _ = self?.report?(.failed(.unavailable))
        }
        work = Task { [weak self] in await self?.run() }
    }

    func setMuted(_ muted: Bool) {
        player.isMuted = muted
    }

    func stop() {
        report = nil
        player.isMuted = true
        work?.cancel()
        deadline?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        asset?.cancelLoading()
        asset = nil
        if let media { Task { await media.stop() } }
        media = nil
        gateway?.stop()
        gateway = nil
    }

    private func current() -> Bool { !Task.isCancelled && report?(.checkpoint) == true }

    private func run() async {
        do {
            guard current() else { return }
            let current: LiveMultiviewMedia.Current = { [weak self] in await self?.current() == true }
            let restrict: LiveMultiviewMedia.Restrict = { [weak self] in await self?.restrict($0) == true }
            var request = URLRequest(url: resource)
            VortXEdgeAuth.sign(&request)
            let response = try await LiveMultiviewMedia.fetch(.init(url: resource,
                headers: request.allHTTPHeaderFields ?? [:]), maximum: LiveMultiviewDirect.maximumDocument,
                current: current, restrict: restrict, supplied: supplied)
            guard self.current() else { return }
            guard let source = LiveMultiviewDirect.source(body: response.body, status: response.statusCode,
                headers: response.headers, type: channel.type, id: channel.id, supplied: supplied,
                onLimit: { _ = self.restrict($0) }) else {
                _ = report?(.failed(.unsupported))
                return
            }
            // Different signing parameters on the same feed cannot grant two slots.
            let key = LiveGuideChannel.digest(String(source.url.absoluteString.prefix { $0 != "?" }))
            guard report?(.direct(identity: key, limit: source.limit)) == true else { return }
            let media = LiveMultiviewMedia(root: source.url, current: current, restrict: restrict, supplied: source.budget,
                                           refused: { [weak self] in await self?.refused() })
            self.media = media
            let gateway = CommunityStreamGateway(streamOperation: { request, head, body in
                let response = try await media.load(request)
                guard await current() else { throw CancellationError() }
                try await head(.init(statusCode: response.statusCode, headers: response.headers))
                if request.method == "GET", await current() { try await body(response.body) }
            })
            self.gateway = gateway
            try await gateway.start()
            guard self.current() else { gateway.stop(); return }
            let route = try gateway.register(upstream: source.url)
            let asset = AVURLAsset(url: route)
            self.asset = asset
            let (playable, protected) = try await asset.load(.isPlayable, .hasProtectedContent)
            guard self.current() else { return }
            guard playable, !protected else { _ = report?(.failed(.unsupported)); return }
            let item = AVPlayerItem(asset: asset)
            item.preferredForwardBufferDuration = 6
            player.replaceCurrentItem(with: item)
            try await monitor(item, media: media)
        } catch {
            if current() { _ = report?(.failed(.unavailable)) }
        }
    }

    private func refused() { _ = report?(.failed(.unavailable)) }

    private func restrict(_ limit: Int) -> Bool { report?(.limit(limit)) == true }

    private func monitor(_ item: AVPlayerItem, media: LiveMultiviewMedia) async throws {
        var health = LiveMultiviewPlayback(now: ProcessInfo.processInfo.systemUptime)
        var started = false
        while current(), player.currentItem === item {
            guard !player.isExternalPlaybackActive, player.status != .failed, item.status != .failed else {
                _ = report?(.failed(.unavailable))
                return
            }
            if item.status == .readyToPlay {
                guard item.duration.isIndefinite else { _ = report?(.failed(.unsupported)); return }
                if !started {
                    #if os(iOS) || os(tvOS)
                    AVPlayerAudioSession.activateForMovie()
                    #endif
                    player.play()
                    started = true
                }
            }
            let verified = await media.verified
            guard current(), player.currentItem === item else { return }
            let state = health.poll(now: ProcessInfo.processInfo.systemUptime,
                advancing: player.timeControlStatus == .playing && item.presentationSize.width > 0,
                verified: verified, position: item.currentTime().seconds)
            switch state {
            case .playing:
                deadline?.cancel()
                _ = report?(.playing)
            case .waiting:
                if started { _ = report?(.buffering) }
            case .timedOut:
                _ = report?(.failed(.unavailable))
                return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
    }
}
#endif
