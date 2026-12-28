#if os(macOS)
import CoreServices
#endif
import CryptoKit
import Darwin
import Foundation
import os

/// Shared with the decoder queue. Once a picker or account boundary retires a
/// presentation, a return to the same profile must not make its old file usable.
final class DownloadSubtitleLifetime: Sendable {
    private let allowed = OSAllocatedUnfairLock(initialState: true)
    var isCurrent: Bool { allowed.withLock { $0 } }
    func retire() { allowed.withLock { $0 = false } }
}

/// One private, replaceable caption per completed copy and viewer. The index, video and
/// user-selected original never participate in the replacement. Persist only plain cues.
struct DownloadSubtitleFile: Equatable, Sendable {
    struct Saved: Sendable {
        let file: ViewerSubtitleFile.Loaded
        let language: String
    }

    struct Draft: Sendable {
        fileprivate let url: URL
        fileprivate let destination: DownloadSubtitleFile
        func discard() { try? FileManager.default.removeItem(at: url) }
    }

    private struct Envelope: Codable {
        let binding: String
        let language: String
        let srt: Data
    }

    // A sibling of Downloads, which Show in Finder exposes and may point to a shared volume.
    static var applicationSupport: URL {
        #if os(tvOS)
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        #else
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #endif
    }

    private let root: URL
    private let binding: String
    let url: URL
    static let changed = Notification.Name("vortx.offline-subtitle-changed")
    private static let limit = SubtitleTimingContract.VIEWER_FILE_MAX_BYTES + 4096

    init(root: URL, namespace: String, profile: UUID, download: UUID, media: [String]) {
        self.root = root
        let folder = Self.folder(namespace, profile, in: root)
        url = folder.appendingPathComponent(download.uuidString + ".caption")
        binding = Self.hash([folder.lastPathComponent, download.uuidString] + media)
    }

    /// A season copy follows a verified episode across releases. A download-specific
    /// companion is separate, even when its episode has a season copy as well.
    init(root: URL, namespace: String, profile: UUID, roster: String, viewer: String,
         series: String, video: String, season: Int, episode: Int) {
        self.root = root
        let folder = Self.folder(namespace, profile, in: root)
        binding = Self.hash([folder.lastPathComponent, "series", roster, viewer, series, video, String(season), String(episode)])
        url = folder.appendingPathComponent(Self.hash([roster]) + "." + Self.hash([viewer]) + "." + binding + ".episode-caption")
    }

