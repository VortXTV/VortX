import Foundation

/// A local receipt has no server address, header, account ID, grant or transferable media locator.
struct ServerSavedOriginal: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let viewer, edition, library, video, title, container: String
    let season, episode, resolution, version: Int?
    let bytes: Int64
    let saved: Date
    fileprivate var inode: UInt64 = 0
    fileprivate var modified: Date?
    var filename: String { "\(id.uuidString).\(container)" }
    var quality: String {
        [version.map { "Version \($0)" }, resolution.map { "\($0)p" }, container.uppercased()]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// Each viewer has an independent directory. A missing, evicted or replaced file cannot be replayed.
struct ServerOriginalArchive: Sendable {
    let root: URL
    private var files: FileManager { .default }
    private static func digest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func folder(_ viewer: String, create: Bool) throws -> URL {
        guard Self.digest(viewer) else { throw ServerOriginalFailure.changed }
        var directory = root.appendingPathComponent(viewer, isDirectory: true)
        for url in [root, directory] {
            if create && !files.fileExists(atPath: url.path) {
                try files.createDirectory(at: url, withIntermediateDirectories: true,
                                          attributes: [.posixPermissions: 0o700])
            }
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else { throw ServerOriginalFailure.storage }
        }
        #if !os(tvOS)
        if create {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
        }
        #endif
        return directory
    }

    func staging(_ copy: ServerSavedOriginal) throws -> URL {
        guard valid(copy) else { throw ServerOriginalFailure.changed }
        let directory = try folder(copy.viewer, create: true)
        let volume = try files.attributesOfFileSystem(forPath: directory.path)
        guard let free = (volume[.systemFreeSize] as? NSNumber)?.int64Value,
              copy.bytes <= free - 200 * 1024 * 1024 else { throw ServerOriginalFailure.storage }
        // Only one foreground transfer runs. An interrupted open has no reusable authority.
        for name in try files.contentsOfDirectory(atPath: directory.path) where name.hasSuffix(".part") {
            if UUID(uuidString: String(name.dropLast(5))) != nil {
                let path = directory.appendingPathComponent(name)
                if (try? path.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                    try? files.removeItem(at: path)
                }
            }
        }
        return directory.appendingPathComponent(copy.id.uuidString + ".part")
    }

    func commit(_ copy: ServerSavedOriginal, staging: URL) throws -> ServerSavedOriginal {
        let directory = try folder(copy.viewer, create: false)
        guard valid(copy), staging == directory.appendingPathComponent(copy.id.uuidString + ".part"),
              let witness = facts(staging, bytes: copy.bytes) else { throw ServerOriginalFailure.changed }
        var receipt = copy
        receipt.inode = witness.0
        receipt.modified = witness.1
        let descriptor = directory.appendingPathComponent(copy.id.uuidString + ".json")
        let destination = directory.appendingPathComponent(copy.filename)
        try files.moveItem(at: staging, to: destination)
        do {
            guard exactFile(receipt, directory: directory) != nil else { throw ServerOriginalFailure.changed }
            try JSONEncoder().encode(receipt).write(to: descriptor, options: [.atomic])
            return receipt
        } catch {
            try? files.removeItem(at: destination)
            throw error
        }
    }

    private func facts(_ url: URL, bytes: Int64) -> (UInt64, Date)? {
        guard let info = try? files.attributesOfItem(atPath: url.path),
              info[.type] as? FileAttributeType == .typeRegular,
              (info[.size] as? NSNumber)?.int64Value == bytes,
              (info[.referenceCount] as? NSNumber)?.intValue == 1,
              let inode = (info[.systemFileNumber] as? NSNumber)?.uint64Value,
              let modified = info[.modificationDate] as? Date,
              files.isReadableFile(atPath: url.path) else { return nil }
        return (inode, modified)
    }

    private func valid(_ copy: ServerSavedOriginal) -> Bool {
        Self.digest(copy.viewer) && Self.digest(copy.edition) && ServerOriginal.formats.contains(copy.container) &&
            copy.bytes > 0 && copy.bytes <= Int64.max / 2 && !copy.library.isEmpty && !copy.video.isEmpty &&
            ((copy.season == nil && copy.episode == nil) || ((copy.season ?? -1) >= 0 && (copy.episode ?? 0) > 0))
    }

    private func exactFile(_ copy: ServerSavedOriginal, directory: URL) -> URL? {
        let url = directory.appendingPathComponent(copy.filename)
        guard let (inode, date) = facts(url, bytes: copy.bytes), inode == copy.inode, date == copy.modified else { return nil }
        return url
    }

    private func read(_ id: UUID, viewer: String, directory: URL) -> ServerSavedOriginal? {
        let receipt = directory.appendingPathComponent(id.uuidString + ".json")
        guard let values = try? receipt.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size <= 32_768, let data = try? Data(contentsOf: receipt),
              let copy = try? JSONDecoder().decode(ServerSavedOriginal.self, from: data),
              copy.id == id, copy.viewer == viewer, valid(copy) else { return nil }
        return copy
    }

    func copies(viewer: String) -> [ServerSavedOriginal] {
        guard let directory = try? folder(viewer, create: false),
              let items = try? files.contentsOfDirectory(atPath: directory.path) else { return [] }
        return items.compactMap { name -> ServerSavedOriginal? in
            guard name.hasSuffix(".json"), let id = UUID(uuidString: String(name.dropLast(5))),
                  let copy = read(id, viewer: viewer, directory: directory),
                  exactFile(copy, directory: directory) != nil else { return nil }
            return copy
        }.sorted { $0.saved > $1.saved }
    }

    func playback(id: UUID, viewer: String) -> (ServerSavedOriginal, URL)? {
        guard let directory = try? folder(viewer, create: false),
              let copy = read(id, viewer: viewer, directory: directory),
              let url = exactFile(copy, directory: directory) else { return nil }
        return (copy, url)
    }

    func remove(_ copy: ServerSavedOriginal, viewer: String) throws {
        guard let (saved, url) = playback(id: copy.id, viewer: viewer), saved == copy else {
            throw ServerOriginalFailure.changed
        }
        try files.removeItem(at: url)
        try files.removeItem(at: url.deletingLastPathComponent().appendingPathComponent(copy.id.uuidString + ".json"))
    }
}
