import CryptoKit
import Foundation

// The small parts of the subtitle timing coordinator (design section 7, tasks A5 to A8): a step row's detail, the
// subtitle keys saved timings are filed under and their debounced writes (design 5.9), the private temporary files
// prepared subtitles are written to, and the production timer, clock and off-main workers the tests replace.

extension SubtitleTimingCoordinator {
    nonisolated private static let keyCharacters = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789:-_.")
    nonisolated private static let languageCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")

    static let sleepingTimer: SubtitleTimingTimer = { seconds, fire in
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            fire()
        }
    }

    /// Parsing, retiming and writing a prepared file never run on the main actor (design 5.7).
    static let detachedWorker: SubtitleTimingWorker = { work, done in
        Task.detached(priority: .userInitiated) {
            let file = work()
            await MainActor.run { done(file) }
        }
    }

    /// The line tool's list is read off the main actor too (design S3).
    static let detachedLineWorker: SubtitleTimingLineWorker = { work, done in
        Task.detached(priority: .userInitiated) {
            let cues = work()
            await MainActor.run { done(cues) }
        }
    }

    /// The detail a row shows: the current hand value on the step rows.
    func detail(for row: SubtitleTimingRow) -> String {
        guard row.stepSeconds != nil else { return row.copy.detail ?? "" }
        return String(format: "%+.1fs", handSeconds)
    }

    static let uptimeClock: SubtitleTimingClock = { Int64((ProcessInfo.processInfo.systemUptime * 1000).rounded()) }

    /// A player position for the hand tools, in whole milliseconds on the cue timeline. Not finite or below
    /// zero reads as zero; past the timeline it is held at its end.
    nonisolated static func positionMs(seconds: Double) -> Int64 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let limit = SubtitleTimingContract.CUE_TIMELINE_MAX_MS
        return seconds * 1000 >= Double(limit) ? limit : Int64((seconds * 1000).rounded())
    }

    // MARK: - Subtitle keys (design 5.9)

    /// An add-on file: a hash of its URL. The raw URL is never stored.
    nonisolated static func addonKey(url: String) -> String {
        SubtitleTimingContract.SUBTITLE_KEY_ADDON_PREFIX + digest(url)
    }

    /// A community file: its pool id, or a hash of it when the id is not a plain identifier.
    nonisolated static func poolKey(id: String) -> String {
        let plain = !id.isEmpty && id.utf8.count <= 64 && id.unicodeScalars.allSatisfy { keyCharacters.contains($0) }
        return SubtitleTimingContract.SUBTITLE_KEY_POOL_PREFIX + (plain ? id : digest(id))
    }

    /// An embedded track: its language and a hash of its title.
    nonisolated static func embeddedKey(language: String, title: String) -> String {
        let scalars = language.lowercased().unicodeScalars.filter { languageCharacters.contains($0) }.prefix(16)
        let code = String(String.UnicodeScalarView(scalars))
        return SubtitleTimingContract.SUBTITLE_KEY_EMBEDDED_PREFIX + (code.isEmpty ? "und" : code) + ":" + digest(title)
    }

    nonisolated private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Prepared files

    /// The private temporary folder prepared subtitles are written to.
    nonisolated static var localFileFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("vortx-subtitle-timing", isDirectory: true)
    }

    /// When this run first made a coordinator: a prepared file older than that was left by an earlier run.
    nonisolated private static let firstCoordinator = Date()

    /// Removes the prepared files an earlier run left behind (it crashed, or quit during its last title). Files
    /// this run wrote stay with the load that owns them.
    nonisolated static func removeLeftoverLocalFiles() {
        let started = firstCoordinator
        let manager = FileManager.default
        let key = URLResourceKey.contentModificationDateKey
        guard let files = try? manager.contentsOfDirectory(at: localFileFolder, includingPropertiesForKeys: [key]) else { return }
        for file in files {
            guard let modified = (try? file.resourceValues(forKeys: [key]))?.contentModificationDate,
                  modified < started else { continue }
            try? manager.removeItem(at: file)
        }
    }

    /// Writes `data` to a new temporary file only this app can read (created exclusively, never through a
    /// link); nil when it cannot. The text never leaves the device.
    nonisolated static func writeLocalFile(_ data: Data, format: String) -> URL? {
        let directory = localFileFolder
        let suffix = ["srt", "vtt", "ass"].contains(format) ? format : "srt"
        let file = directory.appendingPathComponent(UUID().uuidString + "." + suffix)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            return nil
        }
        let descriptor = file.path.withCString { open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600) }
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        return file
    }

    /// A prepared timing file: plain SRT written to a private temporary file.
    nonisolated static func writePreparedFile(_ data: Data) -> SubtitleTimingPreparedFile? {
        guard !data.isEmpty, let url = writeLocalFile(data, format: "srt") else { return nil }
        return SubtitleTimingPreparedFile(url: url, bytes: data.count)
    }
}

/// Saved hand timings (design 5.9): read when a subtitle is mounted, written one burst of changes at a time. A write
/// still waiting goes out at once before a write for another subtitle or profile, and on `flush`.
@MainActor
final class SubtitleTimingSaves {
    private struct Pending {
        let key: SubtitleTimingKey
        let profile: String
        let record: SubtitleTimingRecord?
    }

    private let defaults: UserDefaults
    private let timer: SubtitleTimingTimer
    private var pending: Pending?
    private var ticket = 0

    init(defaults: UserDefaults, timer: @escaping SubtitleTimingTimer) {
        self.defaults = defaults
        self.timer = timer
    }

    /// The saved record of `subtitleKey` for this title and profile, adopting an older saved offset once.
    func record(scope: SubtitleTimingScope?, profile: String?, subtitleKey: String) -> SubtitleTimingRecord? {
        guard let scope, let profile, let key = SubtitleTimingKey(scope: scope, subtitleKey: subtitleKey) else { return nil }
        return SubtitleTimingMemory.record(for: key, profile: profile, defaults: defaults)
            ?? SubtitleTimingMemory.adoptLegacy(scope: scope, into: key, profile: profile, defaults: defaults)
    }

    /// Writes `record` (nil forgets) `seconds` after the last change to it.
    func save(_ record: SubtitleTimingRecord?, scope: SubtitleTimingScope?, profile: String?, subtitleKey: String,
              after seconds: Double) {
        guard let scope, let profile, let key = SubtitleTimingKey(scope: scope, subtitleKey: subtitleKey) else { return }
        if let waiting = pending, waiting.key != key || waiting.profile != profile { flush() }
        pending = Pending(key: key, profile: profile, record: record)
        ticket &+= 1
        let current = ticket
        timer(seconds) { [weak self] in
            guard let self, self.ticket == current else { return }
            self.flush()
        }
    }

    /// Writes the waiting record now.
    func flush() {
        guard let waiting = pending else { return }
        pending = nil
        SubtitleTimingMemory.save(waiting.record, for: waiting.key, profile: waiting.profile, defaults: defaults)
    }
}
