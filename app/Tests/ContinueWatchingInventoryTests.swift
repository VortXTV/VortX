import Foundation

/// Decode the provider envelope and the episode flags through the real app types.
@main private enum ContinueWatchingInventoryTests {
    static func main() throws {
        typealias Object = [String: Any]
        func decode(meta: Object = [:], video: Object = [:]) throws -> CoreMetaItem {
            let episode: Object = ["id": "t:1:1", "season": 1, "episode": 1, "released": "2026-03-25"]
            let base: Object = ["id": "t", "name": "Synthetic", "type": "series",
                                "videos": [episode.merging(video) { _, new in new }]]
            let data = try JSONSerialization.data(withJSONObject: base.merging(meta) { _, new in new })
            return try JSONDecoder().decode(CoreMetaItem.self, from: data)
        }
        let allowed = try decode(meta: ["complete": true], video: ["available": true])
        precondition(CWAirInventory(meta: allowed) != nil)
        var count = 0
        for key in ["behaviorHints", "behavior_hints"] {
            for evidence: Object in [["season": 3], ["episode_number": 7], ["show_id": "other"], ["id": "wrong"],
                                     ["is_live": true], ["is_scheduled": true], ["has_scheduled_videos": true]] {
                let episode = try decode(video: [key: evidence])
                precondition(CWAirInventory(meta: episode) == nil)
                precondition(episode.videos?.first?.labelScope.allows("t") == false)
                count += 2
            }
            let episode = try decode(video: [key: ["season": 1, "episodeNumber": 1, "parent_id": "t", "is_live": false] as Object])
            precondition(CWAirInventory(meta: episode) != nil)
        }
        for nested in [false, true] {
            func flags(_ value: Object) -> Object { nested ? ["behaviorHints": value] : value }
            for veto: Object in [
                ["live": true], ["isLive": true], ["hasScheduledVideos": true], ["scheduled": true],
                ["isLive": "no"], ["private": true], ["isPrivate": true], ["withdrawn": true],
                ["available": false], ["isAvailable": false], ["available": "yes"],
                ["partial": true], ["hasMore": true], ["complete": false], ["complete": "yes"]
            ] {
                let denied = try decode(meta: flags(veto))
                precondition(CWAirInventory(meta: denied) == nil, "Accepted title veto \(veto), hints \(nested)")
                precondition(!allowed.hasSamePresentation(as: denied))
                let episode = try decode(video: flags(veto))
                precondition(CWAirInventory(meta: episode) == nil, "Accepted episode veto \(veto), hints \(nested)")
                count += 2
            }
            for veto: Object in [
                ["isReleased": false], ["isSpecial": true], ["isTrailer": true], ["parentId": "other"],
                ["episodeId": "other"], ["partNumber": 2], ["type": "movie"]
            ] {
                let episode = try decode(video: flags(veto))
                precondition(CWAirInventory(meta: episode) == nil, "Accepted wrong episode \(veto)")
                count += 1
            }
        }
        print("PASS regular catalogue and \(count) provider vetoes from titles, episodes and behavior hints")
    }
}
