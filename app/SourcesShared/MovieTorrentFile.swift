import Foundation

/// One positional file in a checked, bounded /create reply. Neither sizes nor labels grant a file index.
struct MovieTorrentFile: Identifiable, Sendable {
    let id: Int
    let name: String
    let length: Int64
    let quality: String
    let needsChoice: Bool

    private static let media: Set<String> = ["mp4", "m4v", "mkv", "avi", "mov", "webm", "mpg", "mpeg", "m2ts", "ts", "wmv", "ogv"]
    private static let extra = #"(?i)(?:^|[^\p{L}\p{N}])(?:samples?|trailers?|previews?|featurettes?|extras?|bonus)\d*(?![\p{L}\p{N}])"#
    private static let episode = #"(?i)(?:^|[^a-z0-9])(?:s(?:eason)?[ ._/-]*\d{1,3}[ ._/-]*e(?:p(?:isode)?)?[ ._/-]*\d{1,4}|\d{1,2}x\d{1,3})(?!\d)"#
    private static let unsafe = #"[\\\p{Cc}\u202a-\u202e\u2066-\u2069]|(?:^|/)[A-Za-z]:"#
    private static let height = try! NSRegularExpression(pattern:
        #"(?:^|[^a-z0-9])(4k|uhd|(?:\d{3,5}[x×])?(?:2160|1440|1080|720|576|540|480|360|240)[pi]?)(?![a-z0-9]|\s*(?:kb|mb|gb|tb|seeders?)\b)"#)
    // A presentation count such as 2x4K must expose its quality without looking like episode 2x04.
    private static func tags(_ value: String) -> String {
        value.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: #"(?:^|[^a-z0-9])\d{1,2}[x×](?=(?:[23]d|4k|(?:2160|1440|1080|720|576|540|480|360|240)[pi])(?![a-z0-9]))"#, with: " ", options: .regularExpression)
    }

    private static func heights(_ value: String) -> Set<String> {
        let normalized = value as NSString
        return Set(height.matches(in: normalized as String, range: NSRange(location: 0, length: normalized.length)).map {
            let token = normalized.substring(with: $0.range(at: 1))
            if token == "4k" || token == "uhd" { return "2160" }
            return token.components(separatedBy: CharacterSet(charactersIn: "x×")).last?
                .trimmingCharacters(in: CharacterSet(charactersIn: "ip")) ?? token
        })
    }

    private static func number(_ data: Data) -> Int64? {
        guard !data.isEmpty, data.count <= 19, data.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int64(String(decoding: data, as: UTF8.self))
    }

    static func checked(_ data: Data, hash: String, filename: String? = nil, hint: String = "",
                        allowEpisodes: Bool = false) -> [Self] {
        do {
            guard data.count <= 1_048_576, hash.utf8.count == 40,
                  hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return [] }
            let root = try OwnerHistoryExactJSON.Object(data)
            guard try root.text("infoHash").lowercased() == hash else { return [] }
            let files = try OwnerHistoryExactJSON.array(root.required("files"))
            guard files.count <= 4096 else { return [] }
            let expected = heights(tags([hint, filename ?? ""].joined(separator: "\n")))
            var result: [Self] = []
            for (index, raw) in files.enumerated() {
                let row = try OwnerHistoryExactJSON.Object(raw)
                for key in ["fileIdx", "index"] {
                    if let claimed = row[key], number(claimed) != Int64(index) { return [] }
                }
                guard let length = try number(row.required("length")) else { return [] }
                if let rawOffset = row["offset"] {
                    guard let offset = number(rawOffset), offset <= Int64.max - length else { return [] }
                }
                let name = try row.text("name")
                let path = try row["path"] == nil ? name : row.text("path")
                guard path.utf16.count <= 4096, path.range(of: unsafe, options: .regularExpression) == nil else { return [] }
                let parts = path.components(separatedBy: "/")
                guard let last = parts.last, last.utf8.elementsEqual(name.utf8),
                      parts.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                          $0 != "." && $0 != ".." }) else { return [] }
                let normalized = tags(path)
                guard length > 0, media.contains((name as NSString).pathExtension.lowercased()),
                      normalized.range(of: extra, options: .regularExpression) == nil,
                      allowEpisodes || normalized.range(of: episode, options: .regularExpression) == nil else { continue }
                guard result.count < 64 else { return [] }
                let actual = heights(normalized)
                let different = filename.map { !$0.isEmpty && $0 != name && $0.replacingOccurrences(of: "\\", with: "/") != path } ?? false
                result.append(Self(id: index, name: name, length: length,
                                   quality: actual.sorted().map { "\($0)p" }.joined(separator: " / "),
                                   needsChoice: different || expected.union(actual).count > 1))
            }
            return result
        } catch { return [] }
    }

    static func automatic(_ files: [Self]) -> Self? {
        files.count == 1 && !files[0].needsChoice ? files[0] : nil
    }
}

/// Stream groups may use the installed URL or its base without the literal manifest path.
/// The configuration path and query must match byte for byte. Never accept an ambiguous alias.
enum MovieFileInstallation {
    private struct Descriptor: Decodable { let transportUrl: String }

    static func transport(for base: String, in inventory: Data) -> String? {
        guard let entries = try? JSONDecoder().decode([Descriptor].self, from: inventory) else { return nil }
        let matches = entries.lazy.filter { entry in
            if entry.transportUrl.utf8.elementsEqual(base.utf8) { return true }
            guard var parts = URLComponents(string: entry.transportUrl),
                  parts.percentEncodedPath.hasSuffix("/manifest.json") else { return false }
            parts.percentEncodedPath.removeLast("/manifest.json".count)
            return parts.string?.utf8.elementsEqual(base.utf8) == true
        }.prefix(2)
        return matches.count == 1 ? matches.first?.transportUrl : nil
    }
}
