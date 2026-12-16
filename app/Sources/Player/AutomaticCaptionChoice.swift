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
        let hearingImpaired = false
    }
    private struct Preferences: Encodable {
        let languages: [String]
        let wantForced = false
        let wantHearingImpaired = false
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
          explicitlyForced: (Int) -> Bool = { _ in false },
          canonical: (String) -> String) {
        guard (1...128).contains(labels.count), rejected.count <= 64, (1...32).contains(languages.count) else { return nil }
        func code(_ raw: String) -> String? { Self.code(raw, canonical: canonical) }
        var available = [(index: Int, track: Track)]()
        for (index, label) in labels.enumerated() {
            let title = label.title ?? ""
            guard let candidate = code(label.language), title.utf8.count <= 512,
                  !rejected.contains(where: { !$0.isEmpty && title.localizedCaseInsensitiveContains($0) })
            else { continue }
            let forced = Self.isForced(title, explicit: explicitlyForced(index))
            available.append((index, Track(id: String(format: "%03d", index), lang: candidate, forced: forced)))
        }
        for language in languages.compactMap(code) {
            // Only full dialogue can determine the variant. A forced-only first preference
            // leaves the viewer's next explicitly configured language available.
            guard let first = available.first(where: {
                !$0.track.forced && ($0.track.lang == language ||
                    (!language.contains("-") && $0.track.lang.hasPrefix(language + "-")))
            }) else { continue }
            let group = available.filter { $0.track.lang == first.track.lang }
            self.tracks = group.map(\.track)
            self.indices = group.map(\.index)
            self.language = language
            return
        }
        return nil
    }

    func selectedIndex(resolve: (String) throws -> String) -> Int? {
        let request = Request(tracks: tracks, prefs: Preferences(languages: [language]))
        guard let data = try? JSONEncoder().encode(request),
              let response = try? resolve(String(decoding: data, as: UTF8.self)),
              response.utf8.count <= 8_192,
              let reply = try? JSONDecoder().decode(Reply.self, from: Data(response.utf8)),
              reply.kind == "subtitles" else { return nil }
        let offset = reply.selected.track_index
        // Within this group, only the dialogue role distinguishes the offers. A different
        // tie order would replace the installed release without any supporting evidence.
        guard offset == tracks.firstIndex(where: { !$0.forced }) else { return nil }
        return indices[offset]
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
