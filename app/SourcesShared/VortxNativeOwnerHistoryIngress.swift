import Foundation

/// Per-response work. Never project a source-bearing document through Foundation/Double.
/// The raw slices and converted values travel with this pull, never in a cross-account cache.
actor VortxNativeOwnerHistoryIngress {
    static let shared = VortxNativeOwnerHistoryIngress()
    enum Failure: Error { case mainThreadExecution }

    struct Slices: Sendable {
        let apiKeys: Data?
        let settings: Data?
        let schema: Data?
        let host: Data?
    }
    struct Carriers: Sendable {
        let native: VortxJSON?
        let host: VortxJSON?
    }
    struct Legacy: Sendable {
        let slices: Slices
        // A conversion failure belongs to the merge, not to unrelated consumers of the backup.
        let carriers: Result<Carriers, Error>
    }
    enum Read {
        case ownerHistory(Slices)
        case legacy([String: Any], Legacy)
        case rejected
    }

    /// The decoded tree has exactly one owner after the hop. No unchecked Sendable dictionary.
    func read(_ plaintext: Data, decode: @Sendable (Data) throws -> [String: Any]) throws -> sending Read {
        guard !Thread.isMainThread else { throw Failure.mainThreadExecution }
        try Task.checkCancellation()
        let account = try VortxSyncSignpost.interval("SyncExactParse") {
            try OwnerHistoryExactJSON.Object(plaintext)
        }
        let sources = account["nativeOwnerHistorySources"] != nil
        let native = try sources ? nil : account["nativeSync"].map { try OwnerHistoryExactJSON.Object($0) }
        let slices = Slices(apiKeys: account["apiKeys"], settings: account["settings"],
                            schema: native?["schemaVersion"], host: account["nativeHostPreferences"])
        try Task.checkCancellation()
        if sources || native?["ownerHistory"] != nil || slices.schema == Data("6".utf8) {
            return .ownerHistory(slices)
        }
        guard let document = try? decode(plaintext) else { return .rejected }
        try Task.checkCancellation()
        let prepared = Self.project(document, slices: slices)
        try Task.checkCancellation()
        return .legacy(document, prepared)
    }

    /// The first account seed is constructed locally and has no prior GET response.
    static func seed(_ document: [String: Any], plaintext: Data) throws -> Legacy {
        let account = try VortxSyncSignpost.interval("SyncExactParse") {
            try OwnerHistoryExactJSON.Object(plaintext)
        }
        let slices = Slices(apiKeys: account["apiKeys"], settings: account["settings"],
                            schema: nil, host: account["nativeHostPreferences"])
        return project(document, slices: slices)
    }

    private static func project(_ document: [String: Any], slices: Slices) -> Legacy {
        let carriers = Result {
            try Carriers(native: VortxSyncSignpost.carrier(document["nativeSync"], as: VortxJSON.self),
                         host: VortxSyncSignpost.carrier(document["nativeHostPreferences"], as: VortxJSON.self))
        }
        return Legacy(slices: slices, carriers: carriers)
    }
}
