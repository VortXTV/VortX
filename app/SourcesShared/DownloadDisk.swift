import Darwin
import Foundation

/// Only indexed, local media is eligible. Progress is an estimate until there is a
/// file we can measure. A detached volume or an unsafe entry never means "missing".
enum DownloadDisk {
    typealias Identity = DownloadRecord.DiskRemoval.Identity
    enum Action { case remove, restore, delete }
    enum Failure: Error { case unavailable, changed, noSpace, verification, busy, duplicate, receipt }

    static func title(_ raw: String) -> String {
        guard OfflineSource.safeTitle(raw),
              raw.range(of: #"(?i)key\s*="#, options: .regularExpression) == nil
        else { return String(localized: "Saved video") }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    struct Viewer: Equatable, Sendable {
        let profile: UUID
        let account: String?
        var stamp: String?

        func admits(_ record: DownloadRecord) -> Bool {
            guard record.remoteURL != "vortx-offline://server", record.ownerUnknown != true,
                  record.heldForOwner != true, record.ownerAccountID == account,
                  (record.queuedSignedOut == true) == (account == nil),
                  record.originProfileID.map({ $0 == profile }) ?? true,
                  record.peerProfileID.map({ $0 == profile }) ?? true,
                  record.originViewerStamp.map({ $0 == stamp }) ?? true else { return false }
            if let recovery = record.diskRemoval {
                return recovery.profile == profile && recovery.viewer == stamp
            }
            return true
        }
    }

    struct Entry: Identifiable, Sendable {
        enum State { case completed, partial, missing, waiting, unavailable, changed }
        let record: DownloadRecord
        let state: State
        var identity: Identity?
        var verified: Int64?
        var estimated: Int64?
        var id: UUID { record.id }
        var removed: Bool { record.diskRemoval != nil }

        var canRemove: Bool {
            guard !removed, record.state == .completed, record.taskIdentifier == nil else { return false }
            return state == .missing || (identity != nil && (state == .completed || state == .partial))
        }

        var canCopy: Bool { canRemove && state == .completed && identity != nil && !record.isHLSPackage }
        var canRestore: Bool {
            removed && identity != nil && (state == .completed || state == .partial) &&
                record.diskRemoval?.identity == identity
        }
        var canDelete: Bool { canRestore || (removed && state == .missing) }

        func removing(for viewer: Viewer) throws -> DownloadRecord {
            guard viewer.admits(record), canRemove else { throw Failure.changed }
            var next = record.forLocalIndex
            next.diskRemoval = .init(profile: viewer.profile, viewer: viewer.stamp, identity: identity)
            return next
        }

        func restoring(for viewer: Viewer) throws -> DownloadRecord {
            guard viewer.admits(record), canRestore else { throw Failure.changed }
            var next = record
            next.diskRemoval = nil
            return next
        }

        func deletePackage(home: URL, for viewer: Viewer) throws {
            guard viewer.admits(record), canDelete, let path = record.hlsRelativePath else { throw Failure.changed }
            let live = package(record, home: home, playable: false, measured: nil)
            guard live.canDelete, live.identity == identity else { throw Failure.changed }
            guard identity != nil else { return }
            try FileManager.default.removeItem(at: home.appendingPathComponent(path))
        }

        /// Called only after permanent confirmation, with the freshly resolved managed directory.
        func deleteFile(in root: URL, for viewer: Viewer) throws {
            guard viewer.admits(record), canDelete, let file = managedName(record) else { throw Failure.changed }
            let directory = try Local(root, directory: true)
            guard directory.matches(record) else { throw Failure.unavailable }
            let current = try directory.identity(of: file)
            guard current == identity else { throw Failure.changed }
            guard let current else { return }
            guard current == record.diskRemoval?.identity, directory.current,
                  unlinkat(directory.fd, file, 0) == 0 else { throw Failure.unavailable }
        }
    }

    static func inspect(_ record: DownloadRecord, directory root: URL?) -> Entry {
        let unavailable = Entry(record: record, state: .unavailable)
        guard let file = managedName(record) else { return unavailable }
        guard record.state == .completed else {
            let progress = max(record.bytesDone, 0)
            return Entry(record: record, state: progress == 0 ? .waiting : .partial,
                         estimated: progress > 0 ? progress : nil)
        }
        guard let root, let directory = try? Local(root, directory: true),
              directory.matches(record) else { return unavailable }
        do {
            guard let identity = try directory.identity(of: file) else {
                return Entry(record: record, state: .missing)
            }
            if let removal = record.diskRemoval, removal.identity != identity {
                return Entry(record: record, state: .changed)
            }
            if record.macDownloadLocationID != nil,
               record.macDownloadStagedFileID != identity.inode || record.macDownloadStagedBytes != identity.bytes {
                return Entry(record: record, state: .changed)
            }
            let complete = identity.bytes > 0 && (record.bytesTotal <= 0 || record.bytesTotal == identity.bytes)
            return Entry(record: record, state: complete ? .completed : .partial,
                         identity: identity, verified: identity.bytes)
        } catch { return unavailable }
    }

    static func package(_ record: DownloadRecord, home: URL, playable: Bool, measured: Int64?) -> Entry {
        let unavailable = Entry(record: record, state: .unavailable)
        guard record.remoteURL != "vortx-offline://server", record.macDownloadLocationID == nil,
              record.localFilename == record.id.uuidString + ".movpkg" else { return unavailable }
        guard record.state == .completed else {
            return Entry(record: record, state: record.fractionComplete > 0 ? .partial : .waiting)
        }
        guard let path = record.hlsRelativePath, DownloadRecord.isSafeHLSPackageRelativePath(path),
              !path.utf8.contains(0) else { return unavailable }
        let url = home.appendingPathComponent(path)
        guard DownloadPackageSize.relativePath(for: url, home: home) == path,
              let package = try? Local(url, directory: true) else {
            if let parent = try? Local(url.deletingLastPathComponent(), directory: true) {
                var info = stat()
                if fstatat(parent.fd, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT {
                    return Entry(record: record, state: .missing)
                }
            }
            return unavailable
        }
        let identity = Identity(package.info)
        if let removal = record.diskRemoval, removal.identity != identity { return Entry(record: record, state: .changed) }
        return Entry(record: record, state: playable ? .completed : .partial,
                     identity: identity, verified: measured)
    }

    static func managedName(_ record: DownloadRecord) -> String? {
        guard record.remoteURL != "vortx-offline://server", !record.isHLSPackage,
              DownloadRecord.isManagedProgressiveFilename(record.localFilename, id: record.id),
              extensions.contains((record.localFilename as NSString).pathExtension.lowercased()) else { return nil }
        guard record.macDownloadLocationID != nil else { return record.localFilename }
        #if os(macOS)
        return record.macDownloadFilename
        #else
        return nil
        #endif
    }

    static let extensions: Set<String> = ["mp4", "mkv", "avi", "mov", "m4v", "webm", "ts", "flv", "wmv"]

    static func hasSpace(bytes: Int64, available: Int64?, reservations: [(Int64, Int64)]) -> Bool {
        guard bytes > 0, let available else { return false }
        var budget = DownloadStorageBudget(freeBytes: available)
        guard budget.reserve(total: bytes, done: 0) else { return false }
        for (total, done) in reservations where !budget.reserve(total: total, done: done) { return false }
        return true
    }

    /// Keep the picker grant with its descriptor. Reject links anywhere beneath the OS
    /// path prefix, remote mounts, cloud providers, aliases and files shared by hard links.
    final class Local: Sendable {
        let url: URL
        let fd: Int32
        let info: stat
        private let scoped: Bool

        init(_ url: URL, directory: Bool) throws {
            guard url.isFileURL, (url.host ?? "").isEmpty, url.query == nil, url.fragment == nil,
                  !url.path.utf8.contains(0), url.pathComponents.allSatisfy({ $0 != "." && $0 != ".." }),
                  !url.pathComponents.contains(where: { ["cloudstorage", "mobile documents", "file provider storage"].contains($0.lowercased()) })
            else { throw Failure.unavailable }
            #if os(tvOS)
            let access = false
            #else
            let access = url.startAccessingSecurityScopedResource()
            #endif
            var opened: Int32 = -1
            var accepted = false
            defer {
                if !accepted {
                    if opened >= 0 { Darwin.close(opened) }
                    #if !os(tvOS)
                    if access { url.stopAccessingSecurityScopedResource() }
                    #endif
                }
            }
            let values = try url.resourceValues(forKeys: [.volumeIsLocalKey, .isUbiquitousItemKey, .isAliasFileKey])
            guard values.volumeIsLocal == true, values.isUbiquitousItem != true, values.isAliasFile != true else {
                throw Failure.unavailable
            }
            let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK | (directory ? O_DIRECTORY : 0)
            let path = Self.localPath(url)
            opened = Darwin.open(path, flags)
            var info = stat(), volume = statfs()
            guard opened >= 0, fstat(opened, &info) == 0, fstatfs(opened, &volume) == 0,
                  volume.f_flags & UInt32(MNT_LOCAL) != 0,
                  info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
                  directory || (info.st_nlink == 1 && info.st_size > 0)
            else { throw Failure.unavailable }
            self.url = url
            self.scoped = access
            self.info = info
            self.fd = opened
            accepted = true
        }

        /// The system supplies both spellings of the same iOS container root.
        private static func localPath(_ url: URL) -> String {
            url.path.hasPrefix("/var/") ? "/private" + url.path : url.path
        }

        var current: Bool {
            var now = stat()
            guard lstat(Self.localPath(url), &now) == 0,
                  info.st_dev == now.st_dev, info.st_ino == now.st_ino else { return false }
            return info.st_mode & S_IFMT == S_IFDIR || (now.st_nlink == 1 && Identity(info) == Identity(now))
        }

        var available: Int64? {
            var volume = statfs()
            guard fstatfs(fd, &volume) == 0 else { return nil }
            let bytes = UInt64(volume.f_bsize).multipliedReportingOverflow(by: volume.f_bavail)
            return bytes.overflow ? nil : Int64(exactly: bytes.partialValue)
        }

        func matches(_ record: DownloadRecord) -> Bool {
            guard current else { return false }
            guard let location = record.macDownloadLocationID else { return true }
            #if os(macOS)
            return MacExternalDownloadTransfer.directoryHasMarker(fd, locationID: location)
            #else
            return false
            #endif
        }

        func identity(of filename: String) throws -> Identity? {
            var file = stat()
            guard !filename.isEmpty, !filename.contains("/"), !filename.utf8.contains(0),
                  filename != ".", filename != "..", current else { throw Failure.unavailable }
            guard fstatat(fd, filename, &file, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return nil }
                throw Failure.unavailable
            }
            guard file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1, file.st_dev == info.st_dev,
                  file.st_size >= 0 else { throw Failure.unavailable }
            return Identity(file)
        }

        deinit {
            Darwin.close(fd)
            #if !os(tvOS)
            if scoped { url.stopAccessingSecurityScopedResource() }
            #endif
        }
    }
}

extension DownloadRecord.DiskRemoval.Identity {
    init(_ file: stat) {
        self.init(device: file.st_dev, inode: file.st_ino, bytes: file.st_size,
                  modified: file.st_mtimespec.tv_sec, nanos: file.st_mtimespec.tv_nsec,
                  created: file.st_birthtimespec.tv_sec, birthNanos: file.st_birthtimespec.tv_nsec)
    }
}
