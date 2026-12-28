import Foundation
import CryptoKit

/// Network shares: folders on a NAS or computer that VortX browses and plays directly, without Plex or
/// Jellyfin. Two protocols, both plain HTTP so they need no extra library and play in either engine:
///   - WebDAV (Synology, QNAP, TrueNAS, Nextcloud, Windows and most NAS file services)
///   - a web server's folder listing (nginx autoindex, Apache, Caddy file_server, `python3 -m http.server`)
///
/// Everything in this file is pure (no network, no storage) so the parsing and the credential scoping are
/// tested directly. Android implements the same rules in `NetworkShares.kt`.
enum NetworkShareKind: String, Codable, CaseIterable, Sendable {
    case webdav
    case http
    /// Windows / Mac / NAS file sharing, browsed and played through the libsmbclient the player already links.
    case smb

    var label: String {
        switch self {
        case .webdav: return "WebDAV"
        case .http: return "Web folder"
        case .smb: return "SMB"
        }
    }
}

/// One saved share. Non-secret, kept on this device only; the password lives in the Keychain.
struct NetworkShare: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var kind: NetworkShareKind
    /// The share's root folder, normalized to end in "/".
    var url: String
    /// Empty when the share needs no login.
    var username: String
    var addedAt: Date

    var rootURL: URL? { URL(string: url) }
}

/// A folder or video inside a share.
struct NetworkShareEntry: Identifiable, Equatable, Sendable {
    let name: String
    let url: URL
    let isFolder: Bool
    let size: Int64?
    var subtitles: [NetworkShareSubtitle] = []
    var episode: NetworkShareEpisode?
    var matching: NetworkShareScan?

    var id: String { url.absoluteString }
    var isVideo: Bool { !isFolder && NetworkSharePolicy.isVideo(name) }
}

/// A listing hint only. No credentials or remote metadata enter the player menu.
struct NetworkShareSubtitle: Equatable, Sendable {
    let url: URL
    let label: String
    var language: String? = nil
    var role: String? = nil
}

/// One listing only. An inherited exclusion is checked independently by the
/// browser. A redirected listing may be browsed but cannot authorise matching.
struct NetworkShareDirectory: Sendable {
    private let entries: [NetworkShareEntry]
    let allowsMatching: Bool

    private let location: URL?

    init(_ entries: [NetworkShareEntry], direct: Bool = true, location: URL? = nil) {
        self.location = location
        self.entries = entries
        allowsMatching = direct && !NetworkSharePolicy.hasMarker(entries)
    }

    func rows(matching scan: NetworkShareScan?) -> [NetworkShareEntry] {
        let allowed = scan != nil && allowsMatching
        var rows = NetworkSharePolicy.visible(entries, matchingSubtitles: allowed)
        guard allowed, let scan else { return rows }
        guard let root = NetworkSharePolicy.folderComponents(scan.folder.root) else { return rows }
        let expected = root + scan.folder.components
        struct SeriesKey: Hashable {
            let anchor: NetworkShareFolder
            let series: Data

            init(_ episode: NetworkShareEpisode) {
                anchor = episode.anchor
                series = episode.series
            }
        }
        var episodes: [SeriesKey: [String: Int]] = [:]
        for i in rows.indices where rows[i].isVideo {
            let url = rows[i].url
            guard NetworkSharePolicy.isInside(url, root: scan.folder.root),
                  let parts = NetworkSharePolicy.folderComponents(url),
                  parts.dropLast().elementsEqual(expected) else {
                rows[i].subtitles = []
                continue
            }
            rows[i].matching = scan
            guard let episode = NetworkSharePolicy.episode(url, scan: scan) else { continue }
            episodes[SeriesKey(episode), default: [:]][episode.code, default: 0] += 1
            rows[i].episode = episode
        }
        let counts = episodes.mapValues { $0.values.filter { $0 == 1 }.count }
        for i in rows.indices {
            guard let episode = rows[i].episode else { continue }
            let key = SeriesKey(episode)
            if episodes[key]?[episode.code] == 1 {
                rows[i].episode?.count = counts[key] ?? 1
            } else {
                rows[i].episode = nil
            }
        }
        return rows
    }

    var visible: [NetworkShareEntry] { NetworkSharePolicy.visible(entries, matchingSubtitles: allowsMatching) }
}

/// Only generated from a listing the viewer opened. A row never carries a login.
struct NetworkMusicFile: Identifiable, Sendable {
    let share: NetworkShare
    let url: URL
    var id: String { url.absoluteString }
    var name: String { url.lastPathComponent }

    fileprivate init(share: NetworkShare, url: URL) {
        self.share = share
        self.url = url
    }
}

