import Foundation

/// Only visible linear stations on the exact same installation can be matched. An export
/// carries no labels or provider capabilities. Followed groups become static snapshots.
struct LiveStationTransfer {
    static let byteLimit = 65_536
    private static let format = "vortx.live.1"

    private struct Section: Codable, Hashable {
        let source: String
        let members: [String]
    }
    private struct Document: Codable {
        let format: String
        let favourites: [String]
        let groups: [Section]
    }
    private struct Token {
        let source: String
        let station: String
    }

    struct Preview {
        let favourites: [String]
        let groups: LiveStationGroups
        let matched: [String]
        let missing: Int
        let newFavourites: Int
        let newGroups: Int
        var changed: Bool { newFavourites > 0 || newGroups > 0 }
    }

    private let board: LiveStationBoard
    private var tokens: [String: Token] = [:]
    private var local: [String: String] = [:]

    init(board: LiveStationBoard, allowed: Set<String>) {
        self.board = board
        var sources: [Data: String] = [:]
        for channel in board.channels where allowed.contains(channel.key) {
            guard let listing = board.byKey[channel.key], board.eligible(listing),
                  [channel.addonBase, channel.type, channel.id].allSatisfy({
                      !$0.isEmpty && $0.utf8.count <= 8192 && $0.rangeOfCharacter(from: .controlCharacters) == nil
                  }) else { continue }
            let prefix = Self.format + "\0" + channel.addonBase
            let bytes = Data(prefix.utf8)
            let source = sources[bytes] ?? LiveGuideChannel.digest(prefix)
            sources[bytes] = source
            let station = LiveGuideChannel.digest(prefix + "\0" + channel.type + "\0" + channel.id)
            tokens[channel.key] = .init(source: source, station: station)
            local[station] = channel.key
        }
    }

    func export(favourites: [String]) -> String? {
        let favourites = board.favourites(favourites).compactMap { tokens[$0.id]?.station }
        var groups: [Section] = []
        var included = Set<Section>()
        let custom = Set(board.collections.items.map(\.id))
        for group in board.rows where custom.contains(group.id) {
            var order: [String] = []
            var members: [String: [String]] = [:]
            for item in group.items {
                guard let token = tokens[item.id] else { continue }
                if members[token.source] == nil { order.append(token.source) }
                members[token.source, default: []].append(token.station)
            }
            for source in order {
                let section = Section(source: source, members: members[source] ?? [])
                if included.insert(section).inserted { groups.append(section) }
            }
        }
        guard !favourites.isEmpty || !groups.isEmpty, favourites.count <= LiveTVLibraryPolicy.favouriteLimit,
              groups.count <= LiveStationGroups.groupLimit else { return nil }
        let value = Document(format: Self.format, favourites: favourites, groups: groups)
        let encoder = LiveTVJSON.encoder()
        encoder.outputFormatting.insert(.sortedKeys)
        guard let data = try? encoder.encode(value), data.count <= Self.byteLimit else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func document(_ text: String) -> Document? {
        // Refuse repeated or unexpected fields too. The system decoder alone accepts both.
        guard text.utf8.count <= byteLimit,
              case .object(let object) = ThemeFileJSON.read(text, maxDepth: 4), object.keys.count == 3,
              case .array(let groups) = object["groups"], groups.count <= LiveStationGroups.groupLimit,
              groups.allSatisfy({ if case .object(let group) = $0 { return group.keys.count == 2 }; return false }),
              let value = try? JSONDecoder().decode(Document.self, from: Data(text.utf8)), value.format == format,
              !value.favourites.isEmpty || !value.groups.isEmpty,
              value.favourites.count <= LiveTVLibraryPolicy.favouriteLimit, Set(value.groups).count == value.groups.count
        else { return nil }
        func valid(_ input: [String]) -> Bool {
            Set(input).count == input.count && input.allSatisfy { LiveChannelLayout.digest($0) }
        }
        guard valid(value.favourites), value.groups.allSatisfy({
            LiveChannelLayout.digest($0.source) && !$0.members.isEmpty && valid($0.members)
        }) else { return nil }
        return value
    }

    func preview(_ text: String, favourites prior: [String]) -> Preview? {
        guard let value = Self.document(text) else { return nil }
        var favourites = prior
        var groups = board.collections
        var selected = Set(board.saved(prior).map(\.id))
        var matches: [String] = []
        var seen = Set<String>()
        var missing = Set<String>()
        func resolve(_ token: String) -> String? {
            guard let key = local[token] else { missing.insert(token); return nil }
            if seen.insert(key).inserted { matches.append(key) }
            return key
        }
        for token in value.favourites {
            if let key = resolve(token), selected.insert(key).inserted { favourites.append(key) }
        }
        var names = Set(groups.items.map { LiveChannelLayout.folded($0.name) })
        var ordinal = 0
        for section in value.groups {
            let members = section.members.compactMap(resolve)
            guard members.allSatisfy({ tokens[$0]?.source == section.source }) else { return nil }
            guard !members.isEmpty, !groups.items.contains(where: { $0.members == members }) else { continue }
            var name: String
            repeat {
                ordinal += 1
                name = String(localized: "Imported group \(ordinal)")
            } while !names.insert(LiveChannelLayout.folded(name)).inserted
            groups.items.append(.init(name: name, members: members))
        }
        guard favourites.count <= LiveTVLibraryPolicy.favouriteLimit, groups.valid else { return nil }
        return .init(favourites: favourites, groups: groups, matched: matches, missing: missing.count,
                     newFavourites: favourites.count - prior.count, newGroups: groups.items.count - board.collections.items.count)
    }
}
