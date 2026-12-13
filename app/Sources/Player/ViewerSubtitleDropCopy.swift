import Foundation

/// The app's own copy of a subtitle file dropped onto the player on iPhone and iPad
/// (`ViewerSubtitleFile.keepDropped`): a file in a folder of its own inside `ViewerSubtitleFile.dropFolder`.
/// Reading the file removes the copy (`ViewerSubtitleFile.open`). When the player cannot open it at all, because no
/// title is loaded yet, `discard` removes it instead, so up to 8 MiB never waits in the temporary folder for the
/// next drop. A picked file, a file loose in the drop folder and anything elsewhere are never touched.
enum ViewerSubtitleDropCopy {
    /// Whether `url` is a copy made under `folder`: a local file whose own folder sits directly inside it.
    static func isCopy(_ url: URL, in folder: URL = ViewerSubtitleFile.dropFolder) -> Bool {
        url.isFileURL && url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path
            == folder.standardizedFileURL.path
    }

    /// Removes the copy and its own folder; anything that is not a copy is left alone.
    static func discard(_ url: URL, in folder: URL = ViewerSubtitleFile.dropFolder) {
        guard isCopy(url, in: folder) else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}
