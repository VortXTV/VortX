import Foundation
import CryptoKit
import Darwin

/// A local receipt has no server address, header, account ID, grant or transferable media locator.
struct ServerSavedOriginal: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let viewer, edition, library, video, title, container: String
    let season, episode, resolution, version: Int?
    let bytes: Int64
    let saved: Date
    var offlineDuration: Double? = nil
    var offlineRemoved: Bool? = nil
    fileprivate var inode: UInt64 = 0
    fileprivate var modified: Date?
    var filename: String { "\(id.uuidString).\(container)" }
    var quality: String {
        [version.map { "Version \($0)" }, resolution.map { "\($0)p" }, container.uppercased()]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// The open descriptor and the path must still name the same single private file.
struct ServerOriginalStamp: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let modified, nanos, bytes: Int64

    init?(_ url: URL, handle: FileHandle? = nil) {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_nlink == 1 else { return nil }
        if let handle {
            var opened = stat()
            guard fstat(handle.fileDescriptor, &opened) == 0, opened.st_ino == info.st_ino,
                  opened.st_dev == info.st_dev, opened.st_size == info.st_size else { return nil }
        }
        device = info.st_dev
        inode = info.st_ino
        modified = Int64(info.st_mtimespec.tv_sec)
        nanos = Int64(info.st_mtimespec.tv_nsec)
        bytes = info.st_size
    }
}

/// No playback locator, credential, raw server identifier, title or header is serialised here.
struct ServerOriginalPartial: Codable, Equatable, Sendable {
    struct Proof: Codable, Equatable, Sendable {
        let file: ServerOriginalStamp
        let validator, prefix: String
    }
    let id: UUID
    let selection: String
    let proof: Proof
    var received: Int64 { proof.file.bytes }
}

struct ServerOriginalResume: Sendable {
    let partial: ServerOriginalPartial
    let source: URL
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

    /// Private saves are grouped by owner before the binding-specific archive. Validate both
    /// directories before reading, creating or retiring any binding under that owner.
    func scope(_ slot: String, create: Bool = false) throws -> Self {
        Self(root: try folder(slot, create: create))
    }

