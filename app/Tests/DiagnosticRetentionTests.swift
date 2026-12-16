// Compile with DiagnosticsLog.swift, VXProbe.swift, VXDiagExportPolicy.swift, VXProbeRedaction.swift
// and ServerDiagnostics.swift. Pass a scratch directory to keep all fixtures away from the app cache.
import Foundation

@main
struct DiagnosticRetentionTests {
    static func main() throws {
        let files = FileManager.default
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let log = root.appendingPathComponent("sample.log")
        let line = Data("recent 日🌞\n".utf8)
        let added = Data("new\n".utf8)
        let limit = line.count + added.count
        var checks = 0
        func check(_ ok: Bool, _ label: String) {
            precondition(ok, label)
            checks += 1
        }
        try (Data("old\n".utf8) + line).write(to: log)
        let suffix = try DiagnosticLogFile.tail(of: log, limit: line.count)
        check(suffix.data == line && !suffix.isWholeFile, "exact cut keeps the first complete line")
        check(try DiagnosticLogFile.tail(of: log, limit: line.count - 1).data.isEmpty, "partial line")
        try DiagnosticLogFile.append(added, to: log, limit: limit, keep: line.count)
        let rotated = try DiagnosticLogFile.tail(of: log, limit: limit)
        check(rotated.isWholeFile && rotated.data == line + added, "rotate before crossing the byte limit")
        try (added + Data("torn".utf8)).write(to: log)
        let torn = try DiagnosticLogFile.tail(of: log, limit: limit)
        check(!torn.isWholeFile && torn.data == added, "no receipt for an interrupted file")
        try DiagnosticLogFile.append(added, to: log, limit: limit, keep: line.count)
        check(try Data(contentsOf: log) == added + added, "discard an interrupted suffix before appending")
        let handle = try FileHandle(forWritingTo: log)
        try handle.truncate(atOffset: 128 * 1024 * 1024)
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: Data([10]) + line)
        try handle.close()
        check(try DiagnosticLogFile.tail(of: log, limit: line.count).data == line, "oversized legacy log")
        try DiagnosticLogFile.append(added, to: log, limit: limit, keep: line.count)
        check(try Data(contentsOf: log) == line + added, "oversized rollover remains bounded")

        let now = Date(timeIntervalSince1970: 2_000_000_000)
        func age(_ url: URL, _ seconds: Double = 86401) throws {
            try files.setAttributes([.modificationDate: now.addingTimeInterval(-seconds)], ofItemAtPath: url.path)
        }
        let old = try DiagnosticExportFiles.stage(line, in: root)
        let fresh = try DiagnosticExportFiles.stage(added, in: root)
        let recent = try DiagnosticExportFiles.stage(added, in: root)
        check(old != fresh && recent != fresh, "each share has an independent file")
        try age(old)
        try age(fresh, 86400)
        try age(recent, 30)
        let other = old.deletingLastPathComponent().appendingPathComponent("other")
        let legacy = root.appendingPathComponent("vortx-diag.log")
        let unknown = root.appendingPathComponent("vortx-diag-not-an-id", isDirectory: true)
        try files.createDirectory(at: unknown, withIntermediateDirectories: false)
        let unrelated = unknown.appendingPathComponent("vortx-diag.log")
        for file in [legacy, other, unrelated] {
            try line.write(to: file)
            try age(file)
        }
        let alias = root.appendingPathComponent("vortx-diag-" + UUID().uuidString.lowercased())
        try files.createSymbolicLink(at: alias, withDestinationURL: unknown)
        let link = try DiagnosticExportFiles.stage(added, in: root)
        try files.removeItem(at: link)
        try files.createSymbolicLink(at: link, withDestinationURL: legacy)
        DiagnosticExportFiles.expire(in: root, now: now)
        check(!files.fileExists(atPath: old.path), "stale staged copy expires")
        for file in [fresh, recent, other, legacy, unrelated, link, alias] {
            check(files.fileExists(atPath: file.path), "only a recognized expired regular file may be deleted")
        }
        print("PASS \(checks) diagnostic retention checks")
    }
}
