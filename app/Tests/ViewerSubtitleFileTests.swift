// A viewer's own subtitle file (design S6, task A9): the bytes a viewer picks are sniffed, decoded, converted to
// plain SRT by the app's own parser and wrapped as a local source on a non-fetchable `.invalid` identity.
//
// Run by scripts/test-subtitle-timing-surface.sh with the real parser span of SubtitleCueRenderer.swift, the
// real local source (PooledSubtitleSelectionPolicy.swift) and the timing contract and math, under a
// network-denying sandbox with TMPDIR inside the runner's temporary build folder. No app build, player, engine
// or network. The last group is a source contract: the own-file path never reaches the community.

import Foundation

@MainActor private var checks = 0
@MainActor private var failures = 0

@MainActor private func check(_ condition: Bool, _ name: String) {
    checks += 1
    if condition { return }
    failures += 1
    print("FAIL  \(name)")
}

@MainActor private func group(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print(failures == before ? "PASS  \(name)" : "FAIL  \(name) (group)")
}

private enum Sample {
    static let max = SubtitleTimingContract.VIEWER_FILE_MAX_BYTES

    /// What every accepted sample below must become: plain SRT, numbered from one, no tags.
    static let plain = "1\n00:00:01,000 --> 00:00:02,500\nHello there\n\n2\n00:01:01,000 --> 00:01:03,000\nSecond line\n\n"

    static let srt = "1\r\n00:00:01,000 --> 00:00:02,500\r\n<i>Hello</i> there\r\n\r\n"
        + "2\r\n00:01:01,000 --> 00:01:03,000\r\nSecond line\r\n"

    static let vtt = "WEBVTT\n\nNOTE made by hand\n\n00:00:01.000 --> 00:00:02.500 align:start\nHello there\n\n"
        + "cue-2\n01:01.000 --> 01:03.000\n<c.yellow>Second line</c>\n"

    /// An ASS file that names a font of its own, embeds a font file and a picture, and uses override tags that
    /// name another font and a picture. None of it may reach the player.
    static let ass = """
    [Script Info]
    Title: Sample
    ScriptType: v4.00+

    [V4+ Styles]
    Format: Name, Fontname, Fontsize, PrimaryColour, Bold
    Style: Default,Secret Font,20,&H00FFFFFF,0

    [Fonts]
    fontname: secret.ttf
    M8P1:FAKEUUENCODEDFONTDATA

    [Graphics]
    filename: logo.png
    M8P1:FAKEUUENCODEDPICTURE

    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    Dialogue: 0,0:00:01.00,0:00:02.50,Default,,0,0,0,,{\\fnOther Font\\b1}Hello{\\b0} there
    Dialogue: 0,0:01:01.00,0:01:03.00,Default,,0,0,0,,{\\img(logo.png)}Second line

    """

    static let accented = "1\n00:00:01,000 --> 00:00:02,500\nCafé\n"
    static let accentedPlain = "1\n00:00:01,000 --> 00:00:02,500\nCafé\n\n"

    static func data(_ text: String) -> Data { Data(text.utf8) }
}

private final class Flag: @unchecked Sendable {
    var on = true
}

private func loaded(_ data: Data, _ name: String = "Movie.en.srt") -> ViewerSubtitleFile.Loaded? {
    if case .success(let file) = ViewerSubtitleFile.load(data, fileName: name) { return file }
    return nil
}

private func refusal(_ data: Data) -> ViewerSubtitleFile.Failure? {
    if case .failure(let failure) = ViewerSubtitleFile.load(data, fileName: "Movie.en.srt") { return failure }
    return nil
}

private func text(_ file: ViewerSubtitleFile.Loaded?) -> String {
    file.map { String(decoding: $0.source.data, as: UTF8.self) } ?? ""
}

// MARK: - Formats

@MainActor private func srtVttAndAssBecomePlainSRT() {
    for (name, sample) in [("SRT", Sample.srt), ("VTT", Sample.vtt), ("ASS", Sample.ass)] {
        let file = loaded(Sample.data(sample))
        check(file != nil, "\(name) is accepted")
        check(text(file) == Sample.plain, "\(name) is emitted as plain SRT")
        check(file?.source.format == "srt", "\(name) is handed over as SRT")
        let native = file?.source.preparedNativeSubtitle()
        check(native?.format == "srt" && native?.data == Data(Sample.plain.utf8),
              "\(name): the player is handed the plain SRT, never the raw bytes")
    }
}

@MainActor private func assReferencesNeverReachThePlayer() {
    let output = text(loaded(Sample.data(Sample.ass)))
    check(!output.isEmpty, "the ASS file is read")
    for reference in ["Secret Font", "Other Font", "secret.ttf", "logo.png", "FAKEUUENCODED", "[Fonts]",
                      "[Graphics]", "Script Info", "Style:", "\\fn", "\\img", "{", "}", "\\"] {
        check(!output.contains(reference), "the plain SRT carries no \(reference)")
    }
}

// MARK: - Refusals

