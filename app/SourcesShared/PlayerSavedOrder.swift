import Foundation

/// Read a committed list without opening Library or borrowing a queue/write context.
struct PlayerSavedOrder: Sendable {
    let name: String
    let movies: [MetaPreview]
    let currentMovieID: String
    let proof: Proof

    /// Only the owner fence crosses playback teardown. Register contents stay in the drawer.
    struct Authority: Sendable {
        let owner: NativePlaylistReceiptOwner
        let revision: UInt64
        let drafts: Set<String>

        @MainActor var isCurrent: Bool {
            ProfileStore.shared.activeID == owner.profileID &&
                CoreBridge.shared.nativePlaylistChangeRevision == revision &&
                CoreBridge.shared.nativePlaylistReceiptOwnerIsCurrent(owner) &&
                drafts == Set(SavedPlaylistStore.shared.visibleDrafts.map(\.field))
        }

        @MainActor func read() -> [String: VortxJSON]? {
            let core = CoreBridge.shared
            guard isCurrent, let target = try? core.captureNativePlaylistTarget() else { return nil }
            defer { core.retireNativePlaylistTarget(target) }
            guard target.profileID == owner.profileID,
                  let fields = try? core.nativePlaylistRegisters(target: target),
                  core.nativePlaylistTargetIsCurrent(target), isCurrent else { return nil }
            return fields
        }
    }

    struct Proof: Sendable {
        let authority: Authority
        fileprivate let fields: [String: VortxJSON]
        @MainActor var isCurrent: Bool { authority.isCurrent }

        // A committed edit or a second matching list may precede its main-queue change hint.
        @MainActor func revalidate() -> Bool { authority.read() == fields }
    }

    @MainActor static func load(matching aliases: [String]) async -> Self? {
        let core = CoreBridge.shared
        guard !Task.isCancelled, let owner = core.captureNativePlaylistReceiptOwner() else { return nil }
        let authority = Authority(owner: owner, revision: core.nativePlaylistChangeRevision,
                                  drafts: Set(SavedPlaylistStore.shared.visibleDrafts.map(\.field)))
        guard let fields = authority.read(), !fields.isEmpty else { return nil }
        let proof = Proof(authority: authority, fields: fields)
        guard let row = await Matcher.shared.match(aliases, proof: proof),
              !Task.isCancelled, proof.revalidate() else { return nil }
        return row
    }

    /// Decode bounded registers off the main actor. A second eligible list makes the order ambiguous.
    private actor Matcher {
        static let shared = Matcher()

        func match(_ aliases: [String], proof: Proof) -> PlayerSavedOrder? {
            let current = Set(aliases.compactMap { publicMovie($0) })
            guard !current.isEmpty else { return nil }
            var found: PlayerSavedOrder?
            for (field, register) in proof.fields {
                guard !Task.isCancelled else { return nil }
                guard !proof.authority.drafts.contains(field), let value = register["value"],
                      case .supported(let list) = VortxNativePlaylist.projection(field: field, value: value),
                      let order = order(list, current: current, proof: proof) else { continue }
                guard found == nil else { return nil }
                found = order
            }
            return found
        }

        private func publicMovie(_ id: String) -> String? {
            guard PlayerBrowsePolicy.publicID(id, type: "movie") else { return nil }
            return PlayerBrowsePolicy.comparisonID(id, type: "movie")
        }

        private func order(_ list: VortxNativePlaylist.Document, current: Set<String>,
                           proof: Proof) -> PlayerSavedOrder? {
            var seen = Set<String>()
            var movies = [MetaPreview]()
            var playing: String?
            for entry in list.entries {
                let item = entry.candidate
                guard item.type == "movie", let id = publicMovie(item.contentID) else { return nil }
                if current.contains(id) {
                    guard playing == nil else { continue }
                    playing = item.contentID
                } else if !seen.insert(id).inserted { continue }
                movies.append(.init(id: item.contentID, type: "movie", name: item.title,
                                    poster: nil, posterShape: nil, popularity: nil))
            }
            guard let playing, movies.count >= 2 else { return nil }
            return .init(name: list.name, movies: movies, currentMovieID: playing, proof: proof)
        }
    }
}
