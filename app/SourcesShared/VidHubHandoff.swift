import Foundation

/// One-way handoff. The receiving app fetches the video independently, so only
/// a public file can leave VortX. A successful open says nothing about progress.
enum VidHubHandoff {
    static let scheme = "open-vidhub"
    static let id = "vidhub"
    static let name = "VidHub"
    static var explanation: String {
        String(localized: "VidHub receives the public video address and starting position. Other sources stay in VortX. VidHub does not send progress back.")
    }

    @MainActor private static var allowsViewer: Bool {
        let profiles = ProfileStore.shared
        return !profiles.needsPicker && profiles.pickerPresentation().pinChallenge == nil &&
            profiles.active?.isKids == false && !ProfileStore.activeIsKids()
    }

    /// Reuse the direct-file admission for the exact source row. Never derive a
    /// shareable address from a proxy, personal library or resolved transfer.
    @MainActor static func canOffer(_ url: URL, source: CoreStream?) -> Bool {
        guard allowsViewer, let source, source.url == url.absoluteString,
              WatchPartyCatalog.directMedia(source, episode: false) == url,
              url.scheme == "https", url.query == nil, url.port == nil || url.port == 443,
              ReceiverURLPolicy.permits(url), let host = url.host?.lowercased(),
              ![".ts.net", ".arpa", ".corp", ".private", "."].contains(where: host.hasSuffix),
              host.last?.isLetter == true,
              SourceIndexContract.normalizePooledNonTorrentID(kind: "http", raw: url.absoluteString) == url.absoluteString,
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              url.absoluteString == "https://" + host + (url.port == nil ? "" : ":443") + path,
              ["mp4", "m4v", "mov", "mkv", "webm"].contains(url.pathExtension.lowercased())
        else { return false }
        // An anonymous 200 is not sufficient evidence. A path can itself be
        // an account credential. Only admit static media folders and a filename.
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count <= 5, parts.dropLast().allSatisfy({ folder in
            folder.range(of: #"\A(?:public|static|assets|media|videos?|movies?|films?|series|episodes?|files?|samples?|tt[0-9]{1,12}|s[0-9]{1,3}e[0-9]{1,4})\z"#,
                         options: [.regularExpression, .caseInsensitive]) != nil
        }), let name = parts.last?.removingPercentEncoding, !name.contains(".."),
           name.range(of: #"\A[\p{L}\p{N}][\p{L}\p{N} .()+_-]{0,159}\z"#, options: .regularExpression) != nil
        else { return false }
        return name.range(of: #"(?:^|[^a-z0-9])(?:token|auth|key|sig|signature|session|private|bearer|proxy)(?:$|[^a-z0-9])|[a-z0-9]{24}|[0-9a-f]{8}-[0-9a-f]{4}-"#,
                          options: [.regularExpression, .caseInsensitive]) == nil
    }

    /// VidHub's /play accepts seconds through one year. Zero is an explicit restart.
    private static func link(_ stream: URL, start: Double?, subtitle: ExternalSubtitle?) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "x-callback-url"
        components.path = "/play"
        var items = [URLQueryItem(name: "url", value: stream.absoluteString)]
        if let start, start.isFinite, (0...31_536_000).contains(start) {
            items.append(URLQueryItem(name: "position", value: String(start)))
        }
        if let subtitle { items.append(URLQueryItem(name: "sub", value: subtitle.url.absoluteString)) }
        components.queryItems = items
        // Some receivers read '+' as a space in a query. Preserve literal pluses.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    private static func isPublicFile(_ reply: PinnedHTTPClient.Response) -> Bool {
        let headers = reply.headers
        guard reply.statusCode == 200, let type = headers["content-type"]?.lowercased().split(separator: ";").first,
              type.hasPrefix("video/") || type == "application/octet-stream",
              !["set-cookie", "location", "content-location", "www-authenticate", "refresh", "authorization"]
                .contains(where: { headers[$0] != nil }) else { return false }
        let caching = headers["cache-control"]?.lowercased() ?? ""
        return !caching.contains("private") && !caching.contains("no-store") &&
            (headers["vary"].map { $0.lowercased() == "accept-encoding" } ?? true)
    }

    /// Only run the anonymous, public-peer HEAD after an explicit choice or
    /// saved preference. Never use the ordinary URLSession probe for this route.
    @MainActor @discardableResult
    static func open(_ stream: URL, source: CoreStream?, metadata: PlaybackMeta?, startSeconds: Double?,
                     subtitle: ExternalSubtitle?, isCurrent: @escaping @MainActor @Sendable () -> Bool,
                     installed: @escaping @MainActor () -> Bool,
                     launch: @escaping @MainActor (URL, @escaping @Sendable (Bool) -> Void) -> Void,
                     completion: @escaping @MainActor @Sendable (Bool) -> Void) -> Bool {
        #if CINEMA_UI_SMOKE_RENDERER
        completion(false)
        return false
        #else
        let viewer = InfuseReturnCoordinator.captureViewer()
        let current: @MainActor @Sendable () -> Bool = { !Task.isCancelled && viewer() && isCurrent() }
        guard current() else { return false }
        guard canOffer(stream, source: source), installed(),
              subtitle?.isFresh(at: Date().timeIntervalSinceReferenceDate) != false else {
            completion(false)
            return false
        }
        Task { @MainActor in
            guard current(), allowsViewer else { return }
            var start = startSeconds
            if start == nil, let metadata {
                start = await CoreBridge.shared.nativeResumeSeconds(for: metadata, target: .capture(core: CoreBridge.shared))
            }
            guard current(), allowsViewer else { return }
            var limits = PinnedHTTPClient.Limits()
            limits.timeout = 5
            limits.retryAfterSend = false
            let reply = try? await PinnedHTTPClient.execute(.init(url: stream, method: "HEAD"), limits: limits)
            guard current(), allowsViewer else { return }
            guard let reply, isPublicFile(reply), installed(),
                  subtitle?.isFresh(at: Date().timeIntervalSinceReferenceDate) != false,
                  let url = link(stream, start: start, subtitle: subtitle) else {
                completion(false)
                return
            }
            launch(url) { launched in
                Task { @MainActor in
                    guard current(), allowsViewer else { return }
                    completion(launched)
                }
            }
        }
        return true
        #endif
    }
}
