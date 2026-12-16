/// Read the native projection, excluding badges derived from a series or an outside tracker.
enum JellyfinWatchHistory {
    static func read(_ state: VortxJSON?, title: String, video: String, type: String) -> JellyfinWatchMark? {
        guard let state, case .object(let titles) = state["watchedTitles"],
              case .object(let episodes) = state["watchedVideoIdsByTitle"],
              case .object(let points) = state["resumeById"] else { return nil }
        let movie = type == "movie"
        guard movie ? title == video : type == "series" && titles[video] == nil && episodes[video] == nil else { return nil }
        for (other, videos) in episodes {
            guard let ids = videos.array else { return nil }
            if other != title, ids.contains(.string(video)) { return nil }
        }
        for group in ["history", "continueWatching"] {
            guard let rows = state[group]?.array else { return nil }
            for row in rows {
                if row["metaId"] == .string(title), let kind = row["type"], kind != .null, kind != .string(type) {
                    return nil
                }
                if row["videoId"] == .string(video), row["metaId"] != .string(title) { return nil }
            }
        }
        let watched: Bool
        if movie {
            guard episodes[title]?.array?.isEmpty != false,
                  let count = (titles[title] ?? .integer(0)).projectedUInt64 else { return nil }
            watched = count > 0
        } else {
            watched = episodes[title]?.array?.contains(.string(video)) ?? false
        }
        guard let point = points[video], point != .null else { return JellyfinWatchMark(watched) }
        guard let offset = point["offsetMs"]?.projectedUInt64.flatMap(Int64.init(exactly:)),
              let updated = point["updatedAt"]?.projectedUInt64.flatMap(Int64.init(exactly:)) else { return nil }
        return JellyfinWatchMark(watched, positionMS: offset, updatedAt: updated)
    }
}
