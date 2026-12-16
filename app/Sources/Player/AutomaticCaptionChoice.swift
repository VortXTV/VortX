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

    init?(preferred: String, labels: [(language: String, title: String?)], rejected: [String],
          canonical: (String) -> String) {
        guard (1...128).contains(labels.count), rejected.count <= 64 else { return nil }
        func code(_ raw: String) -> String? {
            guard raw.utf8.count <= 16,
                  raw.range(of: #"^[a-zA-Z]{2,3}(?:-[a-zA-Z]{4})?(?:-(?:[a-zA-Z]{2}|[0-9]{3}))?\z"#,
                            options: .regularExpression) != nil else { return nil }
            let base = canonical(raw)
            guard base.count == 2, base != "un", base.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
            return base + raw.drop(while: { $0 != "-" }).lowercased()
        }
        guard let language = code(preferred) else { return nil }
        var tracks = [Track](), indices = [Int]()
        for (index, label) in labels.enumerated() {
            guard let candidate = code(label.language), candidate.split(separator: "-").first == language.split(separator: "-").first else { continue }
            // Never move between scripts or regions when the viewer supplied one. With a base
            // preference, preserve the first offered variant instead of inferring a different one.
            let variant = language.contains("-") ? language : tracks.first?.lang ?? candidate
            guard candidate == variant else { continue }
            let title = label.title ?? ""
            guard title.utf8.count <= 512 else { return nil }
            guard !rejected.contains(where: { !$0.isEmpty && title.localizedCaseInsensitiveContains($0) }) else { continue }
            let forced = title.lowercased().split { !$0.isLetter && !$0.isNumber }.contains("forced")
            tracks.append(Track(id: String(format: "%03d", index), lang: candidate, forced: forced))
            indices.append(index)
        }
        guard tracks.contains(where: { !$0.forced }) else { return nil }
        self.tracks = tracks
        self.indices = indices
        self.language = language
    }

    func selectedIndex(resolve: (String) throws -> String) -> Int? {
        let request = Request(tracks: tracks, prefs: Preferences(languages: [language]))
        guard let data = try? JSONEncoder().encode(request),
              let response = try? resolve(String(decoding: data, as: UTF8.self)),
              response.utf8.count <= 8_192,
              let reply = try? JSONDecoder().decode(Reply.self, from: Data(response.utf8)),
              reply.kind == "subtitles" else { return nil }
        let offset = reply.selected.track_index
        guard tracks.indices.contains(offset), !tracks[offset].forced else { return nil }
        return indices[offset]
    }

    /// The original first-language match is safe only if it survived the script and role filters.
    func eligibleFallback(_ index: Int) -> Int? {
        guard let offset = indices.firstIndex(of: index), !tracks[offset].forced else { return nil }
        return index
    }

    #if canImport(VortxEngine)
    func resolveIndex() -> Int? {
        selectedIndex { request in
            let runtime = try VortxNativeRuntime(abi: VortxCABI(), ownerID: "caption-choice", ownerName: "Caption choice")
            defer { runtime.close() }
            return try runtime.resolve(request)
        }
    }
    #endif
}
