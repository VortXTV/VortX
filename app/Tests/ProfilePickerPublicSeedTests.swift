import Foundation
import Combine
import CoreGraphics
import Darwin

// The runner inserts the shipping model and controller. Only cache location, image I/O and
// URLSession are replaced. The real request, JSON decoding, ranking and rotation all run here.
@MainActor private enum FixtureCacheBoundary {
    static var seedURL: URL?
}

private struct VXPosterImage: Equatable, Sendable {
    let marker: Int
    let size: CGSize
}

@MainActor private enum PosterImageLoader {
    static var images: [String: VXPosterImage] = [:]
    static var loads: [String] = []
    static var pending: CheckedContinuation<Void, Never>?
    static var hold = false

    static func install(_ movie: ProfilePickerMovie, width: Int = 1920, height: Int = 1080, maxPixel: Int = 1920) {
        let url = URL(string: movie.background)!
        images[HeroArtworkQualityPolicy.decodedCacheIdentity(url: url, maxPixel: maxPixel)] =
            VXPosterImage(marker: images.count, size: CGSize(width: width, height: height))
    }

    static func load(_ raw: String?, maxPixel: CGFloat = 900) async -> VXPosterImage? {
        guard let raw, let url = URL(string: raw) else { return nil }
        loads.append(raw)
        if hold { await withCheckedContinuation { pending = $0 } }
        // Deliberately let a cancelled caller receive a late image.
        return images[HeroArtworkQualityPolicy.decodedCacheIdentity(url: url, maxPixel: Int(maxPixel))]
    }
}

/* ACTUAL_META_PREVIEW */

private enum AddonClient {
    /* ACTUAL_CINEMETA_CONSTANT */
}

@MainActor private enum FixtureCatalogBoundary {
    static var pending: [String: CheckedContinuation<Data, Never>] = [:]
    static var requests: [String] = []

    static func receive(_ url: URL) async -> Data {
        let type = url.pathComponents[2]
        requests.append(url.absoluteString)
        precondition(pending[type] == nil)
        return await withCheckedContinuation { pending[type] = $0 }
    }

    static func release(_ type: String, _ rows: [[String: Any]] = []) throws {
        let data = try JSONSerialization.data(withJSONObject: ["metas": rows])
        pending.removeValue(forKey: type)?.resume(returning: data)
    }
}

private struct URLSession: Sendable {
    let configured: Bool
    init(configuration: URLSessionConfiguration) {
        configured = configuration.httpCookieStorage == nil && configuration.urlCredentialStorage == nil &&
            configuration.urlCache == nil && configuration.timeoutIntervalForResource <= 6
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, request.httpMethod == "GET", configured,
              request.value(forHTTPHeaderField: "Authorization") == nil else { throw URLError(.badURL) }
        let data = await FixtureCatalogBoundary.receive(url)
        return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

/* ACTUAL_PUBLIC_MOVIE */

/* ACTUAL_ARTWORK_CLASS */

@MainActor private extension ProfilePickerArtwork {
    static var fixtureByteLimit: Int { publicSeedByteLimit }
    static var fixtureLifetime: TimeInterval { publicSeedLifetime }
    static func fixtureValidID(_ id: String) -> Bool { publicMovieID(id) }
    static func fixtureRead() -> [ProfilePickerMovie] { readPublicSeed()?.movies ?? [] }
    static func fixtureDrainWrites() { seedWriter.sync {} }
    static func fixtureWriteRaw(_ entries: [ProfilePickerMovie], version: Int = 2,
                                savedAt: Date = Date()) throws {
        let seed = PublicSeed(version: version, savedAt: savedAt, movies: entries)
        let url = FixtureCacheBoundary.seedURL!
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(seed).write(to: url, options: .atomic)
    }
    var fixtureCandidates: [ProfilePickerMovie] { candidates }
}

private struct FixtureFailure: Error {
    let message: String
}

@MainActor private func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw FixtureFailure(message: message) }
}

