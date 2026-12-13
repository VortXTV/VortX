import CryptoKit
import Foundation

/// A viewer's own subtitle file (design S6). The bytes are read once, bounded by `VIEWER_FILE_MAX_BYTES`,
/// sniffed (SRT, WebVTT, ASS or SSA; anything else, archives included, is refused), decoded (UTF-8, UTF-16,
/// then Latin-1) and converted to plain SRT cues by the app's own parser. The player is only ever handed that
/// plain SRT, so a styled ASS file loses its styling, and nothing it names (fonts, pictures) can be opened.
///
/// The local source's identity is a non-fetchable address on the reserved `.invalid` domain built from a hash of
/// the bytes, so the https-only rule of `PlayerLocalSubtitleSource` stays and nothing can ever fetch it. The
/// file name names the subtitle on screen only; it is never part of the identity or the key. An own file never
/// enters the community path: no upload, and its hand delay is never posted (the timing machine refuses `.file`).
/// Foundation and CryptoKit only, safe off the main thread.
enum ViewerSubtitleFile {
    enum Failure: Error, Equatable, Sendable {
        case unreadable
        case tooBig

        /// The notice a refusal shows (design 5.10).
        var notice: SubtitleTimingContract.Copy {
            switch self {
            case .unreadable: SubtitleTimingContract.N_FILE_UNREADABLE
            case .tooBig: SubtitleTimingContract.N_FILE_TOO_BIG
            }
        }
    }

    struct Loaded: Sendable {
        /// Plain SRT on the `.invalid` identity; usable only while `permitsUse` holds.
        let source: PlayerLocalSubtitleSource
        /// The file name, as the subtitle's name on screen.
        let title: String
        /// `file:` plus a hash of the file's own bytes, so adding the same file again restores its timing.
        let subtitleKey: String
    }

    private static let maxBytes = SubtitleTimingContract.VIEWER_FILE_MAX_BYTES
    private static let maxTitleCharacters = 120
    private static let alwaysUsable: @Sendable () -> Bool = { true }

    static func load(_ data: Data, fileName: String) -> Result<Loaded, Failure> {
        load(data, fileName: fileName, permitsUse: alwaysUsable)
    }

    /// Converts the picked bytes. `permitsUse` is the title's lifetime: once it fails the source is unusable.
    static func load(_ data: Data, fileName: String,
                     permitsUse: @escaping @Sendable () -> Bool) -> Result<Loaded, Failure> {
        guard data.count <= maxBytes else { return .failure(.tooBig) }
        guard !data.isEmpty, let text = decode(data), !text.utf8.contains(0), isSubtitle(text) else {
            return .failure(.unreadable)
        }
        let cues = SubtitleCueRenderer.parse(text: text).compactMap {
            SubtitleTimedCue(startSeconds: $0.start, endSeconds: $0.end, text: $0.text)
        }
        let hash = SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined()
        guard let plain = SubtitleTimingMath.srt(cues), plain.count <= maxBytes,
              let identity = URL(string: "https://\(hash).file\(SubtitleTimingContract.VIEWER_FILE_IDENTITY_HOST_SUFFIX)/"),
              let source = PlayerLocalSubtitleSource(data: plain, format: "srt", identityURL: identity,
                                                     permitsUse: permitsUse) else {
            return .failure(.unreadable)
        }
        return .success(Loaded(source: source, title: title(fileName),
                               subtitleKey: SubtitleTimingContract.SUBTITLE_KEY_FILE_PREFIX + hash))
    }

    /// Reads a picked or dropped file once, within the bound. Only a regular local file is read: a web address
    /// or a folder is unreadable, and nothing past one byte over the bound is read.
    static func read(contentsOf url: URL) -> Result<Data, Failure> {
        guard let data = boundedBytes(url) else { return .failure(.unreadable) }
        return data.count > maxBytes ? .failure(.tooBig) : .success(data)
    }

    /// Reads and converts a picked or dropped file off the main thread. The app's own copy of a dropped file is
    /// removed once read; a picked file is never touched.
    static func open(_ url: URL, permitsUse: @escaping @Sendable () -> Bool) async -> Result<Loaded, Failure> {
        let work = Task.detached(priority: .userInitiated) { () -> Result<Loaded, Failure> in
            let bytes = read(contentsOf: url)
            if isDropCopy(url) { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
            return switch bytes {
            case .success(let data): load(data, fileName: url.lastPathComponent, permitsUse: permitsUse)
            case .failure(let failure): .failure(failure)
            }
        }
        return await work.value
    }

    // MARK: - A dropped file (iPhone and iPad)

    /// Where the app keeps its copy of a dropped file: in its own temporary folder, one drop at a time.
    static var dropFolder: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("viewer-subtitle-drops", isDirectory: true)
    }

