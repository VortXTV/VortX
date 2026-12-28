import AVFoundation
import CryptoKit
import Foundation

/// An in-memory offer for a single mounted progressive file. The archive receives only the
/// catalog identity, display title, measured size and a local file identity.
struct OfflineSource: Equatable, Sendable {
    private let url: URL
    private let meta: PlaybackMeta
    private let expectedDuration: Double
    let estimatedBytes: Int64?
    var container: String { url.pathExtension.lowercased() }

    init?(stream: CoreStream, meta: PlaybackMeta, mounted: URL, duration: Double) {
        guard duration.isFinite, duration > 0, let raw = stream.url, raw.utf8.elementsEqual(mounted.absoluteString.utf8),
              !stream.blocksOfflineCopy, stream.requestHeaders == nil, stream.behaviorHints?.proxyHeaders == nil,
              stream.infoHash == nil, stream.archive == nil, stream.fileIdx == nil, stream.sources == nil,
              stream.externalUrl == nil, stream.ytId == nil, stream.vortxProvider == nil,
              stream.nzbUrl == nil, stream.nzbUrls == nil, stream.servers == nil, stream.fileMustInclude == nil,
              stream.mediaServerPlaybackURL == nil, stream.mediaServerSelectionID == nil,
              stream.mediaServerLinkedFile == nil, stream.mediaServerEditionDigest == nil,
              stream.mediaServerGrantRevision == nil, stream.mediaServerResumeID == nil,
              stream.communityPlaybackGrant == nil, stream.installedServiceID == nil, stream.indexerEvidence == nil,
              Self.permits(mounted), Self.permits(meta) else { return nil }
        if let hint = stream.behaviorHints?.filename,
           ["m3u8", "m3u", "mpd", "ism"].contains((hint as NSString).pathExtension.lowercased()) { return nil }
        if let bytes = stream.behaviorHints?.videoSize, bytes <= 0 || bytes > Int64.max / 2 { return nil }
        self.url = mounted
        expectedDuration = duration
        self.meta = PlaybackMeta(libraryId: meta.libraryId, videoId: meta.videoId, type: meta.type,
                                 name: meta.name, poster: nil, season: meta.season, episode: meta.episode)
        estimatedBytes = stream.behaviorHints?.videoSize
    }

    private static func permits(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.port == nil, url.query == nil, url.fragment == nil,
              ReceiverURLPolicy.permits(url), let host = url.host?.lowercased(), host.last?.isLetter == true,
              ![".lan", ".home.arpa", ".localdomain"].contains(where: host.hasSuffix),
              url.absoluteString.utf8.count <= 4096,
              ["mp4", "m4v", "mov"].contains(url.pathExtension.lowercased()),
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              path.replacingOccurrences(of: "%20", with: " ").rangeOfCharacter(from: CharacterSet(charactersIn: "%@=;\\?&#")) == nil,
              path.range(of: #"(?i)(?:^|/)(?:\.{1,2}|key|apikey|auth|token|signed|secret|password|credentials|[a-z0-9_-]{32,})(?:/|$)"#,
                         options: .regularExpression) == nil else { return false }
        return true
    }

    /// A catalog ID may include a namespace such as "tmdb:". Reject locators and recognizable
    /// credentials in both display names and identities before creating or accepting a receipt.
    static func safeTitle(_ title: String) -> Bool {
        let locator = #"(?i)://|www\.|[/\\]|\b(?:https?|ftps?|sftp|file|data|blob|content|magnet|ipfs|urn|rtsp|rtmp|smb|javascript|mailto|url|uri|tel)\s*:"#
        let credential = #"(?i)(?:token|auth(?:orization)?|password|secret|api[_-]?key|cookie|session[_-]?id|signature|bearer)\s*[:=]|bearer\s+"#
        return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && title.utf8.count <= 512 &&
            title.rangeOfCharacter(from: .controlCharacters) == nil &&
            title.range(of: locator, options: .regularExpression) == nil &&
            title.range(of: credential, options: .regularExpression) == nil
    }

    static func permits(_ meta: PlaybackMeta) -> Bool {
        guard [meta.libraryId, meta.videoId].allSatisfy({
            $0.range(of: #"^[A-Za-z0-9][A-Za-z0-9:._-]{0,255}$"#, options: .regularExpression) != nil
                && safeTitle($0)
        }), safeTitle(meta.name) else { return false }
        if meta.type == "movie" {
            return meta.season == nil && meta.episode == nil && meta.videoId == meta.libraryId
        }
        guard meta.type == "series", let season = meta.season, let episode = meta.episode,
              season >= 0, episode > 0 else { return false }
        return meta.videoId == "\(meta.libraryId):\(season):\(episode)"
    }

    static func viewer(roster: String, binding: String) -> String {
        ServerOriginal.hex(SHA256.hash(data: Data("\(roster.utf8.count):\(roster)\(binding.utf8.count):\(binding)".utf8)))
    }

    func matchesTitle(_ copy: ServerSavedOriginal) -> Bool {
        copy.library == meta.libraryId && copy.video == meta.videoId
    }

    func receipt(viewer: String, id: UUID, bytes: Int64, duration: Double) -> ServerSavedOriginal {
        ServerSavedOriginal(id: id, viewer: viewer, edition: Self.viewer(roster: viewer, binding: id.uuidString),
                            library: meta.libraryId, video: meta.videoId, title: meta.name,
                            container: url.pathExtension.lowercased(), season: meta.season, episode: meta.episode,
                            resolution: nil, version: nil, bytes: bytes, saved: Date(), offlineDuration: duration)
    }

    /// A single deliberate GET. The delegate disables credentials and cache, refuses redirects,
    /// and verifies the complete response length and free space before writing to a private file.
    func transfer(to staging: URL, current: @escaping @MainActor @Sendable () -> Bool,
                  authorize: @MainActor @Sendable () -> Bool = { true },
                  progress: @escaping @MainActor @Sendable (Int64, Int64?) -> Void) async throws -> (stamp: ServerOriginalStamp, duration: Double) {
        guard !Task.isCancelled, await current() else { throw CancellationError() }
        guard DebridPublicURLPolicy.permits(url) else { throw ServerOriginalFailure.denied }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let result = try await ServerOriginalRead(request: request, current: current, expected: estimatedBytes,
                                                 destination: staging, progress: { progress($0, nil) },
                                                 onLength: { progress(0, $0) }).run(authorize: authorize)
        guard !Task.isCancelled, await current(), let stamp = result.file,
              result.data.dropFirst(4).starts(with: Data("ftyp".utf8)) else { throw ServerOriginalFailure.changed }
        let asset = AVURLAsset(url: staging, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
        ])
        let (playable, protected, duration) = try await asset.load(.isPlayable, .hasProtectedContent, .duration)
        // The same path can later serve a preview or a denial clip. Allow only timestamp rounding.
        guard playable, !protected, duration.seconds.isFinite, duration.seconds > 0,
              abs(expectedDuration - duration.seconds) <= min(1, expectedDuration * 0.02),
              try await !asset.loadTracks(withMediaType: .video).isEmpty, !Task.isCancelled,
              await current(), ServerOriginalStamp(staging) == stamp else { throw ServerOriginalFailure.changed }
        return (stamp, duration.seconds)
    }
}

struct OfflineInventorySize {
    private(set) var known: Int64? = 0
    private(set) var unknown = 0

    init(_ counts: [Int64?]) {
        for count in counts {
            guard let count, count > 0 else { unknown += 1; continue }
            guard let total = known, total <= Int64.max - count else { known = nil; continue }
            known = total + count
        }
    }
}
