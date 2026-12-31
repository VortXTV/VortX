// TopShelfSnapshotTests: a standalone, runnable verification of the Apple TV Top Shelf hand-off
// contract, `SourcesShared/TopShelfSnapshot.swift`: the deep-link parser (an OPEN door that any app on
// the device can push URLs through), the link builder, and the payload's Codable round-trip.
//
// VortX's Apple app has no Xcode unit-test bundle (verification is build + on-device, per the repository guide), so,
// exactly like app/Tests/StreamRankingChipsTests.swift and app/Tests/HouseholdCryptoTests.swift, this is
// a self-contained Swift executable that runs directly with the system toolchain.
//
// UNLIKE those two, this one does NOT re-implement the surface under test: it compiles the REAL
// TopShelfSnapshot.swift alongside it, so there is no second copy to drift out of lockstep. That is
// possible precisely because that file is deliberately Foundation-only and free of every VortX type
// (which is also what keeps the extension's compile surface at one file). Run it with:
//
//     mkdir -p app/build/top-shelf-tests
//     swiftc -swift-version 6 -strict-concurrency=complete -warnings-as-errors \
//         -target arm64-apple-macosx14.0 -sdk "$(xcrun --sdk macosx --show-sdk-path)" \
//         app/SourcesShared/TopShelfSnapshot.swift app/Tests/TopShelfSnapshotTests.swift \
//         -o app/build/top-shelf-tests/top-shelf
//     (cd app/build/top-shelf-tests && ./top-shelf)
//
// These fixtures never resolve or touch a real App Group/container or local preferences. Explicit
// disposable file/directory URLs exercise the real bounded reader/writer and pure artwork paths.
// The harness runs with a private working directory; use that explicit base instead of Foundation's
// temporaryDirectory, which can resolve to the user's system temporary folder despite TMPDIR.
// URL-scheme fallback is exercised outside an app bundle. Platform rendering is a separate gate.

import Foundation

/// The payload shape the reader at the previous commit decodes: three payload keys and five row keys, all
/// with synthesized decoding. It stands in for an earlier extension reading a file this build wrote, which
/// is what an app downgrade produces.
private struct EarlierReaderPayload: Decodable {
    struct Row: Decodable, Equatable {
        let id: String
        let type: String
        let title: String
        let poster: String?
        let progress: Double
    }
    let version: Int
    let writtenAt: Date
    let items: [Row]
}

// `@main` rather than the top-level script style the other two test files use: those are ONE file run
// with `swift <file>`, where top-level code is legal. This one compiles the real TopShelfSnapshot.swift
// beside it, and in a multi-file build top-level code has no home, so the entry point is explicit.
@main
@MainActor
enum TopShelfSnapshotTests {

    static var failures = 0
    static var checks = 0

    static func check(_ condition: Bool, _ what: String) {
        checks += 1
        if condition {
            print("  ok    \(what)")
        } else {
            failures += 1
            print("  FAIL  \(what)")
        }
    }

    static func section(_ title: String) { print("\n\(title)") }

