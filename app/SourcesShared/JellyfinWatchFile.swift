import Foundation

/// A verified, single-file selection. Never reconstructed from a library title or playback URL.
struct JellyfinWatchFile: Sendable {
    let user, device, item, title: String
    let series: String?
    let season, episode: Int?
    let size, durationMS: Int64
    let version: String
    let container: String?

    private var valid: Bool {
        func id(_ text: String) -> Bool {
            text.range(of: #"\A(?:[a-fA-F0-9]{32}|[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12})\z"#,
                       options: .regularExpression) != nil && text.contains { $0 != "0" && $0 != "-" }
        }
        guard id(user), id(item), size > 0, durationMS > 0, !version.isEmpty,
              title.range(of: #"\A(?:tt[0-9]{6,12}|tmdb:[1-9][0-9]{0,9})\z"#, options: .regularExpression) != nil,
              title.contains(where: { ("1"..."9").contains($0) }) else { return false }
        if let series { return id(series) && (season ?? 0) > 0 && (episode ?? 0) > 0 }
        return season == nil && episode == nil
    }

    func matches(title: String, video: String, type: String, season: Int?, episode: Int?, duration: Double) -> Bool {
        guard valid, title == self.title, season == self.season, episode == self.episode, duration > 0,
              abs(duration * 1000 - Double(durationMS)) <= 1000 else { return false }
        if let season, let episode {
            return type == "series" && video == "\(title):\(season):\(episode)"
        }
        return type == "movie" && video == title
    }

    private struct Viewer: Decodable {
        let Id: String
        let Policy: Access
        struct Access: Decodable {
            let IsDisabled, EnableMediaPlayback, EnableAllDevices: Bool
            let EnabledDevices: [String]?
        }
    }
    private struct Page: Decodable {
        let TotalRecordCount: Int
        let Items: [Row]
        struct Row: Decodable {
            let Id, `Type`, PlayAccess, Etag: String
            let UserId, SeriesId, VideoType: String?
            let ParentIndexNumber, IndexNumber, PartCount, MediaSourceCount: Int?
            let RunTimeTicks: Int64?
            let IsPlaceHolder, SupportsDirectPlay: Bool?
            let ProviderIds: [String: String]?
            let MediaSources: [File]
            let UserData: UserStatus
        }
        struct File: Decodable {
            let Id: String
            let Size, RunTimeTicks: Int64
            let PartCount: Int?
            let Container, VideoType, IsoType: String?
            let SupportsDirectPlay, RequiresOpening, RequiresClosing: Bool?
            let RequiredHttpHeaders: [String: String]?
        }
        struct UserStatus: Decodable {
            let ItemId: String
            let UserId, LastPlayedDate: String?
            let Played: Bool
            let PlaybackPositionTicks: Int64
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) -> T? {
        guard data.count <= 1_048_576, (try? VortxProfileOverlayWitness.decodeObject(json: data)) != nil else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func mark(_ data: Data) -> JellyfinWatchMark? {
        guard let page = decode(Page.self, data), page.TotalRecordCount == 1,
              page.Items.count == 1, let row = page.Items.first, row.Id == item,
              row.UserId == nil || row.UserId == user, row.PlayAccess == "Full", row.Etag == version,
              row.PartCount ?? 1 == 1, row.MediaSourceCount ?? 1 == 1, row.IsPlaceHolder != true,
              row.SupportsDirectPlay != false, row.VideoType ?? "VideoFile" == "VideoFile",
              row.RunTimeTicks.map({ $0 / 10_000 == durationMS }) ?? true,
              row.MediaSources.count == 1, let source = row.MediaSources.first, source.Id == item,
              source.Size == size, source.RunTimeTicks / 10_000 == durationMS,
              source.PartCount ?? 1 == 1, source.SupportsDirectPlay != false,
              source.RequiresOpening != true, source.RequiresClosing != true,
              source.IsoType == nil, source.VideoType ?? "VideoFile" == "VideoFile",
              source.RequiredHttpHeaders?.isEmpty != false, container == nil || container == source.Container,
              row.UserData.ItemId == item, row.UserData.UserId == nil || row.UserData.UserId == user,
              row.UserData.PlaybackPositionTicks >= 0, row.UserData.PlaybackPositionTicks / 10_000 < durationMS
        else { return nil }
        if let series {
            guard row.Type == "Episode", row.SeriesId == series, row.ParentIndexNumber == season,
                  row.IndexNumber == episode else { return nil }
        } else {
            let tmdb = title.hasPrefix("tmdb:")
            let ids = row.ProviderIds?.filter { $0.key.lowercased() == (tmdb ? "tmdb" : "imdb") }
            guard row.Type == "Movie", ids?.count == 1,
                  ids?.first?.value == (tmdb ? String(title.dropFirst(5)) : title) else { return nil }
        }
        return JellyfinWatchMark(row.UserData.Played, positionMS: row.UserData.PlaybackPositionTicks / 10_000,
                                  remoteStamp: row.UserData.LastPlayedDate)
    }

    @MainActor
    func sync(previous: Bool?, current: () -> Bool, local: () async -> JellyfinWatchMark?,
              apply: (JellyfinWatchMark, Bool) async -> Bool,
              denied: () -> Void = {},
              request: (String, String) async -> Data?) async -> Bool? {
        guard valid, current(), let me = await request("GET", "/Users/Me"), current(),
              let viewer = decode(Viewer.self, me) else { return nil }
        guard viewer.Id == user, !viewer.Policy.IsDisabled,
              viewer.Policy.EnableMediaPlayback, viewer.Policy.EnableAllDevices ||
                (!device.isEmpty && viewer.Policy.EnabledDevices?.contains(device) == true) else {
            denied()
            return nil
        }
        let path = "/Items?UserId=\(user)&Ids=\(item)&EnableUserData=true&EnableImages=false" +
            "&Limit=2&EnableTotalRecordCount=true&Fields=MediaSources,Etag,PlayAccess,ProviderIds"
        return await JellyfinWatchSync.reconcile(previous: previous, current: current, local: local, remote: {
            guard let data = await request("GET", path) else { return nil }
            return mark(data)
        }, apply: apply, send: { watched in
            await request(watched ? "POST" : "DELETE", "/UserPlayedItems/\(item)?UserId=\(user)") != nil
        })
    }
}
