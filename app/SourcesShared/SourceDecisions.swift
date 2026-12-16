import Foundation

/// These queries can veto work. Credentials, leases and request identities stay with the caller.
enum SourceDecisions {
    static var orderingEnabled: Bool { enabled("sourceOrderPolicy") }
    static var warmingEnabled: Bool { enabled("directMediaWarm") }
    static var creationEnabled: Bool { enabled("ownedResolution") }
    static var repairEnabled: Bool { enabled("playbackRepair") }
    static var settlementEnabled: Bool { enabled("sourceSettlement") }

    private static func enabled(_ key: String) -> Bool {
        RemoteConfig.snapshot.isFeatureOn(key, default: true)
    }

    // Check each wire shape lazily. Older engines can implement just a subset of these
    // decisions. Only capability is retained, never a row, viewer or playback grant.
    private enum Support {
        static let order = SourcePolicy.resolve(action: "order", input: [
            "scores": [1, 2, 2, 4], "groupLengths": [3, 1]
        ])?["result"] == Data("[1,2,0,3]".utf8)
        static let warm = SourcePolicy.resolve(action: "warm", input: [
            "positionMs": 1, "durationMs": 360_002, "attempt": 1, "expired": false,
            "sameEpisode": false, "live": false, "current": true
        ])?["result"] == Data("false".utf8)
        static let create = SourcePolicy.resolve(action: "create", input: [
            "current": true, "explicit": true, "pending": true, "owned": false
        ])?["result"] == Data("false".utf8)
        static let renew = SourcePolicy.resolve(action: "renew", input: [
            "current": true, "transferId": 1, "fileId": 0, "sameSource": true,
            "handle": ["service": "torBox", "transfer": true, "file": false] as [String: Any]
        ])?["result"] == Data("false".utf8)
        static let settlement = SourcePolicy.resolve(action: "settle", input: [
            "current": true, "pending": true, "deadline": false
        ])?["result"] == Data(#""wait""#.utf8)
    }

    /// A valid denial survives a configuration change during the query.
    private static func permits(_ key: String, _ action: String, _ supported: @autoclosure () -> Bool,
                                _ input: @autoclosure () -> [String: Any]) -> Bool {
        guard enabled(key), supported(), enabled(key),
              let reply = SourcePolicy.resolve(action: action, input: input()) else { return true }
        if reply["result"] == Data("false".utf8) { return false }
        return !enabled(key) || reply["result"] == Data("true".utf8)
    }

    static func warm(position: Double, duration: Double, retry: Bool, current: Bool) -> Bool {
        guard current, position > 0, position < duration, duration - position <= 360,
              duration * 1000 < Double(Int64.max) else { return false }
        let start = Int64(position * 1000), end = Int64(duration * 1000)
        // A finer local clock can admit a sample that millisecond rounding cannot represent.
        guard start > 0, start < end, end - start <= 360_000 else { return true }
        return permits("directMediaWarm", "warm", Support.warm, [
            "positionMs": start, "durationMs": end,
            "attempt": retry ? 2 : 1, "expired": retry, "sameEpisode": false, "live": false, "current": current
        ])
    }

    static func create(current: Bool, explicit: Bool, pending: Bool, owned: Bool) -> Bool {
        guard current, explicit, !pending, !owned else { return false }
        return permits("ownedResolution", "create", Support.create, [
            "current": current, "explicit": explicit, "pending": pending, "owned": owned
        ])
    }

    static func renew(current: Bool, transfer: Int?, file: Int?, sameSource: Bool) -> Bool {
        guard current, sameSource else { return false }
        guard enabled("playbackRepair") else { return true }
        guard let transfer, transfer > 0, let file, file >= 0 else { return false }
        // The single local pair is represented by ordinals, never the account's identifiers.
        return permits("playbackRepair", "renew", Support.renew, [
            "current": current, "transferId": 1, "fileId": 0, "sameSource": sameSource,
            "handle": ["service": "torBox", "transfer": true, "file": true] as [String: Any]
        ])
    }

