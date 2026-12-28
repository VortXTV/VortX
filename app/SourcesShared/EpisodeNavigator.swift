import Foundation

/// A local projection of already eligible rows. The original rows, including provider IDs and
/// release dates, pass through intact. The caller withholds previews that may not be searched.
struct EpisodeNavigator: Equatable {
    enum Order { case ascending, descending, rating }

    struct Details {
        let title: String?
        let overview: String?
        let rating: Double?
    }

    struct Section: Hashable {
        let lower: Int
        let upper: Int
        var label: String { lower == upper ? String(lower) : "\(lower)–\(upper)" }
    }

    private(set) var text = ""
    private(set) var section: Section?
    var order: Order = .ascending
    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var filtered: Bool { section != nil || !query.isEmpty }

    mutating func search(_ input: String) {
        text = input
        section = nil
    }

    mutating func jump(to range: Section) {
        text = ""
        section = range
    }

    /// Make only populated ranges. A stray large number cannot manufacture intervening pages.
    static func sections(_ numbers: [Int]) -> [Section] {
        guard numbers.count > 100 else { return [] }
        var last = [Int: Int]()
        for number in numbers where number >= 0 {
            let lower = number == 0 ? 0 : (number - 1) / 100 * 100 + 1
            last[lower] = max(last[lower] ?? number, number)
        }
        return last.map { Section(lower: $0.key, upper: $0.value) }.sorted { $0.lower < $1.lower }
    }

    private static func decimal(_ value: Substring) -> Int? {
        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(value)
    }

    private var address: (season: Int, number: Int)? {
        let value = query.lowercased()
        let parts = value.hasPrefix("s")
            ? value.dropFirst().split(separator: "e", omittingEmptySubsequences: false)
            : value.split(separator: "x", omittingEmptySubsequences: false)
        guard parts.count == 2, let season = Self.decimal(parts[0]), let number = Self.decimal(parts[1]) else { return nil }
        return (season, number)
    }

    var addressedSeason: Int? { address?.season }

    static func rating(_ score: Double?) -> Double? {
        guard let score, score.isFinite, score > 0, score <= 10 else { return nil }
        return score
    }

    /// Pass the ordinary list for a blank search, the available series for a full address.
    /// A selected range and a query are mutually exclusive. Exact numbers lead even in a sorted list.
    func present<Row>(_ rows: [Row], season: Int, coordinate: (Row) -> (Int?, Int?),
                      details: (Row) -> Details?) -> [Row] {
        let input = query
        let target = address
        let hash = input.hasPrefix("#")
        let number = Self.decimal(input.dropFirst(hash ? 1 : 0))
        let filtering = section != nil || !input.isEmpty
        if !filtering, order == .ascending { return rows }
        var exact: [Row] = []
        var matches: [Row] = []
        for row in rows {
            if filtering {
                let (rowSeason, episode) = coordinate(row)
                if let target {
                    guard rowSeason == target.season, episode == target.number else { continue }
                } else {
                    guard (rowSeason ?? season) == season else { continue }
                    if let section {
                        guard let episode, (section.lower...section.upper).contains(episode) else { continue }
                    } else if let number, episode == number {
                        exact.append(row)
                        continue
                    } else if hash {
                        continue
                    } else if number == nil || episode.map(String.init)?.contains(input) != true {
                        guard let preview = details(row) else { continue }
                        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
                        guard preview.title?.range(of: input, options: options) != nil
                            || preview.overview?.range(of: input, options: options) != nil else { continue }
                    }
                }
            }
            matches.append(row)
        }

        func sorted(_ results: [Row]) -> [Row] {
            switch order {
            case .ascending: return results
            case .descending: return results.reversed()
            case .rating:
                // Score once per row. Hidden, invalid and unavailable ratings tie in original order.
                return results.map { ($0, Self.rating(details($0)?.rating) ?? 0) }
                    .sorted { $0.1 > $1.1 }.map(\.0)
            }
        }
        return sorted(exact) + sorted(matches)
    }
}
