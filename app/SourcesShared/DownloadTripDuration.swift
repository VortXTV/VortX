import AVFoundation
import Darwin
import Foundation

/// Inspect an already verified ordinary local copy only. Never resolve a playlist or a reference
/// in the container, and discard a measurement if the file changes during the asynchronous read.
enum DownloadTripDuration {
    private struct File: Equatable {
        let device: Int32
        let inode: UInt64
        let count: Int64
        let modified: Int
        let nanos: Int

        init?(_ url: URL) {
            var info = stat()
            guard url.isFileURL, lstat(url.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_nlink == 1, info.st_size > 0,
                  (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true else { return nil }
            device = info.st_dev
            inode = info.st_ino
            count = info.st_size
            modified = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
        }
    }

    static func read(_ url: URL) async -> UInt64? {
        guard !Task.isCancelled, let before = File(url),
              ["mp4", "m4v", "mov", "mkv", "webm", "avi", "wav"].contains(url.pathExtension.lowercased()) else { return nil }
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            AVURLAssetAllowsCellularAccessKey: false,
            AVURLAssetAllowsExpensiveNetworkAccessKey: false,
            AVURLAssetAllowsConstrainedNetworkAccessKey: false
        ])
        guard let duration = try? await asset.load(.duration), duration.isNumeric,
              duration.seconds > 0, duration.seconds <= 31_536_000,
              !Task.isCancelled, File(url) == before else { return nil }
        return UInt64((duration.seconds * 1_000).rounded(.up))
    }
}
