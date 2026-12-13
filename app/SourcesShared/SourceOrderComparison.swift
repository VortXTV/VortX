import Foundation

/// Compare the displayed group order against a flat default video ranking. Preferences, pins,
/// provider grouping and release history can all cause valid differences. No result selects a row.
enum SourceOrderComparison {
    typealias Resolve = @Sendable (String) throws -> String
    typealias Row = (addon: String, groupID: String, stream: CoreStream)

    /// The visible order can still contain the old account's cache during a refresh. Only
    /// compare it when the same facts are confirmed in the current credential generation.
    @MainActor static func admission(for cache: DebridCacheAwareness, rankedHashes: Set<String>)
        -> CredentialScopeRegistry.Capture? {
        guard RemoteConfig.snapshot.isFeatureOn("sourceOrderComparison", default: false),
              VXProbe.enabled, rankedHashes.count <= 64 else { return nil }
        let snapshot = cache.confirmedCacheSnapshot
        guard snapshot.hashes == rankedHashes,
              CredentialScopeRegistry.shared.isCurrent(snapshot.capture) else { return nil }
        return snapshot.capture
    }

    struct Input: Sendable {
        let groups: [CoreStreamSourceGroup]
        let ranked: [Row]
        let cachedHashes: Set<String>
        let episode: Bool

        init?(groups: [CoreStreamSourceGroup], ranked: [Row], cachedHashes: Set<String>, episode: Bool) {
            guard (2...64).contains(ranked.count), groups.count <= 64,
                  groups.reduce(0, { $0 + $1.streams.count }) <= 64 else { return nil }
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

        var diagnostic: String {
            let result = agreement.map { "agreement=\($0)/\(count)" } ?? "rejected"
            return "source order \(result) durationMs=\(milliseconds)"
        }
    }

    // One comparison across all screens, with no backlog. A slow synchronous query retains its slot
    // until the handle is closed, even if the initiating screen has already gone away.
    @MainActor private static var busy = false

    @discardableResult
    @MainActor static func start(_ sample: Input, current: @escaping @MainActor @Sendable () -> Bool,
                                 resolve: @escaping Resolve = query,
                                 consume: @escaping @MainActor @Sendable (Report) -> Void) -> Task<Void, Never>? {
        guard !busy, !Task.isCancelled, current() else { return nil }
        busy = true
        return Task.detached(priority: .utility) {
            let report = compare(sample, resolve: resolve)
            await MainActor.run {
                busy = false
                guard !Task.isCancelled, current() else { return }
                consume(report)
            }
        }
    }

    static func compare(_ sample: Input, resolve: Resolve = query) -> Report {
        let start = DispatchTime.now().uptimeNanoseconds
        let agreement = try? measure(sample, resolve: resolve)
        let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        return Report(count: sample.ranked.count, agreement: elapsed <= 250 ? agreement : nil, milliseconds: elapsed)
    }

    private static func measure(_ sample: Input, resolve: Resolve) throws -> Int? {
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
        let rows = eligible.map { ["title": label($0)] }
        let cached = eligible.map { StreamRanking.isCachedSource($0, debridCachedHashes: sample.cachedHashes) }
        let request: [String: Any] = ["kind": "streams", "contentKind": sample.episode ? "series" : "movie",
                                      "prefs": [:], "streams": rows, "cached": cached]
        let data = try JSONSerialization.data(withJSONObject: request)
        try Task.checkCancellation()
        let reply = try resolve(String(decoding: data, as: UTF8.self))
        guard reply.utf8.count <= 128 * 1024,
              let answer = try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any],
              answer.count == 2, answer["kind"] as? String == "streams",
              let ranked = answer["ranked"] as? [[String: Any]], ranked.count == admitted.count else { return nil }
        var seen = Set<Int>()
        var agreement = 0
        for (position, row) in ranked.enumerated() {
            guard let number = row["raw_index"] as? NSNumber,
                  CFGetTypeID(number) == CFNumberGetTypeID(),
                  !CFNumberIsFloatType(number), let index = number as? Int,
                  admitted.indices.contains(index), seen.insert(index).inserted else { return nil }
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

    private static func query(_ request: String) throws -> String {
        let runtime = try VortxNativeRuntime(abi: VortxCABI(), ownerID: "order-query", ownerName: "Order comparison")
        defer { _ = runtime.close() }
        return try runtime.resolve(request)
    }
}
