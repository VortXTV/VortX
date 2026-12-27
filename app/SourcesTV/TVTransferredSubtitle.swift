import Foundation

/// An approved file belongs to one physical player and load. Off keeps that load's
/// identity for re-selection. Revocation reaches the renderer even while paused.
@MainActor
final class TVTransferredSubtitle {
    let file: TVSubtitleTransfer.File
    let presentation: UUID
    private weak var player: (any PlayerEngine)?
    private let load: PlayerLoadToken

    init(file: TVSubtitleTransfer.File, player: any PlayerEngine, load: PlayerLoadToken, presentation: UUID) {
        self.file = file
        self.presentation = presentation
        self.player = player
        self.load = load
    }

    func owns(_ track: Int, on current: any PlayerEngine) -> Bool {
        guard track >= 0, player === current, current.activeLoadToken == load, file.source.permitsUse() else { return false }
        if let mpv = current as? MPVMetalViewController { return mpv.isDownloadSubtitle(track: track, load: load) }
        if let av = current as? AVPlayerEngineController {
            return track == AVPlayerEngineController.externalSubtitleTrackID && av.externalLocalSubtitleID == file.source.identityURL
        }
        #if VORTX_AETHER_ENGINE
        if let engine = current as? AetherEngineController {
            return engine.isDownloadSubtitle(track: track, file: file.source.identityURL)
        }
        #endif
        return false
    }

    func selected(on player: (any PlayerEngine)?) -> Bool {
        guard let player else { return false }
        if player is AVPlayerEngineController {
            return player.tracks(ofType: "sub").contains { $0.selected && owns($0.id, on: player) }
        }
        return owns(player.primarySubtitleID, on: player)
    }

    func retire() {
        file.retire()
        guard let player, player.activeLoadToken == load else { return }
        (player as? MPVMetalViewController)?.withdrawExpiredDownloadSubtitle(load: load)
        (player as? AVPlayerEngineController)?.withdrawExpiredDownloadSubtitle(load: load, file: file.source.identityURL)
        #if VORTX_AETHER_ENGINE
        (player as? AetherEngineController)?.withdrawExpiredDownloadSubtitle(load: load, file: file.source.identityURL)
        #endif
    }
}
