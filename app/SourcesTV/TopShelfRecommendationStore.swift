import Foundation

/// Where the last raw recommendation candidates of one profile are kept between launches: one JSON file in the
/// app's own cache folder.
///
/// The file is what lets the Top Shelf keep its recommended titles when VortX is opened and left before its
/// sources have answered. It is raw material and nothing more: `TopShelfPlan.resolve` decides whether a copy
/// may be used at all, and everything read from it goes through `TopShelfPlan.select` again before a title
/// reaches the shelf.
///
/// It lives in the app's own `Library/Caches` and never in the folder the app shares with its extension. The
/// extension has no use for it, and on some installs that shared folder can be read by other apps, which
/// must not learn what a viewer was recommended. The system may empty a cache folder at any time; a missing
/// file only means the next publication waits for its sources.
///
/// Each function comes in two forms. The form without a folder uses the app's cache folder. The form that
/// takes one exists so that a test can point the store at a disposable folder.
enum TopShelfRecommendationStore {

    /// The one file this store owns.
    static let fileName = "top-shelf-recommendations.json"

    /// The most bytes the file may have. A larger file is not read, and a copy that would be larger is not
    /// written. Two lists of the size `TopShelfPlan.resolve` keeps stay far below this.
    static let maxFileBytes = 1024 * 1024

    /// The retained copy, or nil when there is none that can be read.
    static func load() -> TopShelfPlan.RetainedRecommendations? {
        guard let directory = cacheDirectory() else { return nil }
        return load(inDirectory: directory)
    }

    /// Replaces the retained copy. Returns whether `copy` is now the stored one.
    @discardableResult
    static func save(_ copy: TopShelfPlan.RetainedRecommendations) -> Bool {
        guard let directory = cacheDirectory() else { return false }
        return save(copy, inDirectory: directory)
    }

    /// Removes the retained copy. Returns whether nothing is stored any more.
    @discardableResult
    static func clear() -> Bool {
        guard let directory = cacheDirectory() else { return false }
        return clear(inDirectory: directory)
    }

    /// The copy stored in `directory`, or nil when there is no regular file of the store's name there, when it
    /// is larger than `maxFileBytes`, or when it does not decode. A link is not followed. Reading changes
    /// nothing on disk.
    static func load(inDirectory directory: URL) -> TopShelfPlan.RetainedRecommendations? {
        let file = fileURL(in: directory)
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= maxFileBytes,
              let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(TopShelfPlan.RetainedRecommendations.self, from: data)
    }

    /// Stores `copy` as the one file in `directory`, creating the folder when it is missing. The file is
    /// replaced in one step, so a reader sees the earlier copy or this one and never a part of either.
    ///
    /// When the copy cannot be stored, because it is larger than `maxFileBytes` or the write fails, nothing
    /// changes and the earlier copy stays as it was. That copy is still only raw material for its own
    /// profile and its own seven days.
    @discardableResult
    static func save(_ copy: TopShelfPlan.RetainedRecommendations, inDirectory directory: URL) -> Bool {
        guard let data = try? JSONEncoder().encode(copy), data.count <= maxFileBytes else { return false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: fileURL(in: directory), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Removes the store's file from `directory` and nothing else. Succeeds when nothing of that name is left,
    /// which includes the case that there was nothing to remove.
    @discardableResult
    static func clear(inDirectory directory: URL) -> Bool {
        let file = fileURL(in: directory)
        try? FileManager.default.removeItem(at: file)
        return !FileManager.default.fileExists(atPath: file.path)
    }

    private static func fileURL(in directory: URL) -> URL {
        directory.appendingPathComponent(fileName, isDirectory: false)
    }

    /// The app's own cache folder. Never the folder of an App Group.
    private static func cacheDirectory() -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    }
}
