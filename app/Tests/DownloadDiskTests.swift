// Standalone with DownloadModels, DownloadDisk, DownloadDiskCopy and OfflineSource.safeTitle. All media is generated locally.
import Foundation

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

@main
@MainActor
enum DownloadDiskTests {
    static var failures = 0
    static func check(_ valid: Bool, _ label: String) {
        if !valid { failures += 1 }
        print(valid ? "PASS" : "FAIL", label)
    }

    static func refuses(_ label: String, _ body: () async throws -> Void) async {
        do { try await body(); check(false, label) } catch { check(true, label) }
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let fm = FileManager.default
        let index = root.appendingPathComponent("Downloads", isDirectory: true)
        let destination = root.appendingPathComponent("Exports", isDirectory: true)
        for folder in [index, destination] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let viewer = DownloadDisk.Viewer(profile: UUID(), account: UUID().uuidString.lowercased())
        let id = UUID()
        let filename = id.uuidString + ".mkv"
        let file = index.appendingPathComponent(filename)
        var bytes = Data([0x1a, 0x45, 0xdf, 0xa3])
        bytes.append(Data(repeating: 7, count: 2_097_183))
        let size = Int64(bytes.count)
        var row = DownloadRecord(id: id, contentId: "series", videoId: "series:2:8", type: "series",
                                 name: "Example", poster: nil, season: 2, episode: 8,
                                 sourceName: "Chosen source", qualityText: "2160p", isTorrent: false,
                                 headers: nil, remoteURL: "", localFilename: filename,
                                 bytesTotal: size, bytesDone: size, state: .completed)
        row.ownerAccountID = viewer.account
        row.originProfileID = viewer.profile
        func review(_ record: DownloadRecord) -> DownloadDisk.Entry {
            DownloadDisk.inspect(record, directory: index)
        }
        check(viewer.admits(row), "same account and viewer")
        check(DownloadDisk.title(row.displayTitle) == row.displayTitle &&
              DownloadDisk.title("https://video.invalid/movie.mp4?token=fixture") == "Saved video" &&
              DownloadDisk.title("token=fixture") == "Saved video" &&
              DownloadDisk.title("Authorization: Bearer fixture") == "Saved video" &&
              DownloadDisk.title("Example token=fixture") == "Saved video" &&
              DownloadDisk.title("key=fixture") == "Saved video" &&
              DownloadDisk.title("  Sample  ") == "Sample" &&
              DownloadDisk.title("/folder/movie.mp4") == "Saved video",
              "storage, confirmation and accessibility labels avoid source locators")
        var invalid = row
        invalid.ownerAccountID = nil
        check(!viewer.admits(invalid), "owner absent")
        invalid = row; invalid.originProfileID = UUID()
        check(!viewer.admits(invalid), "other viewer")
        invalid = row; invalid.peerProfileID = UUID()
        check(!viewer.admits(invalid), "peer proof from another viewer")
        invalid = row; invalid.remoteURL = "vortx-offline://server"
        check(!viewer.admits(invalid) && !review(invalid).canRemove, "server marker has no ordinary file rights")
        invalid = row; invalid.heldForOwner = true
        check(!viewer.admits(invalid), "held transfer")
        invalid = row; invalid.ownerUnknown = true
        check(!viewer.admits(invalid), "unknown owner")
        invalid = row; invalid.queuedSignedOut = true
        check(!viewer.admits(invalid), "contradictory owner")
        invalid.ownerAccountID = nil
        let guest = DownloadDisk.Viewer(profile: viewer.profile, account: nil)
        check(guest.admits(invalid) && !viewer.admits(invalid), "signed-out scope is distinct")
        check(review(row).state == .missing && review(row).verified == nil && review(row).canRemove,
              "missing completed file is not counted")
        let missing = try review(row).removing(for: viewer)
        check(!review(missing).canRestore && review(missing).canDelete, "evicted receipt can only be cleared")
        var incomplete = row
        incomplete.state = .paused; incomplete.bytesDone = 2
        check(review(incomplete).state == .partial && review(incomplete).estimated == 2 &&
              review(incomplete).verified == nil && !review(incomplete).canRemove, "progress is only an estimate")
        incomplete.state = .queued; incomplete.bytesDone = 0
        check(review(incomplete).state == .waiting, "queue is distinct from missing files")
        try bytes.prefix(32).write(to: file)
        check(review(row).state == .partial && review(row).verified == 32 && !review(row).canCopy,
              "size mismatch cannot export")
        try bytes.write(to: file)
        let complete = review(row)
        check(complete.state == .completed && complete.verified == size && complete.canCopy,
              "complete managed file measured directly")
        let unknown = DownloadDisk.inspect(row, directory: nil)
        check(unknown.state == .unavailable && !unknown.canRemove, "detached destination cannot redirect cleanup")
        let removed = try complete.removing(for: viewer)
        let wire = try JSONEncoder().encode([removed])
        let archived = try JSONDecoder().decode([DownloadRecord].self, from: wire)[0]
        check(!String(decoding: wire, as: UTF8.self).contains(root.path), "no absolute path in recovery data")
        let restored = try review(archived).restoring(for: viewer)
        check(archived.diskRemoval != nil && restored == row && restored.playbackMeta == row.playbackMeta,
              "durable recovery preserves identity, release and source")
        await refuses("restore rejects a different account") {
            _ = try review(archived).restoring(for: guest)
        }
        check(DownloadDisk.hasSpace(bytes: 1, available: 200 * 1_048_576 + 1, reservations: []),
              "destination headroom boundary")
        check(!DownloadDisk.hasSpace(bytes: 1, available: nil, reservations: []) &&
              !DownloadDisk.hasSpace(bytes: .max, available: .max, reservations: []) &&
              !DownloadDisk.hasSpace(bytes: 1, available: 200 * 1_048_576 + 1, reservations: [(2, 1)]),
              "unknown, overflow or already reserved space is unavailable")

        check(!DownloadDiskCopy.isOutsideLibrary(file, support: index) &&
              !DownloadDiskCopy.isOutsideLibrary(index, support: index) &&
              DownloadDiskCopy.isOutsideLibrary(destination, support: index),
              "a picker cannot re-import a protected file or write back to managed storage")
        let source = try DownloadDiskCopy.Source(file, expected: complete.identity)
        let folder = try DownloadDiskCopy.Folder(destination)
        let output = try await DownloadDiskCopy.copy(source, to: folder, current: { true }, progress: { _ in })
        let actual = try Data(contentsOf: destination.appendingPathComponent(output))
        check(actual == bytes && output.hasSuffix(".mkv") && !output.contains(row.name), "exact private-name export")
        check(try Data(contentsOf: file) == bytes, "source untouched after success")
        await refuses("cancel during copy") {
            var live = true
            _ = try await DownloadDiskCopy.copy(source, to: folder, current: { live }, progress: { _ in live = false })
        }
        check(try fm.contentsOfDirectory(atPath: destination.path) == [output], "cancellation retires only the draft")
        await refuses("same-size byte corruption in the draft fails verification") {
            var damaged = false
            _ = try await DownloadDiskCopy.copy(source, to: folder, current: { true }, progress: { value in
                guard !damaged, value > 0,
                      let draft = try? fm.contentsOfDirectory(atPath: destination.path).first(where: { $0 != output }),
                      let handle = try? FileHandle(forWritingTo: destination.appendingPathComponent(draft)) else { return }
                damaged = true
                try? handle.write(contentsOf: Data([255]))
                try? handle.close()
            })
        }
        check(try fm.contentsOfDirectory(atPath: destination.path) == [output], "failed verification leaves no export")
        let relocated = root.appendingPathComponent("Relocated", isDirectory: true)
        await refuses("renamed destination aborts publication") {
            _ = try await DownloadDiskCopy.copy(source, to: folder, current: { true }, progress: { _ in
                try? fm.moveItem(at: destination, to: relocated)
            })
        }
        check(try fm.contentsOfDirectory(atPath: relocated.path) == [output],
              "a renamed destination retains no private draft")
        try fm.moveItem(at: relocated, to: destination)
        check(!DownloadDiskCopy.isOutsideLibrary(root.appendingPathComponent("OfflineVideos/test.mkv"), support: index),
              "picker cannot enter other protected player libraries")
        #if os(macOS)
        let location = UUID()
        let marker = index.appendingPathComponent(".vortx-download-location")
        try Data(location.uuidString.utf8).write(to: marker)
        var external = DownloadRecord(id: id, contentId: "film", videoId: "film", type: "movie", name: "Film",
                                      poster: nil, season: nil, episode: nil, sourceName: nil, qualityText: nil,
                                      isTorrent: false, headers: nil, remoteURL: "", localFilename: filename,
                                      bytesTotal: size, bytesDone: size, state: .completed, macDownloadLocationID: location)
        external.macDownloadStagedBytes = size
        external.macDownloadStagedFileID = complete.identity?.inode
        check(review(external).canCopy, "verified external attempt is readable through its marker")
        await refuses("renamed managed location cannot be picked as an import") {
            _ = try DownloadDiskCopy.Source(file)
        }
        await refuses("managed location cannot be picked as export destination") {
            _ = try DownloadDiskCopy.Folder(index)
        }
        try Data(UUID().uuidString.utf8).write(to: marker)
        check(!review(external).canRemove, "changed external marker revokes storage access")
        try fm.removeItem(at: marker)
        #endif
        let symlink = root.appendingPathComponent("Alias", isDirectory: true)
        try fm.createSymbolicLink(at: symlink, withDestinationURL: destination)
        await refuses("destination is a link") { _ = try DownloadDiskCopy.Folder(symlink) }
        await refuses("remote destination") { _ = try DownloadDiskCopy.Folder(URL(string: "https://host.invalid/")!) }
        let unrelated = root.appendingPathComponent("other.mkv")
        try bytes.write(to: unrelated)
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: unrelated)
        check(review(row).state == .unavailable && !review(row).canRemove, "leaf symlink excluded")
        await refuses("linked import") { _ = try DownloadDiskCopy.Source(file) }
        try fm.removeItem(at: file)
        try fm.linkItem(at: unrelated, to: file)
        check(!review(row).canRemove && !review(row).canCopy, "hardlink excluded")
        try fm.removeItem(at: file)
        try bytes.write(to: file)
        check(review(archived).state == .changed, "same-length replacement blocks undo")
        await refuses("changed original cannot be permanently removed") {
            try review(archived).deleteFile(in: index, for: viewer)
        }
        check(try Data(contentsOf: file) == bytes && Data(contentsOf: unrelated) == bytes,
              "neighbour and replacement survive")
        let accepted = try review(row).removing(for: viewer)
        try review(accepted).deleteFile(in: index, for: viewer)
        check(!fm.fileExists(atPath: file.path) && fm.fileExists(atPath: unrelated.path),
              "only exact reviewed item permanently removed")
        var hls = DownloadRecord(id: id, contentId: "film", videoId: "film", type: "movie",
                                 name: "Package", poster: nil, season: nil, episode: nil,
                                 sourceName: nil, qualityText: nil, isTorrent: false, headers: nil, remoteURL: "",
                                 localFilename: id.uuidString + ".movpkg", hlsRelativePath: "Downloads/test.movpkg",
                                 state: .completed)
        hls.ownerAccountID = viewer.account
        hls.taskIdentifier = 72
        let relaunched = hls.forLocalIndex
        check(relaunched.taskIdentifier == nil, "completed HLS tasks do not block cleanup after relaunch")
        hls.taskIdentifier = nil
        let package = index.appendingPathComponent("test.movpkg", isDirectory: true)
        try fm.createDirectory(at: package, withIntermediateDirectories: false)
        try bytes.write(to: package.appendingPathComponent("segment"))
        let installed = DownloadDisk.package(hls, home: root, playable: true, measured: size)
        check(installed.verified == size && installed.canRemove && !installed.canCopy, "system packages are never exported")
        let pending = DownloadDisk.package(hls, home: root, playable: false, measured: nil)
        check(pending.state == .partial && pending.verified == nil, "package readiness and measurement are separate")
        let hidden = try installed.removing(for: viewer)
        let apply = DownloadDisk.package(hidden, home: root, playable: true, measured: size)
        check(try apply.restoring(for: viewer) == hls && fm.fileExists(atPath: package.path),
              "package recovery keeps AVFoundation path")
        hls.hlsRelativePath = "../test.movpkg"
        check(!DownloadDisk.package(hls, home: root, playable: true, measured: size).canRemove,
              "package traversal denied")
        try apply.deletePackage(home: root, for: viewer)
        check(!fm.fileExists(atPath: package.path), "explicit package removal")
        if failures != 0 { exit(1) }
    }
}
