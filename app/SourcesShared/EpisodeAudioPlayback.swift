import Foundation

/// Use an unlabelled track only for an installed release at the exact episode
/// already admitted by the source picker. A display name cannot prove ownership.
@MainActor extension EpisodeSourceOwner {
    func confirmsMember(_ release: WatchedRelease, row: CoreStream?, url: URL?,
                        meta: PlaybackMeta?, ref: DebridPlaybackRef?, providers: DebridProviderSnapshot?,
                        receipt: EpisodeSourceReceipt?) -> Bool {
        guard isCurrent,
              let row, let url, let meta, row.behaviorHints?.bingeGroup == release.release,
              let base = installed.first(where: {
                  PlaybackInstallation.token(for: $0.base, profile: release.profile) == release.installation
              })?.base else { return false }
        if let ref {
            guard ref.url == url, ref.usenetRoute == nil,
                  let evidence = providers?.evidence(for: row), evidence.hash == ref.infoHash.lowercased(),
                  evidence.service == ref.service, evidence.owner.displayCurrent?() == true,
                  evidence.admits(row, revision: DebridKeys.shared.revision) else { return false }
            return release.permitsUnlabelledCachedAudio(row, base: base, season: meta.season,
                episode: meta.episode, cachedHashes: [evidence.hash])
        }
        if receipt?.confirmsIssuedResolution(row, url: url, meta: meta) == true { return true }
        return release.permitsUnlabelledAudio(row, url: url, base: base,
            season: meta.season, episode: meta.episode)
    }
}
