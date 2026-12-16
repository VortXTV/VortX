import Foundation

/// Compare the displayed group order against a flat default video ranking. Preferences, pins,
/// provider grouping and release history can all cause valid differences. No result selects a row.
enum SourceOrderComparison {
    typealias Resolve = @Sendable (String) throws -> String
    typealias Row = (addon: String, groupID: String, stream: CoreStream)

    enum Mode: Equatable, Sendable { case legacy, grades }

    struct Connection: Sendable {
        let resolve: Resolve
        let close: @Sendable () -> Void
    }

    /// Movie and episode source pages provide the match target. Live pages do not.
    /// The scoped episode ID remains authoritative even if metadata has no season numbers.
    static func acceptsTarget(mode: Mode, title: SourceTitleMatch.Target?, streamID: String?,
                              metaID: String = "", selectedID: String? = nil, selectedType: String? = nil) -> Bool {
        guard let title else { return false }
        guard mode == .grades else { return true }
        if let streamID { return streamID.contains(where: { !$0.isWhitespace }) }
        // A series without episode inventory can be rendered by the movie page too.
        return title.season == nil && title.episode == nil && metaID.contains(where: { !$0.isWhitespace }) &&
            selectedID == metaID && selectedType == "movie"
    }

    struct Admission: Equatable, Sendable {
        let capture: CredentialScopeRegistry.Capture
        let mode: Mode
    }

    @MainActor private static var activeMode: Mode? {
        let config = RemoteConfig.snapshot
        guard config.isFeatureOn("sourceOrderComparison", default: false), VXProbe.enabled else { return nil }
        return config.isFeatureOn("sourceGradeComparison", default: false) ? .grades : .legacy
    }

    /// The visible order can still contain the old account's cache during a refresh. Only
    /// compare it when the same facts are confirmed in the current credential generation.
    @MainActor static func admission(for cache: DebridCacheAwareness, rankedHashes: Set<String>)
        -> Admission? {
        guard let mode = activeMode else { return nil }
        let snapshot = cache.confirmedCacheSnapshot
        guard snapshot.hashes == rankedHashes,
              CredentialScopeRegistry.shared.isCurrent(snapshot.capture) else { return nil }
        return Admission(capture: snapshot.capture, mode: mode)
    }

    /// Preserve a skip on a current, consented page without flattening or sending a prefix.
    /// The cache snapshot is retained only to recheck ownership at publication.
    struct Batch: Sendable {
        let input: Input?
        let cachedHashes: Set<String>

        init?(groups: [CoreStreamSourceGroup], ranked: [Row], cachedHashes: Set<String>, episode: Bool) {
            guard ranked.count >= 2 else { return nil }
            self.cachedHashes = cachedHashes
            if Input.exceedsLimit(groups, ranked, cachedHashes) {
                input = nil
            } else {
                guard let sample = Input(groups: groups, ranked: ranked, cachedHashes: cachedHashes, episode: episode) else { return nil }
                input = sample
            }
        }
    }

    struct Input: Sendable {
        let groups: [CoreStreamSourceGroup]
        let ranked: [Row]
        let cachedHashes: Set<String>
        let episode: Bool

        fileprivate static func exceedsLimit(_ groups: [CoreStreamSourceGroup], _ ranked: [Row], _ cache: Set<String>) -> Bool {
            cache.count > 64 || ranked.count > 64 || groups.count > 64 ||
                groups.reduce(0, { $0 + $1.streams.count }) > 64
        }

        init?(groups: [CoreStreamSourceGroup], ranked: [Row], cachedHashes: Set<String>, episode: Bool) {
            guard ranked.count >= 2, !Self.exceedsLimit(groups, ranked, cachedHashes) else { return nil }
            for (_, _, stream) in ranked {
                let fields = [stream.name, stream.description, stream.behaviorHints?.filename, stream.infoHash]
                guard fields.allSatisfy({ ($0?.utf16.prefix(1025).count ?? 0) <= 1024 }) else { return nil }
            }
            self.groups = groups
            self.ranked = ranked
            self.cachedHashes = cachedHashes
            self.episode = episode
        }
    }

    struct Report: Sendable {
        let count: Int
        let agreement: Int?
        let milliseconds: UInt64
        var overLimit = false

        var diagnostic: String {
            if overLimit { return "source order skipped=over_limit" }
            let result = agreement.map { "agreement=\($0)/\(count)" } ?? "rejected"
            return "source order \(result) durationMs=\(milliseconds)"
        }
    }

    // A single in-memory aggregate for a local probe. VXProbe.log also writes to the system log.
    @MainActor private(set) static var latestGradeReport: Report?
    @MainActor private(set) static var oversizedGrades = 0
    @MainActor static func recordGrade(_ report: Report) {
        if report.overLimit { oversizedGrades += 1 }
        latestGradeReport = report
    }

