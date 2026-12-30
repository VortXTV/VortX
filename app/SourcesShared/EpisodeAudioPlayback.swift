import Foundation

/// A provider result is usable only while the original cache owner and the selected file agree.
@MainActor enum EpisodeCacheWitness {
    static func hash(for row: CoreStream?, url: URL?, ref: DebridPlaybackRef?,
                     providers: DebridProviderSnapshot?) -> String? {
        guard let row, let url, let ref, ref.url == url, ref.usenetRoute == nil,
              ref.fileIdx == row.fileIdx, ref.installedServiceID == row.installedServiceID,
              let evidence = providers?.evidence(for: row), evidence.hash == ref.infoHash.lowercased(),
              evidence.service == ref.service, evidence.owner.displayCurrent?() == true,
              evidence.admits(row, revision: DebridKeys.shared.revision) else { return nil }
        return evidence.hash
    }

    // A transition keeps the identity of the resolved episode that was watched.
    // Recheck its service against the current account, never the failed replacement.
    static func watchedHash(for row: CoreStream, service: DebridService?,
                            providers: DebridProviderSnapshot?) -> String? {
        guard let service, let evidence = providers?.evidence(for: row),
              evidence.service == service, evidence.owner.displayCurrent?() == true,
              evidence.admits(row, revision: DebridKeys.shared.revision) else { return nil }
        return evidence.hash
    }

    static func eligibleHashes(in providers: DebridProviderSnapshot?, service: DebridService?) -> Set<String> {
        guard let providers else { return [] }
        guard let service else { return providers.hashes }
        guard providers.owner.displayCurrent?() == true, providers.revision == DebridKeys.shared.revision else { return [] }
        return providers.hashes.filter { providers.tags[$0] == service.poolProviderTag }
    }
}

/// Use an unlabelled track only for an installed release at the exact episode
/// already admitted by the source picker. A display name cannot prove ownership.
@MainActor extension EpisodeSourceOwner {
    // Selection has already put real matches and unlabelled copies first.
    // Once a file is playing, another label alone cannot justify abandoning it.
    func canPlayOtherMain(_ release: WatchedRelease, row: CoreStream?, url: URL?,
                          meta: PlaybackMeta?, ref: DebridPlaybackRef?, providers: DebridProviderSnapshot?,
                          receipt: EpisodeSourceReceipt?, preparedLaunch: Bool = false) -> Bool {
        guard let row, let meta, let url,
              confirmsMember(release, row: row, url: url, meta: meta, ref: ref, providers: providers,
                              receipt: receipt, preparedLaunch: preparedLaunch),
              release.matchesAudioFallback(row, watching: receipt?.directNext?.current,
                  issued: receipt?.confirmsIssuedResolution(row, url: url, meta: meta) == true) else { return false }
        guard let receipt else { return preparedLaunch }
        guard receipt.owner.isCurrent, receipt.videoID == meta.videoId else { return false }
        guard let target = receipt.directNext else { return true }
        return target.seriesID == meta.libraryId && target.season == meta.season && target.episode == meta.episode
            && target.current.behaviorHints?.bingeGroup == release.release
            && BingeAudioContinuityPolicy.canonical(target.audio) == BingeAudioContinuityPolicy.canonical(release.confirmedLanguage)
    }

    func confirmsMember(_ release: WatchedRelease, row: CoreStream?, url: URL?,
                        meta: PlaybackMeta?, ref: DebridPlaybackRef?, providers: DebridProviderSnapshot?,
                        receipt: EpisodeSourceReceipt?, preparedLaunch: Bool = false) -> Bool {
        guard isCurrent,
              let row, let url, let meta,
              let base = installed.first(where: {
                  PlaybackInstallation.token(for: $0.base, profile: release.profile) == release.installation
              })?.base else { return false }
        // Issued files can have their own group. Recheck the exact installation,
        // file, URL and any live provider evidence before accepting unknown audio.
        if let receipt, let target = receipt.directNext, target.issuedFreshResolution != nil {
            guard target.current.behaviorHints?.bingeGroup == release.release,
                  target.issuedInstallation == release.installation,
                  receipt.confirmsIssuedResolution(row, url: url, meta: meta) else { return false }
            if let ref {
                guard let hash = EpisodeCacheWitness.hash(for: row, url: url, ref: ref, providers: providers),
                      hash == row.infoHash?.lowercased(), target.peerCachedHashes.contains(hash),
                      target.currentCachedService == nil || target.currentCachedService == ref.service else { return false }
            } else if target.currentCachedService != nil ||
                        row.infoHash.map({ target.peerCachedHashes.contains($0.lowercased()) }) == true {
                return false
            }
            return true
        }
        if preparedLaunch, receipt == nil, ref == nil,
           release.confirmsPreparedMember(row, url: url, title: meta.name, season: meta.season, episode: meta.episode) {
            return true
        }
        guard row.behaviorHints?.bingeGroup == release.release else { return false }
        if let ref {
            guard let hash = EpisodeCacheWitness.hash(for: row, url: url, ref: ref, providers: providers)
            else { return false }
            return release.permitsUnlabelledCachedAudio(row, base: base, season: meta.season,
                episode: meta.episode, cachedHashes: [hash])
        }
        if let receipt, let target = receipt.directNext, receipt.videoID == meta.videoId,
           target.seriesID == meta.libraryId, target.season == meta.season, target.episode == meta.episode,
           release.admitsWatchedMember(row, url: url, base: base, watching: target.current,
                                        season: target.season, episode: target.episode, title: target.title) { return true }
        return release.permitsUnlabelledAudio(row, url: url, base: base,
            season: meta.season, episode: meta.episode)
    }
}

/// Silence a provisional load while the decoder enumerates or changes tracks.
/// This is a transient engine change, never a change to the viewer's preference.
@MainActor final class EpisodeAudioHold {
    private weak var player: (any PlayerEngine)?
    private var load: PlayerLoadToken?
    private var changedMute = false

    func begin(_ candidate: (any PlayerEngine)?, loadToken: PlayerLoadToken) {
        guard let candidate, candidate.activeLoadToken == loadToken else { return }
        if player === candidate, load == loadToken { return }
        finish()
        player = candidate
        load = loadToken
        guard candidate.replayMute == false else { return }
        changedMute = true
        candidate.setMuted(true)
    }

    func viewerChangedMute() { changedMute = false }

    func finish() {
        let engine = player, restore = changedMute
        player = nil
        load = nil
        changedMute = false
        // The mute is owned by the engine. A seek recovery can replace its
        // internal load token without replacing the engine or resetting mute.
        if restore, let engine, engine.replayMute == true {
            engine.setMuted(false)
        }
    }
}