/// A stored zip whose member is a readable SRT, so the cue lines are visible inside the archive bytes.
private func storedZip() -> Data {
    var bytes: [UInt8] = [0x50, 0x4B, 0x03, 0x04, 0x0A, 0x00, 0x00, 0x00, 0x00, 0x00]
    bytes += [UInt8](repeating: 0, count: 16)
    bytes += [0x05, 0x00, 0x00, 0x00]
    bytes += Array("a.srt".utf8) + Array(Sample.srt.utf8)
    bytes += [0x50, 0x4B, 0x05, 0x06] + [UInt8](repeating: 0, count: 18)
    return Data(bytes)
}

@MainActor private func archivesPagesAndJunkAreRefused() {
    check(refusal(storedZip()) == .unreadable, "a zip is refused even when its member is readable SRT")
    let page = "<!DOCTYPE html>\n<html><body>\n\n1\n00:00:01,000 --> 00:00:02,500\nHello there\n\n</body></html>\n"
    check(refusal(Sample.data(page)) == .unreadable, "an HTML page with a cue inside is refused")
    check(refusal(Sample.data("<html>\n" + Sample.srt)) == .unreadable, "an HTML start is refused")
    check(refusal(Data()) == .unreadable, "an empty file is refused")
    check(refusal(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00])) == .unreadable,
          "a picture is refused")
    check(refusal(Sample.data("Just some notes about the film.\n")) == .unreadable, "text with no cues is refused")
    check(refusal(Sample.data("1\n00:00:05,000 --> 00:00:01,000\nBackwards\n")) == .unreadable,
          "a file whose only cue ends before it starts is refused")
    check(refusal(Sample.data("{1}{25}Hello there\n")) == .unreadable, "an unsupported format is refused")
}

@MainActor private func theByteBoundHolds() {
    check(refusal(Data(repeating: 0x41, count: Sample.max + 1)) == .tooBig, "one byte over 8 MiB is too big")
    check(refusal(Sample.data(Sample.srt) + Data(repeating: 0x20, count: Sample.max)) == .tooBig,
          "a readable SRT over 8 MiB is too big")
    let head = "WEBVTT\n\nNOTE "
    let tail = "\n\n00:00:01.000 --> 00:00:02.500\nHello there\n"
    let filler = String(repeating: "x", count: Sample.max - head.utf8.count - tail.utf8.count)
    let exact = Sample.data(head + filler + tail)
    check(exact.count == Sample.max, "the boundary sample is exactly 8 MiB")
    check(text(loaded(exact)) == "1\n00:00:01,000 --> 00:00:02,500\nHello there\n\n", "exactly 8 MiB is read")
    check(Sample.max == 8 * 1024 * 1024, "the bound is 8 MiB")
}

// MARK: - Encodings

@MainActor private func encodingsAreDecoded() {
    let le = Sample.accented.data(using: .utf16LittleEndian)!
    let be = Sample.accented.data(using: .utf16BigEndian)!
    check(text(loaded(Data([0xFF, 0xFE]) + le)) == Sample.accentedPlain, "UTF-16 little-endian with a mark")
    check(text(loaded(Data([0xFE, 0xFF]) + be)) == Sample.accentedPlain, "UTF-16 big-endian with a mark")
    check(text(loaded(le)) == Sample.accentedPlain, "UTF-16 little-endian without a mark")
    check(text(loaded(be)) == Sample.accentedPlain, "UTF-16 big-endian without a mark")
    check(text(loaded(Data([0xEF, 0xBB, 0xBF]) + Sample.data(Sample.accented))) == Sample.accentedPlain,
          "UTF-8 with a mark")
    var latin = Array("1\n00:00:01,000 --> 00:00:02,500\nCaf".utf8)
    latin += [0xE9, 0x0A]
    check(text(loaded(Data(latin))) == Sample.accentedPlain, "Latin-1")
    var quote = Array("1\n00:00:01,000 --> 00:00:02,500\nIt".utf8)
    quote += [0x92, 0x73, 0x0A]
    check(text(loaded(Data(quote))) == "1\n00:00:01,000 --> 00:00:02,500\nIt\u{2019}s\n\n",
          "Windows Latin-1 quotes")
}

// MARK: - Identity, key and title

@MainActor private func theIdentityCanNeverBeFetched() {
    guard let file = loaded(Sample.data(Sample.srt), "/private/var/mobile/Secret Movie.en.srt") else {
        check(false, "the SRT is accepted")
        return
    }
    let identity = file.source.identityURL
    check(identity.host?.hasSuffix(SubtitleTimingContract.VIEWER_FILE_IDENTITY_HOST_SUFFIX) == true,
          "the identity host ends in .invalid")
    check(identity.host?.hasSuffix(".invalid") == true, "the reserved domain is .invalid")
    check(identity.scheme == "https", "the identity keeps the https-only rule of the local source")
    check(!identity.absoluteString.contains("Secret") && !identity.absoluteString.contains("Movie"),
          "the identity never holds the file name")
}

