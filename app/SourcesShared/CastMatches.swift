import Foundation

/// A title must already be on a visible catalogue page. Detail credits can supply
/// missing evidence and alternate identifiers, but never add a title to the pool.
struct CastMatches: Sendable {
    struct Credit: Sendable {
        let name: String
        let person: Int?
        init(_ name: String, _ person: Int? = nil) {
            self.name = name
            self.person = person.flatMap { $0 > 0 ? $0 : nil }
        }
    }

    struct Title: Sendable {
        let type: String
        let ids: [String]
        let cast: [Credit]
        var genres: [String] = []
    }

    struct Hit: Identifiable, Sendable {
        let type, route, title: String
        let names, genres: [String]
        let aliases: Set<String>
        let evidence: CatalogueAdmission.Evidence
        var id: String { type + ":" + route }
    }

    private(set) var hits: [Hit] = []

    func visible(_ required: Set<String>) -> [Hit] {
        required.isEmpty ? hits : hits.filter { required.isSubset(of: $0.names) }
    }

    static func aliases(type: String, id: String) -> Set<String> {
        CatalogueAdmission.aliases(type: type, id: id)
    }

    private static func text(_ raw: String) -> String? {
        guard let clean = CoreMetaItem.Credit.text(raw) else { return nil }
        let name = clean.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let lower = name.lowercased()
        guard HomeCatalogueLayout.Genre.isPlain(name),
              !lower.split(separator: " ").contains(where: { ["unknown", "uncredited", "unnamed", "unspecified"].contains($0) }),
              !["not available", "not known", "cast member", "guest star", "various artists",
                "no name", "tba", "tbd", "none", "anonymous"].contains(lower)
        else { return nil }
        return name
    }

    private struct Person {
        let name, key: String
        let id: Int?
        var fullName: Bool {
            key.split(separator: " ").filter { $0.filter(\.isLetter).count >= 2 }.count >= 2
        }
        init?(_ credit: Credit) {
            guard let name = CastMatches.text(credit.name),
                  name.allSatisfy({ $0.isLetter || $0.isWhitespace || ".'’-·".contains($0) }),
                  name.contains(where: \.isLetter) else { return nil }
            self.name = name
            key = name.lowercased().replacingOccurrences(of: "’", with: "'")
            id = credit.person
        }
    }

    private static func performers(_ card: CoreMeta) -> [String] {
        var names = [card.castRows, card.actors, card.actor].compactMap { $0 }.flatMap(\.names)
        for link in (card.links ?? []).prefix(256) where ["actor", "actors", "cast"].contains(link.category.lowercased()) {
            names.append(link.name)
        }
        return names
    }

    init(seed: Title, previews: [CoreMeta], details: [Title], region: String? = nil,
         allows: (String, String) -> Bool) {
        let source = seed.cast.compactMap(Person.init)
        guard !source.isEmpty else { return }
        let excluded = Set(seed.ids.flatMap { Self.aliases(type: seed.type, id: $0) })
        guard !excluded.isEmpty else { return }
        var seedIDs: [String: Set<Int>] = [:]
        for person in source {
            if let id = person.id { seedIDs[person.key, default: []].insert(id) }
        }
        // Keep one filter across billing aliases. Even when an ID intersects,
        // two distinct performers sharing the same label cannot share a chip.
        let unambiguous = source.filter { (seedIDs[$0.key]?.count ?? 0) <= 1 }
        var labels: [String: String] = [:]
        func token(_ person: Person) -> String {
            (person.id ?? seedIDs[person.key]?.first).map { "#\($0)" } ?? person.key
        }
        for person in unambiguous where labels[token(person)] == nil { labels[token(person)] = person.name }
        var people = seedIDs
        var enrichment: [String: Title] = [:]
        for detail in details {
            for person in detail.cast.compactMap(Person.init) {
                if let id = person.id { people[person.key, default: []].insert(id) }
            }
            for key in detail.ids.flatMap({ Self.aliases(type: detail.type, id: $0) }) {
                enrichment[detail.type + ":" + key] = detail
            }
        }
        let preferredGenres = seed.genres.prefix(32).compactMap(Self.text)
        let known = details.filter { $0.type == "movie" }.map(\.ids)
        let index = CatalogueAdmission.MovieAliases(previews, known: known)
        var seen = Set<String>(), rejected = Set<String>()
        var evidence = [String: CatalogueAdmission.Evidence]()
        for card in previews {
            guard !Task.isCancelled else { hits = []; return }
            guard var aliases = index.aliases(for: card), !aliases.isEmpty else { continue }
            let detail = enrichment[card.type + ":" + card.id]
            if let detail { aliases.formUnion(detail.ids.flatMap { Self.aliases(type: detail.type, id: $0) }) }
            let aliasKeys = aliases.map { card.type + ":" + $0 }
            var facts = aliasKeys.lazy.compactMap { evidence[$0] }.first ?? .init()
            guard card.type != seed.type || excluded.isDisjoint(with: aliases),
                  rejected.isDisjoint(with: aliasKeys), aliases.allSatisfy({ allows(card.type, $0) }),
                  PortableWatchHistory.validTitle(card.name),
                  let admitted = CatalogueAdmission.preview(card, region: region),
                  facts.merge(admitted.evidence) else {
                rejected.formUnion(aliasKeys)
                continue
            }
            for key in aliasKeys { evidence[key] = facts }
            guard seen.isDisjoint(with: aliasKeys) else { continue }
            let supplied = Self.performers(card).map { Credit($0) }
            let cast = ((detail?.cast ?? []) + supplied).compactMap(Person.init)
            guard !cast.isEmpty else { continue }
            let ids = Set(cast.compactMap(\.id)), keys = Set(cast.map(\.key))
            var matched = Set<String>(), names: [String] = []
            for person in unambiguous {
                let stable = person.id.map(ids.contains) == true
                let fallback = keys.contains(person.key) && (people[person.key]?.count ?? 0) <= 1 && person.fullName
                guard stable || fallback else { continue }
                let identity = token(person)
                if matched.insert(identity).inserted, let name = labels[identity] { names.append(name) }
            }
            guard !names.isEmpty else { continue }
            var common = Set((card.genres ?? []).prefix(32).compactMap(Self.text).map { $0.lowercased() })
            let genres = preferredGenres.filter { common.remove($0.lowercased()) != nil }
            hits.append(.init(type: card.type, route: card.id, title: card.name, names: names,
                              genres: genres, aliases: aliases, evidence: facts))
            seen.formUnion(aliasKeys)
        }
        hits.removeAll { hit in hit.aliases.contains { rejected.contains(hit.type + ":" + $0) } }
        // Stable sort preserves catalogue order for equal evidence.
        hits.sort { ($0.names.count, $0.genres.count) > ($1.names.count, $1.genres.count) }
    }
}
