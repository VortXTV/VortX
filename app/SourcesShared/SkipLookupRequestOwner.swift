import Foundation
import CryptoKit

struct SkipLookupRequestOwner<Load: Hashable & Sendable>: Equatable, Sendable {
    let metaId: String
    private let videoId: String?
    let season: Int?
    let episode: Int?
    let durationSeconds: Double
    let durationMilliseconds: Int
    let sourceGeneration: Int
    let loadToken: Load

    static func usableMilliseconds(_ seconds: Double) -> Int? {
        guard seconds.isFinite, seconds > 0,
              let milliseconds = Int(exactly: (seconds * 1000).rounded(.towardZero)),
              milliseconds > 0 else { return nil }
        return milliseconds
    }

    init?(metaId: String, season: Int?, episode: Int?, durationSeconds: Double,
          sourceGeneration: Int, loadToken: Load?, videoId: String? = nil) {
        guard !metaId.isEmpty, let milliseconds = Self.usableMilliseconds(durationSeconds),
              let loadToken else { return nil }
        self.metaId = metaId
        self.videoId = videoId
        self.season = season
        self.episode = episode
        self.durationSeconds = durationSeconds
        durationMilliseconds = milliseconds
        self.sourceGeneration = sourceGeneration
        self.loadToken = loadToken
    }

    func canPublish(current: Self?, isCancelled: Bool) -> Bool { !isCancelled && self == current }

    func shouldStart(replacing current: Self?, previousTaskIsCancelled: Bool) -> Bool {
        self != current || previousTaskIsCancelled
    }

    var skipDBHintCacheKey: String? {
        SkipDBLookup(imdbId: metaId, season: season, episode: episode,
                     durationSeconds: durationSeconds)?.cacheKey
    }
}

/// Keep the public estimate reader and both direct providers on exactly the request's wire identity.
struct SkipDBLookup {
    let queryItems: [URLQueryItem]
    let cacheKey: String

    init?(imdbId: String, season: Int?, episode: Int?, durationSeconds: Double, customBase: String? = nil) {
        guard imdbId.range(of: #"^tt\d{7,8}$"#, options: .regularExpression) != nil,
              durationSeconds.isFinite else { return nil }
        var items = [URLQueryItem(name: "imdb_id", value: imdbId)]
        var coordinates = "none:none"
        if let season, let episode {
            items.append(URLQueryItem(name: "season", value: String(season)))
            items.append(URLQueryItem(name: "episode", value: String(episode)))
            coordinates = "\(season):\(episode)"
        }
        var duration = "none"
        if durationSeconds > 0 {
            guard let seconds = Int32(exactly: durationSeconds.rounded(.towardZero)) else { return nil }
            duration = String(seconds)
            items.append(URLQueryItem(name: "duration", value: duration))
        }
        let prefix: String
        if let customBase {
            // The base has already had its trailing slash removed. Keep distinct paths and nondefault ports.
            guard var parts = URLComponents(string: customBase), let scheme = parts.scheme?.lowercased(),
                  let host = parts.host?.lowercased() else { return nil }
            parts.scheme = scheme
            parts.host = host
            if (scheme == "https" && parts.port == 443) || (scheme == "http" && parts.port == 80) {
                parts.port = nil
            }
            guard let normalized = parts.string else { return nil }
            let digest = SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
            prefix = "customskip:v2:\(digest)"
        } else {
            prefix = "skipdb:v2"
        }
        queryItems = items
        cacheKey = "\(prefix):\(imdbId):\(coordinates):\(duration)"
    }
}