@MainActor private func theSameBytesGiveTheSameKey() {
    let a = loaded(Sample.data(Sample.srt), "First.srt")
    let b = loaded(Sample.data(Sample.srt), "Renamed copy.srt")
    let c = loaded(Sample.data(Sample.vtt), "First.srt")
    guard let a, let b, let c else {
        check(false, "the samples are accepted")
        return
    }
    check(a.subtitleKey == b.subtitleKey, "the same bytes under another name give the same key")
    check(a.source.identityURL == b.source.identityURL, "the same bytes give the same identity")
    check(a.subtitleKey != c.subtitleKey, "other bytes give another key")
    check(a.subtitleKey.hasPrefix(SubtitleTimingContract.SUBTITLE_KEY_FILE_PREFIX), "the key starts with file:")
    check(a.subtitleKey.utf8.count <= 128, "the key fits the saved-timing key bound")
    let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789:-_.")
    check(a.subtitleKey.allSatisfy { allowed.contains($0) }, "the key uses only saved-timing key characters")
    check(!a.subtitleKey.contains("First"), "the key never holds the file name")
    let utf16 = loaded(Sample.accented.data(using: .utf16LittleEndian)!)
    let utf8 = loaded(Sample.data(Sample.accented))
    check(utf16 != nil && utf8 != nil && utf16?.subtitleKey != utf8?.subtitleKey, "the key hashes the file's own bytes")
}

@MainActor private func theTitleIsTheFileName() {
    check(loaded(Sample.data(Sample.srt), "/private/var/mobile/Movie.en.srt")?.title == "Movie.en.srt",
          "the subtitle is named by its file name")
    check(loaded(Sample.data(Sample.srt), "Bad\u{7}Na\nme.srt")?.title == "BadName.srt", "control characters are dropped")
    let long = String(repeating: "a", count: 400) + ".srt"
    let title = loaded(Sample.data(Sample.srt), long)?.title ?? ""
    check(!title.isEmpty && title.count <= 120, "a long name is shortened")
}

@MainActor private func theFileEndsWithItsTitle() {
    let flag = Flag()
    let permits: @Sendable () -> Bool = { flag.on }
    guard case .success(let file) = ViewerSubtitleFile.load(Sample.data(Sample.srt), fileName: "a.srt",
                                                            permitsUse: permits) else {
        check(false, "the SRT is accepted")
        return
    }
    check(file.source.preparedNativeSubtitle() != nil, "the file is usable while its title plays")
    flag.on = false
    check(file.source.preparedNativeSubtitle() == nil, "the file is unusable once its title ends")
    check(ViewerSubtitleFile.Failure.unreadable.notice == SubtitleTimingContract.N_FILE_UNREADABLE,
          "an unreadable file says N_FILE_UNREADABLE")
    check(ViewerSubtitleFile.Failure.tooBig.notice == SubtitleTimingContract.N_FILE_TOO_BIG,
          "a file over the bound says N_FILE_TOO_BIG")
}

// MARK: - Reading the picked file

