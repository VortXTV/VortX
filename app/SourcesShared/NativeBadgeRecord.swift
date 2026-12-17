import Foundation

/// A badge edit is a sparse, typed profile edit. Device keys never cross this boundary.
struct NativeBadgeRecord: Equatable, Sendable {
    let id: String
    let revision: UInt64
    let values: SourceBadgePatch

    static func accepts(_ reply: String) -> Bool {
        guard reply.utf8.count <= 256, let result = try? OwnerHistoryExactJSON.Object(Data(reply.utf8)) else { return false }
        return result.fields.count == 2 && (try? result.text("kind")) == "profile_features" &&
            result["badgeSettingsVersion"] == Data("1".utf8)
    }

    init?(state: VortxJSON, id: String) {
        guard !id.isEmpty, state["activeProfileId"] == .string(id),
              let profile = state["roster"]?["profiles"]?[id], profile["id"] == .string(id),
              profile["deleted"] == .bool(false), profile["parental"]?["kids"] == .bool(false),
              case .object(let settings) = profile["settings"] else { return nil }
        switch profile["rev"] {
        case .integer(let value) where value >= 0: revision = UInt64(value)
        case .unsigned(let value): revision = value
        default: return nil
        }
        var raw = [String: Any]()
        if case .string(let value) = settings["badgeStyle"] { raw["badgeStyle"] = value }
        if case .bool(let value) = settings["badgeStyleChooserSeen"] { raw["badgeStyleChooserSeen"] = value }
        if case .object(let map) = settings["badgeTints"] {
            var colours = [String: String]()
            for key in SourceBadgeChoice.categories {
                if case .string(let value) = map[key] { colours[key] = value }
            }
            // Keep a malformed non-empty map distinct from a reset.
            if map.isEmpty || !colours.isEmpty { raw["badgeTints"] = colours }
        }
        self.id = id
        values = SourceBadgePatch(settings: raw)
    }

    // The snapshot read after a mutation can already include a different device's edit.
    // A queued colour pick may continue only after we see our exact expected result.
    func confirms(_ previous: Self, change: SourceBadgePatch) -> Bool {
        id == previous.id && revision > previous.revision &&
            values.style == (change.style ?? previous.values.style) &&
            values.seen == (change.seen ?? previous.values.seen) &&
            values.tints == (change.tints ?? previous.values.tints)
    }

    func action(_ change: SourceBadgePatch) -> VortxJSON? {
        guard !change.isEmpty else { return nil }
        var edits = [VortxJSON]()
        func field(_ name: String, _ value: VortxJSON) {
            edits.append(.object(["field": .string(name), "value": value]))
        }
        if let style = change.style { field("badgeStyle", .string(style)) }
        if let seen = change.seen { field("badgeStyleChooserSeen", .bool(seen)) }
        if let tints = change.tints { field("badgeTints", .object(tints.mapValues(VortxJSON.string))) }
        return .object(["type": .string("patch_profile"), "id": .string(id), "edits": .array(edits)])
    }
}
