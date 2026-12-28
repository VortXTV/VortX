import AVFoundation
import Combine
import Foundation

/// Local housekeeping must never enqueue a profile or settings upload.
@MainActor final class LiveWatchDeviceStorage: ObservableObject, LiveTVStorage {
    static let shared = LiveWatchDeviceStorage()
    @Published private(set) var revision = UUID()
    private let local = LiveTVDeviceStorage()

    func data(forKey key: String) -> Data? { local.data(forKey: key) }
    func containsValue(forKey key: String) -> Bool { local.containsValue(forKey: key) }
    func setData(_ data: Data?, forKey key: String) {
        VortXSyncManager.suppressHousekeeping { [local] in local.setData(data, forKey: key) }
        revision = UUID()
    }
}

extension LiveWatchTimeStore {
    init?(_ visit: WatchStatsModel.Visit) {
        guard visit.isCurrent, case .native(let viewer?) = visit.viewer.target else { return nil }
        self.init(storage: LiveWatchDeviceStorage.shared, profile: viewer.profileID, stamp: visit.viewer.stamp)
    }
}

/// The live board is already local. Reuse its provider-bound directory and
/// reevaluate all duplicate listings whenever the board or region changes.
@MainActor final class LiveWatchDirectory {
    private var cached: (id: UUID, region: String, channels: [String: LiveGuideChannel])?

    func channels() -> [String: LiveGuideChannel]? {
        let access = LiveStationAccess()
        guard access.allowsAlternatives, let board = access.catalogue else { cached = nil; return nil }
        let region = LiveViewerLease.region
        if let cached, cached.id == board.id, cached.region == region { return cached.channels }
        let directory = board.alternatives.directory(for: board.visible, hidden: CatalogPrefsStore.hidden(),
                                                     disabled: ProfileStore.activeDisabledAddons())
        let rows = CoreBridge.shared.liveBoardRows
        let refused = LiveViewerLease.refusedChannels(in: rows, region: region, single: true)
        let limits = LiveViewerLease.allowances(in: rows, installed: CoreBridge.shared.addons, singlePlayer: true)
        var channels: [String: LiveGuideChannel] = [:]
        for entry in directory.entries where !refused.contains(entry.id) && limits[entry.id]?.remaining != 0 {
            channels[entry.id] = entry.channel
        }
        guard access.allowsAlternatives, access.catalogue?.id == board.id else { cached = nil; return nil }
        cached = (board.id, region, channels)
        return channels
    }
}

/// Created only on the primary player's presentation. Neither the guide, a
/// recording, preview nor a multiview tile can start this clock.
@MainActor final class LiveWatchRecorder {
    private struct Mount: Equatable {
        let player: ObjectIdentifier
        let token: PlayerLoadToken
        let item: UInt64
        let seek: UInt64?
        let source: Int
    }
    private let session: LiveWatchSession<Mount>
    private let station: LiveGuideChannel
    private let installation: String

    init?(_ navigation: LiveChannelNavigation) {
        let channel = navigation.steps.current
        guard channel.isLinearStation, navigation.isCurrent, let visit = WatchStatsModel.Visit.current,
              visit.viewer.target == navigation.owner, let store = LiveWatchTimeStore(visit), store.hasData,
              let token = PlaybackInstallation.token(for: channel.addonBase, profile: navigation.registry.profileID)
        else { return nil }
        let directory = LiveWatchDirectory()
        guard let session = LiveWatchSession<Mount>(store: store, station: channel.stationKey, current: {
            visit.isCurrent && directory.channels()?[channel.stationKey] == channel
        }) else { return nil }
        self.session = session
        station = channel
        installation = token
    }

    func suspend() { session.suspend() }

    func observe(_ event: PlayerTimePositionEvent, player: (any PlayerEngine)?, meta: PlaybackMeta?,
                 stream: CoreStream?, selected: String?, groups: @autoclosure () -> [CoreStreamSourceGroup],
                 generation: Int, rate: Double, eligible: Bool) {
        guard eligible, event.transportSettled, let player, player.activeLoadToken == event.loadToken,
              FullscreenPlaybackGate.shared.activePlayers == 1, !WatchPartyLobby.shared.connected,
              PlaybackProblemViewer.inPlayer(player), let meta, meta.type == station.type,
              meta.videoId.utf8.elementsEqual(station.id.utf8), meta.libraryId.utf8.elementsEqual(station.id.utf8),
              let stream, !stream.isTorrent, !stream.isUsenet else { suspend(); return }
        #if os(iOS) && !CINEMA_UI_SMOKE_RENDERER
        let cast = GoogleCastManager.shared.state
        guard !cast.owned, !cast.connecting, !cast.suspended else { suspend(); return }
        #endif
        if let selected {
            guard selected == installation else { suspend(); return }
        } else {
            // Older launches may lack the opaque installation. Never infer it
            // from a station name, a URL or an ambiguous list of sources.
            guard let origin = SourceOrigin.current(for: stream, clicked: nil, groups: groups())?.engineBase,
                  origin.utf8.elementsEqual(station.addonBase.utf8) else { suspend(); return }
        }
        let native = player as? AVPlayerEngineController
        if let native {
            guard native.nativeMediaAdmission?() != false, native.player.timeControlStatus == .playing,
                  !native.player.isExternalPlaybackActive else { suspend(); return }
        }
        let mount = Mount(player: ObjectIdentifier(player), token: event.loadToken,
                          item: native?.currentItemGeneration ?? 0, seek: event.mpvSeekSettlement?.generation,
                          source: generation)
        session.sample(owner: mount, uptime: ProcessInfo.processInfo.systemUptime, wall: Date().timeIntervalSince1970,
                       position: event.seconds, rate: rate, eligible: true)
    }
}
