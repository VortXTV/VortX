import Foundation

/// Mirrors important log lines into Caches/diagnostics.log so they can be
/// pulled off a real device over the pairing tunnel (devicectl) without Console
/// access. The unified log is unreachable from a network-only Apple TV via CLI,
/// which made remote debugging of device-only bugs (the HDR display switch)
/// effectively impossible; this file is the escape hatch.
enum DiagnosticsLog {
    private static let queue = DispatchQueue(label: "stremiox.diaglog", qos: .utility)
    private static let byteLimit = 512 * 1024

    // Caches, not Documents: the tvOS sandbox DENIES writes to Documents on real
    // hardware (seen live: "deny(1) file-write-create .../Documents/diagnostics.log").
    // The simulator allows it, which is how this shipped wrong once. Caches is the
    // only sanctioned writable persistent-ish location on tvOS.
    private static let fileURL: URL = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("diagnostics.log")

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    /// Synchronous append: returns only after the line is on disk. Use for crash
    /// breadcrumbs around suspect statements, where an async write would still be
    /// sitting in the queue when the process dies.
    static func logSync(_ category: String, _ message: String) {
        queue.sync { append(durableLine(category, message)) }
        mirrorToProbe(category, message)
    }

    /// Append one line. Safe from any thread; never throws, never blocks the caller.
    static func log(_ category: String, _ message: String) {
        let line = durableLine(category, message)
        queue.async { append(line) }
        mirrorToProbe(category, message)
    }

    /// Flush every queued durable write and return a coherent point-in-time image for a user-requested
    /// diagnostic export. Export runs away from the playback/render path, so this synchronous queue barrier
    /// cannot stall playback, while an export opened immediately after an event includes that event rather
    /// than an arbitrarily older on-disk prefix. Unlike `VXProbe.logSnapshot()`, this snapshot is never
    /// consumed: the always-on breadcrumb remains available for device-pairing retrieval and later exports.
    static func snapshot() -> DiagnosticsLogSnapshot {
        queue.sync {
            let bytes = (try? DiagnosticLogFile.tail(of: fileURL, limit: byteLimit).data) ?? Data()
            return DiagnosticsLogSnapshot(contents: String(decoding: bytes, as: UTF8.self))
        }
    }

    /// This channel is ALWAYS ON. Unlike `VXProbe` there is no launch flag and no Settings toggle in front
    /// of it: `log`/`logSync` append for every user of every build, ~512 KiB durable in Caches, from 409
    /// important call sites carrying library ids, catalog ids, video ids, stream names, URL
    /// components, imported list titles and localized errors. Only the `mirrorToProbe` hop below is gated.
    ///
    /// So BOTH fields go through the shared bounded formatter before this file's own disk append, rather
    /// than only the ones that happen to be mirrored into the probe log. `category` is included because it
    /// is a free-form `String` from those same 152 call sites: an unguarded parameter means there is no
    /// chokepoint, and this is the chokepoint. The formatter also caps the COMPLETE line (timestamp,
    /// brackets, category, spacing and newline included) and neutralises control characters, so a message
    /// containing a newline can no longer forge a second entry with an attacker-chosen timestamp.
    private static func durableLine(_ category: String, _ message: String) -> String {
        VXProbeRedaction.durableLine(timestamp: stamp.string(from: Date()), category: category, message: message)
    }

    /// Mirror into the EXPORTABLE probe log (Caches/vortx-diag.log) when the owner has opted in. The normal
    /// in-app export also includes a bounded, clearly labelled, non-consuming tail of this always-on file,
    /// so a probe-off customer export is still actionable. Gated on VXProbe.enabled so probe-off playback
    /// pays nothing; VXProbeFileLog.record is async on its own utility queue and never calls back into
    /// DiagnosticsLog, so there is no recursion.
    private static func mirrorToProbe(_ category: String, _ message: String) {
        guard VXProbe.enabled else { return }
        VXProbeFileLog.shared.record(category: category, message: message)
    }

