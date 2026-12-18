import Foundation

/// A batch chooses a ranked row for the viewer. Only a second direct address for
/// the same file from the same installation can be used if that transfer fails.
@MainActor
enum BatchDownloadMirror {
    static func find(for first: CoreStream, in remaining: ArraySlice<CoreStream>,
                     groups: [CoreStreamSourceGroup], episode: DebridEpisode?, language: String?) -> CoreStream? {
        guard let episode, let original = directURL(first),
              let origin = SourceOrigin.current(for: first, clicked: nil, groups: groups),
              groups.lazy.filter({ $0.id == origin.id }).count == 1,
              let hints = first.behaviorHints, let size = hints.videoSize, size > 0,
              let group = hints.bingeGroup, !group.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let filename = hints.filename, filename == original.lastPathComponent,
              let floor = StreamRanking.episodeFile(first).height,
              WatchedRelease.matchesEpisode(first, season: episode.season, episode: episode.episode) else { return nil }
        let signature = StreamRanking.signature(first)
        let quality = StreamRanking.knownResolution(signature) ?? floor
        let audio = Set(StreamRanking.languageCodesAdvertised(in: signature))
        return remaining.first { candidate in
            guard let next = candidate.behaviorHints, next.bingeGroup == group,
                  next.filename == filename, next.videoSize == size,
                  next.videoHash?.lowercased() == hints.videoHash?.lowercased(),
                  candidate.installedServiceID == first.installedServiceID,
                  let url = directURL(candidate), url != original, url.lastPathComponent == filename,
                  url.host == original.host, url.port == original.port,
                  SourceOrigin.current(for: candidate, clicked: nil, groups: groups) == origin,
                  WatchedRelease.matchesEpisode(candidate, season: episode.season, episode: episode.episode),
                  !StreamRanking.continuityLanguageMismatch(candidate, desired: language),
                  audio.isSubset(of: StreamRanking.languageCodesAdvertised(in: StreamRanking.signature(candidate)))
            else { return false }
            // A contrary row label must not hide behind a higher marketing or file tag.
            return [candidate.name, candidate.description, filename].compactMap { $0 }.allSatisfy { field in
                let label = field.lowercased()
                guard let height = StreamRanking.minimumEpisodeHeight(label) ?? StreamRanking.knownResolution(label) else { return true }
                return ChosenReleaseContinuityPolicy.meetsFloor(resolution: height, floor: quality)
                    && ChosenReleaseContinuityPolicy.meetsFloor(resolution: height, floor: floor)
            }
        }
    }

    /// Rechecked when the failed row is observed. No provider resolution, local
    /// listener, forwarded credentials or new torrent/Usenet job on this path.
    static func directURL(_ stream: CoreStream) -> URL? {
        guard let url = EpisodePreparationSelection(stream)?.url, url.scheme?.lowercased() == "https",
              stream.vortxProvider == nil, stream.mediaServerPlaybackURL == nil, stream.requestHeaders == nil,
              stream.installedServiceID.map({ InstalledDebridAccess.shared.selection($0) != nil }) ?? true,
              WatchedRelease.admitsDirectURL(url), !["m3u8", "mpd"].contains(url.pathExtension.lowercased()),
              !StreamRequestHeaderPolicy.isLocalPlaybackURL(url),
              !NativeDownloadOwner.isPersonalFile(url.absoluteString),
              StreamRanking.isCached(stream, StreamRanking.signature(stream)) else { return nil }
        return url
    }
}