@MainActor private func onlyLocalFilesAreReadWithinTheBound() {
    check(ViewerSubtitleFile.read(contentsOf: URL(string: "https://example.com/a.srt")!) == .failure(.unreadable),
          "a web address is never fetched")
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("viewer-subtitle-file-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let small = folder.appendingPathComponent("small.srt")
    let exact = folder.appendingPathComponent("exact.srt")
    let big = folder.appendingPathComponent("big.srt")
    try? Sample.data(Sample.srt).write(to: small)
    try? Data(repeating: 0x41, count: Sample.max).write(to: exact)
    try? Data(repeating: 0x41, count: Sample.max + 1).write(to: big)
    check(ViewerSubtitleFile.read(contentsOf: small) == .success(Sample.data(Sample.srt)), "a local file is read")
    check(ViewerSubtitleFile.read(contentsOf: exact) == .success(Data(repeating: 0x41, count: Sample.max)),
          "a file of exactly 8 MiB is read")
    check(ViewerSubtitleFile.read(contentsOf: big) == .failure(.tooBig), "a file over 8 MiB is too big")
    check(ViewerSubtitleFile.read(contentsOf: folder) == .failure(.unreadable), "a folder is refused")
    check(ViewerSubtitleFile.read(contentsOf: folder.appendingPathComponent("missing.srt")) == .failure(.unreadable),
          "a missing file is refused")
}

// MARK: - A dropped file (iPhone and iPad)

/// Another app's copy of a dropped file lasts only as long as the drop: the app keeps its own copy, at most one
/// byte past the bound, under the file's own name, and drops it once read. A picked file is never removed.
@MainActor private func droppedFilesAreKeptWithinTheBoundAndRemovedOnceRead() async {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("viewer-subtitle-drop-test-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let small = folder.appendingPathComponent("Episode 1.en.srt")
    let big = folder.appendingPathComponent("big.srt")
    try? Sample.data(Sample.srt).write(to: small)
    try? Data(repeating: 0x41, count: Sample.max + 4096).write(to: big)

    check(ViewerSubtitleFile.keepDropped(URL(string: "https://example.com/a.srt")!) == nil,
          "a dropped web address is never fetched")
    check(ViewerSubtitleFile.keepDropped(folder) == nil, "a dropped folder is refused")
    check(ViewerSubtitleFile.keepDropped(folder.appendingPathComponent("missing.srt")) == nil,
          "a dropped file that is gone is refused")

    guard let kept = ViewerSubtitleFile.keepDropped(small) else {
        check(false, "a dropped file is kept")
        return
    }
    let drops = ViewerSubtitleFile.dropFolder.standardizedFileURL.path
    check(kept.standardizedFileURL.path.hasPrefix(drops + "/"), "the copy is in the app's own drop folder")
    check(kept.lastPathComponent == "Episode 1.en.srt", "the copy keeps the file's name")
    check((try? Data(contentsOf: kept)) == Sample.data(Sample.srt), "the copy holds the dropped bytes")
    check(FileManager.default.fileExists(atPath: small.path), "the dropped file itself is left alone")

    guard let second = ViewerSubtitleFile.keepDropped(big) else {
        check(false, "a big dropped file is kept up to the bound")
        return
    }
    check(!FileManager.default.fileExists(atPath: kept.path), "a new drop clears an earlier copy")
    check((try? Data(contentsOf: second))?.count == Sample.max + 1, "no more than one byte past the bound is copied")
    let tooBig = await ViewerSubtitleFile.open(second, permitsUse: { true })
    check(tooBig.failure == .tooBig, "a dropped file past the bound is refused as too big")
    check(!FileManager.default.fileExists(atPath: second.path), "the copy is removed once read")

    guard let third = ViewerSubtitleFile.keepDropped(small) else {
        check(false, "a dropped file is kept again")
        return
    }
    let opened = await ViewerSubtitleFile.open(third, permitsUse: { true })
    check(opened.loaded?.title == "Episode 1.en.srt", "the dropped file is named by its own name")
    check(!FileManager.default.fileExists(atPath: third.path), "the copy is removed once read")
    let picked = await ViewerSubtitleFile.open(small, permitsUse: { true })
    check(picked.loaded != nil && FileManager.default.fileExists(atPath: small.path), "a picked file is never removed")
}

/// A drop on iPhone and iPad arrives as data, whatever was dragged: a link, a picture or selected text comes the
/// same way as a file. Only a subtitle file, judged by its name, is taken; anything else is left where it was,
/// with no copy made and nothing said.
@MainActor private func onlySubtitleFilesAreTakenFromADrop() {
    for name in ["Movie.srt", "Movie.en.SRT", "talk.vtt", "Anime.ass", "Old.ssa", "Shows.Srt"] {
        check(ViewerSubtitleFile.takesDrop(named: name), "\(name) is a subtitle file a drop takes")
    }
    for name in ["Link.url", "Page.webloc", "Photo.png", "Photo.HEIC", "Selected text.txt", "notes.rtf", "srt",
                 "subtitle", ".srt", "Movie.srt.zip", "Movie.mkv", ""] {
        check(!ViewerSubtitleFile.takesDrop(named: name), "'\(name)' is not taken from a drop")
    }

    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("viewer-subtitle-drop-kinds-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let earlier = folder.appendingPathComponent("Earlier.srt")
    try? Sample.data(Sample.srt).write(to: earlier)
    guard let kept = ViewerSubtitleFile.keepDropped(earlier) else {
        check(false, "a dropped subtitle file is kept")
        return
    }
    for name in ["Link.url", "Photo.png", "Selected text.txt", "dropped"] {
        let other = folder.appendingPathComponent(name)
        try? Sample.data(Sample.srt).write(to: other)
        check(ViewerSubtitleFile.keepDropped(other) == nil, "a dropped \(name) is not kept, even holding subtitle text")
    }
    check(FileManager.default.fileExists(atPath: kept.path), "a drop that is not taken leaves the last kept copy alone")
    try? FileManager.default.removeItem(at: ViewerSubtitleFile.dropFolder)
}

/// A drop the player cannot open at all (no title loaded yet) never reaches `open`, so the app's own copy is
/// removed straight away instead of waiting in the temporary folder for the next drop. Only that copy and its own
/// folder go: a picked file, a file loose in the drop folder and anything elsewhere are left alone.
@MainActor private func anUnopenedDropLeavesNoCopy() {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("viewer-subtitle-drop-unopened-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let picked = folder.appendingPathComponent("Picked.srt")
    try? Sample.data(Sample.srt).write(to: picked)

    guard let kept = ViewerSubtitleFile.keepDropped(picked) else {
        check(false, "a dropped file is kept")
        return
    }
    check(ViewerSubtitleDropCopy.isCopy(kept), "the kept copy is recognised as the app's own")
    check(!ViewerSubtitleDropCopy.isCopy(picked), "a picked file is not a drop copy")
    check(!ViewerSubtitleDropCopy.isCopy(URL(string: "https://example.com/a/b.srt")!), "a web address is not a drop copy")
    check(!ViewerSubtitleDropCopy.isCopy(kept.deletingLastPathComponent()), "the copy's folder is not itself a copy")

    ViewerSubtitleDropCopy.discard(picked)
    check(FileManager.default.fileExists(atPath: picked.path), "discarding a picked file leaves it alone")
    check(FileManager.default.fileExists(atPath: kept.path), "discarding something else leaves the copy alone")

    let loose = ViewerSubtitleFile.dropFolder.appendingPathComponent("Loose.srt")
    try? Sample.data(Sample.srt).write(to: loose)
    check(!ViewerSubtitleDropCopy.isCopy(loose), "a file loose in the drop folder is not a copy")
    ViewerSubtitleDropCopy.discard(loose)
    check(FileManager.default.fileExists(atPath: loose.path), "a file loose in the drop folder is left alone")

    ViewerSubtitleDropCopy.discard(kept)
    check(!FileManager.default.fileExists(atPath: kept.path), "the unopened copy is removed")
    check(!FileManager.default.fileExists(atPath: kept.deletingLastPathComponent().path), "and its own folder with it")
    check(FileManager.default.fileExists(atPath: ViewerSubtitleFile.dropFolder.path), "the drop folder itself stays")
    ViewerSubtitleDropCopy.discard(kept)
    check(!FileManager.default.fileExists(atPath: kept.path), "discarding a copy already gone is harmless")

    // A copy under another drop folder is judged by that folder (the folder the player passes is the app's own).
    let other = folder.appendingPathComponent("drops", isDirectory: true)
    let foreign = other.appendingPathComponent("one", isDirectory: true).appendingPathComponent("F.srt")
    try? FileManager.default.createDirectory(at: foreign.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? Sample.data(Sample.srt).write(to: foreign)
    check(!ViewerSubtitleDropCopy.isCopy(foreign), "a copy under another folder is not the app's own")
    check(ViewerSubtitleDropCopy.isCopy(foreign, in: other), "it is that folder's own")
    ViewerSubtitleDropCopy.discard(foreign, in: other)
    check(!FileManager.default.fileExists(atPath: foreign.path), "that folder's copy is removed when asked")
    try? FileManager.default.removeItem(at: ViewerSubtitleFile.dropFolder)
}

/// iPhone and iPad: when the player has no title to open a dropped file for, it removes the app's own copy before
/// giving up, and never reaches `open` with it.
private func unopenedDropIsDiscarded(_ iOS: String) -> Bool {
    let open = declaration(iOS, "private func openViewerSubtitleFile(_ url: URL?)")
    guard let bail = open.range(of: "let loadLifetime = player.captureSubtitleContributionLoad(for: load) else {"),
          let close = open.range(of: "\n        }\n", range: bail.upperBound..<open.endIndex),
          let read = open.range(of: "ViewerSubtitleFile.open(url") else { return false }
    let refusal = open[bail.upperBound..<close.lowerBound]
    return refusal.contains("ViewerSubtitleDropCopy.discard(url)") && refusal.contains("return")
        && close.upperBound <= read.lowerBound
}

@MainActor private func theUnopenedDropIsDiscardedByThePlayer() {
    let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let iOS = source(app.appendingPathComponent("Sources/PlayerScreen.swift"))
    check(unopenedDropIsDiscarded(iOS), "PlayerScreen removes the copy of a drop it cannot open")
    let mutant = iOS.replacingOccurrences(of: "ViewerSubtitleDropCopy.discard(url)", with: "_ = url")
    check(mutant != iOS && !unopenedDropIsDiscarded(mutant), "a player that keeps the copy is caught")
}

private extension Result where Success == ViewerSubtitleFile.Loaded, Failure == ViewerSubtitleFile.Failure {
    var loaded: ViewerSubtitleFile.Loaded? { if case .success(let value) = self { value } else { nil } }
    var failure: ViewerSubtitleFile.Failure? { if case .failure(let value) = self { value } else { nil } }
}

// MARK: - Source contract: an own file never reaches the community

private func source(_ url: URL) -> String {
    (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}

/// The declaration starting at `marker`, through its balanced closing brace; empty when missing or repeated.
private func declaration(_ value: String, _ marker: String) -> String {
    guard let start = value.range(of: marker),
          value.range(of: marker, range: start.upperBound..<value.endIndex) == nil,
          let open = value.range(of: "{", range: start.upperBound..<value.endIndex) else { return "" }
    var depth = 0
    var index = open.lowerBound
    while index < value.endIndex {
        if value[index] == "{" { depth += 1 }
        if value[index] == "}" {
            depth -= 1
            if depth == 0 { return String(value[start.lowerBound...index]) }
        }
        index = value.index(after: index)
    }
    return ""
}

private let ownFileNames = ["ViewerSubtitleFile", "SUBTITLE_KEY_FILE_PREFIX", "\"file:\""]

/// Neither the pool client nor either surface's community offset post names the own file or its key prefix.
private func ownFileStaysOutOfTheCommunity(pool: String, surfaces: [String]) -> Bool {
    guard !pool.isEmpty, ownFileNames.allSatisfy({ !pool.contains($0) }) else { return false }
    for surface in surfaces {
        let post = declaration(surface, "private func captureSubOffset(")
        guard !post.isEmpty, ownFileNames.allSatisfy({ !post.contains($0) }) else { return false }
    }
    return true
}

@MainActor private func ownFilesNeverReachTheCommunity() {
    let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let pool = source(app.appendingPathComponent("SourcesShared/SubtitlePoolClient.swift"))
    let iOS = source(app.appendingPathComponent("Sources/PlayerScreen.swift"))
    let tv = source(app.appendingPathComponent("SourcesTV/TVPlayerView.swift"))
    check(ownFileStaysOutOfTheCommunity(pool: pool, surfaces: [iOS, tv]),
          "SubtitlePoolClient.swift and captureSubOffset never name the own file or its key prefix")
    let marker = "private func captureSubOffset(_ seconds: Double) {"
    check(iOS.contains(marker) && tv.contains(marker), "both surfaces post through captureSubOffset")
    let poolMutant = pool + "\n// SubtitleTimingContract.SUBTITLE_KEY_FILE_PREFIX\n"
    check(!ownFileStaysOutOfTheCommunity(pool: poolMutant, surfaces: [iOS, tv]), "a pool client naming the prefix is caught")
    let postMutant = iOS.replacingOccurrences(of: marker, with: marker + "\n        _ = ViewerSubtitleFile.self")
    check(postMutant != iOS && !ownFileStaysOutOfTheCommunity(pool: pool, surfaces: [postMutant, tv]),
          "a post naming the own file is caught")
    check(!ownFileStaysOutOfTheCommunity(pool: "", surfaces: [iOS, tv]), "a missing pool client is caught")
}

@MainActor private func downloadCompanions() {
    let manager = FileManager.default
    // The production draft also uses this directory. Keep both sides of rename on the same volume.
    let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    var step = "setup"
    defer { try? manager.removeItem(at: root) }
    let id = UUID(), profile = UUID(), second = UUID()
    func slot(_ namespace: String = "account-a", _ viewer: UUID? = nil, _ cut: String = "cut1",
              download: UUID? = nil) -> DownloadSubtitleFile {
        DownloadSubtitleFile(root: root, namespace: namespace, profile: viewer ?? profile,
                             download: download ?? id, media: [cut])
    }
    let input = root.appendingPathComponent("sensitive-original-name.ass")
    let video = root.appendingPathComponent("video.mkv")
    @MainActor func save(_ destination: DownloadSubtitleFile, _ value: String, language: String = "hi",
              admitted: Bool = true) throws {
        try Sample.data(value).write(to: input)
        let prior = destination.revision
        step = "stage"
        let draft = try destination.stage(input, language: language)
        defer { draft.discard() }
        step = "commit"
        try destination.commit(draft, replacing: prior, isCurrent: { admitted })
        step = "readback"
    }
    do {
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        try Sample.data("retained video").write(to: video)
        let first = slot()
        try save(first, Sample.ass)
        let owner = DownloadSubtitleLifetime()
        let read = try slot().load(permitsUse: { owner.isCurrent })
        check(read?.language == "hi" && text(read?.file) == Sample.plain,
              "cold read restores chosen language and both timed cues")
        let renderer = SubtitleCueRenderer()
        renderer.load(cues: SubtitleCueRenderer.parse(data: read?.file.source.data ?? Data()))
        check(renderer.activeText(atClock: 61.5) == "Second line"
              && renderer.activeText(atClock: 1.5) == "Hello there"
              && renderer.activeText(atClock: 20) == nil,
              "the real renderer seeks forward, backward and into a caption gap after reopening the local file")
        check(read?.file.title.contains("sensitive-original-name") == false,
              "a companion retains no original path")
        owner.retire()
        check(read?.file.source.permitsUse() == false, "a retired playback owner cannot use a held read")
        check((try? slot("account-b").load()) == nil && (try? slot("account-a", second).load()) == nil
              && (try? slot(download: UUID()).load()) == nil && (try? slot("account-a", profile, "cut2").load()) == nil,
              "same profile under another account, sibling, download and changed video cannot borrow a file")
        let prior = first.revision
        try? save(first, "not a subtitle")
        try? save(first, Sample.accented, admitted: false)
        let retained = try first.load()
        check(first.revision == prior && text(retained?.file) == Sample.plain,
              "bad replacement and a revoked picker preserve the old caption")
        try save(first, Sample.accented, language: "fr")
        check(retained?.file.source.permitsUse() == false, "a held old caption cannot mount after replacement")
        let stale = try first.stage(input, language: "en")
        defer { stale.discard() }
        try? first.commit(stale, replacing: prior, isCurrent: { true })
        check(try first.load()?.language == "fr", "late replacement cannot overwrite a newer selection")
        try save(first, Sample.accented, language: "fr")
        let contents = try manager.contentsOfDirectory(atPath: first.url.deletingLastPathComponent().path)
        let replacement = try first.load()
        check(contents == [first.url.lastPathComponent] && text(replacement?.file) == Sample.accentedPlain,
              "retry and replace keep exactly one caption")
        let info = try manager.attributesOfItem(atPath: first.url.path)
        check(info[.type] as? FileAttributeType == .typeRegular &&
              (info[.posixPermissions] as? NSNumber)?.intValue == 0o600 && DownloadSubtitleFile.isPrivateCaption(first.url),
              "the replaced companion remains a private regular file with mode 0600")
        let viewer = first.url.deletingLastPathComponent()
        for (label, folder) in [("library", viewer.deletingLastPathComponent()), ("viewer", viewer)] {
            #if os(macOS)
            check(DownloadSubtitleFile.hasOwnBackupExclusion(folder), "the \(label) directory has its own backup exclusion")
            #else
            var fresh = URL(fileURLWithPath: folder.path, isDirectory: true)
            fresh.removeAllCachedResourceValues()
            let excluded = try fresh.resourceValues(forKeys: [.isExcludedFromBackupKey])
            check(excluded.isExcludedFromBackup == true, "the \(label) directory is excluded from backup")
            #endif
        }
        #if os(macOS)
        let unmarked = viewer.appendingPathComponent("unmarked", isDirectory: true)
        try manager.createDirectory(at: unmarked, withIntermediateDirectories: false)
        check(!DownloadSubtitleFile.hasOwnBackupExclusion(unmarked), "an ancestor cannot supply a direct exclusion")
        try manager.removeItem(at: unmarked)
        let alias = root.appendingPathComponent("alias")
        try manager.createSymbolicLink(at: alias, withDestinationURL: viewer)
        check(!DownloadSubtitleFile.hasOwnBackupExclusion(alias), "a symlink cannot supply a direct exclusion")
        let wrong = try PropertyListSerialization.data(fromPropertyList: "wrong", format: .binary, options: 0)
        let xml = try PropertyListSerialization.data(fromPropertyList: "com.apple.backupd", format: .xml, options: 0)
        check([Data(), Data("bplist00".utf8), wrong, xml, Data(repeating: 1, count: 1025)].allSatisfy {
            !DownloadSubtitleFile.isBackupMarker($0)
        }, "missing, malformed, wrong, nonbinary and oversized exclusion markers are refused")
        #endif
        try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: input.path)
        check(!DownloadSubtitleFile.isPrivateCaption(input), "a readable-by-others file cannot be committed")
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        let other = slot("account-b"), sibling = slot("account-a", second)
        try save(other, Sample.srt)
        try save(sibling, Sample.srt)
        try manager.removeItem(at: sibling.url)
        try manager.createSymbolicLink(at: sibling.url, withDestinationURL: first.url)
        check((try? sibling.load()) == nil, "a sibling link is never opened")
        try manager.removeItem(at: sibling.url)
        try manager.copyItem(at: first.url, to: sibling.url)
        check((try? sibling.load()) == nil, "a copied file does not grant another viewer rights")
        try save(sibling, Sample.srt)
        DownloadSubtitleFile.removeProfile(profile, namespace: "account-a", in: root)
        check(first.revision == nil && sibling.revision != nil && other.revision != nil,
              "profile deletion removes only that viewer under the captured account")
        try sibling.remove(replacing: sibling.revision)
        check(sibling.revision == nil && other.revision != nil, "manual removal is independent of other viewers")
        DownloadSubtitleFile.removeDownload(id, in: root)
        check(other.revision == nil && (try? Data(contentsOf: video)) == Sample.data("retained video"),
              "download deletion clears remaining companions without mutating the video")
    } catch {
        check(false, "offline subtitle fixture failed at \(step) with code \((error as NSError).code)")
    }
}

@MainActor private func downloadCompanionEntryPoints() {
    let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let controls = source(app.appendingPathComponent("SourcesiOS/DownloadSubtitleControls.swift"))
    let downloads = source(app.appendingPathComponent("SourcesiOS/iOSRootView.swift"))
    let player = source(app.appendingPathComponent("Sources/PlayerScreen.swift"))
    let store = source(app.appendingPathComponent("SourcesShared/DownloadStore.swift"))
    let profiles = source(app.appendingPathComponent("SourcesShared/Profiles.swift"))
    let attach = declaration(player, "private func attachDownloadSubtitle(")
    check(downloads.contains("DownloadSubtitleButton(record: record)") && controls.contains(".fileImporter(")
          && controls.contains("capability.isCurrent()") && controls.contains("owner.isCurrent()")
          && controls.contains("record.ownerAccountID") && controls.contains("active?.isKids == false"),
          "download controls bind the file picker to the current owner")
    check(player.contains("attachDownloadSubtitle(load: loadToken)") && attach.contains("mountViewerSubtitleFile(")
          && attach.contains("!userPickedSubtitle") && attach.contains("subtitlePresentationEpoch == epoch")
          && attach.contains("owner.isCurrent()") && attach.contains("loadLifetime.isCurrent")
          && attach.components(separatedBy: "await Task.detached").first?.contains("downloadSubtitleSession = session") == true
          && attach.contains("downloadSubtitleSession === session")
          && player.contains("!awaitingDownloadSubtitle, !hasDownloadSubtitle"),
          "accepted playback rechecks the exact load, owner and manual subtitle choice")
    let mount = declaration(player, "private func mountViewerSubtitleFile(")
    check(mount.contains("prepare: offlineLanguage == nil ? prepare : nil")
          && mount.contains("eligible: offlineLanguage == nil") && mount.contains("if offlineLanguage == nil { userPickedSubtitle = true }"),
          "restored offline cues cannot enqueue a ratio mount or become a manual engine-switch rematch")
    check(declaration(player, "private func captureSubOffset(").contains("guard downloadSubtitleSession == nil")
          && declaration(player, "private func selectPrimarySubtitleTrack(").contains("retainedFile(track:")
          && declaration(player, "private func selectPrimarySubtitleTrack(").contains("kind: .file"),
          "an offline file toggled back on still uses local timing and cannot post hand offsets")
    check(!controls.contains("playback.record == record") && controls.contains("canOffer(playback.record")
          && controls.contains("playback.record.localFilename == record.localFilename")
          && declaration(player, "private func contributeContainerLanguagesIfNeeded(").contains("downloadSubtitleSession == nil"),
          "season metadata is independent and a private companion never contributes container facts")
    let mpv = source(app.appendingPathComponent("Sources/Player/MPVMetalViewController.swift"))
    let av = source(app.appendingPathComponent("Sources/Player/AVPlayerEngine.swift"))
    let aether = source(app.appendingPathComponent("Sources/Player/AetherEngine/AetherEngineController.swift"))
    check(controls.contains("DownloadSubtitleFile.changed") && controls.contains("profiles.$activeID")
          && controls.contains("credentialScopeDidChangeNote") && controls.contains("$nativePlaylistChangeRevision")
          && mpv.contains("withdrawExpiredDownloadSubtitle(") && mpv.contains(#""sub-remove""#)
          && declaration(mpv, "private func enqueueManualPrimarySubtitle(").contains("permitsSubtitleTrack(")
          && declaration(mpv, "private func enqueueManualSubtitleProperty(").contains("permitsSubtitleTrack(")
          && av.contains("withdrawExpiredDownloadSubtitle(") && aether.contains("withdrawExpiredDownloadSubtitle("),
          "owner and file retirement reach the active renderers and both native selection queues")
    check(store.contains("DownloadSubtitleFile.removeDownload(id,") && profiles.contains("DownloadSubtitleFile.removeProfile(profile.id,")
          && profiles.contains("namespace: binding.credential.namespace"),
          "record and acknowledged profile deletion reach scoped cleanup")
}

@main
enum ViewerSubtitleFileTests {
    @MainActor static func main() async {
        group("SRT, VTT and ASS are emitted as plain SRT", srtVttAndAssBecomePlainSRT)
        group("an ASS file's fonts and pictures never reach the player", assReferencesNeverReachThePlayer)
        group("archives, pages, empty and unknown files are refused", archivesPagesAndJunkAreRefused)
        group("the 8 MiB bound holds", theByteBoundHolds)
        group("UTF-16 and Latin-1 are decoded", encodingsAreDecoded)
        group("the identity is on .invalid and never holds the name", theIdentityCanNeverBeFetched)
        group("the same bytes give the same key", theSameBytesGiveTheSameKey)
        group("the subtitle is named by its file name", theTitleIsTheFileName)
        group("the file is usable only while its title plays", theFileEndsWithItsTitle)
        group("only local files are read, within the bound", onlyLocalFilesAreReadWithinTheBound)
        let before = failures
        await droppedFilesAreKeptWithinTheBoundAndRemovedOnceRead()
        print(failures == before ? "PASS  a dropped file is kept within the bound and removed once read"
              : "FAIL  a dropped file is kept within the bound and removed once read (group)")
        group("only a subtitle file is taken from a drop", onlySubtitleFilesAreTakenFromADrop)
        group("a drop the player cannot open leaves no copy behind", anUnopenedDropLeavesNoCopy)
        group("the player removes the copy of a drop it cannot open", theUnopenedDropIsDiscardedByThePlayer)
        group("an own file never reaches the community", ownFilesNeverReachTheCommunity)
        group("offline download companion isolation and replacement", downloadCompanions)
        group("offline download companion entry points", downloadCompanionEntryPoints)
        print("viewer subtitle file: \(checks - failures)/\(checks) checks passed")
        exit(failures == 0 ? 0 : 1)
    }
}
