import Foundation

/// Isolated, stateless queries. Callers keep the authority to act on a result.
enum SourcePolicy {
    private static let limit = 256 * 1024

    static func resolve(action: String, input: [String: Any]) -> OwnerHistoryExactJSON.Object? {
        switch action {
        case "order", "warm", "create", "renew", "settle", "scrobble", "homeProjection": break
        default: return nil
        }
        let request: [String: Any] = ["kind": "source_policy", "version": 1, "action": action, "input": input]
        guard JSONSerialization.isValidJSONObject(request),
              let data = try? JSONSerialization.data(withJSONObject: request) else { return nil }
        return query(action: action, data: data)
    }

    /// Encode one bounded numeric batch without boxing and validating each score twice.
    private struct Order: Encodable {
        let kind = "source_policy"
        let version = 1
        let action = "order"
        let input: [String: [Int]]
    }

    static func order(scores: [Int], groupLengths: [Int]) -> Data? {
        guard (2...4096).contains(scores.count), (1...scores.count).contains(groupLengths.count) else { return nil }
        let request = Order(input: ["scores": scores, "groupLengths": groupLengths])
        guard let data = try? JSONEncoder().encode(request) else { return nil }
        return query(action: request.action, data: data)?["result"]
    }

    private static func query(action: String, data: Data) -> OwnerHistoryExactJSON.Object? {
        guard data.count <= limit,
              let runtime = try? VortxNativeRuntime(abi: VortxCABI(), ownerID: "policy", ownerName: "Policy") else { return nil }
        defer { _ = runtime.close() }
        guard let reply = try? runtime.resolve(String(decoding: data, as: UTF8.self)),
              reply.utf8.count <= limit,
              let reply = try? OwnerHistoryExactJSON.Object(Data(reply.utf8)),
              reply.fields.count == 4, (try? reply.text("kind")) == "source_policy",
              reply["version"] == Data("1".utf8), (try? reply.text("action")) == action,
              reply["result"] != nil else { return nil }
        return reply
    }
}
