#if !os(tvOS)
import Darwin
import Foundation

/// One foreground copy between local descriptors. A user-picked input is read-only.
/// Publication is exclusive, after re-opening and comparing every byte of the draft.
enum DownloadDiskCopy {
    typealias Local = DownloadDisk.Local
    typealias Failure = DownloadDisk.Failure
    typealias Identity = DownloadDisk.Identity

    static func isOutsideLibrary(_ url: URL, support: URL) -> Bool {
        guard url.isFileURL, (url.host ?? "").isEmpty else { return false }
        let path = url.standardizedFileURL.path.lowercased()
        let library = support.standardizedFileURL.path.lowercased()
        guard path != library, !path.hasPrefix(library + "/"),
              !url.pathComponents.contains(where: { $0.lowercased().hasSuffix(".movpkg") ||
                  $0.lowercased() == "vortx downloads" || $0.lowercased() == "serveroriginals" ||
                  $0.lowercased() == "offlinevideos" || $0.lowercased().hasSuffix(".live-recordings") }) else { return false }
        return true
    }

    struct Source: Sendable {
        let handle: Local
        let suffix: String
        var bytes: Int64 { handle.info.st_size }

        init(_ url: URL, expected: Identity? = nil) throws {
            let suffix = url.pathExtension.lowercased()
            guard DownloadDisk.extensions.contains(suffix) else { throw Failure.unavailable }
            let handle = try Local(url, directory: false)
            if let expected {
                guard expected == Identity(handle.info) else { throw Failure.changed }
            } else {
                #if os(macOS)
                // The bookmarked external directory can be renamed by its owner.
                var marker = stat()
                let parent = url.deletingLastPathComponent()
                guard lstat(parent.appendingPathComponent(".vortx-download-location").path, &marker) != 0,
                      errno == ENOENT else { throw Failure.unavailable }
                #endif
                // Picker content types can be inferred from an arbitrary filename.
                var head = [UInt8](repeating: 0, count: 384)
                let count = head.withUnsafeMutableBytes { pread(handle.fd, $0.baseAddress!, $0.count, 0) }
                guard count >= 12, head.starts(with: [0x1a, 0x45, 0xdf, 0xa3]) ||
                    head[4..<8].elementsEqual("ftyp".utf8) ||
                    (head.starts(with: "RIFF".utf8) && head[8..<12].elementsEqual("AVI ".utf8)) ||
                    head.starts(with: "FLV".utf8) || head.starts(with: [0x30, 0x26, 0xb2, 0x75, 0x8e, 0x66]) ||
                    (count > 376 && head[0] == 0x47 && head[188] == 0x47 && head[376] == 0x47)
                else { throw Failure.unavailable }
            }
            self.handle = handle
            self.suffix = suffix
        }
    }

    struct Folder: Sendable {
        let handle: Local
        var available: Int64? { handle.available }

        init(_ url: URL) throws {
            let handle = try Local(url, directory: true)
            var marker = stat()
            guard fstatat(handle.fd, ".vortx-download-location", &marker, AT_SYMLINK_NOFOLLOW) != 0,
                  errno == ENOENT else { throw Failure.unavailable }
            self.handle = handle
        }
    }

    /// The user may have renamed the selected folder during a transfer. Roll back
    /// only the file we created, through the original descriptor, even in that case.
    private static func discard(_ name: String, in output: Local, created: stat, verified: Identity? = nil) {
        var file = stat()
        guard fstatat(output.fd, name, &file, AT_SYMLINK_NOFOLLOW) == 0,
              file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1,
              file.st_dev == created.st_dev, file.st_ino == created.st_ino,
              verified == nil || verified == Identity(file) else { return }
        unlinkat(output.fd, name, 0)
    }

    private static func read(_ fd: Int32, offset: Int64, count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            var done = 0
            while done < count {
                let n = pread(fd, buffer.baseAddress!.advanced(by: done), count - done, offset + Int64(done))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw Failure.verification }
                done += n
            }
        }
        return data
    }

    static func copy(_ source: Source, to folder: Folder,
                     reservations: [(Int64, Int64)] = [],
                     current: @MainActor @Sendable () -> Bool,
                     progress: @MainActor @Sendable (Double) -> Void,
                     published: @MainActor @Sendable () throws -> Void = {}) async throws -> String {
        let input = source.handle, output = folder.handle, size = source.bytes
        guard !Task.isCancelled, await current(), input.current, output.current else { throw Failure.changed }
        guard DownloadDisk.hasSpace(bytes: size, available: folder.available, reservations: reservations)
        else { throw Failure.noSpace }

        let token = UUID().uuidString
        let draft = ".vortx-" + token + ".partial"
        let name = "Video-" + token.prefix(8) + "." + source.suffix
        let fd = openat(output.fd, draft, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { Darwin.close(fd) }
        var initial = stat()
        guard fstat(fd, &initial) == 0 else { throw Failure.unavailable }
        let created = initial
        defer { discard(draft, in: output, created: created) }
        guard initial.st_mode & S_IFMT == S_IFREG, initial.st_nlink == 1,
              initial.st_mode & 0o077 == 0, initial.st_uid == geteuid() else { throw Failure.unavailable }

        let block = 1_048_576
        var offset: Int64 = 0
        while offset < size {
            try Task.checkCancellation()
            guard await current(), input.current, output.current else { throw Failure.changed }
            if offset % Int64(16 * block) == 0,
               !DownloadDisk.hasSpace(bytes: size - offset, available: folder.available, reservations: reservations) {
                throw Failure.noSpace
            }
            let data = try read(input.fd, offset: offset, count: min(block, Int(size - offset)))
            try data.withUnsafeBytes { buffer in
                var done = 0
                while done < buffer.count {
                    let n = Darwin.write(fd, buffer.baseAddress!.advanced(by: done), buffer.count - done)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw errno == ENOSPC ? Failure.noSpace : Failure.unavailable }
                    done += n
                }
            }
            offset += Int64(data.count)
            await progress(0.5 * Double(offset) / Double(size))
        }

        guard fsync(fd) == 0, let written = try output.identity(of: draft),
              written.inode == created.st_ino, written.bytes == size else { throw Failure.verification }
        let reader = openat(output.fd, draft, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard reader >= 0 else { throw Failure.verification }
        defer { Darwin.close(reader) }
        var opened = stat()
        guard fstat(reader, &opened) == 0, Identity(opened) == written else { throw Failure.verification }
        offset = 0
        while offset < size {
            try Task.checkCancellation()
            guard await current(), input.current, output.current else { throw Failure.changed }
            let length = min(block, Int(size - offset))
            guard try read(reader, offset: offset, count: length) == read(input.fd, offset: offset, count: length)
            else { throw Failure.verification }
            offset += Int64(length)
            await progress(0.5 + 0.5 * Double(offset) / Double(size))
        }

        // Admission, exclusive publication and any approved index change share one actor turn.
        try await MainActor.run {
            guard !Task.isCancelled, current(), input.current, output.current,
                  try output.identity(of: draft) == written else { throw Failure.changed }
            guard renameatx_np(output.fd, draft, output.fd, name, UInt32(RENAME_EXCL)) == 0 else {
                throw Failure.unavailable
            }
            do {
                guard try output.identity(of: name) == written, current(), input.current,
                      !Task.isCancelled else { throw Failure.changed }
                try published()
            } catch {
                discard(name, in: output, created: created, verified: written)
                throw error
            }
        }
        return name
    }
}
#endif
