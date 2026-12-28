#if os(iOS) || os(macOS)
import CoreText
import Darwin
import SwiftUI

/// One single-face SFNT from the system picker. No font is registered, even for the process.
struct SubtitleLocalFont: Sendable {
    static let byteLimit = 4 * 1024 * 1024
    fileprivate let bytes: Data

    private init(bytes: Data) { self.bytes = bytes }

    static func read(_ url: URL) -> Self? {
        guard ["ttf", "otf"].contains(url.pathExtension.lowercased()), url.isFileURL,
              (url.host ?? "").isEmpty || url.host == "localhost" else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let candidate = readLocal(url), candidate.face != nil else { return nil }
        return candidate
    }

    fileprivate static func readLocal(_ url: URL) -> Self? {
        guard !Task.isCancelled, let info = try? url.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .isAliasFileKey, .volumeIsLocalKey, .isUbiquitousItemKey, .fileSizeKey
        ]), info.volumeIsLocal == true, info.isRegularFile == true, info.isSymbolicLink != true,
            info.isAliasFile != true, info.isUbiquitousItem != true, let size = info.fileSize,
            (12...byteLimit).contains(size) else { return nil }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            var entry = stat()
            guard let path, lstat(path, &entry) == 0, entry.st_flags & UInt32(SF_DATALESS) == 0,
                  entry.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return Int32(-1) }
            return open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        }
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var file = stat()
        var volume = statfs()
        guard fstat(fd, &file) == 0, file.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              file.st_size == size, file.st_flags & UInt32(SF_DATALESS) == 0,
              fstatfs(fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        var data = Data()
        do {
            while data.count <= size {
                guard !Task.isCancelled else { return nil }
                guard let chunk = try handle.read(upToCount: min(65_536, size + 1 - data.count)),
                      !chunk.isEmpty else { break }
                data.append(chunk)
            }
        } catch { return nil }
        guard data.count == size, data.starts(with: [0, 1, 0, 0]) || data.starts(with: "OTTO".utf8) else { return nil }
        return Self(bytes: data)
    }

    fileprivate var face: CTFont? {
        guard let provider = CGDataProvider(data: bytes as CFData), let font = CGFont(provider),
              font.numberOfGlyphs > 1, font.unitsPerEm > 0, font.postScriptName != nil else { return nil }
        let face = CTFontCreateWithGraphicsFont(font, 24, nil, nil)
        let height = CTFontGetAscent(face) + CTFontGetDescent(face)
        guard height.isFinite, (6...96).contains(height), CTFontGetGlyphCount(face) > 1 else { return nil }
        return face
    }
}

extension SubtitleAppearanceActions {
    private func fontURL(_ id: UUID, root: URL?) -> URL? {
        guard let root, let profileID = UUID(uuidString: viewer.profile) else { return nil }
        return root.appendingPathComponent(profileID.uuidString, isDirectory: true).appendingPathComponent(id.uuidString)
    }

    func localFont(root: URL? = CaptionLookStorage.root) -> CTFont? {
        guard let id = look.adjustments.fontID, id == local.importedFont,
              current, mayManage, let url = fontURL(id, root: root) else { return nil }
        return SubtitleLocalFont.readLocal(url)?.face
    }

    func previewFont() async -> CTFont? {
        guard let id = look.adjustments.fontID, id == local.importedFont,
              current, mayManage, let url = fontURL(id, root: CaptionLookStorage.root) else { return nil }
        let job = Task.detached(priority: .userInitiated) { SubtitleLocalFont.readLocal(url) }
        let candidate = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        guard !Task.isCancelled, mayManage, SubtitleStyle.Local.read(viewer.key).adjustments.fontID == id else { return nil }
        return candidate?.face
    }

    func install(_ font: SubtitleLocalFont, root: URL? = CaptionLookStorage.root) -> Bool {
        let id = UUID()
        guard current, mayManage, local.importedFont == nil,
              let url = fontURL(id, root: root) else { return false }
        do {
            var directory = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try directory.setResourceValues(flags)
            #if os(iOS)
            try font.bytes.write(to: url, options: [.withoutOverwriting, .completeFileProtection])
            #else
            try font.bytes.write(to: url, options: .withoutOverwriting)
            #endif
        } catch { return false }
        var record = local
        record.privateStamp = grant?.stamp
        record.importedFont = id
        record.adjustments.fontID = id
        guard persist(record) else {
            try? FileManager.default.removeItem(at: url)
            return false
        }
        return true
    }

    func removeFont(root: URL? = CaptionLookStorage.root) -> Bool {
        guard current, mayManage, let id = local.importedFont,
              let url = fontURL(id, root: root) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // A cache eviction already removed this private copy.
        } catch { return false }
        var record = local
        record.clearFont()
        return persist(record)
    }
}
#endif
