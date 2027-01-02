import Foundation
import CryptoKit
import Darwin

private final class SessionABI: VortxRuntimeABI, @unchecked Sendable {
    private let lock = NSLock()
    private var next: UInt = 0
    private var states: [UInt: String] = [:]
    private var playbackUnavailable = false
    private var stateReadCount = 0
    private var inventoryRead: Int?
    private var sharedPlaybackProfiles: [String?] = []
    var stateReads: Int { lock.withLock { stateReadCount } }
    var publishedProfiles: [String?] { lock.withLock { sharedPlaybackProfiles } }
    private var rejectProgress = false
    func rejectNextProgress() { lock.withLock { rejectProgress = true } }
    private var progressCount = 0
    var progressDispatches: Int { lock.withLock { progressCount } }
    private var actionLog: [String] = []
    var actions: [String] { lock.withLock { actionLog } }
    func failPlaybackQueries() { lock.withLock { playbackUnavailable = true } }
    func create(ownerID: String, ownerName: String) -> UInt {
        hydrate("{\"roster\":{\"profiles\":{\"\(ownerID)\":{\"id\":\"\(ownerID)\",\"owner\":true,\"deleted\":false,\"addons\":\"own\"},\"kid\":{\"id\":\"kid\",\"owner\":false,\"addons\":\"share_primary\"}}},\"activeProfileId\":\"\(ownerID)\",\"libraries\":{\"kid\":{},\"\(ownerID)\":{\"watchContexts\":{\"episode\":{\"name\":\"Retain context\",\"durationMs\":1200001}}}}}")
    }
    func hydrate(_ snapshot: String) -> UInt {
        lock.lock(); defer { lock.unlock() }; next += 1; states[next] = snapshot; return next
    }
    func dispatch(_ handle: UInt, action: String, now: UInt64) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard var state = try? JSONSerialization.jsonObject(with: Data(states[handle]!.utf8)) as? [String: Any],
              let action = try? JSONSerialization.jsonObject(with: Data(action.utf8)) as? [String: Any] else { return nil }
        if action["type"] as? String == "fail" { return "{\"ok\":false}" }
        if let type = action["type"] as? String { actionLog.append(type) }
        if action["type"] as? String == "report_progress" {
            progressCount += 1
            if rejectProgress {
                rejectProgress = false
                return #"{"ok":false}"#
            }
        }
        if action["type"] as? String == "bind_sync_scope" {
            let roster = state["roster"] as! [String: Any]
            let profiles = roster["profiles"] as! [String: [String: Any]]
            let owner = profiles.first { $0.value["owner"] as? Bool == true }!.key
            state["nativeSync"] = ["schemaVersion": 1, "scope": action["scope"]!, "ownerProfileId": owner]
            states[handle] = String(decoding: try! JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]), as: UTF8.self)
            return "{\"ok\":true}"
        }
        if action["type"] as? String == "switch_profile" { state["activeProfileId"] = action["id"] }
        if action["type"] as? String == "merge_native_sync" {
            guard let incoming = action["document"] as? [String: Any],
                  incoming["scope"] as? String == (state["nativeSync"] as? [String: Any])?["scope"] as? String else { return "{\"ok\":false}" }
            state["nativeSync"] = incoming
            if let next = incoming["fixtureActiveProfile"] { state["activeProfileId"] = next }
        }
        state["fixtureMutation"] = action["value"] ?? action["type"] ?? now
        if let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) { states[handle] = String(decoding: data, as: UTF8.self) }
        return "{\"ok\":true}"
    }
    func resolve(_ handle: UInt, request: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard var query = try? JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any] else { return nil }
        if query["kind"] as? String == "installed_addons" {
            inventoryRead = stateReadCount
            query["addons"] = []
        }
        if query["kind"] as? String == "external_cw_eligibility" {
            let candidates = query.removeValue(forKey: "candidates") as! [[String: Any]]
            query["verdicts"] = candidates.map { ["key": $0["key"]!, "disposition": "eligible", "reason": "clear"] }
        }
        if query["kind"] as? String == "profile_playback" {
            sharedPlaybackProfiles.append(inventoryRead == stateReadCount ? query["profileId"] as? String : nil)
            inventoryRead = nil
            if playbackUnavailable { return "{\"kind\":\"error\"}" }
            query["continueWatching"] = [["metaId": "unsaved-series", "videoId": "opaque-video", "name": "In progress", "type": "series", "offsetMs": 120001, "durationMs": 1200001, "updatedAt": 1700000000, "watched": false, "timesWatched": 0]]
            query["history"] = [["metaId": "watched-movie", "name": "Watched movie", "type": "movie", "offsetMs": 0, "durationMs": 1000000, "updatedAt": 1700000001, "watched": true, "timesWatched": 2]]
            query["watchedVideoIdsByTitle"] = ["unsaved-series": ["other-video"]]
            query["watchedTitles"] = ["watched-movie": 2]
            query["resumeById"] = ["opaque-video": ["offsetMs": 120001, "durationMs": 1200001, "updatedAt": 1700000000], "finished": NSNull()]
        }
        if query["kind"] as? String == "edition_resume" {
            guard query["profileId"] as? String == "owner", query["selectedEdition"] as? String == query["recordedEdition"] as? String,
                  query["updatedAt"] as? UInt64 == 1700000000, query["durationMs"] as? UInt64 == 100000 else { return nil }
            switch query["id"] as? String {
            case "movie": return #"{"kind":"edition_resume","version":1,"offsetMs":20001}"#
            case "cleared": return #"{"kind":"edition_resume","version":1,"offsetMs":0}"#
            case "invalid-zero": return #"{"kind":"edition_resume","version":1,"offsetMs":false}"#
            case "stale": return #"{"kind":"edition_resume","version":1,"offsetMs":20002}"#
            case "floating": return #"{"kind":"edition_resume","version":1.0,"offsetMs":20001.0}"#
            case "malformed": return #"{"kind":"edition_resume","version":1,"offsetMs":20001,"extra":1}"#
            default: return nil
            }
        }
        if query["kind"] as? String == "resume_point" { query["resume"] = ["offsetMs": 3001, "durationMs": 100000, "updatedAt": 1700000000] }
        return String(decoding: try! JSONSerialization.data(withJSONObject: query), as: UTF8.self)
    }
    func state(_ handle: UInt) -> String? {
        lock.withLock {
            stateReadCount += 1
            return states[handle]
        }
    }
    func delta(_ handle: UInt) -> String? { "{}" }
    func free(_ handle: UInt) { lock.lock(); defer { lock.unlock() }; precondition(states.removeValue(forKey: handle) != nil) }
}

private final class MutationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private final class HostChangeReceiptBox: @unchecked Sendable {
    private let lock = NSLock()
    private var receipts: [VortxNativeCoreFacade.HostChangeReceipt] = []
    func append(_ receipt: VortxNativeCoreFacade.HostChangeReceipt) {
        lock.lock(); defer { lock.unlock() }; receipts.append(receipt)
    }
    var values: [VortxNativeCoreFacade.HostChangeReceipt] {
        lock.lock(); defer { lock.unlock() }; return receipts
    }
}

private final class SessionStore: VortxCheckpointStore, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    private var host: Data?
    private var failure = false
    private var installBeforeFailure = false
    private var block = false
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    func blockNextWrite() { lock.lock(); block = true; lock.unlock() }
    func failWrites(afterInstall: Bool = false) { lock.lock(); failure = true; installBeforeFailure = afterInstall; lock.unlock() }
    func recover() { lock.lock(); failure = false; lock.unlock() }
    func read(scope: VortxAccountScope) throws -> String? { lock.lock(); defer { lock.unlock() }; return value }
    func readHostPreferences(scope: VortxAccountScope) throws -> Data? { lock.withLock { host } }
    func commit(_ snapshot: String, scope: VortxAccountScope, hostPreferences: Data) throws {
        try commit(snapshot, scope: scope); lock.withLock { host = hostPreferences }
    }
    private var commitCount = 0
    var commits: Int { lock.withLock { commitCount } }
    func commit(_ snapshot: String, scope: VortxAccountScope) throws {
        lock.lock(); defer { lock.unlock() }
        commitCount += 1
        if block { block = false; entered.signal(); precondition(release.wait(timeout: .now() + 5) == .success) }
        if !failure || installBeforeFailure { value = snapshot }
        if failure { throw VortxNativeError.unavailable }
    }
}

// Fixture-only source witness: genuinely nonrecursive, never a fake production API.
private final class FIFOTestSource: VortxMutationAuthority, @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    func revoke() { lock.withLock { active = false } }
    func withActive(_ operation: () throws -> Void) throws {
        try lock.withLock {
            guard active else { throw VortxNativeError.superseded }
            try operation()
        }
    }
}

/// Synthetic external budget/witness boundary only, not a complete-account budget proof.
/// Session invokes withActive BEFORE taking its lease, original source or Facade commit locks.
private final class FIFOTestCheckpoint: VortxProspectiveCheckpointValidator, @unchecked Sendable {
    private let lock = NSLock()
    private var hold: Bool
    private var validations = 0
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    init(hold: Bool = false) { self.hold = hold }
    var validationCount: Int { lock.withLock { validations } }
    func withActive(_ operation: () throws -> Void) throws {
        let wait = lock.withLock { let value = hold; hold = false; return value }
        if wait {
            entered.signal()
            precondition(release.wait(timeout: .now() + 5) == .success, "unreleased FIFO validator")
        }
        try operation()
    }
    func validate(native: VortxJSON, host: VortxJSON, profileEditResults: VortxJSON) throws {
        lock.withLock { validations += 1 }
    }
}

private final class FIFOTestPublications: @unchecked Sendable {
    private let lock = NSLock()
    private weak var facade: VortxNativeCoreFacade?
    private var snapshots: [VortxJSON] = []
    func attach(_ value: VortxNativeCoreFacade) { lock.withLock { facade = value } }
    func record(_ fields: [String]) {
        guard fields.contains("native_state") else { return }
        // Never acquire Facade while holding this fixture's observation lock.
        let current = lock.withLock { facade }
        guard let bytes = current?.stateData("native_state"),
              let state = try? JSONDecoder().decode(VortxJSON.self, from: bytes) else {
            preconditionFailure("FIFO publication had no actual acknowledged state")
        }
        lock.withLock { snapshots.append(state) }
    }
    var states: [VortxJSON] { lock.withLock { snapshots } }
}

private enum MigrationDraftFixtureFailure: Error { case read, witnessReached, wrongDispatch, lostAcknowledgement }

/// Deliberately implements only the old synchronous draft requirement, and returns
/// unchecked bytes. The protocol default must isolate and fully inspect this result.
private final class MigrationDraftFallbackStore: VortxCheckpointStore, @unchecked Sendable {
    private let checkpoint = SessionStore()
    private let lock = NSLock()
    private var draft: Data?
    private var failRead = false
    private var reads = 0
    private var writes = 0
    private var readOnMain = false
    init(_ draft: Data?) { self.draft = draft }
    func setDraft(_ value: Data?, fail: Bool = false) { lock.withLock { draft = value; failRead = fail } }
    var bytes: Data? { lock.withLock { draft } }
    var draftReads: Int { lock.withLock { reads } }
    var draftWrites: Int { lock.withLock { writes } }
    var usedMainThread: Bool { lock.withLock { readOnMain } }
    var commits: Int { checkpoint.commits }
    func read(scope: VortxAccountScope) throws -> String? { try checkpoint.read(scope: scope) }
    func readHostPreferences(scope: VortxAccountScope) throws -> Data? { try checkpoint.readHostPreferences(scope: scope) }
    func commit(_ snapshot: String, scope: VortxAccountScope) throws { try checkpoint.commit(snapshot, scope: scope) }
    func commit(_ snapshot: String, scope: VortxAccountScope, hostPreferences: Data) throws {
        try checkpoint.commit(snapshot, scope: scope, hostPreferences: hostPreferences)
    }
    func readMigrationDraft(scope: VortxAccountScope) throws -> Data? {
        try lock.withLock {
            reads += 1; readOnMain = readOnMain || Thread.isMainThread
            if failRead { throw MigrationDraftFixtureFailure.read }
            return draft
        }
    }
    func retainMigrationDraft(_ archive: Data, scope: VortxAccountScope, expected: Data?, authority: any VortxMutationAuthority) throws {
        try VortxNativeWatchedArchive.validate(archive, scope: scope)
        try lock.withLock {
            try authority.withActive {
                guard draft == expected else { throw VortxNativeError.superseded }
                draft = archive; writes += 1
            }
        }
    }
}

private final class MigrationProgressAuthority: VortxMutationAuthority, @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0
    func retireThroughABA() { lock.withLock { generation += 2 } }
    func withActive(_ operation: () throws -> Void) throws {
        try lock.withLock {
            guard generation == 0 else { throw VortxNativeError.superseded }
            try operation()
        }
    }
}

/// This existential must reach the witness requirement. The old entry point fails
/// loudly; the real encrypted store still owns exact CAS, sealing and readback.
private struct MigrationProgressWitnessStore: VortxCheckpointStore {
    let encrypted: VortxEncryptedCheckpointStore
    let installs = MutationCounter()
    let checkpointFailures = MutationCounter()
    func read(scope: VortxAccountScope) throws -> String? { try encrypted.read(scope: scope) }
    func readHostPreferences(scope: VortxAccountScope) throws -> Data? { try encrypted.readHostPreferences(scope: scope) }
    func commit(_ snapshot: String, scope: VortxAccountScope) throws {
        guard checkpointFailures.value == 0 else { throw VortxNativeError.unavailable }
        try encrypted.commit(snapshot, scope: scope)
    }
    func commit(_ snapshot: String, scope: VortxAccountScope, hostPreferences: Data) throws {
        guard checkpointFailures.value == 0 else { throw VortxNativeError.unavailable }
        try encrypted.commit(snapshot, scope: scope, hostPreferences: hostPreferences)
    }
    func readMigrationDraft(scope: VortxAccountScope) throws -> Data? { try encrypted.readMigrationDraft(scope: scope) }
    func retainMigrationDraft(_ archive: Data, scope: VortxAccountScope, expected: Data?, authority: any VortxMutationAuthority) throws {
        throw MigrationDraftFixtureFailure.wrongDispatch
    }
    func retainValidatedMigrationDraft(_ draft: VortxNativeWatchedArchive.ValidatedDraft,
        scope: VortxAccountScope, expected: Data?, authority: any VortxMutationAuthority) throws {
        installs.increment()
        try encrypted.retainValidatedMigrationDraft(draft, scope: scope, expected: expected, authority: authority)
    }
}

/// Distinct markers prove existential dispatch selects the async witness rather than
/// the compatibility extension. Neither path returns unvalidated fixture bytes.
private struct MigrationDraftWitnessStore: VortxCheckpointStore {
    let checkpoint = SessionStore()
    func read(scope: VortxAccountScope) throws -> String? { try checkpoint.read(scope: scope) }
    func commit(_ snapshot: String, scope: VortxAccountScope) throws { try checkpoint.commit(snapshot, scope: scope) }
    func readMigrationDraft(scope: VortxAccountScope) throws -> Data? { throw MigrationDraftFixtureFailure.wrongDispatch }
    func readMigrationDraftCooperatively(scope: VortxAccountScope,
        isCurrent: @escaping @Sendable () -> Bool,
        checkpoint: (@Sendable () async throws -> Void)?) async throws -> Data? {
        throw MigrationDraftFixtureFailure.witnessReached
    }
}

private final class SessionTransport: VortxResourceTransport, @unchecked Sendable {
    final class Token: VortxResourceCancellation, @unchecked Sendable { func cancel() {} }
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    func makeCancellation() throws -> any VortxResourceCancellation { Token() }
    func load(_ requestJSON: String, cancellation: any VortxResourceCancellation) throws -> String {
        var input = try JSONDecoder().decode(VortxJSON.self, from: Data(requestJSON.utf8))
        if input["request"]?["id"] == .string("slow") { entered.signal(); precondition(release.wait(timeout: .now() + 5) == .success) }
        var groups: [VortxJSON] = []
        if input["request"]?["resource"] == .string("catalog"), let addon = input["addons"]?.array?.first?["id"] {
            let extra = try input["request"]?["extra"]?.decode([[String]].self) ?? []
            let skip = extra.first { $0.first == "skip" }.flatMap { Int($0[1]) } ?? 0
            let items: [VortxJSON] = skip >= 2 ? [] : [.object(["id": .string("page-\(skip)"), "type": .string("movie"), "name": .string("Page \(skip)")])]
            groups = [.object(["addonId": addon, "status": .string("ready"), "content": .object(["metas": .array(items)])])]
        }
        input = .object(["kind": .string("resource_result"), "requestId": input["requestId"]!, "generation": input["generation"]!,
                         "request": input["request"]!, "groups": .array(groups), "cancelled": .bool(false)])
        return String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
    }
}

/// Gates individual requests without honoring cancellation, so stale-output tests exercise the
/// production fences rather than depending on a cooperative provider returning early.
private final class CatalogFanoutTransport: VortxResourceTransport, @unchecked Sendable {
    final class Token: VortxResourceCancellation, @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func cancel() { lock.withLock { value = true } }
        var cancelled: Bool { lock.withLock { value } }
    }
    private let lock = NSLock()
    private let gates: [String: DispatchSemaphore]
    private var requests: [String] = []
    private var tokens: [String: Token] = [:]
    private var active = 0
    private var peak = 0
    init(held: [String]) { gates = Dictionary(uniqueKeysWithValues: held.map { ($0, DispatchSemaphore(value: 0)) }) }
    var started: [String] { lock.withLock { requests } }
    var maximumActive: Int { lock.withLock { peak } }
    func wasCancelled(_ key: String) -> Bool { lock.withLock { tokens[key]?.cancelled == true } }
    func release(_ key: String) { gates[key]?.signal() }
    func makeCancellation() throws -> any VortxResourceCancellation { Token() }
    func load(_ requestJSON: String, cancellation: any VortxResourceCancellation) throws -> String {
        let input = try JSONDecoder().decode(VortxJSON.self, from: Data(requestJSON.utf8))
        let request = try input["request"]!.decode(VortxResourceRequest.self)
        let query = request.extra.first { $0.first == "search" }?.last ?? ""
        let skip = request.extra.first { $0.first == "skip" }?.last
        let key = query + "/" + request.id + (skip.map { "/skip" + $0 } ?? "")
        lock.withLock { requests.append(key); tokens[key] = cancellation as? Token; active += 1; peak = max(peak, active) }
        defer { lock.withLock { active -= 1 } }
        if let gate = gates[key] { precondition(gate.wait(timeout: .now() + 10) == .success, "unreleased catalog \(key)") }
        if request.id == "failure" || (request.id == "fifth" && skip != nil) { throw VortxNativeError.unavailable }
        let meta: VortxJSON = .object(["id": .string(key), "name": .string(key), "type": .string(request.type)])
        let groups: [VortxJSON] = [.object(["addonId": input["addons"]!.array!.first!["id"]!, "status": .string("ready"),
            "content": .object(["metas": .array([meta])])])]
        return String(decoding: try JSONEncoder().encode(VortxJSON.object(["kind": .string("resource_result"),
            "requestId": input["requestId"]!, "generation": input["generation"]!, "request": input["request"]!,
            "groups": .array(groups), "cancelled": .bool(false)])), as: UTF8.self)
    }
}

private final class CatalogPublications: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [VortxJSON] = []
    func append(_ value: VortxJSON) { lock.withLock { values.append(value) } }
    var count: Int { lock.withLock { values.count } }
}

private final class DetailFanoutTransport: VortxResourceTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let gates: [String: DispatchSemaphore]
    private let holdFirstOnly: Bool
    private let timeouts: Set<String>
    private let serverErrors: Set<String>
    private var requests: [String] = []
    private var budgets: [(resource: VortxResourceRequest.Resource, milliseconds: UInt64)] = []
    private var bodyLimits: [UInt64] = []
    private var totalLimits: [UInt64] = []
    private var active = 0
    private var peak = 0
    private var metaActive = 0, metaPeak = 0, streamActive = 0, streamPeak = 0
    init(held: [String], holdFirstOnly: Bool = false, timeouts: Set<String> = [], serverErrors: Set<String> = []) {
        gates = Dictionary(uniqueKeysWithValues: held.map { ($0, DispatchSemaphore(value: 0)) })
        self.holdFirstOnly = holdFirstOnly
        self.timeouts = timeouts
        self.serverErrors = serverErrors
    }
    func budget(of key: String) -> UInt64? {
        lock.withLock { requests.firstIndex(of: key).map { budgets[$0].milliseconds } }
    }
    var started: [String] { lock.withLock { requests } }
    var requestBudgets: [(resource: VortxResourceRequest.Resource, milliseconds: UInt64)] { lock.withLock { budgets } }
    var requestBodyLimits: [UInt64] { lock.withLock { bodyLimits } }
    var requestTotalLimits: [UInt64] { lock.withLock { totalLimits } }
    var maximumActive: Int { lock.withLock { peak } }
    var maximumMetaActive: Int { lock.withLock { metaPeak } }
    var maximumStreamActive: Int { lock.withLock { streamPeak } }
    func release(_ key: String) { gates[key]?.signal() }
    func makeCancellation() throws -> any VortxResourceCancellation { CatalogFanoutTransport.Token() }
    func load(_ requestJSON: String, cancellation: any VortxResourceCancellation) throws -> String {
        let input = try JSONDecoder().decode(VortxJSON.self, from: Data(requestJSON.utf8))
        let request = try input["request"]!.decode(VortxResourceRequest.self)
        let addons = input["addons"]!.array!
        precondition(addons.count == 1) // no native multi-addon queue can consume a leg's budget
        let addonID = try addons[0]["id"]!.decode(String.self)
        let key = request.id + "/" + request.resource.rawValue + "/" + addonID
        let budget = try input["budgetMs"]!.decode(UInt64.self)
        let bodyLimit = try input["maxResponseBytes"]!.decode(UInt64.self)
        let totalLimit = try input["maxTotalResponseBytes"]!.decode(UInt64.self)
        let attempt = lock.withLock {
            requests.append(key); budgets.append((request.resource, budget)); bodyLimits.append(bodyLimit); totalLimits.append(totalLimit)
            active += 1; peak = max(peak, active)
            if request.resource == .meta { metaActive += 1; metaPeak = max(metaPeak, metaActive) }
            else { streamActive += 1; streamPeak = max(streamPeak, streamActive) }
            return requests.filter { $0 == key }.count
        }
        defer { lock.withLock {
            active -= 1
            if request.resource == .meta { metaActive -= 1 } else { streamActive -= 1 }
        } }
        if let gate = gates[key], !holdFirstOnly || attempt == 1 { precondition(gate.wait(timeout: .now() + 10) == .success, "unreleased detail leg") }
        // Cancellation deliberately ignored: session/publication fences must reject late output.
        if request.resource == .stream && addonID == "source6" { throw VortxNativeError.unavailable }
        let content: VortxJSON
        if request.resource == .meta {
            content = .object(["meta": .object(["id": .string(request.id), "type": .string(request.type), "name": .string("Fixture \(attempt)"),
                "videos": .array([.object(["id": .string(request.id + ":1:1"), "season": .integer(1), "episode": .integer(1)])])])])
        } else if addonID == "source7" {
            content = .object(["streams": .array([.string("malformed")])])
        } else { content = .object(["streams": .array([.object(["url": .string("https://fixture.invalid/video.mp4?attempt=\(attempt)")])])]) }
        let groups: [VortxJSON] = request.resource == .stream && addonID == "source8" ? [] : timeouts.contains(key) ? [
            .object(["addonId": .string(addonID), "status": .string("timeout"), "error": .object(["code": .string("timeout")])])] :
            serverErrors.contains(key) ? [.object(["addonId": .string(addonID), "status": .string("error"),
                "error": .object(["code": .string("http"), "status": .integer(522)])])] : [
            .object(["addonId": .string(addonID), "status": .string("ready"), "content": content])]
        return String(decoding: try JSONEncoder().encode(VortxJSON.object(["kind": .string("resource_result"),
            "requestId": input["requestId"]!, "generation": input["generation"]!, "request": input["request"]!,
            "groups": .array(groups), "cancelled": .bool(false)])), as: UTF8.self)
    }
}

