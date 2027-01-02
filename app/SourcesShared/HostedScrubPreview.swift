import Foundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// One viewer-supplied HTTPS origin, one canonical title and two fixed sibling files.
/// The WebVTT text never supplies a URL to the network stack.
struct HostedScrubPreview: Equatable, Sendable {
    let manifest: URL
    let sprite: URL
    let duration: Double
    let isEpisode: Bool
    private let edition: Edition

    /// A selected file, never a name, a URL or an unqualified season-pack hash. This stays local.
    struct Edition: Equatable, Sendable {
        fileprivate let key: String
        var localFingerprint: String { HostedScrubPreview.sha256(Data(key.utf8)) }

        init?(torrent: Bool, videoHash: String? = nil, videoSize: Int64? = nil,
              infoHash: String? = nil, fileIdx: Int? = nil) {
            func valid(_ value: String, length: Int) -> Bool {
                value.utf8.count == length && value.utf8.contains(where: { $0 != 48 }) &&
                    value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
            }
            if torrent {
                guard let infoHash, valid(infoHash, length: 40), let fileIdx, fileIdx >= 0,
                      Int32(exactly: fileIdx) != nil else { return nil }
                key = "torrent:\(infoHash.lowercased()):\(fileIdx)"
            } else {
                guard infoHash == nil, fileIdx == nil, let videoHash, valid(videoHash, length: 16),
                      let videoSize, videoSize > 0 else { return nil }
                key = "video:\(videoHash.lowercased()):\(videoSize)"
            }
        }
    }

    private static func sha256(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func origin(_ input: String) -> URL? {
        guard input.utf8.count <= 270, input.hasPrefix("https://") else { return nil }
        var authority = input.dropFirst(8)
        if authority.last == "/" { authority.removeLast() }
        let parts = authority.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, let host = parts.first, host.utf8.count <= 253 else { return nil }
        if parts.count == 2 {
            guard let port = UInt16(parts[1]), port != 0, String(port) == parts[1] else { return nil }
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1, let last = labels.last, last.lowercased() != "localhost",
              last.allSatisfy({ $0.isLetter }),
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                      label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
              }), let url = URL(string: "https://" + authority.lowercased()),
              url.host == host.lowercased() else { return nil }
        return url
    }

    init?(origin: URL, type: String, id: String, video: String, season: Int?, episode: Int?,
          duration: Double, edition: Edition) {
        guard Self.origin(origin.absoluteString) == origin,
              (9...12).contains(id.utf8.count), id.hasPrefix("tt"),
              id.dropFirst(2).utf8.allSatisfy({ (48...57).contains($0) }),
              duration.isFinite, (1...86_400).contains(duration) else { return nil }
        let folder: URL, name: String
        if type == "movie", video == id, season == nil, episode == nil {
            folder = origin.appendingPathComponent("movie")
            name = id
        } else if type == "series", let season, let episode,
                  (0...9999).contains(season), (1...99999).contains(episode),
                  video == "\(id):\(season):\(episode)" {
            folder = origin.appendingPathComponent("series").appendingPathComponent(id)
                .appendingPathComponent(String(season))
            name = String(episode)
        } else { return nil }
        self.duration = duration
        self.isEpisode = episode != nil
        self.edition = edition
        manifest = folder.appendingPathComponent(name + ".vtt")
        sprite = folder.appendingPathComponent(name + ".jpg")
    }

    struct Index: Sendable {
        let cues: [TrickplayTimelineCue]
        let columns: Int
        let tileWidth: Int
        let tileHeight: Int
        fileprivate let jpegSHA256: String

        func accepts(width: Int, height: Int) -> Bool {
            (1...8192).contains(width) && (1...8192).contains(height) &&
                width == tileWidth * columns && height == tileHeight * ((cues.count + columns - 1) / columns) &&
                TrickplayDownloadBudget.permitsSprite(width: width, height: height, frameCount: cues.count,
                                                     cols: columns, tileW: tileWidth, tileH: tileHeight)
        }
    }