    static func main() {

// MARK: Link builder

section("openURL builds a link the parser accepts")

let built = TopShelfSnapshot.openURL(type: "movie", id: "tt0111161")
check(built != nil, "openURL returns a URL")
check(built?.scheme == "vortx", "openURL uses the bundle scheme (fallback 'vortx' outside a bundle)")
check(TopShelfSnapshot.parse(built!) == .open(type: "movie", id: "tt0111161"),
      "a built link round-trips back through parse")

// MARK: Parser, happy paths

section("parse accepts what the shelf emits")

check(TopShelfSnapshot.parse(URL(string: "vortx://open?type=movie&id=tt0111161")!) == .open(type: "movie", id: "tt0111161"),
      "movie link parses")
check(TopShelfSnapshot.parse(URL(string: "vortx://open?type=series&id=tt0903747")!) == .open(type: "series", id: "tt0903747"),
      "series link parses")
check(TopShelfSnapshot.parse(URL(string: "vortx://open?id=tt0111161&type=movie")!) == .open(type: "movie", id: "tt0111161"),
      "query order does not matter")
check(TopShelfSnapshot.parse(URL(string: "VORTX://open?type=MOVIE&id=tt0111161")!) == .open(type: "movie", id: "tt0111161"),
      "scheme and type match case-insensitively, and type normalizes to lowercase")
check(TopShelfSnapshot.parse(URL(string: "vortx://open?type=movie&id=tmdb:1396")!) == .open(type: "movie", id: "tmdb:1396"),
      "a non-imdb id scheme survives intact")

// MARK: Parser, rejection

section("parse rejects everything else")

check(TopShelfSnapshot.parse(URL(string: "https://vortx.tv/open?type=movie&id=tt1")!) == nil,
      "a foreign scheme is ignored")
check(TopShelfSnapshot.parse(URL(string: "vortx-lite://open?type=movie&id=tt1")!) == nil,
      "the Lite scheme is not accepted by the Full app (side-by-side installs stay separate)")
check(TopShelfSnapshot.parse(URL(string: "vortx://play?type=movie&id=tt1")!) == nil,
      "an unknown host is ignored")
check(TopShelfSnapshot.parse(URL(string: "vortx://open?type=movie")!) == nil, "a missing id is rejected")
check(TopShelfSnapshot.parse(URL(string: "vortx://open?id=tt1")!) == nil, "a missing type is rejected")
check(TopShelfSnapshot.parse(URL(string: "vortx://open?type=movie&id=")!) == nil, "an empty id is rejected")
check(TopShelfSnapshot.parse(URL(string: "vortx://open?type=movie&id=%20%20")!) == nil,
      "a whitespace-only id is rejected rather than opening a blank page")
check(TopShelfSnapshot.parse(URL(string: "vortx://open?type=channel&id=tt1")!) == nil,
      "a type the shelf never emits is rejected")
check(TopShelfSnapshot.parse(URL(string: "vortx://open?type=../../etc&id=tt1")!) == nil,
      "a hostile type is rejected by the allow-list rather than passed to the engine")

let longID = String(repeating: "a", count: 5000)
check(TopShelfSnapshot.parse(URL(string: "vortx://open?type=movie&id=\(longID)")!) == nil,
      "an unbounded id is rejected")

// REGRESSION: any app on the device can send us a URL, and a repeated query name is legal in one.
// Building the query dictionary with Dictionary(uniqueKeysWithValues:) TRAPS on a duplicate key, so
// this exact input used to be a remote crash. It must parse (first value wins) or be rejected, never
// take the process down.
check(TopShelfSnapshot.parse(URL(string: "vortx://open?type=movie&id=tt1&id=tt2")! ) == .open(type: "movie", id: "tt1"),
      "a duplicated query key does not trap, and the first value wins")
check(TopShelfSnapshot.parse(URL(string: "vortx://open?type=movie&type=series&id=tt1")!) == .open(type: "movie", id: "tt1"),
      "a duplicated type does not trap either")

// MARK: Payload codec

section("payload round-trips and rejects a foreign version")

let items = [
    TopShelfSnapshot.Item(id: "tt0111161", type: "movie", title: "A Title", poster: "https://img/1.jpg", progress: 0.42),
    TopShelfSnapshot.Item(id: "tt0903747", type: "series", title: "Another", poster: nil, progress: 0.0),
]
let payload = TopShelfSnapshot.Payload(version: TopShelfSnapshot.currentVersion, writtenAt: Date(), items: items)

section("system shelf identity retains the content type")
let sharedMovie = TopShelfSnapshot.Item(id: "shared:id", type: "movie", title: "Movie", poster: nil, progress: 0)
let sharedSeries = TopShelfSnapshot.Item(id: "shared:id", type: "series", title: "Series", poster: nil, progress: 0)
check(sharedMovie.shelfIdentifier != sharedSeries.shelfIdentifier,
      "movie and series sharing a provider id have distinct system identifiers")
let sharedMovieRefresh = TopShelfSnapshot.Item(id: "shared:id", type: "movie", title: "Updated title", poster: "https://img/new.jpg", progress: 0.9)
check(sharedMovie.shelfIdentifier == sharedMovieRefresh.shelfIdentifier,
      "system identity is stable when title, artwork and progress change")
check(sharedMovie.id == sharedSeries.id, "system identity does not rewrite provider ids")
check(TopShelfSnapshot.parse(TopShelfSnapshot.openURL(type: sharedSeries.type, id: sharedSeries.id)!) == .open(type: "series", id: "shared:id"),
      "namespaced system identity leaves detail actions on the original provider id")
let delimiterType = TopShelfSnapshot.Item(id: "c", type: "a:b", title: "One", poster: nil, progress: 0)
let delimiterID = TopShelfSnapshot.Item(id: "b:c", type: "a", title: "Two", poster: nil, progress: 0)
check(delimiterType.shelfIdentifier != delimiterID.shelfIdentifier,
      "length-prefixing prevents type/id delimiter ambiguity")

let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601

if let data = try? encoder.encode(payload), let back = try? decoder.decode(TopShelfSnapshot.Payload.self, from: data) {
    check(back.items == items, "items survive an encode/decode round-trip, including a nil poster")
    check(back.version == TopShelfSnapshot.currentVersion, "version survives the round-trip")
} else {
    check(false, "payload encodes and decodes")
}

// A future/past schema must be unreadable rather than mis-rendered: the reader's version gate turns it
// into "no content", which shows the static Top Shelf image.
if let data = try? encoder.encode(TopShelfSnapshot.Payload(version: 99, writtenAt: Date(), items: items)),
   let foreign = try? decoder.decode(TopShelfSnapshot.Payload.self, from: data) {
    check(foreign.version != TopShelfSnapshot.currentVersion, "a foreign version decodes but does not match the gate")
} else {
    check(false, "foreign-version payload decodes for the gate check")
}

// MARK: Managed private artwork path

section("private Trakt artwork gets an exact managed App Group file URL")

let traktArtworkSource = "https://media.trakt.tv/images/movies/000/001/posters/medium/poster.jpg.webp"
let syntheticContainer = URL(fileURLWithPath: "/synthetic-vortx-top-shelf", isDirectory: true)
let syntheticArtwork = syntheticContainer.appendingPathComponent(TopShelfSnapshot.artworkDirectoryName, isDirectory: true)
if let managed = TopShelfSnapshot.localArtworkURL(for: traktArtworkSource, in: syntheticArtwork) {
    let managedRoot = syntheticArtwork.path
    check(managed.path.hasPrefix(managedRoot + "/"), "private artwork stays below the exact managed App Group directory")
    check(managed.pathExtension == "webp", "the managed file preserves a safe image extension")
    check(TopShelfSnapshot.localArtworkURL(for: traktArtworkSource, in: syntheticArtwork) == managed,
          "the same source URL maps to a stable local file")
    check(TopShelfSnapshot.localArtworkURL(for: "https://media.trakt.tv/images/movies/000/002/posters/medium/poster.jpg.webp", in: syntheticArtwork) != managed,
          "different source URLs do not collide in the managed path")
} else {
    check(false, "pure synthetic artwork path is available without an App Group lookup")
}

// MARK: Private publication policy

section("private publication policy separates progress from artwork ownership")

let stableArtwork = [
    TopShelfSnapshot.PrivatePublicationPolicy.ArtworkInput(
        id: "tt0111161",
        type: "movie",
        poster: traktArtworkSource
    )
]
let changedProgress = [
    TopShelfSnapshot.Item(
        id: "tt0111161",
        type: "movie",
        title: "A Title",
        poster: nil,
        progress: 0.88
    )
]
let previouslyPublished = [
    TopShelfSnapshot.Item(
        id: "tt0111161",
        type: "movie",
        title: "A Title",
        poster: "file:///private/var/top-shelf-artwork/poster.webp",
        progress: 0.42
    )
]
check(
    !TopShelfSnapshot.PrivatePublicationPolicy.requiresWarmRestart(
        previousSessionRaw: "session-a",
        currentSessionRaw: "session-a",
        previousArtworkInputs: stableArtwork,
        currentArtworkInputs: stableArtwork
    ),
    "a progress-only refresh does not restart artwork warming"
)
let mergedProgress = TopShelfSnapshot.PrivatePublicationPolicy.mergingCurrentProgress(
    pending: changedProgress,
    previouslyPublished: previouslyPublished
)
check(mergedProgress.first?.progress == 0.88, "a progress-only refresh publishes the new progress")
check(mergedProgress.first?.poster == previouslyPublished.first?.poster,
      "a progress-only refresh preserves the managed local poster")
check(
    TopShelfSnapshot.PrivatePublicationPolicy.requiresWarmRestart(
        previousSessionRaw: "session-a",
        currentSessionRaw: "session-a",
        previousArtworkInputs: stableArtwork,
        currentArtworkInputs: [
            .init(id: "tt0111161", type: "movie", poster: "https://media.trakt.tv/images/movies/changed.webp")
        ]
    ),
    "an artwork URL change restarts warming and permits bounded cache pruning"
)

section("private auth boundaries cannot clear a newer session or local rows")

check(
    !TopShelfSnapshot.PrivatePublicationPolicy.shouldClearObsoletePrivateOwner(
        emittedSessionRaw: "session-old",
        currentSessionRaw: "session-new",
        privateOwnerRaw: "session-new",
        publishedPrivateRows: true
    ),
    "an old auth-boundary event cannot clear a newer private publication"
)
check(
    TopShelfSnapshot.PrivatePublicationPolicy.shouldClearObsoletePrivateOwner(
        emittedSessionRaw: "session-new",
        currentSessionRaw: "session-new",
        privateOwnerRaw: "session-old",
        publishedPrivateRows: true
    ),
    "a current boundary clears an obsolete private owner"
)
check(
    !TopShelfSnapshot.PrivatePublicationPolicy.shouldClearObsoletePrivateOwner(
        emittedSessionRaw: "session-new",
        currentSessionRaw: "session-new",
        privateOwnerRaw: "session-old",
        publishedPrivateRows: false
    ),
    "a current Trakt boundary leaves local overlay rows intact"
)

section("private image response policy bounds redirects and bytes")

check(
    TopShelfSnapshot.PrivatePublicationPolicy.acceptsArtworkResponse(
        finalURLIsFirstParty: true,
        statusCode: 200,
        mimeType: "image/webp",
        expectedContentLength: 64,
        accumulatedBytes: 64
    ),
    "a bounded first-party image response is accepted"
)
check(
    !TopShelfSnapshot.PrivatePublicationPolicy.acceptsArtworkResponse(
        finalURLIsFirstParty: false,
        statusCode: 200,
        mimeType: "image/webp",
        expectedContentLength: 64,
        accumulatedBytes: 64
    ),
    "a redirect whose final URL is not first-party is rejected"
)
check(
    !TopShelfSnapshot.PrivatePublicationPolicy.acceptsArtworkResponse(
        finalURLIsFirstParty: true,
        statusCode: 200,
        mimeType: "image/webp",
        expectedContentLength: Int64(TopShelfSnapshot.maxArtworkBytes) + 1,
        accumulatedBytes: 1
    ),
    "a declared body larger than the cap is rejected before reading"
)
check(
    !TopShelfSnapshot.PrivatePublicationPolicy.acceptsArtworkResponse(
        finalURLIsFirstParty: true,
        statusCode: 200,
        mimeType: "image/webp",
        expectedContentLength: nil,
        accumulatedBytes: TopShelfSnapshot.maxArtworkBytes + 1
    ),
    "an unknown-length body crossing the cap is rejected"
)
check(
    !TopShelfSnapshot.PrivatePublicationPolicy.acceptsArtworkResponse(
        finalURLIsFirstParty: true,
        statusCode: 200,
        mimeType: "text/html",
        expectedContentLength: 64,
        accumulatedBytes: 64
    ),
    "a non-image response is rejected"
)

// MARK: Bounded local-file snapshot fixtures

section("untrusted progress obeys the system shelf's inclusive 0...1 contract")

let managedPoster = syntheticArtwork.appendingPathComponent("fixture.webp").absoluteString
let progressPosters: [String?] = [nil, "https://fixture.invalid/poster.jpg", managedPoster, "http://fixture.invalid/poster.jpg"]
for poster in progressPosters {
    for progress in [-Double.infinity, -Double.leastNonzeroMagnitude, -0.5, 1.0.nextUp, 1.5, Double.infinity, Double.nan] {
        let row = TopShelfSnapshot.Item(id: "tt-progress", type: "movie", title: "Progress", poster: poster, progress: progress)
        check(TopShelfSnapshot.displayable(row, artworkDirectory: syntheticArtwork, wideDirectory: nil) == nil,
              "out-of-range or non-finite progress is rejected before every poster branch")
    }
    for progress in [0.0, 0.5, 1.0] {
        let row = TopShelfSnapshot.Item(id: "tt-progress", type: "movie", title: "Progress", poster: poster, progress: progress)
        let shown = TopShelfSnapshot.displayable(row, artworkDirectory: syntheticArtwork, wideDirectory: nil)
        let expectedPoster = poster?.hasPrefix("http:") == true ? nil : poster
        check(shown == TopShelfSnapshot.Item(id: row.id, type: row.type, title: row.title,
                                             poster: expectedPoster, progress: progress),
              "valid progress including both endpoints retains the original row and artwork policy")
    }
}

section("snapshot reads and writes use only a disposable local directory")

do {
    let fixtureRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let directory = fixtureRoot.appendingPathComponent("vortx-top-shelf-bounds-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("snapshot.json", isDirectory: false)
    let missing = directory.appendingPathComponent("absent.json", isDirectory: false)
    let eight = (0..<TopShelfSnapshot.maxItems).map { index in
        TopShelfSnapshot.Item(id: "tmdb:\(index)", type: index.isMultiple(of: 2) ? "movie" : "series",
            title: "Title \(index) — नमस्ते", poster: index.isMultiple(of: 2) ? "https://fixture.invalid/poster/\(index).jpg" : directory.appendingPathComponent("top-shelf-artwork/private-poster-\(index).webp").absoluteString,
            progress: Double(index) / 8)
    }
    check(TopShelfSnapshot.read(from: missing).isEmpty, "an absent explicit fixture returns no content")
    check(TopShelfSnapshot.read(from: directory).isEmpty, "a directory is rejected before opening for snapshot bytes")
    check(TopShelfSnapshot.read(from: URL(string: "https://fixture.invalid/snapshot.json")!).isEmpty,
          "a non-file URL is rejected without a network reader")
    check(!TopShelfSnapshot.write(items, to: directory.appendingPathComponent("missing-parent/snapshot.json")),
          "an unusable explicit fixture destination fails softly")
    let wroteEight = TopShelfSnapshot.write(eight, to: file)
    check(wroteEight, "eight complete rows publish to the disposable file")
    if !wroteEight {
        let diagnostic = try encoder.encode(TopShelfSnapshot.Payload(version: TopShelfSnapshot.currentVersion,
            writtenAt: Date(), items: Array(eight.prefix(TopShelfSnapshot.maxItems))))
        try diagnostic.write(to: file, options: .atomic)
        throw NSError(domain: "TopShelfSnapshotTests", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Diagnostic encode/atomic-write replay succeeded; original write check remains failed"])
    }
    check(TopShelfSnapshot.read(from: file) == eight, "all eight rows preserve ids, types, Unicode titles, poster URLs and progress")
    let untrustedRows = [
        TopShelfSnapshot.Item(id: "tt1", type: "movie", title: "Outside", poster: "file:///etc/hosts", progress: 0),
        TopShelfSnapshot.Item(id: "tt2", type: "movie", title: "Plain", poster: "http://fixture.invalid/p.jpg", progress: 0),
        TopShelfSnapshot.Item(id: "", type: "movie", title: "No id", poster: nil, progress: 0),
    ]
    let untrusted = directory.appendingPathComponent("untrusted.json")
    _ = TopShelfSnapshot.write(untrustedRows, to: untrusted)
    let shown = TopShelfSnapshot.read(from: untrusted)
    check(shown.map(\.id) == ["tt1", "tt2"], "a row whose action does not round-trip through the link parser is not shown")
    check(shown.allSatisfy { $0.poster == nil },
          "a poster outside the managed artwork folder or not https is dropped, the row kept")
    let progressFile = directory.appendingPathComponent("untrusted-progress.json")
    let invalidProgressRows = [
        TopShelfSnapshot.Item(id: "below", type: "movie", title: "Below", poster: nil, progress: -0.01),
        TopShelfSnapshot.Item(id: "above", type: "series", title: "Above", poster: "https://fixture.invalid/poster.jpg", progress: 1.01),
    ]
    let progressBytes = try encoder.encode(TopShelfSnapshot.Payload(version: TopShelfSnapshot.currentVersion,
        writtenAt: Date(), items: invalidProgressRows + items))
    try progressBytes.write(to: progressFile)
    check(TopShelfSnapshot.read(from: progressFile) == items,
          "the actual bounded file reader excludes corrupt progress without discarding valid neighboring rows")
    let progressResult = TopShelfSnapshot.readResult(from: progressFile)
    check(progressResult.status == .ready && progressResult.items == items,
          "diagnostic and compatibility readers enforce the same progress contract")
    check(try Data(contentsOf: progressFile) == progressBytes,
          "rejecting corrupt progress does not rewrite, normalize or delete saved cache bytes")
    let original = try Data(contentsOf: file)
    check(!TopShelfSnapshot.write(eight, to: file), "unchanged readable content does not rewrite the cache")
    check(try Data(contentsOf: file) == original, "unchanged publication preserves exact cache bytes")

    let link = directory.appendingPathComponent("snapshot-link.json")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    check(TopShelfSnapshot.read(from: link).isEmpty, "a symbolic-link snapshot is rejected")
    check(try Data(contentsOf: file) == original, "rejecting a link leaves its regular target intact")

    var exact = original
    exact.append(Data(repeating: 0x20, count: TopShelfSnapshot.maxSnapshotBytes - exact.count))
    try exact.write(to: file)
    check(TopShelfSnapshot.read(from: file) == eight, "valid JSON exactly at the byte ceiling is accepted")
    var oversized = exact; oversized.append(0x20)
    try oversized.write(to: file)
    check(TopShelfSnapshot.read(from: file).isEmpty, "even valid JSON one byte over the ceiling is rejected")
    check(try Data(contentsOf: file) == oversized, "an oversized read never deletes or repairs cache bytes")
    check(TopShelfSnapshot.write([], to: file), "an explicit empty publication clears an unreadable oversized cache")
    check(TopShelfSnapshot.read(from: file).isEmpty, "the explicit clear reads back as empty")
    let cleared = try decoder.decode(TopShelfSnapshot.Payload.self, from: Data(contentsOf: file))
    check(cleared.version == TopShelfSnapshot.currentVersion && cleared.items.isEmpty,
          "clear writes a valid current-schema empty payload")

    let nine = eight + [eight[0]]
    let nineBytes = try encoder.encode(TopShelfSnapshot.Payload(version: TopShelfSnapshot.currentVersion, writtenAt: Date(), items: nine))
    try nineBytes.write(to: file)
    check(TopShelfSnapshot.read(from: file).isEmpty, "a ninth item is rejected rather than decoded then silently prefixed")
    check((try? decoder.decode(TopShelfSnapshot.Payload.self, from: nineBytes)) == nil,
          "the actual payload decoder enforces the item bound")
    check(try Data(contentsOf: file) == nineBytes, "too-many-item reads preserve the source bytes")

    for malformed in [Data(), Data([0xff]), Data("{\"version\":1,\"items\":[".utf8)] {
        try malformed.write(to: file)
        check(TopShelfSnapshot.read(from: file).isEmpty, "empty, invalid UTF-8 and torn JSON fail softly")
        check(try Data(contentsOf: file) == malformed, "a malformed read is data-preserving")
    }
    let foreign = try encoder.encode(TopShelfSnapshot.Payload(version: 99, writtenAt: Date(), items: eight))
    try foreign.write(to: file)
    check(TopShelfSnapshot.read(from: file).isEmpty, "a complete foreign schema retains the existing version gate")
    check(try Data(contentsOf: file) == foreign, "a foreign version is not rewritten on read")
    check(TopShelfSnapshot.write(eight, to: file), "a later valid publication replaces an invalid cache normally")
    let huge = TopShelfSnapshot.Item(id: "large", type: "movie", title: String(repeating: "x", count: TopShelfSnapshot.maxSnapshotBytes + 1), poster: nil, progress: 0.5)
    check(TopShelfSnapshot.write([huge], to: file), "a new oversized publication still replaces the prior owner's cache")
    check(TopShelfSnapshot.read(from: file).first?.id == huge.id, "an oversized title remains a current actionable tile, not an unreadable cache")
    let rawHuge = try decoder.decode(TopShelfSnapshot.Payload.self, from: Data(contentsOf: file))
    check(rawHuge.items.first?.title.unicodeScalars.count == TopShelfSnapshot.maxOverflowTitleScalars,
          "overflow compacts only the display title without changing saved history or identity")
    check(try Data(contentsOf: file).count <= TopShelfSnapshot.maxSnapshotBytes,
          "the producer never publishes oversized JSON for the bounded reader")
    let compactBytes = try Data(contentsOf: file)
    check(!TopShelfSnapshot.write([huge], to: file), "an unchanged compact overflow projection does not churn the cache")
    check(try Data(contentsOf: file) == compactBytes, "unchanged overflow preserves exact cache bytes")
    let hugeIdentity = TopShelfSnapshot.Item(id: String(repeating: "i", count: TopShelfSnapshot.maxSnapshotBytes + 1), type: "movie", title: "Identity too large", poster: nil, progress: 0)
    check(TopShelfSnapshot.write([hugeIdentity, items[1]], to: file), "a huge identity does not prevent a later valid current row from replacing old content")
    check(TopShelfSnapshot.read(from: file) == [items[1]], "overflow excludes an unrepresentable row without truncating its action identity")
    check(TopShelfSnapshot.write([hugeIdentity], to: file), "a wholly unrepresentable new owner replaces old content with a valid empty cache")
    check(TopShelfSnapshot.read(from: file).isEmpty, "an overflow-only clear cannot retain previous-owner rows")
    check(TopShelfSnapshot.write(eight, to: file), "a normal publication after overflow restores full original metadata")
    check(TopShelfSnapshot.read(from: file) == eight, "normal titles, artwork and progress are never compacted")
    check(TopShelfSnapshot.write([], to: file), "explicit privacy clear still replaces valid content")

    // Extension feedback is optional, bounded and separate from the snapshot.
    let fm = FileManager.default
    let feedback = directory.appendingPathComponent("feedback", isDirectory: true)
    let cache = TopShelfSnapshot.storageDirectoryURL(inContainer: feedback)
    try! fm.createDirectory(at: cache, withIntermediateDirectories: true)
    let receipt = cache.appendingPathComponent("vortx-top-shelf-output-v1")
    check(TopShelfSnapshot.lastProviderOutput(inContainer: feedback) == nil, "no invented provider response")
    for output in TopShelfSnapshot.ProviderOutput.allCases {
        TopShelfSnapshot.noteProviderOutput(output, inContainer: feedback)
        check(TopShelfSnapshot.lastProviderOutput(inContainer: feedback) == output, "last extension output retained")
    }
    TopShelfSnapshot.noteProviderOutput(.unavailable, inContainer: feedback)
    check(TopShelfSnapshot.lastProviderOutput(inContainer: feedback, now: Date().addingTimeInterval(90_000)) == nil,
          "a day-old provider response is not current")
    let legacy = TopShelfSnapshot.lastProviderReceipt(inContainer: feedback)
    check(legacy?.output == .unavailable && legacy?.matches(written: nil, read: nil) == false,
          "an old extension signal has no exact-publication authority")
    let page = TopShelfSnapshot.Content(items: items, recommended: [], layout: .rows, labels: nil)
    let firstWrite = TopShelfSnapshot.writeOutcome(page, inContainer: feedback)
    let firstRead = TopShelfSnapshot.readResult(inContainer: feedback)
    check(firstRead.publicationID != nil && firstRead.publicationID == firstWrite.publicationID,
          "the decoder retains the opaque identifier of the bytes actually read")
    let retained = TopShelfSnapshot.writeOutcome(page, inContainer: feedback)
    check(retained.result == .unchanged && retained.publicationID == firstWrite.publicationID,
          "identical publications reuse the stored identifier")
    for output in TopShelfSnapshot.ProviderOutput.allCases {
        TopShelfSnapshot.noteProviderOutput(output, publicationID: firstRead.publicationID, inContainer: feedback)
        let echo = TopShelfSnapshot.lastProviderReceipt(inContainer: feedback)
        check((try? Data(contentsOf: receipt))?.count == 16 && echo?.output == output &&
              echo?.matches(written: retained.publicationID, read: firstRead.publicationID) == true,
              "current extension feedback fits the existing response limit")
    }
    let replacement = TopShelfSnapshot.writeOutcome(.init(items: [], recommended: [], layout: .rows, labels: nil), inContainer: feedback)
    let replacementRead = TopShelfSnapshot.readResult(inContainer: feedback)
    TopShelfSnapshot.noteProviderOutput(.rows, publicationID: firstRead.publicationID, inContainer: feedback)
    let late = TopShelfSnapshot.lastProviderReceipt(inContainer: feedback)
    check(replacementRead.status == .empty && replacementRead.publicationID == replacement.publicationID
            && replacement.publicationID != firstWrite.publicationID,
          "clearing a shelf issues a different identifier")
    check(late?.matches(written: replacement.publicationID, read: replacementRead.publicationID) == false
            && late?.matches(written: firstWrite.publicationID, read: replacementRead.publicationID) == false
            && late?.matches(written: replacement.publicationID, read: firstRead.publicationID) == false,
          "delayed extension work cannot confirm a different write or a replaced file")
    let returned = TopShelfSnapshot.writeOutcome(page, inContainer: feedback)
    check(returned.publicationID != firstWrite.publicationID &&
          late?.matches(written: returned.publicationID, read: returned.publicationID) == false,
          "restoring the same titles after a clear never reuses an earlier confirmation")
    var notices = TopShelfSnapshot.ContentNotification()
    check(notices.shouldNotify(after: returned.result), "the restored shelf requests a read")
    notices.prepareForHome(publicationID: returned.publicationID, last: late)
    check(notices.shouldNotify(after: .unchanged) && !notices.shouldNotify(after: .unchanged),
          "leaving for Home retries an unconfirmed update once, without repeated progress notifications")
    for output in [TopShelfSnapshot.ProviderOutput.rows, .spotlight, .empty] {
        notices.prepareForHome(publicationID: returned.publicationID,
                               last: .init(output: output, publicationID: returned.publicationID))
        check(!notices.shouldNotify(after: .unchanged), "a matching read needs no further notification")
    }
    for missed in [nil, legacy, TopShelfSnapshot.ProviderReceipt(output: .noUsableTitles, publicationID: returned.publicationID)] {
        notices.prepareForHome(publicationID: returned.publicationID, last: missed)
        check(!notices.shouldNotify(after: .noContainer) && notices.shouldNotify(after: .unchanged)
              && !notices.shouldNotify(after: .unchanged), "only a usable write consumes a Home retry")
    }
    let shelfFile = TopShelfSnapshot.snapshotFileURL(inContainer: feedback)
    try fm.removeItem(at: shelfFile)
    let missingRead = TopShelfSnapshot.readResult(inContainer: feedback)
    let noFile = TopShelfSnapshot.ProviderOutput.noContent(for: missingRead.status)
    check(noFile == .fileUnavailable && missingRead.publicationID == nil, "a missing cache differs from a privacy clear")
    TopShelfSnapshot.noteProviderOutput(noFile, inContainer: feedback)
    notices.prepareForHome(publicationID: returned.publicationID, last: TopShelfSnapshot.lastProviderReceipt(inContainer: feedback))
    let restored = TopShelfSnapshot.writeOutcome(page, inContainer: feedback)
    check(restored.result == .written && restored.publicationID != returned.publicationID
          && notices.shouldNotify(after: restored.result) && !notices.shouldNotify(after: .unchanged)
          && TopShelfSnapshot.readResult(inContainer: feedback).items == page.items,
          "a fresh eligible publication recreates a purged snapshot and requests one read")
    try Data("{}".utf8).write(to: shelfFile)
    check(TopShelfSnapshot.ProviderOutput.noContent(for: TopShelfSnapshot.readResult(inContainer: feedback).status) == .invalidSnapshot
          && TopShelfSnapshot.ProviderOutput.noContent(for: .empty) == .empty
          && TopShelfSnapshot.ProviderOutput.noContent(for: .ready) == .noUsableTitles,
          "invalid bytes, a deliberately empty shelf and unrenderable titles have distinct receipts")
    check(TopShelfSnapshot.lastProviderReceipt(inContainer: feedback, now: Date().addingTimeInterval(90_000)) == nil &&
          TopShelfSnapshot.lastProviderReceipt(inContainer: feedback, now: Date().addingTimeInterval(-60)) == nil,
          "future and expired publication receipts are ignored")
    for bad in ["x:12345678901234", "r:1234567890123", "r:1234567890123/", "r:123456789012345"] {
        try Data(bad.utf8).write(to: receipt)
        check(TopShelfSnapshot.lastProviderReceipt(inContainer: feedback) == nil, "malformed receipt ignored")
    }
    try! Data(repeating: 0x41, count: 128).write(to: receipt)
    check(TopShelfSnapshot.lastProviderOutput(inContainer: feedback) == nil, "oversized provider response ignored")
    try! fm.removeItem(at: receipt)
    let witness = cache.appendingPathComponent("witness")
    try! Data("empty".utf8).write(to: witness)
    try! fm.createSymbolicLink(at: receipt, withDestinationURL: witness)
    TopShelfSnapshot.noteProviderOutput(.rows, inContainer: feedback)
    check(TopShelfSnapshot.lastProviderOutput(inContainer: feedback) == nil &&
          (try? Data(contentsOf: witness)) == Data("empty".utf8), "no provider feedback through a symlink")

    // Diagnostic outcomes must not change the compatibility reader/writer or valid-empty semantics.
    let diagnosticFile = directory.appendingPathComponent("diagnostic.json")
    check(TopShelfSnapshot.readResult(from: nil).status == .noContainer,
          "an unavailable supplied container is distinguished without a real group lookup")
    check(TopShelfSnapshot.readResult(from: missing).status == .unavailableFile,
          "missing fixture bytes are unavailable, not a valid empty snapshot")
    check(TopShelfSnapshot.readResult(from: directory).status == .invalidFile,
          "directory rejection has a fixed diagnostic status")
    check(TopShelfSnapshot.writeResult(eight, to: diagnosticFile) == .written,
          "a changed successful write is distinguished from unchanged content")
    let ready = TopShelfSnapshot.readResult(from: diagnosticFile)
    check(ready.status == .ready && ready.items == eight,
          "a ready result carries exactly the same bounded rows")
    let diagnosticOriginal = try Data(contentsOf: diagnosticFile)
    check(TopShelfSnapshot.writeResult(eight, to: diagnosticFile) == .unchanged,
          "unchanged is a successful no-op, not a write failure")
    let repeatedWrite = TopShelfSnapshot.write(eight, to: diagnosticFile)
    let afterRepeatedWrite = try Data(contentsOf: diagnosticFile)
    check(!repeatedWrite && afterRepeatedWrite == diagnosticOriginal,
          "the Bool wrapper still returns false and preserves bytes for unchanged content")
    let unencodable = TopShelfSnapshot.Item(id: "fixture", type: "movie", title: "Fixture", poster: nil, progress: .nan)
    check(TopShelfSnapshot.writeResult([unencodable], to: diagnosticFile) == .encodingFailed,
          "encoding rejection has a distinct fixed outcome")
    check(try Data(contentsOf: diagnosticFile) == diagnosticOriginal,
          "encoding rejection preserves the previous file")
    check(TopShelfSnapshot.writeResult(eight, to: directory.appendingPathComponent("absent-parent/diagnostic.json")) == .writeFailed,
          "an atomic-write failure is not mislabeled unchanged")
    check(TopShelfSnapshot.writeResult(eight, to: URL(string: "https://fixture.invalid/diagnostic")!) == .invalidDestination,
          "a non-file destination fails without network I/O")
    try Data("{}".utf8).write(to: diagnosticFile)
    check(TopShelfSnapshot.readResult(from: diagnosticFile).status == .invalidPayload,
          "malformed payload is distinct from valid empty content")
    try foreign.write(to: diagnosticFile)
    check(TopShelfSnapshot.readResult(from: diagnosticFile).status == .unsupportedVersion,
          "a complete foreign version retains its diagnostic and rejection")
    try oversized.write(to: diagnosticFile)
    // Use a never-inspected URL for the metadata branch; the reused URL may cache resource values.
    let diagnosticOversizedFile = directory.appendingPathComponent("diagnostic-oversized.json")
    try oversized.write(to: diagnosticOversizedFile)
    check(TopShelfSnapshot.readResult(from: diagnosticOversizedFile).status == .oversized,
          "metadata-confirmed oversize is distinguished without decoding")
    check(TopShelfSnapshot.writeResult([], to: diagnosticFile) == .written,
          "explicit empty still clears a rejected prior publication")
    let emptyResult = TopShelfSnapshot.readResult(from: diagnosticFile)
    check(emptyResult.status == .empty && emptyResult.items.isEmpty,
          "valid empty is explicitly empty, never invalid or unavailable")
    check(TopShelfSnapshot.writeResult([], to: diagnosticFile) == .unchanged && !TopShelfSnapshot.write([], to: diagnosticFile),
          "repeated explicit empty preserves the original no-change Bool")

    section("Top Shelf refreshes once when a process inherits its snapshot")
    var notification = TopShelfSnapshot.ContentNotification()
    for failure in [TopShelfSnapshot.WriteResult.noContainer, .invalidDestination, .encodingFailed, .writeFailed] {
        check(!notification.shouldNotify(after: failure), "\(failure) does not notify tvOS")
    }
    check(TopShelfSnapshot.writeResult(eight, to: diagnosticFile) == .written, "seed a previous launch's snapshot")
    let retainedBytes = try Data(contentsOf: diagnosticFile)
    let retainedResult = TopShelfSnapshot.writeResult(eight, to: diagnosticFile)
    check(retainedResult == .unchanged, "first publication sees the same valid rows")
    check(notification.shouldNotify(after: retainedResult),
          "a retained current snapshot refreshes the system on first publication")
    check(try Data(contentsOf: diagnosticFile) == retainedBytes, "first refresh preserves the retained bytes")
    check(!notification.shouldNotify(after: TopShelfSnapshot.writeResult(eight, to: diagnosticFile)),
          "unchanged Home refreshes do not wake the extension repeatedly")
    check(notification.shouldNotify(after: TopShelfSnapshot.writeResult([], to: diagnosticFile)),
          "a later clear refreshes the system")
    var coldNotification = TopShelfSnapshot.ContentNotification()
    check(coldNotification.shouldNotify(after: .written), "a fresh successful write refreshes the system")
    check(!coldNotification.shouldNotify(after: .unchanged), "a fresh write consumes the first-publication refresh")
} catch {
    check(false, "disposable snapshot fixture failed: \(error)")
}

section("bounded byte collection handles short reads, errors and the sentinel byte")

let shortBytes = try! encoder.encode(payload)
var shortOffset = 0
var shortRequests: [Int] = []
let shortResult = TopShelfSnapshot.boundedSnapshotData { requested in
    shortRequests.append(requested)
    guard shortOffset < shortBytes.count else { return nil }
    let count = min(3, min(requested, shortBytes.count - shortOffset))
    defer { shortOffset += count }
    return shortBytes.subdata(in: shortOffset..<(shortOffset + count))
}
check(shortResult == shortBytes, "partial chunks are collected through EOF without truncating JSON")
check(shortRequests.allSatisfy { $0 > 0 && $0 <= 16 * 1024 }, "each byte request is positive and at most 16 KiB")
var supplied = 0
var oversizeRequests: [Int] = []
let sentinelResult = TopShelfSnapshot.boundedSnapshotData { requested in
    oversizeRequests.append(requested)
    let beforeSentinel = TopShelfSnapshot.maxSnapshotBytes - supplied
    let count = beforeSentinel > 0 ? min(1_003, min(requested, beforeSentinel)) : 1
    supplied += count
    return Data(repeating: 0x20, count: count)
}
check(sentinelResult == nil && supplied == TopShelfSnapshot.maxSnapshotBytes + 1,
      "an unknown/growing-length source is rejected after exactly ceiling plus one supplied bytes")
check(oversizeRequests.last == 1, "the final request is the single oversize sentinel byte")
enum FixtureReadError: Error { case failed }
var failedCalls = 0
check(TopShelfSnapshot.boundedSnapshotData { _ in
    failedCalls += 1
    if failedCalls == 1 { return Data([0x7b]) }
    throw FixtureReadError.failed
} == nil && failedCalls == 2, "an I/O error after a partial chunk does not decode a partial snapshot")
check(TopShelfSnapshot.boundedSnapshotData { _ in Data() } == nil, "an empty first chunk is EOF rather than a retry loop")
check(TopShelfSnapshot.boundedSnapshotData { requested in Data(repeating: 0, count: requested + 1) } == nil,
      "a reader violating its requested byte budget is rejected")

// MARK: App Group under a re-signing service

section("the shared group follows what the signed copy was granted")

let canonicalGroup = TopShelfSnapshot.canonicalAppGroupID
let signerGroup = "group.example.signed.2"
let unrelatedGroup = "group.example.signed.1"
let team = "ABCDE12345"
let teamCopy = canonicalGroup + "." + team
// A signing service's numbered pool, in the order one Apple TV reported it. Synthetic identifiers only.
let signerPool = (1...5).map { "group.0123456789abcdef.\($0)" }
let signerPoolDeviceOrder = [signerPool[2], signerPool[3], signerPool[4], signerPool[1], signerPool[0]]
check(TopShelfSnapshot.selectAppGroup(recordedGroups: [], profileGroups: [signerGroup, canonicalGroup]) { _ in true } == canonicalGroup,
      "the explicitly listed canonical group wins")
check(TopShelfSnapshot.selectAppGroup(recordedGroups: [], profileGroups: [signerGroup]) { $0 == signerGroup } == signerGroup,
      "one rewritten group is used when the process can access it")
check(TopShelfSnapshot.selectAppGroup(recordedGroups: ["group.*", "group.", "com.example.notagroup"],
                                     profileGroups: []) { _ in true } == canonicalGroup,
      "missing usable hints permit the canonical group only")
check(TopShelfSnapshot.selectAppGroup(recordedGroups: [signerGroup], profileGroups: [unrelatedGroup]) { _ in true } == nil,
      "disjoint signing hints cannot admit either group")
check(TopShelfSnapshot.selectAppGroup(recordedGroups: [signerGroup], profileGroups: [unrelatedGroup, signerGroup]) { _ in true } == signerGroup,
      "a single group supported by both hints wins over the wider profile")
check(TopShelfSnapshot.selectAppGroup(recordedGroups: [], profileGroups: [unrelatedGroup, signerGroup]) { _ in true } == unrelatedGroup,
      "several signer groups settle on the first one by byte order, not on none")
check(TopShelfSnapshot.selectAppGroup(recordedGroups: [signerGroup, teamCopy], profileGroups: [teamCopy, signerGroup],
                                     teamIdentifiers: [team]) { _ in true } == teamCopy,
      "an explicitly verified VortX-specific group wins over a generic group")
var probedGroups: [String] = []
let unavailable = TopShelfSnapshot.selectAppGroup(recordedGroups: [], profileGroups: [signerGroup, canonicalGroup]) { group in
    probedGroups.append(group)
    return group == signerGroup
}
check(unavailable == nil && probedGroups == [canonicalGroup],
      "a denied shared choice does not probe a different group")
check(TopShelfSnapshot.selectAppGroup(recordedGroups: [canonicalGroup], profileGroups: [canonicalGroup],
                                     signedGroups: [signerGroup]) { $0 == signerGroup } == signerGroup,
      "a signed extension entitlement overrides asymmetric canonical metadata")
check(TopShelfSnapshot.selectAppGroup(recordedGroups: [canonicalGroup], profileGroups: [canonicalGroup],
                                     signedGroups: []) { _ in true } == nil,
      "an explicit signed empty set never falls back to canonical metadata")
check(TopShelfSnapshot.signedAppGroups(executable: nil) == .absent,
      "an absent executable preserves the existing metadata route")

section("a signer's pool of several groups gives the app and the extension the same one")

// Both processes read this set from the one extension bundle, so the choice must depend on the set alone:
// never on the order a signer listed it in, and never on which container a process tries first.
let poolOrders: [[String]] = [signerPool, signerPoolDeviceOrder, signerPool.reversed(),
                              [signerPool[4], signerPool[0], signerPool[3], signerPool[1], signerPool[2]]]
for order in poolOrders {
    var probes: [String] = []
    let pick = TopShelfSnapshot.selectAppGroup(recordedGroups: [], profileGroups: [], signedGroups: order) { group in
        probes.append(group)
        return true
    }
    check(pick == signerPool[0] && probes == [signerPool[0]],
          "five signed pool groups in any order select the same first group with one access check")
}
check(TopShelfSnapshot.selectAppGroup(recordedGroups: [], profileGroups: signerPoolDeviceOrder) { _ in true } == signerPool[0],
      "a pool known only from the provisioning profile selects the same group")
check(TopShelfSnapshot.selectAppGroup(recordedGroups: signerPoolDeviceOrder, profileGroups: signerPool.reversed()) { _ in true } == signerPool[0],
      "a pool recorded in the bundle and listed in the profile selects the same group")
check(TopShelfSnapshot.selectAppGroup(recordedGroups: [], profileGroups: [],
                                     signedGroups: [signerPool[2], signerPool[1]]) { _ in true } == signerPool[1],
      "an extension granted part of the pool settles on the first of its own groups")
check(TopShelfSnapshot.selectAppGroup(recordedGroups: [], profileGroups: [],
                                     signedGroups: ["group.0123456789abcdef.10", signerPool[1], signerPool[0]]) { _ in true } == signerPool[0],
      "a pool that grows past nine keeps the same first group")
// The order is by UTF-8 bytes and nothing softer. A numeric, case-folded or locale-aware comparison ranks
// some distinct names as equal, and a tie hands the pick to `Set` iteration order, which is seeded per
// process: the app and the extension would then disagree. Many pairs, so a tie cannot pass by luck.
let poolPrefix = "group.0123456789abcdef."
func firstOfPair(_ a: String, _ b: String) -> String? {
    TopShelfSnapshot.selectAppGroup(recordedGroups: [], profileGroups: [],
                                    signedGroups: [poolPrefix + a, poolPrefix + b]) { _ in true }
        .map { String($0.dropFirst(poolPrefix.count)) }
}
check(firstOfPair("10", "9") == "10" && firstOfPair("9", "10") == "10" && firstOfPair("2", "10") == "10",
      "byte order is not numeric order: ten sorts before nine and before two")
check("abcdefghijklmnopqrstuvwxyz".allSatisfy { letter in
          firstOfPair(String(letter), letter.uppercased()) == letter.uppercased()
              && firstOfPair(letter.uppercased(), String(letter)) == letter.uppercased()
      }, "names that differ only in case are never a tie: the upper-case byte sorts first")
check((1...9).allSatisfy { firstOfPair("0\($0)", "\($0)") == "0\($0)" && firstOfPair("\($0)", "0\($0)") == "0\($0)" },
      "a leading zero makes a different name, and it sorts first")
check(firstOfPair("1.x", "1") == "1" && firstOfPair("1", "1.x") == "1",
      "a name that is a prefix of another sorts before it")
var deniedPoolProbes: [String] = []
let deniedPool = TopShelfSnapshot.selectAppGroup(recordedGroups: [], profileGroups: [], signedGroups: signerPoolDeviceOrder) { group in
    deniedPoolProbes.append(group)
    return group != signerPool[0]
}
check(deniedPool == nil && deniedPoolProbes == [signerPool[0]],
      "a process that cannot open the shared choice never moves to another pool group")
check(TopShelfSnapshot.selectAppGroup(recordedGroups: [], profileGroups: [],
                                     signedGroups: signerPoolDeviceOrder + [canonicalGroup]) { _ in true } == canonicalGroup,
      "the canonical group still wins over a pool")
check(TopShelfSnapshot.selectAppGroup(recordedGroups: [teamCopy], profileGroups: [],
                                     signedGroups: signerPoolDeviceOrder + [teamCopy], teamIdentifiers: [team]) { _ in true } == teamCopy,
      "a verified VortX-specific group still wins over a pool")
let laterTeam = "ZYXWV98765"
let laterTeamCopy = canonicalGroup + "." + laterTeam
check(TopShelfSnapshot.selectAppGroup(recordedGroups: [laterTeamCopy, teamCopy], profileGroups: [],
                                     signedGroups: [laterTeamCopy] + signerPool + [teamCopy],
                                     teamIdentifiers: [laterTeam, team]) { _ in true } == teamCopy,
      "two verified VortX-specific groups settle on the first by byte order")
check(!TopShelfSnapshot.isDedicatedSignerGroup(signerPool[0], recordedGroups: signerPool,
                                              teamIdentifiers: ["0123456789abcdef", "1", team]),
      "the pool group that is chosen stays a shared signer group, so private rows are still withheld")
check(TopShelfSnapshot.appGroupCandidates(recordedGroups: [], profileGroups: [],
                                         signedGroups: signerPoolDeviceOrder + ["group.*", "group.", "notagroup"]).count == 5,
      "only usable group names are counted as candidates")
check(TopShelfSnapshot.appGroupCandidates(recordedGroups: [], profileGroups: [], signedGroups: []).isEmpty
      && TopShelfSnapshot.appGroupCandidates(recordedGroups: [], profileGroups: [], signedGroups: nil) == [canonicalGroup],
      "an explicit empty grant has no candidate while missing hints leave only the canonical group")

section("the snapshot lives in the group's cache folder, the one place an Apple TV is known to let a group write")

do {
    let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let container = base.appendingPathComponent("vortx-top-shelf-container-\(UUID().uuidString)", isDirectory: true)
    let caches = container.appendingPathComponent("Library", isDirectory: true).appendingPathComponent("Caches", isDirectory: true)
    try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
    let bare = base.appendingPathComponent("vortx-top-shelf-bare-\(UUID().uuidString)", isDirectory: true)
    let sealed = base.appendingPathComponent("vortx-top-shelf-sealed-\(UUID().uuidString)", isDirectory: true)
    let returning = base.appendingPathComponent("vortx-top-shelf-returning-\(UUID().uuidString)", isDirectory: true)
    let blocked = base.appendingPathComponent("vortx-top-shelf-blocked-\(UUID().uuidString)", isDirectory: true)
    defer {
        for directory in [container, bare, sealed, returning, blocked] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
    }
    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    let snapshotFile = caches.appendingPathComponent("top-shelf.json", isDirectory: false)
    check(TopShelfSnapshot.snapshotFileURL(inContainer: container).standardizedFileURL.path == snapshotFile.standardizedFileURL.path,
          "the snapshot file is Library/Caches/top-shelf.json inside the group container")
    check(TopShelfSnapshot.artworkDirectoryURL(inContainer: container).standardizedFileURL.path
            == caches.appendingPathComponent("top-shelf-artwork", isDirectory: true).standardizedFileURL.path,
          "managed artwork sits beside the snapshot, where the reader looks for it")

    // What an earlier build could have left at the container root, plus a file that is not ours.
    let earlierFile = container.appendingPathComponent("top-shelf.json", isDirectory: false)
    let earlierArtwork = container.appendingPathComponent("top-shelf-artwork", isDirectory: true)
    let bystander = container.appendingPathComponent("another-app.plist", isDirectory: false)
    try Data("{}".utf8).write(to: earlierFile)
    try FileManager.default.createDirectory(at: earlierArtwork, withIntermediateDirectories: false)
    try Data([1]).write(to: earlierArtwork.appendingPathComponent("poster.jpg"))
    try Data([2]).write(to: bystander)

    let first = [TopShelfSnapshot.Item(id: "tmdb:1", type: "movie", title: "First", poster: nil, progress: 0.25)]
    check(TopShelfSnapshot.writeResult(first, inContainer: container) == .written && exists(snapshotFile),
          "a publication lands in the cache folder")
    check(!exists(earlierFile) && !exists(earlierArtwork),
          "the first publication removes an earlier build's copy from the container root")
    check(exists(bystander), "nothing else in a container other apps can share is touched")
    let firstRead = TopShelfSnapshot.readResult(inContainer: container)
    check(firstRead.status == .ready && firstRead.items == first, "the reader finds the rows in the same cache folder")
    check(TopShelfSnapshot.writeResult(first, inContainer: container) == .unchanged, "the same rows are not rewritten")

    // A container whose root refuses new files, as the app's own container does on Apple TV hardware.
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: container.path)
    let second = first + [TopShelfSnapshot.Item(id: "tmdb:2", type: "series", title: "Second", poster: nil, progress: 0.5)]
    check(TopShelfSnapshot.writeResult(second, inContainer: container) == .written
            && TopShelfSnapshot.readResult(inContainer: container).items == second,
          "a container root that refuses new files does not stop a publication")
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: container.path)

    // Managed artwork goes through the same container seam as the snapshot, so the app's writer and the
    // extension's reader cannot drift to different folders.
    let managedArtwork = caches.appendingPathComponent("top-shelf-artwork", isDirectory: true)
    let warmed = TopShelfSnapshot.storeArtwork(Data([0xff, 0xd8, 0xff]), for: traktArtworkSource, inContainer: container)
    check(warmed.map { $0.standardizedFileURL.path.hasPrefix(managedArtwork.standardizedFileURL.path + "/") && exists($0) } == true,
          "a warmed poster is stored in the cache folder's managed artwork directory")
    check(TopShelfSnapshot.storeArtwork(Data(), for: traktArtworkSource, inContainer: container) == nil,
          "an empty image response stores nothing")
    if let warmed {
        let policy = TopShelfSnapshot.PrivatePublicationPolicy.self
        let rootPoster = container.appendingPathComponent("top-shelf-artwork/poster.jpg", isDirectory: false).absoluteString
        let artRows = [
            TopShelfSnapshot.Item(id: "tmdb:3", type: "movie", title: "Warmed", poster: warmed.absoluteString, progress: 0.1),
            TopShelfSnapshot.Item(id: "tmdb:4", type: "movie", title: "Root", poster: rootPoster, progress: 0.2),
            TopShelfSnapshot.Item(id: "tmdb:5", type: "series", title: "Pending", poster: nil, progress: 0.3),
        ]
        check(TopShelfSnapshot.writeResult(artRows, inContainer: container) == .written
                && TopShelfSnapshot.readResult(inContainer: container).items.map(\.poster) == [warmed.absoluteString, nil, nil],
              "the reader accepts a poster the writer stored and refuses one in the earlier root folder")

        // The cache folder is purgeable and the app can outlive a purge. The posters a process remembers are
        // republished on a progress-only refresh only while their files are still there.
        let remembered = [artRows[0], artRows[2],
                          TopShelfSnapshot.Item(id: "tmdb:6", type: "movie", title: "Remote", poster: "https://fixture.invalid/p.jpg", progress: 0)]
        var probedPosters: [URL] = []
        check(policy.retainsManagedArtwork(previouslyPublished: remembered) { probedPosters.append($0); return true }
                && probedPosters.map(\.path) == [warmed.path],
              "only managed file posters are looked up; pending and remote rows never touch the disk")
        check(policy.retainsManagedArtwork(previouslyPublished: remembered),
              "posters that are still on disk are kept across a progress-only refresh")
        try FileManager.default.removeItem(at: caches)
        check(!policy.retainsManagedArtwork(previouslyPublished: remembered),
              "after the cache folder is emptied a remembered poster is not republished, so the caller warms again")
        check(policy.retainsManagedArtwork(previouslyPublished: [artRows[2]]),
              "rows still waiting for artwork do not restart the warm pass")
        check(TopShelfSnapshot.readResult(inContainer: container).status == .unavailableFile,
              "an emptied cache folder reads as no content")
        check(TopShelfSnapshot.writeResult(second, inContainer: container) == .written
                && TopShelfSnapshot.readResult(inContainer: container).items == second,
              "the next publication recreates the cache folder")
        let rewarmed = TopShelfSnapshot.storeArtwork(Data([0xff, 0xd8, 0xff]), for: traktArtworkSource, inContainer: container)
        check(rewarmed == warmed && exists(warmed), "the next warm pass stores the poster at the same managed path")
        TopShelfSnapshot.clearArtworkCache(inContainer: container)
        check(!exists(managedArtwork) && exists(snapshotFile) && exists(bystander),
              "clearing artwork removes the managed directory and nothing else")
    }

    try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: false)
    check(TopShelfSnapshot.writeResult(first, inContainer: bare) == .written
            && exists(TopShelfSnapshot.snapshotFileURL(inContainer: bare)),
          "a container without a cache folder yet gets one")
    check(TopShelfSnapshot.readResult(inContainer: base.appendingPathComponent("vortx-top-shelf-absent-\(UUID().uuidString)", isDirectory: true)).status
            == .unavailableFile,
          "a container with no publication reads as no content")

    // Rows an earlier build left at the root must go on the next publication whatever its outcome. After a
    // downgrade and a second update the cache folder already holds the empty shelf, so the clear changes nothing.
    func leaveEarlierCopy(in container: URL) throws -> (file: URL, artwork: URL) {
        let file = container.appendingPathComponent("top-shelf.json", isDirectory: false)
        let artwork = container.appendingPathComponent("top-shelf-artwork", isDirectory: true)
        guard TopShelfSnapshot.writeResult(first, to: file) == .written else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: artwork, withIntermediateDirectories: false)
        try Data([1]).write(to: artwork.appendingPathComponent("poster.jpg"))
        return (file, artwork)
    }
    try FileManager.default.createDirectory(at: returning, withIntermediateDirectories: false)
    let rootOnly = try leaveEarlierCopy(in: returning)
    check(TopShelfSnapshot.readResult(inContainer: returning).status == .unavailableFile,
          "the reader never falls back to an earlier build's root copy, so the update costs one launch")
    check(TopShelfSnapshot.writeResult([], inContainer: returning) == .written && !exists(rootOnly.file),
          "this build's first clear removes the earlier rows")
    let returned = try leaveEarlierCopy(in: returning)
    check(TopShelfSnapshot.read(from: returned.file) == first, "an earlier build installed again publishes at the root")
    check(TopShelfSnapshot.writeResult([], inContainer: returning) == .unchanged,
          "the empty shelf this build already published is not rewritten")
    check(!exists(returned.file) && !exists(returned.artwork),
          "an unchanged clear still removes the rows and artwork an earlier build left at the root")

