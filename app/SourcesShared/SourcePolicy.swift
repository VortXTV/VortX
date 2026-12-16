import Foundation

/// Isolated, stateless queries. Callers keep the authority to act on a result.
enum SourcePolicy {
    private static let limit = 256 * 1024

    static func resolve(request: [String: Any]) -> OwnerHistoryExactJSON.Object? {
        guard JSONSerialization.isValidJSONObject(request),
              let data = try? JSONSerialization.data(withJSONObject: request), data.count <= limit,
              let runtime = try? VortxNativeRuntime(abi: VortxCABI(), ownerID: "policy", ownerName: "Policy") else { return nil }
        defer { _ = runtime.close() }
        guard let reply = try? runtime.resolve(String(decoding: data, as: UTF8.self)),
              reply.utf8.count <= limit,
              let object = try? OwnerHistoryExactJSON.Object(Data(reply.utf8)),
              object["error"] == nil, let kind = try? object.text("kind"), kind != "error" else { return nil }
        return object
    }

    static func resolve(action: String, input: [String: Any]) -> OwnerHistoryExactJSON.Object? {
        guard let reply = resolve(request: ["kind": "source_policy", "version": 1, "action": action, "input": input]),
              reply.fields.count == 4, (try? reply.text("kind")) == "source_policy",
              reply["version"] == Data("1".utf8), (try? reply.text("action")) == action,
              reply["result"] != nil else { return nil }
        return reply
    }
}
