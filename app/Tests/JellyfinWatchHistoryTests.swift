import Foundation

@main
enum JellyfinWatchHistoryTests {
    static let title = "tt1234567", video = "tt1234567:1:3"

    static func main() {
        var state: [String: VortxJSON] = [
            "watchedTitles": .object([title: .integer(2)]),
            "watchedVideoIdsByTitle": .object([title: .array([.string(video)])]),
            "resumeById": .object([video: .object(["offsetMs": .integer(2100), "updatedAt": .integer(4)])]),
            "history": .array([]), "continueWatching": .array([])
        ]
        func watch(_ id: String = video) -> JellyfinWatchMark? {
            JellyfinWatchHistory.read(.object(state), title: title, video: id, type: id == title ? "movie" : "series")
        }
        precondition(watch() == JellyfinWatchMark(true, positionMS: 2100, updatedAt: 4))
        precondition(watch("tt1234567:1:4") == JellyfinWatchMark(false))
        precondition(watch(title) == nil)
        state["watchedVideoIdsByTitle"] = .object([:])
        precondition(watch(title) == JellyfinWatchMark(true))
        state["history"] = .array([.object(["metaId":.string(title), "type":.string("series")])])
        precondition(watch(title) == nil)
        state["history"] = .array([.object(["metaId":.string("tt2222222"), "videoId":.string(video)])])
        precondition(watch() == nil)
        state["history"] = .array([])
        state["watchedVideoIdsByTitle"] = .object(["tt2222222":.array([.string(video)])])
        precondition(watch() == nil)
        state["watchedVideoIdsByTitle"] = .object([:])
        state["resumeById"] = .object([video:.object(["updatedAt":.integer(-2)])])
        precondition(watch() == nil)
        state["resumeById"] = nil
        precondition(watch() == nil)
        print("Jellyfin local movie and episode identity checks passed")
    }
}
