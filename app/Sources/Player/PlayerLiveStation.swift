import Foundation

extension LiveStationSession {
    // Material track changes retry the general preference. Keep a matching
    // station language in charge even when it never needed a selection command.
    func protectsAudio(_ tracks: [MPVTrack]) -> Bool {
        guard canRestore, settings.language != nil else { return false }
        let reject = TrackPreferences.current.rejectTerms
        let eligible = tracks.filter { !TrackSelector.isRejected($0, reject) }
        return LiveStationRestore.candidate(settings, tracks: eligible) != nil
    }

    /// Track discovery and the first frame can arrive in either order. A delayed
    /// audio list gets one chance to fulfil an outstanding language preference.
    func applySettings(to player: any PlayerEngine, viewer: PlaybackMutationTarget,
                       firstFrame: Bool, audioReady: Bool, manual: Bool, pending: String?,
                       revision: UInt64, selected: (String) -> Void) {
        guard viewer == navigation.owner, player.activeLoadToken == load, canRestore else { return }
        if firstFrame, let size = settings.size { player.setVideoSize(size) }
        if audioReady, settings.language != nil, (player as? AVPlayerEngineController)?.isRemuxMounted != true,
           player.activeLoadToken == load, canRestore {
            let reject = TrackPreferences.current.rejectTerms
            let tracks = player.audioAndSubtitleTracks().audio.filter { !TrackSelector.isRejected($0, reject) }
            if let id = audioChoice(tracks: tracks, manual: manual, pending: pending),
               let track = tracks.first(where: { $0.id == id }), player.activeLoadToken == load, canRestore {
                selected(track.lang)
                player.setAudioTrack(id)
            }
        }
        guard !delayApplied, let delay = settings.delay, player.activeLoadToken == load, canRestore,
              let control = PlayerAudioDelayControl(player: player, viewer: viewer, revision: revision) else { return }
        let seconds = Double(delay) / 10
        delayApplied = control.seconds == seconds ||
            control.restore(seconds, player: player, viewer: viewer, core: .shared, revision: revision,
                            current: { [weak self] in self?.canRestore == true })
    }
}
