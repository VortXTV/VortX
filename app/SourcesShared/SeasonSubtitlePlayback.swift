import Combine
import Foundation

/// The sheet, deferred read and mounted track all belong to this physical load and viewer.
/// A load token alone cannot distinguish a replacement of the same media by a new renderer.
struct SeasonSubtitleAccess: Sendable {
    let capability: CoreBridge.NativePlaybackReadCapability
    let owner: PlayerSubtitleAlignmentOwner
    private let target: PlaybackMutationTarget
    private let admission: DownloadSubtitleLifetime
    let lifetime: SubtitlePoolClient.ContributionLoad
    let playerID: ObjectIdentifier
    let media: PlaybackMeta
    let episode: SeasonSubtitleBatch.Episode
    let store: SeasonSubtitleBatch.Store
    let slot: DownloadSubtitleFile
    let retirement = DownloadSubtitleLifetime()

    @MainActor
    init?(player: any PlayerEngine, media: PlaybackMeta, target: PlaybackMutationTarget,
          root: URL = DownloadSubtitleFile.applicationSupport) {
        let core = CoreBridge.shared
        guard media.type == "series", !media.libraryId.isEmpty, media.libraryId.utf8.count <= 1024,
              let episode = SeasonSubtitleBatch.Episode(id: media.videoId, season: media.season, number: media.episode),
              episode.consistent(with: media.libraryId),
              let load = player.activeLoadToken, let lifetime = player.captureSubtitleContributionLoad(for: load),
              let capability = core.captureNativePlaybackReadCapability(target),
              let grant = SceneCareAccess.seasonBinding(for: target),
              let owner = PlayerSubtitleAlignmentOwner.capture(core: core, target: target) else { return nil }
        self.capability = capability
        self.target = target
        admission = grant.lifetime
        self.owner = owner
        self.lifetime = lifetime
        self.playerID = ObjectIdentifier(player)
        self.media = media
        self.episode = episode
        store = .init(root: root, namespace: capability.binding.credential.namespace,
                      profile: capability.binding.profileID, roster: grant.roster, viewer: grant.viewer, series: media.libraryId)
        slot = store.slot(episode)
        guard viewerCurrent else { return nil }
    }

    var permitted: Bool {
        retirement.isCurrent && admission.isCurrent && lifetime.isCurrent && capability.permitsSeasonSubtitles()
            && LegacyWatchOwnership.applicationEpochIsCurrent(owner.applicationEpoch)
    }

    @MainActor var viewerCurrent: Bool {
        let profiles = ProfileStore.shared
        return permitted && SceneCareAccess.seasonBinding(for: target)?.lifetime === admission
            && !profiles.needsPicker && profiles.pickerPresentation().pinChallenge == nil
            && profiles.activeID == capability.binding.profileID && profiles.active?.isKids == false
            && !ProfileStore.activeIsKids()
    }

    /// A device's downloads can be shared between adults. Only the confirmed account's
    /// completed records supply episode metadata to a private subtitle review.
    @MainActor func downloadedEpisodes(_ records: [DownloadRecord]) -> [SeasonSubtitleBatch.Episode] {
        guard viewerCurrent, case .account(let account) = capability.binding.credential.scope else { return [] }
        return records.compactMap { record in
            guard record.state == .completed, record.ownerUnknown != true, record.queuedSignedOut != true,
                  record.heldForOwner != true, record.ownerAccountID == account.uuidString.lowercased() else { return nil }
            let target = record.playbackMeta
            guard target.type == media.type, target.libraryId.utf8.elementsEqual(media.libraryId.utf8) else { return nil }
            return .init(id: target.videoId, season: target.season, number: target.episode)
        }
    }

    @MainActor func owns(_ player: (any PlayerEngine)?, media: PlaybackMeta?, target: PlaybackMutationTarget) -> Bool {
        guard let player else { return false }
        return ObjectIdentifier(player) == playerID && player.activeLoadToken == lifetime.token && media == self.media
            && media?.libraryId.utf8.elementsEqual(self.media.libraryId.utf8) == true
            && media?.videoId.utf8.elementsEqual(self.media.videoId.utf8) == true
            && capability.owns(target) && viewerCurrent
    }
}

@MainActor
final class SeasonSubtitlePlayback: ObservableObject {
    struct Review: Identifiable {
        let id = UUID()
        let access: SeasonSubtitleAccess
        let season: SeasonSubtitleBatch.Season
        let current: @MainActor () -> Bool
        let use: @MainActor (_ explicit: Bool) -> Bool
    }

    @Published var review: Review?
    private var attempted: (access: SeasonSubtitleAccess, revision: UInt64)?
    // A new read can fail or be vetoed while its predecessor is still on the screen.
    private var mounted: SeasonSubtitleAccess?
    private var read: Task<Void, Never>?
    var isReading: Bool { read != nil }

    func cancel() {
        review?.access.retirement.retire()
        review = nil
        mounted?.retirement.retire()
        mounted = nil
        attempted?.access.retirement.retire()
        read?.cancel()
        read = nil
        attempted = nil
    }

    /// A late catalogue response can contradict a copy restored before metadata arrived.
    func reconcileInventory(_ inventory: @MainActor (SeasonSubtitleAccess) -> SeasonSubtitleBatch.Season?) {
        if let review, inventory(review.access) != review.season {
            review.access.retirement.retire()
            self.review = nil
        }
        if let mounted, inventory(mounted) == nil {
            mounted.retirement.retire()
            self.mounted = nil
        }
        guard let attempted, inventory(attempted.access) == nil else { return }
        attempted.access.retirement.retire()
        read?.cancel()
        read = nil
        self.attempted = nil
    }

    /// Reserve the automatic path while reading. A miss releases it exactly once to the usual
    /// fallback, which can be called again as the external inventory arrives.
    func restore(_ access: SeasonSubtitleAccess, explicit: Bool,
                 current: @escaping @MainActor () -> Bool,
                 accepts: @escaping @MainActor (String) -> Bool,
                 mount: @escaping @MainActor (DownloadSubtitleFile.Saved, UInt64) -> Bool,
                 failed: @escaping @MainActor () -> Void) -> Bool {
        guard current(), let revision = access.slot.revision else { return false }
        if !explicit, let previous = attempted, previous.revision == revision,
           previous.access.playerID == access.playerID, previous.access.lifetime.token == access.lifetime.token,
           previous.access.permitted, previous.access.slot == access.slot { return isReading }
        if read != nil { attempted?.access.retirement.retire() }
        read?.cancel()
        attempted = (access, revision)
        read = Task { @MainActor [weak self] in
            let saved = await Task.detached(priority: .userInitiated) {
                try? access.slot.load(permitsUse: { access.permitted })
            }.value
            guard let self, !Task.isCancelled, self.attempted?.access.retirement === access.retirement else { return }
            self.read = nil
            guard current(), access.viewerCurrent else { return }
            guard access.slot.revision == revision, let saved, saved.file.source.permitsUse(), explicit || accepts(saved.language) else {
                failed()
                return
            }
            guard mount(saved, revision), self.attempted?.access.retirement === access.retirement else {
                access.retirement.retire()
                return
            }
            if self.mounted?.retirement !== access.retirement { self.mounted?.retirement.retire() }
            self.mounted = access
        }
        return true
    }
}