    try FileManager.default.createDirectory(at: blocked.appendingPathComponent("Library", isDirectory: true),
                                            withIntermediateDirectories: true)
    try Data([0]).write(to: blocked.appendingPathComponent("Library/Caches", isDirectory: false))
    let stranded = try leaveEarlierCopy(in: blocked)
    check(TopShelfSnapshot.writeResult([], inContainer: blocked) == .writeFailed,
          "a cache folder that cannot be created reports the failed clear")
    check(!exists(stranded.file) && !exists(stranded.artwork),
          "a clear that fails in the cache folder still removes the earlier rows from the root")

    try FileManager.default.createDirectory(at: sealed, withIntermediateDirectories: false)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: sealed.path)
    if getuid() != 0 {
        check(TopShelfSnapshot.writeResult(first, inContainer: sealed) == .writeFailed,
              "a container that cannot be written at all reports the failure instead of trapping")
    }
} catch {
    check(false, "prepare the disposable group container fixtures")
}

section("the provider's signed executable is read within Mach-O and SuperBlob bounds")

do {
    let fixtureRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        .appendingPathComponent("top-shelf-signature-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: fixtureRoot) }
    func le32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
    func be32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }
    func entitlement(_ magic: UInt32, _ payload: Data) -> Data {
        be32(magic) + be32(UInt32(8 + payload.count)) + payload
    }
    func signedFixture(_ entries: [(UInt32, Data)]?, signatureOffset: UInt32 = 48,
                       slotOffsets: [Int: UInt32] = [:]) throws -> URL {
        let url = fixtureRoot.appendingPathComponent(UUID().uuidString)
        var header = le32(0xfeedfacf) + le32(0x0100000c) + le32(0) + le32(2)
        guard let entries else {
            header += le32(1) + le32(8) + le32(0) + le32(0)
            header += le32(0x2a) + le32(8)
            try header.write(to: url)
            return url
        }
        let indexEnd = 12 + entries.count * 8
        var index = Data()
        var body = Data()
        for (ordinal, entry) in entries.enumerated() {
            let offset = slotOffsets[ordinal] ?? UInt32(indexEnd + body.count)
            index += be32(entry.0) + be32(offset)
            body += entry.1
        }
        let signature = be32(0xfade0cc0) + be32(UInt32(indexEnd + body.count)) + be32(UInt32(entries.count)) + index + body
        header += le32(1) + le32(16) + le32(0) + le32(0)
        header += le32(0x1d) + le32(16) + le32(signatureOffset) + le32(UInt32(signature.count))
        try (header + signature).write(to: url)
        return url
    }
    let xml = try PropertyListSerialization.data(fromPropertyList: [
        "com.apple.security.application-groups": [signerGroup]
    ], format: .xml, options: 0)
    let empty = try PropertyListSerialization.data(fromPropertyList: [String: Any](), format: .xml, options: 0)
    let signedGroup = (UInt32(5), entitlement(0xfade7171, xml))
    let signedEmpty = (UInt32(5), entitlement(0xfade7171, empty))
    let der = (UInt32(7), entitlement(0xfade7172, Data([0x30, 0])))
    let badDER = (UInt32(7), entitlement(0xfade7171, Data([0x30, 0])))
    let unknownBadLength = (UInt32(0), be32(0xfade0c02) + be32(999))
    let unknown = (UInt32(0), entitlement(0xfade0c02, Data()))
    let xmlExecutable = try signedFixture([signedGroup])
    let universal = fixtureRoot.appendingPathComponent("universal")
    try (be32(0xcafebabe) + Data(repeating: 0, count: 28)).write(to: universal)
    let cases: [(URL, TopShelfSnapshot.SignedAppGroupState, String)] = try [
        (signedFixture(nil), .absent, "a real unsigned Mach-O without LC_CODE_SIGNATURE preserves metadata fallback"),
        (signedFixture([]), .absent, "a signature without entitlement slots preserves metadata fallback"),
        (xmlExecutable, .xml([signerGroup]), "bounded XML yields only its signed group"),
        (signedFixture([signedGroup, der]), .xml([signerGroup]), "a DER slot can coexist with the XML claim"),
        (signedFixture([signedEmpty]), .emptyXML, "a signed XML dictionary without groups blocks metadata fallback"),
        (signedFixture([der]), .derUnsupported, "DER-only signed entitlements are distinguished"),
        (signedFixture([signedGroup, badDER]), .malformed, "bad DER slot structure does not hide behind XML"),
        (signedFixture([signedGroup, signedGroup]), .malformed, "duplicate XML entitlement slots are refused"),
        (signedFixture([signedGroup, der, der]), .malformed, "duplicate DER entitlement slots are refused"),
        (signedFixture([signedGroup], signatureOffset: 9_999_999), .malformed, "out-of-range signature offset is refused"),
        (signedFixture([signedGroup], signatureOffset: 32), .malformed, "signature cannot start inside load commands"),
        (signedFixture([signedGroup], slotOffsets: [0: 12]), .malformed, "a slot cannot start inside the index"),
        (signedFixture([unknownBadLength]), .malformed, "an unknown slot may not extend beyond the signature"),
        (signedFixture([unknown, signedGroup], slotOffsets: [0: 36]), .malformed, "different slots may not alias one blob"),
        (universal, .layoutUnsupported, "universal layout is left uninspected")
    ]
    for (url, expected, description) in cases {
        check(TopShelfSnapshot.signedAppGroups(executable: url) == expected, description)
    }

    let host = fixtureRoot.appendingPathComponent("VortX.app", isDirectory: true)
    let provider = host.appendingPathComponent("Contents/PlugIns/VortXTopShelf.appex", isDirectory: true)
    let providerExecutables = provider.appendingPathComponent("Contents/MacOS", isDirectory: true)
    try FileManager.default.createDirectory(at: providerExecutables, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: xmlExecutable, to: providerExecutables.appendingPathComponent("Provider"))
    let hostInfo = try PropertyListSerialization.data(fromPropertyList: [
        "CFBundleIdentifier": "test.vortx.signing-host", "CFBundlePackageType": "APPL"
    ], format: .xml, options: 0)
    let providerInfo = try PropertyListSerialization.data(fromPropertyList: [
        "CFBundleIdentifier": "test.vortx.signing-host.topshelf", "CFBundlePackageType": "XPC!",
        "CFBundleExecutable": "Provider", "ALTAppGroups": [canonicalGroup],
        "NSExtension": ["NSExtensionPointIdentifier": "com.apple.tv-top-shelf"]
    ] as [String: Any], format: .xml, options: 0)
    try hostInfo.write(to: host.appendingPathComponent("Contents/Info.plist"))
    try providerInfo.write(to: provider.appendingPathComponent("Contents/Info.plist"))
    if let hostBundle = Bundle(url: host), let providerBundle = Bundle(url: provider) {
        check(TopShelfSnapshot.resolveAppGroupID(bundle: hostBundle) { $0 == signerGroup } == signerGroup,
              "the host routes to the actual provider claim over the canonical metadata")
        check(TopShelfSnapshot.resolveAppGroupID(bundle: providerBundle) { $0 == signerGroup } == signerGroup,
              "the provider independently routes to the same signed claim")
        check(TopShelfSnapshot.resolveAppGroupID(bundle: hostBundle) { $0 == canonicalGroup } == nil,
              "host denial of the signed claim cannot fall back to its canonical container")
    } else {
        check(false, "open the signed-route fixture bundles")
    }

    func signedBundles(_ name: String, groups: [String], hostGroups: [String]? = nil) throws -> (host: Bundle, provider: Bundle)? {
        let groupsXML = try PropertyListSerialization.data(fromPropertyList: [
            "com.apple.security.application-groups": groups
        ], format: .xml, options: 0)
        let executable = try signedFixture([(UInt32(5), entitlement(0xfade7171, groupsXML)), der])
        let signedHost = fixtureRoot.appendingPathComponent("\(name)/VortX.app", isDirectory: true)
        let signedProvider = signedHost.appendingPathComponent("Contents/PlugIns/VortXTopShelf.appex", isDirectory: true)
        let executables = signedProvider.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: executables, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: executable, to: executables.appendingPathComponent("Provider"))
        let hostPlist = signedHost.appendingPathComponent("Contents/Info.plist")
        if let hostGroups {
            let hostXML = try PropertyListSerialization.data(fromPropertyList: [
                "com.apple.security.application-groups": hostGroups
            ], format: .xml, options: 0)
            let main = try signedFixture([(UInt32(5), entitlement(0xfade7171, hostXML)), der])
            let appBin = signedHost.appendingPathComponent("Contents/MacOS", isDirectory: true)
            try FileManager.default.createDirectory(at: appBin, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: main, to: appBin.appendingPathComponent("Host"))
            let props = ["CFBundleIdentifier": "test.vortx.signing-host", "CFBundlePackageType": "APPL",
                         "CFBundleExecutable": "Host"]
            try PropertyListSerialization.data(fromPropertyList: props, format: .xml, options: 0).write(to: hostPlist)
        } else {
            try hostInfo.write(to: hostPlist)
        }
        try providerInfo.write(to: signedProvider.appendingPathComponent("Contents/Info.plist"))
        guard let hostBundle = Bundle(url: signedHost), let providerBundle = Bundle(url: signedProvider) else { return nil }
        return (hostBundle, providerBundle)
    }
    if let (hostBundle, providerBundle) = try signedBundles("Pool", groups: signerPoolDeviceOrder) {
        check(TopShelfSnapshot.resolveAppGroupID(bundle: hostBundle) { signerPool.contains($0) } == signerPool[0],
              "an app whose extension was signed with a pool of five publishes to the pool's first group")
        check(TopShelfSnapshot.resolveAppGroupID(bundle: providerBundle) { signerPool.contains($0) } == signerPool[0],
              "the extension signed with that pool reads from the same first group")
        check(TopShelfSnapshot.resolveAppGroupID(bundle: hostBundle) { $0 != signerPool[0] } == nil,
              "an app that was not granted the extension's first pool group publishes nowhere")
        // The count each process logs comes from the same resolution, so it is checked through the bundle too.
        check(TopShelfSnapshot.resolveAppGroupCandidateCount(bundle: hostBundle) { _ in true } == 5
                && TopShelfSnapshot.resolveAppGroupCandidateCount(bundle: providerBundle) { _ in true } == 5,
              "the app and the extension both report the five groups the extension was signed with")
        check(TopShelfSnapshot.resolveAppGroupCandidateCount(bundle: hostBundle) { _ in false } == 5,
              "a denied pick still reports how many groups were offered")
    } else {
        check(false, "open the pool fixture bundles")
    }
    if let pair = try signedBundles("Shared", groups: signerPoolDeviceOrder,
                                    hostGroups: [signerPool[3], signerPool[2], unrelatedGroup]) {
        for bundle in [pair.host, pair.provider] {
            var checked = [String]()
            let selected = TopShelfSnapshot.resolveAppGroupID(bundle: bundle) {
                checked.append($0)
                return [signerPool[3], signerPool[2]].contains($0)
            }
            check(selected == signerPool[2] && checked == [signerPool[2]],
                  "both processes check only the first shared grant when their signed pools differ")
            check(TopShelfSnapshot.resolveAppGroupCandidateCount(bundle: bundle) { _ in true } == 2,
                  "diagnostics count only candidates common to both signed components")
            check(TopShelfSnapshot.resolveAppGroupID(bundle: bundle) { $0 == signerPool[3] } == nil,
                  "a denied shared pick never moves just one process to another group")
        }
    } else { check(false, "the partly overlapping fixture must load") }
    for (variant, grants) in [("Disjoint", [unrelatedGroup]), ("EmptyHost", [])] {
        if let pair = try signedBundles(variant, groups: [signerGroup], hostGroups: grants) {
            for bundle in [pair.host, pair.provider] {
                var probed = false
                let selected = TopShelfSnapshot.resolveAppGroupID(bundle: bundle) { _ in probed = true; return true }
                check(selected == nil && !probed, "no container probes when the signed app cannot share the provider grant")
            }
        } else { check(false, "the non-sharing fixture must load") }
    }
    if let (hostBundle, providerBundle) = try signedBundles("Ten", groups: (1...10).reversed().map { poolPrefix + "\($0)" }) {
        check(TopShelfSnapshot.resolveAppGroupCandidateCount(bundle: hostBundle) { _ in true } == 9
                && TopShelfSnapshot.resolveAppGroupCandidateCount(bundle: providerBundle) { _ in true } == 9,
              "ten signed groups are reported as nine, the cap on the diagnostic count")
        check(TopShelfSnapshot.resolveAppGroupID(bundle: hostBundle) { _ in true } == signerPool[0],
              "the cap is on the report only: all ten groups still take part in the choice")
    } else {
        check(false, "open the ten-group fixture bundles")
    }
} catch {
    check(false, "write and read the disposable Mach-O signature fixtures")
}

