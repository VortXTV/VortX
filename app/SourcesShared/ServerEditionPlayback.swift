import Foundation

/// Resolve only a freshly authorised, unambiguous row. No server credentials or routes enter history.
@MainActor
final class ServerEditionPlayback {
    static let shared: ServerEditionPlayback = {
        #if os(tvOS)
        let location: FileManager.SearchPathDirectory = .cachesDirectory
        #else
        let location: FileManager.SearchPathDirectory = .applicationSupportDirectory
        #endif
        let storage = FileManager.default.urls(for: location, in: .userDomainMask).first.map {
            ServerEditionHistory(directory: $0.appendingPathComponent("ServerEditionHistory", isDirectory: true))
        }
        return ServerEditionPlayback(history: storage)
    }()

    private let history: ServerEditionHistory?
    init(history: ServerEditionHistory?) { self.history = history }

    private struct Selection {
        let id: UUID
        let owner: MediaServerOwner
        let server: UUID
        let ticket: ServerEditionHistory.Ticket
    }
    private var active: Selection?

    var available: Bool {
        history != nil && RemoteConfig.snapshot.isFeatureOn("serverSelection", default: true)
    }

    private func viewer(_ owner: MediaServerOwner) -> String? {
        guard owner == .current, case .native(let binding?) = owner.target else { return nil }
        return ServerEditionHistory.viewer(account: binding.credential.namespace, profile: binding.profileID.uuidString)
    }

    func enabled(_ owner: MediaServerOwner) -> Bool {
        guard let key = viewer(owner) else { return false }
        return history?.grant(for: key) != nil
    }

    func setEnabled(_ enabled: Bool, for owner: MediaServerOwner) -> Bool {
        guard !enabled || available, let key = viewer(owner), history?.setEnabled(enabled, for: key) == true else { return false }
        active = nil
        return true
    }

    private func video(_ meta: PlaybackMeta) -> String {
        ServerEditionHistory.video(type: meta.type, library: meta.libraryId, id: meta.videoId,
                                   season: meta.season, episode: meta.episode)
    }

    struct Automatic {
        let stream: CoreStream
        let isCurrent: @MainActor () -> Bool
    }

    /// Capture authority before returning the ranked choice. Resolution itself may suspend.
    /// Flatten the source list only when matching a remembered server version.
    func automatic(_ proposed: CoreStream, candidates: @autoclosure () -> [CoreStream], meta: PlaybackMeta?,
                   explicit: Bool, needsChoice: Bool) -> Automatic? {
        func bind(_ stream: CoreStream) -> Automatic {
            Automatic(stream: stream, isCurrent: launchAdmission(stream, meta: meta))
        }
        guard !explicit, proposed.mediaServerSelectionID != nil else { return bind(proposed) }
        guard available, let owner = MediaServerOwner.current, let key = viewer(owner), let meta, let history
        else { return needsChoice ? nil : bind(proposed) }
        let rows = candidates().filter { $0.mediaServerSelectionID != nil }
        switch history.preferred(viewer: key, video: video(meta), files: rows.map(\.mediaServerEditionDigest)) {
        case .none: return needsChoice ? nil : bind(proposed)
        case .unavailable: return nil
        case .match(let index):
            let chosen = rows[index]
            return selection(chosen, meta: meta) != nil ? bind(chosen) : nil
        }
    }

    enum Switch: Equatable { case carry, restart, refuse }

    func switching(from current: CoreStream?, to next: CoreStream, route: URL,
                   target: PlaybackMutationTarget, explicit: Bool) -> Switch {
        guard next.mediaServerSelectionID != nil || next.mediaServerPlaybackURL != nil else {
            guard current?.mediaServerPlaybackURL != nil else { return .carry }
            return explicit ? .restart : .refuse
        }
        guard let owner = MediaServerOwner.current, owner.target == target,
              owner.revision == next.mediaServerGrantRevision, next.mediaServerSelectionID != nil,
              let provider = next.vortxProvider, let server = UUID(uuidString: provider), owner.allows(server),
              route == next.mediaServerPlaybackURL,
              next.mediaServerLinkedFile != true || PlexMultipartGrant.admits(route, server: server, digest: next.mediaServerEditionDigest)
        else { return .refuse }
        if let file = next.mediaServerEditionDigest, current?.mediaServerEditionDigest == file { return .carry }
        return explicit ? .restart : .refuse
    }