    @discardableResult
    @MainActor static func start(_ batch: Batch, mode: Mode,
                                 current: @escaping @MainActor @Sendable () -> Bool,
                                 open: @escaping @Sendable () throws -> Connection = openRuntime,
                                 consume: @escaping @MainActor @Sendable (Report) -> Void) -> Task<Void, Never>? {
        if let sample = batch.input {
            return start(sample, mode: mode, current: current, open: open, consume: consume)
        }
        guard !Task.isCancelled, current(), activeMode == mode else { return nil }
        consume(Report(count: 0, agreement: nil, milliseconds: 0, overLimit: true))
        return nil
    }

    // One comparison across all screens, with no backlog. A slow synchronous query retains its slot
    // until the handle is closed, even if the initiating screen has already gone away.
    @MainActor private static var busy = false

    @discardableResult
    @MainActor static func start(_ sample: Input, mode: Mode = .legacy,
                                 current: @escaping @MainActor @Sendable () -> Bool,
                                 resolve: Resolve? = nil,
                                 open: @escaping @Sendable () throws -> Connection = openRuntime,
                                 consume: @escaping @MainActor @Sendable (Report) -> Void) -> Task<Void, Never>? {
        guard !busy, !Task.isCancelled, current(), activeMode == mode else { return nil }
        busy = true
        return Task.detached(priority: .utility) {
            let start = DispatchTime.now().uptimeNanoseconds
            let request = try? prepare(sample, mode: mode)
            // Reconfirm the same owner before opening and after a possibly slow open.
            guard await MainActor.run(body: { !Task.isCancelled && current() && activeMode == mode }) else {
                await MainActor.run { busy = false }
                return
            }
            let connection: Connection?
            if request == nil { connection = nil }
            else if let resolve { connection = Connection(resolve: resolve, close: {}) }
            else { connection = try? open() }
            let dispatch = await MainActor.run { !Task.isCancelled && current() && activeMode == mode }
            let report = dispatch ? run(request, count: sample.ranked.count, start: start,
                                         resolve: connection?.resolve) : nil
            connection?.close()
            await MainActor.run {
                busy = false
                guard let report, !Task.isCancelled, current(), activeMode == mode else { return }
                consume(report)
            }
        }
    }

    static func compare(_ sample: Input, resolve: @escaping Resolve = query) -> Report {
        let start = DispatchTime.now().uptimeNanoseconds
        return run(try? prepare(sample, mode: .legacy), count: sample.ranked.count, start: start, resolve: resolve)
    }

    private struct Request: Sendable {
        let mode: Mode
        let json: String
        let admitted: [Int]
        let positions: [Int]
    }

    private static func run(_ request: Request?, count: Int, start: UInt64, resolve: Resolve?) -> Report {
        let agreement: Int?
        if let request, let resolve { agreement = try? measure(request, resolve: resolve) }
        else { agreement = nil }
        let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        return Report(count: count, agreement: elapsed <= 250 ? agreement : nil, milliseconds: elapsed)
    }

    private static func prepare(_ sample: Input, mode: Mode) throws -> Request? {
        // Use the exact host eligibility decisions. Treat duplicate occurrences independently, even
        // when the same add-on returns the same pack and label more than once.
        let original: [Row] = sample.groups.flatMap { group in
            group.streams.map { (group.addon, group.id, $0) }
        }
        var used = Set<Int>()
        var positions: [Int] = []
        for row in sample.ranked {
            guard let index = original.indices.first(where: {
                !used.contains($0) && original[$0] == row
            }) else { return nil }
            used.insert(index)
            positions.append(index)
        }
        let admitted = used.sorted()
        let eligible = admitted.map { original[$0].stream }
        let content = sample.episode ? "series" : "movie"
        let request: [String: Any]
        switch mode {
        case .legacy:
            let rows = eligible.map { ["title": label($0)] }
            let cached = eligible.map { StreamRanking.isCachedSource($0, debridCachedHashes: sample.cachedHashes) }
            request = ["kind": "streams", "contentKind": content, "prefs": [:], "streams": rows, "cached": cached]
        case .grades:
            let facts = eligible.map { grade($0, confirmed: sample.cachedHashes) }
            request = ["kind": "compare_streams", "contentKind": content, "version": 1,
                       "streams": facts.map { ["title": $0.title] }, "cached": facts.map { $0.cached }]
        }
        let data = try JSONSerialization.data(withJSONObject: request)
        return Request(mode: mode, json: String(decoding: data, as: UTF8.self), admitted: admitted, positions: positions)
    }