    private static func hash(_ parts: [String]) -> String {
        var digest = SHA256()
        for part in parts {
            digest.update(data: Data("\(part.utf8.count):\(part)".utf8))
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func directory(in root: URL) -> URL {
        root.appendingPathComponent("VortXOfflineSubtitles", isDirectory: true)
    }

    private static func folder(_ namespace: String, _ profile: UUID, in root: URL) -> URL {
        directory(in: root).appendingPathComponent(hash([namespace, profile.uuidString]), isDirectory: true)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory
    }

    static func isPrivateCaption(_ file: URL) -> Bool {
        var info = stat()
        return lstat(file.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG
            && info.st_nlink == 1 && (info.st_mode & 0o7777) == 0o600
    }

    #if os(macOS)
    // An effective backup flag can be inherited from an ancestor. Verify the item's
    // own sticky exclusion, through the directory descriptor, without following links.
    static func isBackupMarker(_ data: Data) -> Bool {
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard data.count <= 1024,
              let value = try? PropertyListSerialization.propertyList(from: data, format: &format) as? String
        else { return false }
        return format == .binary && value == "com.apple.backupd"
    }

    static func hasOwnBackupExclusion(_ folder: URL) -> Bool {
        let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = buffer.withUnsafeMutableBytes {
            fgetxattr(descriptor, "com.apple.metadata:com_apple_backup_excludeItem", $0.baseAddress, $0.count, 0, 0)
        }
        return count > 0 && isBackupMarker(Data(buffer.prefix(count)))
    }
    #endif

    private static func excludeFromBackup(_ folder: URL) throws {
        #if os(macOS)
        let status = CSBackupSetItemExcluded(folder as CFURL, true, false)
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        guard hasOwnBackupExclusion(folder) else { throw CocoaError(.fileReadCorruptFile) }
        #else
        var target = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
        var fresh = URL(fileURLWithPath: folder.path, isDirectory: true)
        fresh.removeAllCachedResourceValues()
        guard try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw ViewerSubtitleFile.Failure.unreadable
        }
        #endif
    }

    private var validFolder: Bool {
        Self.isDirectory(root) && Self.isDirectory(Self.directory(in: root))
            && Self.isDirectory(url.deletingLastPathComponent())
    }

    /// A fresh inode on every atomic replacement. A picker or read that outlasted a
    /// replacement must not publish over the new one.
    var revision: UInt64? {
        guard validFolder, let info = try? FileManager.default.attributesOfItem(atPath: url.path),
              info[.type] as? FileAttributeType == .typeRegular,
              (info[.referenceCount] as? NSNumber)?.intValue == 1 else { return nil }
        return (info[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    private func checksum(_ language: String, _ bytes: Data) -> String {
        var digest = SHA256()
        digest.update(data: Data((binding + language).utf8))
        digest.update(data: bytes)
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func valid(_ language: String) -> Bool {
        (2...16).contains(language.utf8.count) && language.allSatisfy { $0.isASCII && ($0.isLetter || $0 == "-") }
    }

    func load(permitsUse: @escaping @Sendable () -> Bool = { true }) throws -> Saved? {
        guard let original = revision else { return nil }
        guard permitsUse(), let handle = try? FileHandle(forReadingFrom: url) else {
            throw ViewerSubtitleFile.Failure.unreadable
        }
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: Self.limit + 1), data.count <= Self.limit else {
            throw ViewerSubtitleFile.Failure.tooBig
        }
        let saved = try PropertyListDecoder().decode(Envelope.self, from: data)
        guard Self.valid(saved.language), saved.binding == checksum(saved.language, saved.srt),
              revision == original, permitsUse() else {
            throw ViewerSubtitleFile.Failure.unreadable
        }
        let file = try ViewerSubtitleFile.load(saved.srt, fileName: "Offline subtitles (\(saved.language))",
                                               permitsUse: { permitsUse() && revision == original }).get()
        // A timing record for a separately opened file must not supply a
        // prepared correction for an offline, revocable companion.
        let key = "file:download:" + binding + ":" + file.subtitleKey
        return Saved(file: .init(source: file.source, title: file.title, subtitleKey: key), language: saved.language)
    }

    /// Run off the UI thread. An uncommitted file lives only in the app's temporary
    /// directory, never in a profile that may have since been removed.
    func stage(_ input: URL, language: String) throws -> Draft {
        guard Self.valid(language) else { throw ViewerSubtitleFile.Failure.unreadable }
        return try stage(bytes: ViewerSubtitleFile.read(contentsOf: input).get(), language: language)
    }

    func stage(bytes: Data, language: String) throws -> Draft {
        guard Self.valid(language) else { throw ViewerSubtitleFile.Failure.unreadable }
        let clean = try ViewerSubtitleFile.load(bytes, fileName: "Offline subtitles").get()
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(Envelope(binding: checksum(language, clean.source.data),
                                               language: language, srt: clean.source.data))
        guard data.count <= Self.limit else { throw ViewerSubtitleFile.Failure.tooBig }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var options: Data.WritingOptions = [.withoutOverwriting]
        #if os(iOS)
        options.insert(.completeFileProtection)
        #endif
        do {
            try data.write(to: temp, options: options)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
            return Draft(url: temp, destination: self)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    /// Commit, remove and purge are serialised with the live download/profile checks.
    @MainActor func commit(_ draft: Draft, replacing previous: UInt64?, isCurrent: () -> Bool) throws {
        guard draft.destination == self, isCurrent(), Self.isDirectory(root) else {
            throw ViewerSubtitleFile.Failure.unreadable
        }
        for folder in [Self.directory(in: root), url.deletingLastPathComponent()] {
            if !Self.isDirectory(folder) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            }
            guard Self.isDirectory(folder) else { throw ViewerSubtitleFile.Failure.unreadable }
            try Self.excludeFromBackup(folder)
        }
        guard validFolder, revision == previous, Self.isPrivateCaption(draft.url), isCurrent() else {
            throw ViewerSubtitleFile.Failure.unreadable
        }
        guard rename(draft.url.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    @MainActor func remove(replacing previous: UInt64?) throws {
        guard previous != nil, revision == previous else { throw ViewerSubtitleFile.Failure.unreadable }
        try FileManager.default.removeItem(at: url)
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    /// An inactive profile can be restricted or rebound before its next visit. Keep only
    /// this roster's season files, and check the selected credential too for the active viewer.
    @MainActor static func reconcileSeason(_ profile: UUID, namespace: String, roster: String?, viewer: String?, in root: URL) {
        let parent = folder(namespace, profile, in: root)
        guard isDirectory(root), isDirectory(directory(in: root)), isDirectory(parent),
              let files = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        else { return }
        let prefix = roster.map { hash([$0]) + "." + (viewer.map { hash([$0]) + "." } ?? "") }
        for file in files where file.pathExtension == "episode-caption" && !isDirectory(file) {
            if let prefix, file.lastPathComponent.hasPrefix(prefix) { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    @MainActor static func removeProfile(_ profile: UUID, namespace: String, in root: URL) {
        let viewer = folder(namespace, profile, in: root)
        guard isDirectory(root), isDirectory(directory(in: root)), isDirectory(viewer) else { return }
        try? FileManager.default.removeItem(at: viewer)
        NotificationCenter.default.post(name: changed, object: nil)
    }

    @MainActor static func removeDownload(_ download: UUID, in root: URL) {
        let parent = directory(in: root)
        guard isDirectory(root), isDirectory(parent),
              let viewers = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        else { return }
        for viewer in viewers where isDirectory(viewer) {
            let caption = viewer.appendingPathComponent(download.uuidString + ".caption")
            try? FileManager.default.removeItem(at: caption)
        }
        NotificationCenter.default.post(name: changed, object: nil)
    }
}
