import CryptoKit
import Foundation

/// A tie-break between installed offers after the player has decided it wants full dialogue.
/// Only an ordinal, a language and disposition flags cross the boundary. The original inventory
/// remains with the player and cannot be extended or replaced by the reply.
struct AutomaticCaptionChoice: Sendable {
    static let feature = "subtitleChoice"

    private struct Track: Encodable, Sendable {
        let id: String
        let lang: String
        let tier = "provider"
        let format = "unknown"
        let forced: Bool
        let hearingImpaired: Bool
    }
    private struct Preferences: Encodable {
        let languages: [String]
        let wantForced = false
        let wantHearingImpaired: Bool
    }
    private struct Request: Encodable {
        let kind = "subtitles"
        let tracks: [Track]
        let prefs: Preferences
    }
    private struct Reply: Decodable {
        struct Selection: Decodable { let track_index: Int }
        let kind: String
        let selected: Selection
    }
    private let tracks: [Track]
    private let indices: [Int]
    private let language: String
    private let preferSDH: Bool
    private let expected: Int
    private static let limit = 128

    private static func code(_ raw: String, canonical: (String) -> String) -> String? {
        guard raw.utf8.count <= 16 else { return nil }
        let raw = raw.replacingOccurrences(of: "_", with: "-")
        guard raw.range(of: #"^[a-zA-Z]{2,3}(?:-[a-zA-Z]{4})?(?:-(?:[a-zA-Z]{2}|[0-9]{3}))?\z"#,
                        options: .regularExpression) != nil else { return nil }
        let base = canonical(raw)
        guard base.count == 2, base != "un", base.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        return base + raw.drop(while: { $0 != "-" }).lowercased()
    }

    static func isForced(_ title: String?, explicit: Bool) -> Bool {
        explicit || (title ?? "").lowercased().split { !$0.isLetter && !$0.isNumber }.contains("forced")
    }

    /// A download URL, filename or provider label can change between episodes. Bind only the
    /// original installation and exact language variant to this series, without storing the address.
    static func forcedInstallation(series: String?, base: String, language: String,
                                   canonical: (String) -> String) -> String? {
        guard let series, !series.isEmpty, !series.contains("\0"), !base.isEmpty, base.utf8.count <= 8_192,
              let normalized = code(language, canonical: canonical) else { return nil }
        // The legacy subtitle tag already specifies Brazil. Reject a conflicting region.
        let brazilian = language.prefix(3).lowercased() == "pob"
        guard !brazilian || normalized == "pt" || normalized == "pt-br" else { return nil }
        let tag = brazilian ? "pt-br" : normalized
        let identity = "series-forced-v1\0\(series)\0\(tag)\0\(base)"
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    init?(preferred: String, labels: [(language: String, title: String?)], rejected: [String],
          canonical: (String) -> String) {
        self.init(languages: [preferred], labels: labels, rejected: rejected, canonical: canonical)
    }

    init?(languages: [String], labels: [(language: String, title: String?)], rejected: [String],
          preferSDH: Bool = false, explicitlyForced: (Int) -> Bool = { _ in false },
          canonical: (String) -> String) {
        self.init(languages: languages, count: labels.count, rejected: rejected, preferSDH: preferSDH,
                  label: { (labels[$0].language, labels[$0].title, explicitlyForced($0)) }, canonical: canonical)
    }

    init?(languages: [String], count: Int, rejected: [String], preferSDH: Bool,
          label: (Int) -> (language: String, title: String?, forced: Bool), canonical: (String) -> String) {
        guard count > 0, rejected.count <= 64, (1...32).contains(languages.count) else { return nil }
        let wanted = languages.compactMap { Self.code($0, canonical: canonical) }
        guard !wanted.isEmpty else { return nil }
        func candidate(_ index: Int) -> (lang: String, forced: Bool, hearing: Bool)? {
            let item = label(index), title = item.title ?? ""
            guard title.utf8.count <= 512, let lang = Self.code(item.language, canonical: canonical) else { return nil }
            let tokens = title.lowercased().split { !$0.isLetter && !$0.isNumber }
            let sdh = tokens.contains("sdh")
            guard !rejected.contains(where: {
                !$0.isEmpty && !(preferSDH && sdh && $0.lowercased() == "sdh") &&
                    title.localizedCaseInsensitiveContains($0)
            }) else { return nil }
            return (lang, item.forced || tokens.contains("forced"), sdh || tokens.contains("cc"))
        }

        // The first full dialogue fixes the variant for each language. Within that variant only
        // an explicit preference can move a tagged release ahead of the original one.
        var best: (index: Int, rank: Int, lang: String, hearing: Bool)?
        for index in 0..<count {
            guard let row = candidate(index), !row.forced, let rank = wanted.firstIndex(where: {
                row.lang == $0 || (!$0.contains("-") && row.lang.hasPrefix($0 + "-"))
            }) else { continue }
            if let best, rank >= best.rank {
                guard rank == best.rank, row.lang == best.lang, preferSDH, row.hearing, !best.hearing else { continue }
            }
            best = (index, rank, row.lang, row.hearing)
            if rank == 0 && (!preferSDH || row.hearing) { break }
        }
        guard let best else { return nil }

        // Keep at most one request's worth of metadata. Reserve the last slot for a late winner
        // and keep the original ordinals equally wide so lexical ties preserve release order.
        var tracks = [Track](), indices = [Int]()
        let width = max(3, String(count - 1).count)
        for index in 0..<count {
            if tracks.count == Self.limit { break }
            if tracks.count == Self.limit - 1 && index < best.index { continue }
            guard let row = candidate(index), row.lang == best.lang,
                  preferSDH || row.forced || row.hearing == best.hearing else { continue }
            tracks.append(Track(id: String(format: "%0\(width)ld", index), lang: row.lang,
                                forced: row.forced, hearingImpaired: row.hearing))
            indices.append(index)
        }
        self.tracks = tracks
        self.indices = indices
        self.language = wanted[best.rank]
        self.preferSDH = preferSDH
        self.expected = best.index
    }

    func selectedIndex(resolve: (String) throws -> String) -> Int? {
        let request = Request(tracks: tracks, prefs: Preferences(languages: [language], wantHearingImpaired: preferSDH))
        guard let data = try? JSONEncoder().encode(request),
              let response = try? resolve(String(decoding: data, as: UTF8.self)),
              response.utf8.count <= 8_192,
              let reply = try? JSONDecoder().decode(Reply.self, from: Data(response.utf8)),
              reply.kind == "subtitles" else { return nil }
        let offset = reply.selected.track_index
        guard indices.indices.contains(offset), indices[offset] == expected else { return nil }
        return expected
    }

    /// The original first-language match is safe only if it survived the script and role filters.
    func eligibleFallback(_ index: Int) -> Int? {
        guard let offset = indices.firstIndex(of: index), !tracks[offset].forced else { return nil }
        return index
    }

    func resolveIndex() -> Int? {
        #if canImport(VortxEngine)
        selectedIndex { request in
            let runtime = try VortxNativeRuntime(abi: VortxCABI(), ownerID: "caption-choice", ownerName: "Caption choice")
            defer { runtime.close() }
            return try runtime.resolve(request)
        }
        #else
        return nil
        #endif
    }
}