    private func selection(_ stream: CoreStream, meta: PlaybackMeta) -> Selection? {
        guard stream.mediaServerSelectionID != nil, available,
              let owner = MediaServerOwner.current, owner.revision == stream.mediaServerGrantRevision,
              let key = viewer(owner), let provider = stream.vortxProvider, let server = UUID(uuidString: provider),
              owner.allows(server), let route = stream.mediaServerPlaybackURL,
              stream.mediaServerLinkedFile != true || PlexMultipartGrant.admits(route, server: server, digest: stream.mediaServerEditionDigest),
              let file = stream.mediaServerEditionDigest, !meta.libraryId.isEmpty, !meta.videoId.isEmpty,
              let ticket = history?.ticket(viewer: key, video: video(meta), file: file) else { return nil }
        return Selection(id: UUID(), owner: owner, server: server, ticket: ticket)
    }

    /// Local library and Continue Watching positions name a title. A link explicitly names a start time.
    static func permitsInitialOffset(for stream: CoreStream?, explicitLink: Bool) -> Bool {
        stream?.mediaServerPlaybackURL == nil || explicitLink
    }

    /// An awaited lookup may outlive a setting change. One grant cannot replace another mid-launch.
    func launchAdmission(_ stream: CoreStream, meta: PlaybackMeta?) -> @MainActor () -> Bool {
        guard let meta, let chosen = selection(stream, meta: meta) else { return { true } }
        let saved = history?.saved(chosen.ticket)
        return { [weak self] in
            guard let self else { return false }
            return chosen.owner == .current && self.selection(stream, meta: meta)?.ticket == chosen.ticket &&
                self.history?.saved(chosen.ticket) == saved
        }
    }

    static let retryMessage = String(localized: "Couldn’t check your saved position. Select this version again in Sources to retry.")

    /// Zero means no matching position. A failed or superseded check cannot authorize playback.
    func offset(_ stream: CoreStream, meta: PlaybackMeta?) async -> Double? {
        guard !Task.isCancelled else { return nil }
        guard let meta, let chosen = selection(stream, meta: meta), let point = history?.saved(chosen.ticket) else { return 0 }
        let proof = VortxNativeSession.ServerEdition(digest: chosen.ticket.edition, offset: point.offset,
                                                       duration: point.duration, updated: point.updated)
        let seconds = await CoreBridge.shared.nativeResumeSeconds(for: meta, target: chosen.owner.target, edition: proof)
        guard !Task.isCancelled, chosen.owner == .current, selection(stream, meta: meta)?.ticket == chosen.ticket,
              history?.saved(chosen.ticket) == point else { return nil }
        return seconds
    }

    /// Stamp the player copy only. A second tap on the same row must retire the first player's callbacks.
    func launch(_ stream: CoreStream, meta: PlaybackMeta?) -> CoreStream {
        active = meta.flatMap { selection(stream, meta: $0) }
        var result = stream
        result.mediaServerResumeID = active?.id
        return result
    }

    func progress(_ stream: CoreStream?, route: URL?, meta: PlaybackMeta, target: PlaybackMutationTarget,
                  position: Double, duration: Double) -> VortxNativeCoreFacade.EditionProgress? {
        guard let chosen = active, let stream, chosen.id == stream.mediaServerResumeID,
              chosen.owner.target == target, chosen.owner == .current, route == stream.mediaServerPlaybackURL,
              selection(stream, meta: meta)?.ticket == chosen.ticket,
              position >= 0, duration > 0, position * 1000 < Double(UInt64.max), duration * 1000 < Double(UInt64.max)
        else { return nil }
        let positionMS = UInt64(position * 1000), durationMS = UInt64(duration * 1000)
        return .init(id: meta.usesSeriesLifecycle ? meta.videoId : meta.libraryId) { [weak self] before, after in
            Task { @MainActor in
                guard let self, self.available, self.active?.id == chosen.id, chosen.owner.allows(chosen.server),
                      let prior = before == nil || before == .null ? 0 : before?["updatedAt"]?.projectedUInt64
                else { return }
                let point: ServerEditionHistory.Point?
                if after == nil || after == .null { point = nil }
                else {
                    guard let offset = after?["offsetMs"]?.projectedUInt64,
                          let length = after?["durationMs"]?.projectedUInt64,
                          let updated = after?["updatedAt"]?.projectedUInt64 else { return }
                    point = .init(offset: offset, duration: length, updated: updated)
                }
                self.history?.record(chosen.ticket, position: positionMS, duration: durationMS, before: prior, point: point)
            }
        }
    }
}
