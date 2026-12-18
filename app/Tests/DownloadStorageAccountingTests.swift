// Standalone with DownloadModels.swift. All files are synthetic, in the test process's temporary directory.
import Foundation

// Unrelated playback dependencies of the record type.
struct CoreCWItem {
    struct State { let videoId: String? }
    let id: String, type: String, state: State
    let isFinished: Bool, isUpNext: Bool
    let resumeSeconds: Double?, progress: Double
}

struct PlaybackMeta: Hashable {
    let libraryId: String, videoId: String, type: String, name: String
    let poster: String?
    let season: Int?, episode: Int?
    var usesSeriesLifecycle: Bool { type == "series" }
}

enum EpisodePlaybackIdentity {
    static func usesSeriesLifecycle(type: String) -> Bool { type == "series" }
    static func isEpisodicContext(type: String, season: Int?, episode: Int?, videoID: String) -> Bool { type == "series" }
    static func provenEpisodeNumbers(season: Int?, episode: Int?) -> (season: Int, episode: Int)? { nil }
}

func fixture(_ filename: String = "example.movpkg") -> DownloadRecord {
    DownloadRecord(contentId: "title", videoId: "title", type: "movie", name: "Example", poster: nil,
                   season: nil, episode: nil, sourceName: nil, qualityText: nil, isTorrent: false,
                   headers: nil, remoteURL: "", localFilename: filename, bytesTotal: 10_000, bytesDone: 2_500,
                   state: .downloading)
}