    func removeScope(_ slot: String) -> Bool {
        guard let location = try? folder(slot, create: false) else { return false }
        // A reused ID cannot observe a partially cleared directory if deletion is interrupted.
        let retired = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try files.moveItem(at: location, to: retired)
            try? files.removeItem(at: retired)
            return true
        } catch { return false }
    }

    private func selection(_ copy: ServerSavedOriginal) -> String {
        // The edition already binds the server, user, item, version, part, path and grant.
        let fields = [copy.viewer, copy.edition, copy.library, copy.video, copy.container, String(copy.bytes),
                      copy.season.map(String.init) ?? "", copy.episode.map(String.init) ?? ""]
        var hash = SHA256()
        for field in fields { hash.update(data: Data("\(field.utf8.count):\(field)".utf8)) }
        return ServerOriginal.hex(hash.finalize())
    }

    func partial(for copy: ServerSavedOriginal) -> ServerOriginalPartial? {
        guard valid(copy), let directory = try? folder(copy.viewer, create: false) else { return nil }
        let key = selection(copy)
        let receipt = directory.appendingPathComponent(key + ".resume")
        guard let size = ServerOriginalStamp(receipt)?.bytes, (1...2048).contains(size),
              let data = try? Data(contentsOf: receipt),
              let prior = try? JSONDecoder().decode(ServerOriginalPartial.self, from: data),
              prior.selection == key, prior.received > 0, prior.received < copy.bytes,
              Self.digest(prior.proof.validator), Self.digest(prior.proof.prefix),
              ServerOriginalStamp(directory.appendingPathComponent(prior.id.uuidString + ".piece")) == prior.proof.file
        else { return nil }
        return prior
    }

    func resume(_ prior: ServerOriginalPartial, for copy: ServerSavedOriginal) throws -> ServerOriginalResume {
        guard partial(for: copy) == prior else { throw ServerOriginalFailure.changed }
        let directory = try folder(copy.viewer, create: false)
        return ServerOriginalResume(partial: prior, source: directory.appendingPathComponent(prior.id.uuidString + ".piece"))
    }

    // A later interruption may replace only the prefix the viewer confirmed. Publish the new
    // receipt last, leaving the previous prefix intact on an out-of-space or replacement error.
    func park(_ copy: ServerSavedOriginal, staging: URL, proof: ServerOriginalPartial.Proof,
              replacing prior: ServerOriginalPartial?) throws {
        let directory = try folder(copy.viewer, create: false)
        guard valid(copy), partial(for: copy) == prior, proof.file.bytes > 0, proof.file.bytes < copy.bytes,
              staging == directory.appendingPathComponent(copy.id.uuidString + ".part"),
              Self.digest(proof.validator), Self.digest(proof.prefix), ServerOriginalStamp(staging) == proof.file
        else { throw ServerOriginalFailure.changed }
        let receipt = ServerOriginalPartial(id: copy.id, selection: selection(copy), proof: proof)
        let piece = directory.appendingPathComponent(copy.id.uuidString + ".piece")
        try files.moveItem(at: staging, to: piece)
        do {
            guard ServerOriginalStamp(piece) == proof.file else { throw ServerOriginalFailure.changed }
            try JSONEncoder().encode(receipt).write(to: directory.appendingPathComponent(receipt.selection + ".resume"),
                                                    options: .atomic)
        } catch {
            if ServerOriginalStamp(piece) == proof.file { try? files.removeItem(at: piece) }
            throw error
        }
        if let prior { removePiece(prior, directory: directory) }
    }

    private func removePiece(_ prior: ServerOriginalPartial, directory: URL) {
        let piece = directory.appendingPathComponent(prior.id.uuidString + ".piece")
        if ServerOriginalStamp(piece) == prior.proof.file { try? files.removeItem(at: piece) }
    }

    func discard(_ prior: ServerOriginalPartial, for copy: ServerSavedOriginal) {
        guard let directory = try? folder(copy.viewer, create: false), partial(for: copy) == prior else { return }
        try? files.removeItem(at: directory.appendingPathComponent(prior.selection + ".resume"))
        removePiece(prior, directory: directory)
    }

    /// A viewer can reclaim abandoned data even if a login or edition changed.
    /// Only the app's exact temporary names and private, single-link files qualify.
    struct Interrupted: Sendable, Equatable {
        let viewer: String
        let files: [String: ServerOriginalStamp]
    }

    func interrupted(viewer: String, includeUnindexedVideos: Bool = false) -> Interrupted? {
        guard let directory = try? folder(viewer, create: false),
              let names = try? files.contentsOfDirectory(atPath: directory.path) else { return nil }
        var matches = [String: ServerOriginalStamp]()
        for name in names {
            let url = directory.appendingPathComponent(name)
            let stem = url.deletingPathExtension().lastPathComponent
            switch url.pathExtension {
            case "part", "piece":
                guard UUID(uuidString: stem)?.uuidString == stem else { continue }
            case "resume":
                guard Self.digest(stem) else { continue }
            default:
                // A crash between moving the verified file and committing the receipt leaves
                // an unindexed movie. Reclaim it only by request in the dedicated player archive.
                if !Self.isVideoStaging(name) {
                    guard includeUnindexedVideos, ["mp4", "mov", "m4v"].contains(url.pathExtension),
                          UUID(uuidString: stem)?.uuidString == stem,
                          !files.fileExists(atPath: directory.appendingPathComponent(stem + ".json").path)
                    else { continue }
                }
            }
            matches[name] = ServerOriginalStamp(url)
        }
        return matches.isEmpty ? nil : Interrupted(viewer: viewer, files: matches)
    }

    func clear(_ expected: Interrupted, viewer: String, includeUnindexedVideos: Bool = false) throws {
        guard expected.viewer == viewer,
              let snapshot = interrupted(viewer: viewer, includeUnindexedVideos: includeUnindexedVideos),
              snapshot == expected
        else { throw ServerOriginalFailure.changed }
        let directory = try folder(viewer, create: false)
        for (name, stamp) in snapshot.files {
            let file = directory.appendingPathComponent(name)
            guard ServerOriginalStamp(file) == stamp else { throw ServerOriginalFailure.changed }
            try files.removeItem(at: file)
        }
    }

    func staging(_ copy: ServerSavedOriginal) throws -> URL {
        guard valid(copy) else { throw ServerOriginalFailure.changed }
        return try offlineStaging(viewer: copy.viewer, id: copy.id, estimate: copy.bytes)
    }

    private static func isVideoStaging(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts[1] == "part" && ["mp4", "mov", "m4v"].contains(parts[2])
            && UUID(uuidString: String(parts[0]))?.uuidString == String(parts[0])
    }

    /// A playing file may have no size hint. The response length is checked before the first write.
    /// A recognizable suffix lets AVFoundation check playability and protection on the local file.
    func offlineStaging(viewer: String, id: UUID, estimate: Int64?, container: String? = nil) throws -> URL {
        let directory = try folder(viewer, create: true)
        // Only the single writer calls this. Reclaim obsolete staging before measuring free space.
        for name in try files.contentsOfDirectory(atPath: directory.path) {
            let stem = String(name.dropLast(5))
            guard (name.hasSuffix(".part") && UUID(uuidString: stem)?.uuidString == stem) || Self.isVideoStaging(name) else { continue }
            let path = directory.appendingPathComponent(name)
            if ServerOriginalStamp(path) != nil {
                try? files.removeItem(at: path)
            }
        }
        // Reserve room for a complete independent staging file. Never truncate a confirmed prefix.
        let volume = try files.attributesOfFileSystem(forPath: directory.path)
        guard let free = (volume[.systemFreeSize] as? NSNumber)?.int64Value,
              (estimate ?? 1) > 0, (estimate ?? 1) <= free - 200 * 1024 * 1024 else { throw ServerOriginalFailure.storage }
        let name = id.uuidString + ".part" + (container.map { "." + $0 } ?? "")
        guard container == nil || Self.isVideoStaging(name) else { throw ServerOriginalFailure.changed }
        return directory.appendingPathComponent(name)
    }

    func commit(_ copy: ServerSavedOriginal, staging: URL, expected: ServerOriginalStamp? = nil) throws -> ServerSavedOriginal {
        let directory = try folder(copy.viewer, create: false)
        let temporary = directory.appendingPathComponent(copy.id.uuidString + ".part")
        guard valid(copy), staging == temporary ||
              (Self.isVideoStaging(staging.lastPathComponent) && staging == temporary.appendingPathExtension(copy.container)),
              expected == nil || ServerOriginalStamp(staging) == expected,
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

    /// Player saves keep the recovery flag in their own receipt. The file and
    /// its identity never move. No server edition receives this authority.
    enum PlayerChange { case remove, restore, delete }

    func playerReceipts(viewer: String) -> [ServerSavedOriginal] {
        guard let directory = try? folder(viewer, create: false),
              let names = try? files.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.compactMap { name in
            guard name.hasSuffix(".json"), let id = UUID(uuidString: String(name.dropLast(5))),
                  name == id.uuidString + ".json",
                  let copy = read(id, viewer: viewer, directory: directory),
                  copy.offlineDuration != nil else { return nil }
            return copy
        }
    }

    func playerFile(_ copy: ServerSavedOriginal, viewer: String) -> (file: URL, intact: Bool)? {
        guard copy.offlineDuration != nil, let directory = try? folder(viewer, create: false),
              read(copy.id, viewer: viewer, directory: directory) == copy,
              ServerOriginalStamp(directory.appendingPathComponent(copy.id.uuidString + ".json")) != nil
        else { return nil }
        return (directory.appendingPathComponent(copy.filename), exactFile(copy, directory: directory) != nil)
    }

    func changePlayerFile(_ copy: ServerSavedOriginal, viewer: String, action: PlayerChange) throws {
        guard let checked = playerFile(copy, viewer: viewer),
              (copy.offlineRemoved == true) == (action != .remove) else { throw ServerOriginalFailure.changed }
        let receipt = checked.file.deletingLastPathComponent().appendingPathComponent(copy.id.uuidString + ".json")
        var info = stat()
        let missing = lstat(checked.file.path, &info) != 0 && errno == ENOENT
        guard checked.intact || (missing && action != .restore) else { throw ServerOriginalFailure.changed }
        if action == .delete {
            if !missing { try files.removeItem(at: checked.file) }
            try files.removeItem(at: receipt)
        } else {
            var next = copy
            next.offlineRemoved = action == .remove ? true : nil
            try JSONEncoder().encode(next).write(to: receipt, options: .atomic)
        }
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