    private static func measure(_ request: Request, resolve: Resolve) throws -> Int? {
        try Task.checkCancellation()
        let reply = try resolve(request.json)
        guard reply.utf8.count <= 128 * 1024 else { return nil }
        let admitted = request.admitted, positions = request.positions
        let order: [Int]
        switch request.mode {
        case .legacy:
            guard let answer = try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any],
                  answer.count == 2, answer["kind"] as? String == "streams",
                  let ranked = answer["ranked"] as? [[String: Any]], ranked.count == admitted.count else { return nil }
            order = ranked.compactMap { row -> Int? in
                guard let number = row["raw_index"] as? NSNumber,
                      CFGetTypeID(number) == CFNumberGetTypeID(), !CFNumberIsFloatType(number) else { return nil }
                return number as? Int
            }
        case .grades:
            let answer = try OwnerHistoryExactJSON.Object(Data(reply.utf8))
            guard answer.fields.count == 3, try answer.text("kind") == "compare_streams",
                  answer["version"] == Data("1".utf8) else { return nil }
            let indices = try OwnerHistoryExactJSON.array(answer.required("order"))
            guard indices.count == admitted.count else { return nil }
            // Require a decimal index token. JSONDecoder can coerce 1e0 or -0 into an Int.
            order = indices.compactMap { bytes -> Int? in
                guard bytes.count <= 2, bytes.allSatisfy({ (48...57).contains($0) }) else { return nil }
                return Int(String(decoding: bytes, as: UTF8.self))
            }
        }
        guard order.count == admitted.count else { return nil }
        var seen = Set<Int>()
        var agreement = 0
        for (position, index) in order.enumerated() {
            guard admitted.indices.contains(index), seen.insert(index).inserted else { return nil }
            if admitted[index] == positions[position] { agreement += 1 }
        }
        return agreement
    }

    /// Only quality tokens from a closed vocabulary cross the boundary. Untrusted labels, provider
    /// names, locations, hashes and playback handles stay in the app. The display tag WEB
    /// combines WEBRip with WEB-DL, so this projection cannot distinguish those releases.
    private static func label(_ stream: CoreStream) -> String {
        let quality = StreamRanking.qualityLabel(stream)
        var tokens = [quality == "4K" ? "2160p" : quality]
        let tags = StreamRanking.flavorTags(stream)
        for tag in ["Remux", "BluRay", "WEB", "DV", "HDR10+", "HDR10", "HDR", "Atmos", "HEVC", "AV1", "H.264"]
            where tags.contains(tag) {
            tokens.append(tag == "WEB" ? "WEB-DL" : tag)
        }
        return tokens.joined(separator: " ")
    }

    /// The release parser stays on the host. Only the fixed grade vocabulary leaves it.
    private static func grade(_ stream: CoreStream, confirmed: Set<String>) -> (title: String, cached: Bool) {
        let fields = [stream.name, stream.description, stream.behaviorHints?.filename]
        let raw = StreamRanking.stripTemplateBlobs(fields.compactMap { $0 }.joined(separator: " "))
        let text = raw.lowercased().replacingOccurrences(of: "\u{FE0F}", with: "")
        func has(_ pattern: String) -> Bool { StreamRanking.boundedMatch(text, pattern) }
        let quality = StreamRanking.qualityLabel(stream)
        var tokens = [quality == "4K" ? "2160p" : quality]
        switch StreamRanking.sourceGrade(StreamRanking.signature(stream)) {
        case .remux: tokens.append("Remux")
        case .bluRay: tokens.append("BluRay")
        case .webDL:
            // Keep title-cased "Web" by itself out of the comparison.
            if has("web[ ._-]?(dl|hd|cap)|amzn[ ._-]web") ||
                StreamRanking.matches(raw, #"(?<![A-Za-z0-9])WEB(?![A-Za-z0-9])"#) { tokens.append("WEB-DL") }
        case .webRip: tokens.append("WebRip")
        case .hdtv: tokens.append("HDTV")
        case .dvdRip, .tvRip, nil: break
        }
        if StreamRanking.isDolbyVisionDisplay(text) { tokens.append("DV") }
        if has(#"hdr10(?:\+|p|plus)"#) { tokens.append("HDR10+") }
        else if has("hdr10") { tokens.append("HDR10") }
        else if has("hdr") { tokens.append("HDR") }
        if has("atmos") { tokens.append("Atmos") }
        if has(#"hevc|[xh]\.?265"#) { tokens.append("HEVC") }
        else if has("av1") { tokens.append("AV1") }
        else if has(#"[xh]\.?264|avc"#) { tokens.append("H.264") }

        // A label alone never confirms a hash. Keep a plain direct link's instant-play
        // observation only when the add-on has not marked it as waiting for a download.
        let cached: Bool
        if let hash = stream.infoHash {
            cached = !hash.isEmpty && confirmed.contains(hash.lowercased())
        } else {
            cached = stream.url?.contains(where: { !$0.isWhitespace }) == true &&
                !has(#"(?:un|non)[ ._-]*cached|not[ ._-]+(?:cached|instant|available|ready)|cached[\s:=._()\[\]-]+false"#) &&
                !StreamRanking.matches(text, #"\[(?:rd|ad|pm|tb|dl|oc|ed|st|db|pp|putio)\s+download\]"#) &&
                !["⏳", "⬇", "🎟", "❌"].contains(where: { text.contains($0) })
        }
        return (tokens.joined(separator: " "), cached)
    }

    private static func openRuntime() throws -> Connection {
        let runtime = try VortxNativeRuntime(abi: VortxCABI(), ownerID: "order-query", ownerName: "Order comparison")
        return Connection(resolve: { try runtime.resolve($0) }, close: { _ = runtime.close() })
    }

    private static func query(_ request: String) throws -> String {
        let connection = try openRuntime()
        defer { connection.close() }
        return try connection.resolve(request)
    }
}