@main
enum DownloadStorageAccountingTests {
    static func main() throws {
        var failures = 0
        func check(_ result: Bool, _ name: String) {
            if !result { failures += 1 }
            print(result ? "PASS" : "FAIL", name)
        }
        let manager = try String(contentsOfFile: "app/SourcesShared/DownloadManager.swift", encoding: .utf8)
        let store = try String(contentsOfFile: "app/SourcesShared/DownloadStore.swift", encoding: .utf8)
        let ios = try String(contentsOfFile: "app/SourcesiOS/iOSRootView.swift", encoding: .utf8)
        let tv = try String(contentsOfFile: "app/SourcesTV/TVDownloadsView.swift", encoding: .utf8)
        check(!manager.contains("hlsProgressScale") && manager.contains("setHLSProgress(fraction)"),
              "asset time never fills byte counters")
        check(store.contains("measureInstalledPackage(") && manager.contains("measureInstalledPackage("),
              "measure installed packages on reconciliation and install")
        check(ios.contains("store.recordedSize(of: [record])") && tv.contains("store.recordedSize(of: [record])"),
              "single rows share the package-aware group formatter")
        let mib: Int64 = 1_048_576
        for workers in 1...5 {
            var budget = DownloadStorageBudget(freeBytes: (200 + 40 * Int64(workers)) * mib)
            for _ in 0..<workers {
                check(budget.reserve(total: 60 * mib, done: 20 * mib), "each active job reserves its remaining bytes")
            }
            check(!budget.reserve(total: 1, done: 0), "retain the margin with \(workers) active workers")
        }
        var unknown = DownloadStorageBudget(freeBytes: 200 * mib + 8_000_000)
        check(unknown.reserve(total: 0, done: 8_000_000), "retain a progress window for unknown bodies")
        check(!unknown.reserve(total: 0, done: 0), "two unknown bodies cannot spend the same bytes")
        var huge = DownloadStorageBudget(freeBytes: .max)
        check(!huge.reserve(total: .max, done: .min), "an impossible total cannot overflow")
        var tiny = DownloadStorageBudget(freeBytes: -1)
        check(tiny.reserve(total: 2, done: 2), "no allocation for a completed transfer")
        check(!tiny.reserve(total: 2, done: 1), "one remaining byte needs positive headroom")
        var item = fixture()
        check(item.fractionComplete == 0.25, "old time coverage survives while in flight")
        item.state = .completed
        item.hlsRelativePath = "Library/example.movpkg"
        check(item.fractionComplete == 1, "an installed package is complete regardless of old time counters")
        check(fixture("example.mp4").fractionComplete == 0.25, "ordinary files retain their byte progress")
        var current = fixture()
        current.setHLSProgress(0.625)
        let decoded = try JSONDecoder().decode(DownloadRecord.self, from: JSONEncoder().encode(current))
        check(decoded.fractionComplete == 0.625 && decoded.bytesDone == 0 && decoded.bytesTotal == 0,
              "time persists without fake bytes")
        current.setHLSProgress(.nan)
        check(current.fractionComplete == 0, "invalid time cannot poison the index")
        current.setHLSProgress(1.5)
        check(current.fractionComplete == 1, "clamp coverage beyond end")

        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let library = home.appendingPathComponent("Library", isDirectory: true)
        try fm.createDirectory(at: library, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        for i in 0..<10 {
            let dir = library.appendingPathComponent("\(i).movpkg", isDirectory: true)
            try fm.createDirectory(at: dir.appendingPathComponent("media/parts"), withIntermediateDirectories: true)
            let lengths = ["playlist": 100 + i, "media/zero": 0, "media/parts/one": 10001 + 87 * i,
                           "media/parts/two": i * 413 + 13568, ".index": 199]
            for (path, count) in lengths {
                try Data(repeating: 7, count: count).write(to: dir.appendingPathComponent(path))
            }
            let size = DownloadPackageSize.measure(dir)
            check(size?.logicalBytes == Int64(lengths.values.reduce(0, +)), "nested package \(i)")
            let actual = try lengths.keys.map { key in
                try dir.appendingPathComponent(key).resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize
            }
            if actual.allSatisfy({ $0 != nil }) {
                check(size?.allocatedBytes == Int64(actual.compactMap { $0 }.reduce(0, +)), "allocated package \(i)")
            }
        }
        var legacy = fixture("legacy.download")
        legacy.remoteURL = "https://media.invalid/file.m3u8?format=hls"
        let migrated = legacy.fractionComplete
        legacy.setHLSProgress(migrated)
        check(legacy.fractionComplete == 0.25 && legacy.bytesTotal == 0 && legacy.bytesDone == 0,
              "a recovered HLS task retains coverage without a package filename")
        check(DownloadRetryAction.forTransfer(state: .paused, bytesDone: legacy.bytesDone, canResume: false,
                  external: false, held: false, hasTimeCoverage: (legacy.hlsProgress ?? 0) > 0) == .restart,
              "migrated coverage still warns before restarting")
        let root = library.appendingPathComponent("0.movpkg", isDirectory: true)
        let relative = URL(fileURLWithPath: "Library/0.movpkg", isDirectory: true, relativeTo: home)
        check(DownloadPackageSize.relativePath(for: root, home: home) == "Library/0.movpkg"
                && DownloadPackageSize.relativePath(for: relative, home: home) == "Library/0.movpkg",
              "absolute and relative delegate URLs share the same stored path")
        let missing = library.appendingPathComponent("missing.movpkg")
        check(DownloadPackageSize.measure(missing) == nil, "missing package is unknown")
        try fm.createDirectory(at: missing, withIntermediateDirectories: false)
        check(DownloadPackageSize.measure(missing)?.logicalBytes == 0, "an empty directory has no file payload")
        let linkedFolder = home.appendingPathComponent("mirror", isDirectory: true)
        try fm.createSymbolicLink(at: linkedFolder, withDestinationURL: library)
        check(DownloadPackageSize.relativePath(for: linkedFolder.appendingPathComponent("0.movpkg"),
                                               home: home) == nil, "a linked parent cannot alias an installed package")
        let alias = library.appendingPathComponent("alias.movpkg")
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        check(DownloadPackageSize.relativePath(for: alias, home: home) == nil
                && DownloadPackageSize.measure(alias) == nil, "linked roots are refused")
        check(DownloadPackageSize.relativePath(for: root, home: missing) == nil, "outside the current container")
        try fm.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: missing)
        check(DownloadPackageSize.measure(root) == nil, "partial traversal never reports a smaller size")
        if failures != 0 { exit(1) }
    }
}
