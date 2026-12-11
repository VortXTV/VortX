import CryptoKit
import Foundation

// The small parts of the subtitle timing coordinator (design section 7, tasks A5 to A7): a step row's detail, the
// subtitle keys saved timings are filed under (design 5.9), the private temporary files prepared subtitles are
// written to, and the production timer, clock and off-main workers the tests replace.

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

    /// Writes `data` to a new private temporary file; nil when it cannot. The text never leaves the device.
    nonisolated static func writeLocalFile(_ data: Data, format: String) -> URL? {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vortx-subtitle-timing", isDirectory: true)
        let suffix = ["srt", "vtt", "ass"].contains(format) ? format : "srt"
        let file = directory.appendingPathComponent(UUID().uuidString + "." + suffix)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch {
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