extension NetworkShareDirectory {
    func musicFiles(in folder: URL, share: NetworkShare, maxBytes: Int) -> [NetworkMusicFile] {
        guard allowsMatching, location == folder, share.kind != .smb, let root = share.rootURL,
              root.scheme?.lowercased() == "https", root.host?.isEmpty == false,
              root.hasDirectoryPath, folder.hasDirectoryPath, maxBytes > 0,
              NetworkSharePolicy.isInside(folder, root: root),
              let base = NetworkSharePolicy.folderComponents(root),
              let path = NetworkSharePolicy.folderComponents(folder), path.starts(with: base)
        else { return [] }
        let formats: Set<String> = ["aac", "aif", "aiff", "caf", "flac", "m4a", "mp3", "wav"]
        var seen: Set<Data> = []
        var result: [NetworkMusicFile] = []
        for entry in entries where !entry.isFolder {
            let url = entry.url
            guard !url.hasDirectoryPath, !entry.name.hasPrefix("."), entry.name.utf8.count <= 255,
                  formats.contains(url.pathExtension.lowercased()), entry.name == url.lastPathComponent,
                  entry.size.map({ $0 > 0 && $0 <= Int64(maxBytes) }) ?? true,
                  NetworkSharePolicy.isInside(url, root: root),
                  let parts = NetworkSharePolicy.folderComponents(url), let leaf = parts.last,
                  parts.dropLast().elementsEqual(path), seen.insert(leaf).inserted else { continue }
            result.append(NetworkMusicFile(share: share, url: url))
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct NetworkShareEpisode: Equatable, Sendable {
    let series: Data
    let title: String
    let code: String
    fileprivate let scanID: UUID
    fileprivate let anchor: NetworkShareFolder
    var count = 1

    var includesSeasonFolders: Bool { anchor.name == series }
}

/// A mount UUID alone cannot identify two different directories.
/// Compare whole decoded components, byte for byte.
private struct NetworkShareFolder: Hashable, Sendable {
    let share: UUID
    let root: URL
    var components: [Data]

    // Never infer relationships from translated labels, arbitrary siblings or fuzzy names.
    private static let season = try? NSRegularExpression(pattern: #"(?i)^(?:season[ ._-]+|s)([0-9]{1,3})$"#)

    var name: Data? { components.last ?? NetworkSharePolicy.folderComponents(root)?.last }

    var seasonFolder: (parent: Self, number: Int)? {
        guard let last = components.last, let folder = String(data: last, encoding: .utf8),
              let tag = Self.season?.firstMatch(in: folder, range: NSRange(folder.startIndex..., in: folder)),
              let number = Int((folder as NSString).substring(with: tag.range(at: 1))) else { return nil }
        return (Self(share: share, root: root, components: Array(components.dropLast())), number)
    }

    func anchor(series: Data, season: Int) -> Self {
        guard let location = seasonFolder, location.number == season, location.parent.name == series else { return self }
        return location.parent
    }

    func contains(_ other: Self) -> Bool {
        share == other.share && root == other.root && other.components.starts(with: components)
    }
}

struct NetworkShareScan: Hashable, Sendable {
    fileprivate let folder: NetworkShareFolder
    let id = UUID()
    var shareID: UUID { folder.share }
    var isRoot: Bool { folder.components.isEmpty }
    var isSeasonFolder: Bool { folder.seasonFolder != nil }
}

/// Stable identity is separate from the live owner epoch. Only a fresh, verified
/// listing may restore these local preferences. No account or share URLs go on disk.
struct NetworkShareMatchScope: Equatable {
    let share: UUID
    fileprivate let root: URL
    fileprivate let digest: Data
    static let maximumSize = 1_048_576

    var filename: String { digest.map { String(format: "%02x", $0) }.joined() + ".sealed" }

    init?(share: NetworkShare, account: String, profile: UUID) {
        guard !account.isEmpty, let url = share.rootURL, NetworkSharePolicy.isInside(url, root: url),
              NetworkSharePolicy.folderComponents(url) != nil else { return nil }
        self.share = share.id
        root = url
        let fields = ["share-series-v1", account, profile.uuidString, share.id.uuidString,
                      share.kind.rawValue, share.url, share.username]
        var input = Data()
        for field in fields {
            input.append(contentsOf: "\(field.utf8.count):".utf8)
            input.append(contentsOf: field.utf8)
        }
        digest = Data(SHA256.hash(data: input))
    }
}

/// A reload closes the prior directory and its descendants *before* the
/// request, including failures and cancellation. Never infer parent access.
struct NetworkShareMatching<Viewer: Equatable> {
    enum Mode: String, Codable { case off, enabled, excluded, blocked }
    private struct Edit: Codable { let title: String; let previous: String? }
    private struct SavedFolder: Codable {
        let components: [Data]
        let mode: Mode
        let edits: [Data: Edit]
    }
    private var viewer: Viewer?
    private var scans: [NetworkShareFolder: (id: UUID, allowed: Bool)] = [:]
    private var modes: [NetworkShareFolder: Mode] = [:]
    private var edits: [NetworkShareFolder: [Data: Edit]] = [:]

    func belongs(to viewer: Viewer) -> Bool { self.viewer == nil || self.viewer == viewer }

    func isCurrent(_ scan: NetworkShareScan, viewer: Viewer) -> Bool {
        self.viewer == viewer && scans[scan.folder]?.id == scan.id
    }

    func archive(scope: NetworkShareMatchScope, viewer: Viewer, key: SymmetricKey) throws -> Data {
        let base = NetworkShareFolder(share: scope.share, root: scope.root, components: [])
        guard self.viewer == viewer, scans[base] != nil else { throw CocoaError(.fileWriteNoPermission) }
        var records: [SavedFolder] = []
        for folder in Set(modes.keys).union(edits.keys) where base.contains(folder) {
            let mode = modes[folder] ?? .off
            let values = edits[folder] ?? [:]
            if mode != .off || !values.isEmpty {
                records.append(.init(components: folder.components, mode: mode, edits: values))
            }
        }
        let data = try JSONEncoder().encode(records)
        guard data.count <= NetworkShareMatchScope.maximumSize - 28,
              let bytes = try AES.GCM.seal(data, using: key, authenticating: scope.digest).combined else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        return bytes
    }

    mutating func restore(_ bytes: Data, scope: NetworkShareMatchScope, scan: NetworkShareScan,
                          viewer: Viewer, key: SymmetricKey) throws {
        let base = NetworkShareFolder(share: scope.share, root: scope.root, components: [])
        guard isCurrent(scan, viewer: viewer), scan.folder == base, scans[base]?.allowed == false,
              bytes.count <= NetworkShareMatchScope.maximumSize else { throw CocoaError(.fileReadNoPermission) }
        let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key, authenticating: scope.digest)
        let records = try JSONDecoder().decode([SavedFolder].self, from: plain)
        var restored: [NetworkShareFolder: Mode] = [:]
        var labels: [NetworkShareFolder: [Data: Edit]] = [:]
        for item in records {
            let folder = NetworkShareFolder(share: scope.share, root: scope.root, components: item.components)
            guard restored[folder] == nil, item.components.count <= 128, item.mode != .blocked,
                  item.mode != .excluded || item.edits.isEmpty,
                  item.edits.allSatisfy({ !$0.key.isEmpty && NetworkSharePolicy.seriesTitle($0.value.title) == $0.value.title &&
                      $0.value.previous.map { NetworkSharePolicy.seriesTitle($0) == $0 } != false }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            restored[folder] = item.mode
            if !item.edits.isEmpty { labels[folder] = item.edits }
        }
        modes = modes.filter { !base.contains($0.key) }.merging(restored) { _, new in new }
        edits = edits.filter { !base.contains($0.key) }.merging(labels) { _, new in new }
    }

    mutating func begin(share: UUID, root: URL, directory: URL, viewer: Viewer) -> NetworkShareScan? {
        if self.viewer != viewer { self = Self(); self.viewer = viewer }
        guard NetworkSharePolicy.isInside(directory, root: root),
              let base = NetworkSharePolicy.folderComponents(root),
              let path = NetworkSharePolicy.folderComponents(directory), path.starts(with: base) else {
            scans = scans.filter { $0.key.share != share }
            return nil
        }
        let folder = NetworkShareFolder(share: share, root: root, components: Array(path.dropFirst(base.count)))
        scans = scans.filter { !folder.contains($0.key) }
        let scan = NetworkShareScan(folder: folder)
        scans[folder] = (scan.id, false)
        return scan
    }

    mutating func finish(_ scan: NetworkShareScan, viewer: Viewer, allowed: Bool) {
        guard isCurrent(scan, viewer: viewer) else { return }
        scans[scan.folder] = (scan.id, allowed)
        if !allowed { discardMatches(under: scan.folder) }
    }

    func mode(_ scan: NetworkShareScan, viewer: Viewer) -> Mode {
        guard isCurrent(scan, viewer: viewer) else { return .blocked }
        var current = scan.folder
        while true {
            guard scans[current]?.allowed == true else { return .blocked }
            if current != scan.folder, modes[current] == .excluded { return .blocked }
            if current.components.isEmpty { break }
            current.components.removeLast()
        }
        return modes[scan.folder] ?? .off
    }

    mutating func set(_ value: Mode, for scan: NetworkShareScan, viewer: Viewer) {
        let before = mode(scan, viewer: viewer)
        guard before != .blocked, value != .blocked, before != .excluded || value == .off else { return }
        if value == .excluded { discardMatches(under: scan.folder) }
        if value == .off { discardSeries(in: scan.folder) }
        modes[scan.folder] = value
    }

    private mutating func discardSeries(in folder: NetworkShareFolder) {
        edits[folder] = nil
        if modes[folder] == .enabled, let parent = folder.seasonFolder?.parent, let prefix = parent.name {
            edits[parent]?[prefix] = nil
        }
    }

    private mutating func discardMatches(under folder: NetworkShareFolder) {
        discardSeries(in: folder)
        modes = modes.filter { $0.value == .excluded || !folder.contains($0.key) }
        edits = edits.filter { !folder.contains($0.key) }
    }

    mutating func remove(share: UUID) {
        scans = scans.filter { $0.key.share != share }
        modes = modes.filter { $0.key.share != share }
        edits = edits.filter { $0.key.share != share }
    }

    func name(_ episode: NetworkShareEpisode, in scan: NetworkShareScan, viewer: Viewer) -> String? {
        guard scan.id == episode.scanID, mode(scan, viewer: viewer) == .enabled else { return nil }
        return edits[episode.anchor]?[episode.series]?.title
    }

    mutating func rename(_ episode: NetworkShareEpisode, to raw: String, in scan: NetworkShareScan, viewer: Viewer) {
        guard scan.id == episode.scanID, mode(scan, viewer: viewer) == .enabled,
              let title = NetworkSharePolicy.seriesTitle(raw) else { return }
        let previous = name(episode, in: scan, viewer: viewer)
        guard (previous ?? episode.title) != title else { return }
        edits[episode.anchor, default: [:]][episode.series] = Edit(title: title, previous: previous)
    }

    mutating func undo(_ episode: NetworkShareEpisode, in scan: NetworkShareScan, viewer: Viewer) {
        guard scan.id == episode.scanID, mode(scan, viewer: viewer) == .enabled else { return }
        let previous = edits[episode.anchor]?[episode.series]?.previous
        edits[episode.anchor]?[episode.series] = previous.map { Edit(title: $0, previous: nil) }
    }
}

enum NetworkSharePolicy {
    static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "avi", "ts", "m2ts", "mts", "webm", "wmv", "flv", "mpg", "mpeg", "ogv",
        "3gp", "vob", "divx", "iso",
    ]

    static func isVideo(_ name: String) -> Bool {
        guard let dot = name.lastIndex(of: ".") else { return false }
        return videoExtensions.contains(name[name.index(after: dot)...].lowercased())
    }

    /// The share root for what the viewer typed: http or https with a host, no login in the address (that
    /// goes in the username and password fields, never a URL), no query or fragment, ending in "/".
    /// A bare "nas.local:5005/video" gets http:// added.
    static func rootURL(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.lowercased().hasPrefix("http://") && !text.lowercased().hasPrefix("https://") {
            guard !text.contains("://") else { return nil }
            text = "http://" + text
        }
        guard var components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        components.scheme = scheme
        if !components.path.hasSuffix("/") { components.path += "/" }
        return components.url
    }

    /// The SMB root for what the viewer typed: `smb://host[/share[/folder]]` or a Windows path
    /// `\\host\share\folder`, without a login in it, normalized to end in "/". Nil for anything else.
    static func smbRootURL(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("\\\\") {
            text = "smb://" + text.dropFirst(2).replacingOccurrences(of: "\\", with: "/")
        }
        guard text.lowercased().hasPrefix("smb://") else { return nil }
        let encoded = text.addingPercentEncoding(withAllowedCharacters: smbAllowed) ?? text
        guard var components = URLComponents(string: encoded), let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil else { return nil }
        components.scheme = "smb"
        if !components.percentEncodedPath.hasSuffix("/") { components.percentEncodedPath += "/" }
        return components.url
    }

    /// The direct children of an SMB folder from libsmbclient's (name, type) listing. On a server root the
    /// shares become folders (admin and printer shares left out); inside a share, folders and files.
    static func smbEntries(_ raw: [(name: String, type: UInt32)], directory: URL) -> [NetworkShareEntry] {
        let atServer = directory.path.split(separator: "/").isEmpty
        return raw.compactMap { item in
            guard item.name != ".", item.name != "..", !item.name.isEmpty, !item.name.contains("/") else { return nil }
            let isFolder: Bool
            switch item.type {
            case smbFileShare where atServer: isFolder = true
            case smbDirectory where !atServer: isFolder = true
            case smbFile where !atServer: isFolder = false
            default: return nil
            }
            if atServer, item.name.hasSuffix("$") { return nil }
            guard let escaped = item.name.addingPercentEncoding(withAllowedCharacters: smbNameAllowed),
                  let url = URL(string: escaped + (isFolder ? "/" : ""), relativeTo: directory)?.absoluteURL else { return nil }
            return NetworkShareEntry(name: item.name, url: url, isFolder: isFolder, size: nil)
        }
    }

    /// The address the player opens for an SMB file: the login rides in the URL because that is the only
    /// way FFmpeg's SMB protocol takes it (diagnostic logs scrub `user:password@` from any scheme). Nil
    /// for a file outside the share.
    static func smbPlaybackURL(_ file: URL, root: URL, username: String, password: String) -> URL? {
        guard isInside(file, root: root), var components = URLComponents(url: file, resolvingAgainstBaseURL: false) else { return nil }
        if !username.isEmpty {
            components.percentEncodedUser = username.addingPercentEncoding(withAllowedCharacters: credentialAllowed)
            components.percentEncodedPassword = password.addingPercentEncoding(withAllowedCharacters: credentialAllowed)
        }
        return components.url
    }

    // libsmbclient.h: SMBC_FILE_SHARE, SMBC_DIR, SMBC_FILE.
    static let smbFileShare: UInt32 = 3
    static let smbDirectory: UInt32 = 7
    static let smbFile: UInt32 = 8

    private static let smbAllowed: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.insert(charactersIn: "%")
        return allowed
    }()
    private static let smbNameAllowed: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/;:")
        return allowed
    }()
    private static let credentialAllowed: CharacterSet = {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return allowed
    }()

    /// True when `url` is the share's own server and inside its root folder. Only such URLs ever receive
    /// the share's login, and only such entries are listed, so a hostile listing cannot point VortX, or the
    /// viewer's password, somewhere else.
    static func isInside(_ url: URL, root: URL) -> Bool {
        guard url.user == nil, url.password == nil, root.user == nil, root.password == nil,
              url.scheme?.lowercased() == root.scheme?.lowercased(),
              url.host?.lowercased() == root.host?.lowercased(),
              effectivePort(url) == effectivePort(root) else { return false }
        let path = decodedPath(url), rootPath = decodedPath(root)
        guard !path.split(separator: "/").contains("..") else { return false }
        return path.utf8.starts(with: rootPath.utf8)
    }

    /// "Basic ..." for a share with a login, nil without one.
    static func authorization(username: String, password: String) -> String? {
        guard !username.isEmpty else { return nil }
        return "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
    }

    /// The headers a request to `url` carries: the login only inside the share's root.
    static func headers(for url: URL, root: URL, username: String, password: String) -> [String: String] {
        guard isInside(url, root: root), let value = authorization(username: username, password: password) else { return [:] }
        return ["Authorization": value]
    }

    /// WebDAV PROPFIND body asking only for what the browser shows.
    static let propfindBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:"><d:prop><d:displayname/><d:resourcetype/><d:getcontentlength/></d:prop></d:propfind>
        """.utf8)

    /// The direct children of `directory` in a WebDAV multistatus response.
    static func parseWebDAV(_ data: Data, directory: URL, root: URL) -> [NetworkShareEntry]? {
        // A multistatus body never needs a DOCTYPE; refusing one rules out entity expansion outright rather
        // than relying on parser settings. Only plain UTF-8 is accepted, so the scan sees exactly the text the
        // parser will: no NUL bytes (UTF-16/32 ASCII carries them) and no UTF-16/32 byte-order mark.
        guard !data.contains(0), !data.starts(with: [0xFE, 0xFF]), !data.starts(with: [0xFF, 0xFE]),
              let text = String(data: data, encoding: .utf8),
              text.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil,
              text.range(of: "<!ENTITY", options: .caseInsensitive) == nil else { return nil }
        let reader = WebDAVReader()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), reader.sawMultistatus, !reader.sawDeclaration else { return nil }
        return reader.responses.compactMap { response in
            guard let url = child(href: response.href, directory: directory, root: root, isFolder: response.isFolder) else { return nil }
            let name = response.displayName.flatMap { $0.isEmpty ? nil : $0 } ?? lastComponent(url)
            return NetworkShareEntry(name: name, url: url, isFolder: response.isFolder, size: response.length)
        }
    }

    /// The direct children of `directory` linked from a web server's folder listing.
    static func parseHTMLIndex(_ html: String, directory: URL, root: URL) -> [NetworkShareEntry] {
        guard let regex = try? NSRegularExpression(pattern: #"<a\s[^>]*href\s*=\s*["']([^"']+)["']"#, options: [.caseInsensitive]) else { return [] }
        var seen = Set<String>()
        var entries: [NetworkShareEntry] = []
        let range = NSRange(html.startIndex..., in: html)
        for match in regex.matches(in: html, range: range) {
            guard let hrefRange = Range(match.range(at: 1), in: html) else { continue }
            let href = String(html[hrefRange]).replacingOccurrences(of: "&amp;", with: "&")
            if href.hasPrefix("?") || href.hasPrefix("#") || href.lowercased().hasPrefix("mailto:") { continue }
            let isFolder = href.hasSuffix("/")
            guard let url = child(href: href, directory: directory, root: root, isFolder: isFolder),
                  seen.insert(url.absoluteString).inserted else { continue }
            entries.append(NetworkShareEntry(name: lastComponent(url), url: url, isFolder: isFolder, size: nil))
        }
        return entries
    }

    static let maxSubtitleBytes = 2 * 1024 * 1024
    private static let captionFormats = Set(["srt", "vtt", "ass", "ssa"])
    private static let roles = Set(["forced", "sdh", "cc", "hi"])
    // An arbitrary edition tag such as ".cut" or ".hdr" is not a language.
    private static let languages = Set("""
        aa ab ae af ak am an ar as av ay az ba be bg bh bi bm bn bo br bs ca ce ch co cr cs cu cv cy
        da de dv dz ee el en eo es et eu fa ff fi fj fo fr fy ga gd gl gn gu gv ha he hi ho hr ht hu hy hz
        ia id ie ig ii ik io is it iu ja jv ka kg ki kj kk kl km kn ko kr ks ku kv kw ky la lb lg li ln lo lt lu lv
        mg mh mi mk ml mn mr ms mt my na nb nd ne ng nl nn no nr nv ny oc oj om or os pa pi pl ps pt qu
        rm rn ro ru rw sa sc sd se sg si sk sl sm sn so sq sr ss st su sv sw ta te tg th ti tk tl tn to tr ts tt tw ty
        ug uk ur uz ve vi vo wa wo xh yi yo za zh zu
        ara ben bul cat ces chi cze dan deu dut ell eng est fas fin fra fre ger gre heb hin hrv hun ice ind ita jpn
        kan kor lit lav mal mar may msa nld nor per pol por ron rum rus slk slo slv spa srp swe tam tel tha tur ukr vie zho
        """.split(whereSeparator: { $0.isWhitespace }).map(String.init))

    /// Use the server's actual path, never a WebDAV display name. Do not attach
    /// query-bearing or ambiguous paths, even if a URL parser normalises them.
    private static func fileParts(_ url: URL) -> (directory: String, stem: String, ext: String)? {
        guard url.absoluteString.utf8.count <= 8192, let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["https", "http", "smb"].contains(c.scheme?.lowercased() ?? ""), c.host?.isEmpty == false,
              c.user == nil, c.password == nil, c.fragment == nil, c.query == nil,
              c.percentEncodedPath.hasPrefix("/"), !c.percentEncodedPath.hasSuffix("/"),
              !c.percentEncodedPath.contains("//"), !c.percentEncodedPath.lowercased().contains("%2f"),
              let path = c.percentEncodedPath.removingPercentEncoding, !path.contains("\\"),
              !path.contains("%"), !path.contains(";"), path.rangeOfCharacter(from: .controlCharacters) == nil,
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              let name = path.split(separator: "/").last, !name.hasPrefix("."), name.utf8.count <= 512,
              let dot = name.lastIndex(of: "."), dot > name.startIndex else { return nil }
        return (url.deletingLastPathComponent().absoluteString, String(name[..<dot]),
                name[name.index(after: dot)...].lowercased())
    }

    fileprivate static func folderComponents(_ url: URL) -> [Data]? {
        guard url.absoluteString.utf8.count <= 8192,
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.query == nil, c.fragment == nil, !c.percentEncodedPath.contains("//"),
              !c.percentEncodedPath.lowercased().contains("%2f"),
              let path = c.percentEncodedPath.removingPercentEncoding,
              !path.contains("%"), !path.contains("\\"), !path.contains(";"),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let parts = path.split(separator: "/")
        guard parts.count <= 128, !parts.contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        return parts.map { Data($0.utf8) }
    }

    static func isMarker(_ name: String) -> Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == ".nomedia"
    }

    static func hasMarker(_ entries: [NetworkShareEntry]) -> Bool {
        entries.contains { isMarker($0.name) || isMarker($0.url.lastPathComponent) }
    }

    /// Some indexes use unquoted links or an inaccessible WebDAV response
    /// with no parseable child. Those must still be able to deny matching.
    static func hasRawMarker(_ data: Data) -> Bool {
        guard let raw = String(data: data, encoding: .utf8), let decoded = raw.removingPercentEncoding else { return true }
        // The browser is intentionally a small quoted-link parser. Ambiguous
        // links remain browseable but cannot prove the absence of a marker.
        let text = decoded.replacingOccurrences(of: "&amp;", with: "&")
        return text.range(of: #"(?i)(?:^|[/=>\s"'])\.nomedia(?=$|[/?#<>\s"'\]])"#,
                          options: .regularExpression) != nil
            || text.range(of: #"(?i)\bhref\s*=\s*[^"'\s]|<!\[CDATA\[|&#|&(?:period|percnt|sol);|%[a-f0-9]{2}"#,
                          options: .regularExpression) != nil
    }

    static func seriesTitle(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 96, text.utf8.count <= 384,
              !text.contains("/"), !text.contains("\\"),
              text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return text
    }

    /// Only a single terminal SxxEyy tag is proof. Keep the exact series prefix
    /// for grouping, even if punctuation is made friendlier for display.
    private static let episodeTag = try? NSRegularExpression(pattern: #"(?i)[ ._-]+S([0-9]{1,3})E([0-9]{1,4})(?=$|[ ._-])"#)
    fileprivate static func episode(_ url: URL, scan: NetworkShareScan) -> NetworkShareEpisode? {
        guard let file = fileParts(url), videoExtensions.contains(file.ext), let episodeTag else { return nil }
        let text = file.stem as NSString
        let tags = episodeTag.matches(in: file.stem, range: NSRange(location: 0, length: text.length))
        guard tags.count == 1, let tag = tags.first, NSMaxRange(tag.range) == text.length,
              let season = Int(text.substring(with: tag.range(at: 1))),
              let number = Int(text.substring(with: tag.range(at: 2))) else { return nil }
        let prefix = text.substring(to: tag.range.location)
        guard let title = seriesTitle(prefix.replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")) else { return nil }
        let series = Data(prefix.utf8)
        return .init(series: series, title: title, code: String(format: "S%02dE%02d", season, number),
                     scanID: scan.id, anchor: scan.folder.anchor(series: series, season: season))
    }

    // Keep script names bounded. A suffix such as ".en.copy" or ".en-Copy" is not a language.
    private static let scripts = Set("""
        arab armn beng bopo cans cyrl deva ethi geor grek gujr guru hang hani hans hant hebr hira jpan kana
        khmr knda kore laoo latn mlym mong mymr orya sinh taml telu thai tibt
        """.split(whereSeparator: { $0.isWhitespace }).map(String.init))

    private static func isLanguage(_ value: String) -> Bool {
        let pieces = value.split(separator: "-", omittingEmptySubsequences: false)
        guard (1...3).contains(pieces.count), languages.contains(String(pieces[0])) else { return false }
        var rest = pieces.dropFirst()
        if let script = rest.first, scripts.contains(String(script)) { rest = rest.dropFirst() }
        guard let region = rest.first else { return true }
        guard rest.count == 1 else { return false }
        return region.utf8.count == 2 && region.utf8.allSatisfy { (97...122).contains($0) } ||
            region.utf8.count == 3 && region.utf8.allSatisfy { (48...57).contains($0) }
    }

    /// Match only the current listing. Never read a sibling to break a tie or infer an unlabelled file.
    static func preferredSubtitle(_ choices: [NetworkShareSubtitle], language: String, rejected: [String],
                                  preferHearing: Bool? = nil, canonical: (String) -> String) -> NetworkShareSubtitle? {
        let requested = language.lowercased()
        guard isLanguage(requested), choices.count <= 16 else { return nil }
        let base = canonical(requested), suffix = requested.drop(while: { $0 != "-" })
        let matches = choices.filter { choice in
            guard let hint = choice.language, canonical(hint) == base, choice.role != "forced",
                  !rejected.contains(where: { !$0.isEmpty && choice.role?.contains($0.lowercased()) == true }) else { return false }
            return suffix.isEmpty || hint.drop(while: { $0 != "-" }) == suffix
        }
        let exact = matches.filter { $0.language?.drop(while: { $0 != "-" }) == suffix }
        var candidates = exact.isEmpty ? matches : exact
        if let preferHearing {
            // Role is a tie-break only within a single verified variant.
            let variants = Set(candidates.compactMap { $0.language?.drop(while: { $0 != "-" }) })
            guard variants.count == 1 else { return nil }
            let preferred = candidates.filter { ["sdh", "cc", "hi"].contains($0.role ?? "") == preferHearing }
            if !preferred.isEmpty { candidates = preferred }
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    /// Accept a bare stem or one language (optionally scripted and regional) and/or role.
    /// Refuse ambiguous stems, including two different encodes of the same video.
    private static func stems(_ stem: String) -> [String] {
        var candidates = [stem]
        var remaining = stem[...]
        var language = false, role = false
        while candidates.count < 3, let dot = remaining.lastIndex(of: ".") {
            let suffix = remaining[remaining.index(after: dot)...].lowercased()
            if !role && roles.contains(suffix) {
                role = true
            } else if !language, isLanguage(suffix) {
                language = true
            } else { break }
            remaining = remaining[..<dot]
            candidates.append(String(remaining))
        }
        return candidates
    }

    static func permitsSubtitle(_ file: URL, beside video: URL, root: URL) -> Bool {
        guard isInside(video, root: root), isInside(file, root: root),
              let movie = fileParts(video), videoExtensions.contains(movie.ext),
              let caption = fileParts(file), captionFormats.contains(caption.ext),
              movie.directory.utf8.elementsEqual(caption.directory.utf8) else { return false }
        return stems(caption.stem).contains { $0.utf8.elementsEqual(movie.stem.utf8) }
    }

    /// Keep one bounded set of exact subtitle choices from this listing only.
    /// The browser still shows just folders and videos.
    static func visible(_ entries: [NetworkShareEntry], matchingSubtitles: Bool = true) -> [NetworkShareEntry] {
        let canMatch = matchingSubtitles && !hasMarker(entries)
        var rows = entries
            .filter { !$0.name.hasPrefix(".") && !$0.url.lastPathComponent.hasPrefix(".") && ($0.isFolder || $0.isVideo) }
            .sorted { lhs, rhs in
                if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        for i in rows.indices {
            rows[i].subtitles = []
            rows[i].episode = nil
            rows[i].matching = nil
        }
        guard canMatch else { return rows }
        var byStem: [Data: [Int]] = [:]
        for i in rows.indices where rows[i].isVideo {
            guard let file = fileParts(rows[i].url), videoExtensions.contains(file.ext) else { continue }
            byStem[Data((file.directory + file.stem).utf8), default: []].append(i)
        }
        for entry in entries where !entry.isFolder && !entry.name.hasPrefix(".") {
            guard entry.size.map({ (1...Int64(maxSubtitleBytes)).contains($0) }) ?? true,
                  let file = fileParts(entry.url), captionFormats.contains(file.ext) else { continue }
            let matches = stems(file.stem).compactMap { stem -> (String, [Int])? in
                byStem[Data((file.directory + stem).utf8)].map { (stem, $0) }
            }
            guard matches.count == 1, let (stem, indices) = matches.first, indices.count == 1,
                  let i = indices.first, rows[i].subtitles.count < 16,
                  !rows[i].subtitles.contains(where: { $0.url == entry.url }) else { continue }
            let tags = file.stem.dropFirst(stem.count).split(separator: ".").map { $0.uppercased() }
            let label = (tags + [file.ext.uppercased()]).joined(separator: " · ")
            let hints = tags.map { $0.lowercased() }
            let language = hints.first { !roles.contains($0) && isLanguage($0) }
            let role = hints.first(where: roles.contains)
            rows[i].subtitles.append(.init(url: entry.url, label: label, language: language, role: role))
        }
        return rows
    }

    // MARK: - Helpers

    /// `href` resolved against `directory`, kept only when it is a direct child inside the share root.
    private static func child(href: String, directory: URL, root: URL, isFolder: Bool) -> URL? {
        // Some servers send hrefs with raw spaces or brackets; escape those (but not existing %XX escapes).
        let escaped = URL(string: href) == nil ? href.addingPercentEncoding(withAllowedCharacters: hrefAllowed) : href
        guard let escaped, var url = URL(string: escaped, relativeTo: directory)?.absoluteURL else { return nil }
        // `URL.path` drops a trailing slash, so check the encoded path itself.
        if isFolder, var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           !components.percentEncodedPath.hasSuffix("/") {
            components.percentEncodedPath += "/"
            url = components.url ?? url
        }
        guard isInside(url, root: root) else { return nil }
        let childParts = decodedPath(url).split(separator: "/")
        let directoryParts = decodedPath(directory).split(separator: "/")
        guard childParts.count == directoryParts.count + 1,
              zip(childParts, directoryParts).allSatisfy({ $0.0.utf8.elementsEqual($0.1.utf8) }) else { return nil }
        return url
    }

    private static let hrefAllowed: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.insert(charactersIn: "%:")
        return allowed
    }()

    private static func decodedPath(_ url: URL) -> String {
        let raw = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? url.path
        let decoded = raw.removingPercentEncoding ?? raw
        return decoded.hasSuffix("/") ? decoded : decoded + "/"
    }

    private static func effectivePort(_ url: URL) -> Int {
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "smb": return 445
        default: return 80
        }
    }

    private static func lastComponent(_ url: URL) -> String {
        let part = url.path.split(separator: "/").last.map(String.init) ?? url.host ?? ""
        return part.removingPercentEncoding ?? part
    }
}

/// Keep each property's status with its own block. A DAV status can follow the properties it governs.
private final class WebDAVReader: NSObject, XMLParserDelegate {
    struct Response {
        var href = ""
        var displayName: String?
        var isFolder = false
        var length: Int64?
    }

    private(set) var responses: [Response] = []
    private(set) var sawMultistatus = false
    /// Set, and parsing stopped, at any DTD declaration: a listing never declares anything.
    private(set) var sawDeclaration = false

    private func refuse(_ parser: XMLParser) {
        sawDeclaration = true
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) { refuse(parser) }
    func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) { refuse(parser) }
    func parser(_ parser: XMLParser, foundUnparsedEntityDeclarationWithName name: String, publicID: String?, systemID: String?, notationName: String?) { refuse(parser) }
    func parser(_ parser: XMLParser, foundElementDeclarationWithName elementName: String, model: String) { refuse(parser) }
    func parser(_ parser: XMLParser, foundNotationDeclarationWithName name: String, publicID: String?, systemID: String?) { refuse(parser) }
    func parser(_ parser: XMLParser, foundAttributeDeclarationWithName attributeName: String, forElement elementName: String,
                type: String?, defaultValue: String?) { refuse(parser) }
    private struct PropertyBlock {
        var success: Bool?
        var values: Response?
    }

    private var namespace = ""
    private var path: [String] = []
    private var href = ""
    private var legacyCollection = false
    private var success: Bool?
    private var blocks: [PropertyBlock] = []
    private var block = PropertyBlock()
    private var text: String?

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let uri = namespaceURI ?? ""
        if path.isEmpty {
            guard elementName == "multistatus", uri == "DAV:" || uri.isEmpty else {
                parser.abortParsing()
                return
            }
            namespace = uri
            sawMultistatus = true
        }
        // A namespace-free legacy listing stays namespace-free throughout. A foreign wrapper
        // must also hide its descendants, even if a child switches back to DAV.
        path.append(uri == namespace ? elementName : "")
        text = ""
        switch path {
        case ["multistatus", "response"]:
            href = ""
            legacyCollection = false
            success = nil
            blocks.removeAll(keepingCapacity: true)
        case ["multistatus", "response", "collection"]: legacyCollection = true
        case ["multistatus", "response", "propstat"]: block = PropertyBlock()
        case ["multistatus", "response", "propstat", "prop"]: block.values = Response()
        case ["multistatus", "response", "propstat", "prop", "resourcetype", "collection"]:
            block.values?.isFolder = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text?.append(string) }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { text?.append(String(decoding: CDATABlock, as: UTF8.self)) }

    private static func successful(_ value: String) -> Bool {
        value.range(of: #"\AHTTP/[0-9]+(?:\.[0-9]+)?[ \t]+2[0-9]{2}(?:[ \t]+[^\r\n]*)?\z"#,
                    options: .regularExpression) != nil
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let value = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // Only plain text is a scalar value. An element with children cannot supply one.
        defer { path.removeLast(); text = nil }
        switch path {
        case ["multistatus", "response", "href"]: if href.isEmpty { href = value }
        case ["multistatus", "response", "status"]: success = success == nil && Self.successful(value)
        case ["multistatus", "response", "propstat", "status"]:
            block.success = block.success == nil && Self.successful(value)
        case ["multistatus", "response", "propstat", "prop", "displayname"]:
            if !value.isEmpty { block.values?.displayName = value }
        case ["multistatus", "response", "propstat", "prop", "getcontentlength"]:
            if let length = Int64(value), length >= 0 { block.values?.length = length }
        case ["multistatus", "response", "propstat"]: blocks.append(block)
        case ["multistatus", "response"]:
            guard !href.isEmpty, success != false else { return }
            // Some NAS listings omit every propstat status. Once one is present, require an
            // explicit successful status on each contributing block.
            let legacy = blocks.allSatisfy { $0.success == nil }
            let accepted = blocks.compactMap { ($0.success ?? legacy) ? $0.values : nil }
            guard blocks.isEmpty || !accepted.isEmpty else { return }
            // A legacy Nextcloud folder has a trailing slash and a direct collection marker.
            let bareFolder = blocks.isEmpty && success == nil && href.hasSuffix("/") && legacyCollection
            responses.append(Response(href: href, displayName: accepted.lazy.compactMap(\.displayName).first,
                                      isFolder: bareFolder || accepted.contains(where: \.isFolder),
                                      length: accepted.lazy.compactMap(\.length).first))
        default: break
        }
    }
}
