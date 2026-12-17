import Foundation

/// A cloud match must identify the exact file. A cache tag, title or torrent hash alone is insufficient.
struct CloudSourceFile: Hashable, Sendable {
    let hash: String
    private let name: Data
    private let bytes: Int64

    init?(hash: String, filename: String, bytes: Int64) {
        guard hash.utf8.count == 40, hash.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              bytes > 0, !filename.isEmpty, filename.utf8.count <= 512,
              filename.trimmingCharacters(in: .whitespacesAndNewlines) == filename,
              filename.rangeOfCharacter(from: .controlCharacters) == nil,
              !filename.contains(where: { "/\\?#".contains($0) }) else { return nil }
        self.hash = hash.lowercased()
        // Preserve different byte spellings even when Swift string equality treats them as equivalent.
        name = Data(filename.utf8)
        self.bytes = bytes
    }

    init?(stream: CoreStream) {
        guard stream.isTorrent, stream.url == nil, stream.externalUrl == nil, stream.ytId == nil,
              stream.vortxProvider == nil, stream.mediaServerPlaybackURL == nil,
              stream.mediaServerSelectionID == nil, stream.mediaServerLinkedFile == nil,
              stream.nzbUrl == nil, stream.nzbUrls?.isEmpty != false,
              stream.servers?.isEmpty != false, stream.fileMustInclude == nil, (stream.fileIdx ?? 0) >= 0,
              let hash = stream.infoHash, let filename = stream.behaviorHints?.filename,
              let bytes = stream.behaviorHints?.videoSize else { return nil }
        self.init(hash: hash, filename: filename, bytes: bytes)
    }
}

struct CloudSourceOrder: Sendable {
    static let rowLimit = 100
    static let fileLimit = 4
    let ids: Set<UUID>

    /// Stable partition after the chosen display sort, before paging. Never alter the playback candidates.
    func promoted<Row>(_ rows: [Row], id: (Row) -> UUID) -> [Row] {
        guard !ids.isEmpty else { return rows }
        var preferred: [Row] = []
        var others: [Row] = []
        for row in rows {
            if ids.contains(id(row)) { preferred.append(row) } else { others.append(row) }
        }
        return preferred.isEmpty ? rows : preferred + others
    }
}