    /// Require contiguous row-major coverage of the measured timeline. A close duration alone
    /// cannot distinguish two releases of the same length.
    func parse(_ data: Data) -> Index? {
        guard data.count <= TrickplayDownloadBudget.indexBytes,
              let raw = String(data: data, encoding: .utf8) else { return nil }
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
        let blocks = text.components(separatedBy: "\n\n")
        // Compare the server’s declared file with the stream’s metadata locally, then
        // bind the JPEG bytes to this particular index revision.
        let note = "NOTE VORTX-EDITION-V1 " + Self.sha256(Data(edition.key.utf8)) + " "
        guard (4...402).contains(blocks.count), blocks.first == "WEBVTT",
              blocks[1].hasPrefix(note), blocks[1].utf8.count == note.utf8.count + 64 else { return nil }
        let jpegSHA256 = String(blocks[1].dropFirst(note.count))
        guard jpegSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let prefix = sprite.lastPathComponent + "#xywh="
        let stamp = #"[0-9]{2}:[0-5][0-9]:[0-5][0-9]\.[0-9]{3}"#
        var columns = 0, tileWidth = 0, tileHeight = 0
        for block in blocks.dropFirst(2) {
            let lines = block.components(separatedBy: "\n")
            guard lines.count == 2, lines[0].utf8.count == 29,
                  lines[0].range(of: "^\(stamp) --> \(stamp)$", options: .regularExpression) != nil,
                  lines[1].hasPrefix(prefix) else { return nil }
            let values = lines[1].dropFirst(prefix.count).split(separator: ",", omittingEmptySubsequences: false)
            guard values.count == 4,
                  values.allSatisfy({ (1...4).contains($0.utf8.count) && $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  let x = Int(values[0]), let width = Int(values[2]), let height = Int(values[3]),
                  (1...640).contains(width), (1...360).contains(height) else { return nil }
            columns = max(columns, x / width + 1)
            tileWidth = width
            tileHeight = height
        }
        let count = blocks.count - 2
        guard columns <= count, let cues = TrickplayTimeline.parseVTT(
            text, frameCount: count, cols: columns, tileW: tileWidth, tileH: tileHeight
        ), cues.first?.start == 0, let last = cues.last,
           // File identity and the complete contiguous grid must already match.
           // Different decoders can round the final timestamp differently.
           SeekPreviewWindow.matchesDuration(duration, anchor: last.end, episode: isEpisode),
           zip(cues, cues.dropFirst()).allSatisfy({ pair in pair.0.end == pair.1.start }) else { return nil }
        let index = Index(cues: cues, columns: columns, tileWidth: tileWidth, tileHeight: tileHeight,
                          jpegSHA256: jpegSHA256)
        guard index.accepts(width: tileWidth * columns,
                            height: tileHeight * ((count + columns - 1) / columns)) else { return nil }
        return index
    }

    struct Sheet: Sendable {
        let image: CGImage
        let index: Index

        func crop(at time: Double, permitting: (Double, Double) -> Bool = { _, _ in true }) -> CGImage? {
            guard let cue = TrickplayTimeline.cue(at: time, parsedCues: index.cues, frameCount: index.cues.count,
                                                  legacyInterval: 0, cols: index.columns,
                                                  tileW: index.tileWidth, tileH: index.tileHeight),
                  permitting(cue.start, cue.end) else { return nil }
            return image.cropping(to: CGRect(x: cue.x, y: cue.y, width: cue.width, height: cue.height))
        }
    }

    func fetch(current: @MainActor @Sendable () -> Bool,
               read: @Sendable (URL, Int) async -> Data? = Self.read) async -> Sheet? {
        guard await current(), !Task.isCancelled,
              let vtt = await read(manifest, TrickplayDownloadBudget.indexBytes),
              !Task.isCancelled, let index = parse(vtt), await current(), !Task.isCancelled,
              let bytes = await read(sprite, TrickplayDownloadBudget.spriteBytes),
              bytes.count <= TrickplayDownloadBudget.spriteBytes, bytes.starts(with: [0xff, 0xd8, 0xff]),
              bytes.suffix(2).elementsEqual([0xff, 0xd9]), !Task.isCancelled, await current(),
              Self.sha256(bytes) == index.jpegSHA256,
              let source = CGImageSourceCreateWithData(bytes as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?, type == UTType.jpeg.identifier,
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              (properties[kCGImagePropertyOrientation as String] as? Int ?? 1) == 1,
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              index.accepts(width: width, height: height), !Task.isCancelled,
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              image.width == width, image.height == height, await current(), !Task.isCancelled else { return nil }
        return Sheet(image: image, index: index)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            urlSession(session, didReceive: challenge, completionHandler: completionHandler)
        }

        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            completionHandler(challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
                              ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }
    }

    static func responseBody(_ response: HTTPURLResponse, url: URL, limit: Int) -> TrickplayDownloadBody? {
        let mime = url.pathExtension == "vtt" ? "text/vtt" : "image/jpeg"
        guard response.statusCode == 200, response.url == url, response.mimeType == mime,
              response.value(forHTTPHeaderField: "Content-Range") == nil,
              (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
        else { return nil }
        return TrickplayDownloadBody(maximumBytes: limit, expectedContentLength: response.expectedContentLength)
    }

    private static func read(_ url: URL, limit: Int) async -> Data? {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.timeoutIntervalForResource = 6
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        request.httpShouldHandleCookies = false
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let mime = url.pathExtension == "vtt" ? "text/vtt" : "image/jpeg"
        request.setValue(mime, forHTTPHeaderField: "Accept")
        do {
            guard !Task.isCancelled else { return nil }
            let (stream, response) = try await session.bytes(for: request)
            guard !Task.isCancelled, let http = response as? HTTPURLResponse,
                  var body = responseBody(http, url: url, limit: limit) else { return nil }
            for try await byte in stream {
                guard !Task.isCancelled, body.append(byte) else { return nil }
            }
            guard http.expectedContentLength == -1 || Int64(body.data.count) == http.expectedContentLength else { return nil }
            return body.data
        } catch { return nil }
    }
}