    /// The file name endings a drop takes: the subtitle formats `load` reads.
    static let dropExtensions: Set<String> = ["srt", "vtt", "ass", "ssa"]

    /// Whether a drop takes the item named `name`: a subtitle file, by its name. A drop on iPhone and iPad arrives
    /// as data whatever was dragged, so a link, a picture or selected text comes the same way as a file; none of
    /// them is named like a subtitle file. A name that is only an ending, such as ".srt", is no file name.
    static func takesDrop(named name: String) -> Bool {
        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return false }
        return dropExtensions.contains(name[name.index(after: dot)...].lowercased())
    }

    /// Keeps a copy of a subtitle file dropped from another app, whose own copy lasts only as long as the drop: at
    /// most one byte past the bound (so `open` still refuses a file that is too big), under the file's own name,
    /// in a folder that holds only the latest drop. Nil, with nothing copied or cleared, for anything but a
    /// readable local subtitle file (`takesDrop(named:)`); nothing is fetched.
    static func keepDropped(_ url: URL) -> URL? {
        guard takesDrop(named: url.lastPathComponent), let data = boundedBytes(url) else { return nil }
        let manager = FileManager.default
        try? manager.removeItem(at: dropFolder)
        let copy = dropFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(url.lastPathComponent)
        do {
            try manager.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: copy, options: .atomic)
        } catch {
            return nil
        }
        return copy
    }

    /// A copy `keepDropped` made: a file in a folder of its own inside `dropFolder`.
    private static func isDropCopy(_ url: URL) -> Bool {
        url.isFileURL && url.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path
            == dropFolder.standardizedFileURL.path
    }

    /// A regular local file's bytes, at most one past the bound; nil for anything else. A security-scoped URL is
    /// released as soon as the bytes are read.
    private static func boundedBytes(_ url: URL) -> Data? {
        guard url.isFileURL else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: maxBytes + 1)
    }

    // MARK: - Sniffing and decoding

    /// SRT (an optional cue number, then a timing line), WebVTT or ASS/SSA, judged from the start of the text.
    private static func isSubtitle(_ text: String) -> Bool {
        let head = String(text.prefix(4096))
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .drop { $0 == "\u{FEFF}" || $0.isWhitespace }
        if head.hasPrefix("WEBVTT") || head.lowercased().hasPrefix("[script info]") { return true }
        let lines = head.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
        guard let first = lines.first?.trimmingCharacters(in: .whitespaces) else { return false }
        if first.contains("-->") { return true }
        return !first.isEmpty && first.allSatisfy(\.isASCII) && first.allSatisfy(\.isNumber)
            && lines.count > 1 && lines[1].contains("-->")
    }

    /// UTF-8 or UTF-16 by their byte-order mark, UTF-16 by its zero bytes, then strict UTF-8, then Latin-1
    /// (the Windows form first, for its quotes and dashes).
    private static func decode(_ data: Data) -> String? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return String(data: data.dropFirst(3), encoding: .utf8) }
        if data.starts(with: [0xFF, 0xFE]) { return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) }
        if data.starts(with: [0xFE, 0xFF]) { return String(data: data.dropFirst(2), encoding: .utf16BigEndian) }
        if let order = unmarkedUTF16(data), let text = String(data: data, encoding: order) { return text }
        if let text = String(data: data, encoding: .utf8) { return text }
        return String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1)
    }

    /// UTF-16 without a mark: subtitle text is mostly digits, punctuation and line breaks, so one byte of nearly
    /// every pair is zero, always on the same side.
    private static func unmarkedUTF16(_ data: Data) -> String.Encoding? {
        let sample = [UInt8](data.prefix(1024))
        let pairs = sample.count / 2
        guard data.count % 2 == 0, pairs >= 2 else { return nil }
        let evenZeros = stride(from: 0, to: pairs * 2, by: 2).filter { sample[$0] == 0 }.count
        let oddZeros = stride(from: 1, to: pairs * 2, by: 2).filter { sample[$0] == 0 }.count
        if oddZeros * 2 >= pairs, evenZeros * 10 < pairs { return .utf16LittleEndian }
        if evenZeros * 2 >= pairs, oddZeros * 10 < pairs { return .utf16BigEndian }
        return nil
    }

    /// The file's own name, without folders or control characters, shortened.
    private static func title(_ fileName: String) -> String {
        let name = fileName.split(separator: "/").last.map(String.init) ?? ""
        let visible = String(String.UnicodeScalarView(name.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0)
        }))
        return String(visible.trimmingCharacters(in: .whitespaces).prefix(maxTitleCharacters))
    }
}
