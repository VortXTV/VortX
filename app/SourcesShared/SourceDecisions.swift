import Foundation

/// These queries can veto work. Credentials, leases and request identities stay with the caller.
enum SourceDecisions {
    static var orderingEnabled: Bool { enabled("sourceOrderPolicy") }
    static var warmingEnabled: Bool { enabled("directMediaWarm") }
    static var creationEnabled: Bool { enabled("ownedResolution") }
    static var repairEnabled: Bool { enabled("playbackRepair") }
    static var settlementEnabled: Bool { enabled("sourceSettlement") }

    private static func enabled(_ key: String) -> Bool {
        RemoteConfig.snapshot.isFeatureOn(key, default: false)
    }

    /// A valid denial survives a configuration change during the query.
    private static func permits(_ key: String, _ action: String, _ input: @autoclosure () -> [String: Any]) -> Bool {
        guard enabled(key), let reply = SourcePolicy.resolve(action: action, input: input()) else { return true }
        if reply["result"] == Data("false".utf8) { return false }
        return !enabled(key) || reply["result"] == Data("true".utf8)
    }

    static func warm(position: Double, duration: Double, retry: Bool, current: Bool) -> Bool {
        guard current, position > 0, position < duration, duration * 1000 < Double(Int64.max) else { return false }
        return permits("directMediaWarm", "warm", [
            "positionMs": Int64(position * 1000), "durationMs": Int64(duration * 1000),
            "attempt": retry ? 2 : 1, "expired": retry, "sameEpisode": false, "live": false, "current": current
        ])
    }

    static func create(current: Bool, explicit: Bool, pending: Bool, owned: Bool) -> Bool {
        let allowed = permits("ownedResolution", "create", [
            "current": current, "explicit": explicit, "pending": pending, "owned": owned
        ])
        return current && explicit && !pending && !owned && allowed
    }

    static func renew(current: Bool, transfer: Int?, file: Int?, sameSource: Bool) -> Bool {
        guard current, sameSource else { return false }
        guard enabled("playbackRepair") else { return true }
        guard let transfer, transfer > 0, let file, file >= 0 else { return false }
        // The single local pair is represented by ordinals, never the account's identifiers.
        return permits("playbackRepair", "renew", [
            "current": current, "transferId": 1, "fileId": 0, "sameSource": sameSource,
            "handle": ["service": "torBox", "transfer": true, "file": true] as [String: Any]
        ])
    }

    static func settlement(current: Bool, pending: Bool, deadline: Bool) -> String? {
        guard current else { return "wait" }
        guard enabled("sourceSettlement") else { return nil }
        // Waiting contributors are polled. Only query when an action is possible.
        if pending && !deadline { return "wait" }
        guard let reply = SourcePolicy.resolve(action: "settle", input: [
            "current": current, "pending": pending, "deadline": deadline
        ]), let answer = try? reply.text("result") else { return nil }
        if answer == "wait" { return answer }
        guard enabled("sourceSettlement") else { return nil }
        switch answer {
        case "complete" where !pending, "deadline" where deadline && pending: return answer
        default: return nil
        }
    }

    /// No labels or handles cross the boundary. Check the complete reply before moving a single row.
    static func order(scores: [Int], groupLengths: [Int]) -> [Int]? {
        guard orderingEnabled, (2...4096).contains(scores.count),
              groupLengths.allSatisfy({ (0...scores.count).contains($0) }) else { return nil }
        let lengths = groupLengths.filter { $0 > 0 }
        guard lengths.reduce(0, +) == scores.count, lengths.contains(where: { $0 > 1 }),
              let result = SourcePolicy.resolve(action: "order", input: [
                "scores": scores, "groupLengths": lengths
              ])?["result"], let values = try? OwnerHistoryExactJSON.array(result),
              values.count == scores.count else { return nil }
        var order: [Int] = []
        order.reserveCapacity(scores.count)
        var start = 0
        for length in lengths {
            var previous: Int?
            for bytes in values[start..<(start + length)] {
                guard bytes.count <= 4, bytes.allSatisfy({ (48...57).contains($0) }),
                      let index = Int(String(decoding: bytes, as: UTF8.self)),
                      (start..<(start + length)).contains(index) else { return nil }
                if let prior = previous {
                    guard scores[prior] > scores[index] ||
                            (scores[prior] == scores[index] && prior < index) else { return nil }
                }
                order.append(index)
                previous = index
            }
            start += length
        }
        return orderingEnabled ? order : nil
    }
}