section("the app and provider use the same exact embedded extension")

do {
    let fixture = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        .appendingPathComponent("top-shelf-bundle-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: fixture) }
    let host = fixture.appendingPathComponent("VortX.app", isDirectory: true)
    let plugins = host.appendingPathComponent("Contents/PlugIns", isDirectory: true)
    let provider = plugins.appendingPathComponent("VortXTopShelf.appex", isDirectory: true)
    let other = plugins.appendingPathComponent("Other.appex", isDirectory: true)
    func writeBundle(_ url: URL, id: String, groups: [String], provider: Bool) throws {
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info: [String: Any] = [
            "CFBundleIdentifier": id, "CFBundlePackageType": provider ? "XPC!" : "APPL",
            "ALTAppGroups": groups
        ]
        if provider { info["NSExtension"] = ["NSExtensionPointIdentifier": "com.apple.tv-top-shelf"] }
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
    }
    // A signer may leave the extension's profile out but keep the shared grant on the app.
    func profilePair(_ name: String, app: [String], nested: [String],
                     appHints: [String] = [], nestedHints: [String] = [],
                     appTeam: String = "", nestedTeam: String = "") throws -> [Bundle] {
        let home = fixture.appendingPathComponent(name + "/Player.app", isDirectory: true)
        let shelf = home.appendingPathComponent("Contents/PlugIns/VortXTopShelf.appex", isDirectory: true)
        try writeBundle(home, id: "test." + name, groups: appHints, provider: false)
        try writeBundle(shelf, id: "test." + name + ".topshelf", groups: nestedHints, provider: true)
        for (component, groups, signingTeam) in [(home, app, appTeam), (shelf, nested, nestedTeam)] where !groups.isEmpty {
            let resources = component.appendingPathComponent("Contents/Resources", isDirectory: true)
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            var profile: [String: Any] = ["Entitlements": ["com.apple.security.application-groups": groups]]
            if !signingTeam.isEmpty { profile["TeamIdentifier"] = [signingTeam] }
            let bytes = try PropertyListSerialization.data(fromPropertyList: profile, format: .xml, options: 0)
            try bytes.write(to: resources.appendingPathComponent("embedded.mobileprovision"))
        }
        return try [home, shelf].map {
            guard let bundle = Bundle(url: $0) else { throw CocoaError(.fileReadCorruptFile) }
            return bundle
        }
    }
    let choices = ["group.001.public", teamCopy]
    for nested in [[String](), choices] {
        let name = nested.isEmpty ? "HostProfile" : "HostAndProvider"
        for side in try profilePair(name, app: choices, nested: nested, appHints: choices, appTeam: team) {
            check(TopShelfSnapshot.resolveAppGroupID(bundle: side) { _ in true } == teamCopy,
                  "provider and app prefer a dedicated copy verified by the containing app")
            check(TopShelfSnapshot.resolveAppGroupID(bundle: side) { $0 != teamCopy } == nil,
                  "a denied dedicated group must not send the provider to a generic one")
        }
    }
    for side in try profilePair("NestedProof", app: choices, nested: choices, nestedHints: choices, nestedTeam: team) {
        check(TopShelfSnapshot.resolveAppGroupID(bundle: side) { _ in true } == teamCopy,
              "provider and app also honour a dedicated copy verified by the provider")
    }
    for side in try profilePair("SplitTeam", app: choices, nested: choices, appHints: choices, nestedTeam: team) {
        check(TopShelfSnapshot.resolveAppGroupID(bundle: side) { _ in true } == choices[0],
              "metadata from one component cannot be paired with the other component's team")
    }
    for side in try profilePair("OneProfile", app: [signerGroup], nested: []) {
        check(TopShelfSnapshot.resolveAppGroupID(bundle: side) { $0 == signerGroup } == signerGroup,
              "a missing provider hint can use the containing app's group after a local access check")
        check(TopShelfSnapshot.resolveAppGroupID(bundle: side) { _ in false } == nil,
              "a profile never substitutes for the system container check")
    }
    for side in try profilePair("SharedProfile", app: [signerPool[1]], nested: signerPool) {
        check(TopShelfSnapshot.resolveAppGroupID(bundle: side) { _ in true } == signerPool[1],
              "profile pools with unique common membership agree in both processes")
    }
    for side in try profilePair("DifferentProfile", app: [unrelatedGroup], nested: [signerGroup]) {
        check(TopShelfSnapshot.resolveAppGroupID(bundle: side) { _ in true } == nil,
              "disjoint profiles cannot fall back to either private group")
    }
    try writeBundle(host, id: "test.vortx.host", groups: [unrelatedGroup, signerGroup], provider: false)
    try writeBundle(provider, id: "test.vortx.host.topshelf", groups: [signerGroup], provider: true)
    try writeBundle(other, id: "test.vortx.host.other", groups: [unrelatedGroup], provider: true)
    if let hostBundle = Bundle(url: host), let providerBundle = Bundle(url: provider), let otherBundle = Bundle(url: other) {
        check(TopShelfSnapshot.resolveAppGroupID(bundle: hostBundle) { [unrelatedGroup, signerGroup].contains($0) } == signerGroup,
              "a host with two grants selects the exact provider's group")
        check(TopShelfSnapshot.resolveAppGroupID(bundle: providerBundle) { $0 == signerGroup } == signerGroup,
              "the provider selects the same group from its own bundle")
        check(TopShelfSnapshot.resolveAppGroupID(bundle: hostBundle) { $0 == unrelatedGroup } == nil,
              "a host that lacks the selected grant cannot publish in another container")
        check(TopShelfSnapshot.resolveAppGroupID(bundle: otherBundle) { _ in true } == nil,
              "a differently named extension does not supply a group")
        check(TopShelfSnapshot.resolveAppGroupCandidateCount(bundle: hostBundle) { _ in true } == 1,
              "the reported count is the extension's one group, not the host's two")
        check(TopShelfSnapshot.resolveAppGroupCandidateCount(bundle: otherBundle) { _ in true } == 0,
              "a differently named extension reports no candidate")
        let lite = fixture.appendingPathComponent("VortXLite.app", isDirectory: true)
        try writeBundle(lite, id: "test.vortx.lite", groups: [canonicalGroup], provider: false)
        check(Bundle(url: lite).map { TopShelfSnapshot.resolveAppGroupID(bundle: $0) { _ in true } == nil } == true,
              "a bundle without the exact embedded provider has no Top Shelf group")
    } else {
        check(false, "fixture bundles open")
    }
} catch {
    check(false, "write disposable fixture bundles")
}

section("only a group no other app shares carries Trakt and SIMKL rows")

func dedicated(_ id: String, recorded: [String]? = nil, teams: [String] = [team]) -> Bool {
    TopShelfSnapshot.isDedicatedSignerGroup(id, recordedGroups: recorded ?? [id], teamIdentifiers: teams)
}
check(dedicated(teamCopy), "an AltStore or SideStore copy of VortX's group under this copy's team is VortX's")
check(!dedicated(teamCopy, recorded: []), "a copy the signer did not record for this bundle is not trusted")
check(!dedicated(teamCopy, teams: ["ZZZZZ99999"]), "a copy named for another team is not this copy's group")
check(!dedicated(teamCopy, teams: []), "no provisioned team leaves the group shared")
check(!dedicated(signerGroup), "a signing service's generic group can be shared, so it is not dedicated")
check(!dedicated(canonicalGroup + "."), "an empty team suffix is not a copy of the group")
check(!dedicated(canonicalGroup + ".team.extra", teams: ["team.extra"]), "a longer name under VortX's group is not a signer copy")
check(!dedicated(canonicalGroup + ".abcde12345", teams: ["abcde12345"]), "a team identifier is upper-case ASCII")
check(!dedicated(canonicalGroup + ".ＡＢＣ123", teams: ["ＡＢＣ123"]), "non-ASCII letters are not a team identifier")
check(!dedicated("group.com.stremiox.tvx." + team), "a lookalike group name is not VortX's")
check(!dedicated(canonicalGroup), "the canonical group itself is reported as canonical, not as a signer copy")
let teamProfile = Data(("noise<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>TeamIdentifier</key><array><string>" + team
    + "</string></array><key>Entitlements</key><dict><key>com.apple.developer.team-identifier</key><string>" + team
    + "</string></dict></dict></plist>tail").utf8)
check(TopShelfSnapshot.provisionedTeamIdentifiers(profile: teamProfile).contains(team),
      "the signing team is read from the profile inside its signed envelope")
check(TopShelfSnapshot.provisionedTeamIdentifiers(profile: Data("not a profile".utf8)).isEmpty,
      "an unreadable profile names no team")

let profilePlist = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>Entitlements</key><dict>
<key>com.apple.security.application-groups</key><array><string>\(signerGroup)</string></array>
</dict></dict></plist>
"""
var envelope = Data([0x30, 0x82, 0x2a, 0x1f, 0x06, 0x09])
envelope.append(Data(profilePlist.utf8))
envelope.append(Data([0xa0, 0x82, 0x0b, 0x00]))
check(TopShelfSnapshot.provisionedAppGroups(profile: envelope) == [signerGroup],
      "groups are read from the plist inside the signed profile envelope")
check(TopShelfSnapshot.provisionedAppGroups(profile: Data([0x30, 0x82, 0x00])).isEmpty,
      "an unreadable profile grants nothing")
check(TopShelfSnapshot.isTopShelfExtension(["NSExtension": ["NSExtensionPointIdentifier": "com.apple.tv-top-shelf"]]),
      "the Top Shelf extension is recognised by its extension point")
check(!TopShelfSnapshot.isTopShelfExtension(["NSExtension": ["NSExtensionPointIdentifier": "com.apple.widgetkit-extension"]])
      && !TopShelfSnapshot.isTopShelfExtension(nil), "other bundles are not the Top Shelf extension")

// MARK: Item fields added at version 1

section("an item carries wide art, a context label, a summary and a genre as optional keys")

let richItem = TopShelfSnapshot.Item(id: "tt0111161", type: "movie", title: "A Title", poster: "https://fixture.invalid/poster.jpg",
                                     progress: 0.42, wide: "file:///fixture/top-shelf-wide/a.jpg",
                                     context: "Continue Watching", summary: "A short summary.", genre: "Drama")
func jsonKeys(_ item: TopShelfSnapshot.Item) -> Set<String> {
    guard let data = try? encoder.encode(item),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ["unencodable"] }
    return Set(object.keys)
}
if let data = try? encoder.encode(richItem), let back = try? decoder.decode(TopShelfSnapshot.Item.self, from: data) {
    check(back == richItem && back.wide == "file:///fixture/top-shelf-wide/a.jpg" && back.context == "Continue Watching"
            && back.summary == "A short summary." && back.genre == "Drama",
          "an item with all four new fields survives an encode and decode round-trip")
} else {
    check(false, "an item with the new fields encodes and decodes")
}
check(jsonKeys(richItem) == ["id", "type", "title", "poster", "progress", "wide", "context", "summary", "genre"],
      "the four new fields are written under their own keys beside the five original ones")
check(jsonKeys(items[0]) == ["id", "type", "title", "poster", "progress"] && jsonKeys(items[1]) == ["id", "type", "title", "progress"],
      "an item without new fields encodes with no new keys, so an earlier reader sees the bytes it always saw")
check(items[0].wide == nil && items[0].context == nil && items[0].summary == nil && items[0].genre == nil,
      "the original five-argument initializer leaves every new field nil")

// The exact shape the reader at the previous commit decodes: three payload keys, five item keys, no poster
// key for a row without art.
let earlierShape = Data("""
{"version":1,"writtenAt":"2026-12-10T00:00:00Z","items":[\
{"id":"tt0111161","type":"movie","title":"A Title","poster":"https://img/1.jpg","progress":0.42},\
{"id":"tt0903747","type":"series","title":"Another","progress":0}]}
""".utf8)
if let earlier = try? decoder.decode(TopShelfSnapshot.Payload.self, from: earlierShape) {
    check(earlier.version == TopShelfSnapshot.currentVersion && earlier.items == items,
          "a payload in the earlier shape decodes to the same rows")
    check(earlier.items.allSatisfy { $0.wide == nil && $0.context == nil && $0.summary == nil && $0.genre == nil },
          "rows in the earlier shape decode with every new field nil")
} else {
    check(false, "a payload in the earlier shape still decodes")
}

section("a malformed new field costs that field and never the row or the shelf")

do {
    let fixtureRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let directory = fixtureRoot.appendingPathComponent("vortx-top-shelf-fields-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("snapshot.json", isDirectory: false)
    func publish(rows: String) throws {
        try Data("{\"version\":1,\"writtenAt\":\"2026-12-10T00:00:00Z\",\"items\":[\(rows)]}".utf8).write(to: file)
    }
    let neighbour = "{\"id\":\"tt0903747\",\"type\":\"series\",\"title\":\"Another\",\"progress\":0}"

    try publish(rows: "{\"id\":\"tt0111161\",\"type\":\"movie\",\"title\":\"A Title\",\"poster\":\"https://img/1.jpg\",\"progress\":0.42,\"summary\":7},\(neighbour)")
    let numericSummary = TopShelfSnapshot.readResult(from: file)
    check(numericSummary.status == .ready && numericSummary.items == items,
          "a Continue Watching row whose summary is a number reads with a nil summary and the payload still reads")

    let newKeys = ["wide", "context", "summary", "genre"]
    for malformed in ["7", "true", "[\"a\"]", "{\"text\":\"a\"}", "null"] {
        for key in newKeys {
            let otherKeys = newKeys.filter { $0 != key }
            let others = otherKeys.map { "\"\($0)\":\"kept \($0)\"" }.joined(separator: ",")
            try publish(rows: "{\"id\":\"tt0111161\",\"type\":\"movie\",\"title\":\"A Title\",\"progress\":0.42,\"\(key)\":\(malformed),\(others)},\(neighbour)")
            let raw = try? decoder.decode(TopShelfSnapshot.Payload.self, from: Data(contentsOf: file))
            let row = raw?.items.first
            let fields: [String: String?] = ["wide": row?.wide, "context": row?.context, "summary": row?.summary, "genre": row?.genre]
            check(raw?.items.count == 2 && row?.id == "tt0111161" && row?.progress == 0.42 && fields[key] == .some(nil)
                    && otherKeys.allSatisfy { fields[$0] == .some("kept \($0)") },
                  "a wrong-typed \(key) (\(malformed)) is dropped alone: the row, its other new fields and its neighbour still decode")
        }
    }

    try publish(rows: "{\"id\":\"tt0111161\",\"type\":\"movie\",\"title\":5,\"progress\":0.42},\(neighbour)")
    check(TopShelfSnapshot.readResult(from: file).status == .invalidPayload,
          "a wrong-typed title still fails the payload: the five original keys stay strict")
    try publish(rows: "{\"id\":\"tt0111161\",\"type\":\"movie\",\"title\":\"A Title\",\"poster\":5,\"progress\":0.42}")
    check(TopShelfSnapshot.readResult(from: file).status == .invalidPayload,
          "a wrong-typed poster still fails the payload, as it did before the new fields")
    try publish(rows: "{\"id\":\"tt0111161\",\"type\":\"movie\",\"title\":\"A Title\",\"summary\":\"kept\"}")
    check(TopShelfSnapshot.readResult(from: file).status == .invalidPayload,
          "a row without progress still fails the payload even when a new field is well formed")

    // Overflow keeps a row actionable and keeps the one short label that says why it is on the shelf.
    let oversizedRich = TopShelfSnapshot.Item(id: "large", type: "movie",
        title: String(repeating: "x", count: TopShelfSnapshot.maxSnapshotBytes + 1), poster: "https://fixture.invalid/poster.jpg",
        progress: 0.5, wide: "file:///fixture/top-shelf-wide/a.jpg", context: "Up Next", summary: "A short summary.", genre: "Drama")
    check(TopShelfSnapshot.writeResult([oversizedRich], to: file) == .written, "an oversized row with the new fields still publishes")
    let compactedRow = (try? decoder.decode(TopShelfSnapshot.Payload.self, from: Data(contentsOf: file)))?.items.first
    check(compactedRow == oversizedRich.compacted(titleScalars: TopShelfSnapshot.maxOverflowTitleScalars)
            && compactedRow?.context == "Up Next" && compactedRow?.poster == nil && compactedRow?.wide == nil
            && compactedRow?.summary == nil && compactedRow?.genre == nil,
          "the overflow projection keeps identity, progress and the context label and drops art, summary and genre")
} catch {
    check(false, "disposable item-field fixture failed: \(error)")
}

section("copy helpers change one field and carry every other field forward")

check(richItem.replacingPoster(nil)
        == TopShelfSnapshot.Item(id: richItem.id, type: richItem.type, title: richItem.title, poster: nil, progress: richItem.progress,
                                 wide: richItem.wide, context: richItem.context, summary: richItem.summary, genre: richItem.genre),
      "replacingPoster(nil) removes only the poster")
check(richItem.replacingPoster("file:///fixture/top-shelf-artwork/p.webp").poster == "file:///fixture/top-shelf-artwork/p.webp"
        && richItem.replacingPoster("file:///fixture/top-shelf-artwork/p.webp").replacingPoster(richItem.poster) == richItem,
      "replacingPoster sets a new poster and nothing else")
check(richItem.replacingProgress(0.9)
        == TopShelfSnapshot.Item(id: richItem.id, type: richItem.type, title: richItem.title, poster: richItem.poster, progress: 0.9,
                                 wide: richItem.wide, context: richItem.context, summary: richItem.summary, genre: richItem.genre),
      "replacingProgress changes only the progress")
check(richItem.replacingWide(nil)
        == TopShelfSnapshot.Item(id: richItem.id, type: richItem.type, title: richItem.title, poster: richItem.poster,
                                 progress: richItem.progress, wide: nil, context: richItem.context, summary: richItem.summary,
                                 genre: richItem.genre)
        && richItem.replacingWide(nil).replacingWide(richItem.wide) == richItem,
      "replacingWide changes only the wide art")
check(richItem.compacted(titleScalars: 3)
        == TopShelfSnapshot.Item(id: richItem.id, type: richItem.type, title: "A T", poster: nil, progress: richItem.progress,
                                 context: richItem.context),
      "compacted keeps id, type, a title prefix, progress and the context label, and nothing else")
check(richItem.compacted(titleScalars: 100).title == richItem.title, "a title inside the allowance is not shortened")
let combining = TopShelfSnapshot.Item(id: "tt1", type: "movie", title: "e" + String(repeating: "\u{0301}", count: 9), poster: nil, progress: 0)
check(combining.compacted(titleScalars: 4).title.unicodeScalars.count == 4,
      "the title allowance counts Unicode scalars, so one grapheme with many combining marks is still bounded")
check(richItem.compacted(titleScalars: 0).title.isEmpty && richItem.compacted(titleScalars: -1).title.isEmpty,
      "a zero or negative allowance gives an empty title instead of trapping")
check(richItem.replacingPoster(nil).shelfIdentifier == richItem.shelfIdentifier
        && richItem.compacted(titleScalars: 3).shelfIdentifier == richItem.shelfIdentifier,
      "no copy helper changes the system identifier")

section("the existing row rebuilds keep the new fields")

let insecureRich = richItem.replacingPoster("http://fixture.invalid/poster.jpg")
// The wide address of this row names no stored file, so the reader refuses it together with the poster. The
// same check with a wide image that really is in the managed folder is in the reader validation section.
check(TopShelfSnapshot.displayable(insecureRich, artworkDirectory: syntheticArtwork, wideDirectory: nil)
        == richItem.replacingPoster(nil).replacingWide(nil),
      "a refused poster and a wide address that is not a managed file are stripped while context, summary and genre stay on the row")
let pendingRich = [TopShelfSnapshot.Item(id: "tt0111161", type: "movie", title: "A Title", poster: nil, progress: 0.88,
                                         wide: "file:///fixture/top-shelf-wide/a.jpg", context: "Continue Watching",
                                         summary: "A short summary.", genre: "Drama")]
let mergedRich = TopShelfSnapshot.PrivatePublicationPolicy.mergingCurrentProgress(pending: pendingRich,
                                                                                 previouslyPublished: previouslyPublished)
check(mergedRich == [pendingRich[0].replacingPoster(previouslyPublished[0].poster)],
      "a progress-only merge carries the managed poster forward and keeps the pending row's new fields and progress")
check(TopShelfSnapshot.PrivatePublicationPolicy.mergingCurrentProgress(pending: pendingRich, previouslyPublished: []) == pendingRich,
      "a row with no remembered managed poster is published as it is")

// MARK: Content envelope

section("the content envelope adds recommended titles, a layout and labels as optional keys at version 1")

do {
    let fixtureRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
    let directory = fixtureRoot.appendingPathComponent("vortx-top-shelf-envelope-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("snapshot.json", isDirectory: false)
    func rawObject() throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] ?? [:]
    }
    func rawPayload() throws -> TopShelfSnapshot.Payload {
        try decoder.decode(TopShelfSnapshot.Payload.self, from: Data(contentsOf: file))
    }
    func withoutSummary(_ item: TopShelfSnapshot.Item) -> TopShelfSnapshot.Item {
        TopShelfSnapshot.Item(id: item.id, type: item.type, title: item.title, poster: item.poster, progress: item.progress,
                              wide: item.wide, context: item.context, genre: item.genre)
    }

    let continuing = (0..<3).map { index in
        TopShelfSnapshot.Item(id: "tt000000\(index)", type: index == 1 ? "series" : "movie", title: "Continuing \(index)",
                              poster: "https://fixture.invalid/continuing/\(index).jpg", progress: Double(index + 1) / 4,
                              context: "Continue Watching", summary: "Summary \(index)", genre: "Drama")
    }
    let suggested = (0..<TopShelfSnapshot.maxRecommended).map { index in
        TopShelfSnapshot.Item(id: "tt100000\(index)", type: index.isMultiple(of: 2) ? "movie" : "series", title: "Suggested \(index)",
                              poster: "https://fixture.invalid/suggested/\(index).jpg", progress: 0,
                              context: "Recommended", summary: "Suggested summary \(index)", genre: "Comedy")
    }
    let labels = TopShelfSnapshot.Labels(continueWatching: "Continue Watching", recommended: "Recommended")
    let spotlight = TopShelfSnapshot.Content(items: continuing, recommended: suggested, layout: .spotlight, labels: labels)
    check(TopShelfSnapshot.maxRecommended == 8 && suggested.count == 8, "the recommended part carries at most eight titles")

    // Reading a file an earlier build wrote, and writing one an earlier build can read.
    try earlierShape.write(to: file)
    let earlierRead = TopShelfSnapshot.readResult(from: file)
    check(earlierRead.status == .ready && earlierRead.items == items && earlierRead.recommended.isEmpty
            && earlierRead.layout == .rows && earlierRead.labels == nil,
          "a file without the new keys reads as rows with no recommended titles and no labels")
    check(try TopShelfSnapshot.writeResult(items, to: file) == .unchanged && Data(contentsOf: file) == earlierShape,
          "the rows an earlier build published are unchanged content for this build, so its file is not rewritten")
    let plain = continuing.map { TopShelfSnapshot.Item(id: $0.id, type: $0.type, title: $0.title, poster: $0.poster, progress: $0.progress) }
    check(TopShelfSnapshot.writeResult(plain, to: file) == .written, "a Continue Watching only publication replaces the earlier rows")
    let plainObject = try rawObject()
    check((plainObject["publicationID"] as? String)?.utf8.count == 14,
          "changed snapshots carry one opaque identifier for a bounded extension response")
    check(Set(plainObject.keys) == ["version", "writtenAt", "items", "publicationID"]
            && (plainObject["items"] as? [[String: Any]])?.allSatisfy { Set($0.keys) == ["id", "type", "title", "poster", "progress"] } == true,
          "Continue Watching preserves every earlier key and adds only the optional publication identifier")
    var broken = plainObject
    broken["publicationID"] = "not valid"
    try JSONSerialization.data(withJSONObject: broken).write(to: file)
    let damagedReceipt = TopShelfSnapshot.readResult(from: file)
    check(damagedReceipt.publicationID == nil && damagedReceipt.items == plain,
          "an invalid optional identifier never hides playable titles or confirms an update")
    try JSONSerialization.data(withJSONObject: plainObject).write(to: file)
    let plainRead = TopShelfSnapshot.readResult(from: file)
    check(plainRead.status == .ready && plainRead.items == plain && plainRead.recommended.isEmpty && plainRead.layout == .rows
            && plainRead.labels == nil,
          "the item-array overload publishes rows with an empty recommended part")

    check(TopShelfSnapshot.writeResult(spotlight, to: file) == .written, "a content with both parts, a layout and labels publishes")
    let bothParts = TopShelfSnapshot.readResult(from: file)
    check(bothParts.status == .ready && bothParts.items == continuing && bothParts.recommended == suggested && bothParts.layout == .spotlight
            && bothParts.labels == labels,
          "both parts, the layout and the labels survive a write and a read")
    let bothPartsObject = try rawObject()
    check(bothPartsObject["version"] as? Int == 1 && TopShelfSnapshot.currentVersion == 1
            && ((bothPartsObject["items"] as? [Any])?.count ?? 99) <= TopShelfSnapshot.maxItems
            && Set(bothPartsObject.keys) == ["version", "writtenAt", "items", "recommended", "layout", "labels", "publicationID"]
            && bothPartsObject["layout"] as? String == "spotlight",
          "the encoded payload still has version 1 and at most eight items, with the additions under their own keys")
    let downgraded = try decoder.decode(EarlierReaderPayload.self, from: Data(contentsOf: file))
    check(downgraded.version == 1
            && downgraded.items == continuing.map { EarlierReaderPayload.Row(id: $0.id, type: $0.type, title: $0.title, poster: $0.poster, progress: $0.progress) },
          "an earlier reader decodes the Continue Watching rows of a file that carries every new key")

    // Change detection compares the whole content.
    let bothPartsBytes = try Data(contentsOf: file)
    check(try TopShelfSnapshot.writeResult(spotlight, to: file) == .unchanged && Data(contentsOf: file) == bothPartsBytes,
          "writing identical content returns unchanged and preserves the exact bytes")
    let asRows = TopShelfSnapshot.Content(items: continuing, recommended: suggested, layout: .rows, labels: labels)
    check(TopShelfSnapshot.writeResult(asRows, to: file) == .written && TopShelfSnapshot.readResult(from: file).layout == .rows,
          "changing only the layout returns written")
    check(TopShelfSnapshot.writeResult(spotlight, to: file) == .written && TopShelfSnapshot.readResult(from: file).layout == .spotlight,
          "changing the layout back is a change again")
    let relabelled = TopShelfSnapshot.Labels(continueWatching: "Weiterschauen", recommended: "Empfohlen")
    check(TopShelfSnapshot.writeResult(.init(items: continuing, recommended: suggested, layout: .spotlight, labels: relabelled), to: file) == .written
            && TopShelfSnapshot.readResult(from: file).labels == relabelled,
          "changing only the labels returns written")
    check(try TopShelfSnapshot.writeResult(.init(items: continuing, recommended: suggested, layout: .spotlight, labels: nil), to: file) == .written
            && TopShelfSnapshot.readResult(from: file).labels == nil && rawObject()["labels"] == nil,
          "removing the labels returns written and leaves no labels key")
    check(TopShelfSnapshot.writeResult(spotlight, to: file) == .written, "restore the reference content")
    check(TopShelfSnapshot.writeResult(.init(items: continuing, recommended: Array(suggested.reversed()), layout: .spotlight, labels: labels), to: file) == .written
            && TopShelfSnapshot.readResult(from: file).recommended == Array(suggested.reversed()),
          "changing only the recommended part returns written")
    let resummarised = [withoutSummary(continuing[0])] + continuing.dropFirst()
    check(TopShelfSnapshot.writeResult(.init(items: resummarised, recommended: Array(suggested.reversed()), layout: .spotlight, labels: labels), to: file) == .written
            && TopShelfSnapshot.readResult(from: file).items == resummarised,
          "changing only one new field of one row returns written")
    let widened = [continuing[0].replacingWide("file:///fixture/top-shelf-wide/a.jpg")] + continuing.dropFirst()
    check(try TopShelfSnapshot.writeResult(.init(items: widened, recommended: [], layout: .spotlight, labels: labels), to: file) == .written
            && rawPayload().items == widened,
          "a wide art address is written with its row")

    // The item-array overloads are the clear paths: they must never leave recommended titles behind.
    check(TopShelfSnapshot.writeResult(spotlight, to: file) == .written, "restore the reference content again")
    check(TopShelfSnapshot.writeResult(continuing, to: file) == .written,
          "the same Continue Watching rows through the item-array overload are a change while recommended titles are published")
    let forwarded = TopShelfSnapshot.readResult(from: file)
    check(try forwarded.items == continuing && forwarded.recommended.isEmpty && forwarded.layout == .rows && forwarded.labels == nil
            && Set(rawObject().keys) == ["version", "writtenAt", "items", "publicationID"],
          "the item-array overload forwards with an empty recommended part, the rows layout and no labels")
    check(TopShelfSnapshot.writeResult(.init(items: continuing, recommended: [], layout: .rows, labels: nil), to: file) == .unchanged,
          "the item-array overload and a rows content with no recommended part are one publication")
    check(TopShelfSnapshot.writeResult(spotlight, to: file) == .written && TopShelfSnapshot.write([], to: file),
          "an explicit empty publication replaces a content with both parts")
    let clearedContent = TopShelfSnapshot.readResult(from: file)
    check(clearedContent.status == .empty && clearedContent.items.isEmpty && clearedContent.recommended.isEmpty
            && clearedContent.layout == .rows && clearedContent.labels == nil,
          "after the clear both parts are empty and the status is empty")
    let onlyRecommended = TopShelfSnapshot.Content(items: [], recommended: suggested, layout: .spotlight, labels: labels)
    check(TopShelfSnapshot.writeResult(onlyRecommended, to: file) == .written, "a shelf with recommended titles only publishes")
    let recommendedRead = TopShelfSnapshot.readResult(from: file)
    check(recommendedRead.status == .ready && recommendedRead.items.isEmpty && recommendedRead.recommended == suggested,
          "a shelf with recommended titles only is ready, not empty")
    check(TopShelfSnapshot.read(from: file).isEmpty, "the items-only reader returns the Continue Watching part alone")
    check(TopShelfSnapshot.readResult(from: nil).recommended.isEmpty && TopShelfSnapshot.readResult(from: nil).layout == .rows
            && TopShelfSnapshot.readResult(from: nil).labels == nil,
          "a result without a readable file has no recommended titles, the rows layout and no labels")

    // Writer bounds.
    let ten = (0..<10).map { TopShelfSnapshot.Item(id: "tt200000\($0)", type: "movie", title: "Item \($0)", poster: nil, progress: 0.5) }
    let twelve = (0..<12).map { TopShelfSnapshot.Item(id: "tt30000\($0)", type: "series", title: "Pick \($0)", poster: nil, progress: 0) }
    let tooMany = TopShelfSnapshot.Content(items: ten, recommended: twelve, layout: .rows, labels: nil)
    check(TopShelfSnapshot.writeResult(tooMany, to: file) == .written, "a content with too many rows in both parts still publishes")
    let capped = try rawPayload()
    let cappedObject = try rawObject()
    check(capped.version == 1 && capped.items == Array(ten.prefix(TopShelfSnapshot.maxItems))
            && capped.recommended == Array(twelve.prefix(TopShelfSnapshot.maxRecommended))
            && (cappedObject["items"] as? [Any])?.count == 8 && (cappedObject["recommended"] as? [Any])?.count == 8,
          "the writer keeps version 1 and caps each part at its first eight rows")
    check(TopShelfSnapshot.writeResult(tooMany, to: file) == .unchanged, "the capped content is compared, so the same input is unchanged")

    section("a malformed addition costs that addition and never the Continue Watching rows")

    // Files another writer could have left in a shared group: built from a well formed payload with one
    // top-level key replaced (nil removes the key).
    func referenceObject() throws -> [String: Any] {
        let data = try encoder.encode(TopShelfSnapshot.Payload(version: TopShelfSnapshot.currentVersion, writtenAt: Date(),
            items: continuing, recommended: suggested, layout: "spotlight", labels: labels))
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
    func publish(replacing key: String, with value: Any?) throws {
        var object = try referenceObject()
        object[key] = value
        try JSONSerialization.data(withJSONObject: object).write(to: file)
    }
    let referenceRows = (try referenceObject()["recommended"] as? [[String: Any]]) ?? []
    check(referenceRows.count == 8, "the reference payload carries eight recommended rows")

    let longPool = suggested + (1...10).map { index in
        TopShelfSnapshot.Item(id: "tt19800" + String(index), type: "movie", title: "Reserve", poster: nil, progress: 0)
    }
    let longPoolBytes = try encoder.encode(TopShelfSnapshot.Payload(version: TopShelfSnapshot.currentVersion, writtenAt: Date(),
        items: continuing, recommended: longPool, layout: "spotlight", labels: labels))
    try longPoolBytes.write(to: file)
    let ninthRead = TopShelfSnapshot.readResult(from: file)
    check(ninthRead.status == .ready && ninthRead.items == continuing && ninthRead.recommended == Array(longPool.prefix(16))
            && ninthRead.layout == .spotlight && ninthRead.labels == labels,
          "a spotlight can carry reserves and drops entries beyond sixteen")
    check(try rawPayload().recommended?.count == TopShelfSnapshot.maxSpotlightPool, "the decoder itself caps the spotlight pool")
    check(try Data(contentsOf: file) == longPoolBytes, "reading an over-long recommended part does not rewrite the file")

    var brokenThird = referenceRows
    if brokenThird.count > 2 { brokenThird[2]["title"] = 9 }
    try publish(replacing: "recommended", with: brokenThird)
    let brokenRead = TopShelfSnapshot.readResult(from: file)
    check(brokenRead.status == .ready && brokenRead.items == continuing && brokenRead.recommended == Array(suggested.prefix(2))
            && brokenRead.layout == .spotlight && brokenRead.labels == labels,
          "a malformed recommended element costs itself and what follows it, never the rows before it or the Continue Watching part")
    var foreignFirst: [Any] = referenceRows
    if !foreignFirst.isEmpty { foreignFirst[0] = 5 }
    let unusableRecommended: [(Any, String)] = [(foreignFirst, "a first element that is not a row"), ("tt1000000", "a string"),
                                                (["id": "tt1000000"], "an object"), (7, "a number")]
    for (value, name) in unusableRecommended {
        try publish(replacing: "recommended", with: value)
        let read = TopShelfSnapshot.readResult(from: file)
        check(read.status == .ready && read.items == continuing && read.recommended.isEmpty && read.layout == .spotlight && read.labels == labels,
              "a recommended part that is \(name) reads as no recommended titles and costs nothing else")
    }
    try publish(replacing: "recommended", with: nil)
    let absentRecommended = TopShelfSnapshot.readResult(from: file)
    check(absentRecommended.status == .ready && absentRecommended.items == continuing && absentRecommended.recommended.isEmpty
            && absentRecommended.layout == .spotlight,
          "an absent recommended part reads as none")

    let unknownLayouts: [(Any, String)] = [("carousel", "an unknown word"), ("SPOTLIGHT", "another letter case"), ("", "an empty string"),
                                           (7, "a number"), (["spotlight"], "a list")]
    for (value, name) in unknownLayouts {
        try publish(replacing: "layout", with: value)
        let read = TopShelfSnapshot.readResult(from: file)
        check(read.status == .ready && read.layout == .rows && read.items == continuing && read.recommended == suggested && read.labels == labels,
              "a layout that is \(name) reads as rows and costs nothing else")
    }
    try publish(replacing: "layout", with: nil)
    check(TopShelfSnapshot.readResult(from: file).layout == .rows && TopShelfSnapshot.readResult(from: file).recommended == suggested,
          "an absent layout means rows")

    let unusableLabels: [(Any, String)] = [("Continue Watching", "a string"), (7, "a number"),
                                           (["continueWatching": "Only one"], "missing one title"),
                                           (["continueWatching": 1, "recommended": "Recommended"], "carrying a wrong-typed title"),
                                           ([1, 2], "a list")]
    for (value, name) in unusableLabels {
        try publish(replacing: "labels", with: value)
        let read = TopShelfSnapshot.readResult(from: file)
        check(read.status == .ready && read.labels == nil && read.items == continuing && read.recommended == suggested && read.layout == .spotlight,
              "labels that are \(name) read as no labels and cost nothing else")
    }

    // The strict parts stay strict whatever the additions say.
    let nineItems = continuing + (0..<6).map { TopShelfSnapshot.Item(id: "tt210000\($0)", type: "movie", title: "Extra \($0)", poster: nil, progress: 0) }
    try encoder.encode(TopShelfSnapshot.Payload(version: TopShelfSnapshot.currentVersion, writtenAt: Date(), items: nineItems,
        recommended: suggested, layout: "spotlight", labels: labels)).write(to: file)
    let strictRead = TopShelfSnapshot.readResult(from: file)
    check(strictRead.status == .invalidPayload && strictRead.items.isEmpty && strictRead.recommended.isEmpty
            && strictRead.layout == .rows && strictRead.labels == nil,
          "a ninth Continue Watching item still rejects the whole file, recommended titles included")
    try encoder.encode(TopShelfSnapshot.Payload(version: 2, writtenAt: Date(), items: continuing, recommended: suggested,
        layout: "spotlight", labels: labels)).write(to: file)
    let futureRead = TopShelfSnapshot.readResult(from: file)
    check(futureRead.status == .unsupportedVersion && futureRead.items.isEmpty && futureRead.recommended.isEmpty,
          "another version still reads as no content in both parts")

    // Recommended rows are untrusted input like every other row.
    let untrustedRecommended = [
        TopShelfSnapshot.Item(id: "", type: "movie", title: "No id", poster: nil, progress: 0),
        TopShelfSnapshot.Item(id: "tt3100001", type: "movie", title: "Plain", poster: "http://fixture.invalid/p.jpg", progress: 0),
        TopShelfSnapshot.Item(id: "tt3100002", type: "movie", title: "Range", poster: nil, progress: 2),
        TopShelfSnapshot.Item(id: "tt3100003", type: "channel", title: "Type", poster: nil, progress: 0),
        TopShelfSnapshot.Item(id: "tt3100004", type: "series", title: "Outside", poster: "file:///etc/hosts", progress: 0),
    ]
    try encoder.encode(TopShelfSnapshot.Payload(version: TopShelfSnapshot.currentVersion, writtenAt: Date(), items: continuing,
        recommended: untrustedRecommended)).write(to: file)
    let untrustedRead = TopShelfSnapshot.readResult(from: file)
    check(untrustedRead.items == continuing && untrustedRead.recommended.map(\.id) == ["tt3100001", "tt3100004"]
            && untrustedRead.recommended.allSatisfy { $0.poster == nil },
          "a recommended row passes the same link, progress and poster checks as a Continue Watching row")

    section("overflow drops summaries, then the recommended part, then compacts the Continue Watching rows")

    let longSummary = String(repeating: "s", count: 20_000)
    let heavyItems = (0..<TopShelfSnapshot.maxItems).map { index in
        TopShelfSnapshot.Item(id: "tt400000\(index)", type: "movie", title: "Heavy \(index)",
                              poster: "https://fixture.invalid/heavy/\(index).jpg", progress: 0.5,
                              wide: "file:///fixture/top-shelf-wide/heavy-\(index).jpg", context: "Continue Watching",
                              summary: longSummary, genre: "Drama")
    }
    let heavyRecommended = (0..<TopShelfSnapshot.maxRecommended).map { index in
        TopShelfSnapshot.Item(id: "tt500000\(index)", type: "series", title: "Heavy pick \(index)",
                              poster: "https://fixture.invalid/heavy-pick/\(index).jpg", progress: 0,
                              context: "Recommended", summary: longSummary, genre: "Comedy")
    }
    let heavy = TopShelfSnapshot.Content(items: heavyItems, recommended: heavyRecommended, layout: .spotlight, labels: labels)
    check(TopShelfSnapshot.writeResult(heavy, to: file) == .written, "a content whose summaries exceed the byte ceiling still publishes")
    let withoutSummaries = try rawPayload()
    check(try Data(contentsOf: file).count <= TopShelfSnapshot.maxSnapshotBytes, "the first overflow step fits the byte ceiling")
    check(withoutSummaries.items == heavyItems.map(withoutSummary) && withoutSummaries.recommended == heavyRecommended.map(withoutSummary)
            && withoutSummaries.layout == "spotlight" && withoutSummaries.labels == labels,
          "first every summary is dropped: both parts keep their rows, art, context, genre, layout and labels")
    let withoutSummariesBytes = try Data(contentsOf: file)
    check(try TopShelfSnapshot.writeResult(heavy, to: file) == .unchanged && Data(contentsOf: file) == withoutSummariesBytes,
          "an unchanged first-step projection does not churn the cache")

    let bulkyRecommended = (0..<TopShelfSnapshot.maxRecommended).map { index in
        TopShelfSnapshot.Item(id: "tt600000\(index)", type: "movie", title: String(repeating: "r", count: 40_000),
                              poster: "https://fixture.invalid/bulky/\(index).jpg", progress: 0,
                              context: "Recommended", summary: "Short", genre: "Comedy")
    }
    let bulky = TopShelfSnapshot.Content(items: heavyItems, recommended: bulkyRecommended, layout: .spotlight, labels: labels)
    check(TopShelfSnapshot.writeResult(bulky, to: file) == .written, "a recommended part that is too large by itself still publishes the rest")
    let withoutRecommended = try rawPayload()
    check(try Data(contentsOf: file).count <= TopShelfSnapshot.maxSnapshotBytes, "the second overflow step fits the byte ceiling")
    check(try withoutRecommended.recommended == nil && rawObject()["recommended"] == nil
            && withoutRecommended.items == heavyItems.map(withoutSummary)
            && withoutRecommended.layout == "spotlight" && withoutRecommended.labels == labels,
          "then the recommended part is dropped: the Continue Watching rows keep their posters, wide art, context and genre")
    check(TopShelfSnapshot.readResult(from: file).recommended.isEmpty && TopShelfSnapshot.readResult(from: file).status == .ready,
          "the reader sees the Continue Watching part alone after the second step")
    check(TopShelfSnapshot.writeResult(bulky, to: file) == .unchanged, "an unchanged second-step projection does not churn the cache")
    let bulkyOutcome = TopShelfSnapshot.writeOutcome(bulky, to: file)
    check(bulkyOutcome.result == .unchanged && bulkyOutcome.content?.recommended.isEmpty == true
            && bulkyOutcome.content?.items == heavyItems.map(withoutSummary),
          "the outcome of a write names what the file holds: no recommended titles once overflow dropped them")
    try? FileManager.default.removeItem(at: file)
    let droppedOutcome = TopShelfSnapshot.writeOutcome(bulky, to: file)
    check(droppedOutcome.result == .written && droppedOutcome.content?.recommended.isEmpty == true
            && droppedOutcome.content == TopShelfSnapshot.Content(items: heavyItems.map(withoutSummary), recommended: [],
                                                                  layout: .spotlight, labels: labels),
          "a written overflow reports the smaller content it wrote, not the content it was asked for")
    let plainContent = TopShelfSnapshot.Content(items: continuing, recommended: suggested, layout: .rows, labels: labels)
    let plainOutcome = TopShelfSnapshot.writeOutcome(plainContent, to: file)
    check(plainOutcome.result == .written && plainOutcome.content == plainContent,
          "a write that fits reports the content it was asked for")
    let failedOutcome = TopShelfSnapshot.writeOutcome(plainContent, to: URL(string: "https://fixture.invalid/top-shelf.json")!)
    check(failedOutcome.result == .invalidDestination && failedOutcome.content == nil,
          "a write that fails reports no content, because the file still holds what it held before")
    _ = TopShelfSnapshot.writeResult(bulky, to: file)

    let bulkyItems = (0..<TopShelfSnapshot.maxItems).map { index in
        TopShelfSnapshot.Item(id: "tt700000\(index)", type: index.isMultiple(of: 2) ? "movie" : "series",
                              title: String(repeating: "t", count: 40_000), poster: "https://fixture.invalid/bulky-item/\(index).jpg",
                              progress: Double(index) / 8, wide: "file:///fixture/top-shelf-wide/bulky-\(index).jpg", context: "Up Next",
                              summary: "Short", genre: "Drama")
    }
    let overflowing = TopShelfSnapshot.Content(items: bulkyItems, recommended: suggested, layout: .spotlight, labels: labels)
    check(TopShelfSnapshot.writeResult(overflowing, to: file) == .written, "Continue Watching rows that are too large by themselves still publish")
    let compactedPayload = try rawPayload()
    check(try Data(contentsOf: file).count <= TopShelfSnapshot.maxSnapshotBytes, "the last overflow step fits the byte ceiling")
    check(compactedPayload.items == bulkyItems.map { $0.compacted(titleScalars: TopShelfSnapshot.maxOverflowTitleScalars) }
            && compactedPayload.items.allSatisfy { $0.title.unicodeScalars.count == TopShelfSnapshot.maxOverflowTitleScalars
                && $0.context == "Up Next" && $0.poster == nil && $0.wide == nil && $0.summary == nil && $0.genre == nil },
          "last the Continue Watching rows are compacted: identity, progress, a bounded title and the context label stay")
    check(try compactedPayload.recommended == nil && compactedPayload.layout == nil && compactedPayload.labels == nil
            && Set(rawObject().keys) == ["version", "writtenAt", "items", "publicationID"],
          "a compacted publication carries no recommended part, no spotlight layout and no labels")
    let compactedRead = TopShelfSnapshot.readResult(from: file)
    check(compactedRead.status == .ready && compactedRead.items.map(\.id) == bulkyItems.map(\.id) && compactedRead.layout == .rows,
          "every compacted row is still an actionable row, shown as rows")
    check(TopShelfSnapshot.writeResult(overflowing, to: file) == .unchanged, "an unchanged compacted projection does not churn the cache")

    let unrepresentable = TopShelfSnapshot.Item(id: String(repeating: "i", count: TopShelfSnapshot.maxSnapshotBytes + 1), type: "movie",
                                                title: "Identity too large", poster: nil, progress: 0)
    check(TopShelfSnapshot.writeResult(spotlight, to: file) == .written, "publish a previous owner's content with both parts")
    check(TopShelfSnapshot.writeResult(.init(items: [unrepresentable], recommended: suggested, layout: .spotlight, labels: labels), to: file) == .written,
          "a content that cannot be represented still replaces the previous owner's content")
    let emptied = TopShelfSnapshot.readResult(from: file)
    check(emptied.status == .empty && emptied.items.isEmpty && emptied.recommended.isEmpty,
          "an overflow that fits nothing leaves a valid empty shelf, never the previous owner's rows or recommended titles")
    check(TopShelfSnapshot.writeResult(spotlight, to: file) == .written && TopShelfSnapshot.readResult(from: file).items == continuing
            && TopShelfSnapshot.readResult(from: file).recommended == suggested,
          "a normal publication after an overflow restores summaries, the recommended part, the layout and the labels")

    section("a content publishes through the same group container seam as a row list")

    let container = directory.appendingPathComponent("container", isDirectory: true)
    try FileManager.default.createDirectory(at: container, withIntermediateDirectories: false)
    let earlierRootCopy = container.appendingPathComponent("top-shelf.json", isDirectory: false)
    try Data("{}".utf8).write(to: earlierRootCopy)
    check(TopShelfSnapshot.writeResult(spotlight, inContainer: container) == .written
            && FileManager.default.fileExists(atPath: TopShelfSnapshot.snapshotFileURL(inContainer: container).path),
          "a content lands in the container's cache folder")
    check(!FileManager.default.fileExists(atPath: earlierRootCopy.path),
          "a content publication removes an earlier build's copy from the container root")
    let containerRead = TopShelfSnapshot.readResult(inContainer: container)
    check(containerRead.status == .ready && containerRead.items == continuing && containerRead.recommended == suggested
            && containerRead.layout == .spotlight && containerRead.labels == labels,
          "the reader finds both parts, the layout and the labels in the same cache folder")
    check(TopShelfSnapshot.writeResult(spotlight, inContainer: container) == .unchanged, "the same content is not rewritten in the container")
    check(TopShelfSnapshot.writeResult([], inContainer: container) == .written
            && TopShelfSnapshot.readResult(inContainer: container).status == .empty
            && TopShelfSnapshot.readResult(inContainer: container).recommended.isEmpty,
          "the container clear path empties both parts")
} catch {
    check(false, "disposable content envelope fixture failed: \(error)")
}

// MARK: Wide-art folder and reader validation

section("wide art has its own managed folder, and every stored name ends in .jpg")

// Fixtures from here on live under the system temporary directory, so a run started from the source tree
// creates nothing beside the sources.
func disposableDirectory(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("vortx-top-shelf-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}
func onDisk(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
func samePath(_ candidate: URL?, _ expected: URL) -> Bool {
    candidate?.standardizedFileURL.path == expected.standardizedFileURL.path
}
func scalars(_ count: Int) -> String { String(repeating: "x", count: count) }
// The contract never decodes an image, so a few bytes that start like a JPEG stand in for one.
let jpegBytes = Data([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10])
let wideSource = "https://images.fixture.invalid/background/medium/tt0111161/img"
let syntheticWide = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: syntheticContainer)

check(TopShelfSnapshot.wideArtworkDirectoryName == "top-shelf-wide" && TopShelfSnapshot.maxWideArtworkBytes == 4 * 1024 * 1024,
      "the wide folder is named top-shelf-wide and one stored image is at most 4 MiB")
check(samePath(syntheticWide, TopShelfSnapshot.storageDirectoryURL(inContainer: syntheticContainer)
                .appendingPathComponent("top-shelf-wide", isDirectory: true))
        && samePath(syntheticWide.deletingLastPathComponent(),
                    TopShelfSnapshot.artworkDirectoryURL(inContainer: syntheticContainer).deletingLastPathComponent()),
      "the wide folder sits beside the poster folder in the group's cache folder")
if let wideFile = TopShelfSnapshot.wideArtworkURL(for: wideSource, in: syntheticWide),
   let widePart = TopShelfSnapshot.temporaryWideArtworkURL(for: wideSource, in: syntheticWide) {
    check(wideFile.pathExtension == "jpg" && samePath(wideFile.deletingLastPathComponent(), syntheticWide),
          "a source address with no extension maps to a .jpg name directly inside the wide folder")
    let otherSources = ["https://fixture.invalid/a.webp", "https://fixture.invalid/a.png", "https://fixture.invalid/a.part",
                        "https://fixture.invalid/a.jpg?size=large", "https://fixture.invalid/a"]
    check(otherSources.allSatisfy { TopShelfSnapshot.wideArtworkURL(for: $0, in: syntheticWide)?.pathExtension == "jpg" },
          "whatever extension the source address has, the stored name ends in .jpg")
    check(TopShelfSnapshot.wideArtworkURL(for: wideSource, in: syntheticWide) == wideFile
            && TopShelfSnapshot.wideArtworkURL(for: wideSource + "2", in: syntheticWide) != wideFile,
          "one source address always maps to the same file, and another address to another file")
    check(widePart.pathExtension == "part"
            && widePart.deletingPathExtension().lastPathComponent == wideFile.deletingPathExtension().lastPathComponent
            && samePath(widePart.deletingLastPathComponent(), syntheticWide),
          "the temporary name is the same key with the extension .part, in the same folder")
    check(TopShelfSnapshot.localArtworkURL(for: wideSource, in: syntheticArtwork)?.deletingPathExtension().lastPathComponent
            == wideFile.deletingPathExtension().lastPathComponent,
          "the wide name is built on the key the poster name already uses")
} else {
    check(false, "wide art names are computed without touching the disk")
}
let publicWide = "https://images.metahub.space/background/big/tt1234567/img"
check(TopShelfSnapshot.spotlightLogoAddress(forBackdrop: publicWide)
          == "https://images.metahub.space/logo/medium/tt1234567/img",
      "only a known public backdrop can request its own clear logo")
for other in [wideSource, "https://other.invalid/background/big/tt1234567/img",
              publicWide + "?auth=private", publicWide + "#private", publicWide + "/more",
              publicWide.replacingOccurrences(of: "tt1234567", with: "tt12%2F34567"),
              publicWide.replacingOccurrences(of: "tt1234567", with: "tt１２３４５６７"),
              publicWide.replacingOccurrences(of: "tt1234567", with: "tt1234567@other.invalid"),
              publicWide.replacingOccurrences(of: "tt1234567", with: "not-a-public-id")] {
    check(TopShelfSnapshot.spotlightLogoAddress(forBackdrop: other) == nil,
          "a nonstandard address cannot trigger a separate logo request")
}
if let key = TopShelfSnapshot.logoVariant(for: publicWide),
   let branded = TopShelfSnapshot.wideArtworkURL(for: key, in: syntheticWide),
   let plain = TopShelfSnapshot.wideArtworkURL(for: publicWide, in: syntheticWide),
   let previous = TopShelfSnapshot.localArtworkURL(for: publicWide, in: syntheticArtwork),
   let pending = TopShelfSnapshot.temporaryWideArtworkURL(for: key, in: syntheticWide) {
    check(plain.deletingPathExtension().lastPathComponent == previous.deletingPathExtension().lastPathComponent
            && branded != plain && pending.deletingPathExtension() == branded.deletingPathExtension(),
          "an upgrade keeps the existing wide image and uses a separate branded key")
    check(TopShelfSnapshot.backdrop(forLogoVariant: key) == publicWide
            && TopShelfSnapshot.backdrop(forLogoVariant: publicWide) == nil
            && TopShelfSnapshot.backdrop(forLogoVariant: key + "?query") == nil
            && TopShelfSnapshot.logoVariant(for: wideSource) == nil,
          "only a matching, validated public title can decorate its own backdrop")
    let local = TopShelfSnapshot.titleVariant(for: publicWide, title: "My title")
        .flatMap { TopShelfSnapshot.wideArtworkURL(for: $0, in: syntheticWide) }
    check(local != nil && local != plain && local != branded
            && TopShelfSnapshot.titleVariant(for: publicWide, title: " ") == nil
            && TopShelfSnapshot.preferredWideFile(for: publicWide, in: syntheticWide, title: "My title",
                                                   present: { $0 == local || $0 == plain }) == local
            && TopShelfSnapshot.preferredWideFile(for: publicWide, in: syntheticWide, title: "New title",
                                                   present: { $0 == local || $0 == plain }) == plain
            && TopShelfSnapshot.preferredWideFile(for: publicWide, in: syntheticWide, title: "My title",
                                                   present: { _ in true }) == branded,
          "an offline title never leaks across renames and is replaced by a genuine logo")
    check(TopShelfSnapshot.preferredWideFile(for: publicWide, in: syntheticWide, present: { $0 == plain }) == plain
            && TopShelfSnapshot.preferredWideFile(for: publicWide, in: syntheticWide, present: { _ in true }) == branded
            && TopShelfSnapshot.preferredWideFile(for: publicWide, in: syntheticWide, present: { _ in false }) == nil,
          "lookup and pruning keep an offline fallback until the title artwork is ready")
} else {
    check(false, "a branded spotlight has a stable file and a separate pending path")
}

check(TopShelfSnapshot.wideArtworkURL(for: "", in: syntheticWide) == nil
        && TopShelfSnapshot.temporaryWideArtworkURL(for: "", in: syntheticWide) == nil,
      "an empty source address has no wide file name")
check(TopShelfSnapshot.maxContextScalars == 80 && TopShelfSnapshot.maxSummaryScalars == 400
        && TopShelfSnapshot.maxGenreScalars == 80 && TopShelfSnapshot.maxLabelScalars == 60,
      "the string bounds are 80 scalars for a context label, 400 for a summary, 80 for a genre and 60 for a section title")

section("only the matching private, complete and current spotlight movie can play")

do {
    typealias Preview = TopShelfSnapshot.Preview
    let container = try disposableDirectory("preview")
    let manager = FileManager.default
    defer { try? manager.removeItem(at: container) }
    let directory = Preview.directory(in: container)
    let wide = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    try manager.createDirectory(at: wide, withIntermediateDirectories: true)
    let branded = wide.appendingPathComponent("logo.jpg")
    try jpegBytes.write(to: branded)
    let now = Date(timeIntervalSince1970: 10_000)
    let receipt = Preview(generation: UUID(), bytes: 64, expires: 10_060)
    let movie = TopShelfSnapshot.Item(id: "tt1234567", type: "movie", title: "Movie", poster: nil, progress: 0.4,
                                      wide: branded.absoluteString).replacingPreview(receipt)
    let series = TopShelfSnapshot.Item(id: movie.id, type: "series", title: "Series", poster: nil, progress: 0,
                                       wide: branded.absoluteString).replacingPreview(receipt)
    func playable(_ item: TopShelfSnapshot.Item, group: TopShelfSnapshot.AppGroupSource = .canonical,
                  at instant: Date = now) -> URL? {
        TopShelfSnapshot.previewVideoURL(for: item, group: group, inContainer: container, now: instant)
    }
    let file = receipt.file(for: movie, in: container)
    check(playable(movie) == nil && file.pathExtension == "mp4", "an absent receipt file never starts playback")
    let fixture = Data(repeating: 0x78, count: receipt.bytes)
    try fixture.write(to: file)
    check(playable(movie) == file && playable(movie, group: .dedicated) == file,
          "both private group types may render the app's completed file")
    check(playable(movie, group: .signer) == nil && playable(movie, group: .none) == nil,
          "even a well-formed shared-signer snapshot cannot supply a video")
    check(playable(series) == nil && playable(movie.replacingWide(nil)) == nil,
          "a receipt cannot cross title types or play without artwork")
    check(playable(movie, at: now.addingTimeInterval(60)) == nil &&
          playable(movie, at: now.addingTimeInterval(-Double(Preview.lifetime))) == nil,
          "expired and implausibly long-lived receipts are ignored")
    check(movie.replacingSummary(nil).replacingGenre(nil).replacingContext(nil).replacingPoster(nil)
        .replacingProgress(0.8).preview == receipt && movie.compacted(titleScalars: 3).preview == nil,
          "ordinary row changes keep a receipt but the compact fallback does not")
    let both = TopShelfSnapshot.Content(items: [movie], recommended: [series], layout: .spotlight, labels: nil)
    check(TopShelfSnapshot.writeResult(both, inContainer: container) == .written, "a mixed carousel is written")
    let read = TopShelfSnapshot.readResult(inContainer: container)
    check(read.items == [movie] && read.recommended == [series], "optional receipts survive a real publication")
    let data = try Data(contentsOf: TopShelfSnapshot.snapshotFileURL(inContainer: container))
    check(!String(decoding: data, as: UTF8.self).contains("top-shelf-previews"), "no preview path enters JSON")
    let padding = String(repeating: "s", count: TopShelfSnapshot.maxSnapshotBytes - data.count + 40)
    let oversize = TopShelfSnapshot.Content(items: [movie.replacingSummary(padding)], recommended: [series],
                                           layout: .spotlight, labels: nil)
    let fitted = TopShelfSnapshot.writeOutcome(oversize, inContainer: container)
    check(fitted.content?.items.first?.preview == nil && fitted.content?.items.first?.summary == padding &&
          fitted.content?.recommended == [series.replacingPreview(nil)], "overflow drops clips before summaries or titles")
    var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(movie)) as! [String: Any]
    for injected in ["https://example.invalid/preview.mp4", "file:///private/preview.mp4"] {
        object["preview"] = injected
        let decoded = try JSONDecoder().decode(TopShelfSnapshot.Item.self, from: JSONSerialization.data(withJSONObject: object))
        check(decoded == movie.replacingPreview(nil), "an injected address costs only the preview")
    }
    try Data(fixture.dropLast()).write(to: file)
    check(playable(movie) == nil, "a truncated or replaced file stays on the still image")
    try fixture.write(to: file)
    let alternate = container.appendingPathComponent("other.mp4")
    try manager.linkItem(at: file, to: alternate)
    check(playable(movie) == nil, "a hard-linked preview is refused")
    try manager.removeItem(at: file)
    try manager.createSymbolicLink(at: file, withDestinationURL: alternate)
    check(playable(movie) == nil, "a linked preview is refused")
    try manager.removeItem(at: file)
    try manager.moveItem(at: alternate, to: file)
    let moved = container.appendingPathComponent("outside", isDirectory: true)
    try manager.moveItem(at: directory, to: moved)
    try manager.createSymbolicLink(at: directory, withDestinationURL: moved)
    check(playable(movie) == nil && onDisk(branded), "a linked folder is refused without removing the logo")
} catch {
    check(false, "preview fixture failed: \(error)")
}

section("a wide image is committed by renaming its temporary file, and only inside the managed folder")

do {
    let container = try disposableDirectory("wide-commit")
    let elsewhere = try disposableDirectory("wide-elsewhere")
    let linkedContainer = try disposableDirectory("wide-linked")
    defer { for directory in [container, elsewhere, linkedContainer] { try? FileManager.default.removeItem(at: directory) } }
    let wideDirectory = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
    guard let finalURL = TopShelfSnapshot.wideArtworkURL(for: wideSource, in: wideDirectory),
          let partURL = TopShelfSnapshot.temporaryWideArtworkURL(for: wideSource, in: wideDirectory) else {
        throw CocoaError(.fileNoSuchFile)
    }
    func commit(_ temporary: URL) -> URL? {
        TopShelfSnapshot.commitWideArtwork(temporary: temporary, for: wideSource, inContainer: container)
    }
    func bytes(_ url: URL) -> Data? { try? Data(contentsOf: url) }

    check(commit(partURL) == nil && !onDisk(wideDirectory), "a commit with nothing to store does not create the wide folder")
    try FileManager.default.createDirectory(at: wideDirectory, withIntermediateDirectories: true)
    check(commit(partURL) == nil && !onDisk(finalURL), "a missing temporary file commits nothing")

    try jpegBytes.write(to: partURL)
    check(samePath(commit(partURL), finalURL) && !onDisk(partURL) && bytes(finalURL) == jpegBytes,
          "a temporary file is renamed to the final .jpg name of its source address")
    let newer = jpegBytes + Data([0x01])
    try newer.write(to: partURL)
    check(samePath(commit(partURL), finalURL) && !onDisk(partURL) && bytes(finalURL) == newer,
          "a later commit for the same source address replaces the stored image in one rename")

    try Data().write(to: partURL)
    check(commit(partURL) == nil && bytes(finalURL) == newer && onDisk(partURL),
          "an empty temporary file is refused: the stored image stays and the temporary file is left to its owner")
    try Data(count: TopShelfSnapshot.maxWideArtworkBytes + 1).write(to: partURL)
    check(commit(partURL) == nil && bytes(finalURL) == newer && onDisk(partURL),
          "a temporary file one byte over the cap never replaces a stored image")
    try Data(count: TopShelfSnapshot.maxWideArtworkBytes).write(to: partURL)
    check(samePath(commit(partURL), finalURL) && bytes(finalURL)?.count == TopShelfSnapshot.maxWideArtworkBytes,
          "a temporary file exactly at the cap is stored")
    try newer.write(to: partURL)
    check(samePath(commit(partURL), finalURL) && bytes(finalURL) == newer, "restore the small stored image")

    // Only a regular .part file that sits directly in the managed folder is ever renamed.
    let strayPart = elsewhere.appendingPathComponent("stray.part", isDirectory: false)
    try jpegBytes.write(to: strayPart)
    check(commit(strayPart) == nil && onDisk(strayPart), "a temporary file outside the managed folder is refused and left alone")
    let wrongName = wideDirectory.appendingPathComponent("pending.tmp", isDirectory: false)
    try jpegBytes.write(to: wrongName)
    check(commit(wrongName) == nil && onDisk(wrongName), "a file in the folder that is not a .part file is refused")
    let subfolder = wideDirectory.appendingPathComponent("sub", isDirectory: true)
    try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
    let nestedPart = subfolder.appendingPathComponent("deep.part", isDirectory: false)
    try jpegBytes.write(to: nestedPart)
    check(commit(nestedPart) == nil && onDisk(nestedPart), "a temporary file in a subfolder is refused")
    let linkedPart = wideDirectory.appendingPathComponent("linked.part", isDirectory: false)
    try FileManager.default.createSymbolicLink(at: linkedPart, withDestinationURL: strayPart)
    check(commit(linkedPart) == nil && onDisk(strayPart) && bytes(finalURL) == newer,
          "a link named like a temporary file is refused, so nothing outside the folder is ever moved in")
    let folderPart = wideDirectory.appendingPathComponent("folder.part", isDirectory: true)
    try FileManager.default.createDirectory(at: folderPart, withIntermediateDirectories: false)
    check(commit(folderPart) == nil && onDisk(folderPart), "a folder named like a temporary file is refused")
    try jpegBytes.write(to: partURL)
    check(TopShelfSnapshot.commitWideArtwork(temporary: partURL, for: "", inContainer: container) == nil && onDisk(partURL),
          "an empty source address has no final name, so nothing is renamed")
    check(TopShelfSnapshot.commitWideArtwork(temporary: partURL, for: wideSource, inContainer: elsewhere) == nil && onDisk(partURL),
          "a temporary file is committed only into the container whose folder holds it")

    // A link where the folder should be is never followed.
    try FileManager.default.createDirectory(at: TopShelfSnapshot.storageDirectoryURL(inContainer: linkedContainer),
                                            withIntermediateDirectories: true)
    let linkedWide = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: linkedContainer)
    try FileManager.default.createSymbolicLink(at: linkedWide, withDestinationURL: wideDirectory)
    if let throughLink = TopShelfSnapshot.temporaryWideArtworkURL(for: wideSource, in: linkedWide) {
        check(onDisk(throughLink)
                && TopShelfSnapshot.commitWideArtwork(temporary: throughLink, for: wideSource, inContainer: linkedContainer) == nil
                && onDisk(partURL) && bytes(finalURL) == newer,
              "nothing is committed through a wide folder that is a link to another folder")
    } else {
        check(false, "name a temporary file through the linked folder")
    }
} catch {
    check(false, "disposable wide commit fixture failed: \(error)")
}

section("the reader accepts a wide image only as a regular .jpg file inside the managed wide folder")

do {
    let container = try disposableDirectory("wide-reader")
    let neighbour = try disposableDirectory("wide-neighbour")
    let linkedContainer = try disposableDirectory("wide-reader-linked")
    defer { for directory in [container, neighbour, linkedContainer] { try? FileManager.default.removeItem(at: directory) } }
    let caches = TopShelfSnapshot.storageDirectoryURL(inContainer: container)
    let artworkDirectory = TopShelfSnapshot.artworkDirectoryURL(inContainer: container)
    let wideDirectory = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
    let neighbourWide = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: neighbour)
    let subfolder = wideDirectory.appendingPathComponent("sub", isDirectory: true)
    for directory in [artworkDirectory, wideDirectory, neighbourWide, subfolder,
                      wideDirectory.appendingPathComponent("folder.jpg", isDirectory: true),
                      TopShelfSnapshot.storageDirectoryURL(inContainer: linkedContainer)] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func stored(_ name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name, isDirectory: false)
        try jpegBytes.write(to: url)
        return url
    }
    func linked(_ name: String, to target: URL) throws -> URL {
        let url = wideDirectory.appendingPathComponent(name, isDirectory: false)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        return url
    }
    let real = try stored("real.jpg", in: wideDirectory)
    let tooLarge = try stored("large.jpg", in: wideDirectory)
    let empty = try stored("empty.jpg", in: wideDirectory)
    try Data(count: TopShelfSnapshot.maxWideArtworkBytes + 1).write(to: tooLarge)
    try Data().write(to: empty)
    let outside = try stored("outside.jpg", in: neighbour)
    let pending = try stored("pending.part", in: wideDirectory)
    let refused: [(String, String)] = try [
        ("https://fixture.invalid/wide/a.jpg", "a remote https address"),
        ("http://fixture.invalid/wide/a.jpg", "a remote http address"),
        ("", "an empty string"),
        (real.path, "a bare path with no file scheme"),
        ("file://fixture.invalid" + real.path, "a file address that names a host"),
        (real.absoluteString + "?v=2", "a file address with a query"),
        (real.absoluteString + "#top", "a file address with a fragment"),
        (outside.absoluteString, "a .jpg outside the container"),
        (stored("poster.jpg", in: artworkDirectory).absoluteString, "a .jpg in the poster folder"),
        (stored("beside.jpg", in: caches).absoluteString, "a .jpg beside the wide folder"),
        (wideDirectory.appendingPathComponent("../beside.jpg", isDirectory: false).absoluteString,
         "a path that leaves the folder through two dots"),
        (stored("other.jpg", in: neighbourWide).absoluteString, "a .jpg in another container's wide folder"),
        (linked("escape.jpg", to: outside).absoluteString, "a link in the folder that points outside it"),
        (linked("dangling.jpg", to: wideDirectory.appendingPathComponent("gone.jpg", isDirectory: false)).absoluteString,
         "a link to nothing"),
        (linked("renamed.jpg", to: pending).absoluteString, "a link in the folder that points at a temporary file"),
        (wideDirectory.appendingPathComponent("missing.jpg", isDirectory: false).absoluteString, "a missing file"),
        (pending.absoluteString, "a .part file in the folder"),
        (tooLarge.absoluteString, "an oversized file in the folder"),
        (empty.absoluteString, "an empty file in the folder"),
        (stored("earlier.image", in: wideDirectory).absoluteString, "a .image file in the folder"),
        (stored("photo.jpeg", in: wideDirectory).absoluteString, "a .jpeg file in the folder"),
        (stored("LOUD.JPG", in: wideDirectory).absoluteString, "an upper-case extension"),
        (stored("plain", in: wideDirectory).absoluteString, "a file with no extension"),
        (wideDirectory.appendingPathComponent("folder.jpg", isDirectory: false).absoluteString, "a folder named like an image"),
        (stored("nested.jpg", in: subfolder).absoluteString, "a .jpg in a subfolder"),
    ]
    func row(wide: String?) -> TopShelfSnapshot.Item {
        TopShelfSnapshot.Item(id: "tt0111161", type: "movie", title: "A Title", poster: "https://fixture.invalid/poster.jpg",
                              progress: 0.42, wide: wide, context: "Continue Watching", summary: "A short summary.", genre: "Drama")
    }
    func shown(_ wide: String, in directory: URL?) -> TopShelfSnapshot.Item? {
        TopShelfSnapshot.displayable(row(wide: wide), artworkDirectory: artworkDirectory, wideDirectory: directory)
    }
    for (wide, name) in refused {
        check(shown(wide, in: wideDirectory) == row(wide: nil), "\(name) is not wide art: the field is removed and the row is kept")
    }
    check(shown(real.absoluteString, in: wideDirectory) == row(wide: real.absoluteString),
          "a real .jpg file in the managed wide folder is kept, and its address is not rewritten")
    check(shown(real.absoluteString, in: nil) == row(wide: nil), "without a wide folder no wide art is accepted")
    check(shown(real.absoluteString, in: neighbourWide) == row(wide: nil),
          "a file is wide art only for the container whose folder holds it")
    let alias = try linked("alias.jpg", to: real)
    check(shown(alias.absoluteString, in: wideDirectory) == row(wide: alias.absoluteString),
          "a link that stays in the folder and ends at a real .jpg is the file it points at")
    let respelled = URL(fileURLWithPath: "/private" + real.path, isDirectory: false)
    if onDisk(respelled) {
        check(shown(respelled.absoluteString, in: wideDirectory) == row(wide: respelled.absoluteString),
              "the same file reached through another spelling of the container path is still inside the folder")
    }
    func rowArt(poster: String?, wide: String?) -> TopShelfSnapshot.RowArtwork? {
        let item = row(wide: wide).replacingPoster(poster)
        return TopShelfSnapshot.displayable(item, artworkDirectory: artworkDirectory, wideDirectory: wideDirectory)?.rowArtwork
    }
    let livePoster = try stored("local-poster.jpg", in: artworkDirectory)
    let remotePoster = URL(string: "https://fixture.invalid/good.jpeg")!
    check(rowArt(poster: remotePoster.absoluteString, wide: real.absoluteString) == .poster(remotePoster),
          "a valid public poster remains the first choice in rows")
    check(rowArt(poster: livePoster.absoluteString, wide: real.absoluteString) == .poster(livePoster),
          "a local poster still present takes precedence over wide artwork")
    try FileManager.default.removeItem(at: livePoster)
    check(rowArt(poster: livePoster.absoluteString, wide: nil) == nil,
          "a purged local poster has no row image when no wide art was stored")
    check(rowArt(poster: livePoster.absoluteString, wide: "https://fixture.invalid/unsafe.jpg") == nil,
          "a rejected wide image cannot restore a purged local poster")
    check(rowArt(poster: remotePoster.absoluteString, wide: nil) == .poster(remotePoster),
          "public posters need no local image")
    for lost in [nil, livePoster.absoluteString, "http://fixture.invalid/not-safe.jpg"] {
        check(rowArt(poster: lost, wide: real.absoluteString) == .landscape(real),
              "a missing, purged or rejected poster falls back to the validated wide file")
    }
    for (wide, name) in refused {
        check(rowArt(poster: nil, wide: wide) == nil, "a missing poster cannot expose rejected wide art: " + name)
    }
    check(rowArt(poster: nil, wide: nil) == nil, "the original title and actions survive without an image")
    let richStored = richItem.replacingWide(real.absoluteString)
    check(TopShelfSnapshot.displayable(richStored.replacingPoster("http://fixture.invalid/poster.jpg"),
                                       artworkDirectory: artworkDirectory, wideDirectory: wideDirectory) == richStored.replacingPoster(nil),
          "a refused poster is stripped while a managed wide image, context, summary and genre stay on the row")
    check(TopShelfSnapshot.displayable(row(wide: real.absoluteString).replacingProgress(2),
                                       artworkDirectory: artworkDirectory, wideDirectory: wideDirectory) == nil,
          "a row whose progress is out of range is still refused whole, whatever art it names")

    // A link where the folder should be is never followed, even to a folder that holds a real image.
    let linkedWide = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: linkedContainer)
    try FileManager.default.createSymbolicLink(at: linkedWide, withDestinationURL: wideDirectory)
    let throughLink = linkedWide.appendingPathComponent("real.jpg", isDirectory: false)
    check(onDisk(throughLink)
            && TopShelfSnapshot.displayable(row(wide: throughLink.absoluteString), artworkDirectory: nil, wideDirectory: linkedWide)
                == row(wide: nil),
          "a wide folder that is itself a link to another folder gives no wide art")

    section("the reader bounds every string a row carries")

    let accent = "e\u{0301}"   // one character, two Unicode scalars
    func bounded(context: String? = "Continue Watching", summary: String? = "A short summary.",
                 genre: String? = "Drama") -> TopShelfSnapshot.Item? {
        TopShelfSnapshot.displayable(TopShelfSnapshot.Item(id: "tt0111161", type: "movie", title: "A Title", poster: nil, progress: 0.42,
                                                           context: context, summary: summary, genre: genre),
                                     artworkDirectory: nil, wideDirectory: nil)
    }
    check(bounded(context: scalars(80))?.context == scalars(80), "a context label of exactly 80 scalars is kept")
    let longContext = bounded(context: scalars(81))
    check(longContext != nil && longContext?.context == nil && longContext?.summary == "A short summary." && longContext?.genre == "Drama",
          "an over-long context label is dropped: the row, its summary and its genre stay")
    check(bounded(context: String(repeating: accent, count: 40))?.context != nil
            && bounded(context: String(repeating: accent, count: 41)).map { $0.context == nil } == true,
          "a bound counts Unicode scalars, not characters")
    check(bounded(summary: scalars(400))?.summary == scalars(400), "a summary of exactly 400 scalars is kept whole")
    let cutSummary = bounded(summary: scalars(401))
    check(cutSummary?.summary == scalars(400) && cutSummary?.context == "Continue Watching" && cutSummary?.genre == "Drama",
          "an over-long summary is truncated to its first 400 scalars and nothing else on the row changes")
    let accented = bounded(summary: "S" + String(repeating: accent, count: 10_000))?.summary
    check(accented?.unicodeScalars.count == 400 && accented?.hasPrefix("S" + accent) == true,
          "a summary of combining marks is cut by scalars, so it cannot stay long by being few characters")
    check(bounded(genre: scalars(80))?.genre == scalars(80), "a genre of exactly 80 scalars is kept")
    let longGenre = bounded(genre: scalars(81))
    check(longGenre != nil && longGenre?.genre == nil && longGenre?.context == "Continue Watching" && longGenre?.summary == "A short summary.",
          "an over-long genre is dropped: the row, its context label and its summary stay")
    check(bounded(context: "", summary: "", genre: "")
            == TopShelfSnapshot.Item(id: "tt0111161", type: "movie", title: "A Title", poster: nil, progress: 0.42,
                                     context: "", summary: "", genre: ""),
          "empty strings are inside every bound and pass unchanged")

    section("the reader applies the row rules to a whole file, drops repeated titles, and never repairs the file")

    let labels = TopShelfSnapshot.Labels(continueWatching: "Continue Watching", recommended: "Recommended")
    let snapshot = TopShelfSnapshot.snapshotFileURL(inContainer: container)
    func entry(_ id: String, _ type: String, _ title: String, progress: Double = 0, wide: String? = nil, context: String? = nil,
               summary: String? = nil, genre: String? = nil) -> TopShelfSnapshot.Item {
        TopShelfSnapshot.Item(id: id, type: type, title: title, poster: nil, progress: progress, wide: wide, context: context,
                              summary: summary, genre: genre)
    }
    let continuing = [
        entry("tt0000001", "movie", "Stored", progress: 0.25, wide: real.absoluteString, context: "Continue Watching"),
        entry("tt0000002", "series", "Remote", progress: 0.5, wide: "https://fixture.invalid/wide/b.jpg", context: scalars(81),
              summary: scalars(5_000), genre: scalars(81)),
        entry("tt0000003", "movie", "Pending", progress: 0.75, wide: pending.absoluteString),
    ]
    let suggested = [
        entry("tt0000001", "movie", "Repeats a Continue Watching title"),
        entry("tt0000001", "series", "Same id, other type"),
        entry("tt0000004", "movie", "Pick", wide: real.absoluteString),
        entry("tt0000004", "movie", "Pick again"),
        entry("tt0000002", "series", "Repeats another Continue Watching title"),
    ]
    check(TopShelfSnapshot.writeResult(.init(items: continuing, recommended: suggested, layout: .spotlight, labels: labels),
                                       inContainer: container) == .written,
          "publish a file with unusable wide addresses, over-long strings and repeated titles")
    let publishedBytes = try Data(contentsOf: snapshot)
    let read = TopShelfSnapshot.readResult(inContainer: container)
    check(read.status == .ready && read.items.map(\.id) == ["tt0000001", "tt0000002", "tt0000003"],
          "a row is never dropped for its wide art or its strings")
    check(read.items.map(\.wide) == [real.absoluteString, nil, nil],
          "only the stored .jpg survives as wide art: a remote address and a temporary name are removed")
    check(read.items.count == 3 && read.items[1].context == nil && read.items[1].summary == scalars(400) && read.items[1].genre == nil,
          "the string bounds apply to a row read from a file")
    check(read.recommended.map(\.title) == ["Same id, other type", "Pick"],
          "a recommended row equal to a Continue Watching row by type and id is dropped, and a repeated recommended row is kept once")
    check(read.recommended.last?.wide == real.absoluteString, "a recommended row passes the same wide art check")
    check(try Data(contentsOf: snapshot) == publishedBytes, "refusing parts of a file never rewrites, repairs or deletes it")

    let refusedRow = [entry("tt0000009", "movie", "Out of range", progress: 2)]
    let sameTitle = [entry("tt0000009", "movie", "Still suggested")]
    check(TopShelfSnapshot.writeResult(.init(items: refusedRow, recommended: sameTitle, layout: .rows, labels: nil),
                                       inContainer: container) == .written,
          "publish a refused Continue Watching row beside a recommended row for the same title")
    let afterRefusal = TopShelfSnapshot.readResult(inContainer: container)
    check(afterRefusal.items.isEmpty && afterRefusal.recommended == sameTitle,
          "a recommended row stays when the Continue Watching row with its identity was itself refused")

    func readLabels(_ written: TopShelfSnapshot.Labels?) -> TopShelfSnapshot.Labels? {
        _ = TopShelfSnapshot.writeResult(.init(items: [continuing[0]], recommended: [], layout: .rows, labels: written),
                                         inContainer: container)
        return TopShelfSnapshot.readResult(inContainer: container).labels
    }
    check(readLabels(.init(continueWatching: scalars(60), recommended: "Empfohlen"))
            == .init(continueWatching: scalars(60), recommended: "Empfohlen"),
          "section titles of at most 60 scalars are read as written")
    check(readLabels(.init(continueWatching: "Weiterschauen", recommended: scalars(5_000)))
            == .init(continueWatching: "Weiterschauen", recommended: "Recommended"),
          "a section title of 5,000 characters falls back to the English literal and the other title is kept")
    check(readLabels(.init(continueWatching: scalars(61), recommended: ""))
            == .init(continueWatching: "Continue Watching", recommended: "Recommended"),
          "a title one scalar over the bound and an empty title both fall back to the English literals")
    check(readLabels(nil) == nil, "a file without labels still reads as having none")

    check(TopShelfSnapshot.writeResult(.init(items: [], recommended: [], layout: .spotlight, labels: labels),
                                       inContainer: container) == .written,
          "publish an empty content while images are still in the wide folder")
    let emptied = TopShelfSnapshot.readResult(inContainer: container)
    check(emptied.status == .empty && emptied.items.isEmpty && emptied.recommended.isEmpty,
          "both parts empty reads as empty, whatever layout and labels the file carries")
    check(onDisk(real) && onDisk(pending) && onDisk(alias),
          "an empty content with files left in the wide folder still reads as empty: the reader lists and removes nothing there")
} catch {
    check(false, "disposable wide reader fixture failed: \(error)")
}

section("pruning and clearing wide art touch the wide folder and nothing else")

do {
    let container = try disposableDirectory("wide-prune")
    let target = try disposableDirectory("wide-prune-target")
    defer { for directory in [container, target] { try? FileManager.default.removeItem(at: directory) } }
    let artworkDirectory = TopShelfSnapshot.artworkDirectoryURL(inContainer: container)
    let wideDirectory = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
    func stored(_ name: String, in directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name, isDirectory: false)
        try jpegBytes.write(to: url)
        return url
    }
    let keptA = try stored("a.jpg", in: wideDirectory)
    let keptB = try stored("b.jpg", in: wideDirectory)
    let stale = try stored("stale.jpg", in: wideDirectory)
    let leftover = try stored("leftover.part", in: wideDirectory)
    let poster = try stored("poster.webp", in: artworkDirectory)
    let bystander = try stored("another-app.plist", in: container)
    let snapshot = TopShelfSnapshot.snapshotFileURL(inContainer: container)
    check(TopShelfSnapshot.writeResult([TopShelfSnapshot.Item(id: "tt1", type: "movie", title: "Row", poster: nil, progress: 0.5)],
                                       inContainer: container) == .written, "publish a row beside the art folders")

    let respelledB = wideDirectory.appendingPathComponent("sub/../b.jpg", isDirectory: false)
    TopShelfSnapshot.pruneWideArtwork(keeping: [keptA, respelledB], inContainer: container)
    check(onDisk(keptA) && onDisk(keptB), "a prune keeps every named file, however its path is spelled")
    check(!onDisk(stale) && !onDisk(leftover), "a prune removes every other entry, a leftover temporary file included")
    check(onDisk(wideDirectory) && onDisk(poster) && onDisk(snapshot) && onDisk(bystander),
          "a prune leaves the folder itself, the poster folder, the snapshot and other files alone")
    TopShelfSnapshot.pruneWideArtwork(keeping: [], inContainer: container)
    check(!onDisk(keptA) && !onDisk(keptB) && onDisk(wideDirectory), "a prune that keeps nothing empties the folder and leaves it in place")

    let again = try stored("a.jpg", in: wideDirectory)
    TopShelfSnapshot.clearArtworkCache(inContainer: container)
    check(!onDisk(artworkDirectory) && onDisk(again), "clearing the poster folder leaves wide art alone")
    TopShelfSnapshot.clearWideArtworkCache(inContainer: container)
    check(!onDisk(wideDirectory) && onDisk(snapshot) && onDisk(bystander), "clearing wide art removes the wide folder and nothing else")
    TopShelfSnapshot.pruneWideArtwork(keeping: [keptA], inContainer: container)
    TopShelfSnapshot.clearWideArtworkCache(inContainer: container)
    check(!onDisk(wideDirectory) && onDisk(snapshot) && onDisk(bystander), "pruning or clearing a folder that is not there does nothing")

    // A link put where the folder should be is never followed: what it points at is not ours to delete.
    let precious = try stored("precious.jpg", in: target)
    try FileManager.default.createSymbolicLink(at: wideDirectory, withDestinationURL: target)
    TopShelfSnapshot.pruneWideArtwork(keeping: [], inContainer: container)
    check(onDisk(precious) && !onDisk(wideDirectory),
          "a prune removes a link put where the folder should be and leaves the folder it pointed at untouched")
    try FileManager.default.createSymbolicLink(at: wideDirectory, withDestinationURL: target)
    TopShelfSnapshot.clearWideArtworkCache(inContainer: container)
    check(onDisk(precious) && onDisk(target) && !onDisk(wideDirectory),
          "clearing removes such a link and never the folder behind it")
} catch {
    check(false, "disposable wide prune fixture failed: \(error)")
}

section("moving the wide folder into another container")

do {
    let shared = try disposableDirectory("wide-move-shared")
    let own = try disposableDirectory("wide-move-own")
    defer { for directory in [shared, own] { try? FileManager.default.removeItem(at: directory) } }
    func fill(_ container: URL, _ names: [String]) throws -> [URL] {
        let folder = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try names.map { name in
            let file = folder.appendingPathComponent(name, isDirectory: false)
            try jpegBytes.write(to: file)
            return file
        }
    }
    func names(_ container: URL) -> [String] {
        let folder = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }
    let files = try fill(shared, ["a.jpg", "b.jpg", "c.part"])
    let old = try fill(own, ["old.jpg"])
    check(TopShelfSnapshot.moveWideArtwork(keeping: [files[0], files[1]], from: shared, to: own)
            && names(own) == ["a.jpg", "b.jpg"] && !onDisk(files[0].deletingLastPathComponent()) && !onDisk(old[0]),
          "only the named files arrive, what was there before is gone and the source folder is gone")
    check(!TopShelfSnapshot.moveWideArtwork(keeping: [], from: shared, to: own) && names(own).isEmpty,
          "with no source folder nothing arrives, and the destination is still emptied")

    let stuck = try fill(shared, ["a.jpg"])
    let parent = TopShelfSnapshot.storageDirectoryURL(inContainer: own)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parent.path)
    check(!TopShelfSnapshot.moveWideArtwork(keeping: Set(stuck), from: shared, to: own) && !onDisk(stuck[0]) && names(own).isEmpty,
          "a move the system refuses deletes the files instead of leaving them where others can read them")
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: parent.path)
} catch {
    check(false, "disposable wide move fixture failed: \(error)")
}

section("a publication that runs no pass prunes to the wide files it names")

do {
    let container = try disposableDirectory("wide-named")
    defer { try? FileManager.default.removeItem(at: container) }
    let wideDirectory = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
    try FileManager.default.createDirectory(at: wideDirectory, withIntermediateDirectories: true)
    func storedWide(for address: String) throws -> URL {
        guard let url = TopShelfSnapshot.wideArtworkURL(for: address, in: wideDirectory) else {
            throw CocoaError(.fileNoSuchFile)
        }
        try jpegBytes.write(to: url)
        return url
    }
    let leftShelf = try storedWide(for: "https://images.metahub.space/background/big/tt0000417/img")
    let stillShown = try storedWide(for: "https://images.metahub.space/background/big/tt0000439/img")
    let recommendedWide = try storedWide(for: "https://images.metahub.space/background/big/tt0000501/img")
    // A rows publication still names the wide files of its rows; the title that left the shelf names none.
    let rows = TopShelfSnapshot.Content(
        items: [TopShelfSnapshot.Item(id: "tt0000439", type: "movie", title: "Still shown", poster: nil, progress: 0.4,
                                      wide: stillShown.absoluteString)],
        recommended: [TopShelfSnapshot.Item(id: "tt0000501", type: "movie", title: "Pick", poster: nil, progress: 0,
                                            wide: recommendedWide.absoluteString),
                      TopShelfSnapshot.Item(id: "tt0000502", type: "series", title: "No wide", poster: nil, progress: 0)],
        layout: .rows, labels: nil)
    let named = TopShelfSnapshot.wideArtworkNamed(by: rows)
    check(named.map(\.lastPathComponent).sorted() == [stillShown, recommendedWide].map(\.lastPathComponent).sorted(),
          "the wide files a content names are exactly the wide values of both its parts")
    TopShelfSnapshot.pruneWideArtwork(keeping: named, inContainer: container)
    let left = (try? FileManager.default.contentsOfDirectory(atPath: wideDirectory.path)) ?? []
    check(left.sorted() == [stillShown, recommendedWide].map(\.lastPathComponent).sorted() && !onDisk(leftShelf),
          "after a rows publication only the wide files it names remain; the title that left the shelf keeps none")
    let empty = TopShelfSnapshot.Content(items: [], recommended: [], layout: .rows, labels: nil)
    check(TopShelfSnapshot.wideArtworkNamed(by: empty).isEmpty, "an empty content names no wide file")
    let remote = TopShelfSnapshot.Content(
        items: [TopShelfSnapshot.Item(id: "tt0000439", type: "movie", title: "Remote", poster: nil, progress: 0.4,
                                      wide: "https://fixture.invalid/wide.jpg")],
        recommended: [], layout: .rows, labels: nil)
    check(TopShelfSnapshot.wideArtworkNamed(by: remote).isEmpty, "a wide value that is not a file address names no file")
} catch {
    check(false, "disposable named wide fixture failed: \(error)")
}

// MARK: Presentation

section("a spotlight has at most twelve slots: in-progress titles first, then recommended titles")

// In-progress titles are numbered from 1 and recommended titles from 101; the number is also the title, so a
// failed row of a table reads as a list of numbers. A title whose number is in `bare` has no wide art.
func slotItem(_ number: Int, type: String = "movie", wide: Bool = true, progress: Double = 0) -> TopShelfSnapshot.Item {
    TopShelfSnapshot.Item(id: "tt\(9_000_000 + number)", type: type, title: String(number),
                          poster: "https://fixture.invalid/poster/\(number).jpg", progress: progress,
                          wide: wide ? "file:///fixture/top-shelf-wide/\(number).jpg" : nil)
}
func watching(_ count: Int, bare: Set<Int> = []) -> [TopShelfSnapshot.Item] {
    (0..<count).map { slotItem(1 + $0, wide: !bare.contains(1 + $0), progress: 0.5) }
}
func picks(_ count: Int, bare: Set<Int> = []) -> [TopShelfSnapshot.Item] {
    (0..<count).map { slotItem(101 + $0, type: $0.isMultiple(of: 2) ? "movie" : "series", wide: !bare.contains(101 + $0)) }
}
func entries(_ continueWatching: [TopShelfSnapshot.Item], _ recommended: [TopShelfSnapshot.Item]) -> [TopShelfSnapshot.SpotlightEntry] {
    continueWatching.map { TopShelfSnapshot.SpotlightEntry(item: $0, kind: .continueWatching) }
        + recommended.map { TopShelfSnapshot.SpotlightEntry(item: $0, kind: .recommended) }
}

check(TopShelfSnapshot.maxSpotlightItems == 12 && TopShelfSnapshot.minSpotlightItems == 1,
      "a spotlight holds at most twelve items and can start with a single wide title")
check(TopShelfSnapshot.SpotlightKind.continueWatching.rawValue == "continueWatching"
        && TopShelfSnapshot.SpotlightKind.recommended.rawValue == "recommended",
      "the two kinds of spotlight item have stable names")
// In-progress titles, recommended titles, then the slots each part is expected to take.
let slotTable: [(Int, Int, Int, Int)] = [
    (0, 0, 0, 0), (4, 6, 4, 6), (8, 8, 4, 8), (8, 6, 6, 6), (3, 2, 3, 2), (8, 0, 8, 0), (8, 3, 8, 3), (8, 5, 7, 5),
    (7, 4, 7, 4), (5, 3, 5, 3), (2, 8, 2, 8), (0, 8, 0, 8), (0, 4, 0, 4), (1, 1, 1, 1), (12, 12, 2, 10), (12, 0, 8, 0),
]
for (inProgress, recommended, expectedInProgress, expectedRecommended) in slotTable {
    let order = TopShelfSnapshot.spotlightOrder(continueWatching: watching(inProgress), recommended: picks(recommended))
    let expected = entries(Array(watching(inProgress).prefix(expectedInProgress)), Array(picks(recommended).prefix(expectedRecommended)))
    check(order == expected,
          "\(inProgress) in progress and \(recommended) recommended take \(expectedInProgress) and \(expectedRecommended) slots"
            + (order == expected ? "" : " (got \(order.filter { $0.kind == .continueWatching }.count) and \(order.filter { $0.kind == .recommended }.count))"))
}
var slotBoundsHold = true
for inProgress in 0...12 {
    for recommended in 0...12 {
        let order = TopShelfSnapshot.spotlightOrder(continueWatching: watching(inProgress), recommended: picks(recommended))
        let first = order.filter { $0.kind == .continueWatching }.count
        let second = order.count - first
        let partsInOrder = order.prefix(first).allSatisfy { $0.kind == .continueWatching }
        let expected = min(10, recommended)
        if second != expected || first != min(8, inProgress, 12 - expected) || !partsInOrder { slotBoundsHold = false }
    }
}
check(slotBoundsHold,
      "no sizes of the two parts give more than twelve slots, more than eight in-progress slots or more than ten recommended slots")
check(TopShelfSnapshot.spotlightOrder(continueWatching: watching(2, bare: [1, 2]), recommended: picks(2, bare: [101])).count == 4,
      "the slot list does not depend on wide art, so the app can name the slots it still has to store an image for")
let repeatedWatching = [watching(2)[0], watching(2)[1], watching(2)[0].replacingProgress(0.9)]
let repeatedPicks = [slotItem(2), slotItem(1, type: "series"), picks(2)[0], picks(2)[0].replacingWide(nil), picks(2)[1]]
let uniqueOrder = TopShelfSnapshot.spotlightOrder(continueWatching: repeatedWatching, recommended: repeatedPicks)
check(uniqueOrder == entries(watching(2), [slotItem(1, type: "series")] + picks(2)),
      "a title is given one slot: the first row with its type and id, and an in-progress row before a recommended one")
check(Set(uniqueOrder.map(\.item.shelfIdentifier)).count == uniqueOrder.count && uniqueOrder.count == 5,
      "identifiers in a slot list are unique, and the same id under another type is another title")

section("presentation is the one decision between nothing, rows and a spotlight")

func shape(_ presentation: TopShelfSnapshot.Presentation) -> String {
    func titles(_ items: [TopShelfSnapshot.Item]) -> String { items.map(\.title).joined(separator: " ") }
    switch presentation {
    case .none:
        return "none"
    case let .rows(continueWatching, recommended, _):
        return "rows [\(titles(continueWatching))] [\(titles(recommended))]"
    case let .spotlight(shown):
        return "spotlight " + shown.map { "\($0.kind == .continueWatching ? "c" : "r"):\($0.item.title)" }.joined(separator: " ")
    }
}
func rowsOf(_ inProgress: [Int], _ recommended: [Int]) -> String {
    "rows [\(inProgress.map(String.init).joined(separator: " "))] [\(recommended.map(String.init).joined(separator: " "))]"
}
func spotlightOf(_ inProgress: [Int], _ recommended: [Int]) -> String {
    "spotlight " + (inProgress.map { "c:\($0)" } + recommended.map { "r:\($0)" }).joined(separator: " ")
}
func shelf(_ layout: TopShelfSnapshot.Layout, _ continueWatching: [TopShelfSnapshot.Item], _ recommended: [TopShelfSnapshot.Item],
           labels: TopShelfSnapshot.Labels? = nil) -> TopShelfSnapshot.ReadResult {
    .init(status: .ready, items: continueWatching, recommended: recommended, layout: layout, labels: labels)
}
let dailyShelf = shelf(.spotlight, watching(8), picks(16, bare: [101, 102]))
var visited = Set<[String]>()
var balanced = true
for visit in [0, 1, 2, 8, 11, Int.max] {
    guard case let .spotlight(slides) = TopShelfSnapshot.presentation(for: dailyShelf, visit: visit) else {
        balanced = false
        continue
    }
    let fresh = slides.filter { $0.kind == .recommended }
    let keys = slides.map(\.item.id)
    visited.insert(keys)
    if fresh.filter({ $0.item.type == "movie" }).count != 5 || fresh.filter({ $0.item.type == "series" }).count != 5
        || Set(keys).count != 12 || slides.count != 12 || slides.first?.kind != .recommended
        || slides.contains(where: { $0.item.wide == nil }) { balanced = false }
}
check(balanced && visited.count >= 4, "each visit can mix five new movies and five shows with two resume cards")
let prepared = TopShelfSnapshot.preparationOrder(continueWatching: watching(8), recommended: picks(16))
check(prepared.count == 24 && Set(prepared.map(\.item.id)).count == 24
    && prepared.prefix(12).filter { $0.kind == .continueWatching }.count == 2,
      "warm the selected twelve cards first, then unique reserves")
let waiting = watching(3, bare: [1, 2])
let sharedTitle = waiting[2].replacingProgress(0)
let reserveOrder = TopShelfSnapshot.preparationOrder(continueWatching: waiting, recommended: [sharedTitle] + picks(15))
check(reserveOrder.filter { $0.item.id == sharedTitle.id }.map(\.kind) == [.continueWatching],
      "an overlapping reserve keeps its resume identity even when the first two posters are missing")
let presentationTable: [(String, TopShelfSnapshot.ReadResult, String)] = [
    ("rows requested gives rows, even when every title has wide art",
     shelf(.rows, watching(4), picks(6)), rowsOf(Array(1...4), Array(101...106))),
    ("one in-progress title fills the shelf, even before any other artwork arrives",
     shelf(.spotlight, watching(1), []), spotlightOf([1], [])),
    ("a spotlight with two wide items keeps both",
     shelf(.spotlight, watching(1), picks(1)), spotlightOf([1], [101])),
    ("a spotlight whose recommendations only have two wide images shows those two",
     shelf(.spotlight, [], picks(5, bare: [102, 104, 105])), spotlightOf([], [101, 103])),
    ("a missing Continue Watching image does not suppress other usable resume slots",
     shelf(.spotlight, watching(4, bare: [2]), picks(6)), spotlightOf([1, 3, 4], Array(101...106))),
    ("no wide image at all preserves every poster",
     shelf(.spotlight, [], picks(2, bare: [101, 102])), rowsOf([], [101, 102])),
    ("one in-progress title without wide art gives rows however many recommended titles have it",
     shelf(.spotlight, watching(1, bare: [1]), picks(8)), rowsOf([1], Array(101...108))),
    ("ten wide items split four and six",
     shelf(.spotlight, watching(4), picks(6)), spotlightOf(Array(1...4), Array(101...106))),
    ("eight in progress and eight recommended split four and eight",
     shelf(.spotlight, watching(8), picks(8)), spotlightOf(Array(1...4), Array(101...108))),
    ("three in progress and two recommended gives five",
     shelf(.spotlight, watching(3), picks(2)), spotlightOf(Array(1...3), [101, 102])),
    ("eight in progress and no recommended gives eight",
     shelf(.spotlight, watching(8), []), spotlightOf(Array(1...8), [])),
    ("in-progress titles take more slots when recommendations are short",
     shelf(.spotlight, watching(8), picks(3)), spotlightOf(Array(1...8), Array(101...103))),
    ("a recommended item without wide art is skipped",
     shelf(.spotlight, watching(4), picks(6, bare: [103])), spotlightOf(Array(1...4), [101, 102, 104, 105, 106])),
    ("ready recommendations fill in for missing art",
     shelf(.spotlight, watching(4), picks(8, bare: [101])), spotlightOf(Array(1...4), Array(102...108))),
    ("an in-progress title outside the slots needs no wide art",
     shelf(.spotlight, watching(8, bare: [5, 6, 7, 8]), picks(8)), spotlightOf(Array(1...4), Array(101...108))),
    ("in-progress titles alone are a spotlight when no recommended title has wide art",
     shelf(.spotlight, watching(4), picks(6, bare: Set(101...106))), spotlightOf(Array(1...4), [])),
    ("no in-progress titles and four wide recommended gives a spotlight of four",
     shelf(.spotlight, [], picks(4)), spotlightOf([], Array(101...104))),
    ("exactly three wide slots are a spotlight",
     shelf(.spotlight, watching(2), picks(1)), spotlightOf([1, 2], [101])),
    ("rows never carry more than eight titles in a section, whatever the result holds",
     shelf(.rows, watching(9), picks(9)), rowsOf(Array(1...8), Array(101...108))),
    ("a title is shown once in a spotlight",
     shelf(.spotlight, repeatedWatching, repeatedPicks), spotlightOf([1, 2], [1, 101, 102])),
    ("a title is shown once in rows",
     shelf(.rows, repeatedWatching, repeatedPicks), rowsOf([1, 2], [1, 101, 102])),
    ("nothing gives none", shelf(.spotlight, [], []), "none"),
    ("nothing gives none for the rows layout as well", shelf(.rows, [], []), "none"),
    ("a result with no readable file gives none", .init(status: .noContainer, items: []), "none"),
]
for (name, input, expected) in presentationTable {
    let got = shape(TopShelfSnapshot.presentation(for: input))
    check(got == expected, name + (got == expected ? "" : " (got: \(got))"))
}
if case let .spotlight(shown) = TopShelfSnapshot.presentation(for: shelf(.spotlight, repeatedWatching, repeatedPicks)) {
    check(Set(shown.map(\.item.shelfIdentifier)).count == shown.count && shown.count == 5, "identifiers in a spotlight are unique")
    check(shown.first == TopShelfSnapshot.SpotlightEntry(item: watching(1)[0], kind: .continueWatching),
          "a repeated title keeps the row that came first, with that row's progress")
} else {
    check(false, "identifiers in a spotlight are unique")
}
check(TopShelfSnapshot.presentation(for: shelf(.spotlight, watching(4), picks(6))) == .spotlight(entries(watching(4), picks(6))),
      "a spotlight entry carries the whole row and says which part it came from")

func rowLabels(_ labels: TopShelfSnapshot.Labels?) -> TopShelfSnapshot.Labels? {
    guard case let .rows(_, _, shown) = TopShelfSnapshot.presentation(for: shelf(.rows, watching(1), picks(1), labels: labels)) else {
        return nil
    }
    return shown
}
let english = TopShelfSnapshot.Labels(continueWatching: "Continue Watching", recommended: "Recommended")
check(rowLabels(nil) == english, "missing labels fall back to the English literals")
check(rowLabels(.init(continueWatching: "Weiterschauen", recommended: "Empfohlen"))
        == .init(continueWatching: "Weiterschauen", recommended: "Empfohlen"),
      "section titles that came with the rows are shown as they are")
check(rowLabels(.init(continueWatching: "Weiterschauen", recommended: scalars(61)))
        == .init(continueWatching: "Weiterschauen", recommended: "Recommended")
        && rowLabels(.init(continueWatching: "", recommended: "Empfohlen")) == .init(continueWatching: "Continue Watching", recommended: "Empfohlen"),
      "an over-long or empty section title falls back by itself, whoever built the result")

section("what the shelf shows follows the wide images on disk at the moment of the read")

do {
    let container = try disposableDirectory("presentation")
    defer { try? FileManager.default.removeItem(at: container) }
    let wideDirectory = TopShelfSnapshot.wideArtworkDirectoryURL(inContainer: container)
    try FileManager.default.createDirectory(at: wideDirectory, withIntermediateDirectories: true)
    let snapshot = TopShelfSnapshot.snapshotFileURL(inContainer: container)
    let labels = TopShelfSnapshot.Labels(continueWatching: "Weiterschauen", recommended: "Empfohlen")
    // Store one image for a row and return the row naming it, the way the app publishes a slot.
    func storingWide(_ item: TopShelfSnapshot.Item) throws -> TopShelfSnapshot.Item {
        guard let file = TopShelfSnapshot.wideArtworkURL(for: "https://images.fixture.invalid/background/\(item.type)/\(item.id)",
                                                         in: wideDirectory) else { throw CocoaError(.fileNoSuchFile) }
        try jpegBytes.write(to: file)
        return item.replacingWide(file.absoluteString)
    }
    func wideFile(_ item: TopShelfSnapshot.Item) throws -> URL {
        guard let wide = item.wide, let url = URL(string: wide) else { throw CocoaError(.fileNoSuchFile) }
        return url
    }
    func shown() -> TopShelfSnapshot.Presentation {
        TopShelfSnapshot.presentation(for: TopShelfSnapshot.readResult(inContainer: container))
    }
    let continuing = try watching(4).map(storingWide)
    let suggested = try picks(6).map(storingWide)
    let bare: (TopShelfSnapshot.Item) -> TopShelfSnapshot.Item = { $0.replacingWide(nil) }

    check(TopShelfSnapshot.writeResult(.init(items: continuing, recommended: suggested, layout: .spotlight, labels: labels),
                                       inContainer: container) == .written,
          "publish four in-progress and six recommended titles, each with a stored wide image")
    let publishedBytes = try Data(contentsOf: snapshot)
    check(shown() == .spotlight(entries(continuing, suggested)), "with every wide image on disk the shelf is a spotlight of all ten, in order")

    let firstWide = try wideFile(continuing[0])
    try FileManager.default.removeItem(at: firstWide)
    check(shown() == .spotlight(entries(Array(continuing.dropFirst()), suggested)),
          "losing one wide file preserves the remaining resume carousel in order")
    try jpegBytes.write(to: firstWide)
    check(shown() == .spotlight(entries(continuing, suggested)), "once that image is back the same file is a spotlight again")

    let thirdPick = try wideFile(suggested[2])
    try FileManager.default.removeItem(at: thirdPick)
    check(shown() == .spotlight(entries(continuing, Array(suggested[0...1] + suggested[3...5]))),
          "with one recommended wide image gone the spotlight leaves that title out and keeps the other nine")
    try jpegBytes.write(to: thirdPick)

    try FileManager.default.removeItem(at: wideDirectory)
    if case let .rows(first, second, titles) = shown() {
        check(first == continuing.map(bare) && second == suggested.map(bare) && titles == labels,
              "with the wide folder gone the shelf is rows of every title, under the published section titles")
        check((first + second).allSatisfy { $0.poster?.hasPrefix("https://") == true }, "and every row still has its poster")
    } else {
        check(false, "with the wide folder gone the shelf is rows with posters")
    }
    check(try Data(contentsOf: snapshot) == publishedBytes, "falling back to rows never rewrites the published file")

    try FileManager.default.createDirectory(at: wideDirectory, withIntermediateDirectories: true)
    for item in continuing + suggested { try jpegBytes.write(to: try wideFile(item)) }
    check(shown() == .spotlight(entries(continuing, suggested)), "restore every wide image")

    // A file another app wrote into a shared group: nothing in it that the app would not have published is shown.
    let remoteWide = "https://fixture.invalid/wide/forged.jpg"
    let pendingWide = wideDirectory.appendingPathComponent("forged.part", isDirectory: false)
    try jpegBytes.write(to: pendingWide)
    let seventh = try storingWide(slotItem(107))
    let eighth = try storingWide(slotItem(108, type: "series"))
    let ninth = try storingWide(slotItem(109))
    let longTitle = scalars(5_000)
    func forge(items: [TopShelfSnapshot.Item], recommended: [TopShelfSnapshot.Item]) throws {
        try encoder.encode(TopShelfSnapshot.Payload(version: TopShelfSnapshot.currentVersion, writtenAt: Date(), items: items,
                                                    recommended: recommended, layout: "spotlight",
                                                    labels: .init(continueWatching: longTitle, recommended: longTitle)))
            .write(to: snapshot)
    }
    try forge(items: [continuing[0].replacingWide(remoteWide), continuing[1].replacingWide(pendingWide.absoluteString)],
              recommended: [continuing[0].replacingProgress(0)] + suggested + [seventh, ninth])
    if case let .rows(first, second, titles) = shown() {
        check(first == [bare(continuing[0]), bare(continuing[1])],
              "a remote address and a temporary name are never shown as wide art, so those in-progress titles are rows")
        check(second == suggested + [seventh, ninth],
              "classic rows use the next eligible title when an earlier one duplicates a resume item")
        check(titles == english, "a section title of 5,000 characters is not shown")
    } else {
        check(false, "a forged file with unusable wide art for its in-progress titles is shown as rows")
    }
    try forge(items: [], recommended: [suggested[0], suggested[1].replacingWide(remoteWide),
                                       suggested[2].replacingWide(pendingWide.absoluteString), suggested[3], suggested[4],
                                       suggested[5], seventh, eighth, ninth])
    check(shown() == .spotlight(entries([], [suggested[0], suggested[3], suggested[4], suggested[5], seventh, eighth, ninth])),
          "a forged spotlight shows only titles whose wide image is a stored .jpg, including valid reserves")

    check(TopShelfSnapshot.writeResult(.init(items: [], recommended: [], layout: .spotlight, labels: labels),
                                       inContainer: container) == .written,
          "publish an empty content and leave the wide images behind")
    check(shown() == .none && (continuing + suggested).allSatisfy { (try? wideFile($0)).map(onDisk) == true },
          "an empty content with leftover wide files renders nothing")
} catch {
    check(false, "disposable presentation fixture failed: \(error)")
}

// MARK: Trailer link

section("a trailer link is built and parsed by the same grammar as an open link")

func parsed(_ text: String) -> TopShelfSnapshot.Link? { URL(string: text).flatMap(TopShelfSnapshot.parse) }
let trailerLink = TopShelfSnapshot.trailerURL(type: "movie", id: "tt0111161")
check(trailerLink?.absoluteString == "vortx://trailer?type=movie&id=tt0111161",
      "trailerURL uses the bundle scheme, the host trailer and the two query names of an open link")
check(trailerLink.flatMap(TopShelfSnapshot.parse) == .trailer(type: "movie", id: "tt0111161"),
      "the new builder round-trips through parse")
check(trailerLink.flatMap(TopShelfSnapshot.parse) != .open(type: "movie", id: "tt0111161")
        && TopShelfSnapshot.openURL(type: "movie", id: "tt0111161").flatMap(TopShelfSnapshot.parse) == .open(type: "movie", id: "tt0111161"),
      "the two kinds of link for one title never parse as each other")
let awkwardIDs = ["tmdb:1396", "kitsu:1:2", "a&b=c d", "id?x#y", "s\u{00e9}rie/1", String(repeating: "x", count: 256)]
check(awkwardIDs.allSatisfy { id in
          TopShelfSnapshot.trailerURL(type: "series", id: id).flatMap(TopShelfSnapshot.parse) == .trailer(type: "series", id: id)
              && TopShelfSnapshot.openURL(type: "series", id: id).flatMap(TopShelfSnapshot.parse) == .open(type: "series", id: id)
      },
      "ids with separators, spaces and other reserved characters round-trip in both kinds of link")

// One query, both hosts: the expected type and id, or nil when the link must be refused.
let exact256 = String(repeating: "x", count: 256)
let grammar: [(String, String, (type: String, id: String)?)] = [
    ("a film", "?type=movie&id=tt0111161", ("movie", "tt0111161")),
    ("a series", "?type=series&id=tt0903747", ("series", "tt0903747")),
    ("either order of the query", "?id=tt0111161&type=movie", ("movie", "tt0111161")),
    ("an upper-case type", "?type=MOVIE&id=tt0111161", ("movie", "tt0111161")),
    ("an id with a colon", "?type=movie&id=tmdb:1396", ("movie", "tmdb:1396")),
    ("an id with spaces around it", "?type=movie&id=%20tt1%20", ("movie", "tt1")),
    ("an id of exactly 256 characters", "?type=movie&id=\(exact256)", ("movie", exact256)),
    ("an id over 256 characters", "?type=movie&id=\(exact256)x", nil),
    ("another type", "?type=channel&id=tt1", nil),
    ("a live type", "?type=tv&id=tt1", nil),
    ("a path where the type should be", "?type=../../etc&id=tt1", nil),
    ("a missing id", "?type=movie", nil),
    ("a missing type", "?id=tt1", nil),
    ("an empty id", "?type=movie&id=", nil),
    ("an id of spaces", "?type=movie&id=%20%20", nil),
    ("a repeated id", "?type=movie&id=tt1&id=tt2", ("movie", "tt1")),
    ("a repeated type", "?type=movie&type=series&id=tt1", ("movie", "tt1")),
    ("no query", "", nil),
]
for (name, query, expected) in grammar {
    let open = parsed("vortx://open" + query)
    let trailer = parsed("vortx://trailer" + query)
    check(open == expected.map { TopShelfSnapshot.Link.open(type: $0.type, id: $0.id) }
            && trailer == expected.map { TopShelfSnapshot.Link.trailer(type: $0.type, id: $0.id) },
          "\(name) gets the same answer in a trailer link as in an open link")
}
check(parsed("VORTX://TRAILER?type=Series&id=tt0903747") == .trailer(type: "series", id: "tt0903747"),
      "the scheme and the host of a trailer link are case-insensitive, as for open")
check(parsed("vortx://play?type=movie&id=tt1") == nil && parsed("vortx://resume?type=movie&id=tt1") == nil,
      "hosts play and resume are rejected")
check(parsed("vortx://trailers?type=movie&id=tt1") == nil && parsed("vortx://open.trailer?type=movie&id=tt1") == nil
        && parsed("vortx:///trailer?type=movie&id=tt1") == nil && parsed("vortx:trailer?type=movie&id=tt1") == nil,
      "a host that only resembles trailer, a path named trailer and a link with no host are rejected")
check(parsed("https://vortx.tv/trailer?type=movie&id=tt1") == nil && parsed("vortx-lite://trailer?type=movie&id=tt1") == nil
        && parsed("other-app://trailer?type=movie&id=tt1") == nil,
      "a foreign scheme is still ignored, whatever its host")
check(TopShelfSnapshot.hasValidAction(type: "movie", id: "tt0111161") && TopShelfSnapshot.hasValidAction(type: "series", id: "tmdb:1396")
        && !TopShelfSnapshot.hasValidAction(type: "channel", id: "tt1") && !TopShelfSnapshot.hasValidAction(type: "movie", id: "")
        && !TopShelfSnapshot.hasValidAction(type: "movie", id: exact256 + "x") && !TopShelfSnapshot.hasValidAction(type: "Movie", id: "tt1"),
      "hasValidAction is unchanged: it is still the open link of the exact type and id that must round-trip")
check((awkwardIDs + ["", " tt1 ", exact256 + "x"]).allSatisfy { id in
          ["movie", "series", "channel", "Movie"].allSatisfy { type in
              TopShelfSnapshot.hasValidAction(type: type, id: id)
                  == (TopShelfSnapshot.trailerURL(type: type, id: id).flatMap(TopShelfSnapshot.parse) == .trailer(type: type, id: id))
          }
      },
      "a title has a trailer link that parses back to it exactly when it has a valid action")

// MARK: Result

print("\n\(checks - failures)/\(checks) checks passed")
if failures > 0 {
    print("FAILED: \(failures)")
    exit(1)
}
print("OK")

    }
}