    private static func append(_ line: String) {
        try? DiagnosticLogFile.append(Data(line.utf8), to: fileURL, limit: byteLimit, keep: 384 * 1024)
    }
}

/// The owning channel serializes access. Offsets and limits are bytes, never character counts.
enum DiagnosticLogFile {
    struct Tail {
        let data: Data
        let isWholeFile: Bool
    }

    static func tail(of url: URL, limit: Int) throws -> Tail {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        // Look one byte behind the window so a record starting exactly at the cut survives.
        let length = Int(min(size, UInt64(limit) + 1))
        try handle.seek(toOffset: size - UInt64(length))
        let bytes = try handle.read(upToCount: length) ?? Data()
        guard bytes.count == length else { throw CocoaError(.fileReadUnknown) }
        let first = length > limit ? (bytes.firstIndex(of: 0x0A).map { $0 + 1 } ?? length) : 0
        let end = bytes.lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
        guard first < end else { return Tail(data: Data(), isWholeFile: size == 0) }
        let whole = first == 0 && end == length
        return Tail(data: whole ? bytes : bytes.subdata(in: first..<end), isWholeFile: whole)
    }

    /// Only complete, already scrubbed records enter this file. A partial crash write is
    /// discarded before the next append, never joined to the next timestamp.
    static func append(_ line: Data, to url: URL, limit: Int, keep: Int) throws {
        guard line.last == 0x0A, line.count <= limit else { return }
        guard FileManager.default.fileExists(atPath: url.path) else {
            try line.write(to: url, options: .atomic)
            return
        }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        let room = limit - line.count
        if size <= UInt64(room) {
            if size == 0 { try handle.write(contentsOf: line); return }
            try handle.seek(toOffset: size - 1)
            if try handle.read(upToCount: 1)?.first == 0x0A {
                try handle.write(contentsOf: line)
                return
            }
        }
        let retained = size > UInt64(room) ? min(keep, room) : room
        var next = try tail(of: url, limit: retained).data
        next.append(line)
        try next.write(to: url, options: .atomic)
    }
}

/// Staged shares are disposable after one day. Never treat a Finder export, cache file or
/// an ambiguous legacy file in the temporary root as our staged copy.
enum DiagnosticExportFiles {
    private static let prefix = "vortx-diag-"
    private static let filename = "vortx-diag.log"

    static func stage(_ data: Data, in root: URL) throws -> URL {
        let directory = root.appendingPathComponent(prefix + UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let destination = directory.appendingPathComponent(filename)
        do {
            try data.write(to: destination, options: .atomic)
            return destination
        } catch {
            try? FileManager.default.removeItem(at: destination)
            _ = rmdir(directory.path)
            throw error
        }
    }

    static func expire(in root: URL, now: Date = Date()) {
        let files = FileManager.default
        let cutoff = now.addingTimeInterval(-24 * 60 * 60)
        guard let entries = files.enumerator(at: root, includingPropertiesForKeys: nil,
                                             options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) else { return }
        for case let folder as URL in entries {
            let name = folder.lastPathComponent
            guard name.hasPrefix(prefix),
                  let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
                  name == prefix + id.uuidString.lowercased(),
                  let dir = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  dir.isDirectory == true, dir.isSymbolicLink == false else { continue }
            let file = folder.appendingPathComponent(filename)
            guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  info.isRegularFile == true, info.isSymbolicLink == false,
                  let date = info.contentModificationDate, date < cutoff else { continue }
            try? files.removeItem(at: file)
            _ = rmdir(folder.path) // Only if empty. Never recursively remove other files.
        }
    }
}

/// The always-on log has no delivery acknowledgement or consume lifecycle. It is intentionally a contents-
/// only snapshot, keeping that distinction explicit at the type boundary from `VXProbeLogSnapshot`.
struct DiagnosticsLogSnapshot: Sendable {
    let contents: String
}
