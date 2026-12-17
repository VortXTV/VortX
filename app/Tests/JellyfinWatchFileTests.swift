import Foundation

@main @MainActor
private enum JellyfinWatchFileTests {
    static let user = String(repeating: "1", count: 32)
    static let item = String(repeating: "2", count: 32)
    static let show = String(repeating: "3", count: 32)
    static let title = "tt1234567"
    static var serverWatched = false
    static var local = JellyfinWatchMark(true)
    static var requests: [String] = []
    static var live = true
    static var refusals = 0
    static var mutate: ([String: Any]) -> [String: Any] = { $0 }
    static var policy: [String: Any] = ["IsDisabled": false, "EnableAllDevices": true, "EnableMediaPlayback": true]
    static var userID = user
    static var onItems = {}
    static var writes: [String] = []
    static var status = 200

    static func file(episode: Bool = false) -> JellyfinWatchFile {
        JellyfinWatchFile(user: user, device: "local", item: item, title: title, series: episode ? show : nil,
            season: episode ? 2 : nil, episode: episode ? 3 : nil, size: 800_000_000, durationMS: 1_200_000,
            version: "v1", container: "mkv")
    }

    static func transport(_ method: String, _ path: String) async -> Data? {
        requests.append(path)
        if path == "/Users/Me" {
            precondition(method == "GET")
            return try! JSONSerialization.data(withJSONObject: ["Id": userID, "Policy": policy])
        }
        if path == "/UserPlayedItems/\(item)?UserId=\(user)" {
            precondition(["POST", "DELETE"].contains(method))
            writes.append(method)
            guard status == 200 else { return nil }
            serverWatched = method == "POST"
            return Data()
        }
        precondition(method == "GET" && path.hasPrefix("/Items?UserId=\(user)&Ids=\(item)&"))
        precondition(path.contains("EnableUserData=true") && path.contains("EnableImages=false"))
        let data: [String: Any] = ["ItemId": item, "Played": serverWatched, "PlaybackPositionTicks": 0]
        let source: [String: Any] = ["Id": item, "Size": 800_000_000, "RunTimeTicks": 12_000_000_000, "Container": "mkv"]
        var row: [String: Any] = ["Id": item, "Type": "Movie", "ProviderIds": ["Imdb": title],
                                  "Etag": "v1", "PlayAccess": "Full", "MediaSources": [source], "UserData": data]
        row = mutate(row)
        onItems()
        return try! JSONSerialization.data(withJSONObject: ["Items": [row], "TotalRecordCount": 1])
    }

    static func expect(_ previous: Bool?, _ result: Bool?, episode: Bool = false) async {
        let actual = await file(episode: episode).sync(previous: previous, current: { live }, local: { local },
            apply: { before, mark in
                precondition(before == local)
                local = JellyfinWatchMark(mark)
                return true
            }, denied: { refusals += 1 }, request: transport)
        if result != actual { print("Unexpected watched state from Jellyfin"); exit(1) }
    }

    static func main() async {
        let episode = file(episode: true)
        precondition(episode.matches(title: title, video: "\(title):2:3", type: "series", season: 2, episode: 3, duration: 1200))
        precondition(!episode.matches(title: title, video: "\(title):2:4", type: "series", season: 2, episode: 3, duration: 1200))
        precondition(!episode.matches(title: title, video: "\(title):2:3", type: "series", season: 2, episode: 3, duration: 1195))
        live = false
        await expect(nil, nil)
        precondition(requests.isEmpty)
        live = true
        policy["EnableMediaPlayback"] = false
        await expect(nil, nil)
        policy["EnableMediaPlayback"] = true
        userID = show
        await expect(nil, nil)
        userID = user
        precondition(requests == ["/Users/Me", "/Users/Me"] && refusals == 2)
        for (key, value) in [("PlayAccess", "None"), ("Id", show), ("Etag", "replacement"), ("Type", "Episode")] {
            mutate = { var row = $0; row[key] = value; return row }
            await expect(nil, nil)
        }
        mutate = { var row = $0; row["MediaSources"] = ["cut A", "cut B"]; return row }
        await expect(nil, nil)
        mutate = { $0 }
        onItems = { live = false }
        await expect(nil, nil)
        precondition(writes.isEmpty)
        live = true
        onItems = {}
        status = 403
        await expect(nil, nil)
        status = 200
        await expect(nil, true)
        await expect(true, true)
        local = JellyfinWatchMark(false)
        await expect(true, false)
        precondition(writes == ["POST", "POST", "DELETE"])
        serverWatched = true
        mutate = { row in
            var row = row
            row["Type"] = "Episode"
            row["SeriesId"] = show
            row["ParentIndexNumber"] = 2
            row["IndexNumber"] = 3
            return row
        }
        await expect(false, true, episode: true)
        precondition(local.watched && writes.count == 3)
        await expect(true, true, episode: true)
        precondition(writes.count == 3)
        print("Jellyfin file validation and two-way exchange passed")
    }
}