@main enum VortxNativeSessionTests {
    static func check(_ value: Bool, _ message: String? = nil, line: Int = #line) {
        precondition(value, message ?? "session assertion at line \(line)")
    }
    @MainActor static func migrationProgressLeaseTests() async throws {
        let owner = UUID(uuidString: "90000000-0000-0000-0000-000000000009")!
        let scope = VortxAccountScope(account: "lease-draft.fixture", ownerProfileID: owner.uuidString)
        let source = Data(#"{"vortx":{"library":[{"id":"tt2934286","type":"series","watched":"tt2934286:1:5:5:eJyTZwAAAEAAIA=="},{"id":"tt2934287","type":"series","watched":"tt2934287:1:5:5:eJyTZwAAAEAAIA=="}],"addons":[{"transportUrl":"https://original.invalid/manifest.json","manifest":{"id":"original","name":"Original","version":"1.0.0","resources":["meta"],"types":["series"]}}]},"futureSource":{"keep":42}}"#.utf8)
        let pending = try await VortxLegacyWatchedMigration.prepare(accountID: scope.account, ownerProfileID: owner,
            document: source, profileIDs: [owner], isCurrent: { true }, fetch: { _ in
                throw URLError(.notConnectedToInternet) // Synthetic failure; no provider/network call.
            })
        let originalPending = try pending.pendingArchives
        check(originalPending.count == 2)
        let originalSource = try VortxNativeBootstrapArchive.encode(document: Data(#"{"originalFuture":{"kept":true}}"#.utf8))
        let envelope = try VortxNativeBootstrapArchive.encode(document: Data(#"{"future":{"keep":42},"apiKeys":{"provider":"fixture-excluded"}}"#.utf8),
            material: Data(#"{"schemaVersion":1,"sourceClock":1000.125}"#.utf8), authenticatedSourceArchive: originalSource)
        let pooled = try VortxNativeWatchedArchive.retaining(envelope, pending: originalPending, scope: scope)
        let archive = Data(" \n".utf8) + pooled + Data("\n".utf8)
        let candidate = archive + Data(" \n".utf8), winner = archive + Data(" \t\n".utf8)
        let worker = VortxNativeWatchedArchive.RecoveryWorker(scope: scope, isCurrent: { true })
        var callerBytes = archive
        let proof = try await worker.validatedDraft(callerBytes)
        callerBytes.append(0x20)
        check(try proof.bytes(for: scope) == archive)
        check(callerBytes != archive)
        for foreign in [VortxAccountScope(account: "foreign", ownerProfileID: owner.uuidString),
                        VortxAccountScope(account: scope.account, ownerProfileID: UUID().uuidString)] {
            do { _ = try proof.bytes(for: foreign); preconditionFailure("Witness escaped its exact owner/account scope") }
            catch VortxNativeError.invalidSnapshot {}
            do {
                _ = try await VortxNativeWatchedArchive.RecoveryWorker(scope: foreign, isCurrent: { true }).validatedDraft(archive)
                preconditionFailure("Full replay accepted another scope's pending records")
            } catch {}
        }
        let composed = VortxAccountScope(account: "caf\u{e9}", ownerProfileID: owner.uuidString)
        let decomposed = VortxAccountScope(account: "cafe\u{301}", ownerProfileID: owner.uuidString)
        check(composed.account == decomposed.account && composed.authenticatedData != decomposed.authenticatedData)
        let exactScopeProof = try await VortxNativeWatchedArchive.RecoveryWorker(scope: composed, isCurrent: { true }).validatedDraft(envelope)
        do { _ = try exactScopeProof.bytes(for: decomposed); preconditionFailure("Witness compared Unicode-canonical scope instead of exact bytes") }
        catch VortxNativeError.invalidSnapshot {}
        let fallback = MigrationDraftFallbackStore(nil)
        let generic: any VortxCheckpointStore = fallback
        try generic.retainValidatedMigrationDraft(proof, scope: scope, expected: nil, authority: MigrationProgressAuthority())
        check(fallback.bytes == archive && fallback.draftWrites == 1)
        do { try generic.retainValidatedMigrationDraft(proof, scope: scope, expected: nil, authority: MigrationProgressAuthority())
            preconditionFailure("Generic fallback bypassed expected bytes") }
        catch VortxNativeError.superseded {}
        check(fallback.bytes == archive && fallback.draftWrites == 1)

        let directory = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("phase-b-session-draft")
        let key = SymmetricKey(data: Data(repeating: 0x52, count: 32))
        let encrypted = try VortxEncryptedCheckpointStore(directory: directory, key: key)
        let witness = MigrationProgressWitnessStore(encrypted: encrypted)
        let erased: any VortxCheckpointStore = witness
        let session = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: SessionABI(),
            store: erased, transport: SessionTransport(), allowNewAccount: true)
        let initialState = try encrypted.read(scope: scope), initialHost = try encrypted.readHostPreferences(scope: scope)
        let digest = SHA256.hash(data: scope.authenticatedData).map { String(format: "%02x", $0) }.joined()
        let draftURL = directory.appendingPathComponent("native-migration-draft-v1-\(digest).sealed")
        let visits = MutationCounter(), sentinel = MutationCounter()
        try await session.retainMigrationProgress(archive, expected: nil, authority: MigrationProgressAuthority(), checkpoint: {
            visits.increment()
            // For this one-source/two-pending journal, boundary 10 is between the
            // strict pending replays. No continuation or elapsed threshold is used.
            if visits.value == 10 {
                await MainActor.run { sentinel.increment() }
                _ = try await session.authenticatedSourceArchive() // Must acquire the session lease now.
            }
        })
        check(visits.value >= 10 && sentinel.value == 1 && witness.installs.value == 1)
        check(try encrypted.readMigrationDraft(scope: scope) == archive)
        check(Set(try VortxNativeWatchedArchive.entries(archive, key: VortxNativeWatchedArchive.pendingKey)) == Set(originalPending))
        check(try encrypted.read(scope: scope) == initialState)
        check(try encrypted.readHostPreferences(scope: scope) == initialHost)
        let originalCiphertext = try Data(contentsOf: draftURL)
        let sourceDigest = SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()
        let mismatchedPool = Data(String(decoding: archive, as: UTF8.self)
            .replacingOccurrences(of: sourceDigest, with: String(repeating: "0", count: 64)).utf8)
        check(mismatchedPool != archive)
        let invalid = [Data("not-json".utf8), mismatchedPool,
            Data(#"{"schemaVersion":1,"excludedCredentialPaths":[],"hostDocument":{"authKey":"synthetic-not-a-credential"}}"#.utf8),
            Data(#"{"schemaVersion":1,"excludedCredentialPaths":[],"hostDocument":{"nativeWatchedMigrationEvidence":["not-base64"]}}"#.utf8)]
        for bad in invalid {
            do { try await session.retainMigrationProgress(bad, expected: archive, authority: MigrationProgressAuthority())
                preconditionFailure("Session minted an invalid or credential-bearing draft witness") }
            catch {}
            check(witness.installs.value == 1)
            check(try Data(contentsOf: draftURL) == originalCiphertext)
        }
        let cancelledVisits = MutationCounter()
        let cancelled = Task {
            try await session.retainMigrationProgress(candidate, expected: archive, authority: MigrationProgressAuthority(), checkpoint: {
                cancelledVisits.increment()
                if cancelledVisits.value == 10 { withUnsafeCurrentTask { $0?.cancel() } }
            })
        }
        do { try await cancelled.value; preconditionFailure("Cancelled leased retention installed bytes") }
        catch is CancellationError {}
        check(cancelledVisits.value == 10 && witness.installs.value == 1)
        let retired = MigrationProgressAuthority(), retiredVisits = MutationCounter()
        do {
            try await session.retainMigrationProgress(candidate, expected: archive, authority: retired, checkpoint: {
                retiredVisits.increment()
                if retiredVisits.value == 10 { retired.retireThroughABA() }
            })
            preconditionFailure("Retired source generation installed bytes")
        } catch LegacyWatchedBitfieldMigrationEvidence.Failure.admissionRevoked {}
        check(retiredVisits.value == 10 && witness.installs.value == 1)
        check(try Data(contentsOf: draftURL) == originalCiphertext)
        let refusedVisits = MutationCounter()
        do { try await session.retainMigrationProgress(candidate, expected: archive, authority: retired,
                checkpoint: { refusedVisits.increment() })
            preconditionFailure("Already-retired source started validation") }
        catch VortxNativeError.superseded {}
        check(refusedVisits.value == 0 && witness.installs.value == 1)
        do { try encrypted.retainValidatedMigrationDraft(proof, scope: scope, expected: archive, authority: retired)
            preconditionFailure("Validation witness substituted for live source authority") }
        catch VortxNativeError.superseded {}
        check(try Data(contentsOf: draftURL) == originalCiphertext)

        // Semantic equality cannot replace exact expected bytes. A concurrent winner
        // is installed while replay is suspended, and must survive the losing CAS.
        let conflictVisits = MutationCounter()
        do {
            try await session.retainMigrationProgress(candidate, expected: archive, authority: MigrationProgressAuthority(), checkpoint: {
                conflictVisits.increment()
                if conflictVisits.value == 10 {
                    try encrypted.retainMigrationDraft(winner, scope: scope, expected: archive, authority: MigrationProgressAuthority())
                }
            })
            preconditionFailure("Stale prevalidated bytes replaced a concurrent winner")
        } catch VortxNativeError.superseded {}
        check(conflictVisits.value >= 10)
        check(try encrypted.readMigrationDraft(scope: scope) == winner)
        let afterWinner = try Data(contentsOf: draftURL)
        do { try encrypted.retainValidatedMigrationDraft(proof, scope: scope, expected: archive, authority: MigrationProgressAuthority())
            preconditionFailure("Witness bypassed concrete expected-byte CAS") }
        catch VortxNativeError.superseded {}
        check(try Data(contentsOf: draftURL) == afterWinner)
        let lost = VortxNativeWatchedArchive.DraftPublisher(expected: winner) { bytes, expected in
            try await session.retainMigrationProgress(bytes, expected: expected, authority: MigrationProgressAuthority())
            throw MigrationDraftFixtureFailure.lostAcknowledgement
        }
        do { try await lost.publish(candidate); preconditionFailure("Missing lost-ACK fixture error") }
        catch MigrationDraftFixtureFailure.lostAcknowledgement {}
        let afterLostACK = try Data(contentsOf: draftURL)
        do { try await lost.publish(candidate); preconditionFailure("Lost ACK advanced publisher expected bytes") }
        catch VortxNativeError.superseded {}
        check(try Data(contentsOf: draftURL) == afterLostACK)
        check(try encrypted.readMigrationDraft(scope: scope) == candidate)
        let abaVisits = MutationCounter()
        do {
            try await session.retainMigrationProgress(archive, expected: candidate, authority: MigrationProgressAuthority(), checkpoint: {
                abaVisits.increment()
                if abaVisits.value == 10 {
                    await session.close()
                    let replacement = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: SessionABI(),
                        store: erased, transport: SessionTransport())
                    do { try await replacement.retainMigrationProgress(winner, expected: candidate, authority: MigrationProgressAuthority()) }
                    catch { await replacement.close(); throw error }
                    await replacement.close()
                }
            })
            preconditionFailure("Same-account reopen reactivated the old session lease")
        } catch LegacyWatchedBitfieldMigrationEvidence.Failure.admissionRevoked {}
        check(abaVisits.value == 10)
        check(try encrypted.readMigrationDraft(scope: scope) == winner)
        let uncertain = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: SessionABI(),
            store: erased, transport: SessionTransport())
        let uncertainVisits = MutationCounter(), installsBeforeUncertain = witness.installs.value
        let beforeUncertain = try Data(contentsOf: draftURL)
        do {
            try await uncertain.retainMigrationProgress(candidate, expected: winner, authority: MigrationProgressAuthority(), checkpoint: {
                uncertainVisits.increment()
                if uncertainVisits.value == 10 {
                    witness.checkpointFailures.increment()
                    do { _ = try await uncertain.dispatch([#"{"type":"fixture-change","value":99}"#], now: 1)
                        preconditionFailure("Missing checkpoint-failure fixture error") }
                    catch VortxNativeError.checkpointUncertain {}
                }
            })
            preconditionFailure("Suspended validation ignored newly uncertain checkpoint")
        } catch VortxNativeError.checkpointUncertain {}
        check(uncertainVisits.value >= 10 && witness.installs.value == installsBeforeUncertain)
        check(try Data(contentsOf: draftURL) == beforeUncertain)
        await uncertain.close()
        let cold = try VortxEncryptedCheckpointStore(directory: directory, key: key)
        check(try cold.readMigrationDraft(scope: scope) == winner)
        check(try cold.read(scope: scope) == initialState)
        check(try cold.readHostPreferences(scope: scope) == initialHost)
        print("Leased draft retention: strict witness, existential/fallback, cancellation, source/session ABA, exact CAS, lost ACK and conservation passed")
    }
    @MainActor static func migrationDraftProtocolTests() async throws {
        let scope = VortxAccountScope(account: "protocol-draft.fixture", ownerProfileID: "90000000-0000-0000-0000-000000000009")
        let original = try VortxNativeBootstrapArchive.encode(document: Data(#"{"future":{"exact":"retained"}}"#.utf8))
        // Keep noncanonical envelope whitespace too: readers may inspect, never rewrite.
        let bytes = Data(" \n".utf8) + original + Data("\n".utf8)
        let backing = MigrationDraftFallbackStore(bytes)
        let erased: any VortxCheckpointStore = backing
        check(try await erased.readMigrationDraftCooperatively(scope: scope, isCurrent: { true }, checkpoint: nil) == bytes)
        check(backing.draftReads == 1 && !backing.usedMainThread)
        let session = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: SessionABI(),
            store: erased, transport: SessionTransport(), allowNewAccount: true)
        let initialCommits = backing.commits
        check(try await session.migrationDraft() == bytes)
        check(backing.bytes == bytes && !backing.usedMainThread && backing.commits == initialCommits)
        let invalid = [Data("not-json".utf8),
            Data(#"{"schemaVersion":1,"excludedCredentialPaths":[],"hostDocument":{"authKey":"synthetic-not-a-credential"}}"#.utf8),
            Data(#"{"schemaVersion":1,"excludedCredentialPaths":[],"hostDocument":{"nativeWatchedMigrationEvidence":["not-base64"]}}"#.utf8)]
        for bad in invalid {
            backing.setDraft(bad)
            do { _ = try await erased.readMigrationDraftCooperatively(scope: scope, isCurrent: { true }, checkpoint: nil)
                preconditionFailure("Generic existential accepted malformed or credential-bearing draft") }
            catch {}
            do { _ = try await session.migrationDraft(); preconditionFailure("Session accepted malformed or credential-bearing draft") }
            catch {}
            check(backing.bytes == bad && backing.commits == initialCommits)
        }
        backing.setDraft(nil)
        check(try await session.migrationDraft() == nil)
        backing.setDraft(bytes, fail: true)
        do { _ = try await session.migrationDraft(); preconditionFailure("Draft read error became absence") }
        catch MigrationDraftFixtureFailure.read {}
        backing.setDraft(bytes)
        let readsBeforeRevocation = backing.draftReads
        do { _ = try await session.migrationDraft(isCurrent: { false }); preconditionFailure("Revoked draft read admitted") }
        catch {}
        check(backing.draftReads == readsBeforeRevocation && backing.bytes == bytes)
        // The second fallback boundary is after the immutable read but before replay.
        // Deterministic callback cancellation needs no park continuation or timing claim.
        let cancelVisits = MutationCounter()
        let cancelled = Task {
            try await erased.readMigrationDraftCooperatively(scope: scope, isCurrent: { true }, checkpoint: {
                cancelVisits.increment()
                if cancelVisits.value == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            })
        }
        do { _ = try await cancelled.value; preconditionFailure("Cancelled generic read returned bytes") }
        catch is CancellationError {}
        check(cancelVisits.value == 2 && backing.bytes == bytes && backing.commits == initialCommits)
        let closeVisits = MutationCounter()
        do {
            _ = try await session.migrationDraft(checkpoint: {
                closeVisits.increment()
                // Actual session closure must be able to acquire its lease while the
                // migrationDraft call is suspended; a held lease would deadlock here.
                if closeVisits.value == 2 { await session.close() }
            })
            preconditionFailure("Closed session published a suspended draft read")
        } catch {}
        check(closeVisits.value == 2 && backing.bytes == bytes && backing.commits == initialCommits)
        // A distinct conformer's witness must be reached through both existential and
        // actual session dispatch, not replaced by the extension's synchronous fallback.
        let witness: any VortxCheckpointStore = MigrationDraftWitnessStore()
        do { _ = try await witness.readMigrationDraftCooperatively(scope: scope, isCurrent: { true }, checkpoint: nil)
            preconditionFailure("Witness marker missing") }
        catch MigrationDraftFixtureFailure.witnessReached {}
        let witnessSession = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: SessionABI(),
            store: witness, transport: SessionTransport(), allowNewAccount: true)
        do { _ = try await witnessSession.migrationDraft(); preconditionFailure("Session witness marker missing") }
        catch MigrationDraftFixtureFailure.witnessReached {}
        await witnessSession.close()
        print("Migration draft protocol: strict generic fallback, existential witness, session revocation and exact bytes passed")
    }
    static func eventually(_ predicate: () -> Bool, line: Int = #line) async throws {
        for _ in 0..<400 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        check(false, line: line)
    }
    /// Slow first open: a stream window of eight under a ten-leg cap. A provider that recently answered 5xx/522
    /// waits behind healthy peers with a short budget; one that only timed out waits behind them with its full
    /// budget (slow add-ons routinely answer in 25 to 35 s). Rows keep install order.
    static func libraryProviderResultTests() async throws {
        struct Transport: VortxResourceTransport {
            func makeCancellation() throws -> any VortxResourceCancellation { SessionTransport.Token() }
            func load(_ requestJSON: String, cancellation: any VortxResourceCancellation) throws -> String {
                let input = try JSONDecoder().decode(VortxJSON.self, from: Data(requestJSON.utf8))
                let path = input["request"]!, addons = input["addons"]!.array!
                let groups = addons.map { source -> VortxJSON in
                    let id = source["id"]!
                    if id == .string("valid") {
                        let meta = VortxJSON.object(["id": .string("tt1"), "type": .string("movie"), "name": .string("Verified")])
                        return .object(["addonId": id, "status": .string("ready"), "content": .object(["meta": meta])])
                    }
                    return .object(["addonId": id, "status": .string(id == .string("timeout") ? "timeout" : "error"),
                                    "error": .object(["code": id])])
                }
                let result = VortxJSON.object(["kind": .string("resource_result"), "requestId": input["requestId"]!,
                    "generation": input["generation"]!, "request": path, "groups": .array(groups), "cancelled": .bool(false)])
                return String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
            }
        }
        func addon(_ id: String) -> VortxResourceAddon {
            .init(id: id, transportUrl: "https://\(id).invalid/manifest.json",
                  manifest: .object(["resources": .array([.string("meta"), .string("subtitles")])]))
        }
        let session = try VortxNativeSession(scope: .init(account: "provider-results", ownerProfileID: "owner"),
            ownerName: "Owner", abi: SessionABI(), store: SessionStore(), transport: Transport(), allowNewAccount: true)
        func lookup(_ ids: [String]) async throws -> VortxJSON {
            try await session.libraryMetadata(id: "tt1", type: "movie", profileID: "owner", addons: ids.map(addon))
        }
        let match = try await lookup(["unavailable", "valid", "timeout"])
        check(match["name"] == .string("Verified"))
        do {
            _ = try await lookup(["malformed"])
            check(false)
        } catch VortxNativeError.invalidResponse {}
        do {
            _ = try await lookup(["timeout", "unavailable"])
            check(false)
        } catch VortxNativeError.unavailable {}
        let request = VortxResourceRequest(resource: .subtitles, type: "movie", id: "tt1")
        let sources = ["timeout", "unavailable"].map(addon)
        let rows = try await session.loadSubtitles(request: request, addons: sources)
        check(rows.array?.compactMap { $0["content"]?["content"]?["code"] } == [.string("timeout"), .string("unavailable")])
        check(VortxResourceGroup.Failure(code: "unavailable").userMessage == "Add-on unavailable for this request. Try again.")
        await session.close()
    }

    static func providerLegSchedulingTests() async throws {
        try await libraryProviderResultTests()
        check(VortxProviderLegPolicy.metaWindow == 2 && VortxProviderLegPolicy.streamWindow == 8)
        check(VortxProviderLegPolicy.metaWindow + VortxProviderLegPolicy.streamWindow <= VortxProviderLegPolicy.maximumConcurrentLegs)
        check(VortxProviderLegPolicy.streamOrder(count: 5, degraded: [1, 3]) == [0, 2, 4, 1, 3])
        check(VortxProviderLegPolicy.streamOrder(count: 3, degraded: []) == [0, 1, 2])
        check(VortxProviderLegPolicy.budgetMs(.stream, health: .healthy) == 40_000)
        check(VortxProviderLegPolicy.budgetMs(.stream, health: .slow) == 40_000, "a timeout alone never shortens the budget")
        check(VortxProviderLegPolicy.budgetMs(.stream, health: .failing) == 8_000)
        check(VortxProviderLegPolicy.budgetMs(.meta, health: .failing) == 20_000)
        let full = VortxProviderLegPolicy.budgetMs(.stream, health: .healthy)
        let memoryWindow = VortxProviderLegPolicy.degradedMemory
        var memory = VortxProviderHealthMemory()
        let now = Date(timeIntervalSince1970: 1_000)
        memory.record(.failed(addonId: "a", failure: .init(code: "timeout")), budgetMs: full, now: now)
        memory.record(.failed(addonId: "b", failure: .init(code: "http", status: 522)), budgetMs: full, now: now)
        memory.record(.failed(addonId: "c", failure: .init(code: "http", status: 404)), budgetMs: full, now: now)
        memory.record(.failed(addonId: "d", failure: .init(code: "cancelled")), budgetMs: full, now: now)
        check(memory.health("a", now: now) == .slow && memory.health("b", now: now) == .failing)
        check(memory.isDegraded("a", now: now) && memory.isDegraded("b", now: now))
        check(!memory.isDegraded("c", now: now) && !memory.isDegraded("d", now: now))
        check(!memory.isDegraded("a", now: now.addingTimeInterval(memoryWindow + 1)))
        // A failing provider that keeps timing out under its short budget never extends its own window: the
        // short budget, not the provider, ended those legs. It gets the full budget back once the window since
        // its original 5xx has passed, so a slow but healthy add-on cannot be starved for the whole session.
        var starved = memory
        var at = now.addingTimeInterval(30)
        while at.timeIntervalSince(now) <= memoryWindow {
            let budget = VortxProviderLegPolicy.budgetMs(.stream, health: starved.health("b", now: at))
            check(budget == 8_000, "a failing provider runs on the short budget inside its window")
            starved.record(.failed(addonId: "b", failure: .init(code: "timeout")), budgetMs: budget, now: at)
            at = at.addingTimeInterval(60)
        }
        let recovered = now.addingTimeInterval(memoryWindow + 1)
        check(starved.health("b", now: recovered) == .healthy, "short-budget timeouts never extend the window")
        check(VortxProviderLegPolicy.budgetMs(.stream, health: starved.health("b", now: recovered)) == full)
        // A 5xx answered inside the short budget is a fresh failure and does extend it.
        var refreshed = memory
        refreshed.record(.failed(addonId: "b", failure: .init(code: "http", status: 503)), budgetMs: 8_000,
            now: now.addingTimeInterval(300))
        check(refreshed.health("b", now: recovered) == .failing)
        memory.record(.init(addonId: "b", status: .ready, content: .object(["streams": .array([])]), error: nil),
            budgetMs: 8_000, now: now)
        check(!memory.isDegraded("b", now: now))

        let registry = (0..<12).map { VortxResourceAddon(id: "source\($0)", transportUrl: "https://source\($0).fixture/manifest.json",
            manifest: .object(["resources": .array([.string("meta"), .string("stream")])])) }
        let healthyFirst = [0, 2, 3, 4, 5, 6, 7, 8]
        let held = healthyFirst.map { "second:1:1/stream/source\($0)" }
        let thirdWave = (0..<8).map { "third:1:1/stream/source\($0)" }
        let transport = DetailFanoutTransport(held: held + thirdWave,
            timeouts: ["first:1:1/stream/source1", "second:1:1/stream/source9"],
            serverErrors: ["first:1:1/stream/source9"])
        let session = try VortxNativeSession(scope: .init(account: "leg-scheduling", ownerProfileID: "owner"), ownerName: "Owner",
            abi: SessionABI(), store: SessionStore(), transport: transport, allowNewAccount: true)
        func load(_ id: String) async throws -> VortxJSON {
            try await session.loadMeta(request: .init(resource: .meta, type: "series", id: id),
                stream: .init(resource: .stream, type: "series", id: id + ":1:1"), addons: registry, expectedProfileID: "owner")
        }
        let first = try await load("first")
        check(first["streams"]?.array?[1]["content"]?["type"] == .string("Err"))
        check(first["streams"]?.array?[9]["content"]?["type"] == .string("Err"))
        check(transport.maximumStreamActive <= 8 && transport.maximumActive <= 10)
        // source1 timed out and source9 answered 522, so the next title queries both after every healthy peer.
        let second = Task { try await load("second") }
        try await eventually { transport.started.filter { $0.hasPrefix("second:1:1/stream/") }.count == 8 }
        let wave = transport.started.filter { $0.hasPrefix("second:1:1/stream/") }
        check(Set(wave) == Set(held), "the first stream wave admits eight healthy providers")
        check(!transport.started.contains("second:1:1/stream/source1"))
        check(!transport.started.contains("second:1:1/stream/source9"))
        check(transport.maximumStreamActive == 8 && transport.maximumActive <= 10)
        check(transport.budget(of: "second:1:1/stream/source0") == 40_000)
        // Let one slot drain the queue. Releasing all eight at once tests the OS's
        // ordering of concurrent worker starts, which need not match admission order.
        transport.release(held[0])
        try await eventually { transport.started.contains("second:1:1/stream/source9") }
        for key in held.dropFirst() { transport.release(key) }
        let rows = try await second.value["streams"]?.array ?? []
        let order = transport.started.filter { $0.hasPrefix("second:1:1/stream/") }
        check(Array(order.suffix(2)) == ["second:1:1/stream/source1", "second:1:1/stream/source9"],
              "degraded providers are admitted last, in install order")
        check(transport.budget(of: "second:1:1/stream/source1") == 40_000, "a provider that only timed out keeps its full budget")
        check(transport.budget(of: "second:1:1/stream/source9") == 8_000, "a provider that answered 522 gets the short budget")
        check(rows.count == 12 && rows.enumerated().allSatisfy { $0.element["request"]?["base"] == .string(registry[$0.offset].transportUrl) })
        check(rows[1]["content"]?["type"] == .string("Ready"), "a deprioritized provider still merges its late rows")
        // source1 succeeded, so the third title schedules it in install order. source9 timed out on its short
        // budget, which recorded nothing: it stays failing from its original 522 and is not marked slow anew.
        let third = Task { try await load("third") }
        try await eventually { Set(thirdWave).isSubset(of: transport.started) }
        transport.release(thirdWave[0])
        try await eventually { transport.started.contains("third:1:1/stream/source9") }
        for key in thirdWave.dropFirst() { transport.release(key) }
        _ = try await third.value
        check(transport.budget(of: "third:1:1/stream/source1") == 40_000)
        check(transport.budget(of: "third:1:1/stream/source9") == 8_000)
        check(transport.started.filter { $0.hasPrefix("third:1:1/stream/") }.last == "third:1:1/stream/source9")
        await session.close()
        print("Native provider leg scheduling: stream window 8 under a 10-leg cap, degraded providers admitted last, 522 on a short budget, timeouts on the full budget, short-budget timeouts never extend the window, install order kept")
    }
    static func detailFanoutTests() async throws {
        try await detailProfileReadTests()
        let registry = (0..<22).map { VortxResourceAddon(id: "source\($0)", transportUrl: "https://source\($0).fixture/manifest.json",
            manifest: .object(["resources": .array([.string("meta"), .string("stream")])])) }
        let blocked = (0..<8).map { "title:1:1/stream/source\($0)" }
        let blockedMeta = (0..<4).map { "title/meta/source\($0)" }
        let transport = DetailFanoutTransport(held: blocked + blockedMeta)
        let session = try VortxNativeSession(scope: .init(account: "detail-fanout", ownerProfileID: "owner"), ownerName: "Owner",
            abi: SessionABI(), store: SessionStore(), transport: transport, allowNewAccount: true)
        let facade = try await VortxNativeCoreFacade.create(session: session, registry: registry, changed: { _ in })
        func load(_ target: VortxNativeCoreFacade, _ id: String) throws {
            let meta = try VortxResourceProjection.path(.init(resource: .meta, type: "series", id: id))
            let stream = try VortxResourceProjection.path(.init(resource: .stream, type: "series", id: id + ":1:1"))
            let action: VortxJSON = .object(["action": .string("Load"), "args": .object(["model": .string("MetaDetails"),
                "args": .object(["metaPath": meta, "streamPath": stream])])])
            check(target.dispatch(data: try JSONEncoder().encode(action), field: "meta_details"))
        }
        func state(_ target: VortxNativeCoreFacade) -> VortxJSON? {
            target.stateData("meta_details").flatMap { try? JSONDecoder().decode(VortxJSON.self, from: $0) }
        }
        do {
            let stationTransport = DetailFanoutTransport(held: [])
            let scoped = try VortxNativeSession(scope: .init(account: "station-choice", ownerProfileID: "owner"),
                ownerName: "Owner", abi: SessionABI(), store: SessionStore(), transport: stationTransport, allowNewAccount: true)
            let station = try await VortxNativeCoreFacade.create(session: scoped, registry: Array(registry.prefix(2)), changed: { _ in })
            func provider(_ n: Int) -> VortxJSON {
                .string(SHA256.hash(data: Data(registry[n].transportUrl.utf8)).map { String(format: "%02x", $0) }.joined())
            }
            func open(_ provider: VortxJSON?, type: String = "tv", streamID: String = "station") throws -> Bool {
                var paths: [String: VortxJSON] = [
                    "metaPath": try VortxResourceProjection.path(.init(resource: .meta, type: type, id: "station")),
                    "streamPath": try VortxResourceProjection.path(.init(resource: .stream, type: type, id: streamID))
                ]
                paths["liveProvider"] = provider
                let action: VortxJSON = .object(["action": .string("Load"), "args": .object(["model": .string("MetaDetails"),
                    "args": .object(paths)])])
                return try station.dispatch(data: JSONEncoder().encode(action), field: "meta_details")
            }
            check(try open(provider(1)))
            await station.settled()
            check(Set(stationTransport.started) == ["station/meta/source1", "station/stream/source1"],
                "a Live choice must bind both request legs to the selected provider")
            check(state(station)?["selected"]?["liveProvider"] == provider(1))
            check(state(station)?["metaItems"]?.array?.count == 1 && state(station)?["streams"]?.array?.count == 1)
            check(try !open(provider(2)) && !open(.bool(true)) && !open(provider(0), type: "movie")
                && !open(provider(0), streamID: "another"), "an unknown or mismatched choice cannot become an open search")
            await station.settled()
            check(stationTransport.started.count == 2)
            check(try open(provider(0)))
            await station.settled()
            check(state(station)?["selected"]?["liveProvider"] == provider(0))
            check(state(station)?["metaItems"]?.array?.first?["request"]?["base"] == .string(registry[0].transportUrl))
            check(try open(provider(0), type: "Linear"), "linear station aliases keep their original resource type")
            await station.settled()
            check(state(station)?["selected"]?["metaPath"]?["type"] == .string("Linear"))
            check(try open(nil))
            await station.settled()
            check(state(station)?["selected"]?["liveProvider"] == nil && state(station)?["streams"]?.array?.count == 2)
            await station.shutdown()
            print("Live detail choice: exact metadata and stream legs, invalid choices denied, unqualified search preserved")
        }
        try load(facade, "title")
        try await eventually { transport.started.count == 10 && transport.started.filter { $0.contains("/stream/") }.count == 8 }
        check(transport.maximumActive == 10 && transport.started.count == 10)
        let initialBudgets = transport.requestBudgets
        check(initialBudgets.filter { $0.resource == .meta }.count == 2)
        check(initialBudgets.filter { $0.resource == .stream }.count == 8)
        check(initialBudgets.allSatisfy { $0.milliseconds == ($0.resource == .stream ? 40_000 : 20_000) })
        check(!transport.started.contains("title:1:1/stream/source8"))
        check(state(facade)?["streams"]?.array?.count == 22)
        // Profile/sync admission needs only native FIFO settlement, never these held resources.
        let nativeSettled = MutationCounter()
        let settlement = Task { await facade.settleNativeMutations(); nativeSettled.increment() }
        try await eventually { nativeSettled.value == 1 }
        await settlement.value
        check(state(facade)?["streams"]?.array?.first?["content"]?["type"] == .string("Loading"))
        transport.release(blocked[2])
        try await eventually { state(facade)?["streams"]?.array?[2]["content"]?["type"] == .string("Ready") }
        check(state(facade)?["streams"]?.array?[0]["content"]?["type"] == .string("Loading"))
        try await eventually { transport.started.contains("title:1:1/stream/source8") }
        check(!transport.started.contains("title/meta/source2")) // slow metadata cannot occupy stream slots
        check(transport.requestBudgets.allSatisfy {
            $0.milliseconds == ($0.resource == .stream ? 40_000 : 20_000)
        }) // the ninth stream receives its own full 40-second budget after queue admission
        for index in [0, 1, 3, 4, 5, 6, 7] { transport.release(blocked[index]) }
        try await eventually { transport.started.filter { $0.contains("/stream/") }.count == 22 }
        check(state(facade)?["metaItems"]?.array?[0]["content"]?["type"] == .string("Loading"))
        for key in blockedMeta { transport.release(key) }
        await facade.settled()
        let result = state(facade)!, rows = result["streams"]!.array!
        check(transport.started.count == 44 && transport.maximumActive == 10)
        check(transport.maximumMetaActive == 2 && transport.maximumStreamActive == 8)
        check(transport.requestBodyLimits.allSatisfy { $0 == 8_388_608 })
        check(transport.requestTotalLimits.allSatisfy { $0 == 33_554_432 })
        check(rows.count == 22 && result["metaItems"]?.array?.count == 22)
        check(rows.enumerated().allSatisfy { $0.element["request"]?["base"] == .string(registry[$0.offset].transportUrl) })
        check(rows[6]["content"]?["type"] == .string("Err") && rows[7]["content"]?["type"] == .string("Err"))
        check(rows[8]["content"]?["type"] == .string("Ready") && rows[8]["content"]?["content"] == .array([]))
        check(rows[21]["content"]?["type"] == .string("Ready")) // tail sources never silently cut off
        check(!rows.contains { $0["content"]?["type"] == .string("Loading") })
        await facade.shutdown()

        for unload in [false, true] {
            let held = DetailFanoutTransport(held: ["old/meta/source0", "old:1:1/stream/source0"])
            let scoped = try VortxNativeSession(scope: .init(account: "details-latest-\(unload)", ownerProfileID: "owner"),
                ownerName: "Owner", abi: SessionABI(), store: SessionStore(), transport: held, allowNewAccount: true)
            let target = try await VortxNativeCoreFacade.create(session: scoped, registry: [registry[0]], changed: { _ in })
            try load(target, "old"); try await eventually { held.started.count == 2 }
            let previous = Task { await target.settled() }; await Task.yield()
            if unload { check(target.dispatch(data: Data(#"{"action":"Unload"}"#.utf8), field: "meta_details")) }
            else { try load(target, "new"); try await eventually { state(target)?["streams"]?.array?.first?["content"]?["type"] == .string("Ready") } }
            held.release("old/meta/source0"); held.release("old:1:1/stream/source0")
            await previous.value; await target.settled()
            check(state(target)?["selected"] == (unload ? .null : .object([
                "metaPath": try VortxResourceProjection.path(.init(resource: .meta, type: "series", id: "new")),
                "streamPath": try VortxResourceProjection.path(.init(resource: .stream, type: "series", id: "new:1:1"))])))
            await target.shutdown()
        }
        // Identical A paths are not identical ownership: late first-A output must not
        // overwrite the second A after A -> B -> A, even when transport ignores cancel.
        let abaTransport = DetailFanoutTransport(held: ["A/meta/source0", "A:1:1/stream/source0"], holdFirstOnly: true)
        let abaSession = try VortxNativeSession(scope: .init(account: "details-aba", ownerProfileID: "owner"),
            ownerName: "Owner", abi: SessionABI(), store: SessionStore(), transport: abaTransport, allowNewAccount: true)
        let notifications = MutationCounter()
        let aba = try await VortxNativeCoreFacade.create(session: abaSession, registry: [registry[0]], changed: { fields in
            if fields.contains("meta_details") { notifications.increment() }
        })
        try load(aba, "A"); try await eventually { abaTransport.started.count == 2 }
        check(notifications.value == 1) // facade initial and session initial are one value
        let firstA = Task { await aba.settled() }; await Task.yield()
        try load(aba, "B"); await aba.settled()
        check(notifications.value == 4) // initial + two terminal legs, no duplicate final
        try load(aba, "A"); await aba.settled()
        let acceptedA = state(aba)
        check(acceptedA?["metaItems"]?.array?.first?["content"]?["content"]?["name"] == .string("Fixture 2"))
        check(acceptedA?["streams"]?.array?.first?["content"]?["content"]?.array?.first?["url"] == .string("https://fixture.invalid/video.mp4?attempt=2"))
        check(notifications.value == 7)
        abaTransport.release("A/meta/source0"); abaTransport.release("A:1:1/stream/source0")
        await firstA.value; await aba.settled()
        check(state(aba) == acceptedA && notifications.value == 7)
        await aba.shutdown()
        for boundary in ["profile", "resources", "owner", "cancel"] {
            let held = DetailFanoutTransport(held: ["old/meta/source0", "old:1:1/stream/source0"])
            let scoped = try VortxNativeSession(scope: .init(account: "details-boundary-" + boundary, ownerProfileID: "owner"),
                ownerName: "Owner", abi: SessionABI(), store: SessionStore(), transport: held, allowNewAccount: true)
            let publications = CatalogPublications()
            let operation = Task { try await scoped.loadMeta(request: .init(resource: .meta, type: "series", id: "old"),
                stream: .init(resource: .stream, type: "series", id: "old:1:1"), addons: [registry[0]],
                expectedProfileID: "owner", onUpdate: { publications.append($0) }) }
            try await eventually { held.started.count == 2 }; check(publications.count == 1)
            switch boundary {
            case "profile": _ = try await scoped.dispatch([#"{"type":"switch_profile","id":"kid"}"#], now: 1)
            case "resources": await scoped.invalidateResources()
            case "owner": scoped.revoke()
            default: operation.cancel()
            }
            held.release("old/meta/source0"); held.release("old:1:1/stream/source0")
            do { _ = try await operation.value; check(false) } catch {}
            check(publications.count == 1)
            if boundary == "profile" {
                do { _ = try await scoped.loadMeta(request: .init(resource: .meta, type: "series", id: "new"), stream: nil,
                    addons: [registry[0]], expectedProfileID: "owner"); check(false) } catch VortxNativeError.superseded {}
                check(held.started.count == 2)
                check(await scoped.screen("meta_details") == nil)
            }
            await scoped.close()
        }
        print("Native detail fanout: all22 providers, singleton stream40s/meta20s budgets, meta2/stream8 bounds,32MiB aggregate/resource, early partial/order/failure/empty rows and latest-request/owner cancellation passed")
    }
    /// A detail load and resume lookup need only the active profile. Exercise both
    /// sides of an actual profile switch so a cached pre-switch identity cannot pass.
    static func detailProfileReadTests() async throws {
        let abi = SessionABI(), transport = DetailFanoutTransport(held: [])
        let session = try VortxNativeSession(scope: .init(account: "detail-profile", ownerProfileID: "owner"),
            ownerName: "Owner", abi: abi, store: SessionStore(), transport: transport, allowNewAccount: true)
        let addon = VortxResourceAddon(id: "fixture", transportUrl: "https://fixture.invalid/manifest.json", manifest: nil)
        let request = VortxResourceRequest(resource: .meta, type: "movie", id: "example")
        let stream = VortxResourceRequest(resource: .stream, type: "movie", id: request.id)
        for owner in ["owner", "kid", "owner"] {
            if transport.started.count > 0 {
                _ = try await session.dispatch([#"{"type":"switch_profile","id":"\#(owner)"}"#], now: 1)
            }
            let reads = abi.stateReads
            let other = owner == "owner" ? "kid" : "owner"
            let before = transport.started.count
            do {
                _ = try await session.loadMeta(request: request, stream: stream, addons: [addon], expectedProfileID: other)
                preconditionFailure("A stale profile started provider work")
            } catch VortxNativeError.superseded {}
            do {
                _ = try await session.resumeSeconds(id: request.id, profileID: other)
                preconditionFailure("A stale profile read another viewer's position")
            } catch VortxNativeError.superseded {}
            check(transport.started.count == before)
            let publications = CatalogPublications()
            let result = try await session.loadMeta(request: request, stream: stream, addons: [addon],
                expectedProfileID: owner, onUpdate: { publications.append($0) })
            check(result["streams"]?.array?.first?["content"]?["type"] == .string("Ready"))
            check(try await session.resumeSeconds(id: request.id, profileID: owner) == 3.001)
            check(abi.stateReads == reads, "Detail and resume reread whole state \(abi.stateReads - reads) times")
            check(publications.count == 3, "Publish one loading frame and one frame per completed provider leg")
            let expected = ["\(request.id)/meta/fixture", "\(request.id)/stream/fixture"].sorted()
            check(transport.started.dropFirst(before).sorted() == expected,
                  "Each admitted movie attempt starts exactly one request per resource for the current profile")
        }
        await session.close()
        do {
            _ = try await session.resumeSeconds(id: request.id, profileID: "owner")
            preconditionFailure("Closed profile remained readable")
        } catch VortxNativeError.closed {}
        print("Detail and resume across profile ABA: no full-state reads, no stale dispatch, one frame per leg")
    }
    static func catalogFanoutTests() async throws {
        let ids = ["slow", "failure", "fast", "fourth", "fifth", "sixth", "unrequested"]
        let transport = CatalogFanoutTransport(held: ids.prefix(6).map { "first/" + $0 } + ["first/fast/skip1"])
        let session = try VortxNativeSession(scope: .init(account: "catalog-fanout", ownerProfileID: "owner"),
            ownerName: "Owner", abi: SessionABI(), store: SessionStore(), transport: transport, allowNewAccount: true)
        let registry = ids.map { id in VortxResourceAddon(id: "source-" + id, transportUrl: "https://\(id).fixture/manifest.json",
            manifest: .object(["catalogs": .array([.object(["id": .string(id), "type": .string("movie"),
                "extraSupported": .array(id == "fourth" ? [.string("search")] : [.string("search"), .string("skip")])])])])) }
        let facade = try await VortxNativeCoreFacade.create(session: session, registry: registry, changed: { _ in })
        func state() -> VortxJSON? { facade.stateData("search").flatMap { try? JSONDecoder().decode(VortxJSON.self, from: $0) } }
        func rows() -> [VortxJSON] { state()?["catalogs"]?.array ?? [] }
        func status(_ index: Int) -> VortxJSON? { let rows = rows(); return index < rows.count ? rows[index].array?.first?["content"]?["type"] : nil }
        func load(_ query: String) throws {
            let action: VortxJSON = .object(["action": .string("Load"), "args": .object(["model": .string("CatalogsWithExtra"),
                "args": .object(["extra": .array([.array([.string("search"), .string(query)])])])])])
            let data = try JSONEncoder().encode(action)
            check(!facade.dispatch(data: data, field: "board"), "Search must not replace the Home board")
            check(facade.dispatch(data: data, field: "search"))
        }
        func range(_ start: Int, _ end: Int) throws {
            let action: VortxJSON = .object(["action": .string("CatalogsWithExtra"), "args": .object(["action": .string("LoadRange"),
                "args": .object(["start": .integer(Int64(start)), "end": .integer(Int64(end))])])])
            check(facade.dispatch(data: try JSONEncoder().encode(action), field: "search"))
        }
        try load("first"); try range(0, 5)
        try await eventually { transport.started.count == 4 }
        check(Set(transport.started) == Set(ids.prefix(4).map { "first/" + $0 }))
        check(transport.maximumActive == 4)
        transport.release("first/fast")
        try await eventually { status(2) == .string("Ready") && transport.started.count == 5 }
        check(status(0) == .string("Loading")) // fast row publishes before the deliberately blocked first row
        let horizontalPage = Data(#"{"action":"CatalogsWithExtra","args":{"action":"LoadNextPage","args":2}}"#.utf8)
        check(!facade.dispatch(data: horizontalPage, field: "search"))
        check(facade.lastFailure == "catalog_range_loading" && !transport.wasCancelled("first/slow"))
        check(facade.dispatchCatalogPage(field: "search", index: 2) == .busy)
        check(rows().count == ids.count && rows()[6].array?.first?["content"] == .null)
        transport.release("first/failure")
        try await eventually { status(1) == .string("Err") && transport.started.count == 6 }
        check(status(2) == .string("Ready")) // one thrown request cannot discard another catalog
        for id in ids[3...5] { transport.release("first/" + id) }
        try await eventually { status(5) == .string("Ready") }
        check(status(0) == .string("Loading") && transport.maximumActive == 4)
        transport.release("first/slow"); await facade.settled()
        check(rows().enumerated().allSatisfy { index, row in row.array?.first?["request"]?["path"]?["id"] == .string(ids[index]) })
        check(state()?["selected"]?["extra"] == .array([.array([.string("search"), .string("first")])]))
        try range(0, 5); await facade.settled(); check(transport.started.count == 6) // settled rows are reused
        check(facade.dispatchCatalogPage(field: "search", index: 3) == .exhausted) // no skip support: no global latch
        check(transport.started.count == 6)
        check(facade.dispatchCatalogPage(field: "search", index: 2) == .started(itemCount: 1, pageCount: 1))
        try await eventually { transport.started.contains("first/fast/skip1") }
        check(rows()[2].array?.count == 2 && rows()[2].array?.last?["content"]?["type"] == .string("Loading"))
        transport.release("first/fast/skip1")
        await facade.settled()
        check(rows()[2].array?.count == 2 && status(0) == .string("Ready"))
        check(!rows().contains { $0.array?.contains { $0["content"]?["type"] == .string("Loading") } == true })
        try range(6, 6); await facade.settled(); check(transport.started.count == 8 && status(6) == .string("Ready"))
        check(facade.dispatchCatalogPage(field: "search", index: 4) == .started(itemCount: 1, pageCount: 1))
        await facade.settled()
        check(rows()[4].array?.count == 2 && rows()[4].array?.last?["content"]?["type"] == .string("Err"))
        check(rows().count == ids.count && rows()[2].array?.count == 2 && status(0) == .string("Ready"))
        // A failed second page is retryable at the same offset, even if that provider fails again.
        check(facade.dispatchCatalogPage(field: "search", index: 4) == .started(itemCount: 1, pageCount: 1))
        await facade.settled()
        check(transport.started.filter { $0 == "first/fifth/skip1" }.count == 2)
        check(rows()[4].array?.count == 2 && rows()[4].array?.last?["content"]?["type"] == .string("Err"))
        check(facade.dispatchCatalogPage(field: "search", index: 5) == .started(itemCount: 1, pageCount: 1))
        await facade.settled()
        check(rows()[5].array?.last?["content"]?["type"] == .string("Ready"))
        check(rows()[4].array?.last?["content"]?["type"] == .string("Err")) // peer paging retains failure receipt
        try load("range"); try range(2, 2); await facade.settled()
        check(transport.started.filter { $0.hasPrefix("range/") } == ["range/fast"])
        check(status(2) == .string("Ready") && rows()[0].array?.first?["content"] == .null)

        // Loading or paging Home while Search is still visible must leave its settled rows intact.
        let settledSearch = state()
        let home = Data(#"{"action":"Load","args":{"model":"CatalogsWithExtra","args":{"extra":[]}}}"#.utf8)
        check(!facade.dispatch(data: home, field: "search"))
        check(facade.dispatch(data: home, field: "board"))
        let homeRange = Data(#"{"action":"CatalogsWithExtra","args":{"action":"LoadRange","args":{"start":2,"end":2}}}"#.utf8)
        check(facade.dispatch(data: homeRange, field: "board"))
        await facade.settled()
        check(transport.started.last == "/fast" && state() == settledSearch)
        check(facade.dispatchCatalogPage(field: "board", index: 2) == .started(itemCount: 1, pageCount: 1))
        await facade.settled()
        check(transport.started.last == "/fast/skip1" && state() == settledSearch)
        await facade.shutdown()

        // The old provider ignores cancellation. Facade generation ownership must still protect a
        // replacement query and Unload, even after its callback is already running on a worker.
        for unload in [false, true] {
            let blocked = CatalogFanoutTransport(held: ["old/slow"])
            let scoped = try VortxNativeSession(scope: .init(account: "latest-query-\(unload)", ownerProfileID: "owner"),
                ownerName: "Owner", abi: SessionABI(), store: SessionStore(), transport: blocked, allowNewAccount: true)
            let bridge = try await VortxNativeCoreFacade.create(session: scoped, registry: [registry[0]], changed: { _ in })
            func dispatch(_ raw: String) { check(bridge.dispatch(data: Data(raw.utf8), field: "search")) }
            dispatch(#"{"action":"Load","args":{"model":"CatalogsWithExtra","args":{"extra":[["search","old"]]}}}"#)
            dispatch(#"{"action":"CatalogsWithExtra","args":{"action":"LoadRange","args":{"start":0,"end":0}}}"#)
            try await eventually { blocked.started.count == 1 }
            let oldCompletion = Task { await bridge.settled() }
            // Allow settled() to capture the currently admitted task before replacement.
            await Task.yield()
            if unload { dispatch(#"{"action":"Unload"}"#) }
            else {
                dispatch(#"{"action":"Load","args":{"model":"CatalogsWithExtra","args":{"extra":[["search","new"]]}}}"#)
                dispatch(#"{"action":"CatalogsWithExtra","args":{"action":"LoadRange","args":{"start":0,"end":0}}}"#)
                try await eventually { blocked.started.contains("new/slow") }
            }
            blocked.release("old/slow"); await oldCompletion.value; await bridge.settled()
            let latest = try JSONDecoder().decode(VortxJSON.self, from: bridge.stateData("search")!)
            check(blocked.wasCancelled("old/slow"))
            if unload { check(latest["selected"] == .null && latest["catalogs"] == .array([])) }
            else { check(latest["catalogs"]?.array?.first?.array?.first?["content"]?["content"]?.array?.first?["id"] == .string("new/slow")) }
            await bridge.shutdown()
        }
        // Actor epoch, profile change, synchronous owner revocation and explicit task cancellation
        // independently fence the batch, including when the transport eventually returns success.
        for boundary in ["profile", "resources", "owner", "cancel"] {
            let blocked = CatalogFanoutTransport(held: ["old/slow"]), publications = CatalogPublications()
            let scoped = try VortxNativeSession(scope: .init(account: "batch-\(boundary)", ownerProfileID: "owner"),
                ownerName: "Owner", abi: SessionABI(), store: SessionStore(), transport: blocked, allowNewAccount: true)
            let operation = Task { try await scoped.loadCatalogs(.search,
                catalogs: [(registry[0], .init(resource: .catalog, type: "movie", id: "slow", extra: [["search", "old"]]))],
                selection: .object(["extra": .array([.array([.string("search"), .string("old")])])]), range: 0...0,
                previous: nil, expectedProfileID: "owner", onUpdate: { publications.append($0) }) }
            try await eventually { blocked.started.count == 1 }
            check(publications.count == 1)
            switch boundary {
            case "profile": _ = try await scoped.dispatch([#"{"type":"switch_profile","id":"kid"}"#], now: 1)
            case "resources": await scoped.invalidateResources()
            case "owner": scoped.revoke()
            default: operation.cancel()
            }
            blocked.release("old/slow")
            do { _ = try await operation.value; check(false) } catch {}
            check(publications.count == 1)
            if boundary == "profile" {
                do {
                    _ = try await scoped.loadCatalogs(.search, catalogs: [(registry[0], .init(resource: .catalog, type: "movie", id: "slow"))],
                        selection: .object([:]), range: 0...0, previous: nil, expectedProfileID: "owner", onUpdate: { publications.append($0) })
                    check(false)
                } catch VortxNativeError.superseded {}
                check(blocked.started.count == 1 && publications.count == 1)
                check(await scoped.screen("search") == nil) // stale admission cannot replace the new owner's screen
            }
            await scoped.close()
        }
        print("Native catalog fanout: incremental rows, four-request bound, partial errors, inclusive range/order, latest-query cancellation and owner/profile fences passed")
    }
    static func watchlistAdmissionTests() async throws {
        let profile = UUID(uuidString: "00000000-0000-0000-0000-00000000A11C")!
        let scope = VortxAccountScope(account: "watchlist-busy", ownerProfileID: profile.uuidString)
        let store = SessionStore()
        let session = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: SessionABI(),
            store: store, transport: SessionTransport(), allowNewAccount: true)
        let hostChanges = HostChangeReceiptBox()
        let facade = try await VortxNativeCoreFacade.create(session: session, registry: [], sourceEvent: { event in
            if case .hostCarrierChanged(let receipt) = event.kind { hostChanges.append(receipt) }
        }, changed: { _ in })
        let binding = facade.watchlistBinding!
        let sourceRegistry = facade.captureEpisodeSourceRegistry()!
        let capturedInventory = try JSONDecoder().decode(VortxJSON.self, from: sourceRegistry.data)
        check(sourceRegistry.isCurrent() && capturedInventory == .array([]))
        let entry = VortxNativeWatchlist.Entry(id: "tt-busy", type: "movie", name: "Queued title", poster: nil, addedAt: 123)
        store.blockNextWrite()
        let pending = Task { try await facade.mutateProfiles([], hostEdits: [.init(profileID: profile.uuidString, fields: ["avatar": .string("moon")])],
            expectedProfileID: profile.uuidString, expectedAccountGeneration: binding.accountGeneration) }
        await withCheckedContinuation { done in DispatchQueue.global().async { precondition(store.entered.wait(timeout: .now() + 5) == .success); done.resume() } }
        check(facade.registryBinding == nil && facade.watchlistBinding == binding)
        check(sourceRegistry.isCurrent() && facade.captureEpisodeSourceRegistry()?.isCurrent() == true)
        let add = Task { try await facade.setWatchlist(entry, present: true, expected: binding) }
        store.release.signal(); try await pending.value
        check(try await add.value)
        await facade.settled()
        try await eventually { !hostChanges.values.isEmpty }
        let firstHostChange = hostChanges.values.last!
        check(firstHostChange.sourceID == facade.sourceID && facade.acceptsHostChange(firstHostChange),
              "actual acknowledged host-carrier event admits a data-free receipt")
        let hostEventCountBeforeSeed = hostChanges.values.count
        _ = facade.captureHostChange(fields: ["native_host_preferences"])
        check(hostChanges.values.count == hostEventCountBeforeSeed,
              "HOST read seed does not publish an additional changed-carrier event")
        check(facade.watchlistBinding == binding)
        check(try VortxNativeWatchlist.entries(host: facade.profileSnapshot()!.host, profileID: profile) == [entry])
        // Another busy host edit does not invalidate a durable add receipt or its owner's target.
        store.blockNextWrite()
        let later = Task { try await facade.mutateProfiles([], hostEdits: [.init(profileID: profile.uuidString, fields: ["avatar": .string("sun")])],
            expectedProfileID: profile.uuidString, expectedAccountGeneration: binding.accountGeneration) }
        await withCheckedContinuation { done in DispatchQueue.global().async { precondition(store.entered.wait(timeout: .now() + 5) == .success); done.resume() } }
        check(facade.registryBinding == nil && facade.watchlistBinding == binding)
        let remove = Task { try await facade.setWatchlist(entry, present: false, expected: binding) }
        store.release.signal(); try await later.value
        check(try await !remove.value)
        await facade.settled()
        try await eventually { hostChanges.values.count >= 2 }
        let secondHostChange = hostChanges.values.last!
        check(!facade.acceptsHostChange(firstHostChange) && facade.acceptsHostChange(secondHostChange),
              "newer acknowledged host event retires prior data-free receipt")
        check(try VortxNativeWatchlist.entries(host: facade.profileSnapshot()!.host, profileID: profile).isEmpty)
        check(sourceRegistry.isCurrent()) // unrelated busy/acknowledged host and watchlist writes do not retire resource authority
        try await facade.rebindRegistry([], expected: facade.registryBinding!)
        check(!sourceRegistry.isCurrent()) // even same descriptors cannot revive an earlier registry receipt
        let beforeABA = facade.captureEpisodeSourceRegistry()!
        func switchTo(_ id: String) throws {
            let action: VortxJSON = .object(["action": .string("Vortx"), "args": .object(["type": .string("switch_profile"), "id": .string(id)])])
            check(facade.dispatch(data: try JSONEncoder().encode(action), field: "native_state"))
        }
        try switchTo("kid"); await facade.settled(); try switchTo(profile.uuidString); await facade.settled()
        check(facade.watchlistBinding != binding && facade.watchlistBinding?.accountGeneration == binding.accountGeneration)
        check(!beforeABA.isCurrent())
        do { _ = try await facade.setWatchlist(entry, present: true, expected: binding); check(false) } catch VortxNativeError.superseded {}
        let rebound = facade.watchlistBinding!
        let beforeRebind = facade.captureEpisodeSourceRegistry()!
        var remote = try facade.profileSnapshot()!.state["nativeSync"]!.decode([String: VortxJSON].self)
        remote["accountSlots"] = .object([profile.uuidString: .object(["activeBinding": .object(["revision": .integer(1)])])])
        _ = try await facade.mergeSyncDocument(.object(remote))
        check(facade.watchlistBinding?.accountGeneration != rebound.accountGeneration)
        check(!beforeRebind.isCurrent())
        do { _ = try await facade.setWatchlist(entry, present: true, expected: rebound); check(false) } catch VortxNativeError.superseded {}
        let beforeClose = facade.watchlistBinding!
        let sourceBeforeClose = facade.captureEpisodeSourceRegistry()!
        await facade.shutdown()
        check(!sourceBeforeClose.isCurrent() && facade.captureEpisodeSourceRegistry() == nil)
        do { _ = try await facade.setWatchlist(entry, present: true, expected: beforeClose); check(false) } catch VortxNativeError.superseded {}
        let cold = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: SessionABI(), store: store, transport: SessionTransport())
        check(try VortxNativeWatchlist.entries(host: await cold.hostPreferencesDocument(), profileID: profile).isEmpty)
        await cold.close()
        print("Native watchlist: busy host FIFO add/remove, acknowledged membership, stable busy target, profile ABA/account rebind/logout rejection and cold readback passed")
    }
    static func checkpointRecoveryTests() async throws {
        let nested = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "private-data"])
        let failure = NSError(domain: NSCocoaErrorDomain, code: 512,
            userInfo: [NSFilePathErrorKey: "/private/account-checkpoint", NSUnderlyingErrorKey: nested])
        check(VortxCheckpointDiagnostics.summary(stage: .installedReadback, error: failure)
            == "stage=installed_readback domain=cocoa code=512 underlying_domain=posix code=5")
        check(VortxCheckpointDiagnostics.summary(stage: .stageWrite,
            error: NSError(domain: "private-account-domain", code: 17)) == "stage=stage_write domain=other code=17")
        for operation in ["library", "watched"] {
            for afterInstall in [false, true] {
                let scope = VortxAccountScope(account: "checkpoint-\(operation)-\(afterInstall)", ownerProfileID: "owner")
                let store = SessionStore(), accepted = MutationCounter()
                let session = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: SessionABI(), store: store,
                    transport: DetailFanoutTransport(held: []), allowNewAccount: true)
                let registry = [VortxResourceAddon(id: "source0", transportUrl: "https://fixture.invalid/manifest.json",
                    manifest: .object(["resources": .array([.string("meta")])]))]
                let facade = try await VortxNativeCoreFacade.create(session: session, registry: registry,
                    mutationAccepted: { accepted.increment() }, changed: { _ in })
                let metaPath = try VortxResourceProjection.path(.init(resource: .meta, type: "series", id: "title"))
                let load: VortxJSON = .object(["action": .string("Load"), "args": .object(["model": .string("MetaDetails"),
                    "args": .object(["metaPath": metaPath])])])
                check(facade.dispatch(data: try JSONEncoder().encode(load), field: "meta_details"))
                await facade.settled()
                let epoch = facade.accountGeneration
                @Sendable func mutate(_ present: Bool) async throws {
                    if operation == "library" {
                        try await facade.setLibraryMembership(id: "title", type: "series", name: "Fixture", poster: nil,
                            present: present, profileID: "owner", expectedAccountGeneration: epoch)
                    } else {
                        try await facade.setWatchedVideosAcknowledged(metaID: "title", videoIDs: ["title:1:1"], name: "Fixture",
                            type: "series", poster: nil, watched: present, profileID: "owner", expectedAccountGeneration: epoch)
                    }
                }
                // Compare decoded values, never encoder bytes: JSONEncoder does not keep key order stable
                // across encodes of the same value, so equal states could serialize differently.
                func nativeState() -> VortxJSON? {
                    facade.stateData("native_state").flatMap { try? JSONDecoder().decode(VortxJSON.self, from: $0) }
                }
                let original = nativeState()!
                store.blockNextWrite()
                let completion = MutationCounter()
                let mutation = Task { try await mutate(true); completion.increment() }
                await withCheckedContinuation { done in DispatchQueue.global().async {
                    precondition(store.entered.wait(timeout: .now() + 5) == .success); done.resume()
                } }
                check(completion.value == 0 && accepted.value == 0 && nativeState() == original)
                let settled = MutationCounter()
                let settlement = Task { await facade.settleNativeMutations(); settled.increment() }
                await Task.yield()
                check(settled.value == 0)
                store.release.signal(); try await mutation.value; await settlement.value
                check(completion.value == 1 && accepted.value == 1 && settled.value == 1)
                let acknowledged = nativeState()!
                let checkpointBefore = try store.read(scope: scope)!
                let resumeReader = facade.watchlistBinding!
                check(facade.cachedResumeSeconds(id: "opaque-video", expected: resumeReader) == 120.001)
                store.failWrites(afterInstall: afterInstall)
                do { try await mutate(false); check(false) } catch VortxNativeError.checkpointUncertain {}
                check(!facade.isAvailable && facade.requiresCheckpointReopen)
                check(nativeState() == acknowledged && facade.profileSnapshot() != nil)
                check(facade.cachedResumeSeconds(id: "opaque-video", expected: resumeReader) == nil)
                check(facade.episodePosition(id: "unsaved-series", type: "series", expected: resumeReader) == nil)
                do {
                    _ = try await facade.resumeSeconds(id: "opaque-video", expected: resumeReader)
                    check(false)
                } catch VortxNativeError.checkpointUncertain {}
                check(accepted.value == 1)
                let authoritative = try store.read(scope: scope)!
                check((authoritative != checkpointBefore) == afterInstall)
                store.recover()
                do { try await mutate(true); check(false) } catch VortxNativeError.checkpointUncertain {}
                check(try store.read(scope: scope) == authoritative && !facade.isAvailable)
                await facade.shutdown()
                let reopened = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: SessionABI(), store: store,
                    transport: SessionTransport())
                check(try await reopened.stateJSON() == authoritative)
                await reopened.close()
            }
        }
        print("Checkpoint recovery: Library/Watched ACK gates, FIFO settlement, failure before/after install, readable uncertified state, authoritative reopen and redacted diagnostics passed")
    }
    static func hydrationPreservationTests() throws {
        let scope = VortxAccountScope(account: "synthetic-hydration", ownerProfileID: "owner")
        let context: VortxJSON = .object(["name": .string("Retained"), "durationMs": .integer(123456)])
        let original: [String: VortxJSON] = [
            "roster": .object(["profiles": .object(["owner": .object(["id": .string("owner"), "owner": .bool(true)])])]),
            "activeProfileId": .string("owner"),
            "libraries": .object(["owner": .object(["watchContexts": .object(["retained": context])])]),
            "nativeSync": .object(["schemaVersion": .integer(5), "scope": .string(scope.account), "ownerProfileId": .string("owner")])]
        func raw(_ value: VortxJSON) throws -> String { String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }
        let before = try raw(.object(original))
        try scope.validateHydration(from: before, to: before)
        var addition = original
        addition["libraries"] = .object(["owner": .object(["watchContexts": .object(["retained": context, "derived": context])])])
        try scope.validateHydration(from: before, to: raw(.object(addition)))
        var failures: [VortxJSON] = []
        for contexts: VortxJSON in [.object([:]), .object(["retained": .object(["name": .string("Changed"), "durationMs": .integer(123456)])]),
                                    .object(["retained": .object(["name": .string("Retained"), "durationMs": .integer(1)])]), .null] {
            var changed = original; changed["libraries"] = .object(["owner": .object(["watchContexts": contexts])]); failures.append(.object(changed))
        }
        var missing = original; missing["libraries"] = .object(["owner": .object([:])]); failures.append(.object(missing))
        var changedAuthority = addition
        changedAuthority["nativeSync"] = .object(["schemaVersion": .integer(4), "scope": .string(scope.account), "ownerProfileId": .string("owner")])
        failures.append(.object(changedAuthority))
        for value in failures {
            do { try scope.validateHydration(from: before, to: raw(value)); check(false) }
            catch VortxNativeError.invalidSnapshot {}
        }
        print("Hydration preservation: derived additions accepted; deletion, name/duration changes, null/missing contexts and changed native authority rejected")
    }
    static func editionResponseTests() async throws {
        let scope = VortxAccountScope(account: "edition-check", ownerProfileID: "owner")
        let session = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: SessionABI(), store: SessionStore(),
                                             transport: SessionTransport(), allowNewAccount: true)
        let facade = try await VortxNativeCoreFacade.create(session: session, registry: [], changed: { _ in })
        let resumeReader = facade.watchlistBinding!
        let edition = VortxNativeSession.ServerEdition(digest: String(repeating: "a", count: 64),
            offset: 20001, duration: 100000, updated: 1700000000)
        check(try await facade.resumeSeconds(id: "movie", expected: resumeReader,
            edition: edition) == 20.001)
        check(try await facade.resumeSeconds(id: "cleared", expected: resumeReader, edition: edition) == 0)
        for id in ["stale", "malformed", "floating", "unsupported", "invalid-zero"] {
            let offset = try? await facade.resumeSeconds(id: id, expected: resumeReader,
                edition: edition)
            check(offset == nil)
        }
        await facade.shutdown()
        print("PASS edition response distinguishes exact position and confirmed zero from malformed or unavailable replies")
    }

#if canImport(VortxEngine) && VORTX_ENGINE_STATE_BRIDGE
    static func liveEditionResumeTests() async throws {
        let profile = "10000000-0000-0000-0000-000000000124"
        let scope = VortxAccountScope(account: "synthetic-edition", ownerProfileID: profile)
        let store = SessionStore()
        let initial = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: VortxCABI(), store: store,
                                             transport: SessionTransport(), allowNewAccount: true)
        let facade = try await VortxNativeCoreFacade.create(session: initial, registry: [], changed: { _ in })
        let writes = MutationCounter()
        let progress = VortxNativeCoreFacade.EditionProgress(id: "tt123456") { before, after in
            check(before == nil || before == .null)
            check(after?["offsetMs"] == .integer(20001) && after?["durationMs"] == .integer(100000))
            check((after?["updatedAt"]?.projectedUInt64 ?? 0) > 0)
            writes.increment()
        }
        let action: VortxJSON = .object(["type": .string("report_progress"), "metaId": .string("tt123456"),
            "name": .string("Fixture"), "positionMs": .integer(20001), "durationMs": .integer(100000),
            "metadata": .object(["type": .string("movie")])])
        check(facade.dispatchForProfile(action, profileID: profile, expectedAccountGeneration: facade.accountGeneration,
                                        edition: progress))
        await facade.settleNativeMutations()
        check(writes.value == 1)
        let point = try await initial.playbackProjection()["resumeById"]?["tt123456"]
        let stamp = try point!["updatedAt"]!.decode(UInt64.self)
        await facade.shutdown()
        let reopened = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: VortxCABI(), store: store,
                                              transport: SessionTransport())
        let proof = VortxNativeSession.ServerEdition(digest: String(repeating: "e", count: 64),
                                                     offset: 20001, duration: 100000, updated: stamp)
        check(try await reopened.resumeSeconds(id: "tt123456", profileID: profile, edition: proof) == 20.001)
        let stale = VortxNativeSession.ServerEdition(digest: proof.digest, offset: proof.offset, duration: proof.duration,
                                                     updated: stamp + 1)
        check(try await reopened.resumeSeconds(id: "tt123456", profileID: profile, edition: stale) == 0)
        await reopened.close()
        print("PASS native progress acknowledgement, checkpoint reopen, exact server edition and stale timestamp rejection")
    }

    static func liveHydrationPreservationTests() throws {
        let scope = VortxAccountScope(account: "synthetic-live-hydration", ownerProfileID: "10000000-0000-0000-0000-000000000123")
        let runtime = try VortxNativeRuntime(abi: VortxCABI(), ownerID: scope.ownerProfileID, ownerName: "Synthetic")
        defer { runtime.close() }
        func raw(_ value: VortxJSON) throws -> String { String(decoding: try JSONEncoder().encode(value), as: UTF8.self) }
        func dispatch(_ action: VortxJSON) throws {
            let result = try JSONDecoder().decode(VortxJSON.self, from: Data(runtime.dispatch(raw(action), now: 1000).utf8))
            check(result["ok"] == .bool(true))
        }
        try dispatch(.object(["type": .string("bind_sync_scope"), "scope": .string(scope.account)]))
        for id in ["retained", "derived"] {
            try dispatch(.object(["type": .string("report_progress"), "metaId": .string(id), "name": .string("Synthetic"),
                "positionMs": .integer(2000), "durationMs": .integer(120000), "metadata": .object(["type": .string("movie")])]))
        }
        let complete = try scope.validateSnapshot(runtime.stateJSON())
        var captured = try complete.decode([String: VortxJSON].self)
        var library = try complete["libraries"]![scope.ownerProfileID]!.decode([String: VortxJSON].self)
        var contexts = try library["watchContexts"]!.decode([String: VortxJSON].self)
        check(contexts.count == 2 && contexts.removeValue(forKey: "derived") != nil)
        library["watchContexts"] = .object(contexts)
        var libraries = try complete["libraries"]!.decode([String: VortxJSON].self)
        libraries[scope.ownerProfileID] = .object(library); captured["libraries"] = .object(libraries)
        let original = try raw(.object(captured))
        let reopened = try VortxNativeRuntime(abi: VortxCABI(), snapshot: original)
        defer { reopened.close() }
        let hydrated = try reopened.stateJSON(), restored = try scope.validateSnapshot(hydrated)
        check(captured["nativeSync"] == restored["nativeSync"])
        check(restored["libraries"]?[scope.ownerProfileID]?["watchContexts"] == complete["libraries"]?[scope.ownerProfileID]?["watchContexts"])
        check(captured["libraries"]?[scope.ownerProfileID]?["watchContexts"] != restored["libraries"]?[scope.ownerProfileID]?["watchContexts"])
        try scope.validateHydration(from: original, to: hydrated)
        check(try VortxNativeSession.authenticatedAccountSync(scope: scope, ownerName: "Synthetic", snapshot: original,
            nativeSync: nil, abi: VortxCABI()) == complete["nativeSync"])
        print("Actual packaged ABI hydration: unchanged native authority reconstitutes one derived context while preserving the retained context exactly; authenticated preparation passes")
    }
#endif
    /// Playback progress: the duplicate lane of one tick is dropped, position ticks are written at most every 30 s,
    /// every other change writes at once with the latest position, and a flush writes what was held back.
    static func progressWriteTests() async throws {
        let abi = SessionABI(), store = SessionStore()
        let scope = VortxAccountScope(account: "progress-writes", ownerProfileID: "owner")
        let session = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: abi, store: store, transport: SessionTransport(),
                                             allowNewAccount: true)
        func durable() throws -> Int? {
            try JSONDecoder().decode(VortxJSON.self, from: Data(store.read(scope: scope)!.utf8))["fixtureMutation"]?.decode(Int.self)
        }
        func progress(_ value: Int) -> String { #"{"type":"report_progress","value":"# + "\(value)}" }
        var commits = store.commits
        _ = try await session.dispatch([progress(1)], now: 1)
        check(try store.commits == commits + 1 && durable() == 1)                         // the first position writes
        commits = store.commits
        _ = try await session.dispatch([progress(2)], now: 2)
        _ = try await session.dispatch([progress(3)], now: 3)
        check(try store.commits == commits && durable() == 1)                             // later ticks stay in memory
        let live = try JSONDecoder().decode(VortxJSON.self, from: Data(try await session.stateJSON().utf8))
        check((try live["fixtureMutation"]?.decode(Int.self)) == 3)
        _ = try await session.dispatch([#"{"type":"edit","value":4}"#], now: 4)
        check(try store.commits == commits + 1 && durable() == 4)                         // any other change writes
        _ = try await session.dispatch([progress(5)], now: 5)
        check((try durable()) == 4)
        try await session.flushPendingProgress()
        check((try durable()) == 5)                                                        // a flush writes it
        _ = try await session.dispatch([progress(6)], now: 6)
        check((try durable()) == 6)                                                        // so does the next report
        _ = try await session.dispatch([progress(7)], now: 7)
        check((try durable()) == 6)
        store.failWrites()
        do { try await session.flushPendingProgress(); fatalError("failed progress flush reported success") }
        catch VortxNativeError.checkpointUncertain {}
        store.recover()
        do { _ = try await session.dispatch([progress(8)], now: 8); fatalError("uncertain checkpoint accepted progress") }
        catch VortxNativeError.checkpointUncertain {}
        await session.close()

        let laneABI = SessionABI(), laneStore = SessionStore()
        let noticeChanges = MutationCounter()
        let laneSession = try VortxNativeSession(scope: .init(account: "progress-lanes", ownerProfileID: "owner"), ownerName: "Owner",
                                                 abi: laneABI, store: laneStore, transport: SessionTransport(), allowNewAccount: true)
        let facade = try await VortxNativeCoreFacade.create(session: laneSession, registry: [], sourceEvent: { event in
            if case .progressSaveNoticeChanged = event.kind { noticeChanges.increment() }
        }, changed: { _ in })
        let editionACKs = MutationCounter()
        func report(_ meta: String, _ video: String?, _ ms: UInt64) -> Bool {
            var action: [String: VortxJSON] = ["type": .string("report_progress"), "metaId": .string(meta), "name": .string(meta),
                                               "positionMs": .unsigned(ms), "durationMs": .unsigned(3_600_000)]
            if let video { action["videoId"] = .string(video) }
            let edition = VortxNativeCoreFacade.EditionProgress(id: video ?? meta) { _, _ in editionACKs.increment() }
            return facade.dispatchForProfile(.object(action), profileID: "owner", expectedAccountGeneration: facade.accountGeneration,
                                             edition: edition)
        }
        let base = laneABI.progressDispatches
        check(report("tt1", nil, 60_000) && report("tt1", "tt1", 60_400))                  // both lanes of one movie tick
        await facade.settleNativeMutations()
        check(laneABI.progressDispatches == base + 1)
        guard let duplicateBinding = facade.watchlistBinding, let duplicateRegistry = facade.registryBinding else {
            preconditionFailure("missing acknowledged progress fixture binding")
        }
        let duplicateRead = try facade.captureNativeMutationRead(expected: duplicateBinding, registry: duplicateRegistry,
            sourceAuthority: FIFOTestSource())
        check(report("tt1", nil, 60_400)); await facade.settleNativeMutations()
        check(laneABI.progressDispatches == base + 1) // duplicate admits no member and preserves read authority
        try duplicateRead.withActive {}
        check(report("tt1", nil, 65_000)); await facade.settleNativeMutations()
        check(laneABI.progressDispatches == base + 2)                                      // a real move still reports
        do { try duplicateRead.withActive {}; preconditionFailure("real progress admission revived old read") }
        catch VortxNativeError.superseded {}
        check(report("tt2", "tt2:1:1", 65_000)); await facade.settleNativeMutations()
        check(laneABI.progressDispatches == base + 3)                                      // another title still reports
        check(facade.dispatchForProfile(.object(["type": .string("mark_watched"), "metaId": .string("tt2"),
                                                 "videoId": .string("tt2:1:1")]),
                                        profileID: "owner", expectedAccountGeneration: facade.accountGeneration))
        check(report("tt2", "tt2:1:1", 65_000)); await facade.settleNativeMutations()
        check(laneABI.progressDispatches == base + 4)                                      // a watched change lets it through
        check(editionACKs.value == 4) // only actual engine publications may mint an edition receipt
        laneABI.rejectNextProgress()
        check(report("tt3", nil, 71_000)); await facade.settleNativeMutations()
        check(editionACKs.value == 4 && laneABI.progressDispatches == base + 5)
        check(facade.progressSaveNotice?.requiresReopen == false && noticeChanges.value == 1)
        check(report("tt3", nil, 71_000)); await facade.settleNativeMutations()
        check(laneABI.progressDispatches == base + 6, "rejected sample suppressed an identical retry")
        check(editionACKs.value == 5)
        check(report("tt3", nil, 71_000)); await facade.settleNativeMutations()
        check(laneABI.progressDispatches == base + 6 && editionACKs.value == 5)
        check(facade.progressSaveNotice == nil && noticeChanges.value == 2)
        laneABI.rejectNextProgress()
        check(report("tt4", "tt4:1:1", 46_000)); await facade.settleNativeMutations()
        let firstFailure = facade.progressSaveNotice?.id
        laneABI.rejectNextProgress()
        check(report("tt4", "tt4:1:2", 30_000)); await facade.settleNativeMutations()
        let nextFailure = facade.progressSaveNotice?.id
        check(firstFailure != nil && nextFailure != nil && nextFailure != firstFailure,
              "later episode inherited a hidden warning")
        laneABI.rejectNextProgress()
        check(report("tt4", "tt4:1:2", 30_000)); await facade.settleNativeMutations()
        check(facade.progressSaveNotice?.id == nextFailure && noticeChanges.value == 4)
        check(report("tt4", "tt4:1:1", 46_000)); await facade.settleNativeMutations()
        check(facade.progressSaveNotice?.id == nextFailure)
        check(report("tt4", "tt4:1:2", 30_000)); await facade.settleNativeMutations()
        check(facade.progressSaveNotice == nil && noticeChanges.value == 5)
        let beforeFlush = laneABI.progressDispatches, confirmedBeforeFlush = editionACKs.value
        laneStore.failWrites()
        facade.flushPendingProgress()
        await facade.settleNativeMutations()
        check(facade.progressSaveNotice?.requiresReopen == true && noticeChanges.value == 6)
        laneStore.recover()
        check(!report("tt3", nil, 83_000))
        check(editionACKs.value == confirmedBeforeFlush && laneABI.progressDispatches == beforeFlush)
        await facade.shutdown()
        check(facade.progressSaveNotice == nil)
        print("Native progress writes: duplicate lane dropped, 30 s coalescing, immediate non-progress writes, flush and failure passed")
    }
    // Actual Facade/Session task-chain tests; only kernel, transport, checkpoint and
    // external witness boundaries are synthetic. No owner-history transaction is wired.
    static func fifoHandoffTests() async throws {
        func mount(_ label: String, publications: FIFOTestPublications = FIFOTestPublications(),
                   accepted: MutationCounter = MutationCounter()) async throws
            -> (VortxNativeCoreFacade, VortxNativeSession, SessionStore, FIFOTestPublications, MutationCounter) {
            let scope = VortxAccountScope(account: "fifo-handoff-" + label, ownerProfileID: "owner")
            let store = SessionStore()
            let session = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: SessionABI(),
                store: store, transport: SessionTransport(), allowNewAccount: true)
            let facade = try await VortxNativeCoreFacade.create(session: session, registry: [],
                mutationAccepted: { accepted.increment() }, changed: { publications.record($0) })
            publications.attach(facade)
            return (facade, session, store, publications, accepted)
        }
        func capture(_ facade: VortxNativeCoreFacade, _ source: FIFOTestSource) throws
            -> VortxNativeCoreFacade.OriginalReadCapability {
            guard let binding = facade.watchlistBinding, let registry = facade.registryBinding else {
                throw VortxNativeError.superseded
            }
            return try facade.captureNativeMutationRead(expected: binding, registry: registry, sourceAuthority: source)
        }
        func rejected(_ expected: VortxNativeError = .superseded, _ operation: () throws -> Void) throws {
            do { try operation(); preconditionFailure("FIFO authority unexpectedly remained usable") }
            catch let error as VortxNativeError { check(error == expected) }
        }
        func waitFor(_ semaphore: DispatchSemaphore) async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async {
                    precondition(semaphore.wait(timeout: .now() + 5) == .success, "FIFO barrier not reached")
                    continuation.resume()
                }
            }
        }
        func action(_ type: String, id: String? = nil) throws -> Data {
            var value: [String: VortxJSON] = ["type": .string(type)]
            if let id { value["id"] = .string(id) }
            return try JSONEncoder().encode(VortxJSON.object(["action": .string("Vortx"), "args": .object(value)]))
        }
        let currentWatch = #"{"type":"mark_watched","metaId":"fifo-fixture-title","name":"Fixture"}"#

        // An admitted predecessor retires an old read even after its task settles.
        do {
            let (facade, _, store, _, _) = try await mount("predecessor")
            let source = FIFOTestSource(), read = try capture(facade, source)
            store.blockNextWrite()
            check(facade.dispatch(data: try action("get_state"), field: nil))
            await waitFor(store.entered)
            try rejected { _ = try capture(facade, source) } // actual busy queue, not profile getter rejection
            try rejected { try read.withActive {} }
            store.release.signal(); await facade.settleNativeMutations()
            try rejected { try read.withActive {} }
            try capture(facade, source).withActive {}
            await facade.shutdown()
        }
        // The actual public flush path participates even if there is no buffered progress.
        do {
            let (facade, _, _, _, _) = try await mount("flush")
            let source = FIFOTestSource(), read = try capture(facade, source)
            facade.flushPendingProgress()
            try rejected { try read.withActive {} }
            await facade.settleNativeMutations()
            try rejected { try read.withActive {} }
            try capture(facade, source).withActive {}
            await facade.shutdown()
        }
        // Hold BEFORE commit locks so a genuine later profile intent can enqueue safely.
        do {
            let (facade, _, store, publications, accepted) = try await mount("later-profile")
            let source = FIFOTestSource(), read = try capture(facade, source)
            let validator = FIFOTestCheckpoint(hold: true)
            let before = store.commits
            let submitted = Task.detached {
                try await facade.dispatchCapturedNativeActions([currentWatch], read: read, checkpointValidator: validator)
            }
            await waitFor(validator.entered)
            try rejected { _ = try capture(facade, source) }
            check(facade.dispatch(data: try action("switch_profile", id: "kid"), field: nil))
            try read.withActive {} // later pending transition must not revoke OWN running member
            check(store.commits == before && publications.states.isEmpty && accepted.value == 0)
            validator.release.signal()
            _ = try await submitted.value
            await facade.settleNativeMutations()
            let states = publications.states
            check(states.count == 2)
            check(states[0]["activeProfileId"] == .string("owner"))
            check(states[0]["fixtureMutation"] == .string("mark_watched"))
            check(states[1]["activeProfileId"] == .string("kid"))
            check(store.commits == before + 2 && validator.validationCount == 1 && accepted.value == 2)
            try rejected { try read.withActive {} }
            await facade.shutdown()
        }
        // Revocation/cancellation before the final source check writes nothing and does
        // not consume a later legitimate profile intent or invent a successful callback.
        for cancel in [false, true] {
            let (facade, _, store, publications, accepted) = try await mount(cancel ? "cancel" : "source-revoke")
            let source = FIFOTestSource(), read = try capture(facade, source)
            let validator = FIFOTestCheckpoint(hold: true)
            let before = store.commits
            let submitted = Task.detached {
                try await facade.dispatchCapturedNativeActions([currentWatch], read: read, checkpointValidator: validator)
            }
            await waitFor(validator.entered)
            if cancel { submitted.cancel() } else { source.revoke() }
            check(facade.dispatch(data: try action("switch_profile", id: "kid"), field: nil))
            check(store.commits == before && publications.states.isEmpty && accepted.value == 0)
            validator.release.signal()
            do { _ = try await submitted.value; preconditionFailure("revoked source saved") }
            catch VortxNativeError.superseded {}
            await facade.settleNativeMutations()
            check(store.commits == before + 1 && validator.validationCount == 0 && accepted.value == 1)
            check(publications.states.count == 1 && publications.states[0]["activeProfileId"] == .string("kid"))
            await facade.shutdown()
        }
        // Acknowledged A -> B -> A does not revive the original read.
        do {
            let (facade, _, _, _, _) = try await mount("profile-aba")
            let previousReader = facade.watchlistBinding!
            let source = FIFOTestSource(), read = try capture(facade, source)
            check(facade.dispatch(data: try action("switch_profile", id: "kid"), field: nil))
            await facade.settleNativeMutations()
            check(facade.dispatch(data: try action("switch_profile", id: "owner"), field: nil))
            await facade.settleNativeMutations()
            try rejected { try read.withActive {} }
            check(facade.cachedResumeSeconds(id: "opaque-video", expected: previousReader) == nil)
            check(facade.episodePosition(id: "unsaved-series", type: "series", expected: previousReader) == nil)
            do {
                _ = try await facade.resumeSeconds(id: "opaque-video", expected: previousReader)
                check(false)
            } catch VortxNativeError.superseded {}
            check(facade.cachedResumeSeconds(id: "opaque-video", expected: facade.watchlistBinding!) == 120.001)
            try capture(facade, source).withActive {}
            await facade.shutdown()
        }
        // Registry generation retires the read even when replacement values return to A.
        do {
            let (facade, _, _, _, _) = try await mount("registry-aba")
            let source = FIFOTestSource(), read = try capture(facade, source)
            guard let first = facade.registryBinding else { preconditionFailure("missing registry A") }
            let replacement: [VortxResourceAddon] = [.init(id: "fifo-registry-b", transportUrl: "https://fixture.invalid/manifest.json",
                manifest: .object(["id": .string("fifo-registry-b"), "name": .string("Fixture B")]))]
            try await facade.rebindRegistry(replacement, expected: first)
            guard let second = facade.registryBinding else { preconditionFailure("missing registry B") }
            try await facade.rebindRegistry([], expected: second)
            check(first != second)
            try rejected { try read.withActive {} }
            try capture(facade, source).withActive {}
            await facade.shutdown()
        }
        // A possibly installed checkpoint cannot reopen this Facade/FIFO for another write.
        do {
            let (facade, _, store, publications, accepted) = try await mount("uncertain")
            let source = FIFOTestSource(), read = try capture(facade, source)
            let validator = FIFOTestCheckpoint()
            store.failWrites(afterInstall: true)
            do {
                _ = try await facade.dispatchCapturedNativeActions([currentWatch], read: read, checkpointValidator: validator)
                preconditionFailure("uncertain captured checkpoint reported success")
            } catch VortxNativeError.checkpointUncertain {}
            await facade.settleNativeMutations()
            check(facade.requiresCheckpointReopen && !facade.isAvailable)
            check(publications.states.isEmpty && accepted.value == 0)
            try rejected(.checkpointUncertain) { try read.withActive {} }
            check(!facade.dispatch(data: try action("get_state"), field: nil))
            await facade.shutdown()
        }
        do {
            let (facade, _, _, _, _) = try await mount("closed")
            let source = FIFOTestSource(), read = try capture(facade, source)
            facade.close()
            try rejected(.closed) { try read.withActive {} }
            check(!facade.dispatch(data: try action("get_state"), field: nil))
            await facade.shutdown()
        }
        print("Native FIFO handoff: actual Facade membership, later profile ordering, revocation, flush, ABA and uncertainty passed")
    }

    static func websiteRosterCheckpointTests() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            "vortx-website-roster-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let scope = VortxAccountScope(account: "account-website-fixture", ownerProfileID: "owner")
        let key = SymmetricKey(size: .bits256)
        let session = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: SessionABI(),
            store: SessionStore(), transport: SessionTransport(), allowNewAccount: true)
        let before = try await session.stateJSON()
        await session.close()
        let archive = try VortxNativeBootstrapArchive.encode(document: Data(#"{"futurePreference":42}"#.utf8))
        let existingDirectory = directory.appendingPathComponent("existing-roster", isDirectory: true)
        let existing = try VortxEncryptedCheckpointStore(directory: existingDirectory, key: key,
            bootstrap: archive, bootstrapScope: scope)
        try existing.commit(before, scope: scope)
        let coldStore = try VortxEncryptedCheckpointStore(directory: existingDirectory, key: key)
        let actorA = "00000000-0000-4000-8000-000000000001"
        let witness = Data(repeating: 0xa1, count: 32)
        check(try !coldStore.permitsWebsiteRosterAdoption(scope: scope, witness: witness, requiringCheckpoint: false))
        let websiteDirectory = directory.appendingPathComponent("website-roster-adoption", isDirectory: true)
        let websiteProbe = try VortxEncryptedCheckpointStore(directory: websiteDirectory, key: key)
        check(try websiteProbe.permitsWebsiteRosterAdoption(scope: scope, witness: witness, requiringCheckpoint: false))
        check(try !websiteProbe.permitsWebsiteRosterAdoption(scope: scope, witness: witness, requiringCheckpoint: true))
        // Simulate a second process creating the destination after the candidate was staged.
        // The same atomic installation operation used by commitSnapshot must keep the winner.
        try FileManager.default.createDirectory(at: websiteDirectory, withIntermediateDirectories: true)
        let staged = websiteDirectory.appendingPathComponent("fixture-adoption.pending")
        let destination = websiteDirectory.appendingPathComponent("fixture-winner.checkpoint")
        let candidateBytes = Data("synthetic staged checkpoint".utf8)
        let winnerBytes = Data("synthetic competing checkpoint".utf8)
        try candidateBytes.write(to: staged)
        try winnerBytes.write(to: destination)
        do {
            try VortxEncryptedCheckpointStore.installFirstWebsiteCheckpoint(staged, at: destination)
            fatalError("first website checkpoint replaced a competing checkpoint")
        } catch let error as NSError {
            check(error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST))
        }
        check(try Data(contentsOf: destination) == winnerBytes)
        check(try Data(contentsOf: staged) == candidateBytes)
        try FileManager.default.removeItem(at: destination)
        try VortxEncryptedCheckpointStore.installFirstWebsiteCheckpoint(staged, at: destination)
        check(try Data(contentsOf: destination) == candidateBytes)
        check(!FileManager.default.fileExists(atPath: staged.path))
        try FileManager.default.removeItem(at: destination)
        let websiteStore = try VortxEncryptedCheckpointStore(directory: websiteDirectory, key: key, bootstrap: archive,
            bootstrapScope: scope, initialWebsiteRosterAdoption: witness)
        try websiteStore.commit(before, scope: scope)
        let websiteReopen = try VortxEncryptedCheckpointStore(directory: websiteDirectory, key: key)
        check(try websiteReopen.recovery(account: scope.account) == nil)
        check(try websiteReopen.permitsWebsiteRosterAdoption(scope: scope, witness: witness, requiringCheckpoint: true))
        try websiteReopen.rememberAuthenticatedScope(scope)
        check(try websiteReopen.permitsWebsiteRosterAdoption(scope: scope, witness: witness, requiringCheckpoint: true))
        let websiteHost = try VortxNativeHostPreferences(scope: scope, actor: actorA).encoded()
        try websiteReopen.commit(before, scope: scope, hostPreferences: websiteHost)
        let websiteFresh = try VortxEncryptedCheckpointStore(directory: websiteDirectory, key: key)
        check(try websiteFresh.readHostPreferences(scope: scope) == websiteHost)
        check(try websiteFresh.permitsWebsiteRosterAdoption(scope: scope, witness: witness, requiringCheckpoint: true))
        let impostor = try VortxEncryptedCheckpointStore(directory: existingDirectory, key: key, bootstrap: archive,
            bootstrapScope: scope, initialWebsiteRosterAdoption: witness)
        do { try impostor.commit(before, scope: scope); fatalError("existing roster checkpoint acquired website witness") } catch {}
        check(try !coldStore.permitsWebsiteRosterAdoption(scope: scope, witness: witness, requiringCheckpoint: true))

        let differentWitness = Data(repeating: 0xb2, count: 32)
        check(try !websiteFresh.permitsWebsiteRosterAdoption(scope: scope, witness: differentWitness, requiringCheckpoint: true))
        print("Website roster checkpoint: sealed exact witness, restart, wrong-witness refusal and exclusive first install passed")
    }

    static func main() async throws {
        for clock: TimeInterval in [-45.75, -1, -0.5, 0, .nan, .infinity, -.infinity, Double(UInt64.max)] {
            check(VortxNativeSession.unixSeconds(clock) == 0, "invalid or pre-epoch native clock")
        }
        check(VortxNativeSession.unixSeconds(123.875) == 123, "truncate fractional Unix seconds")
        check(VortxNativeSession.unixSeconds(1_700_000_012) == 1_700_000_012, "preserve Unix seconds")
        let skewed: VortxJSON = .object(["event": .string("native_sync_merged"), "watchOrderUnresolved": .bool(true)])
        func clock(_ event: VortxJSON, ok: Bool = true) -> Bool? {
            VortxCheckpointDiagnostics.watchClockWarning(.object(["ok": .bool(ok), "events": .array([event])]))
        }
        precondition(clock(skewed) == true && clock(skewed, ok: false) == nil)
        precondition(clock(.object(["event": .string("native_sync_merged")])) == false)
        precondition(clock(.object(["event": .string("native_sync_merged"), "watchOrderUnresolved": .string("true")])) == false)
        precondition(clock(.object(["event": .string("progress"), "watchOrderUnresolved": .bool(true)])) == nil)
#if canImport(VortxEngine) && VORTX_ENGINE_STATE_BRIDGE
        if CommandLine.arguments.contains("--server-edition") {
            try await editionResponseTests()
            try await liveEditionResumeTests(); return
        }
#endif
        if CommandLine.arguments.contains("--website-roster-checkpoint") {
            try await websiteRosterCheckpointTests(); return
        }
        try await websiteRosterCheckpointTests()
        if CommandLine.arguments.contains("--external-cw-host") {
            try await checkExternalCWQueryReceipts(); return
        }
        if CommandLine.arguments.contains("--metadata-merge-admission") {
            try await metadataLoadDuringSyncMergeIsNotDropped()
            try await watchingGoesOnDuringSyncMerge(); return
        }
        if CommandLine.arguments.contains("--detail-fanout") {
            try await detailFanoutTests(); return
        }
        if CommandLine.arguments.contains("--provider-leg-scheduling") {
            try await providerLegSchedulingTests(); return
        }
        try await migrationDraftProtocolTests()
        try await migrationProgressLeaseTests()
        try hydrationPreservationTests()
        try await editionResponseTests()
        try await progressWriteTests()
        try await fifoHandoffTests()
#if canImport(VortxEngine) && VORTX_ENGINE_STATE_BRIDGE
        try liveHydrationPreservationTests()
#endif
        try await checkpointRecoveryTests()
        try await detailFanoutTests()
        try await providerLegSchedulingTests()
        try await metadataLoadDuringSyncMergeIsNotDropped()
        try await watchingGoesOnDuringSyncMerge()
        try await catalogFanoutTests()
        try await watchlistAdmissionTests()
        check(VortxNativeSyncExportPolicy.permitsStateOnlyExport(hasDirtySettings: false, hasLegacyAddonOrderIntent: false))
        check(!VortxNativeSyncExportPolicy.permitsStateOnlyExport(hasDirtySettings: true, hasLegacyAddonOrderIntent: false))
        check(!VortxNativeSyncExportPolicy.permitsStateOnlyExport(hasDirtySettings: false, hasLegacyAddonOrderIntent: true))
        check(!VortxNativeSyncExportPolicy.permitsStateOnlyExport(hasDirtySettings: false, hasLegacyAddonOrderIntent: false, overridingLegacySource: true))
        for key in ["vortx.watchlist", "vortx.watchlist.00000000-0000-0000-0000-00000000A11C", "future.unknown.setting"] {
            check(!VortxNativeSyncExportPolicy.acknowledgesSetting(key, syncable: true, profileProjection: false, projectionAcknowledged: false))
        }
        check(VortxNativeSyncExportPolicy.acknowledgesSetting("vortx.quickViewEnabled", syncable: true, profileProjection: false, projectionAcknowledged: false))
        check(!VortxNativeSyncExportPolicy.acknowledgesSetting("profile-field", syncable: true, profileProjection: true, projectionAcknowledged: false))
        check(VortxNativeSyncExportPolicy.acknowledgesSetting("profile-field", syncable: true, profileProjection: true, projectionAcknowledged: true))
        let scope = VortxAccountScope(account: "account-a", ownerProfileID: "owner")
        let actorA = "00000000-0000-0000-0000-000000000001", actorB = "00000000-0000-0000-0000-000000000002"
        var hostA = try VortxNativeHostPreferences(scope: scope, actor: actorA)
        var hostB = try VortxNativeHostPreferences(scope: scope, actor: actorB)
        try hostA.edit(profileID: "owner", fields: ["avatar": .string("🍿")], scope: scope)
        try hostB.edit(profileID: "owner", fields: ["avatar": .string("moon")], scope: scope)
        try hostA.merge(hostB.document, scope: scope)
        check(try hostA.document["profiles"]?["owner"]?["fields"]?["avatar"]?["value"] == .string("moon"))
        try hostA.edit(profileID: "owner", fields: ["avatar": .null], scope: scope)
        check(try hostA.document["profiles"]?["owner"]?["fields"]?["avatar"]?["clock"] == .integer(2))
        do { try hostA.edit(profileID: "owner", fields: ["pin": .string("1234")], scope: scope); fatalError("host carrier accepted native PIN") } catch {}
        do { try hostA.edit(profileID: "owner", fields: ["future": .object(["apiKey": .string("fixture-secret")])], scope: scope); fatalError("host carrier accepted nested credential") } catch {}
        var equivocal = try VortxNativeHostPreferences(scope: scope, actor: actorB)
        try equivocal.edit(profileID: "owner", fields: ["avatar": .string("different")], scope: scope)
        do { try hostB.merge(equivocal.document, scope: scope); fatalError("host carrier accepted equivocal event") } catch {}
        let restoredHost = try VortxNativeHostPreferences(scope: scope, actor: actorB, sealed: hostA.encoded())
        check(restoredHost.local.actor == actorB && restoredHost.local.counter == 2)
        var homePreference = try VortxNativeHostPreferences(scope: scope, actor: actorA)
        check(try homePreference.document["globals"]?["fields"]?["vortx.mergeHomeDiscover"] == nil) // UI owns default-on; no synthetic edit.
        try homePreference.edit(profileID: nil, fields: ["vortx.mergeHomeDiscover": .bool(false)], scope: scope)
        var homePeer = try VortxNativeHostPreferences(scope: scope, actor: actorB)
        try homePeer.merge(homePreference.document, scope: scope)
        check(try homePeer.document["globals"]?["fields"]?["vortx.mergeHomeDiscover"]?["value"] == .bool(false))
        try homePeer.edit(profileID: nil, fields: ["vortx.mergeHomeDiscover": .null], scope: scope)
        try homePreference.merge(homePeer.document, scope: scope)
        check(try homePreference.document["globals"]?["fields"]?["vortx.mergeHomeDiscover"]?["value"] == .null) // Clear restores UI default.
        do { try homePeer.edit(profileID: nil, fields: ["vortx.mergeHomeDiscover": .integer(1)], scope: scope); fatalError("home/discover accepted non-Bool") } catch VortxNativeError.invalidSnapshot {}
        for key in ["vortx.quickViewEnabled", "vortx.cinema.quickView", "vortx.downloads.autoDeleteWatched"] {
            check(try homePeer.document["globals"]?["fields"]?[key] == nil)
            try homePeer.edit(profileID: nil, fields: [key: .bool(false)], scope: scope)
            do { try homePeer.edit(profileID: nil, fields: [key: .integer(0)], scope: scope); check(false) } catch VortxNativeError.invalidSnapshot {}
        }
        let watchProfile = UUID(uuidString: "00000000-0000-0000-0000-00000000A11C")!
        var watchA = try VortxNativeHostPreferences(scope: scope, actor: actorA)
        var watchB = try VortxNativeHostPreferences(scope: scope, actor: actorB)
        let movie = VortxNativeWatchlist.Entry(id: "tt123", type: "movie", name: "Saved", poster: nil, addedAt: 123.25)
        let series = VortxNativeWatchlist.Entry(id: "tt123", type: "series", name: nil, poster: nil, addedAt: 124)
        let movieKey = try VortxNativeWatchlist.field(id: movie.id, type: movie.type)
        let seriesKey = try VortxNativeWatchlist.field(id: series.id, type: series.type)
        check(movieKey == "watchlist.movie.dHQxMjM" && movieKey != seriesKey)
        try watchA.edit(profileID: watchProfile.uuidString, fields: [movieKey: VortxNativeWatchlist.value(movie)], scope: scope)
        try watchB.edit(profileID: watchProfile.uuidString, fields: [seriesKey: VortxNativeWatchlist.value(series)], scope: scope)
        try watchA.merge(watchB.document, scope: scope)
        check(try VortxNativeWatchlist.entries(host: watchA.document, profileID: watchProfile).count == 2)
        try watchA.edit(profileID: watchProfile.uuidString, fields: [movieKey: .null], scope: scope)
        try watchA.merge(watchB.document, scope: scope)
        try VortxNativeWatchlist.seed([movie], profileID: watchProfile, into: &watchA)
        check(try VortxNativeWatchlist.entries(host: watchA.document, profileID: watchProfile) == [series])
        check(try watchA.document["profiles"]?[watchProfile.uuidString]?["fields"]?[movieKey]?["value"] == .null)
        var baselineWatch = try VortxNativeHostPreferences(scope: scope, actor: actorA)
        try VortxNativeWatchlist.seed([movie], profileID: watchProfile, into: &baselineWatch)
        check(baselineWatch.local.counter == 0 && baselineWatch.local.document.profiles[watchProfile.uuidString]?.fields[movieKey]?.clock == 0)
        var otherBaseline = try VortxNativeHostPreferences(scope: scope, actor: actorB)
        let changedMovie = VortxNativeWatchlist.Entry(id: "tt123", type: "movie", name: "🍿 / Revised", poster: nil, addedAt: 123.5)
        check(try VortxNativeWatchlist.baselineActor(profileID: watchProfile, field: movieKey,
            value: VortxNativeWatchlist.value(changedMovie)) == "e2845c02-42cf-6e8c-1cc4-bef50778d4b4")
        try VortxNativeWatchlist.seed([changedMovie], profileID: watchProfile, into: &otherBaseline)
        let firstBaseline = try baselineWatch.document, secondBaseline = try otherBaseline.document
        try baselineWatch.merge(secondBaseline, scope: scope)
        try otherBaseline.merge(firstBaseline, scope: scope)
        check(baselineWatch.local.document == otherBaseline.local.document)
        let seedWinner = try baselineWatch.document
        try VortxNativeWatchlist.seed([movie], profileID: watchProfile, into: &baselineWatch)
        check(try baselineWatch.document == seedWinner)
        try baselineWatch.edit(profileID: watchProfile.uuidString, fields: [movieKey: .null], scope: scope)
        try baselineWatch.merge(secondBaseline, scope: scope)
        check(try VortxNativeWatchlist.entries(host: baselineWatch.document, profileID: watchProfile).isEmpty)
        // JSONEncoder does not promise dictionary key order across separate encodes. Compare the
        // complete local state, including counters and journals, rather than incidental byte order.
        let beforeBadWatch = try JSONDecoder().decode(VortxJSON.self, from: watchA.encoded())
        do { try watchA.edit(profileID: watchProfile.uuidString, fields: [movieKey: .object(["id": .string("ttOther")])], scope: scope); check(false) } catch {}
        check(try JSONDecoder().decode(VortxJSON.self, from: watchA.encoded()) == beforeBadWatch)
        check(try VortxNativeWatchlist.entries(host: watchA.document, profileID: UUID()).isEmpty)
        var credentials = try VortxNativeProviderCredentials(scope: scope.account, actor: actorA)
        try credentials.edit(["tmdb": .string("fixture-nonproduction")])
        let sentCredentials = credentials.local.pending
        try credentials.edit(["tmdb": .null])
        credentials.acknowledge(sentCredentials)
        check(credentials.local.pending["tmdb"]?.value == .null) // old push cannot acknowledge newer clear
        var credentialPeer = try VortxNativeProviderCredentials(scope: scope.account, actor: actorB)
        try credentialPeer.merge(credentials.document)
        check(credentialPeer.mirror(into: ["tmdb": "fixture-old", "future": "retained"]) == ["future": "retained"])
        do { try credentials.edit(["unknownProvider": .string("not-exportable")]); fatalError("unknown provider accepted") } catch {}
        do { try credentials.edit(["traktAccess": .string("incomplete")]); fatalError("incomplete OAuth group accepted") } catch {}
        let credentialArchive = try VortxNativeBootstrapArchive.encode(document: JSONEncoder().encode(VortxJSON.object(["nativeProviderCredentials": try credentials.document])))
        let credentialArchiveJSON = try JSONDecoder().decode(VortxJSON.self, from: credentialArchive)
        check(credentialArchiveJSON["hostDocument"]?["nativeProviderCredentials"] == nil)
        check(credentialArchiveJSON["excludedCredentialPaths"] == .array([.string("/nativeProviderCredentials")]))
        let abi = SessionABI(), store = SessionStore(), transport = SessionTransport()
        let session = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: abi, store: store, transport: transport, allowNewAccount: true)
        for _ in 0..<2 {
            do { _ = try VortxNativeSession(scope: scope, ownerName: "Other", abi: abi, store: SessionStore(), transport: transport, allowNewAccount: true); fatalError("overlapping account writer admitted") }
            catch VortxNativeError.unavailable {}
        }
        do { _ = try VortxNativeSession(scope: .init(account: scope.account, ownerProfileID: "other-owner"), ownerName: "Other", abi: abi, store: SessionStore(), transport: transport, allowNewAccount: true); fatalError("same account with a different owner admitted a second writer") }
        catch VortxNativeError.unavailable {}
        let before = try await session.stateJSON()
        do { _ = try await session.dispatch(["{\"type\":\"fail\"}"], now: 2); fatalError("invalid action accepted") }
        catch VortxNativeError.invalidResponse {}
        store.failWrites()
        do { _ = try await session.dispatch(["{\"type\":\"edit\",\"value\":42}"], now: 2); fatalError("unacknowledged state published") }
        catch VortxNativeError.checkpointUncertain {}
        do { _ = try await session.stateJSON(); fatalError("uncertain checkpoint exposed a live state read") }
        catch VortxNativeError.checkpointUncertain {}
        check(try store.read(scope: scope) == before)
        do { _ = try await session.dispatch(["{\"type\":\"edit\"}"], now: 3); fatalError("uncertain checkpoint overwritten") }
        catch VortxNativeError.checkpointUncertain {}
        await session.close()
        store.recover()
        let resumedSession = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: abi, store: store, transport: transport)
        check(try await resumedSession.stateJSON() == before)
        let slow = Task { try await resumedSession.loadMeta(request: .init(resource: .meta, type: "series", id: "slow"), stream: nil,
            addons: [.init(id: "slow", transportUrl: "https://slow.fixture/manifest.json", manifest: nil)]) }
        await withCheckedContinuation { done in DispatchQueue.global().async { precondition(transport.entered.wait(timeout: .now() + 5) == .success); done.resume() } }
        _ = try await resumedSession.loadCatalog(.search, request: .init(resource: .catalog, type: "series", id: "popular"), addons: [])
        if case .loading = await resumedSession.screen("meta_details") {} else { fatalError("search clobbered meta slot") }
        await resumedSession.close(); transport.release.signal()
        do { _ = try await slow.value; fatalError("closed owner published") } catch VortxNativeError.superseded {}
        check(await resumedSession.screen("meta_details") == nil)

        let directory = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("sealed")
        let key = SymmetricKey(size: .bits256)
        let archive = try VortxNativeBootstrapArchive.encode(document: Data(#"{"futurePreference":{"keep":42},"apiKeys":{"provider":"fixture-excluded"}}"#.utf8),
                                                              material: Data(#"{"schemaVersion":1,"sourceClock":1000.125}"#.utf8))
        // A separate installation proof authenticates the inventory without sharing account keys.
        // Legacy/unindexed and corrupt history never establish absence for a different account.
        let indexedDirectory = directory.deletingLastPathComponent().appendingPathComponent("indexed-accounts")
        let installKey = SymmetricKey(size: .bits256), keyB = SymmetricKey(size: .bits256)
        let scopeB = VortxAccountScope(account: "account-b", ownerProfileID: scope.ownerProfileID)
        let scopeC = VortxAccountScope(account: "account-c", ownerProfileID: scope.ownerProfileID)
        let legacyA = try VortxEncryptedCheckpointStore(directory: indexedDirectory, key: key, bootstrap: archive, bootstrapScope: scope)
        try legacyA.commit(before, scope: scope); try legacyA.rememberAuthenticatedScope(scope)
        let indexedB = try VortxEncryptedCheckpointStore(directory: indexedDirectory, key: keyB, installationKey: installKey, bootstrap: archive, bootstrapScope: scopeB)
        do { _ = try indexedB.authenticatedCheckpoint(scope: scopeB); fatalError("legacy other-account history admitted new account") } catch {}
        let indexedA = try VortxEncryptedCheckpointStore(directory: indexedDirectory, key: key, installationKey: installKey)
        check(try indexedA.authenticatedCheckpoint(scope: scope) == before)
        try indexedA.rememberAuthenticatedScope(scope)
        check(try indexedB.authenticatedCheckpoint(scope: scopeB) == nil)
        try indexedB.requireFileRestoreAbsence(scope: scopeB)
        do { try indexedA.requireFileRestoreAbsence(scope: scope); fatalError("file restore ignored current account state") }
        catch VortxEncryptedCheckpointStore.FileRestoreRefusal.currentNativeState {}
        // A preparation probe must carry the installation proof, just like the opener.
        // Without it, another account's healthy indexed history cannot prove B is absent.
        let unindexedPreparationProbe = try VortxEncryptedCheckpointStore(directory: indexedDirectory, key: keyB)
        do {
            _ = try unindexedPreparationProbe.authenticatedCheckpoint(scope: scopeB)
            fatalError("account-only preparation probe admitted unrelated indexed history")
        } catch VortxNativeError.invalidSnapshot {}
        do { _ = try indexedB.recovery(account: scope.account); fatalError("inventory key decrypted another account") } catch {}
        let stateB = before.replacingOccurrences(of: "account-a", with: "account-b")
        try indexedB.commit(stateB, scope: scopeB)
        let indexedC = try VortxEncryptedCheckpointStore(directory: indexedDirectory, key: SymmetricKey(size: .bits256), installationKey: installKey)
        do { _ = try indexedC.authenticatedCheckpoint(scope: scopeC); fatalError("crash between checkpoint and locator admitted new account") } catch {}
        try indexedB.rememberAuthenticatedScope(scopeB)
        check(try indexedC.authenticatedCheckpoint(scope: scopeC) == nil)
        try indexedA.commit(before, scope: scope)
        check(try indexedC.authenticatedCheckpoint(scope: scopeC) == nil)
        let indexedFiles = try FileManager.default.contentsOfDirectory(at: indexedDirectory, includingPropertiesForKeys: nil)
        let accountIndexes = indexedFiles.filter { $0.lastPathComponent.hasPrefix("native-account-v2-") }
        check(accountIndexes.count == 2)
        for file in indexedFiles {
            let sealedBytes = try Data(contentsOf: file)
            check(sealedBytes.range(of: Data("account-a".utf8)) == nil)
            check(sealedBytes.range(of: Data("Retain context".utf8)) == nil)
        }
        let indexPath = accountIndexes[0], indexBytes = try Data(contentsOf: accountIndexes[0])
        try Data("corrupt-index".utf8).write(to: indexPath)
        do { _ = try indexedC.authenticatedCheckpoint(scope: scopeC); fatalError("corrupt inventory admitted new account") } catch {}
        try indexBytes.write(to: indexPath)
        try FileManager.default.removeItem(at: indexPath)
        do { _ = try indexedC.authenticatedCheckpoint(scope: scopeC); fatalError("missing index admitted new account") } catch {}
        try indexedA.rememberAuthenticatedScope(scope); try indexedB.rememberAuthenticatedScope(scopeB)
        check(try indexedC.authenticatedCheckpoint(scope: scopeC) == nil)
        let pairedLocator = indexedFiles.first { $0.lastPathComponent.hasPrefix("native-account-v1-") }!
        let pairedBytes = try Data(contentsOf: pairedLocator)
        try FileManager.default.removeItem(at: pairedLocator)
        do { _ = try indexedC.authenticatedCheckpoint(scope: scopeC); fatalError("v2 inventory without paired v1 locator admitted absence") } catch {}
        do { try indexedC.requireFileRestoreAbsence(scope: scopeC); fatalError("file restore accepted incomplete foreign inventory locator") }
        catch VortxEncryptedCheckpointStore.FileRestoreRefusal.unverifiable {}
        try Data("altered-account-locator".utf8).write(to: pairedLocator)
        do { _ = try indexedC.authenticatedCheckpoint(scope: scopeC); fatalError("corrupt paired v1 locator admitted absence") } catch {}
        try pairedBytes.write(to: pairedLocator)
        let orphanDirectory = directory.deletingLastPathComponent().appendingPathComponent("orphan-locator")
        try FileManager.default.createDirectory(at: orphanDirectory, withIntermediateDirectories: true)
        try pairedBytes.write(to: orphanDirectory.appendingPathComponent(pairedLocator.lastPathComponent))
        let orphanNoKey = try VortxEncryptedCheckpointStore(directory: orphanDirectory, key: keyB)
        do { _ = try orphanNoKey.authenticatedCheckpoint(scope: scopeC); fatalError("nil install key ignored orphan account locator") } catch {}
        let orphanWithKey = try VortxEncryptedCheckpointStore(directory: orphanDirectory, key: keyB, installationKey: installKey)
        do { _ = try orphanWithKey.authenticatedCheckpoint(scope: scopeC); fatalError("orphan legacy locator established absence") } catch {}
        for prefix in [".native-checkpoint-", ".native-locator-", ".native-index-"] {
            let staged = indexedDirectory.appendingPathComponent(prefix + "fixture.sealed")
            try Data("interrupted-durable-stage".utf8).write(to: staged)
            check(try indexedA.authenticatedCheckpoint(scope: scope) == before)
            do { _ = try indexedC.authenticatedCheckpoint(scope: scopeC); fatalError("interrupted durable stage established absence") } catch {}
            try FileManager.default.removeItem(at: staged)
        }
        try Data("unrelated-file".utf8).write(to: indexedDirectory.appendingPathComponent("unrelated.txt"))
        check(try indexedC.authenticatedCheckpoint(scope: scopeC) == nil)
        let stateDigest = SHA256.hash(data: scope.authenticatedData).map { String(format: "%02x", $0) }.joined()
        let indexedStateA = indexedDirectory.appendingPathComponent("native-state-v1-\(stateDigest).sealed")
        let validIndexedState = try Data(contentsOf: indexedStateA)
        try FileManager.default.removeItem(at: indexedStateA)
        do { try indexedC.requireFileRestoreAbsence(scope: scopeC); fatalError("file restore accepted missing foreign indexed state") }
        catch VortxEncryptedCheckpointStore.FileRestoreRefusal.unverifiable {}
        try validIndexedState.write(to: indexedStateA)
        let absentRestoreDirectory = directory.deletingLastPathComponent().appendingPathComponent("file-restore-absent")
        let absentRestoreStore = try VortxEncryptedCheckpointStore(directory: absentRestoreDirectory, key: keyB)
        try absentRestoreStore.requireFileRestoreAbsence(scope: scopeC)
        let danglingRestoreDirectory = directory.deletingLastPathComponent().appendingPathComponent("file-restore-dangling")
        try FileManager.default.createSymbolicLink(at: danglingRestoreDirectory, withDestinationURL: absentRestoreDirectory)
        let danglingRestoreStore = try VortxEncryptedCheckpointStore(directory: danglingRestoreDirectory, key: keyB)
        do { try danglingRestoreStore.requireFileRestoreAbsence(scope: scopeC); fatalError("file restore accepted dangling inventory directory") }
        catch VortxEncryptedCheckpointStore.FileRestoreRefusal.unverifiable {}
        let prefix = Data("vortx-native-indexed-ciphertext-v2\n".utf8)
        var corrupted = try JSONSerialization.jsonObject(with: validIndexedState.dropFirst(prefix.count)) as! [String: Any]
        var ciphertext = Data(base64Encoded: corrupted["ciphertext"] as! String)!
        ciphertext[ciphertext.startIndex] ^= 1
        corrupted["ciphertext"] = ciphertext.base64EncodedString()
        try (prefix + JSONSerialization.data(withJSONObject: corrupted)).write(to: indexedStateA)
        do { _ = try indexedC.authenticatedCheckpoint(scope: scopeC); fatalError("altered account ciphertext passed inventory proof") } catch {}
        do { _ = try indexedA.recovery(account: scope.account); fatalError("altered account ciphertext passed account authentication") } catch {}
        try validIndexedState.write(to: indexedStateA)
        try FileManager.default.removeItem(at: indexedStateA)
        do { _ = try indexedC.authenticatedCheckpoint(scope: scopeC); fatalError("dangling authenticated index admitted absence") } catch {}
        try validIndexedState.write(to: indexedStateA)
        let accountOnly = try VortxEncryptedCheckpointStore(directory: indexedDirectory, key: key)
        check(try accountOnly.recovery(account: scope.account)?.state == before)
        // Device-key loss invalidates absence proofs, never the independently encrypted account data.
        let rotatedKey = SymmetricKey(size: .bits256)
        let rotatedA = try VortxEncryptedCheckpointStore(directory: indexedDirectory, key: key, installationKey: rotatedKey)
        let rotatedB = try VortxEncryptedCheckpointStore(directory: indexedDirectory, key: keyB, installationKey: rotatedKey)
        let rotatedC = try VortxEncryptedCheckpointStore(directory: indexedDirectory, key: SymmetricKey(size: .bits256), installationKey: rotatedKey)
        do { _ = try rotatedC.authenticatedCheckpoint(scope: scopeC); fatalError("lost installation key established absence") } catch {}
        check(try rotatedA.recovery(account: scope.account)?.state == before)
        try rotatedA.rememberAuthenticatedScope(scope)
        do { _ = try rotatedC.authenticatedCheckpoint(scope: scopeC); fatalError("partially repaired inventory established absence") } catch {}
        check(try rotatedB.recovery(account: scopeB.account)?.state == stateB)
        try rotatedB.rememberAuthenticatedScope(scopeB)
        check(try rotatedC.authenticatedCheckpoint(scope: scopeC) == nil)
        print("Native installation inventory: independent second-account admission, legacy/crash/corrupt/missing-index rejection, account-key isolation and install-key-loss repair passed")
        let encrypted = try VortxEncryptedCheckpointStore(directory: directory, key: key, bootstrap: archive, bootstrapScope: scope)
        do {
            let initial = try encrypted.readForSession(scope: scope)
            check(initial.state == nil && initial.hostPreferences == nil && initial.profileEdits == nil)
            check(try JSONDecoder().decode(VortxJSON.self, from: initial.material!)["schemaVersion"] != nil)
            // The host fields, profile edits, material and snapshot all belong to one sealed file.
            let source = Data(#"{"profileEdits":{"note":"fixture"}}"#.utf8)
            let material = Data(#"{"schemaVersion":1,"sourceClock":2300.25}"#.utf8)
            let bootstrap = try VortxNativeBootstrapArchive.encode(document: source, material: material)
            let mounted = try VortxEncryptedCheckpointStore(directory: directory.deletingLastPathComponent().appendingPathComponent("mount"),
                key: key, bootstrap: bootstrap, bootstrapScope: scope)
            let host = try VortxNativeHostPreferences(scope: scope, actor: "00000000-0000-4000-8000-000000000001").encoded()
            try mounted.commit(before, scope: scope, hostPreferences: host)
            let saved = try mounted.readForSession(scope: scope)
            check(saved.state == before && saved.hostPreferences == host)
            check(saved.profileEdits?["note"] == .string("fixture"))
            check(try JSONDecoder().decode(VortxJSON.self, from: saved.material!) == JSONDecoder().decode(VortxJSON.self, from: material))
        }
        try encrypted.commit(before, scope: scope)
        check(try encrypted.read(scope: scope) == before)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let stateFiles = files.filter { $0.lastPathComponent.hasPrefix("native-state-v1-") }
        precondition(stateFiles.count == 1)
        let bytes = try Data(contentsOf: stateFiles[0])
        precondition(bytes.range(of: Data("Retain context".utf8)) == nil)
        func archived(_ bytes: Data) throws -> Data? {
            let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: bytes), using: key, authenticating: scope.authenticatedData)
            let envelope = try JSONSerialization.jsonObject(with: plain) as! [String: Any]
            return (envelope["bootstrap"] as? String).flatMap { Data(base64Encoded: $0) }
        }
        check(try archived(bytes) == archive)
        let coldStore = try VortxEncryptedCheckpointStore(directory: directory, key: key)
        check(try coldStore.read(scope: scope) == before)
        check(try coldStore.recovery(account: scope.account) == nil)
        check(try coldStore.authenticatedCheckpoint(scope: scope) == before)
        let changedOwner = VortxAccountScope(account: scope.account, ownerProfileID: "replacement-owner")
        do { _ = try coldStore.authenticatedCheckpoint(scope: changedOwner); fatalError("unindexed checkpoint reset by replacement owner") } catch {}
        try coldStore.rememberAuthenticatedScope(scope)
        let offlineRecovery = try coldStore.recovery(account: scope.account)
        check(offlineRecovery?.scope == scope && offlineRecovery?.state == before && offlineRecovery?.bootstrap == archive)
        // A successful inspection is reusable only for the exact archive. Even a same-length
        // replacement sealed under the original key must be inspected by both readers.
        do {
            let file = stateFiles[0]
            let original = try Data(contentsOf: file)
            let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: original), using: key, authenticating: scope.authenticatedData)
            var fields = try JSONSerialization.jsonObject(with: plain) as! [String: Any]
            func replace() throws {
                let data = try JSONSerialization.data(withJSONObject: fields)
                try AES.GCM.seal(data, using: key, authenticating: scope.authenticatedData).combined!.write(to: file, options: .atomic)
            }
            var invalid = archive
            invalid[invalid.startIndex] = 0x5b // "[" in place of the opening "{"
            fields["bootstrap"] = invalid.base64EncodedString()
            try replace()
            for _ in 0..<2 {
                do { _ = try coldStore.readOwnerHistory(scope: scope); fatalError("unchecked replacement archive") } catch {}
                do { _ = try coldStore.read(scope: scope); fatalError("invalid archive considered inspected") } catch {}
                do { _ = try coldStore.readForSession(scope: scope); fatalError("session reused old bootstrap") } catch {}
            }
            fields["bootstrap"] = archive.base64EncodedString()
            fields["state"] = "{}"
            try replace()
            do { _ = try coldStore.read(scope: scope); fatalError("inspected archive admitted invalid state") } catch {}
            fields["state"] = before
            fields["hostPreferences"] = Data("invalid".utf8).base64EncodedString()
            try replace()
            do { _ = try coldStore.read(scope: scope); fatalError("inspected archive admitted invalid host") } catch {}
            do { _ = try coldStore.readForSession(scope: scope); fatalError("session reused old host") } catch {}
            do { _ = try coldStore.readOwnerHistory(scope: scope); fatalError("typed read admitted invalid host") } catch {}
            try original.write(to: file, options: .atomic)
            check(try coldStore.read(scope: scope) == before)
            check(try coldStore.readOwnerHistory(scope: scope)?.snapshot == Data(before.utf8))
            print("Cold checkpoint: changed archive, repeated refusal, separate state and host checks passed")
        }
        check(try coldStore.recovery(account: "other-account") == nil)
        do { _ = try coldStore.authenticatedCheckpoint(scope: changedOwner); fatalError("authenticated locator owner replaced") } catch {}
        try coldStore.commit(before, scope: scope)
        check(try archived(Data(contentsOf: files[0])) == archive)
        let otherScope = VortxAccountScope(account: "account-b", ownerProfileID: scope.ownerProfileID)
        let otherState = before.replacingOccurrences(of: "account-a", with: "account-b")
        try encrypted.commit(otherState, scope: otherScope)
        let otherFile = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first { $0 != files[0] && $0.lastPathComponent.hasPrefix("native-state-") }!
        let otherPlain = try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: otherFile)), using: key, authenticating: otherScope.authenticatedData)
        check((try JSONSerialization.jsonObject(with: otherPlain) as! [String: Any])["bootstrap"] == nil)
        // Prior raw-runtime files remain readable; their next commit adopts a sealed envelope.
        let legacySealed = try AES.GCM.seal(Data(before.utf8), using: key, authenticating: scope.authenticatedData).combined!
        try legacySealed.write(to: files[0], options: .atomic)
        let legacyMount = try encrypted.readForSession(scope: scope)
        check(legacyMount.state == before && legacyMount.material == nil && legacyMount.profileEdits == nil && legacyMount.hostPreferences == nil)
        check(try encrypted.read(scope: scope) == before)
        try encrypted.commit(before, scope: scope)
        check(try archived(Data(contentsOf: files[0])) == archive)
        // A repeat commit of identical state writes nothing (the file keeps its exact bytes), and a file replaced
        // underneath is opened in full again, so a corrupt replacement is refused, never overwritten.
        let settledCheckpoint = try Data(contentsOf: files[0])
        try encrypted.commit(before, scope: scope)
        check(try Data(contentsOf: files[0]) == settledCheckpoint)
        try Data("not a checkpoint".utf8).write(to: files[0], options: .atomic)
        do { try encrypted.commit(before, scope: scope); fatalError("replaced checkpoint overwritten without a full open") } catch {}
        check(try Data(contentsOf: files[0]) == Data("not a checkpoint".utf8))
        try settledCheckpoint.write(to: files[0], options: .atomic)
        try encrypted.commit(before, scope: scope)
        check(try encrypted.read(scope: scope) == before)
        let wrongKey = try VortxEncryptedCheckpointStore(directory: directory, key: SymmetricKey(size: .bits256))
        do { _ = try wrongKey.recovery(account: scope.account); fatalError("wrong key recovered account locator") } catch {}
        do { _ = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: abi, store: wrongKey, transport: transport, allowNewAccount: true); fatalError("decrypt failure seeded empty owner") }
        catch {}
        let restarted = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: abi, store: encrypted, transport: transport)
        check(try await restarted.stateJSON() == before)
        await restarted.close()
        let hostSession = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: abi, store: encrypted, transport: transport, hostActor: actorA)
        _ = try await hostSession.dispatch([#"{"type":"edit","value":711}"#], now: 7,
                                          hostEdits: [.init(profileID: "owner", fields: ["avatar": .string("moon")])])
        let sealedHost = try encrypted.readHostPreferences(scope: scope)!
        check(try await VortxNativeHostPreferences(scope: scope, actor: actorA, sealed: sealedHost).document == hostSession.hostPreferencesDocument())
        check(try encrypted.read(scope: scope)?.contains("711") == true)
        let validHostState = try encrypted.read(scope: scope)
        for (field, malformed) in [("avatar", VortxJSON.integer(1)), ("playback", .string("invalid")), ("discovery", .string("invalid")), ("addonPreferences", .array([]))] {
            do {
                _ = try await hostSession.dispatch([#"{"type":"edit","value":999}"#], now: 8,
                    hostEdits: [.init(profileID: "owner", fields: [field: malformed])])
                fatalError("malformed presentation field was committed")
            } catch {}
            check(try encrypted.read(scope: scope) == validHostState)
            check(try encrypted.readHostPreferences(scope: scope) == sealedHost)
        }
        await hostSession.close()
        let legacyJSON = "{\"profiles\":[{\"id\":\"retained\"}]}"
        let legacy = try VortxLegacyImport(scope: scope, documents: [VortxLegacyImport.rosterID: legacyJSON])
        do { _ = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: abi, store: SessionStore(), transport: transport, allowNewAccount: true, legacy: legacy); fatalError("legacy account overwritten") }
        catch VortxNativeError.invalidSnapshot {}
        precondition(legacy.documents[VortxLegacyImport.rosterID] == legacyJSON)
        let ambiguousStore = SessionStore()
        let ambiguous = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: abi, store: ambiguousStore, transport: transport, allowNewAccount: true)
        let priorPublication = try await ambiguous.stateJSON()
        ambiguousStore.failWrites(afterInstall: true)
        do { _ = try await ambiguous.dispatch(["{\"type\":\"edit\",\"value\":99}"], now: 4); fatalError("uncertain commit acknowledged") }
        catch VortxNativeError.checkpointUncertain {}
        do { _ = try await ambiguous.stateJSON(); fatalError("uncertain checkpoint exposed a live state read") }
        catch VortxNativeError.checkpointUncertain {}
        let uncertainDisk = try ambiguousStore.read(scope: scope)!
        precondition(priorPublication != uncertainDisk)
        await ambiguous.close(); ambiguousStore.recover()
        let recovered = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: abi, store: ambiguousStore, transport: transport)
        check(try await recovered.stateJSON() == uncertainDisk)
        await recovered.close()
        let firstImportStore = SessionStore()
        do {
            _ = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: abi, store: firstImportStore,
                                       transport: transport, allowNewAccount: true, initialActions: [#"{"type":"fail"}"#])
            fatalError("failed cold import published a checkpoint")
        } catch VortxNativeError.invalidResponse {}
        check(try firstImportStore.read(scope: scope) == nil)
        let candidate = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: abi, store: firstImportStore,
                                                transport: transport, allowNewAccount: true,
                                                initialActions: [#"{"type":"edit","value":314}"#])
        let firstImport = try firstImportStore.read(scope: scope)
        check(firstImport?.contains("314") == true)
        // Revocation reaches a candidate before any facade is installed, not just active UI state.
        VortxNativeSession.revokeAllForOwnerBoundary()
        do { _ = try await candidate.dispatch([#"{"type":"edit","value":315}"#], now: 5); fatalError("uninstalled revoked candidate wrote state") }
        catch VortxNativeError.closed {}
        check(try firstImportStore.read(scope: scope) == firstImport)
        await candidate.close()
        let pagingSession = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: abi, store: SessionStore(), transport: transport, allowNewAccount: true)
        let pagingManifest = try JSONDecoder().decode(VortxJSON.self, from: Data(#"{"catalogs":[{"id":"popular","type":"movie","name":"Popular","extra":[{"name":"skip"},{"name":"genre","options":["Drama","Comedy"]}]},{"id":"recent","type":"movie","extra":[{"name":"skip"}]}]}"#.utf8))
        let paging = try await VortxNativeCoreFacade.create(session: pagingSession, registry: [.init(id: "paging", transportUrl: "https://fixture.example/manifest.json", manifest: pagingManifest)], changed: { _ in })
        func pagingField(_ field: String) throws -> VortxJSON { try JSONDecoder().decode(VortxJSON.self, from: paging.stateData(field)!) }
        func pageDispatch(_ raw: String, _ field: String) async {
            check(paging.dispatch(data: Data(raw.utf8), field: field)); await paging.settled()
        }
        await pageDispatch(#"{"action":"Load","args":{"model":"CatalogsWithExtra","args":{"extra":[]}}}"#, "board")
        await pageDispatch(#"{"action":"CatalogsWithExtra","args":{"action":"LoadRange","args":{"end":1}}}"#, "board")
        await pageDispatch(#"{"action":"CatalogsWithExtra","args":{"action":"LoadNextPage","args":0}}"#, "board")
        check(try pagingField("board")["catalogs"]?.array?.first?.array?.count == 2)
        await pageDispatch(#"{"action":"CatalogsWithExtra","args":{"action":"LoadRange","args":{"end":2}}}"#, "board")
        check(try pagingField("board")["catalogs"]?.array?.count == 2)
        check(try pagingField("board")["catalogs"]?.array?.first?.array?.count == 2) // widening keeps horizontal pages
        await pageDispatch(#"{"action":"Load","args":{"model":"CatalogWithFilters","args":null}}"#, "discover")
        let selectable = try pagingField("discover")["selectable"]!
        check(selectable["types"]?.array?.count == 1 && selectable["catalogs"]?.array?.count == 2)
        check(selectable["extra"]?.array?.first?["options"]?.array?.count == 3)
        let genreRequest = selectable["extra"]!.array![0]["options"]!.array![1]["request"]!
        let genreAction: VortxJSON = .object(["action": .string("Load"), "args": .object(["model": .string("CatalogWithFilters"), "args": .object(["request": genreRequest])])])
        check(paging.dispatch(data: try JSONEncoder().encode(genreAction), field: "discover")); await paging.settled()
        await pageDispatch(#"{"action":"CatalogWithFilters","args":{"action":"LoadNextPage"}}"#, "discover")
        check(try pagingField("discover")["catalog"]?.array?.count == 2)
        let secondPath = try pagingField("discover")["catalog"]!.array![1]["request"]!["path"]!
        check(try secondPath["extra"]?.decode([[String]].self) == [["genre", "Drama"], ["skip", "1"]])
        await pageDispatch(#"{"action":"CatalogWithFilters","args":{"action":"LoadNextPage"}}"#, "discover")
        check(try pagingField("discover")["selectable"]?["next_page"] == .null)
        let exhausted = try pagingField("discover")
        await pageDispatch(#"{"action":"CatalogWithFilters","args":{"action":"LoadNextPage"}}"#, "discover")
        check(try pagingField("discover") == exhausted)
        check(!paging.dispatch(data: Data(#"{"action":"Load","args":{"model":"CatalogWithFilters","args":{"request":{"base":"https://fixture.example/manifest.json","path":{"resource":"catalog","type":"movie","id":"popular","extra":[["genre","Unknown"]]}}}}}"#.utf8), field: "discover"))
        await paging.shutdown()
        let transitionStore = SessionStore()
        let transitionSession = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: abi, store: transitionStore, transport: transport, allowNewAccount: true)
        let mutations = MutationCounter()
        let beforeCreate = abi.stateReads
        let facade = try await VortxNativeCoreFacade.create(session: transitionSession, registry: [], mutationAccepted: { mutations.increment() }, changed: { _ in })
        check(abi.stateReads - beforeCreate == 1, "Facade creation read the store \(abi.stateReads - beforeCreate) times")
        check(abi.publishedProfiles.last == "owner")
        let nativeCW = try JSONDecoder().decode(VortxJSON.self, from: facade.stateData("continue_watching_preview")!)
        check(nativeCW["items"]?.array?.first?["state"]?["timeOffset"] == .integer(120001))
        check(nativeCW["items"]?.array?.first?["state"]?["video_id"] == .string("opaque-video"))
        let nativeLibrary = try JSONDecoder().decode(VortxJSON.self, from: facade.stateData("library")!)
        // Nothing is saved, but every title watched or started stays in the Library as previously watched.
        func ids(_ rows: VortxJSON?) -> Set<String> {
            Set((rows?.array ?? []).compactMap { row -> String? in if case .string(let id)? = row["_id"] { return id }; return nil })
        }
        check(!ids(nativeCW["items"]).isEmpty && ids(nativeCW["items"]).isSubset(of: ids(nativeLibrary["catalog"])))
        let resumeReader = facade.watchlistBinding!
        check(facade.cachedResumeSeconds(id: "opaque-video", expected: resumeReader) == 120.001)
        check(facade.cachedResumeSeconds(id: "finished", expected: resumeReader) == 0)
        check(facade.cachedResumeSeconds(id: "unknown", expected: resumeReader) == nil)
        let position = facade.episodePosition(id: "unsaved-series", type: "series", expected: resumeReader)
        check(position?.videoId == "opaque-video" && position?.timeOffsetMs == 120_001 && position?.durationMs == 1_200_001)
        check(try await facade.resumeSeconds(id: "unknown", expected: resumeReader) == 3.001)
        check(facade.reorderAddonURLs([], profileID: "owner"))
        await facade.settled()
        check(mutations.value == 1) // The owner can change the installation order.
        let beforeSwitch = abi.publishedProfiles.count
        transitionStore.blockNextWrite()
        check(facade.dispatch(data: Data(#"{"action":"Vortx","args":{"type":"switch_profile","id":"kid"}}"#.utf8), field: nil))
        await withCheckedContinuation { done in DispatchQueue.global().async { precondition(transitionStore.entered.wait(timeout: .now() + 5) == .success); done.resume() } }
        check(!facade.dispatch(data: Data(#"{"action":"Ctx","args":{"action":"AddToLibrary","args":{"id":"tt-old","type":"movie","name":"Old"}}}"#.utf8), field: nil))
        check(facade.lastFailure == "profile_transition_pending")
        check(facade.cachedResumeSeconds(id: "opaque-video", expected: resumeReader) == nil)
        check(facade.episodePosition(id: "unsaved-series", type: "series", expected: resumeReader) == nil)
        check(!facade.dispatchForProfile(.object(["type": .string("report_progress")]), profileID: "owner", expectedAccountGeneration: facade.accountGeneration))
        check(facade.dispatch(data: Data(#"{"action":"Vortx","args":{"type":"get_state"}}"#.utf8), field: nil))
        transitionStore.release.signal(); await facade.settled()
        let published = try JSONDecoder().decode(VortxJSON.self, from: facade.stateData("native_state")!)
        check(published["activeProfileId"] == .string("kid"))
        let switched = Array(abi.publishedProfiles.dropFirst(beforeSwitch))
        check(switched == ["kid", "kid"], "The switch and queued read each need a paired publication: \(switched)")
        check(facade.registryBinding?.profileID == "kid")
        check(facade.lastFailure == nil)
        check(!facade.dispatchForProfile(.object(["type": .string("mark_watched"), "metaId": .string("late")]), profileID: "owner", expectedAccountGeneration: facade.accountGeneration))
        check(mutations.value == 2) // switch acknowledged; queued get_state does not schedule a push
        check(!facade.reorderAddonURLs([], profileID: "owner"))
        check(!facade.reorderAddonURLs([], profileID: "kid"))
        await facade.settled()
        check(mutations.value == 2) // Shared viewers can edit their preferences, never the owner bucket.
        let remote: VortxJSON = .object(["schemaVersion": .integer(1), "scope": .string(scope.account), "ownerProfileId": .string(scope.ownerProfileID), "fixturePeer": .string("retained")])
        let exported = try await facade.mergeSyncDocument(remote)
        check(exported == remote && exported["activeProfileId"] == nil && exported["libraries"] == nil)
        check(mutations.value == 2) // remote merge must not self-echo
        let durable = try JSONDecoder().decode(VortxJSON.self, from: Data(try transitionStore.read(scope: scope)!.utf8))
        check(durable["nativeSync"] == remote && durable["activeProfileId"] == .string("kid"))
        do { _ = try await facade.mergeSyncDocument(.object(["scope": .string("another-account")])); fatalError("foreign account carrier exported") }
        catch VortxNativeError.invalidResponse {}
        abi.failPlaybackQueries()
        do { _ = try await facade.mergeSyncDocument(nil); fatalError("failed playback query exported successful empty history") }
        catch VortxNativeError.invalidResponse {}
        check(!facade.isAvailable && facade.stateData("continue_watching_preview") == nil)
        check(facade.lastFailure == "native_projection_unavailable_reopen_required")
        await facade.shutdown()
        let unavailableSession = try VortxNativeSession(scope: scope, ownerName: "Owner", abi: abi, store: transitionStore, transport: transport)
        do { _ = try await VortxNativeCoreFacade.create(session: unavailableSession, registry: [], changed: { _ in }); fatalError("unsupported playback query mounted") }
        catch VortxNativeError.invalidResponse {}
        await unavailableSession.close()
        print("Native session: acknowledged transactions, sealed cold state/context, legacy preservation and independent screen/logout fences passed")
    }
}

extension VortxNativeSessionTests {
    /// The episode page dispatches its MetaDetails Load once, on appear. A periodic same-owner sync
    /// merge in flight at that moment must not refuse it: the Load's projection is already fenced by
    /// account, profile and registry generation, so only an owner transition may refuse navigation.
    static func metadataLoadDuringSyncMergeIsNotDropped() async throws {
        let addon = VortxResourceAddon(id: "source0", transportUrl: "https://source0.fixture/manifest.json",
            manifest: .object(["resources": .array([.string("meta"), .string("stream")])]))
        func episodeLoad(_ id: String, episode: String) throws -> VortxJSON {
            .object(["action": .string("Load"), "args": .object(["model": .string("MetaDetails"), "args": .object([
                "metaPath": try VortxResourceProjection.path(.init(resource: .meta, type: "series", id: id)),
                "streamPath": try VortxResourceProjection.path(.init(resource: .stream, type: "series", id: episode))])])])
        }
        func waitForBlockedWrite(_ store: SessionStore) async {
            await withCheckedContinuation { done in
                DispatchQueue.global().async { precondition(store.entered.wait(timeout: .now() + 5) == .success); done.resume() }
            }
        }
        func makeFacade(_ account: String) async throws -> (VortxNativeCoreFacade, SessionStore, DetailFanoutTransport, VortxJSON) {
            let transport = DetailFanoutTransport(held: [])
            let store = SessionStore()
            let session = try VortxNativeSession(scope: .init(account: account, ownerProfileID: "owner"), ownerName: "Owner",
                abi: SessionABI(), store: store, transport: transport, allowNewAccount: true)
            let facade = try await VortxNativeCoreFacade.create(session: session, registry: [addon], changed: { _ in })
            let native = try JSONDecoder().decode(VortxJSON.self, from: facade.stateData("native_state")!)
            let document = native["nativeSync"] ?? .object(["schemaVersion": .integer(1), "scope": .string(account),
                "ownerProfileId": .string("owner")])
            return (facade, store, transport, document)
        }

        // Same-owner merge in flight: the one-shot Load is admitted and lands on this episode.
        let (facade, store, transport, document) = try await makeFacade("merge-navigation")
        let navigation = facade.captureAcceptedNavigation(expected: facade.watchlistBinding!)!
        store.blockNextWrite()
        let merge = Task { try await facade.mergeSyncDocument(document) }
        await waitForBlockedWrite(store)
        check(facade.registryBinding == nil) // the merge still fences profile mutations
        let receipt = facade.dispatchMetadata(try episodeLoad("same-title", episode: "same-title:1:6"), expected: navigation)
        check(receipt != nil, "a same-owner sync merge refused the episode MetaDetails Load")
        store.release.signal()
        _ = try await merge.value
        await facade.settled()
        check(facade.acceptedNavigationIsCurrent(navigation))
        let details = try JSONDecoder().decode(VortxJSON.self, from: facade.stateData("meta_details")!)
        check(details["selected"]?["streamPath"]?["id"] == .string("same-title:1:6"))
        check(details["streams"]?.array?.first?["request"]?["path"]?["id"] == .string("same-title:1:6"))
        check(details["streams"]?.array?.first?["content"]?["type"] == .string("Ready"))
        check(transport.started.contains("same-title:1:6/stream/source0"))
        check(receipt.map(facade.metadataSelectionIsCurrent) == true)
        await facade.shutdown()

        // Owner transition in flight: navigation is still refused, and the refusal is named.
        let (owned, ownedStore, ownedTransport, _) = try await makeFacade("merge-navigation-owner")
        let ownedNavigation = owned.captureAcceptedNavigation(expected: owned.watchlistBinding!)!
        ownedStore.blockNextWrite()
        check(owned.dispatch(data: Data(#"{"action":"Vortx","args":{"type":"switch_profile","id":"kid"}}"#.utf8), field: nil))
        await waitForBlockedWrite(ownedStore)
        check(owned.dispatchMetadata(try episodeLoad("same-title", episode: "same-title:1:6"), expected: ownedNavigation) == nil)
        check(owned.lastFailure == "profile_transition_pending")
        check(!owned.dispatch(data: try JSONEncoder().encode(try episodeLoad("same-title", episode: "same-title:1:6")),
            field: "meta_details"))
        ownedStore.release.signal(); await owned.settled()
        check(!ownedTransport.started.contains("same-title:1:6/stream/source0"))
        await owned.shutdown()

        // Identity-changing merge: the admitted Load is fenced out by the registry generation, so
        // no stale row reaches the new owner even though admission did not wait for the merge.
        let (changed, changedStore, _, changedDocument) = try await makeFacade("merge-navigation-identity")
        let changedNavigation = changed.captureAcceptedNavigation(expected: changed.watchlistBinding!)!
        guard case .object(var replacement) = changedDocument else { check(false); return }
        replacement["addons"] = .array([.string("https://replacement.fixture/manifest.json")])
        changedStore.blockNextWrite()
        let changedMerge = Task { try await changed.mergeSyncDocument(.object(replacement)) }
        await waitForBlockedWrite(changedStore)
        let staleReceipt = changed.dispatchMetadata(try episodeLoad("same-title", episode: "same-title:1:6"), expected: changedNavigation)
        check(staleReceipt != nil)
        changedStore.release.signal()
        _ = try await changedMerge.value
        await changed.settled()
        check(!changed.acceptedNavigationIsCurrent(changedNavigation))
        check(staleReceipt.map(changed.metadataSelectionIsCurrent) == false)
        check(changed.stateData("meta_details") == nil)
        await changed.shutdown()
        print("Native metadata admission: same-owner sync merge admits the one-shot Load, owner transitions refuse it by name, identity changes fence it out")
    }

    /// A sync of the same viewer may run for many seconds. The end of an episode, the next one, saved
    /// positions, watched marks and Home are answered from the acknowledged local state meanwhile.
    static func watchingGoesOnDuringSyncMerge() async throws {
        func waitForBlockedWrite(_ store: SessionStore) async {
            await withCheckedContinuation { done in
                DispatchQueue.global().async { precondition(store.entered.wait(timeout: .now() + 5) == .success); done.resume() }
            }
        }
        func makeFacade(_ account: String) async throws -> (VortxNativeCoreFacade, SessionStore, SessionABI, VortxJSON) {
            let store = SessionStore(), abi = SessionABI()
            let session = try VortxNativeSession(scope: .init(account: account, ownerProfileID: "owner"), ownerName: "Owner",
                abi: abi, store: store, transport: DetailFanoutTransport(held: []), allowNewAccount: true)
            let addon = VortxResourceAddon(id: "source0", transportUrl: "https://source0.fixture/manifest.json",
                manifest: .object(["resources": .array([.string("meta"), .string("stream")])]))
            let facade = try await VortxNativeCoreFacade.create(session: session, registry: [addon], changed: { _ in })
            let native = try JSONDecoder().decode(VortxJSON.self, from: facade.stateData("native_state")!)
            return (facade, store, abi, native["nativeSync"] ?? .object(["schemaVersion": .integer(1),
                "scope": .string(account), "ownerProfileId": .string("owner")]))
        }
        let mark: VortxJSON = .object(["type": .string("mark_watched"), "metaId": .string("show"), "videoId": .string("show:1:8")])
        func position(_ milliseconds: UInt64) -> VortxJSON {
            .object(["type": .string("report_progress"), "metaId": .string("show"), "videoId": .string("show:1:9"),
                     "positionMs": .unsigned(milliseconds), "durationMs": .unsigned(1_200_000)])
        }
        let playerLoad = Data(#"{"action":"Load","args":{"model":"Player","args":{"stream":{},"metaRequest":{"base":"","path":{"resource":"meta","type":"series","id":"show","extra":[]}},"streamRequest":{"base":"","path":{"resource":"stream","type":"series","id":"show:1:9","extra":[]}}}}}"#.utf8)

        let (facade, store, abi, document) = try await makeFacade("merge-watching")
        let viewer = facade.watchlistBinding!, settled = facade.registryBinding!
        check(facade.viewerBinding == settled, "the settled viewer is the viewer")
        check(facade.dispatchForProfile(position(1_000), profileID: "owner", expectedAccountGeneration: viewer.accountGeneration))
        await facade.settled()
        store.blockNextWrite()
        let merge = Task { try await facade.mergeSyncDocument(document) }
        await waitForBlockedWrite(store)
        let before = abi.actions.count
        check(facade.registryBinding == nil, "account and add-on edits still wait for the merge")
        check(facade.viewerBinding == settled, "a same-owner merge has no viewer")
        check(facade.playbackSnapshot(expected: viewer) != nil, "saved history disappears during a merge")
        check(facade.cachedResumeSeconds(id: "opaque-video", expected: viewer) == 120.001)
        // The session is busy until the write is released, so these prove the local answer.
        let positions = Task { try await [facade.resumeSeconds(id: "opaque-video", expected: viewer),
            facade.resumeSeconds(id: "finished", expected: viewer), facade.resumeSeconds(id: "never-opened", expected: viewer)] }
        let clock = ContinuousClock(), started = clock.now
        let answers = try await positions.value
        check(answers == [120.001, 0, 0], "saved positions differ during a merge")
        check(clock.now - started < .seconds(2), "opening a title waited for the merge")
        check(facade.dispatchForProfile(mark, profileID: "owner", expectedAccountGeneration: viewer.accountGeneration),
              "a merge dropped the watched mark of the finished episode")
        check(facade.dispatch(data: playerLoad, field: "player"), "a merge refused the next episode")
        check(facade.dispatchForProfile(position(90_000), profileID: "owner", expectedAccountGeneration: viewer.accountGeneration),
              "a merge dropped the position of the next episode")
        check(!facade.dispatchForProfile(mark, profileID: "kid", expectedAccountGeneration: viewer.accountGeneration),
              "another profile must not write")
        do {
            try await facade.mutateProfiles([.object(["type": .string("switch_profile"), "id": .string("kid")])], hostEdits: [],
                expectedProfileID: "owner", expectedAccountGeneration: viewer.accountGeneration)
            check(false, "a profile edit overtook the merge")
        } catch VortxNativeError.superseded {}
        store.release.signal()
        _ = try await merge.value
        await facade.settled()
        await withCheckedContinuation { done in facade.flushPendingProgress { done.resume() } }
        let queued = abi.actions.dropFirst(before).filter { $0 == "mark_watched" || $0 == "report_progress" }
        check(queued == ["mark_watched", "report_progress"], "queued watch work was lost or reordered: \(queued)")
        check(facade.watchlistBinding == viewer && facade.viewerBinding == settled && facade.registryBinding == settled)
        await facade.shutdown()

        // A real change of profile has no viewer until it is acknowledged.
        let (owned, ownedStore, _, _) = try await makeFacade("merge-watching-switch")
        let outgoing = owned.watchlistBinding!
        ownedStore.blockNextWrite()
        check(owned.dispatch(data: Data(#"{"action":"Vortx","args":{"type":"switch_profile","id":"kid"}}"#.utf8), field: nil))
        await waitForBlockedWrite(ownedStore)
        check(owned.viewerBinding == nil && owned.playbackSnapshot(expected: outgoing) == nil)
        check(!owned.dispatchForProfile(mark, profileID: "owner", expectedAccountGeneration: outgoing.accountGeneration))
        check(!owned.dispatch(data: playerLoad, field: "player"))
        ownedStore.release.signal(); await owned.settled()
        check(owned.viewerBinding?.profileID == "kid")
        await owned.shutdown()

        // The merge itself removes the viewer. Work queued behind it must not reach the next profile.
        let (removed, removedStore, removedABI, removedDocument) = try await makeFacade("merge-watching-removed")
        let original = removed.watchlistBinding!
        guard case .object(var replacement) = removedDocument else { check(false); return }
        replacement["fixtureActiveProfile"] = .string("kid")
        removedStore.blockNextWrite()
        let removal = Task { try await removed.mergeSyncDocument(.object(replacement)) }
        await waitForBlockedWrite(removedStore)
        check(removed.dispatchForProfile(mark, profileID: "owner", expectedAccountGeneration: original.accountGeneration))
        check(removed.dispatchForProfile(position(90_000), profileID: "owner", expectedAccountGeneration: original.accountGeneration))
        removedStore.release.signal()
        _ = try await removal.value
        await removed.settled()
        check(removed.watchlistBinding?.profileID == "kid" && removed.watchlistBinding != original)
        check(!removedABI.actions.contains("mark_watched") && !removedABI.actions.contains("report_progress"),
              "the next profile received the previous viewer's history")
        await removed.shutdown()
        print("Native viewing during a sync: positions, marks and the next episode go on; profile changes still stop them")
    }

    /// Focused actual Session method test; SessionABI supplies response bytes only.
    static func checkExternalCWQueryReceipts() async throws {
        let owner = "92000000-0000-0000-0000-000000000029"
        let scope = VortxAccountScope(account: "external-cw.session.fixture", ownerProfileID: owner)
        let directory = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("external-cw-session")
        let a = try VortxNativeBootstrapArchive.encode(document: Data("{\"future\":\"A\"}".utf8))
        let b = try VortxNativeBootstrapArchive.encode(document: Data("{\"future\":\"B\"}".utf8))
        let key = SymmetricKey(data: Data(repeating: 9, count: 32))
        let store = try VortxEncryptedCheckpointStore(directory: directory, key: key, bootstrap: a, bootstrapScope: scope)
        let probe = try VortxEncryptedCheckpointStore(directory: directory, key: key)
        let session = try VortxNativeSession(scope: scope, ownerName: "Fixture", abi: SessionABI(),
            store: store, transport: SessionTransport(), allowNewAccount: true)
        let fifo = VortxNativeFIFOAdmission(lock: NSRecursiveLock()), source = FIFOTestSource()
        let candidate = VortxNativeExternalCW.Candidate(key: "candidate", type: "series", metaId: "show",
            videoId: "opaque", titleSpellings: ["show"], season: 1, episode: 2)
        let original = try fifo.capture(source: source) {}
        let first = try await session.externalCWEligibility([candidate], profileID: owner, original: original)
        precondition(first.verdicts.first?.disposition == .eligible)
        try first.authority.withActive {}
        try original.withActive {} // Query did not admit or finish the reading capability.
        try probe.retainMigrationDraft(b, scope: scope, expected: nil, authority: source)
        do { try first.authority.withActive {}; preconditionFailure("Session offer survived draft write") } catch {}
        let secondRead = try fifo.capture(source: source) {}
        let second = try await session.externalCWEligibility([candidate], profileID: owner, original: secondRead)
        // Direct Session mutation (no fixture FIFO admission) must still retire this result.
        _ = try await session.dispatch(["{\"type\":\"fixture_mutation\"}"], now: 1)
        do { try second.authority.withActive {}; preconditionFailure("Session generation failed to retire offer") } catch {}
        let thirdRead = try fifo.capture(source: source) {}
        let third = try await session.externalCWEligibility([candidate], profileID: owner, original: thirdRead)
        let later = try fifo.admit()
        do { try third.authority.withActive {}; preconditionFailure("new FIFO intent failed to retire read") } catch {}
        try later.begin(); later.finish()
        let fourthRead = try fifo.capture(source: source) {}
        let fourth = try await session.externalCWEligibility([candidate], profileID: owner, original: fourthRead)
        await session.close()
        do { try fourth.authority.withActive {}; preconditionFailure("closed Session revived offer") } catch {}
        print("External CW actual Session: reading phase, draft, direct mutation, FIFO and close retirement passed")
    }
}