    static func settlement(current: Bool, pending: Bool, deadline: Bool) -> String? {
        guard current else { return "wait" }
        guard enabled("sourceSettlement") else { return nil }
        // Waiting contributors are polled. Only query when an action is possible.
        if pending && !deadline { return "wait" }
        guard Support.settlement, settlementEnabled,
              let reply = SourcePolicy.resolve(action: "settle", input: [
            "current": current, "pending": pending, "deadline": deadline
        ]), let answer = try? reply.text("result") else { return nil }
        if answer == "wait" { return answer }
        guard enabled("sourceSettlement") else { return nil }
        switch answer {
        case "complete" where !pending, "deadline" where deadline && pending: return answer
        default: return nil
        }
    }

    /// Optional diagnostic on provider-confirmed files. Keep repeated observations of a file under
    /// the same local number. The result has no effect on publication, playback or contributor work.
    static func observe(_ rows: [(String, Int)], pending: Bool, deadline: Bool) -> String? {
        guard settlementEnabled, (1...4096).contains(rows.count) else { return nil }
        var keys: [String: Int] = [:]
        var facts: [[String: Any]] = []
        for (key, height) in rows {
            guard !key.isEmpty, (0...4320).contains(height) else { return nil }
            let ordinal = keys[key] ?? (keys.count + 1)
            keys[key] = ordinal
            facts.append(["file": ordinal, "height": height, "cached": true])
        }
        let expected = !pending ? "complete" : deadline ? "deadline" : "wait"
        guard Support.settlement, settlementEnabled,
              let bytes = SourcePolicy.resolve(action: "settle", input: [
            "current": true, "pending": pending, "deadline": deadline,
            "floor": 1080, "minimum": 3, "facts": facts
        ])?["result"], let result = try? OwnerHistoryExactJSON.Object(bytes),
              result.fields.count == 3, (try? result.text("settlement")) == expected,
              let raw = result["raw"], raw == Data("true".utf8) || raw == Data("false".utf8),
              let observed = try? result.text("observation"),
              observed == (deadline ? "deadline" : "waiting") ||
                (!deadline && !pending && observed == "sufficient"),
              settlementEnabled else { return nil }
        return "cache readiness raw=\(String(decoding: raw, as: UTF8.self)) distinct=\(observed)"
    }

    /// No labels or handles cross the boundary. Check the complete reply before moving a single row.
    static func order(scores: [Int], groupLengths: [Int]) -> [Int]? {
        guard orderingEnabled, (2...4096).contains(scores.count),
              groupLengths.allSatisfy({ (0...scores.count).contains($0) }) else { return nil }
        let lengths = groupLengths.filter { $0 > 0 }
        guard lengths.reduce(0, +) == scores.count, lengths.contains(where: { $0 > 1 }),
              Support.order, orderingEnabled,
              let result = SourcePolicy.order(scores: scores, groupLengths: lengths),
              result.first == 91, result.last == 93 else { return nil }
        // The envelope parser has already validated the JSON. Read only flat unsigned
        // integer tokens here without a second array of byte slices and strings.
        var order: [Int] = []
        order.reserveCapacity(scores.count)
        var value = -1
        for byte in result.dropFirst() {
            switch byte {
            case 48...57:
                value = max(0, value) * 10 + Int(byte - 48)
                guard value < scores.count else { return nil }
            case 44, 93:
                guard value >= 0, order.count < scores.count else { return nil }
                order.append(value)
                value = -1
            case 9, 10, 13, 32: continue
            default: return nil
            }
        }
        guard order.count == scores.count else { return nil }
        var start = 0
        for length in lengths {
            var previous: Int?
            for index in order[start..<(start + length)] {
                guard (start..<(start + length)).contains(index) else { return nil }
                if let prior = previous {
                    guard scores[prior] > scores[index] ||
                            (scores[prior] == scores[index] && prior < index) else { return nil }
                }
                previous = index
            }
            start += length
        }
        return orderingEnabled ? order : nil
    }
}