@main private enum ProfilePickerPublicSeedTests {
    @MainActor static func main() async {
        let watchdog = Task.detached {
            do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { return }
            FileHandle.standardError.write(Data("FAIL fixture watchdog expired\n".utf8))
            exit(124)
        }
        defer { watchdog.cancel() }
        do {
            guard CommandLine.arguments.count == 2 else { throw FixtureFailure(message: "supply a disposable cache-file path") }
            let url = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
            try check(url.path.contains("/profile-picker-public-seed.") && url.lastPathComponent == "public-seed.json",
                      "cache path must belong to this runner's retained receipt")
            FixtureCacheBoundary.seedURL = url
            try cacheReadCases(url)
            try await warmLoadCase(url)
            try await catalogCases(url)
            try await displayCases()
            print("PASS production public picker startup, daily refresh, ordered wide art, rotation and cancellation")
        } catch let failure as FixtureFailure {
            FileHandle.standardError.write(Data("FAIL \(failure.message)\n".utf8))
            exit(1)
        } catch {
            FileHandle.standardError.write(Data("FAIL fixture file operation: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func movie(_ number: Int) -> ProfilePickerMovie {
        ProfilePickerMovie(id: "tt\(100_000 + number)", name: "Public title \(number)")
    }

    @MainActor private static func cacheReadCases(_ url: URL) throws {
        try check(ProfilePickerArtwork.fixtureByteLimit == 32_768, "public metadata byte cap changed")
        try check(ProfilePickerArtwork.fixtureLifetime == 30 * 24 * 60 * 60, "seed TTL changed")
        try check(ProfilePickerArtwork.pixelBudget(display: 3840, hdOnly: false) == 3840 &&
                  ProfilePickerArtwork.pixelBudget(display: 3840, hdOnly: true) == 1920 &&
                  ProfilePickerArtwork.pixelBudget(display: 1920, hdOnly: false) == 1920,
                  "high-resolution Mac picker or the HD-only limit regressed")
        for valid in ["tt12345", "tt0111161", "tt123456789012"] {
            try check(ProfilePickerArtwork.fixtureValidID(valid), "valid public IMDb identifier rejected")
        }
        for id in ["", "tt", "tt1234", "tt1234567890123", "TT12345", "tt１２３４５", "tt1234x",
                   " tt12345", "tt12345 ", "tt12345:1:1", "tt12345/../secret", "tt12345?token=secret"] {
            try check(!ProfilePickerArtwork.fixtureValidID(id), "non-public identifier admitted: \(id)")
        }
        let one = movie(1)
        for version in [0, 3, -1] {
            try ProfilePickerArtwork.fixtureWriteRaw([one], version: version)
            try check(ProfilePickerArtwork.fixtureRead().isEmpty, "unsupported cache schema was accepted")
        }
        for offset in [120, -ProfilePickerArtwork.fixtureLifetime - 60] {
            try ProfilePickerArtwork.fixtureWriteRaw([one], savedAt: Date().addingTimeInterval(offset))
            try check(ProfilePickerArtwork.fixtureRead().isEmpty, "future or expired cache timestamp was accepted")
        }
        for offset in [30, -ProfilePickerArtwork.fixtureLifetime + 60] {
            try ProfilePickerArtwork.fixtureWriteRaw([one], savedAt: Date().addingTimeInterval(offset))
            try check(ProfilePickerArtwork.fixtureRead() == [one], "unexpired public seed was rejected")
        }
        let thirteen = (0..<13).map(movie)
        try ProfilePickerArtwork.fixtureWriteRaw(thirteen)
        try check(ProfilePickerArtwork.fixtureRead().isEmpty, "oversized candidate array must fail closed")
        try ProfilePickerArtwork.fixtureWriteRaw(Array(thirteen.prefix(12)))
        try check(ProfilePickerArtwork.fixtureRead().count == 12, "bounded public pool was rejected")
        let mixed = [ProfilePickerMovie(id: "tt12345", name: " First Public Name "),
                     ProfilePickerMovie(id: "tt12345", name: "Duplicate"),
                     ProfilePickerMovie(id: "tt56789", name: "   \n"),
                     ProfilePickerMovie(id: "not-an-imdb-id", name: "Private-shaped ID"),
                     ProfilePickerMovie(id: "tt23456", name: String(repeating: "x", count: 801)), one]
        try ProfilePickerArtwork.fixtureWriteRaw(mixed)
        let read = ProfilePickerArtwork.fixtureRead()
        try check(read.map(\.id) == ["tt12345", one.id] && read.first?.name == "First Public Name",
                  "reader failed ID/name validation or duplicate suppression")

        try ProfilePickerArtwork.fixtureWriteRaw([one, movie(2)], version: 1)
        var legacy = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        var records = legacy["movies"] as! [[String: Any]]
        records[1]["poster"] = "https://unknown.invalid/secret?token=secret"
        legacy["movies"] = records
        try JSONSerialization.data(withJSONObject: legacy).write(to: url)
        let migrated = ProfilePickerArtwork.fixtureRead()
        try check(migrated.first == movie(2) &&
                  migrated.first?.background == "https://images.metahub.space/background/big/tt100002/img" &&
                  migrated.first?.logo == "https://images.metahub.space/logo/medium/tt100002/img",
                  "legacy pin or untrusted artwork URL survived the migration")
        for corrupt in [Data(), Data("{}".utf8), Data("{not-json".utf8), Data([0xff, 0xfe, 0x00])] {
            try corrupt.write(to: url, options: .atomic)
            try check(ProfilePickerArtwork.fixtureRead().isEmpty, "corrupt metadata must fail closed")
        }
        try ProfilePickerArtwork.fixtureWriteRaw([one])
        var oversized = try Data(contentsOf: url)
        oversized.append(Data(repeating: 0x20, count: ProfilePickerArtwork.fixtureByteLimit + 1))
        try oversized.write(to: url, options: .atomic)
        try check(ProfilePickerArtwork.fixtureRead().isEmpty, "oversized JSON must fail before decode")
        try FileManager.default.removeItem(at: url)
        try check(ProfilePickerArtwork.fixtureRead().isEmpty, "missing cache should fall back to a public request")
        FixtureCacheBoundary.seedURL = nil
        try check(ProfilePickerArtwork.fixtureRead().isEmpty, "unavailable Caches directory should be cosmetic")
        FixtureCacheBoundary.seedURL = url
        print("PASS public-only cache migration, safe URLs, size, timestamps, schema, duplicates and malformed records")
    }

    @MainActor private static func warmLoadCase(_ url: URL) async throws {
        let old = Date().addingTimeInterval(-2 * 86_400)
        let entries = (1...3).map(movie)
        try ProfilePickerArtwork.fixtureWriteRaw(entries, savedAt: old)
        let artwork = ProfilePickerArtwork()
        try check(artwork.fixtureCandidates == entries, "warm public metadata must be available immediately")
        for entry in entries { PosterImageLoader.install(entry) }
        let refresh = Task { await artwork.refresh() }
        while FixtureCatalogBoundary.pending.count < 2 { await Task.yield() }
        let paint = Task { await artwork.display(maxPixel: 1920, still: true) }
        for _ in 0..<500 where artwork.frame == nil { await Task.yield() }
        let beforeResponse = artwork.frame?.movie
        try FixtureCatalogBoundary.release("movie")
        try FixtureCatalogBoundary.release("series")
        await paint.value
        await refresh.value
        try check(beforeResponse == entries.first, "warm load waited for the held catalog")
        try check(PosterImageLoader.loads == [entries[0].background], "still mode preloaded extra artwork")
        try check(artwork.fixtureCandidates == entries, "empty refresh cleared the valid seed")
        try check(Set(FixtureCatalogBoundary.requests) ==
                  Set(["movie", "series"].map { "\(AddonClient.cinemeta)/catalog/\($0)/top/genre=Family.json" }),
                  "picker escaped the fixed public Family catalogue")
        ProfilePickerArtwork.fixtureDrainWrites()
        let next = ProfilePickerArtwork()
        try check(next.fixtureCandidates.first == entries[1], "the previous opener was pinned across presentations")
        await next.display(maxPixel: 1920, still: true)
        ProfilePickerArtwork.fixtureDrainWrites()
        try check(ProfilePickerArtwork().fixtureCandidates.first == entries[2], "the public order stopped advancing")
        let envelope = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let records = envelope["movies"] as! [[String: Any]]
        try check(Set(envelope.keys) == Set(["version", "savedAt", "movies"]) &&
                  records.allSatisfy { Set($0.keys) == Set(["id", "name"]) }, "cache acquired private or URL fields")
        let stamp = envelope["savedAt"] as! Double
        try check(abs(stamp - old.timeIntervalSinceReferenceDate) < 0.1, "offline rotation extended stale seed lifetime")
        print("PASS held catalog never blocks a warm frame, no still-mode prefetch, next launch advances without renewing stale data")
    }

    @MainActor private static func catalogCases(_ url: URL) async throws {
        try FileManager.default.removeItem(at: url)
        let artwork = ProfilePickerArtwork()
        let year = Calendar(identifier: .gregorian).component(.year, from: Date())
        let series = (10...17).map { i -> [String: Any] in
            ["type": "series", "id": movie(i).id, "name": movie(i).name, "releaseInfo": "\(year - 1)-",
             "genres": ["Family", "Comedy"], "poster": "https://untrusted.invalid/private?token=secret"]
        }
        let movies = (20...27).map { i -> [String: Any] in
            ["type": "movie", "id": movie(i).id, "name": movie(i).name, "year": year]
        }
        let invalid: [[String: Any]] = [
            ["type": "movie", "id": "tt99991", "name": "Adult", "year": year, "adult": true],
            ["type": "movie", "id": "tt99992", "name": "Other genre", "year": year, "genres": ["Horror"]],
            ["type": "movie", "id": "tt99993", "name": "Upcoming", "year": year + 1],
            ["type": "movie", "id": "tt99994", "name": "Old", "year": year - 30],
            ["type": "movie", "id": "tt99995?query", "name": "Bad ID", "year": year],
            ["type": "series", "id": "tt99996", "name": "Wrong type", "year": year],
            ["type": "movie", "id": "tt99997", "name": "   ", "year": year],
            ["type": "movie", "id": "tt99998", "name": "Adult", "year": year, "adult": "yes"]
        ]
        let refresh = Task { await artwork.refresh() }
        while FixtureCatalogBoundary.pending.count < 2 { await Task.yield() }
        try FixtureCatalogBoundary.release("series", series)
        while artwork.fixtureCandidates.isEmpty { await Task.yield() }
        try check(FixtureCatalogBoundary.pending["movie"] != nil && artwork.fixtureCandidates.count == 8,
                  "the first usable page waited for the other source")
        try FixtureCatalogBoundary.release("movie", invalid + movies + movies)
        await refresh.value
        let pool = artwork.fixtureCandidates
        let movieIDs = Set((20...27).map { movie($0).id })
        let seriesIDs = Set((10...17).map { movie($0).id })
        try check(pool.count == 12 && Set(pool.map(\.id)).count == 12, "mixed pool lost its cap or duplicate guard")
        try check(pool.allSatisfy { movieIDs.contains($0.id) || seriesIDs.contains($0.id) },
                  "adult, old, future, wrong-genre, malformed or mismatched title escaped the filters")
        try check(zip(pool, pool.dropFirst()).allSatisfy { movieIDs.contains($0.id) != movieIDs.contains($1.id) },
                  "movies and series were not interleaved")
        ProfilePickerArtwork.fixtureDrainWrites()
        let data = try Data(contentsOf: url)
        try check(!String(decoding: data, as: UTF8.self).contains("secret") && data.count <= 32_768,
                  "cache persisted an untrusted URL or exceeded its byte cap")
        let fresh = ProfilePickerArtwork()
        let calls = FixtureCatalogBoundary.requests.count
        await fresh.refresh()
        try check(FixtureCatalogBoundary.requests.count == calls, "fresh same-day cache made redundant requests")
        let tomorrow = Date().addingTimeInterval(86_400)
        let nextDay = Task { await fresh.refresh(now: tomorrow) }
        while FixtureCatalogBoundary.pending.count < 2 { await Task.yield() }
        try FixtureCatalogBoundary.release("movie", movies)
        try FixtureCatalogBoundary.release("series", series)
        await nextDay.value
        try check(fresh.fixtureCandidates.first != pool.first, "next day still opened on the same title")
        ProfilePickerArtwork.fixtureDrainWrites()
        print("PASS cold first-page delivery, mixed recent Family pages, adult and genre guards, deduplication, daily refresh")
    }

    @MainActor private static func displayCases() async throws {
        let entries = (30...35).map(movie)
        try ProfilePickerArtwork.fixtureWriteRaw(entries)
        PosterImageLoader.loads = []
        PosterImageLoader.install(entries[0], width: 500, height: 750)
        PosterImageLoader.install(entries[1], width: 640, height: 360)
        PosterImageLoader.install(entries[2], width: 1920, height: 600)
        PosterImageLoader.install(entries[3], width: 1280, height: 720)
        PosterImageLoader.install(entries[4])
        let still = ProfilePickerArtwork()
        await still.display(maxPixel: 1920, still: true)
        try check(still.frame?.movie == entries[3] &&
                  PosterImageLoader.loads == Array(entries.prefix(4)).map(\.background),
                  "portrait, thumbnail or wide strip was stretched as a full-bleed backdrop")
        ProfilePickerArtwork.fixtureDrainWrites()
        let cancelled = ProfilePickerArtwork()
        PosterImageLoader.hold = true
        let late = Task { await cancelled.display(maxPixel: 1920, still: true) }
        while PosterImageLoader.pending == nil { await Task.yield() }
        late.cancel()
        PosterImageLoader.hold = false
        PosterImageLoader.pending?.resume()
        PosterImageLoader.pending = nil
        await late.value
        try check(cancelled.frame == nil, "a cancelled picker accepted a late image")
        try ProfilePickerArtwork.fixtureWriteRaw([entries[3], entries[4]])
        let rotating = ProfilePickerArtwork()
        PosterImageLoader.loads = []
        let cycle = Task { await rotating.display(maxPixel: 1920, still: false) }
        while rotating.frame == nil { await Task.yield() }
        while PosterImageLoader.loads.count < 2 { try await Task.sleep(for: .milliseconds(25)) }
        try check(rotating.frame?.movie == entries[3] && PosterImageLoader.loads.count == 2,
                  "the incoming frame replaced the current frame before its tick or fetched a queue")
        while rotating.frame?.movie == entries[3] { try await Task.sleep(for: .milliseconds(25)) }
        cycle.cancel()
        await cycle.value
        try check(rotating.frame?.movie == entries[4], "rotation did not publish the next full-width frame")
        ProfilePickerArtwork.fixtureDrainWrites()
        try check(ProfilePickerArtwork().fixtureCandidates.first == entries[3], "next opening repeated the final visible frame")
        print("PASS real wide-image gates, reduced motion, late cancellation, one-image prewarm and a full rotation")
    }
}
