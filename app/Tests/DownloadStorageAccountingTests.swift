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
        check(!DownloadLibraryAccess.permits(isKids: nil, needsPicker: false) &&
              !DownloadLibraryAccess.permits(isKids: false, needsPicker: true) &&
              !DownloadLibraryAccess.permits(isKids: true, needsPicker: false) &&
              DownloadLibraryAccess.permits(isKids: false, needsPicker: false),
              "only a selected adult can see the shared library")
        var badgeRow = DownloadRecord(contentId: "series", videoId: "episode", type: "series",
            name: "Fixture", poster: nil, season: 1, episode: 1, sourceName: nil, qualityText: "1080p",
            isTorrent: false, headers: nil, remoteURL: "", localFilename: "copy.mkv", state: .completed)
        var reads = 0
        func badge(_ isKids: Bool?, picker: Bool = false, library: String = "series") -> DownloadLibraryAccess.Detail {
            let permitted = DownloadLibraryAccess.permits(isKids: isKids, needsPicker: picker)
            return DownloadLibraryAccess.detail(permitted: permitted, libraryID: library, videoID: "episode",
                                                records: { reads += 1; return [badgeRow] })
        }
        check(badge(true) == .unavailable && badge(nil) == .unavailable &&
              badge(false, picker: true) == .unavailable && reads == 0, "no index read or idle action without a viewer")
        check(badge(false) == .done("1080p") && badge(true) == .unavailable && reads == 1,
              "a Kids change immediately removes the downloaded quality")
        check(badge(false, library: "other") == .none, "same episode identifier under a different title is unrelated")
        badgeRow.state = .downloading
        check(badge(false) == .inProgress && badge(true) == .unavailable, "progress is visible only to adults")
        badgeRow.state = .failed
        check(badge(false) == .none, "failed copies do not block a fresh choice")
        badgeRow.state = .completed
        badgeRow.remoteURL = "vortx-offline://server"
        check(badge(false) == .none, "a detached server marker cannot publish a title badge")

        var source = fixture("fixture.mkv")
        source.remoteURL = "https://media.invalid/file.mkv?sample=private-request"
        source.headers = ["Referer": "private-header"]
        source.ownerAccountID = "fixture-owner"
        source.macDownloadAttemptID = UUID()
        source.macDownloadStagedFileID = 234
        for state in [DownloadState.queued, .downloading, .paused, .failed] {
            source.state = state
            let wire = try JSONEncoder().encode(source.forLocalIndex)
            let restored = try JSONDecoder().decode(DownloadRecord.self, from: wire)
            check(restored == source, "unfinished requests remain resumable")
        }
        source.state = .completed
        let oldIndex = try JSONEncoder().encode(source)
        let migrated = try JSONDecoder().decode(DownloadRecord.self, from: oldIndex).forLocalIndex
        let cleanIndex = try JSONEncoder().encode(migrated)
        let restored = try JSONDecoder().decode(DownloadRecord.self, from: cleanIndex)
        source.remoteURL = ""
        source.headers = nil
        check(!String(decoding: cleanIndex, as: UTF8.self).contains("private-") &&
              restored == source && restored.forLocalIndex == restored,
              "completed old and new downloads retain local identity without requests")
        var package = fixture()
        package.state = .completed
        package.hlsRelativePath = "Library/fixture.movpkg"
        package.remoteURL = "https://media.invalid/stream.m3u8"
        check(package.forLocalIndex.isHLSOffline && package.forLocalIndex.remoteURL.isEmpty &&
              package.forLocalIndex.hlsRelativePath == package.hlsRelativePath, "HLS packages keep their local route")
        for marker in ["vortx-offline://server", "vortx-native-peer:reselect-required", "vortx-native-usenet:reselect-required"] {
            source.remoteURL = marker
            source.headers = ["Referer": "private-header"]
            check(source.forLocalIndex.remoteURL == marker && source.forLocalIndex.headers == nil,
                  "protected source markers survive without any headers")
        }

        let manager = try String(contentsOfFile: "app/SourcesShared/DownloadManager.swift", encoding: .utf8)
        let store = try String(contentsOfFile: "app/SourcesShared/DownloadStore.swift", encoding: .utf8)
        let ios = try String(contentsOfFile: "app/SourcesiOS/iOSRootView.swift", encoding: .utf8)
        let tv = try String(contentsOfFile: "app/SourcesTV/TVDownloadsView.swift", encoding: .utf8)
        let phoneDetail = try String(contentsOfFile: "app/SourcesiOS/iOSDetailView.swift", encoding: .utf8)
        let tvDetail = try String(contentsOfFile: "app/SourcesTV/DetailView.swift", encoding: .utf8)
        check(store.contains("DownloadLibraryAccess.detail(permitted: permitsLibrary") &&
              [phoneDetail, tvDetail].allSatisfy { $0.contains("downloads.detailStatus(") &&
                  !$0.contains("downloads.records.first(") }, "both detail screens use the guarded metadata lookup")
        check(phoneDetail.contains("@EnvironmentObject private var profiles: ProfileStore") &&
              tvDetail.contains("@ObservedObject var profiles: ProfileStore"),
              "profile updates invalidate both detail screens")
        check(phoneDetail.contains("case .unavailable: return nil") &&
              phoneDetail.contains("if downloads.permitsLibrary {\n                    batchStatusLine"),
              "a denied detail hides batch status and never falls through to a quality label")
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
        var movie = fixture("ordinary.mkv")
        movie.state = .completed
        movie.bytesTotal = 4096
        movie.bytesDone = 4096
        let file = library.appendingPathComponent(movie.localFilename)
        func canPlay(_ row: DownloadRecord) -> Bool {
            DownloadRecord.playableCopy(of: row.playbackMeta, in: [row]) { copy in
                guard let size = try? URL(fileURLWithPath: file.path).resourceValues(forKeys: [.fileSizeKey]).fileSize
                else { return false }
                return copy.acceptsProgressivePlaybackSize(size)
            } != nil
        }
        try Data(repeating: 7, count: 4096).write(to: file)
        check(canPlay(movie), "play the complete progressive copy")
        try Data(repeating: 7, count: 128).write(to: file)
        check(!canPlay(movie), "a truncated completed movie cannot be played from Downloads")
        try Data(repeating: 7, count: 4097).write(to: file)
        check(!canPlay(movie), "a larger replacement cannot inherit completion")
        movie.bytesTotal = 0
        check(canPlay(movie), "legacy progress alone is not evidence of final length")
        try Data().write(to: file)
        check(!canPlay(movie), "even a legacy copy needs a nonempty file")
        try fm.removeItem(at: file)
        check(!canPlay(movie), "a purged copy cannot be offered")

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
        let migratedProgress = legacy.fractionComplete
        legacy.setHLSProgress(migratedProgress)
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
