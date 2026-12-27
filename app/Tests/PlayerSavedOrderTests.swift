import Foundation

// Synthetic active draft list. Actual codec, queue candidates, authority checks and row matching run together.
@MainActor final class SavedPlaylistStore {
    static let shared = SavedPlaylistStore()
    struct Draft { let field: String }
    var visibleDrafts = [Draft]()
}

@main @MainActor private enum PlayerSavedOrderTests {
    static let core = CoreBridge.shared
    static let profile = UUID()
    static let aliases = ["tt00001", "tmdb:100"]
    static func item(_ id: String, _ name: String, type: String = "movie") -> PlaybackTitleQueuePolicy.Entry {
        .init(id: UUID(), candidate: .init(contentID: id, type: type, title: name)!)
    }

    static func main() async throws {
        let noAccount = await PlayerSavedOrder.load(matching: aliases)
        precondition(noAccount == nil)
        core.select(namespace: "a", profile: profile)
        let current = item("tmdb:movie:100", "Now")
        let other = item("tt00002", "Second")
        let first = item("tmdb:55", "First")
        for entries in [
            [current, item("tt00001", "Same")], [first, other],
            [current, other, item("tt00003", "Show", type: "series")],
            [current, other, item("private:fixture", "Local")],
            [current, other, item("tmdb:tv:77", "Wrong type")]
        ] {
            _ = try core.seed(.init(id: UUID(), name: "Not an order", entries: entries))
        }
        let invalid = await PlayerSavedOrder.load(matching: aliases)
        precondition(invalid == nil)
        let order = VortxNativePlaylist.Document(id: UUID(), name: "My watch order", entries: [
            first, item("tmdb:movie:55", "Duplicate"), current, item("tt00001", "Alias"), other
        ])
        let field = try core.seed(order)
        let result = await PlayerSavedOrder.load(matching: aliases)
        guard let row = result else { preconditionFailure("Missing supported movie order") }
        precondition(row.name == order.name && row.currentMovieID == current.candidate.contentID)
        precondition(row.movies.map(\.id) == ["tmdb:55", "tmdb:movie:100", "tt00002"])
        precondition(row.movies.map(\.name) == ["First", "Now", "Second"])
        precondition(row.movies.allSatisfy { $0.type == "movie" && $0.poster == nil })
        precondition(row.proof.isCurrent && row.proof.revalidate())
        SavedPlaylistStore.shared.visibleDrafts = [.init(field: field)]
        let editing = await PlayerSavedOrder.load(matching: aliases)
        precondition(editing == nil && !row.proof.revalidate())
        SavedPlaylistStore.shared.visibleDrafts = []
        // This write arrives before any published change hint. A stale gesture must still be discarded.
        try core.peerReplace(.init(id: order.id, name: "Updated", entries: [other, current]))
        precondition(!row.proof.revalidate())
        let replacement = await PlayerSavedOrder.load(matching: aliases)
        precondition(replacement?.name == "Updated")
        core.nativePlaylistChangeRevision += 1
        precondition(replacement?.proof.isCurrent == false)
        let fresh = await PlayerSavedOrder.load(matching: aliases)
        core.select(namespace: "a", profile: profile)
        precondition(fresh?.proof.isCurrent == false && fresh?.proof.revalidate() == false)
        let sameProfile = await PlayerSavedOrder.load(matching: aliases)
        core.select(namespace: "b", profile: profile)
        let foreign = await PlayerSavedOrder.load(matching: aliases)
        precondition(foreign == nil && sameProfile?.proof.revalidate() == false)
        core.select(namespace: "a", profile: profile)
        let original = await PlayerSavedOrder.load(matching: aliases)
        _ = try core.seed(.init(id: UUID(), name: "Another", entries: [current, first]))
        let ambiguous = await PlayerSavedOrder.load(matching: aliases)
        precondition(ambiguous == nil && original?.proof.revalidate() == false)
        core.select(namespace: "a", profile: UUID())
        let otherProfile = await PlayerSavedOrder.load(matching: aliases)
        precondition(otherProfile == nil)
        precondition(core.saveCalls == 0 && core.writes.isEmpty && core.budgetCalls == 0)
        print("Player saved order checks passed")
    }
}
